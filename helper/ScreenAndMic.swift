// Screenshot capture (full-screen + interactive region + Vision OCR),
// Carbon global hotkeys (Ctrl+Opt+S / Ctrl+Opt+F), and AVAudioEngine microphone wake-phrase listener.
import Foundation
import AppKit
import ImageIO
import ScreenCaptureKit
import AVFoundation
import Vision
import Carbon

// MARK: - Captured Screenshot

struct CapturedShot: Sendable {
    let imageBase64: String
    let mimeType: String
    let ocrText: String
}

// MARK: - Screen Capture + Vision OCR

enum ScreenCaptureService {
    private static let maxDimension = 1600
    private static let jpegQuality: CGFloat = 0.82

    static var hasScreenRecordingPermission: Bool {
        CGPreflightScreenCaptureAccess()
    }

    static func captureFullScreen() async throws -> CapturedShot {
        guard CGPreflightScreenCaptureAccess() else {
            _ = CGRequestScreenCaptureAccess()
            throw NSError(domain: "ScreenCaptureService", code: 401, userInfo: [
                NSLocalizedDescriptionKey: "Немає дозволу Screen & System Audio Recording. Увімкни «Claude Helper» у Системних параметрах і перезапусти програму."
            ])
        }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first else {
            throw NSError(domain: "ScreenCaptureService", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Не знайдено жодного дисплея для скріншота."
            ])
        }

        let ownBundleID = Bundle.main.bundleIdentifier
        let excludedApps = content.applications.filter { app in
            guard let ownBundleID, !ownBundleID.isEmpty else { return false }
            return app.bundleIdentifier == ownBundleID
        }
        let filter = SCContentFilter(display: display, excludingApplications: excludedApps, exceptingWindows: [])

        let cfg = SCStreamConfiguration()
        let rawW = max(1, display.width * 2)
        let rawH = max(1, display.height * 2)
        let maxSide = max(rawW, rawH)
        if maxSide > maxDimension {
            let ratio = Double(maxDimension) / Double(maxSide)
            cfg.width = max(1, Int(Double(rawW) * ratio))
            cfg.height = max(1, Int(Double(rawH) * ratio))
        } else {
            cfg.width = rawW
            cfg.height = rawH
        }
        cfg.showsCursor = false

        let cgImage = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
        return try await encodeAndOCR(cgImage)
    }

    static func captureInteractiveRegion() async throws -> CapturedShot? {
        guard CGPreflightScreenCaptureAccess() else {
            _ = CGRequestScreenCaptureAccess()
            throw NSError(domain: "ScreenCaptureService", code: 401, userInfo: [
                NSLocalizedDescriptionKey: "Немає дозволу Screen & System Audio Recording. Увімкни «Claude Helper» у Системних параметрах і перезапусти програму."
            ])
        }
        let tmpPath = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("pluely-shot-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(atPath: tmpPath) }

        try await runScreenCaptureProcess(outputPath: tmpPath)

        guard FileManager.default.fileExists(atPath: tmpPath) else {
            // User cancelled interactive selection with Esc
            return nil
        }

        let url = URL(fileURLWithPath: tmpPath)
        guard let data = try? Data(contentsOf: url),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw NSError(domain: "ScreenCaptureService", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "Не вдалося прочитати знімок вибраної області."
            ])
        }

        return try await encodeAndOCR(cgImage)
    }

    private static func runScreenCaptureProcess(outputPath: String) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                proc.arguments = ["-i", "-x", outputPath]
                do {
                    try proc.run()
                    proc.waitUntilExit()
                    continuation.resume(returning: ())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private static func encodeAndOCR(_ image: CGImage) async throws -> CapturedShot {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let scaled = downscale(image, maxDim: maxDimension)
                let rep = NSBitmapImageRep(cgImage: scaled)
                guard let jpegData = rep.representation(using: .jpeg, properties: [.compressionFactor: jpegQuality]) else {
                    continuation.resume(throwing: NSError(domain: "ScreenCaptureService", code: 3, userInfo: [
                        NSLocalizedDescriptionKey: "Не вдалося стиснути скріншот у JPEG."
                    ]))
                    return
                }
                let ocr = recognizeText(in: scaled)
                let shot = CapturedShot(
                    imageBase64: jpegData.base64EncodedString(),
                    mimeType: "image/jpeg",
                    ocrText: ocr
                )
                continuation.resume(returning: shot)
            }
        }
    }

    private static func downscale(_ image: CGImage, maxDim: Int) -> CGImage {
        let w = image.width
        let h = image.height
        let longest = max(w, h)
        guard longest > maxDim, longest > 0 else { return image }

        let scale = Double(maxDim) / Double(longest)
        let newW = max(1, Int(Double(w) * scale))
        let newH = max(1, Int(Double(h) * scale))

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: newW,
            height: newH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return image
        }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: newW, height: newH))
        return ctx.makeImage() ?? image
    }

    private static func recognizeText(in image: CGImage) -> String {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.automaticallyDetectsLanguage = true

        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return ""
        }
        let lines = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
        return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - Carbon Global Hotkeys (Ctrl+Opt+S & Ctrl+Opt+F)

