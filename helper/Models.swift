// Data models, provider presets, and HTTP client for local Brain (:8787) and STT (:8786).
import Foundation
import PDFKit
import Vision
import UniformTypeIdentifiers

// MARK: - Document import (CV / JD)

struct ExtractedDocument: Equatable {
    let filename: String
    let text: String
    let originalCharCount: Int
    let truncated: Bool
    let usedOCR: Bool
}

enum DocumentTextExtractor {
    static let textutilExtensions: Set<String> = ["docx", "doc", "rtf", "rtfd", "odt", "html", "htm"]
    static let plainExtensions: Set<String> = ["txt", "md", "markdown", "json", "yaml", "yml", "csv"]
    static let supportedExtensions: Set<String> =
        textutilExtensions.union(plainExtensions).union(["pdf"])

    static let supportedUTTypes: [UTType] = supportedExtensions.sorted().compactMap { UTType(filenameExtension: $0) }

    static func extract(from url: URL, maxChars: Int = 12_000) throws -> ExtractedDocument {
        let ext = url.pathExtension.lowercased()
        guard supportedExtensions.contains(ext) else {
            throw NSError(domain: "DocumentTextExtractor", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Непідтримуваний формат «.\(ext)». Підтримуються: PDF, DOCX, DOC, RTF, ODT, HTML, TXT, MD."
            ])
        }
        var raw = ""
        var ocr = false
        if ext == "pdf" {
            guard let doc = PDFDocument(url: url) else {
                throw failure(url)
            }
            var parts: [String] = []
            for i in 0..<doc.pageCount {
                if let s = doc.page(at: i)?.string { parts.append(s) }
            }
            raw = parts.joined(separator: "\n\n")
            if raw.trimmingCharacters(in: .whitespacesAndNewlines).count < 40 && doc.pageCount > 0 {
                let o = ocrPDF(doc)
                if !o.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    raw = o
                    ocr = true
                }
            }
        } else if textutilExtensions.contains(ext) {
            raw = try runTextutil(url)
        } else {
            let data = try Data(contentsOf: url)
            if let s = String(data: data, encoding: .utf8) {
                raw = s
            } else if let s = String(data: data, encoding: .windowsCP1251) {
                raw = s
            } else {
                raw = String(data: data, encoding: .isoLatin1) ?? ""
            }
        }
        let cleaned = normalize(raw)
        if cleaned.isEmpty { throw failure(url) }
        let total = cleaned.count
        let text = total > maxChars
            ? String(cleaned.prefix(maxChars)).trimmingCharacters(in: .whitespacesAndNewlines)
            : cleaned
        return ExtractedDocument(filename: url.lastPathComponent, text: text,
                                 originalCharCount: total, truncated: total > maxChars, usedOCR: ocr)
    }

    private static func failure(_ url: URL) -> NSError {
        NSError(domain: "DocumentTextExtractor", code: 2, userInfo: [
            NSLocalizedDescriptionKey: "Не вдалося витягти текст із файлу «\(url.lastPathComponent)». Файл порожній, пошкоджений або захищений."
        ])
    }

    private static func normalize(_ s: String) -> String {
        var t = s.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        t = t.replacingOccurrences(of: "\u{00A0}", with: " ")
        t = t.replacingOccurrences(of: "[ \\t]+\\n", with: "\n", options: .regularExpression)
        t = t.replacingOccurrences(of: "\\n{3,}", with: "\n\n", options: .regularExpression)
        return t.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func runTextutil(_ url: URL) throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/textutil")
        p.arguments = ["-convert", "txt", "-stdout", url.path]
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        try p.run()
        // Drain stderr concurrently to avoid pipe deadlock.
        let errBox = DataBox()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global().async {
            errBox.data = err.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        group.wait()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else {
            throw failure(url)
        }
        return String(data: data, encoding: .utf8) ?? ""
    }

    private final class DataBox: @unchecked Sendable { var data = Data() }

    private static func ocrPDF(_ doc: PDFDocument) -> String {
        var pages: [String] = []
        for i in 0..<min(doc.pageCount, 6) {
            guard let page = doc.page(at: i) else { continue }
            let img = page.thumbnail(of: CGSize(width: 1600, height: 2200), for: .mediaBox)
            guard let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) else { continue }
            let req = VNRecognizeTextRequest()
            req.recognitionLevel = .accurate
            req.recognitionLanguages = ["uk-UA", "en-US"]
            req.usesLanguageCorrection = true
            let handler = VNImageRequestHandler(cgImage: cg, options: [:])
            do { try handler.perform([req]) } catch { continue }
            let lines = (req.results ?? []).compactMap { $0.topCandidates(1).first?.string }
            pages.append(lines.joined(separator: "\n"))
        }
        return pages.joined(separator: "\n\n")
    }
}

// MARK: - Transcript & Hints

struct Line: Identifiable, Equatable {
    let id = UUID()
    let text: String
    let isHint: Bool
    let timestamp: Date = Date()
}

struct HintItem: Identifiable, Equatable {
    let id = UUID()
    var text: String
    let timestamp: Date = Date()
}

enum TranscribeResult {
    case text(String)
    case empty
    case error(String)
}

// MARK: - Structured Speaker-Tagged Transcript

enum SpeakerRole: String, Codable {
    case interviewer
    case me
    case system
}

struct TranscriptItem: Identifiable, Equatable {
    let id: UUID
    let speaker: SpeakerRole
    let text: String
    let timestamp: Date

    init(id: UUID = UUID(), speaker: SpeakerRole, text: String, timestamp: Date = Date()) {
        self.id = id
        self.speaker = speaker
        self.text = text
        self.timestamp = timestamp
    }
}

