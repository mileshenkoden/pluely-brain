#!/usr/bin/env python3
"""Regression & live Swift unit test suite for macOS helper/*.swift.

Zero external dependencies (Python 3 stdlib + local swiftc).
Covers:
  1. Static guardrails (zero @State, NSOpenPanel modalPanel/no-sheet, batched onDrop,
     GlobalHotKeyManager signature check, MicWakeListener Int16/Int32 & deinit, HTTP 201).
  2. Live compiled Swift unit tests exercising real Helper/Models/MicWakeListener code:
     - decodeSkillText: UTF-8+BOM+CRLF, UTF-16 BOM, CP1251, binary rejection (PDF/PNG/DOCX/NUL)
     - collectSkillEntries: SKILL.md, nested lowercase skill.md, .md/.txt/.prompt, skip .git
     - SkillItem.shortSummary skipping YAML frontmatter
     - wake-phrase matching (Cyrillic/Latin, punctuation, comma/semicolon/newline)
     - MicWakeListener.extractMonoFloat for Float32, Int16, Int32 AVAudioPCMBuffer
     - BrainClient.saveSkill real async HTTP 201 Created + timeout vs offline error mapping
"""
import os
import re
import shutil
import subprocess
import tempfile
import unittest
import zipfile

HELPER_DIR = os.path.dirname(os.path.abspath(__file__))


def find_swiftc():
    candidates = [
        "/Library/Developer/CommandLineTools/usr/bin/swiftc",
        shutil.which("swiftc") or "",
    ]
    for path in candidates:
        if path and os.path.isfile(path) and os.access(path, os.X_OK):
            return path
    return None


def find_sdk():
    sdk = "/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk"
    return sdk if os.path.isdir(sdk) else None


class StaticSwiftGuardrailTests(unittest.TestCase):
    def _read(self, name):
        with open(os.path.join(HELPER_DIR, name), "r", encoding="utf-8") as f:
            return f.read()

    def test_zero_at_state_macro_usage(self):
        """Swift 6.4 CommandLineTools lacks SwiftUIMacros; @State must not appear."""
        pattern = re.compile(r"@State\b")
        offenders = []
        for fname in sorted(os.listdir(HELPER_DIR)):
            if not fname.endswith(".swift"):
                continue
            for idx, line in enumerate(self._read(fname).splitlines(), start=1):
                if pattern.search(line):
                    offenders.append(f"{fname}:{idx}: {line.strip()}")
        self.assertEqual(offenders, [], f"Forbidden @State found: {offenders}")

    def test_open_skill_panel_safe_presentation(self):
        views = self._read("Views.swift")
        m = re.search(r"private func openSkillFilePanel\(\)(.*?)\n    \}", views, re.DOTALL)
        self.assertIsNotNone(m, "openSkillFilePanel() not found")
        body = m.group(1)
        self.assertNotIn("allowedContentTypes = []", body)
        self.assertNotIn("beginSheetModal", body)
        self.assertIn("panel.level = .modalPanel", body)
        self.assertIn("panel.begin", body)
        self.assertIn("panel.makeKeyAndOrderFront", body)

    def test_drag_and_drop_batches_urls_before_import(self):
        views = self._read("Views.swift")
        m = re.search(r"private func handleDroppedProviders\((.*?)\n    \}", views, re.DOTALL)
        self.assertIsNotNone(m, "handleDroppedProviders() not found")
        body = m.group(1)
        self.assertIn("DispatchGroup()", body)
        self.assertNotIn("importSkillFiles([url])", body)
        self.assertIn("importSkillFiles(urls)", body)

    def test_global_hotkey_checks_signature_and_weak_capture(self):
        src = self._read("ScreenAndMic.swift")
        self.assertIn("hkID.signature == mgr.signature", src)
        self.assertIn("[weak mgr]", src)

    def test_mic_listener_handles_int16_int32_and_deinit(self):
        src = self._read("ScreenAndMic.swift")
        self.assertIn("buffer.int16ChannelData", src)
        self.assertIn("buffer.int32ChannelData", src)
        self.assertIn("case .pcmFormatInt16:", src)
        self.assertIn("case .pcmFormatInt32:", src)
        self.assertIn("deinit {", src)

    def test_models_accepts_201_and_distinguishes_timeout(self):
        src = self._read("Models.swift")
        self.assertIn("(200...299).contains(http.statusCode)", src)
        self.assertIn("URLError where urlErr.code == .timedOut", src)

    def test_save_and_test_validates_before_saving(self):
        src = self._read("HelperApp.swift")
        m = re.search(r"func saveAndTestConfig\((.*?)\n    \}\n", src, re.DOTALL)
        self.assertIsNotNone(m, "saveAndTestConfig() not found")
        body = m.group(1)
        test_idx = body.index("client.testConnection(candidate: update)")
        guard_idx = body.index("guard result.ok")
        save_idx = body.index("await saveConfig(update)")
        self.assertLess(test_idx, guard_idx)
        self.assertLess(guard_idx, save_idx, "config must only be saved after a successful test")

    def test_failed_test_rolls_back_config_and_auto_hint_never_interrupts(self):
        src = self._read("HelperApp.swift")
        m = re.search(r"func saveAndTestConfig\((.*?)\n    \}\n", src, re.DOTALL)
        body = m.group(1)
        guard = body[body.index("guard result.ok"):body.index("await saveConfig(update)")]
        self.assertIn("config = lastSavedConfig", guard)
        self.assertIn("if auto && (isStreaming || thinking) { return }", src)
        self.assertIn("restartSTTCapture()", src)

    def test_deepgram_utterance_end_and_stop_flush(self):
        cap = self._read("Capture.swift")
        self.assertIn("utterance_end_ms=1000&vad_events=true", cap)
        self.assertIn('"UtteranceEnd"', cap)

    def test_deepgram_key_kept_locally_and_ws_contract(self):
        app = self._read("HelperApp.swift")
        self.assertIn('"deepgramApiKeyLocal"', app)
        self.assertIn("removeObject(forKey: Self.deepgramKeyDefaultsKey)", app)
        cap = self._read("Capture.swift")
        self.assertIn("wss://api.deepgram.com/v1/listen?model=nova-3", cap)
        self.assertIn('Token \\(key)', cap)
        self.assertIn('{\\"type\\":\\"KeepAlive\\"}', cap)

    def test_vad_tuning_values(self):
        cap = self._read("Capture.swift")
        for needle in ("endSilence = 0.55", "minSpeech = 0.35", "maxSpeech = 12.0"):
            self.assertIn(needle, cap)
        mic = self._read("ScreenAndMic.swift")
        for needle in ("threshold: Float = 0.006", "minSpeech = 0.18", "endSilence = 0.55", "maxSpeech = 12.0"):
            self.assertIn(needle, mic)

    def test_hud_has_native_drag_handle_and_color_customization(self):
        src = self._read("HintHUD.swift")
        self.assertIn("window?.performDrag(with: event)", src)
        self.assertIn("acceptsFirstMouse", src)
        self.assertIn("hudBgColorHex", src)
        self.assertIn("hudFgColorHex", src)
        self.assertIn("ColorPicker(", src)
        self.assertIn("windowDidMove", src)


class LiveSwiftLogicTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.swiftc = find_swiftc()
        if not cls.swiftc:
            raise unittest.SkipTest("swiftc not available")
        cls.sdk = find_sdk()
        cls.tmp_dir = tempfile.mkdtemp(prefix="pluely-swift-test-")
        cls.mod_cache = os.environ.get("SWIFT_MODCACHE")
        if cls.mod_cache:
            os.makedirs(cls.mod_cache, exist_ok=True)

        # Strip @main from HelperApp.swift so TestRunner.swift can provide the entry point
        test_sources = []
        for fname in sorted(os.listdir(HELPER_DIR)):
            if not fname.endswith(".swift"):
                continue
            src_path = os.path.join(HELPER_DIR, fname)
            if fname == "HelperApp.swift":
                with open(src_path, "r", encoding="utf-8") as f:
                    content = f.read().replace("@main\nstruct HelperApp", "struct HelperApp")
                dst = os.path.join(cls.tmp_dir, fname)
                with open(dst, "w", encoding="utf-8") as f:
                    f.write(content)
                test_sources.append(dst)
            else:
                test_sources.append(src_path)

        driver_path = os.path.join(cls.tmp_dir, "TestRunner.swift")
        with open(driver_path, "w", encoding="utf-8") as f:
            f.write(SWIFT_TEST_DRIVER)
        test_sources.append(driver_path)

        cls.bin_path = os.path.join(cls.tmp_dir, "swift_logic_tests")
        cmd = [
            cls.swiftc,
            "-swift-version", "5",
            "-parse-as-library",
            "-target", "arm64-apple-macos14",
        ]
        if cls.mod_cache:
            cmd += ["-module-cache-path", cls.mod_cache]
        if cls.sdk:
            cmd += ["-sdk", cls.sdk]
        cmd += ["-framework", "PDFKit", "-framework", "Vision"]
        cmd += test_sources + ["-o", cls.bin_path]

        res = subprocess.run(cmd, capture_output=True, text=True, timeout=180)
        if res.returncode != 0:
            raise AssertionError(
                f"Failed to compile Swift test driver:\nSTDOUT:\n{res.stdout}\nSTDERR:\n{res.stderr}"
            )

    @classmethod
    def tearDownClass(cls):
        if hasattr(cls, "tmp_dir") and os.path.isdir(cls.tmp_dir):
            shutil.rmtree(cls.tmp_dir, ignore_errors=True)

    def test_live_swift_assertions(self):
        fixture_dir = os.path.join(self.tmp_dir, "fixtures")
        os.makedirs(fixture_dir, exist_ok=True)

        # Nested folder fixture with lowercase skill.md + sibling README.md + .git
        nested_dir = os.path.join(fixture_dir, "plugin", "skills", "code-review")
        os.makedirs(nested_dir, exist_ok=True)
        with open(os.path.join(nested_dir, "skill.md"), "wb") as f:
            f.write(b"\xef\xbb\xbf---\r\nname: Code Review\r\n---\r\nReview carefully.\r\n")
        with open(os.path.join(nested_dir, "README.md"), "w", encoding="utf-8") as f:
            f.write("Should be ignored when skill.md exists")

        git_dir = os.path.join(fixture_dir, "plugin", ".git")
        os.makedirs(git_dir, exist_ok=True)
        with open(os.path.join(git_dir, "ignored.md"), "w", encoding="utf-8") as f:
            f.write("must be skipped")

        # Valid .skill ZIP archive
        zip_path = os.path.join(fixture_dir, "bundle.skill")
        with zipfile.ZipFile(zip_path, "w") as zf:
            zf.writestr("my-zip-skill/SKILL.md", "---\nname: Zip Skill\n---\nHello from zip\n")

        env = dict(os.environ)
        env["TEST_FIXTURE_DIR"] = fixture_dir
        res = subprocess.run([self.bin_path], capture_output=True, text=True, env=env, timeout=30)
        self.assertEqual(
            res.returncode, 0,
            f"Swift tests failed:\nSTDOUT:\n{res.stdout}\nSTDERR:\n{res.stderr}",
        )
        self.assertIn("ALL_SWIFT_TESTS_PASSED", res.stdout)