final class GlobalHotKeyManager {
    static let regionHotKeyID: UInt32 = 1
    static let fullScreenHotKeyID: UInt32 = 2

    var onHotKey: ((UInt32) -> Void)?

    private let signature: OSType = 0x504C5545 // "PLUE"
    private var eventHandlerRef: EventHandlerRef?
    private var hotKeyRefs: [EventHotKeyRef] = []

    func register() {
        guard eventHandlerRef == nil else { return }

        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )

        let userData = Unmanaged.passUnretained(self).toOpaque()
        let callback: EventHandlerUPP = { _, eventRef, userData -> OSStatus in
            guard let eventRef, let userData else { return OSStatus(eventNotHandledErr) }
            var hkID = EventHotKeyID()
            let status = GetEventParameter(
                eventRef,
                EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID),
                nil,
                MemoryLayout<EventHotKeyID>.size,
                nil,
                &hkID
            )
            guard status == noErr else { return status }
            let mgr = Unmanaged<GlobalHotKeyManager>.fromOpaque(userData).takeUnretainedValue()
            guard hkID.signature == mgr.signature else {
                return OSStatus(eventNotHandledErr)
            }
            let triggeredID = hkID.id
            DispatchQueue.main.async { [weak mgr] in
                mgr?.onHotKey?(triggeredID)
            }
            return noErr
        }

        let installStatus = InstallEventHandler(
            GetApplicationEventTarget(),
            callback,
            1,
            &eventType,
            userData,
            &eventHandlerRef
        )
        guard installStatus == noErr else { return }

        let modifiers = UInt32(controlKey | optionKey)
        registerOne(id: Self.regionHotKeyID, keyCode: UInt32(kVK_ANSI_S), modifiers: modifiers)
        registerOne(id: Self.fullScreenHotKeyID, keyCode: UInt32(kVK_ANSI_F), modifiers: modifiers)
    }

    private func registerOne(id: UInt32, keyCode: UInt32, modifiers: UInt32) {
        let hotKeyID = EventHotKeyID(signature: signature, id: id)
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(
            keyCode,
            modifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &ref
        )
        if status == noErr, let ref {
            hotKeyRefs.append(ref)
        }
    }

    func unregister() {
        for ref in hotKeyRefs {
            UnregisterEventHotKey(ref)
        }
        hotKeyRefs.removeAll()
        if let handler = eventHandlerRef {
            RemoveEventHandler(handler)
            eventHandlerRef = nil
        }
    }

    deinit {
        unregister()
    }
}

// MARK: - Microphone Wake-Phrase Listener

final class MicWakeListener: @unchecked Sendable {
    var onSpeechChunk: ((Data) -> Void)?
    /// Interim WAV snapshots (utterance so far) ~every 0.9 s while speech is active.
    var onInterimChunk: ((Data) -> Void)?
    /// Raw 16 kHz mono Int16 PCM frames (for real-time WebSocket STT).
    var onPCMFrame: (([Int16]) -> Void)?
    /// Normalized 0...1 level at ~18 Hz.
    var onLevel: ((Float) -> Void)?

    private let engine = AVAudioEngine()
    private let queue = DispatchQueue(label: "mic-wake-vad")
    private let lock = NSLock()
    private var isRunning = false

    private let rate = 16000
    private let threshold: Float = 0.006
    private let endSilence = 0.55
    private let keepTrailingSilence = 0.15
    private let minSpeech = 0.18
    private let maxSpeech = 12.0
    private let interimMinVoiced = 0.45
    private let interimInterval = 0.9

    private var speech: [Float] = []
    private var preroll: [Float] = []
    private var silentSamples = 0
    private var voicedSamples = 0
    private var inSpeech = false
    private var acceptingAudio = false
    private var lastInterimSamples = 0
    private var lastLevelEmit: CFAbsoluteTime = 0