enum TranscriptFormatter {
    static func label(for role: SpeakerRole) -> String {
        switch role {
        case .interviewer: return "[Співрозмовник]"
        case .me: return "[Я]"
        case .system: return "[Система]"
        }
    }

    /// Last `limit` turns, one per line, each prefixed with an explicit speaker label.
    static func format(_ items: [TranscriptItem], limit: Int = 12) -> String {
        items.suffix(limit)
            .map { "\(label(for: $0.speaker)): \($0.text)" }
            .joined(separator: "\n")
    }
}

/// Intent heuristics for text spoken into the microphone (user's own questions).
enum MicIntent {
    /// Question/imperative openers. Only honoured as the FIRST word (or the first word after a
    /// leading filler such as "а"/"ну"/"so"), never mid-sentence ("думаю, що…", "так як я казав…").
    private static let questionStarters: Set<String> = [
        "що", "як", "чому", "навіщо", "коли", "де", "хто", "чи", "який", "яка", "яке", "які", "чим",
        "скільки", "розкажи", "розкажіть", "поясни", "поясніть", "назви", "опиши", "опишіть", "порівняй",
        "what", "how", "why", "when", "where", "which", "who", "explain", "describe", "compare", "tell",
        "can", "could", "would", "do", "does", "is", "are",
        "что", "как", "почему", "зачем", "расскажи", "расскажите", "объясни", "объясните",
    ]
    private static let leadingFillers: Set<String> = [
        "а", "ну", "і", "й", "та", "але", "тоді", "so", "and", "but", "okay", "ok", "well", "then",
    ]
    private static let imperativeRegex = try! NSRegularExpression(
        pattern: #"(поясни|поясніть|розкажи|розкажіть|опиши|опишіть|порівняй|що таке|як працює|what is|what's|how does|how do|explain|describe|compare|tell me|объясни|расскажи)"#,
        options: [.caseInsensitive]
    )

    static func looksLikeQuestion(_ t: String) -> Bool {
        if t.contains("?") { return true }
        let words = t.lowercased()
            .split(whereSeparator: { !($0.isLetter || $0 == "'") })
            .prefix(2)
            .map(String.init)
        guard let first = words.first else { return false }
        if questionStarters.contains(first) { return true }
        if leadingFillers.contains(first), words.count > 1, questionStarters.contains(words[1]) { return true }
        return false
    }

    /// True if a mic utterance should be auto-answered by the LLM.
    static func shouldAutoAnswer(_ t: String) -> Bool {
        let words = t.split(whereSeparator: \.isWhitespace).count
        if looksLikeQuestion(t) && words >= 2 { return true }
        guard words >= 4 else { return false }
        let range = NSRange(t.startIndex..<t.endIndex, in: t)
        return imperativeRegex.firstMatch(in: t, options: [], range: range) != nil
    }
}

// MARK: - SSE parsing (OpenAI-compatible chat.completion.chunk)

enum SSEParser {
    private static func payload(_ line: String) -> String? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("data:") else { return nil }
        return String(trimmed.dropFirst(5)).trimmingCharacters(in: .whitespaces)
    }

    static func isDone(_ line: String) -> Bool {
        payload(line) == "[DONE]"
    }

    /// Returns the non-empty `choices[0].delta.content` of a `data: {...}` line, else nil.
    static func extractDelta(from line: String) -> String? {
        guard let p = payload(line), !p.isEmpty, p != "[DONE]",
              let data = p.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = obj["choices"] as? [[String: Any]],
              let delta = choices.first?["delta"] as? [String: Any],
              let content = delta["content"] as? String,
              !content.isEmpty else { return nil }
        return content
    }

    /// Returns the message of a mid-stream `data: {"error": {...}}` frame, else nil.
    static func extractError(from line: String) -> String? {
        guard let p = payload(line), !p.isEmpty, p != "[DONE]",
              let data = p.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let err = obj["error"] else { return nil }
        if let e = err as? [String: Any], let m = e["message"] as? String { return m }
        if let s = err as? String { return s }
        return "Помилка стрімінгу"
    }
}

// MARK: - Provider Presets

enum AIMode: String, CaseIterable, Identifiable {
    case cli
    case api

    var id: String { rawValue }

    var title: String {
        switch self {
        case .cli: return "Локально"
        case .api: return "Через API"
        }
    }
}

// MARK: - Local Engines (CLI Agents & Local Servers)

enum LocalEngineKind: String, CaseIterable, Codable, Identifiable {
    case cli
    case server

    var id: String { rawValue }

    var title: String {
        switch self {
        case .cli: return "CLI-агенти"
        case .server: return "Локальні сервери"
        }
    }
}

