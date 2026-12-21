// System audio capture via ScreenCaptureKit with simple energy VAD and 16 kHz mono WAV encoding.
import Foundation
import ScreenCaptureKit
import AVFoundation
import CoreMedia

// MARK: - Shared audio helpers

enum AudioUtil {
    /// Maps RMS to a 0...1 meter value (-60 dBFS -> 0, -10 dBFS -> 1).
    static func level(fromRMS rms: Float) -> Float {
        guard rms > 0, rms.isFinite else { return 0 }
        let db = 20 * log10(rms)
        return min(1, max(0, (db + 60) / 50))
    }

    static func rms(_ s: [Float]) -> Float {
        guard !s.isEmpty else { return 0 }
        var sum: Float = 0
        for x in s where x.isFinite { sum += x * x }
        return (sum / Float(s.count)).squareRoot()
    }

    static func toInt16(_ f: [Float]) -> [Int16] {
        f.map { x in
            let c: Float = x.isFinite ? max(-1.0, min(1.0, x)) : 0.0
            return Int16(c * 32767.0)
        }
    }

    static func wav(_ f: [Float], rate: Int) -> Data {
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
        let pcm = toInt16(f).map { $0.littleEndian }
        pcm.withUnsafeBytes { d.append(contentsOf: $0) }
        return d
    }
}