    static func requestPermission() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return true
        case .notDetermined:
            return await withCheckedContinuation { continuation in
                AVCaptureDevice.requestAccess(for: .audio) { granted in
                    continuation.resume(returning: granted)
                }
            }
        case .denied, .restricted:
            return false
        @unknown default:
            return false
        }
    }

    func start() throws {
        stop()

        let inputNode = engine.inputNode
        let hwFormat = inputNode.outputFormat(forBus: 0)
        guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0 else {
            throw NSError(domain: "MicWakeListener", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Не знайдено активного мікрофона."
            ])
        }

        queue.sync {
            self.resetBuffers()
            self.acceptingAudio = true
        }

        let inputRate = hwFormat.sampleRate
        let targetRate = Double(rate)

        inputNode.installTap(onBus: 0, bufferSize: 1024, format: hwFormat) { [weak self] buffer, _ in
            guard let self else { return }
            let mono = Self.extractMonoFloat(buffer)
            guard !mono.isEmpty else { return }
            let resampled = Self.resample(mono, from: inputRate, to: targetRate)
            self.queue.async {
                guard self.acceptingAudio else { return }
                self.process(resampled)
            }
        }

        engine.prepare()
        do {
            try engine.start()
            lock.withLock { isRunning = true }
        } catch {
            inputNode.removeTap(onBus: 0)
            engine.stop()
            engine.reset()
            queue.async {
                self.acceptingAudio = false
                self.resetBuffers()
            }
            throw error
        }
    }

    func stop() {
        let wasRunning = lock.withLock { () -> Bool in
            let prev = isRunning
            isRunning = false
            return prev
        }
        queue.async {
            self.acceptingAudio = false
            self.resetBuffers()
        }
        if wasRunning || engine.isRunning {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            engine.reset()
        }
    }

    deinit {
        stop()
    }

    static func extractMonoFloat(_ buffer: AVAudioPCMBuffer) -> [Float] {
        let frameCount = Int(buffer.frameLength)
        guard frameCount > 0 else { return [] }
        let channelCount = Int(buffer.format.channelCount)
        guard channelCount > 0 else { return [] }

        // Collect per-channel samples, then keep the highest-energy channel (NOT the average):
        // a 2-channel interface with one silent input would otherwise halve the RMS.
        var channels: [[Float]] = []

        if let floatData = buffer.floatChannelData {
            for ch in 0..<channelCount {
                channels.append(Array(UnsafeBufferPointer(start: floatData[ch], count: frameCount)))
            }
        } else if let int16Data = buffer.int16ChannelData {
            for ch in 0..<channelCount {
                let ptr = int16Data[ch]
                channels.append((0..<frameCount).map { Float(ptr[$0]) / 32768.0 })
            }
        } else if let int32Data = buffer.int32ChannelData {
            for ch in 0..<channelCount {
                let ptr = int32Data[ch]
                channels.append((0..<frameCount).map { Float(ptr[$0]) / 2147483648.0 })
            }
        } else {
            // Interleaved fallback gated by actual commonFormat
            let abl = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
            guard let first = abl.first, let mData = first.mData else { return [] }
            let byteCount = Int(first.mDataByteSize)
            switch buffer.format.commonFormat {
            case .pcmFormatFloat32:
                let frames = min(frameCount, byteCount / MemoryLayout<Float>.size / channelCount)
                guard frames > 0 else { return [] }
                let raw = UnsafeBufferPointer(start: mData.assumingMemoryBound(to: Float.self), count: frames * channelCount)
                for ch in 0..<channelCount {
                    channels.append((0..<frames).map { raw[$0 * channelCount + ch] })
                }
            case .pcmFormatInt16:
                let frames = min(frameCount, byteCount / MemoryLayout<Int16>.size / channelCount)
                guard frames > 0 else { return [] }
                let raw = UnsafeBufferPointer(start: mData.assumingMemoryBound(to: Int16.self), count: frames * channelCount)
                for ch in 0..<channelCount {
                    channels.append((0..<frames).map { Float(raw[$0 * channelCount + ch]) / 32768.0 })
                }
            case .pcmFormatInt32:
                let frames = min(frameCount, byteCount / MemoryLayout<Int32>.size / channelCount)
                guard frames > 0 else { return [] }
                let raw = UnsafeBufferPointer(start: mData.assumingMemoryBound(to: Int32.self), count: frames * channelCount)
                for ch in 0..<channelCount {
                    channels.append((0..<frames).map { Float(raw[$0 * channelCount + ch]) / 2147483648.0 })
                }
            default:
                return []
            }
        }
        return peakChannel(channels)
    }

    /// Returns the channel with the highest energy (sum of squares).
    static func peakChannel(_ channels: [[Float]]) -> [Float] {
        guard var best = channels.first else { return [] }
        if channels.count == 1 { return best }
        var bestEnergy: Float = -1
        for ch in channels {
            var e: Float = 0
            for x in ch where x.isFinite { e += x * x }
            if e > bestEnergy {
                bestEnergy = e
                best = ch
            }
        }
        return best
    }

    private static func resample(_ input: [Float], from inRate: Double, to outRate: Double) -> [Float] {
        guard !input.isEmpty else { return [] }
        if abs(inRate - outRate) <= 1.0 { return input }
        let ratio = inRate / outRate
        let outCount = max(1, Int(Double(input.count) / ratio))
        var out = [Float](repeating: 0, count: outCount)
        let lastIndex = input.count - 1
        for i in 0..<outCount {
            let pos = Double(i) * ratio
            let idx = Int(pos)
            let frac = Float(pos - Double(idx))
            let a = input[min(idx, lastIndex)]
            let b = input[min(idx + 1, lastIndex)]
            out[i] = a + (b - a) * frac
        }
        return out
    }

    private func resetBuffers() {
        speech.removeAll(keepingCapacity: true)
        preroll.removeAll(keepingCapacity: true)
        inSpeech = false
        silentSamples = 0
        voicedSamples = 0
        lastInterimSamples = 0
    }

    private func process(_ s: [Float]) {
        guard !s.isEmpty else { return }
        let rms = AudioUtil.rms(s)
        if let onPCMFrame { onPCMFrame(AudioUtil.toInt16(s)) }
        if let onLevel {
            let now = CFAbsoluteTimeGetCurrent()
            if now - lastLevelEmit >= 0.055 {
                lastLevelEmit = now
                onLevel(AudioUtil.level(fromRMS: rms))
            }
        }
        if rms > threshold {
            if !inSpeech {
                inSpeech = true
                speech = preroll
                preroll.removeAll(keepingCapacity: true)
                voicedSamples = 0
            }
            speech += s
            voicedSamples += s.count
            silentSamples = 0
        } else if inSpeech {
            speech += s
            silentSamples += s.count
            if Double(silentSamples) / Double(rate) >= endSilence { flush() }
        } else {
            preroll += s
            if preroll.count > rate / 3 { preroll.removeFirst(preroll.count - rate / 3) }
        }
        if inSpeech && Double(speech.count) / Double(rate) >= maxSpeech { flush(); return }
        if inSpeech, let onInterimChunk,
           Double(voicedSamples) / Double(rate) >= interimMinVoiced,
           Double(speech.count - lastInterimSamples) / Double(rate) >= interimInterval {
            lastInterimSamples = speech.count
            onInterimChunk(wav(speech))
        }
    }

    private func flush() {
        defer { resetBuffers() }
        let voiced = Double(voicedSamples) / Double(rate)
        guard voiced >= minSpeech else { return }
        let keepTail = Int(keepTrailingSilence * Double(rate))
        let trim = max(0, silentSamples - keepTail)
        let endCount = max(0, speech.count - trim)
        guard endCount > 0 else { return }
        let slice = Array(speech.prefix(endCount))
        onSpeechChunk?(wav(slice))
    }

    private func wav(_ f: [Float]) -> Data {
        let sampleBytes = f.count * 2
        var d = Data(capacity: 44 + sampleBytes)
        func u32(_ v: UInt32) {
            var x = v.littleEndian
            withUnsafeBytes(of: &x) { d.append(contentsOf: $0) }
        }
        func u16(_ v: UInt16) {
            var x = v.littleEndian
            withUnsafeBytes(of: &x) { d.append(contentsOf: $0) }
        }
        let bytes = UInt32(sampleBytes)
        d.append(contentsOf: "RIFF".utf8); u32(36 + bytes)
        d.append(contentsOf: "WAVEfmt ".utf8); u32(16); u16(1); u16(1)
        u32(UInt32(rate)); u32(UInt32(rate * 2)); u16(2); u16(16)
        d.append(contentsOf: "data".utf8); u32(bytes)

        var pcm = [Int16](repeating: 0, count: f.count)
        for i in 0..<f.count {
            let x = f[i]
            let clamped: Float = x.isFinite ? max(-1.0, min(1.0, x)) : 0.0
            pcm[i] = Int16(clamped * 32767.0).littleEndian
        }
        pcm.withUnsafeBytes { d.append(contentsOf: $0) }
        return d
    }
}