struct LocalEngineInfo: Identifiable, Codable, Equatable {
    let id: String
    let name: String
    let kind: LocalEngineKind
    let available: Bool
    let binPath: String
    let defaultURL: String
    let defaultModel: String
    let installHint: String
    let models: [String]

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case kind
        case available
        case binPath = "bin_path"
        case defaultURL = "default_url"
        case defaultModel = "default_model"
        case installHint = "install_hint"
        case models
    }

    init(
        id: String,
        name: String,
        kind: LocalEngineKind,
        available: Bool = false,
        binPath: String = "",
        defaultURL: String = "",
        defaultModel: String = "",
        installHint: String = "",
        models: [String] = []
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.available = available
        self.binPath = binPath
        self.defaultURL = defaultURL
        self.defaultModel = defaultModel
        self.installHint = installHint
        self.models = models
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? id
        let rawKind = try c.decodeIfPresent(String.self, forKey: .kind) ?? "cli"
        kind = LocalEngineKind(rawValue: rawKind.lowercased()) ?? .cli
        available = try c.decodeIfPresent(Bool.self, forKey: .available) ?? false
        binPath = try c.decodeIfPresent(String.self, forKey: .binPath) ?? ""
        defaultURL = try c.decodeIfPresent(String.self, forKey: .defaultURL) ?? ""
        defaultModel = try c.decodeIfPresent(String.self, forKey: .defaultModel) ?? ""
        installHint = try c.decodeIfPresent(String.self, forKey: .installHint) ?? ""
        models = try c.decodeIfPresent([String].self, forKey: .models) ?? []
    }

    static let fallbackPresets: [LocalEngineInfo] = [
        LocalEngineInfo(
            id: "claude",
            name: "Claude Code",
            kind: .cli,
            available: BrainConfig.localCLIAvailable("claude"),
            defaultModel: "haiku",
            installHint: "npm i -g @anthropic-ai/claude-code"
        ),
        LocalEngineInfo(
            id: "antigravity",
            name: "Antigravity (agy)",
            kind: .cli,
            available: BrainConfig.localCLIAvailable("agy"),
            installHint: "brew install --cask antigravity"
        ),
        LocalEngineInfo(
            id: "gemini",
            name: "Gemini CLI",
            kind: .cli,
            available: BrainConfig.localCLIAvailable("gemini"),
            installHint: "npm i -g @google/gemini-cli"
        ),
        LocalEngineInfo(
            id: "qwen",
            name: "Qwen Code",
            kind: .cli,
            available: BrainConfig.localCLIAvailable("qwen"),
            installHint: "npm i -g @qwen-code/qwen-code"
        ),
        LocalEngineInfo(
            id: "codex",
            name: "OpenAI Codex",
            kind: .cli,
            available: BrainConfig.localCLIAvailable("codex"),
            installHint: "npm i -g @openai/codex"
        ),
        LocalEngineInfo(
            id: "custom_cli",
            name: "Власний CLI",
            kind: .cli,
            available: true,
            installHint: "my-agent -p \"{prompt}\""
        ),
        LocalEngineInfo(
            id: "ollama",
            name: "Ollama",
            kind: .server,
            defaultURL: "http://127.0.0.1:11434/v1",
            defaultModel: "qwen2.5:7b",
            installHint: "brew install ollama && ollama serve"
        ),
        LocalEngineInfo(
            id: "lmstudio",
            name: "LM Studio",
            kind: .server,
            defaultURL: "http://127.0.0.1:1234/v1",
            installHint: "Відкрий LM Studio → Developer → Start Server (порт 1234)"
        ),
        LocalEngineInfo(
            id: "llamacpp",
            name: "llama.cpp",
            kind: .server,
            defaultURL: "http://127.0.0.1:8080/v1",
            installHint: "llama-server -m model.gguf --port 8080"
        ),
        LocalEngineInfo(
            id: "mlx",
            name: "MLX Server",
            kind: .server,
            defaultURL: "http://127.0.0.1:8080/v1",
            installHint: "mlx_lm.server --model mlx-community/Qwen2.5-7B-Instruct-4bit --port 8080"
        ),
        LocalEngineInfo(
            id: "custom_local",
            name: "Власний сервер",
            kind: .server,
            defaultURL: "http://127.0.0.1:8000/v1",
            installHint: "Запусти локальний OpenAI-сумісний сервер та вкажи його Base URL"
        ),
    ]

    static func find(_ id: String, in list: [LocalEngineInfo] = fallbackPresets) -> LocalEngineInfo {
        list.first { $0.id.lowercased() == id.lowercased() }
            ?? fallbackPresets.first { $0.id.lowercased() == id.lowercased() }
            ?? list.first
            ?? fallbackPresets[0]
    }

    /// Discovered models first, else the engine's own list, else fallback presets for `claude`.
    static func suggestedModels(for engine: LocalEngineInfo, discovered: [String] = []) -> [String] {
        if !discovered.isEmpty { return discovered }
        if !engine.models.isEmpty { return engine.models }
        if engine.id == "claude" { return BrainConfig.cliModelPresets }
        return []
    }
}

struct ProviderPreset: Identifiable, Equatable {
    let id: String
    let name: String
    let baseURL: String
    let defaultModel: String
    let portalURL: URL?

    static let all: [ProviderPreset] = [
        ProviderPreset(
            id: "deepseek",
            name: "DeepSeek",
            baseURL: "https://api.deepseek.com/v1",
            defaultModel: "deepseek-chat",
            portalURL: URL(string: "https://platform.deepseek.com")
        ),
        ProviderPreset(
            id: "openai",
            name: "OpenAI",
            baseURL: "https://api.openai.com/v1",
            defaultModel: "gpt-4o-mini",
            portalURL: URL(string: "https://platform.openai.com/api-keys")
        ),
        ProviderPreset(
            id: "openrouter",
            name: "OpenRouter",
            baseURL: "https://openrouter.ai/api/v1",
            defaultModel: "openai/gpt-4o-mini",
            portalURL: URL(string: "https://openrouter.ai/settings/keys")
        ),
        ProviderPreset(
            id: "anthropic",
            name: "Anthropic",
            baseURL: "https://api.anthropic.com/v1",
            defaultModel: "claude-3-5-haiku-latest",
            portalURL: URL(string: "https://console.anthropic.com")
        ),
        ProviderPreset(
            id: "gemini",
            name: "Gemini",
            baseURL: "https://generativelanguage.googleapis.com/v1beta/openai",
            defaultModel: "gemini-2.5-flash",
            portalURL: URL(string: "https://aistudio.google.com/app/apikey")
        ),
        ProviderPreset(
            id: "custom",
            name: "Custom",
            baseURL: "",
            defaultModel: "",
            portalURL: nil
        ),
    ]

    static func find(_ id: String) -> ProviderPreset {
        all.first { $0.id.lowercased() == id.lowercased() } ?? all[0]
    }
}