SWIFT_TEST_DRIVER = r"""
import Foundation
import AVFoundation
import CoreGraphics
import CoreText

func fail(_ msg: String) -> Never {
    fputs("FAIL: \(msg)\n", stderr)
    exit(1)
}

func assertEq<T: Equatable>(_ a: T, _ b: T, _ msg: String) {
    if a != b {
        fail("\(msg): expected \(b), got \(a)")
    }
}

func assertTrue(_ cond: Bool, _ msg: String) {
    if !cond { fail(msg) }
}

final class MockURLProtocol: URLProtocol {
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.unknown))
            return
        }
        do {
            let (resp, data) = try handler(request)
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

final class DeltaBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []
    func add(_ s: String) { lock.withLock { storage.append(s) } }
    var items: [String] { lock.withLock { storage } }
}

/// URLProtocol receives bodies of upload tasks via httpBodyStream, not httpBody.
func bodyData(_ req: URLRequest) -> Data {
    if let b = req.httpBody { return b }
    guard let stream = req.httpBodyStream else { return Data() }
    stream.open()
    defer { stream.close() }
    var out = Data()
    var buf = [UInt8](repeating: 0, count: 4096)
    while stream.hasBytesAvailable {
        let n = stream.read(&buf, maxLength: buf.count)
        if n <= 0 { break }
        out.append(buf, count: n)
    }
    return out
}

func runSyncTests() {
    // 1. decodeSkillText: UTF-8 BOM + CRLF
    let utf8BomCrlf = Data([0xEF, 0xBB, 0xBF]) + Data("---\r\nname: Тест\r\n---\r\nПривіт\r\n".utf8)
    do {
        let decoded = try Helper.decodeSkillText(data: utf8BomCrlf, filename: "SKILL.md")
        assertEq(decoded, "---\nname: Тест\n---\nПривіт\n", "UTF-8 BOM + CRLF")
    } catch {
        fail("UTF-8 BOM+CRLF threw: \(error)")
    }

    // 2. decodeSkillText: UTF-16 LE BOM
    var utf16Data = Data([0xFF, 0xFE])
    let sample = "Привіт UTF16"
    for cu in sample.utf16 {
        var le = cu.littleEndian
        withUnsafeBytes(of: &le) { utf16Data.append(contentsOf: $0) }
    }
    do {
        let decoded = try Helper.decodeSkillText(data: utf16Data, filename: "u16.txt")
        assertEq(decoded, sample, "UTF-16 LE BOM")
    } catch {
        fail("UTF-16 threw: \(error)")
    }

    // 3. decodeSkillText: Windows-1251 Cyrillic
    if let cp1251 = "Короткі відповіді".data(using: .windowsCP1251) {
        do {
            let decoded = try Helper.decodeSkillText(data: cp1251, filename: "cp1251.txt")
            assertEq(decoded, "Короткі відповіді", "CP1251 decode")
        } catch {
            fail("CP1251 threw: \(error)")
        }
    }

    // 4. decodeSkillText: Binary files MUST be rejected (PDF, PNG, DOCX/ZIP, NUL bytes)
    let binaries: [(String, Data)] = [
        ("doc.pdf", Data([0x25, 0x50, 0x44, 0x46, 0x2D, 0x31, 0x2E, 0x37])),
        ("img.png", Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])),
        ("file.docx", Data([0x50, 0x4B, 0x03, 0x04, 0x14, 0x00, 0x00, 0x00])),
        ("raw.bin", Data([0x41, 0x42, 0x00, 0x43, 0x44])),
    ]
    for (fname, raw) in binaries {
        do {
            _ = try Helper.decodeSkillText(data: raw, filename: fname)
            fail("Binary file \(fname) should have been rejected!")
        } catch {
            // Expected
        }
    }

    // 5. collectSkillEntries: nested lowercase skill.md + ignores sibling README.md + skips .git
    let fixtureDir = ProcessInfo.processInfo.environment["TEST_FIXTURE_DIR"] ?? ""
    assertTrue(!fixtureDir.isEmpty, "TEST_FIXTURE_DIR env missing")
    let pluginURL = URL(fileURLWithPath: fixtureDir).appendingPathComponent("plugin")
    var entries: [Helper.SkillImportEntry] = []
    var seen: Set<String> = []
    Helper.collectSkillEntries(
        in: pluginURL,
        scopeURL: pluginURL,
        depth: 0,
        maxDepth: 4,
        into: &entries,
        seenPaths: &seen
    )
    assertEq(entries.count, 1, "Nested skill discovery count")
    assertEq(entries[0].name, "code-review", "Nested skill derived folder name")
    assertEq(entries[0].fileURL.lastPathComponent.lowercased(), "skill.md", "Lowercase skill.md discovered")
    do {
        let nestedText = try Helper.decodeSkillText(from: entries[0].fileURL)
        assertEq(nestedText, "---\nname: Code Review\n---\nReview carefully.\n", "Nested skill.md BOM+CRLF decode")
    } catch {
        fail("Failed decoding nested skill.md: \(error)")
    }

    // 6. derivedSkillName
    assertEq(Helper.derivedSkillName(for: URL(fileURLWithPath: "/tmp/my-agent/SKILL.md")), "my-agent", "SKILL.md parent name")
    assertEq(Helper.derivedSkillName(for: URL(fileURLWithPath: "/tmp/sales-tips.md")), "sales-tips", "Plain .md stem")

    // 7. SkillItem.shortSummary skips YAML frontmatter
    let item = SkillItem(
        id: "t1",
        name: "Test",
        description: "",
        content: "---\nname: Test\n---\n\n# Заголовок скіла\nДеталі",
        active: true
    )
    assertEq(item.shortSummary, "Заголовок скіла", "shortSummary skips frontmatter")

    // 8. matchesWakePhrase with comma/semicolon/newline and punctuation
    let phrases = "скріншот; виріши задачу\nscreenshot"
    assertTrue(Helper.matchesWakePhrase("Привіт, зроби скріншот!", phrasesText: phrases), "UA wake match")
    assertTrue(Helper.matchesWakePhrase("Please take a SCREENSHOT now.", phrasesText: phrases), "EN wake match")
    assertTrue(!Helper.matchesWakePhrase("Доброго дня колеги", phrasesText: phrases), "Non-wake should not match")

    // 8b. HUDColorHex parsing, luminance, and fallback
    assertTrue(HUDColorHex.parseRGB("#39FF14") != nil, "Valid 6-char hex")
    assertTrue(HUDColorHex.parseRGB("#fff") != nil, "Valid 3-char hex")
    assertTrue(HUDColorHex.parseRGB("not-a-color") == nil, "Invalid hex rejected")
    assertTrue(HUDColorHex.isLight("#FFFFFF", fallback: "#FFFFFF"), "White is light")
    assertTrue(!HUDColorHex.isLight("#000000", fallback: "#FFFFFF"), "Black is dark")

    // 9. MicWakeListener.extractMonoFloat: Float32 stereo, Int16 mono, Int32 mono
    if let f32Fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000, channels: 2, interleaved: false),
       let f32Buf = AVAudioPCMBuffer(pcmFormat: f32Fmt, frameCapacity: 4) {
        f32Buf.frameLength = 4
        for i in 0..<4 {
            f32Buf.floatChannelData![0][i] = 0.2
            f32Buf.floatChannelData![1][i] = 0.6
        }
        let mono = MicWakeListener.extractMonoFloat(f32Buf)
        assertEq(mono.count, 4, "Float32 stereo frame count")
        assertTrue(abs(mono[0] - 0.6) < 0.001, "Float32 stereo keeps the max-energy channel (not the average)")
    } else {
        fail("Could not create Float32 buffer")
    }

    // 9a. Stereo interface with one silent mic channel must NOT halve the level
    if let sFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000, channels: 2, interleaved: false),
       let sBuf = AVAudioPCMBuffer(pcmFormat: sFmt, frameCapacity: 4) {
        sBuf.frameLength = 4
        for i in 0..<4 {
            sBuf.floatChannelData![0][i] = 0.0
            sBuf.floatChannelData![1][i] = 0.3
        }
        let mono = MicWakeListener.extractMonoFloat(sBuf)
        assertTrue(abs(AudioUtil.rms(mono) - 0.3) < 0.001, "Silent channel does not halve RMS")
    } else {
        fail("Could not create stereo buffer")
    }

    if let i16Fmt = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: false),
       let i16Buf = AVAudioPCMBuffer(pcmFormat: i16Fmt, frameCapacity: 2) {
        i16Buf.frameLength = 2
        i16Buf.int16ChannelData![0][0] = 16384
        i16Buf.int16ChannelData![0][1] = -16384
        let mono = MicWakeListener.extractMonoFloat(i16Buf)
        assertEq(mono.count, 2, "Int16 mono frame count")
        assertTrue(abs(mono[0] - 0.5) < 0.001 && abs(mono[1] + 0.5) < 0.001, "Int16 normalization")
    } else {
        fail("Could not create Int16 buffer")
    }

    if let i32Fmt = AVAudioFormat(commonFormat: .pcmFormatInt32, sampleRate: 16000, channels: 1, interleaved: false),
       let i32Buf = AVAudioPCMBuffer(pcmFormat: i32Fmt, frameCapacity: 2) {
        i32Buf.frameLength = 2
        i32Buf.int32ChannelData![0][0] = 1073741824
        i32Buf.int32ChannelData![0][1] = -1073741824
        let mono = MicWakeListener.extractMonoFloat(i32Buf)
        assertEq(mono.count, 2, "Int32 mono frame count")
        assertTrue(abs(mono[0] - 0.5) < 0.001 && abs(mono[1] + 0.5) < 0.001, "Int32 normalization")
    } else {
        fail("Could not create Int32 buffer")
    }

    // 9e. WakePhraseMatcher (fuzzy, Cyrillic folding, space-insensitive)
    let wake = ["скріншот", "виріши задачу", "реши задачу", "screenshot", "solve this"]
    let wakePositives = [
        "скриншот", "скріншот", "скрін шот", "скрин шот", "скріншод", "Зроби, скриншот будь ласка!",
        "screen shot", "take a Screen-Shot", "Реши задачу", "Реши, задачу!", "рєши задачу", "виріши задачу",
        "solve this please",
    ]
    for s in wakePositives {
        assertTrue(WakePhraseMatcher.matches(spoken: s, phrases: wake), "Wake should match: \(s)")
    }
    let wakeNegatives = ["Доброго дня колеги", "Розкажи про свій досвід", "I saw the screen yesterday", "", "задача була складна", "   "]
    for s in wakeNegatives {
        assertTrue(!WakePhraseMatcher.matches(spoken: s, phrases: wake), "Wake must NOT match: \(s)")
    }
    assertTrue(!WakePhraseMatcher.matches(spoken: "скриншот", phrases: []), "No phrases -> no match")
    assertTrue(!WakePhraseMatcher.matches(spoken: "я вирішив задачу", phrases: wake), "multi-word wake: past-tense must NOT match")
    assertTrue(WakePhraseMatcher.matches(spoken: "виріши задачу", phrases: wake), "multi-word wake exact")
    assertTrue(WakePhraseMatcher.matches(spoken: "скриншот", phrases: wake), "single long word keeps tolerance")
    assertEq(WakePhraseMatcher.normalize("Скрін-шот, ЇЖАК Ёлка Ґанок Єдність Ты"), "скрин шот ижак елка ганок еднисть ти", "Cyrillic fold + punctuation")
    assertEq(WakePhraseMatcher.levenshtein(Array("kitten"), Array("sitting")), 3, "Levenshtein kitten/sitting")
    assertTrue(Helper.matchesWakePhrase("Привіт скриншот", phrasesText: "скріншот"), "Legacy matchesWakePhrase uses fuzzy fold")

    // 9f. SSEParser
    assertEq(SSEParser.extractDelta(from: "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"При\"}}]}"), "При", "SSE delta")
    assertEq(SSEParser.extractDelta(from: "data:{\"choices\":[{\"delta\":{\"content\":\" світ\"}}]}"), " світ", "SSE delta without space")
    assertTrue(SSEParser.extractDelta(from: "data: {\"choices\":[{\"delta\":{\"role\":\"assistant\"}}]}") == nil, "SSE role frame -> nil")
    assertTrue(SSEParser.extractDelta(from: "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}") == nil, "SSE finish frame -> nil")
    assertTrue(SSEParser.extractDelta(from: "data: [DONE]") == nil, "SSE DONE has no delta")
    assertTrue(SSEParser.extractDelta(from: ": keepalive") == nil, "SSE comment -> nil")
    assertTrue(SSEParser.extractDelta(from: "") == nil, "SSE empty -> nil")
    assertTrue(SSEParser.extractDelta(from: "data: {malformed") == nil, "SSE malformed -> nil")
    assertTrue(SSEParser.isDone("data: [DONE]"), "isDone [DONE]")
    assertTrue(SSEParser.isDone("data:[DONE]  "), "isDone tolerant of whitespace")
    assertTrue(!SSEParser.isDone("data: {\"choices\":[]}"), "isDone false for JSON")
    assertTrue(!SSEParser.isDone(": keepalive"), "isDone false for comment")
    assertEq(SSEParser.extractError(from: "data: {\"error\":{\"message\":\"upstream died\"}}"), "upstream died", "SSE error frame")
    assertTrue(SSEParser.extractError(from: "data: {\"choices\":[]}") == nil, "SSE non-error -> nil")

    // 9g. BrainConfig / LocalEngineInfo new fields
    let defCfg = BrainConfig.parse([:])
    assertEq(defCfg.sttProvider, "local", "default sttProvider")
    assertEq(defCfg.sttLanguage, "auto", "default sttLanguage")
    assertEq(defCfg.micMode, "qa_and_commands", "default micMode")
    assertEq(defCfg.userResume, "", "default userResume")
    assertEq(defCfg.deepgramKeySet, false, "default deepgramKeySet")
    let dgCfg = BrainConfig.parse([
        "user_resume": "Swift dev", "job_description": "iOS role", "stt_provider": "deepgram",
        "stt_language": "uk", "mic_mode": "commands_only", "deepgram_key_set": true, "deepgram_key_hint": "...abcd",
    ])
    assertEq(dgCfg.userResume, "Swift dev", "user_resume parsed")
    assertEq(dgCfg.jobDescription, "iOS role", "job_description parsed")
    assertEq(dgCfg.sttProvider, "deepgram", "stt_provider parsed")
    assertEq(dgCfg.sttLanguage, "uk", "stt_language parsed")
    assertEq(dgCfg.micMode, "commands_only", "mic_mode parsed")
    assertEq(dgCfg.deepgramKeySet, true, "deepgram_key_set parsed")
    assertEq(dgCfg.deepgramKeyHint, "...abcd", "deepgram_key_hint parsed")
    assertEq(BrainConfig.parse(["stt_provider": "bogus", "stt_language": "xx", "mic_mode": "zzz"]).sttProvider, "local", "invalid provider -> local")
    assertEq(BrainConfig.parse(["stt_language": "xx"]).sttLanguage, "auto", "invalid language -> auto")
    assertEq(BrainConfig.parse(["mic_mode": "zzz"]).micMode, "qa_and_commands", "invalid mic mode -> default")

    let upd = BrainConfigUpdate(config: dgCfg, deepgramApiKey: "  dg-secret  ")
    let updPayload = upd.toPayload()
    assertEq(updPayload["deepgram_api_key"] as? String, "dg-secret", "payload deepgram_api_key trimmed")
    assertEq(updPayload["stt_provider"] as? String, "deepgram", "payload stt_provider")
    assertEq(updPayload["stt_language"] as? String, "uk", "payload stt_language")
    assertEq(updPayload["mic_mode"] as? String, "commands_only", "payload mic_mode")
    assertEq(updPayload["user_resume"] as? String, "Swift dev", "payload user_resume")
    assertEq(updPayload["job_description"] as? String, "iOS role", "payload job_description")
    let clrPayload = BrainConfigUpdate(config: dgCfg, deepgramApiKey: "x", clearDeepgramApiKey: true).toPayload()
    assertEq(clrPayload["clear_deepgram_api_key"] as? Bool, true, "payload clear_deepgram_api_key")
    assertTrue(clrPayload["deepgram_api_key"] == nil, "clear wins over new key")
    assertTrue(BrainConfigUpdate(config: dgCfg).toPayload()["deepgram_api_key"] == nil, "no key -> not sent")

    let engJSON = "{\"engines\":[{\"id\":\"codex\",\"name\":\"OpenAI Codex\",\"kind\":\"cli\",\"default_model\":\"gpt-5\",\"models\":[\"gpt-5\",\"o4-mini\"]},{\"id\":\"gemini\",\"name\":\"Gemini CLI\",\"kind\":\"cli\"}]}"
    struct Env: Decodable { let engines: [LocalEngineInfo] }
    if let env = try? JSONDecoder().decode(Env.self, from: Data(engJSON.utf8)) {
        assertEq(env.engines[0].models, ["gpt-5", "o4-mini"], "LocalEngineInfo.models decoded")
        assertEq(env.engines[1].models, [], "LocalEngineInfo.models defaults to []")
        assertEq(LocalEngineInfo.suggestedModels(for: env.engines[0]), ["gpt-5", "o4-mini"], "codex suggestions = engine.models")
        assertEq(LocalEngineInfo.suggestedModels(for: env.engines[0], discovered: ["live-1"]), ["live-1"], "discovered wins")
        assertEq(LocalEngineInfo.suggestedModels(for: env.engines[1]), [], "gemini without models -> empty")
    } else {
        fail("Could not decode engines JSON")
    }
    let claudeEng = LocalEngineInfo.find("claude")
    assertEq(LocalEngineInfo.suggestedModels(for: claudeEng), ["haiku", "sonnet", "opus"], "claude fallback presets")
    assertEq(LocalEngineInfo.suggestedModels(for: LocalEngineInfo.find("antigravity")), [], "antigravity no models -> empty")
    assertEq(LocalEngineInfo.suggestedModels(for: LocalEngineInfo.find("gemini"), discovered: ["gemini-2.5-pro"]), ["gemini-2.5-pro"], "gemini discovered")

    // 9h. Mic Q&A intent + speaker-tagged context
    assertTrue(MicIntent.shouldAutoAnswer("Що таке Kubernetes?"), "UA question")
    assertTrue(MicIntent.shouldAutoAnswer("Розкажи мені про свій досвід роботи"), "UA imperative >= 4 words")
    assertTrue(MicIntent.shouldAutoAnswer("Explain how garbage collection works"), "EN imperative")
    assertTrue(MicIntent.shouldAutoAnswer("what is a closure"), "EN what is")
    assertTrue(!MicIntent.shouldAutoAnswer("добре гаразд"), "Non-question short")
    assertTrue(!MicIntent.shouldAutoAnswer("ага"), "Single word")
    assertTrue(!MicIntent.shouldAutoAnswer("поясни"), "Imperative with <4 words and no question")

    // 9g. Tightened looksLikeQuestion (starters only at the start; explicit "?" anywhere)
    assertTrue(!MicIntent.looksLikeQuestion("думаю, що це норм"), "mid-sentence 'що' must not trigger")
    assertTrue(!MicIntent.looksLikeQuestion("так як я казав раніше"), "mid-sentence 'як' must not trigger")
    assertTrue(MicIntent.looksLikeQuestion("Що таке Docker"), "UA starter 'Що'")
    assertTrue(MicIntent.looksLikeQuestion("Поясни різницю"), "UA imperative starter")
    assertTrue(MicIntent.looksLikeQuestion("а як це працює"), "filler + starter")
    assertTrue(MicIntent.looksLikeQuestion("це працює нормально?"), "explicit ? anywhere")
    assertTrue(MicIntent.looksLikeQuestion("Could you describe it"), "EN starter")
    assertTrue(!MicIntent.looksLikeQuestion("I think what we need is time"), "EN mid-sentence must not trigger")
    assertTrue(!MicIntent.looksLikeQuestion(""), "empty")

    // 9h. HintTiers.split preserves preamble
    if let tiers = HintTiers.split("Вступ\n### Коротко по суті\nвідповідь\n### Детальніше\nдеталі") {
        assertTrue(tiers.tier1.hasPrefix("Вступ") && tiers.tier1.hasSuffix("відповідь"), "preamble prepended to tier1")
        assertEq(tiers.tier2 ?? "", "деталі", "tier2 intact")
    } else {
        fail("HintTiers.split returned nil")
    }
    if let only1 = HintTiers.split("### Коротко по суті\nтільки це") {
        assertEq(only1.tier1, "тільки це", "no preamble -> tier1 unchanged")
    } else {
        fail("HintTiers.split no-preamble returned nil")
    }

    let tItems = [
        TranscriptItem(speaker: .interviewer, text: "Розкажи про себе"),
        TranscriptItem(speaker: .me, text: "Я працюю п'ять років"),
        TranscriptItem(speaker: .system, text: "нотатка"),
    ]
    assertEq(TranscriptFormatter.format(tItems), "[Співрозмовник]: Розкажи про себе\n[Я]: Я працюю п'ять років\n[Система]: нотатка", "Speaker-tagged context")
    let manyItems = (0..<20).map { TranscriptItem(speaker: $0 % 2 == 0 ? .interviewer : .me, text: "t\($0)") }
    let manyFmt = TranscriptFormatter.format(manyItems, limit: 12).split(separator: "\n")
    assertEq(manyFmt.count, 12, "Context limited to 12 turns")
    assertEq(String(manyFmt[0]), "[Співрозмовник]: t8", "Context starts at turn 8")
    assertEq(String(manyFmt[11]), "[Я]: t19", "Context ends at last turn")
    let prompt = Helper.hintPrompt(context: "[Співрозмовник]: Привіт", question: "Що таке actor?")
    assertTrue(prompt.contains("[Співрозмовник]: Привіт") && prompt.contains("Що таке actor?"), "hintPrompt embeds context + question")
    assertEq(SpeakerRole(rawValue: "interviewer"), SpeakerRole.interviewer, "SpeakerRole raw value")

    // 9i. Audio helpers + Deepgram contract
    assertEq(AudioUtil.level(fromRMS: 0), 0, "level(0)")
    assertTrue(AudioUtil.level(fromRMS: 0.3) > 0.5 && AudioUtil.level(fromRMS: 0.3) <= 1, "level(0.3) mid-high")
    assertEq(AudioUtil.level(fromRMS: 10), 1, "level clamps to 1")
    assertEq(AudioUtil.wav([0, 0.5], rate: 16000).count, 48, "WAV = 44 header + 2 samples")
    assertEq(AudioUtil.toInt16([2.0, -2.0, Float.nan]), [32767, -32767, 0], "Int16 clamp + NaN")
    let dgAuto = DeepgramStreamClient.makeURL(language: "auto")?.absoluteString ?? ""
    for needle in ["wss://api.deepgram.com/v1/listen", "model=nova-3", "language=multi", "encoding=linear16", "sample_rate=16000", "channels=1", "interim_results=true", "smart_format=true", "endpointing=350"] {
        assertTrue(dgAuto.contains(needle), "Deepgram URL contains \(needle)")
    }
    assertTrue((DeepgramStreamClient.makeURL(language: "uk")?.absoluteString ?? "").contains("language=uk"), "Deepgram uk")
    assertTrue((DeepgramStreamClient.makeURL(language: "en")?.absoluteString ?? "").contains("language=en"), "Deepgram en")
    let dgMsg = "{\"type\":\"Results\",\"is_final\":true,\"speech_final\":false,\"channel\":{\"alternatives\":[{\"transcript\":\" hello world \"}]}}"
    if let r = DeepgramStreamClient.parse(Data(dgMsg.utf8)) {
        assertEq(r, DeepgramStreamClient.Result(transcript: "hello world", isFinal: true, speechFinal: false), "Deepgram parse final segment")
    } else { fail("Deepgram parse failed") }
    let dgInterim = "{\"type\":\"Results\",\"is_final\":false,\"channel\":{\"alternatives\":[{\"transcript\":\"hel\"}]}}"
    assertEq(DeepgramStreamClient.parse(Data(dgInterim.utf8))?.isFinal, false, "Deepgram interim is_final=false")
    assertTrue(DeepgramStreamClient.parse(Data("{\"type\":\"Metadata\"}".utf8)) == nil, "Deepgram non-Results ignored")
    assertTrue(DeepgramStreamClient.parse(Data("garbage".utf8)) == nil, "Deepgram garbage ignored")

    // 9b. MathExpressionEvaluator
    assertTrue(abs(MathExpressionEvaluator.evaluate("x^2 - 4*x + 3", x: 2) - (-1.0)) < 1e-9, "Quadratic at x=2")
    assertTrue(abs(MathExpressionEvaluator.evaluate("2x + 1", x: 3) - 7.0) < 1e-9, "Implicit multiplication 2x+1")
    assertTrue(abs(MathExpressionEvaluator.evaluate("3(x+1)", x: 2) - 9.0) < 1e-9, "Implicit multiplication 3(x+1)")
    assertTrue(abs(MathExpressionEvaluator.evaluate("(x-1)(x+1)", x: 4) - 15.0) < 1e-9, "Implicit multiplication (x-1)(x+1)")
    assertTrue(abs(MathExpressionEvaluator.evaluate("2sin(x)", x: Double.pi / 2) - 2.0) < 1e-9, "Implicit multiplication 2sin(x)")
    assertTrue(abs(MathExpressionEvaluator.evaluate("sin(pi/2)", x: 0) - 1.0) < 1e-9, "sin(pi/2)")
    assertTrue(abs(MathExpressionEvaluator.evaluate("2^3^2", x: 0) - 512.0) < 1e-9, "Right-associative power 2^3^2")
    assertTrue(abs(MathExpressionEvaluator.evaluate("sqrt(9)", x: 0) - 3.0) < 1e-9, "sqrt(9)")
    assertTrue(!MathExpressionEvaluator.evaluate("1/0", x: 0).isFinite, "Division by zero is non-finite")
    assertTrue(!MathExpressionEvaluator.evaluate("1/x", x: 0).isFinite, "1/x at x=0 is non-finite")

    // 9c. PlotSpec.parse
    let multiPlotJSON = "{\"title\":\"Парабола та пряма\",\"x_min\":-5,\"x_max\":5,\"functions\":[{\"expr\":\"x^2 - 4*x + 3\",\"label\":\"y = x² - 4x + 3\",\"color\":\"#39FF14\"},{\"expr\":\"2x - 1\",\"label\":\"y = 2x - 1\"}],\"points\":[{\"x\":2,\"y\":-1,\"label\":\"min (2, -1)\"}]}"
    if let spec = PlotSpec.parse(jsonString: multiPlotJSON) {
        assertEq(spec.title, "Парабола та пряма", "PlotSpec title")
        assertEq(spec.xMin, -5.0, "PlotSpec xMin")
        assertEq(spec.xMax, 5.0, "PlotSpec xMax")
        assertEq(spec.functions.count, 2, "PlotSpec 2 functions")
        assertEq(spec.points.count, 1, "PlotSpec 1 point")
        assertEq(spec.points[0].label, "min (2, -1)", "PlotSpec point label")
    } else {
        fail("PlotSpec.parse failed on valid multi-function JSON")
    }

    if let shortSpec = PlotSpec.parse(jsonString: "{\"expr\":\"sin(x)\"}") {
        assertEq(shortSpec.functions.count, 1, "PlotSpec shorthand 1 function")
        assertEq(shortSpec.functions[0].expr, "sin(x)", "PlotSpec shorthand expr")
        assertEq(shortSpec.xMin, -10.0, "PlotSpec default xMin")
        assertEq(shortSpec.xMax, 10.0, "PlotSpec default xMax")
    } else {
        fail("PlotSpec.parse failed on shorthand expr JSON")
    }

    assertTrue(PlotSpec.parse(jsonString: "{not valid json") == nil, "PlotSpec invalid JSON -> nil")
    assertTrue(PlotSpec.parse(jsonString: "{\"title\":\"no fn\"}") == nil, "PlotSpec missing functions -> nil")

    // 9d. MarkdownBlockParser.parse
    let mdSample = [
        "## Розв'язання",
        "",
        "Це **жирний** абзац.",
        "",
        "- Перший пункт",
        "- Другий пункт",
        "",
        "1. Крок один",
        "2. Крок два",
        "",
        "```python",
        "print(42)",
        "```",
        "",
        "| x | y |",
        "|---|---|",
        "| 0 | 3 |",
        "| 2 | -1 |",
        "",
        "```plot",
        "{\"title\": \"Графік\", \"x_min\": -2, \"x_max\": 6, \"functions\": [{\"expr\": \"x^2 - 4*x + 3\"}]}",
        "```",
    ].joined(separator: "\n")
    let parsedBlocks = MarkdownBlockParser.parse(mdSample)
    assertEq(parsedBlocks.count, 7, "MarkdownBlockParser block count")
    if case .heading(let lvl, let txt) = parsedBlocks[0] {
        assertEq(lvl, 2, "Heading level")
        assertEq(txt, "Розв'язання", "Heading text")
    } else { fail("Expected heading at index 0") }
    if case .paragraph(let txt) = parsedBlocks[1] {
        assertEq(txt, "Це **жирний** абзац.", "Bold paragraph")
    } else { fail("Expected paragraph at index 1") }
    if case .bulletList(let items) = parsedBlocks[2] {
        assertEq(items, ["Перший пункт", "Другий пункт"], "Bullet list items")
    } else { fail("Expected bulletList at index 2") }
    if case .numberedList(let items) = parsedBlocks[3] {
        assertEq(items.count, 2, "Numbered list count")
        assertEq(items[0].number, "1.", "Numbered list first prefix")
        assertEq(items[1].text, "Крок два", "Numbered list second text")
    } else { fail("Expected numberedList at index 3") }
    if case .codeBlock(let lang, let code) = parsedBlocks[4] {
        assertEq(lang, "python", "Code block language")
        assertEq(code, "print(42)", "Code block body")
    } else { fail("Expected codeBlock at index 4") }
    if case .table(let headers, let rows) = parsedBlocks[5] {
        assertEq(headers, ["x", "y"], "Table headers")
        assertEq(rows, [["0", "3"], ["2", "-1"]], "Table rows")
    } else { fail("Expected table at index 5") }
    if case .plot(let spec, _) = parsedBlocks[6] {
        assertEq(spec.title, "Графік", "Plot block title")
        assertEq(spec.functions.count, 1, "Plot block function count")
    } else { fail("Expected plot block at index 6") }

    // 10c. LaTeXMathFormatter (exact formulas from problem3.jpg)
    let signLine = LaTeXMathFormatter.formatInlineMarkdown(#"Знак: $\operatorname{sign}f'=\operatorname{sign}\dfrac{x-2}{x-1}$."#)
    assertTrue(!signLine.contains("$") && !signLine.contains("\\"), "No raw LaTeX left in signLine: \(signLine)")
    assertTrue(signLine.contains("sign") && signLine.contains("(x-2)/(x-1)"), "Formatted fraction in signLine: \(signLine)")

    let arrowLine = LaTeXMathFormatter.formatInlineMarkdown(#"$f\nearrow$ на $(-\infty;1)$ і $x=1\notin D$"#)
    assertTrue(arrowLine.contains("↗") && arrowLine.contains("∞") && arrowLine.contains("∉"), "Formatted symbols: \(arrowLine)")

    let decCell = LaTeXMathFormatter.formatInlineMarkdown(#"$-0{,}37$"#)
    assertEq(decCell, "-0,37", "LaTeX decimal comma cell")

    let secondDeriv = LaTeXMathFormatter.render(#"f''(x)=\frac{e^{\frac1{x-1}}}{(x-1)^3}"#)
    assertTrue(!secondDeriv.contains("\\frac") && secondDeriv.contains("³") && secondDeriv.contains("1/(x-1)"), "Unbraced \\frac1{x-1} and ^3: \(secondDeriv)")

    let rangeLine = LaTeXMathFormatter.formatInlineMarkdown(#"$E(f)=(-\infty;0)\cup[e;+\infty)$"#)
    assertTrue(rangeLine.contains("∪") && rangeLine.contains("∞"), "Set union & infinity: \(rangeLine)")

    // 10d. Display math $$...$$ and SVG block parsing + sanitization
    let problem3Sample = [
        "$$f''(x)=\\frac{e^{\\frac1{x-1}}}{(x-1)^3}$$",
        "",
        "```svg",
        "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 560 440\"><script>alert(1)</script><line x1=\"0\" y1=\"0\" x2=\"10\" y2=\"10\" onclick=\"bad()\"/></svg>",
        "```",
    ].joined(separator: "\n")
    let p3Blocks = MarkdownBlockParser.parse(problem3Sample)
    assertEq(p3Blocks.count, 2, "Math block + SVG block count")
    if case .mathBlock(let latex) = p3Blocks[0] {
        assertTrue(latex.contains("\\frac"), "Math block preserves raw latex for renderer")
    } else { fail("Expected .mathBlock at index 0") }
    if case .svg(let rawSVG) = p3Blocks[1] {
        let sanitized = SVGHelper.sanitize(rawSVG)
        assertTrue(!sanitized.lowercased().contains("<script"), "SVG sanitizer strips script tags")
        assertTrue(!sanitized.lowercased().contains("onclick"), "SVG sanitizer strips event handlers")
        let ratio = SVGHelper.aspectRatio(of: rawSVG)
        assertTrue(abs(ratio - CGFloat(560.0 / 440.0)) < 0.01, "SVG viewBox aspect ratio")
    } else { fail("Expected .svg block at index 1") }

    // 10e. LaTeXToMathML conversion on publication formulas from rozvyazok.md
    let mlFrac = LaTeXToMathML.convert("\\frac4x + \\frac1{x-1}")
    assertTrue(mlFrac.contains("<mfrac>"), "LaTeXToMathML stacked fraction <mfrac>")
    assertTrue(mlFrac.contains("<mn>4</mn>") && mlFrac.contains("<mi>x</mi>"), "Unbraced \\frac4x parsed")

    let mlBoxed = LaTeXToMathML.convert("\\boxed{y = x + 1}")
    assertTrue(mlBoxed.contains("class=\"boxed\""), "LaTeXToMathML \\boxed class")

    let mlCases = LaTeXToMathML.convert("f(x) = \\begin{cases} x^2, & x \\ge 0 \\\\ -x, & x < 0 \\end{cases}")
    assertTrue(mlCases.contains("<mtable>") && mlCases.contains("<mtr>") && mlCases.contains("<mtd>"), "LaTeXToMathML \\begin{cases} -> <mtable>")

    let mlLim = LaTeXToMathML.convert("\\lim_{x \\to 0-0} \\frac{e^x}{x}")
    assertTrue(mlLim.contains("<munder>") && mlLim.contains("<mo>lim</mo>"), "LaTeXToMathML \\lim_{...} -> <munder>")

    let mlOverset = LaTeXToMathML.convert("\\lim_{x \\to 0} \\frac{\\sin x}{x} \\overset{Б-Л}{=} 1")
    assertTrue(mlOverset.contains("<mover>") && mlOverset.contains("Б-Л"), "LaTeXToMathML \\overset{Б-Л}{=} -> <mover>")

    // 10f. SignLineSpec.parse + MarkdownBlockParser ```signline block
    let signJSON = "{\"top_label\":\"f'(x)\",\"bottom_label\":\"f(x)\",\"points\":[{\"x\":\"-2\",\"open\":false,\"top\":\"max\"},{\"x\":\"0\",\"open\":true,\"top\":\"\"},{\"x\":\"2\",\"open\":false,\"top\":\"min\"}],\"intervals\":[{\"sign\":\"+\",\"arrow\":\"up\"},{\"sign\":\"-\",\"arrow\":\"down\"},{\"sign\":\"-\",\"arrow\":\"down\"},{\"sign\":\"+\",\"arrow\":\"up\"}]}"
    if let sl = SignLineSpec.parse(jsonString: signJSON) {
        assertEq(sl.topLabel, "f'(x)", "SignLine topLabel")
        assertEq(sl.bottomLabel, "f(x)", "SignLine bottomLabel")
        assertEq(sl.points.count, 3, "SignLine 3 points")
        assertEq(sl.points[1].open, true, "SignLine open discontinuity point")
        assertEq(sl.points[0].top, "max", "SignLine point top label")
        assertEq(sl.intervals.count, 4, "SignLine 4 intervals")
        assertEq(sl.intervals[0].arrow, "up", "SignLine interval arrow")
    } else {
        fail("SignLineSpec.parse failed on valid JSON")
    }

    let mdSign = "```signline\n" + signJSON + "\n```"
    let signBlocks = MarkdownBlockParser.parse(mdSign)
    assertEq(signBlocks.count, 1, "MarkdownBlockParser signline block count")
    if case .signLine(let parsedSL, _) = signBlocks[0] {
        assertEq(parsedSL.points.count, 3, "Parsed signLine block points")
    } else {
        fail("Expected .signLine block from ```signline fence")
    }

    // 10g. PlotSpec.parse with asymptotes (vertical + oblique) and open points
    let asymPlotJSON = "{\"title\":\"Дослідження\",\"x_min\":-6,\"x_max\":6,\"functions\":[{\"expr\":\"x + 4/x\",\"label\":\"y = x + 4/x\"}],\"asymptotes\":[{\"kind\":\"vertical\",\"x\":0,\"label\":\"x = 0\"},{\"kind\":\"oblique\",\"expr\":\"x\",\"label\":\"y = x\"}],\"points\":[{\"x\":0,\"y\":0,\"label\":\"розрив\",\"open\":true},{\"x\":2,\"y\":4,\"label\":\"min (2, 4)\",\"open\":false}]}"
    if let asymSpec = PlotSpec.parse(jsonString: asymPlotJSON) {
        assertEq(asymSpec.asymptotes.count, 2, "PlotSpec 2 asymptotes")
        assertEq(asymSpec.asymptotes[0].kind, "vertical", "PlotSpec vertical asymptote")
        assertEq(asymSpec.asymptotes[0].x, 0.0, "PlotSpec vertical asymptote x=0")
        assertEq(asymSpec.asymptotes[1].kind, "oblique", "PlotSpec oblique asymptote")
        assertEq(asymSpec.asymptotes[1].expr, "x", "PlotSpec oblique asymptote expr")
        assertEq(asymSpec.points.count, 2, "PlotSpec 2 points")
        assertEq(asymSpec.points[0].open, true, "PlotSpec open point true")
        assertEq(asymSpec.points[1].open, false, "PlotSpec closed point false")
    } else {
        fail("PlotSpec.parse failed on asymptotes + open points JSON")
    }
}

func runAsyncHTTPTests() async {
    let cfg = URLSessionConfiguration.ephemeral
    cfg.protocolClasses = [MockURLProtocol.self]
    let session = URLSession(configuration: cfg)
    let client = BrainClient(session: session)

    // 10. BrainClient.saveSkill handles HTTP 201 Created
    MockURLProtocol.handler = { req in
        assertEq(req.httpMethod, "POST", "saveSkill method")
        assertEq(req.url?.path, "/v1/skills", "saveSkill path")
        let payload = "{\"id\":\"created-201\",\"name\":\"My Skill\",\"description\":\"Desc\",\"content\":\"Body\",\"active\":true}".data(using: .utf8)!
        let resp = HTTPURLResponse(url: req.url!, statusCode: 201, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
        return (resp, payload)
    }
    do {
        let created = try await client.saveSkill(name: "My Skill", description: "Desc", content: "Body", active: true)
        assertEq(created.id, "created-201", "HTTP 201 Created skill id")
        assertEq(created.active, true, "HTTP 201 Created skill active")
    } catch {
        fail("saveSkill HTTP 201 failed: \(error)")
    }

    // 10b. Legacy v1 brain.py responses MUST be rejected (not fake success / silent empty list)
    MockURLProtocol.handler = { req in
        let payload = "{\"id\":\"brain\",\"object\":\"chat.completion\",\"choices\":[{\"message\":{\"content\":\"hi\"}}]}".data(using: .utf8)!
        let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
        return (resp, payload)
    }
    do {
        _ = try await client.saveSkill(name: "X", description: "", content: "Body", active: true)
        fail("Legacy v1 chat.completion response should have failed saveSkill!")
    } catch BrainClientError.httpError(let code, _) {
        assertEq(code, 426, "Legacy brain.py saveSkill mapped to 426")
    } catch {
        fail("Unexpected error for legacy saveSkill: \(error)")
    }

    MockURLProtocol.handler = { req in
        let payload = "{\"ok\":true,\"model\":\"haiku\"}".data(using: .utf8)!
        let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
        return (resp, payload)
    }
    do {
        _ = try await client.getSkills()
        fail("Legacy v1 GET /v1/skills response should have failed!")
    } catch BrainClientError.httpError(let code, _) {
        assertEq(code, 426, "Legacy brain.py getSkills mapped to 426")
    } catch {
        fail("Unexpected error for legacy getSkills: \(error)")
    }

    // 10c. streamHint: SSE deltas are delivered incrementally and accumulated
    MockURLProtocol.handler = { req in
        assertEq(req.url?.path, "/v1/chat/completions", "streamHint path")
        assertEq(req.value(forHTTPHeaderField: "Accept"), "text/event-stream", "streamHint Accept header")
        let sent = (try? JSONSerialization.jsonObject(with: bodyData(req))) as? [String: Any]
        assertEq(sent?["stream"] as? Bool, true, "streamHint sends stream:true")
        let sse = [
            "data: {\"choices\":[{\"delta\":{\"role\":\"assistant\"}}]}", "",
            ": keepalive", "",
            "data: {\"choices\":[{\"delta\":{\"content\":\"Прив\"}}]}", "",
            "data: {\"choices\":[{\"delta\":{\"content\":\"іт\"}}]}", "",
            "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}", "",
            "data: [DONE]", "",
        ].joined(separator: "\n")
        let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "text/event-stream"])!
        return (resp, sse.data(using: .utf8)!)
    }
    do {
        let box = DeltaBox()
        let full = try await client.streamHint(messages: [["role": "user", "content": "hi"]], onDelta: { box.add($0) })
        assertEq(full, "Привіт", "streamHint accumulated text")
        assertEq(box.items, ["Прив", "іт"], "streamHint per-token deltas")
    } catch {
        fail("streamHint failed: \(error)")
    }

    // 10d. streamHint: non-200 JSON error -> descriptive BrainClientError.httpError
    MockURLProtocol.handler = { req in
        let resp = HTTPURLResponse(url: req.url!, statusCode: 502, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
        return (resp, "{\"error\":{\"message\":\"CLI exploded\"}}".data(using: .utf8)!)
    }
    do {
        _ = try await client.streamHint(messages: [["role": "user", "content": "hi"]], onDelta: { _ in })
        fail("streamHint non-200 should throw")
    } catch BrainClientError.httpError(let code, let msg) {
        assertEq(code, 502, "streamHint error code")
        assertEq(msg, "CLI exploded", "streamHint error message")
    } catch {
        fail("Unexpected streamHint error: \(error)")
    }

    // 10e. testConnection(candidate:) posts {"config": ...} and parses ok/error/hint/latency_ms
    MockURLProtocol.handler = { req in
        assertEq(req.httpMethod, "POST", "test method")
        assertEq(req.url?.path, "/v1/test", "test path")
        let sent = (try? JSONSerialization.jsonObject(with: bodyData(req))) as? [String: Any]
        let cand = sent?["config"] as? [String: Any]
        assertEq(cand?["stt_provider"] as? String, "deepgram", "candidate payload carried in config")
        let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
        return (resp, "{\"ok\":false,\"error\":\"bad key\",\"hint\":\"перевір ключ\",\"latency_ms\":12}".data(using: .utf8)!)
    }
    let candidate = BrainConfigUpdate(config: BrainConfig.parse(["stt_provider": "deepgram"]))
    let failed = await client.testConnection(candidate: candidate)
    assertEq(failed.ok, false, "test failure ok=false")
    assertEq(failed.message, "bad key", "test failure message")
    assertEq(failed.hint, "перевір ключ", "test failure hint")
    assertEq(failed.latencyMs, 12, "test failure latency")
    MockURLProtocol.handler = { req in
        let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
        return (resp, "{\"ok\":true,\"reply\":\"pong\",\"latency_ms\":321}".data(using: .utf8)!)
    }
    let passed = await client.testConnection(candidate: candidate)
    assertEq(passed.ok, true, "test success ok")
    assertEq(passed.message, "pong", "test success reply")
    assertEq(passed.latencyMs, 321, "test success latency")

    // 10f. transcribe(language:) sends a `language` form field only for explicit languages
    MockURLProtocol.handler = { req in
        let body = String(data: bodyData(req), encoding: .isoLatin1) ?? ""
        assertTrue(body.contains("name=\"language\"\r\n\r\nuk"), "language=uk form field present")
        let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
        return (resp, "{\"text\":\"Привіт світе\"}".data(using: .utf8)!)
    }
    if case .text(let t) = await client.transcribe(wav: Data([0, 1, 2, 3]), language: "uk") {
        assertEq(t, "Привіт світе", "transcribe uk text")
    } else { fail("transcribe(language: uk) failed") }
    MockURLProtocol.handler = { req in
        let body = String(data: bodyData(req), encoding: .isoLatin1) ?? ""
        assertTrue(!body.contains("name=\"language\""), "auto language omits form field")
        let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
        return (resp, "{\"text\":\"Hello there\"}".data(using: .utf8)!)
    }
    if case .text(let t) = await client.transcribe(wav: Data([0, 1, 2, 3])) {
        assertEq(t, "Hello there", "transcribe auto text")
    } else { fail("transcribe(auto) failed") }

    // 11. BrainClient distinguishes URLError.timedOut (504) from offline
    MockURLProtocol.handler = { _ in
        throw URLError(.timedOut)
    }
    do {
        _ = try await client.getSkills()
        fail("Expected timeout error")
    } catch BrainClientError.httpError(let code, _) {
        assertEq(code, 504, "Timeout mapped to 504 httpError, not offline")
    } catch {
        fail("Unexpected error for timeout: \(error)")
    }

    MockURLProtocol.handler = { _ in
        throw URLError(.cannotConnectToHost)
    }
    do {
        _ = try await client.getSkills()
        fail("Expected offline error")
    } catch BrainClientError.offline(_) {
        // Expected
    } catch {
        fail("Unexpected error for offline: \(error)")
    }
}

func runDocumentExtractorTests() {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent("doc-extract-\(UUID().uuidString)")
    try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: dir) }

    // .md / .txt whitespace normalization
    let md = dir.appendingPathComponent("cv.md")
    try! "  # Den\r\n\r\n\r\n\r\nSwift  \n\n\n\nGo\n ".write(to: md, atomically: true, encoding: .utf8)
    let mdDoc = try! DocumentTextExtractor.extract(from: md)
    assertEq(mdDoc.text, "# Den\n\nSwift\n\nGo", "md normalization")
    assertTrue(!mdDoc.truncated && !mdDoc.usedOCR, "md flags")
    let txt = dir.appendingPathComponent("a.txt")
    try! "Hello CV".write(to: txt, atomically: true, encoding: .utf8)
    assertEq(try! DocumentTextExtractor.extract(from: txt).text, "Hello CV", "txt extraction")

    // .rtf and .docx via textutil
    func textutil(_ args: [String]) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/textutil")
        p.arguments = args
        try! p.run(); p.waitUntilExit()
        assertEq(p.terminationStatus, 0, "textutil \(args)")
    }
    for ext in ["rtf", "docx"] {
        let out = dir.appendingPathComponent("doc.\(ext)")
        textutil(["-convert", ext, "-output", out.path, txt.path])
        let d = try! DocumentTextExtractor.extract(from: out)
        assertTrue(d.text.contains("Hello CV"), "\(ext) extraction got: \(d.text)")
    }

    // real PDF with CoreGraphics text
    let pdfURL = dir.appendingPathComponent("cv.pdf")
    var box = CGRect(x: 0, y: 0, width: 612, height: 792)
    let ctx = CGContext(pdfURL as CFURL, mediaBox: &box, nil)!
    ctx.beginPDFPage(nil)
    let attr = NSAttributedString(string: "Senior Swift Engineer with ten years of experience in macOS development",
                                  attributes: [.font: CTFontCreateWithName("Helvetica" as CFString, 14, nil)])
    let line = CTLineCreateWithAttributedString(attr)
    ctx.textPosition = CGPoint(x: 40, y: 700)
    CTLineDraw(line, ctx)
    ctx.endPDFPage()
    ctx.closePDF()
    let pdfDoc = try! DocumentTextExtractor.extract(from: pdfURL)
    assertTrue(pdfDoc.text.contains("Senior Swift Engineer"), "pdf extraction got: \(pdfDoc.text)")
    assertTrue(!pdfDoc.usedOCR, "pdf should not need OCR")

    // truncation
    let big = dir.appendingPathComponent("big.txt")
    try! String(repeating: "abcde ", count: 100).write(to: big, atomically: true, encoding: .utf8)
    let t = try! DocumentTextExtractor.extract(from: big, maxChars: 50)
    assertTrue(t.truncated, "truncated flag")
    assertEq(t.originalCharCount, 599, "original char count")
    assertTrue(t.text.count <= 50, "truncated length")

    // unsupported
    let exe = dir.appendingPathComponent("x.exe")
    try! "MZ".write(to: exe, atomically: true, encoding: .utf8)
    do { _ = try DocumentTextExtractor.extract(from: exe); fail("exe should throw") } catch {}
    let png = dir.appendingPathComponent("x.png")
    try! "x".write(to: png, atomically: true, encoding: .utf8)
    do { _ = try DocumentTextExtractor.extract(from: png); fail("png should throw") } catch {}
}

@main
struct SwiftLogicTestMain {
    static func main() async {
        runSyncTests()
        runDocumentExtractorTests()
        await runAsyncHTTPTests()
        print("ALL_SWIFT_TESTS_PASSED")
    }
}
"""


if __name__ == "__main__":
    unittest.main(verbosity=2)