final class Capture: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    var onChunk: ((Data) -> Void)?
    /// Interim WAV snapshots (whole utterance so far), emitted ~every 0.9 s while speech is active.
    var onInterimChunk: ((Data) -> Void)?
    /// Raw 16 kHz mono Int16 PCM frames (for real-time WebSocket STT).
    var onPCMFrame: (([Int16]) -> Void)?
    /// Normalized 0...1 level at ~18 Hz.
    var onLevel: ((Float) -> Void)?
    var onError: ((Error) -> Void)?

    private let streamLock = NSLock()
    private var stream: SCStream?
    private let queue = DispatchQueue(label: "audio")
    private let rate = 16000
    private var acceptingAudio = false
    private var speech: [Float] = []
    private var preroll: [Float] = []
    private var silentSamples = 0
    private var voicedSamples = 0
    private var inSpeech = false
    private var lastInterimSamples = 0
    private var lastLevelEmit: CFAbsoluteTime = 0

    // tuning
    private let threshold: Float = 0.008      // RMS level counted as speech
    private let endSilence = 0.55             // seconds of silence that close a phrase
    private let keepTrailingSilence = 0.2     // keep brief tail for Whisper context
    private let minSpeech = 0.35              // drop shorter blips
    private let maxSpeech = 12.0              // force-flush long monologues
    private let interimMinVoiced = 0.45       // voiced seconds before first interim
    private let interimInterval = 0.9         // seconds between interim snapshots

    func start() async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first else {
            throw NSError(domain: "helper", code: 1, userInfo: [NSLocalizedDescriptionKey: "немає дисплея"])
        }
        let filter = SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])
        let cfg = SCStreamConfiguration()
        cfg.capturesAudio = true
        cfg.sampleRate = rate
        cfg.channelCount = 1
        cfg.excludesCurrentProcessAudio = true
        cfg.width = 2
        cfg.height = 2
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: 1)

        let s = SCStream(filter: filter, configuration: cfg, delegate: self)
        try s.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue)
        queue.sync {
            self.resetBuffers()
            self.acceptingAudio = true
        }
        do {
            try await s.startCapture()
        } catch {
            queue.async {
                self.acceptingAudio = false
                self.resetBuffers()
            }
            throw error
        }

        let previous = streamLock.withLock { () -> SCStream? in
            let old = stream
            stream = s
            return old
        }
        try? await previous?.stopCapture()
    }

    func stop() {
        let current = streamLock.withLock { () -> SCStream? in
            let old = stream
            stream = nil
            return old
        }
        queue.async {
            self.acceptingAudio = false
            self.resetBuffers()
        }
        current?.stopCapture(completionHandler: nil)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        let isCurrent = streamLock.withLock { () -> Bool in
            guard self.stream === stream else { return false }
            self.stream = nil
            return true
        }
        guard isCurrent else { return }
        queue.async {
            self.acceptingAudio = false
            self.resetBuffers()
        }
        onError?(error)
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard acceptingAudio, type == .audio, sb.isValid else { return }
        guard let fmt = CMSampleBufferGetFormatDescription(sb),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(fmt) else { return }
        let asbd = asbdPtr.pointee
        guard asbd.mFormatID == kAudioFormatLinearPCM,
              (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0,
              asbd.mBitsPerChannel == 32 else { return }
        let inputRate = asbd.mSampleRate > 0 ? asbd.mSampleRate : Double(rate)

        var sizeNeeded = 0
        let sizeStatus = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sb,
            bufferListSizeNeededOut: &sizeNeeded,
            bufferListOut: nil,
            bufferListSize: 0,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: 0,
            blockBufferOut: nil
        )
        guard sizeStatus == noErr, sizeNeeded >= MemoryLayout<AudioBufferList>.size else { return }

        let rawABL = UnsafeMutableRawPointer.allocate(
            byteCount: sizeNeeded,
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { rawABL.deallocate() }

        let ablPtr = rawABL.bindMemory(to: AudioBufferList.self, capacity: 1)
        var block: CMBlockBuffer?
        let st = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sb,
            bufferListSizeNeededOut: nil,
            bufferListOut: ablPtr,
            bufferListSize: sizeNeeded,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: 0,
            blockBufferOut: &block
        )
        guard st == noErr else { return }

        let monoSamples: [Float] = withExtendedLifetime(block) {
            let buffers = UnsafeMutableAudioBufferListPointer(ablPtr)
            guard !buffers.isEmpty else { return [] }
            if buffers.count == 1 {
                guard let ptr = buffers[0].mData else { return [] }
                let totalFloats = Int(buffers[0].mDataByteSize) / MemoryLayout<Float>.size
                guard totalFloats > 0 else { return [] }
                let channels = max(1, Int(buffers[0].mNumberChannels))
                let raw = UnsafeBufferPointer(start: ptr.assumingMemoryBound(to: Float.self), count: totalFloats)
                if channels == 1 {
                    return Array(raw)
                }
                let frameCount = totalFloats / channels
                var out = [Float](repeating: 0, count: frameCount)
                let scale = 1.0 / Float(channels)
                for i in 0..<frameCount {
                    var sum: Float = 0
                    let base = i * channels
                    for ch in 0..<channels { sum += raw[base + ch] }
                    out[i] = sum * scale
                }
                return out
            } else {
                var frameCount = Int.max
                for b in buffers {
                    let count = Int(b.mDataByteSize) / MemoryLayout<Float>.size
                    frameCount = min(frameCount, count)
                }
                guard frameCount > 0, frameCount != Int.max else { return [] }
                var out = [Float](repeating: 0, count: frameCount)
                let scale = 1.0 / Float(buffers.count)
                for b in buffers {
                    guard let ptr = b.mData else { continue }
                    let raw = UnsafeBufferPointer(start: ptr.assumingMemoryBound(to: Float.self), count: frameCount)
                    for i in 0..<frameCount { out[i] += raw[i] * scale }
                }
                return out
            }
        }

        let samples = resample(monoSamples, from: inputRate, to: Double(rate))
        process(samples)
    }

    private func resample(_ input: [Float], from inRate: Double, to outRate: Double) -> [Float] {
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
        emitInterimIfDue()
    }

    private func emitInterimIfDue() {
        guard inSpeech, let onInterimChunk,
              Double(voicedSamples) / Double(rate) >= interimMinVoiced,
              Double(speech.count - lastInterimSamples) / Double(rate) >= interimInterval else { return }
        lastInterimSamples = speech.count
        onInterimChunk(wav(speech))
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
        onChunk?(wav(slice))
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

// MARK: - Deepgram Nova-3 real-time WebSocket client (zero external deps)

final class DeepgramStreamClient: @unchecked Sendable {
    struct Result: Equatable {
        let transcript: String
        let isFinal: Bool
        let speechFinal: Bool
    }

    let role: SpeakerRole
    /// Live text of the current utterance (finalized segments + current interim). Empty string clears.
    var onInterim: (@Sendable (String) -> Void)?
    /// Committed utterance (fired on `speech_final`).
    var onFinal: (@Sendable (String) -> Void)?
    var onStatus: (@Sendable (String) -> Void)?
    /// Fired when the connection cannot be established after several retries (bad key / offline).
    var onFail: (@Sendable (String) -> Void)?

    private let lock = NSLock()
    private let session: URLSession
    private var task: URLSessionWebSocketTask?
    private var apiKey = ""
    private var language = "auto"
    private var active = false
    private var connected = false
    private var generation = 0
    private var attempts = 0
    private var buffer = Data()
    private var lastSend = Date()
    private var committed = ""
    private var keepAliveTask: Task<Void, Never>?
    private let chunkBytes = 3200 * 2   // ~100 ms of 16 kHz Int16
    private let maxAttempts = 4

    init(role: SpeakerRole, session: URLSession = URLSession(configuration: .default)) {
        self.role = role
        self.session = session
    }

    static func languageParam(_ lang: String) -> String {
        switch lang.lowercased() {
        case "uk": return "uk"
        case "en": return "en"
        default: return "multi"
        }
    }

    static func makeURL(language: String) -> URL? {
        URL(string: "wss://api.deepgram.com/v1/listen?model=nova-3&language=\(languageParam(language))&encoding=linear16&sample_rate=16000&channels=1&interim_results=true&smart_format=true&endpointing=350&utterance_end_ms=1000&vad_events=true")
    }

    static func parse(_ data: Data) -> Result? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if let type = obj["type"] as? String, type != "Results" { return nil }
        guard let channel = obj["channel"] as? [String: Any],
              let alts = channel["alternatives"] as? [[String: Any]],
              let text = alts.first?["transcript"] as? String else { return nil }
        return Result(
            transcript: text.trimmingCharacters(in: .whitespacesAndNewlines),
            isFinal: (obj["is_final"] as? Bool) ?? false,
            speechFinal: (obj["speech_final"] as? Bool) ?? false
        )
    }

    func start(apiKey: String, language: String) {
        stop()
        lock.withLock {
            self.apiKey = apiKey
            self.language = language
            self.active = true
            self.attempts = 0
            self.committed = ""
        }
        connect()
        let ka = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(4))
                self?.sendKeepAliveIfIdle()
            }
        }
        lock.withLock { keepAliveTask = ka }
    }

    func stop() {
        let (t, ka, pending) = lock.withLock { () -> (URLSessionWebSocketTask?, Task<Void, Never>?, String) in
            active = false
            connected = false
            generation += 1
            buffer.removeAll()
            let flushed = committed
            committed = ""
            let old = (task, keepAliveTask, flushed)
            task = nil
            keepAliveTask = nil
            return old
        }
        if !pending.isEmpty {
            onInterim?("")
            onFinal?(pending)
        }
        ka?.cancel()
        t?.cancel(with: .goingAway, reason: nil)
    }

    /// Called from the audio thread with 16 kHz mono Int16 frames; batches into ~100 ms sends.
    func send(_ pcm: [Int16]) {
        guard !pcm.isEmpty else { return }
        let outgoing: (URLSessionWebSocketTask, Data)? = lock.withLock {
            guard active, connected, let t = task else { return nil }
            pcm.withUnsafeBytes { buffer.append(contentsOf: $0) }
            guard buffer.count >= chunkBytes else { return nil }
            let chunk = buffer
            buffer.removeAll(keepingCapacity: true)
            lastSend = Date()
            return (t, chunk)
        }
        if let (t, chunk) = outgoing {
            t.send(.data(chunk)) { _ in }
        }
    }

    private func sendKeepAliveIfIdle() {
        let target: URLSessionWebSocketTask? = lock.withLock {
            guard active, connected, Date().timeIntervalSince(lastSend) >= 8 else { return nil }
            lastSend = Date()
            return task
        }
        target?.send(.string("{\"type\":\"KeepAlive\"}")) { _ in }
    }

    private func connect() {
        let snapshot: (Int, String, String)? = lock.withLock {
            guard active else { return nil }
            generation += 1
            connected = false
            return (generation, apiKey, language)
        }
        guard let (gen, key, lang) = snapshot, let url = Self.makeURL(language: lang) else { return }
        var req = URLRequest(url: url)
        req.setValue("Token \(key)", forHTTPHeaderField: "Authorization")
        let t = session.webSocketTask(with: req)
        let old = lock.withLock { () -> URLSessionWebSocketTask? in
            let o = task
            task = t
            return o
        }
        old?.cancel(with: .goingAway, reason: nil)
        t.resume()
        t.sendPing { [weak self] error in
            guard let self else { return }
            if error != nil {
                self.scheduleReconnect(gen)
                return
            }
            let ok = self.lock.withLock { () -> Bool in
                guard self.active, self.generation == gen else { return false }
                self.connected = true
                self.attempts = 0
                self.lastSend = Date()
                return true
            }
            if ok { self.onStatus?("Deepgram: підключено") }
        }
        receive(t, gen)
    }

    private func receive(_ t: URLSessionWebSocketTask, _ gen: Int) {
        t.receive { [weak self] result in
            guard let self else { return }
            guard self.lock.withLock({ self.active && self.generation == gen }) else { return }
            switch result {
            case .success(let message):
                switch message {
                case .string(let s): if let d = s.data(using: .utf8) { self.handle(d) }
                case .data(let d): self.handle(d)
                @unknown default: break
                }
                self.receive(t, gen)
            case .failure:
                self.scheduleReconnect(gen)
            }
        }
    }

    private func scheduleReconnect(_ gen: Int) {
        let decision: (Int, Bool)? = lock.withLock {
            guard active, generation == gen else { return nil }
            generation += 1
            connected = false
            attempts += 1
            return (attempts, attempts >= maxAttempts)
        }
        guard let (n, giveUp) = decision else { return }
        if giveUp {
            stop()
            onFail?("Deepgram недоступний (перевір ключ/мережу)")
            return
        }
        onStatus?("Deepgram: перепідключення (\(n))…")
        let delay = min(5, n)
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            self?.connect()
        }
    }

    private func handle(_ data: Data) {
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           (obj["type"] as? String) == "UtteranceEnd" {
            let pending = lock.withLock { () -> String in
                let c = committed
                committed = ""
                return c
            }
            if !pending.isEmpty {
                onInterim?("")
                onFinal?(pending)
            }
            return
        }
        guard let r = Self.parse(data) else { return }
        var interimText: String?
        var finalText: String?
        lock.withLock {
            if r.isFinal {
                if !r.transcript.isEmpty {
                    committed = committed.isEmpty ? r.transcript : committed + " " + r.transcript
                }
                if r.speechFinal {
                    finalText = committed
                    committed = ""
                } else {
                    interimText = committed
                }
            } else {
                interimText = committed.isEmpty ? r.transcript : (r.transcript.isEmpty ? committed : committed + " " + r.transcript)
            }
        }
        if let f = finalText {
            onInterim?("")
            if !f.isEmpty { onFinal?(f) }
        } else if let i = interimText {
            onInterim?(i)
        }
    }
}