// MARK: - Brain Config & Skills DTOs

struct BrainConfig: Equatable {
    var mode: AIMode = .cli
    var localEngine: String = "claude"
    var cliBin: String = ""
    var cliModel: String = "haiku"
    var customCLICmd: String = ""
    var localBaseURL: String = ""
    var localModel: String = ""
    var cliAvailable: Bool = false
    var provider: String = "deepseek"
    var apiBaseURL: String = ProviderPreset.find("deepseek").baseURL
    var apiModel: String = ProviderPreset.find("deepseek").defaultModel
    var hasAPIKey: Bool = false
    var apiKeyMasked: String = ""
    var onboardingDone: Bool = false
    var userResume: String = ""
    var jobDescription: String = ""
    var sttProvider: String = "local"          // "local" | "deepgram"
    var sttLanguage: String = "auto"           // "auto" | "uk" | "en"
    var micMode: String = "qa_and_commands"    // "qa_and_commands" | "commands_only"
    var deepgramKeySet: Bool = false
    var deepgramKeyHint: String = ""

    static let cliModelPresets = ["haiku", "sonnet", "opus"]

    func activeSummary(engines: [LocalEngineInfo] = LocalEngineInfo.fallbackPresets) -> String {
        switch mode {
        case .cli:
            let engine = LocalEngineInfo.find(localEngine, in: engines)
            switch engine.kind {
            case .server:
                let model = localModel.trimmingCharacters(in: .whitespacesAndNewlines)
                let resolved = model.isEmpty ? engine.defaultModel : model
                return resolved.isEmpty ? engine.name : "\(engine.name) • \(resolved)"
            case .cli:
                let model = cliModel.trimmingCharacters(in: .whitespacesAndNewlines)
                let resolved = model.isEmpty ? engine.defaultModel : model
                return resolved.isEmpty ? engine.name : "\(engine.name) • \(resolved)"
            }
        case .api:
            let preset = ProviderPreset.find(provider)
            let model = apiModel.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolved = model.isEmpty ? preset.defaultModel : model
            return resolved.isEmpty ? preset.name : "\(preset.name) • \(resolved)"
        }
    }

    var activeBadgeText: String {
        activeSummary()
    }

    static func parse(_ dict: [String: Any]) -> BrainConfig {
        var cfg = BrainConfig()
        let rawMode = (dict["mode"] as? String)?.lowercased() ?? "cli"
        cfg.mode = AIMode(rawValue: rawMode) ?? .cli

        if let engine = dict["local_engine"] as? String, !engine.isEmpty {
            cfg.localEngine = engine.lowercased()
        }

        if let bin = (dict["cli_bin"] as? String) ?? (dict["cli_command"] as? String) ?? (dict["cli"] as? String) {
            cfg.cliBin = bin.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let cm = dict["cli_model"] as? String {
            cfg.cliModel = cm.trimmingCharacters(in: .whitespacesAndNewlines)
        } else if cfg.mode == .cli, cfg.localEngine == "claude", let m = dict["model"] as? String, !m.isEmpty {
            cfg.cliModel = m
        }

        if let customCmd = dict["custom_cli_cmd"] as? String {
            cfg.customCLICmd = customCmd
        }
        if let localURL = dict["local_base_url"] as? String {
            cfg.localBaseURL = localURL.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let localMod = dict["local_model"] as? String {
            cfg.localModel = localMod.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let engineInfo = LocalEngineInfo.find(cfg.localEngine)
        if engineInfo.kind == .server, cfg.localBaseURL.isEmpty, !engineInfo.defaultURL.isEmpty {
            cfg.localBaseURL = engineInfo.defaultURL
        }

        if let avail = dict["cli_available"] as? Bool {
            cfg.cliAvailable = avail
        } else {
            let probeBin = cfg.cliBin.isEmpty ? (cfg.localEngine == "antigravity" ? "agy" : cfg.localEngine) : cfg.cliBin
            cfg.cliAvailable = Self.localCLIAvailable(probeBin)
        }

        if let prov = (dict["api_provider"] as? String) ?? (dict["provider"] as? String), !prov.isEmpty {
            cfg.provider = prov.lowercased()
        }
        let preset = ProviderPreset.find(cfg.provider)

        if let base = (dict["api_base_url"] as? String) ?? (dict["base_url"] as? String), !base.isEmpty {
            cfg.apiBaseURL = base
        } else if cfg.provider != "custom" {
            cfg.apiBaseURL = preset.baseURL
        }

        if let am = (dict["api_model"] as? String), !am.isEmpty {
            cfg.apiModel = am
        } else if cfg.mode == .api, let m = dict["model"] as? String, !m.isEmpty {
            cfg.apiModel = m
        } else if cfg.provider != "custom" {
            cfg.apiModel = preset.defaultModel
        }

        let masked = (dict["api_key_hint"] as? String)
            ?? (dict["api_key_masked"] as? String)
            ?? (dict["api_key_preview"] as? String)
            ?? ((dict["api_key_last4"] as? String).map { $0.isEmpty ? "" : "...\($0)" })
            ?? ""
        cfg.apiKeyMasked = masked
        cfg.hasAPIKey = (dict["api_key_set"] as? Bool)
            ?? (dict["has_api_key"] as? Bool)
            ?? !masked.isEmpty

        if let done = dict["onboarding_done"] as? Bool {
            cfg.onboardingDone = done
        }

        if let v = dict["user_resume"] as? String { cfg.userResume = v }
        if let v = dict["job_description"] as? String { cfg.jobDescription = v }
        if let v = (dict["stt_provider"] as? String)?.lowercased(), ["local", "deepgram"].contains(v) {
            cfg.sttProvider = v
        }
        if let v = (dict["stt_language"] as? String)?.lowercased(), ["auto", "uk", "en"].contains(v) {
            cfg.sttLanguage = v
        }
        if let v = (dict["mic_mode"] as? String)?.lowercased(), ["qa_and_commands", "commands_only"].contains(v) {
            cfg.micMode = v
        }
        cfg.deepgramKeyHint = (dict["deepgram_key_hint"] as? String) ?? ""
        cfg.deepgramKeySet = (dict["deepgram_key_set"] as? Bool) ?? !cfg.deepgramKeyHint.isEmpty
        return cfg
    }

    static func localCLIAvailable(_ binary: String) -> Bool {
        let trimmed = binary.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let expanded = (trimmed as NSString).expandingTildeInPath
        let fm = FileManager.default
        if expanded.contains("/") {
            return fm.isExecutableFile(atPath: expanded)
        }
        let searchPaths = [
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "/usr/bin",
            NSHomeDirectory() + "/.local/bin",
            NSHomeDirectory() + "/.npm-global/bin",
        ]
        for dir in searchPaths {
            if fm.isExecutableFile(atPath: "\(dir)/\(expanded)") {
                return true
            }
        }
        return false
    }
}

struct BrainConfigUpdate {
    let mode: AIMode
    let localEngine: String
    let cliBin: String
    let cliModel: String
    let customCLICmd: String
    let localBaseURL: String
    let localModel: String
    let apiProvider: String
    let apiBaseURL: String
    let apiModel: String
    let onboardingDone: Bool
    let newAPIKey: String?
    let clearAPIKey: Bool
    let userResume: String
    let jobDescription: String
    let sttProvider: String
    let sttLanguage: String
    let micMode: String
    let deepgramApiKey: String?
    let clearDeepgramApiKey: Bool?

    init(
        config: BrainConfig,
        newAPIKey: String? = nil,
        clearAPIKey: Bool = false,
        deepgramApiKey: String? = nil,
        clearDeepgramApiKey: Bool? = nil
    ) {
        self.userResume = config.userResume
        self.jobDescription = config.jobDescription
        self.sttProvider = config.sttProvider
        self.sttLanguage = config.sttLanguage
        self.micMode = config.micMode
        self.deepgramApiKey = deepgramApiKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.clearDeepgramApiKey = clearDeepgramApiKey
        self.mode = config.mode
        self.localEngine = config.localEngine
        self.cliBin = config.cliBin.trimmingCharacters(in: .whitespacesAndNewlines)
        self.cliModel = config.cliModel.trimmingCharacters(in: .whitespacesAndNewlines)
        self.customCLICmd = config.customCLICmd.trimmingCharacters(in: .whitespacesAndNewlines)
        self.localBaseURL = config.localBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        self.localModel = config.localModel.trimmingCharacters(in: .whitespacesAndNewlines)
        self.apiProvider = config.provider
        self.apiBaseURL = config.apiBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        self.apiModel = config.apiModel.trimmingCharacters(in: .whitespacesAndNewlines)
        self.onboardingDone = config.onboardingDone
        self.newAPIKey = newAPIKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.clearAPIKey = clearAPIKey
    }

    func toPayload() -> [String: Any] {
        var payload: [String: Any] = [
            "mode": mode.rawValue,
            "local_engine": localEngine,
            "cli_bin": cliBin,
            "cli_model": cliModel,
            "custom_cli_cmd": customCLICmd,
            "local_base_url": localBaseURL,
            "local_model": localModel,
            "api_provider": apiProvider,
            "api_base_url": apiBaseURL,
            "api_model": apiModel,
            "onboarding_done": onboardingDone,
            "user_resume": userResume,
            "job_description": jobDescription,
            "stt_provider": sttProvider,
            "stt_language": sttLanguage,
            "mic_mode": micMode,
        ]
        if clearAPIKey {
            payload["clear_api_key"] = true
        } else if let key = newAPIKey, !key.isEmpty {
            payload["api_key"] = key
        }
        if clearDeepgramApiKey == true {
            payload["clear_deepgram_api_key"] = true
        } else if let key = deepgramApiKey, !key.isEmpty {
            payload["deepgram_api_key"] = key
        }
        return payload
    }
}

struct SkillItem: Identifiable, Equatable {
    let id: String
    var name: String
    var description: String
    var content: String
    var active: Bool

    var shortSummary: String {
        let trimmedDesc = description.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedDesc.isEmpty { return trimmedDesc }
        let body = Self.stripFrontmatter(content)
        let firstLine = body
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty } ?? ""
        let cleaned = firstLine.trimmingCharacters(in: CharacterSet(charactersIn: "#-* "))
        return cleaned.isEmpty ? "Без опису" : cleaned
    }

    static func stripFrontmatter(_ text: String) -> String {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.components(separatedBy: "\n")
        guard lines.first?.trimmingCharacters(in: .whitespaces) == "---" else {
            return normalized
        }
        for idx in 1..<lines.count {
            if lines[idx].trimmingCharacters(in: .whitespaces) == "---" {
                return lines[(idx + 1)...].joined(separator: "\n")
            }
        }
        return normalized
    }

    static func parse(_ dict: [String: Any]) -> SkillItem? {
        if dict["choices"] != nil || (dict["object"] as? String) == "chat.completion" {
            return nil
        }
        let id = (dict["id"] as? String) ?? (dict["slug"] as? String) ?? (dict["name"] as? String)
        guard let validId = id, !validId.isEmpty else { return nil }
        guard let content = (dict["content"] as? String)
            ?? (dict["body"] as? String)
            ?? (dict["prompt"] as? String) else {
            return nil
        }
        let name = (dict["name"] as? String) ?? (dict["title"] as? String) ?? validId
        let desc = (dict["description"] as? String) ?? (dict["summary"] as? String) ?? ""
        let active = (dict["active"] as? Bool) ?? (dict["enabled"] as? Bool) ?? false
        return SkillItem(id: validId, name: name, description: desc, content: content, active: active)
    }
}

struct ServiceHealth: Equatable {
    var sttOnline: Bool = false
    var brainOnline: Bool = false
    var brainDetail: String = ""
    var lastChecked: Date?
}

struct ConnectionTestResult: Equatable {
    let ok: Bool
    let message: String
    let latencyMs: Int
    var hint: String = ""
}

struct VisionResponse: Equatable {
    let ok: Bool
    let answer: String
    let model: String
    let usedVision: Bool
}

typealias ClientError = BrainClientError
typealias BrainError = BrainClientError

enum BrainClientError: LocalizedError {
    case offline(String)
    case httpError(Int, String)
    case invalidResponse

    var errorDescription: String? {
        switch self {
        case .offline(let msg): return msg
        case .httpError(_, let msg): return msg
        case .invalidResponse: return "Сервер повернув неочікувану відповідь"
        }
    }
}

// MARK: - BrainClient

struct BrainClient: Sendable {
    static let sttBaseURL = URL(string: "http://127.0.0.1:8786")!
    static let sttInferenceURL = URL(string: "http://127.0.0.1:8786/inference")!
    static let brainBaseURL = URL(string: "http://127.0.0.1:8787")!

    private let session: URLSession

    init(session: URLSession = .shared) {
        self.session = session
    }

    // MARK: Health

    func checkSTTHealth() async -> Bool {
        var req = URLRequest(url: Self.sttBaseURL)
        req.httpMethod = "GET"
        req.timeoutInterval = 3
        guard let (_, response) = try? await session.data(for: req),
              let http = response as? HTTPURLResponse else {
            return false
        }
        return (200...399).contains(http.statusCode)
    }

    func checkBrainHealth() async -> (online: Bool, detail: String, cliAvailable: Bool?) {
        var req = URLRequest(url: Self.brainBaseURL)
        req.httpMethod = "GET"
        req.timeoutInterval = 3
        guard let (data, response) = try? await session.data(for: req),
              let http = response as? HTTPURLResponse,
              (200...299).contains(http.statusCode) else {
            return (false, "Brain недоступний (:8787)", nil)
        }
        let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let cliAvail = obj?["cli_available"] as? Bool
        let mode = (obj?["mode"] as? String) ?? ""
        let model = (obj?["model"] as? String) ?? ""
        let detail = [mode, model].filter { !$0.isEmpty }.joined(separator: " · ")
        return (true, detail.isEmpty ? "онлайн" : detail, cliAvail)
    }

    // MARK: Config

    func getConfig() async throws -> BrainConfig {
        let obj = try await requestJSON(path: "/v1/config", method: "GET", body: nil, timeout: 10)
        guard let dict = obj as? [String: Any] else {
            throw BrainClientError.invalidResponse
        }
        return BrainConfig.parse(dict)
    }

    func updateConfig(
        _ config: BrainConfig,
        newAPIKey: String? = nil,
        clearAPIKey: Bool = false,
        deepgramApiKey: String? = nil,
        clearDeepgramApiKey: Bool? = nil
    ) async throws -> BrainConfig {
        let update = BrainConfigUpdate(
            config: config,
            newAPIKey: newAPIKey,
            clearAPIKey: clearAPIKey,
            deepgramApiKey: deepgramApiKey,
            clearDeepgramApiKey: clearDeepgramApiKey
        )
        return try await saveConfig(update)
    }

    func saveConfig(_ update: BrainConfigUpdate) async throws -> BrainConfig {
        let obj = try await requestJSON(path: "/v1/config", method: "PUT", body: update.toPayload(), timeout: 15)
        guard let dict = obj as? [String: Any] else {
            throw BrainClientError.invalidResponse
        }
        if let nested = dict["config"] as? [String: Any] {
            return BrainConfig.parse(nested)
        }
        return BrainConfig.parse(dict)
    }

    // MARK: Local Engines & Model Discovery

    func fetchLocalEngines() async -> [LocalEngineInfo] {
        guard let url = URL(string: "/v1/local/engines", relativeTo: Self.brainBaseURL) else {
            return LocalEngineInfo.fallbackPresets
        }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = 8

        guard let (data, response) = try? await session.data(for: req),
              let http = response as? HTTPURLResponse,
              (200...299).contains(http.statusCode) else {
            return LocalEngineInfo.fallbackPresets
        }

        struct EnginesEnvelope: Decodable {
            let engines: [LocalEngineInfo]
        }

        let decoder = JSONDecoder()
        if let envelope = try? decoder.decode(EnginesEnvelope.self, from: data), !envelope.engines.isEmpty {
            return envelope.engines
        }
        if let list = try? decoder.decode([LocalEngineInfo].self, from: data), !list.isEmpty {
            return list
        }
        return LocalEngineInfo.fallbackPresets
    }

    func discoverLocalModels(engine: String, baseURL: String) async -> (ok: Bool, models: [String], error: String?) {
        let payload: [String: Any] = [
            "engine": engine,
            "base_url": baseURL.trimmingCharacters(in: .whitespacesAndNewlines),
        ]
        do {
            let obj = try await requestJSON(path: "/v1/local/models", method: "POST", body: payload, timeout: 10)
            guard let dict = obj as? [String: Any] else {
                return (false, [], "Неочікувана відповідь від сервера")
            }
            let ok = (dict["ok"] as? Bool) ?? true
            var models: [String] = []
            if let strList = dict["models"] as? [String] {
                models = strList
            } else if let objList = dict["models"] as? [[String: Any]] {
                models = objList.compactMap { ($0["id"] as? String) ?? ($0["name"] as? String) }
            }
            let errMsg = extractError(from: dict)
            if !ok {
                return (false, models, errMsg ?? "Не вдалося отримати список моделей")
            }
            return (true, models, nil)
        } catch {
            return (false, [], error.localizedDescription)
        }
    }

    // MARK: Skills

    func getSkills() async throws -> [SkillItem] {
        let obj = try await requestJSON(path: "/v1/skills", method: "GET", body: nil, timeout: 10)
        let list: [[String: Any]]
        if let dict = obj as? [String: Any], let arr = dict["skills"] as? [[String: Any]] {
            list = arr
        } else if let arr = obj as? [[String: Any]] {
            list = arr
        } else {
            throw BrainClientError.httpError(
                426,
                "На порту 8787 працює застарілий brain.py (без /v1/skills) — перезапусти ./start.sh"
            )
        }
        return list.compactMap(SkillItem.parse)
    }

    func saveSkill(
        id: String? = nil,
        name: String,
        description: String = "",
        content: String,
        active: Bool = true
    ) async throws -> SkillItem {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanDesc = description.trimmingCharacters(in: .whitespacesAndNewlines)
        var finalContent = content
        if !cleanDesc.isEmpty && !content.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("---") {
            let safeName = cleanName
                .replacingOccurrences(of: "\r", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
            let safeDesc = cleanDesc
                .replacingOccurrences(of: "\r", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
            finalContent = "---\nname: \(safeName)\ndescription: \(safeDesc)\n---\n\n\(content)"
        }
        var payload: [String: Any] = [
            "name": cleanName,
            "content": finalContent,
            "active": active,
        ]
        if let id, !id.isEmpty {
            payload["id"] = id
        }
        let obj = try await requestJSON(path: "/v1/skills", method: "POST", body: payload, timeout: 15)
        if let dict = obj as? [String: Any] {
            if let nested = dict["skill"] as? [String: Any], let item = SkillItem.parse(nested) {
                return item
            }
            if let item = SkillItem.parse(dict) {
                return item
            }
        }
        throw BrainClientError.httpError(
            426,
            "На порту 8787 працює застарілий brain.py — скіл не збережено. Перезапусти ./start.sh"
        )
    }

    func updateActiveSkills(_ activeIDs: [String]) async throws {
        _ = try await requestJSON(
            path: "/v1/config",
            method: "PUT",
            body: ["active_skills": activeIDs],
            timeout: 10
        )
    }

    func deleteSkill(id: String) async throws {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/")
        let encoded = id.addingPercentEncoding(withAllowedCharacters: allowed) ?? id
        _ = try await requestJSON(path: "/v1/skills/\(encoded)", method: "DELETE", body: nil, timeout: 10)
    }

    // MARK: Test & Chat Completions

    /// Tests the candidate (unsaved) config when given, else the saved one.
    func testConnection(candidate: BrainConfigUpdate? = nil) async -> ConnectionTestResult {
        let started = CFAbsoluteTimeGetCurrent()
        do {
            var body: [String: Any] = [:]
            if let candidate { body["config"] = candidate.toPayload() }
            let obj = try await requestJSON(path: "/v1/test", method: "POST", body: body, timeout: 45)
            let elapsedMs = Int((CFAbsoluteTimeGetCurrent() - started) * 1000)
            if let dict = obj as? [String: Any] {
                let serverMs = (dict["latency_ms"] as? Int) ?? (dict["ms"] as? Int) ?? elapsedMs
                let ok = (dict["ok"] as? Bool) ?? true
                if !ok {
                    let errMsg = extractError(from: dict) ?? "Помилка перевірки підключення"
                    let hint = (dict["hint"] as? String) ?? ""
                    return ConnectionTestResult(ok: false, message: errMsg, latencyMs: serverMs, hint: hint)
                }
                let reply = (dict["reply"] as? String)
                    ?? (dict["response"] as? String)
                    ?? (dict["text"] as? String)
                    ?? (dict["message"] as? String)
                    ?? "Підключення успішне"
                return ConnectionTestResult(ok: true, message: reply.trimmingCharacters(in: .whitespacesAndNewlines), latencyMs: serverMs)
            }
            return ConnectionTestResult(ok: true, message: "Підключення успішне", latencyMs: elapsedMs)
        } catch {
            let elapsedMs = Int((CFAbsoluteTimeGetCurrent() - started) * 1000)
            return ConnectionTestResult(ok: false, message: error.localizedDescription, latencyMs: elapsedMs)
        }
    }

    func askHint(context: String) async throws -> String {
        let payload: [String: Any] = [
            "messages": [
                ["role": "user", "content": "Транскрипт (співрозмовник):\n\(context)"]
            ]
        ]
        let obj = try await requestJSON(path: "/v1/chat/completions", method: "POST", body: payload, timeout: 160)
        guard let dict = obj as? [String: Any],
              let choices = dict["choices"] as? [[String: Any]],
              let msg = choices.first?["message"] as? [String: Any],
              let content = msg["content"] as? String else {
            throw BrainClientError.invalidResponse
        }
        return content.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Streams `POST /v1/chat/completions` (SSE). Returns the full accumulated text.
    /// Throws `CancellationError` when the surrounding task is cancelled.
    func streamHint(
        messages: [[String: String]],
        onDelta: @escaping @Sendable (String) -> Void
    ) async throws -> String {
        guard let url = URL(string: "/v1/chat/completions", relativeTo: Self.brainBaseURL) else {
            throw BrainClientError.invalidResponse
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 160
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["messages": messages, "stream": true] as [String: Any])

        var full = ""
        do {
            let (bytes, response) = try await session.bytes(for: req)
            guard let http = response as? HTTPURLResponse else {
                throw BrainClientError.invalidResponse
            }
            guard http.statusCode == 200 else {
                var raw = Data()
                for try await b in bytes { raw.append(b); if raw.count > 16_384 { break } }
                let dict = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any]
                let msg = extractError(from: dict) ?? "Помилка Brain (HTTP \(http.statusCode))"
                throw BrainClientError.httpError(http.statusCode, msg)
            }
            for try await line in bytes.lines {
                try Task.checkCancellation()
                if SSEParser.isDone(line) { break }
                if let err = SSEParser.extractError(from: line) {
                    throw BrainClientError.httpError(502, err)
                }
                if let delta = SSEParser.extractDelta(from: line) {
                    full += delta
                    onDelta(delta)
                }
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let urlErr as URLError where urlErr.code == .cancelled {
            throw CancellationError()
        } catch let urlErr as URLError where urlErr.code == .timedOut {
            throw BrainClientError.httpError(504, "Перевищено час очікування відповіді Brain (:8787)")
        } catch let err as BrainClientError {
            throw err
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw BrainClientError.offline("Brain недоступний: запусти ./start.sh (порт 8787)")
        }
        return full.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func solveVision(
        imageBase64: String,
        mimeType: String,
        ocrText: String,
        prompt: String? = nil,
        context: String? = nil
    ) async -> Result<VisionResponse, ClientError> {
        var payload: [String: Any] = [
            "image_base64": imageBase64,
            "mime_type": mimeType,
            "ocr_text": ocrText,
        ]
        if let prompt, !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            payload["prompt"] = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let context, !context.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            payload["context"] = context.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        do {
            let obj = try await requestJSON(path: "/v1/vision", method: "POST", body: payload, timeout: 160)
            guard let dict = obj as? [String: Any] else {
                return .failure(.invalidResponse)
            }
            let ok = (dict["ok"] as? Bool) ?? true
            if !ok {
                let errMsg = extractError(from: dict) ?? "Не вдалося обробити скріншот"
                return .failure(.httpError(502, errMsg))
            }
            let answer = ((dict["answer"] as? String)
                ?? (dict["reply"] as? String)
                ?? (dict["content"] as? String)
                ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !answer.isEmpty else {
                return .failure(.invalidResponse)
            }
            let model = (dict["model"] as? String) ?? ""
            let usedVision = (dict["used_vision"] as? Bool) ?? false
            return .success(VisionResponse(ok: true, answer: answer, model: model, usedVision: usedVision))
        } catch let err as ClientError {
            return .failure(err)
        } catch {
            return .failure(.offline(error.localizedDescription))
        }
    }

    // MARK: STT Transcribe

    func transcribe(wav: Data, language: String = "auto") async -> TranscribeResult {
        let boundary = "b\(UUID().uuidString)"
        var body = Data()
        func add(_ s: String) { body.append(contentsOf: s.utf8) }
        add("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"a.wav\"\r\nContent-Type: audio/wav\r\n\r\n")
        body.append(wav)
        add("\r\n--\(boundary)\r\nContent-Disposition: form-data; name=\"response_format\"\r\n\r\njson")
        if language != "auto", !language.isEmpty {
            add("\r\n--\(boundary)\r\nContent-Disposition: form-data; name=\"language\"\r\n\r\n\(language)")
        }
        add("\r\n--\(boundary)--\r\n")

        var req = URLRequest(url: Self.sttInferenceURL)
        req.httpMethod = "POST"
        req.timeoutInterval = 60
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        guard let (data, response) = try? await session.upload(for: req, from: body),
              let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let text = obj["text"] as? String else {
            return .error("STT недоступний: запусти ./start.sh (порт 8786)")
        }

        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // Whisper hallucinations on silence/music (case-insensitive filter)
        let junk = ["[BLANK_AUDIO]", "(music)", "[Music]", "Продолжение следует", "Субтитры", "Дякую за перегляд"]
        if t.count < 3 || junk.contains(where: { t.localizedCaseInsensitiveContains($0) }) {
            return .empty
        }
        return .text(t)
    }

    // MARK: Private HTTP helper

    private func requestJSON(
        path: String,
        method: String,
        body: [String: Any]?,
        timeout: TimeInterval
    ) async throws -> Any {
        guard let url = URL(string: path, relativeTo: Self.brainBaseURL) else {
            throw BrainClientError.invalidResponse
        }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = timeout
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: req)
        } catch let urlErr as URLError where urlErr.code == .timedOut {
            throw BrainClientError.httpError(504, "Перевищено час очікування відповіді Brain (:8787)")
        } catch {
            throw BrainClientError.offline("Brain недоступний: запусти ./start.sh (порт 8787)")
        }

        guard let http = response as? HTTPURLResponse else {
            throw BrainClientError.invalidResponse
        }

        let parsed = data.isEmpty ? [String: Any]() : (try? JSONSerialization.jsonObject(with: data))
        guard (200...299).contains(http.statusCode) else {
            let dict = parsed as? [String: Any]
            let msg = extractError(from: dict) ?? "Помилка Brain (HTTP \(http.statusCode))"
            throw BrainClientError.httpError(http.statusCode, msg)
        }
        return parsed ?? [String: Any]()
    }

    private func extractError(from dict: [String: Any]?) -> String? {
        guard let dict else { return nil }
        if let err = dict["error"] as? [String: Any], let msg = err["message"] as? String, !msg.isEmpty {
            return msg
        }
        if let err = dict["error"] as? String, !err.isEmpty {
            return err
        }
        if let msg = dict["message"] as? String, !msg.isEmpty {
            return msg
        }
        return nil
    }
}
