// Claude Помічник — macOS 14+ meeting helper.
// System audio (ScreenCaptureKit) -> pause-based chunks -> local whisper (8786) -> Brain (8787) -> Floating neon HUD.
import SwiftUI
import AppKit

@MainActor
final class Helper: ObservableObject {
    // MARK: Live call state
    @Published var lines: [Line] = []
    @Published var hints: [HintItem] = []
    @Published var currentHintIndex: Int = 0
    @Published var status = "зупинено"
    @Published var running = false
    @Published var starting = false
    @Published var autoHints = true
    @Published var thinking = false
    @Published var hudVisible = false

    // MARK: Streaming LLM, structured transcript, live audio meters & STT state
    @Published var isStreaming = false
    @Published var lastTTFTMs: Int? = nil
    @Published var transcriptItems: [TranscriptItem] = []
    @Published var liveSystemInterim = ""
    @Published var liveMicInterim = ""
    @Published var lastMicHeard = ""
    @Published var systemAudioLevel: Float = 0
    @Published var micAudioLevel: Float = 0
    /// Visible notice about STT provider fallbacks / Deepgram connection state (nil = none).
    @Published var sttNotice: String? = nil

    // MARK: Backend config, skills, local engines, and service health
    @Published var config = BrainConfig()
    /// Last config confirmed by the server (loaded or successfully saved); rollback target.
    private var lastSavedConfig = BrainConfig()
    @Published var skills: [SkillItem] = []
    @Published var localEngines: [LocalEngineInfo] = LocalEngineInfo.fallbackPresets
    @Published var discoveredLocalModels: [String] = []
    @Published var discoveringModels = false
    @Published var localModelsError: String? = nil
    @Published var refreshingEngines = false
    @Published var health = ServiceHealth()
    @Published var checkingServices = false
    @Published var savingConfig = false
    @Published var testingConnection = false
    @Published var lastTestResult: ConnectionTestResult?
    @Published var configFeedback: String?
    @Published var skillFeedback: String?
    @Published var importingSkills = false

    // MARK: Screenshot-to-AI & Mic wake-phrase state
    @Published var solvingScreenshot = false
    @Published var micWakeEnabled = false
    @Published var micStatus = "вимкнено"
    @Published var wakePhrasesText: String {
        didSet {
            UserDefaults.standard.set(wakePhrasesText, forKey: Self.wakePhrasesDefaultsKey)
        }
    }

    let hud = HintHUDController()

    private static let wakePhrasesDefaultsKey = "wakePhrases"
    nonisolated static let deepgramKeyDefaultsKey = "deepgramApiKeyLocal"
    private static let defaultWakePhrases = "скріншот, скриншот, screenshot, screen shot, виріши задачу, реши задачу, допоможи з екраном, solve this"

    private let capture = Capture()
    private let client = BrainClient()
    private let hotKeyManager = GlobalHotKeyManager()
    private let micListener = MicWakeListener()
    private let dgSystem = DeepgramStreamClient(role: .interviewer)
    private let dgMic = DeepgramStreamClient(role: .me)
    private var dgSystemActive = false
    private var dgMicActive = false
    private var transcript: [String] = []
    private let systemStream = SpeakerStream()
    private let micStream = SpeakerStream()
    private var lastWakeTime: Date = .distantPast
    private var activeStreamTask: Task<Void, Never>?
    private var activeStreamID = UUID()
    private let maxLines = 200
    private let maxHints = 50
    private let maxPendingChunks = 10
    private let contextTurns = 12

    /// Per-speaker STT pipeline state: monotonically increasing generation counter so that
    /// stale interim responses are dropped once a newer interim/final has been issued or applied.
    private final class SpeakerStream {
        var seq = 0
        var minAcceptSeq = 0
        var lastAppliedSeq = 0
        var pendingFinals: [(Int, Data)] = []
        var finalBusy = false
        var latestInterim: (Int, Data)?
        var interimBusy = false

        func reset() {
            pendingFinals.removeAll()
            latestInterim = nil
            minAcceptSeq = seq
        }
    }

    var currentHintText: String {
        guard !hints.isEmpty else { return "" }
        let idx = min(max(0, currentHintIndex), hints.count - 1)
        return hints[idx].text
    }

    var canGoPreviousHint: Bool {
        !hints.isEmpty && currentHintIndex > 0
    }

    var canGoNextHint: Bool {
        !hints.isEmpty && currentHintIndex < hints.count - 1
    }

    var activeSkillsCount: Int {
        skills.filter(\.active).count
    }

    var currentLocalEngine: LocalEngineInfo {
        LocalEngineInfo.find(config.localEngine, in: localEngines)
    }

    var activeModeSummary: String {
        config.activeSummary(engines: localEngines)
    }

    init() {
        let savedPhrases = UserDefaults.standard.string(forKey: Self.wakePhrasesDefaultsKey)
        self.wakePhrasesText = (savedPhrases?.isEmpty == false) ? savedPhrases! : Self.defaultWakePhrases

        hud.attach(helper: self)
        config.cliAvailable = BrainConfig.localCLIAvailable(config.cliBin.isEmpty ? "claude" : config.cliBin)

        capture.onChunk = { [weak self] wav in
            Task { @MainActor in self?.submitFinal(.interviewer, wav: wav) }
        }
        capture.onInterimChunk = { [weak self] wav in
            Task { @MainActor in self?.submitInterim(.interviewer, wav: wav) }
        }
        let dgSys = dgSystem
        capture.onPCMFrame = { frame in dgSys.send(frame) }
        capture.onLevel = { [weak self] level in
            Task { @MainActor in self?.systemAudioLevel = level }
        }
        capture.onError = { [weak self] error in
            Task { @MainActor in
                guard let self else { return }
                self.running = false
                self.systemStream.reset()
                self.dgSystem.stop()
                self.dgSystemActive = false
                self.systemAudioLevel = 0
                self.liveSystemInterim = ""
                self.status = "запис зупинено: \(error.localizedDescription)"
            }
        }
        configureDeepgram(dgSystem, role: .interviewer)
        configureDeepgram(dgMic, role: .me)

        hotKeyManager.onHotKey = { [weak self] id in
            Task { @MainActor [weak self] in
                guard let self else { return }
                switch id {
                case GlobalHotKeyManager.regionHotKeyID:
                    await self.captureAndSolveRegion()
                case GlobalHotKeyManager.fullScreenHotKeyID:
                    await self.captureAndSolveFullScreen()
                default:
                    break
                }
            }
        }
        hotKeyManager.register()

        micListener.onSpeechChunk = { [weak self] wav in
            Task { @MainActor [weak self] in
                self?.submitFinal(.me, wav: wav)
            }
        }
        micListener.onInterimChunk = { [weak self] wav in
            Task { @MainActor [weak self] in
                self?.submitInterim(.me, wav: wav)
            }
        }
        let dgMicClient = dgMic
        micListener.onPCMFrame = { frame in dgMicClient.send(frame) }
        micListener.onLevel = { [weak self] level in
            Task { @MainActor [weak self] in self?.micAudioLevel = level }
        }
    }

    private func configureDeepgram(_ dg: DeepgramStreamClient, role: SpeakerRole) {
        dg.onInterim = { [weak self] text in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if role == .me { self.liveMicInterim = text } else { self.liveSystemInterim = text }
            }
        }
        dg.onFinal = { [weak self] text in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if role == .me {
                    self.liveMicInterim = ""
                    self.handleMicTranscript(text)
                } else {
                    self.liveSystemInterim = ""
                    self.handleSystemTranscript(text)
                }
            }
        }
        dg.onStatus = { [weak self] msg in
            Task { @MainActor [weak self] in self?.sttNotice = msg }
        }
        dg.onFail = { [weak self] msg in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if role == .me { self.dgMicActive = false } else { self.dgSystemActive = false }
                self.sttNotice = "\(msg) — переключено на локальний STT"
            }
        }
    }

    // MARK: STT provider resolution

    /// "deepgram" only when selected AND a local key exists; otherwise "local" (with a visible notice).
    private func resolveSTTProvider() -> String {
        guard config.sttProvider == "deepgram" else {
            sttNotice = nil
            return "local"
        }
        let key = UserDefaults.standard.string(forKey: Self.deepgramKeyDefaultsKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if key.isEmpty {
            sttNotice = "Deepgram: ключ не задано — використовую локальний STT"
            return "local"
        }
        return "deepgram"
    }

    private var deepgramKey: String {
        UserDefaults.standard.string(forKey: Self.deepgramKeyDefaultsKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    // MARK: Lifecycle & Backend Sync

    func bootstrap() async {
        await refreshServices()
    }

    func refreshServices() async {
        guard !checkingServices else { return }
        checkingServices = true
        defer { checkingServices = false }

        async let sttTask = client.checkSTTHealth()
        async let brainTask = client.checkBrainHealth()
        let (sttOK, brainInfo) = await (sttTask, brainTask)

        health = ServiceHealth(
            sttOnline: sttOK,
            brainOnline: brainInfo.online,
            brainDetail: brainInfo.detail,
            lastChecked: Date()
        )

        if let cliAvail = brainInfo.cliAvailable {
            config.cliAvailable = cliAvail
        } else {
            let probeBin = config.cliBin.isEmpty
                ? (config.localEngine == "antigravity" ? "agy" : config.localEngine)
                : config.cliBin
            config.cliAvailable = BrainConfig.localCLIAvailable(probeBin)
        }

        if brainInfo.online {
            await refreshBackend()
        }
    }

    func refreshBackend() async {
        do {
            let loadedConfig = try await client.getConfig()
            config = loadedConfig
            lastSavedConfig = loadedConfig
            if loadedConfig.onboardingDone {
                UserDefaults.standard.set(true, forKey: "onboardingDone")
            }
        } catch {
            configFeedback = error.localizedDescription
        }

        do {
            let loadedSkills = try await client.getSkills()
            skills = loadedSkills
            skillFeedback = nil
        } catch {
            skillFeedback = error.localizedDescription
        }

        await refreshLocalEngines()
    }

    func refreshLocalEngines() async {
        guard !refreshingEngines else { return }
        refreshingEngines = true
        defer { refreshingEngines = false }

        let fetched = await client.fetchLocalEngines()
        localEngines = fetched

        let selected = currentLocalEngine
        if selected.kind == .server {
            if config.localBaseURL.isEmpty, !selected.defaultURL.isEmpty {
                config.localBaseURL = selected.defaultURL
            }
            if !selected.models.isEmpty {
                discoveredLocalModels = selected.models
                if config.localModel.isEmpty, let first = selected.models.first {
                    config.localModel = first
                }
            }
        }
    }

    func discoverLocalModels(engine: String, baseURL: String) async {
        guard !discoveringModels else { return }
        discoveringModels = true
        localModelsError = nil
        defer { discoveringModels = false }

        let effectiveURL = baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? LocalEngineInfo.find(engine, in: localEngines).defaultURL
            : baseURL
        let result = await client.discoverLocalModels(engine: engine, baseURL: effectiveURL)
        if result.ok {
            discoveredLocalModels = result.models
            if result.models.isEmpty {
                localModelsError = "Сервер відповів, але моделі не знайдені"
            } else if config.localModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      let first = result.models.first {
                config.localModel = first
            }
        } else {
            discoveredLocalModels = result.models
            localModelsError = result.error ?? "Не вдалося підключитися до локального сервера"
        }
    }

    func selectLocalEngine(_ engineID: String) {
        let oldEngine = currentLocalEngine
        let newEngine = LocalEngineInfo.find(engineID, in: localEngines)
        config.localEngine = newEngine.id
        localModelsError = nil

        // Clear stale cliBin override if it belonged to a previous preset so auto-detect works cleanly
        let trimmedBin = config.cliBin.trimmingCharacters(in: .whitespacesAndNewlines)
        let knownCLIBins: Set<String> = Set(
            localEngines.filter { $0.kind == .cli }.flatMap { eng -> [String] in
                var items = [eng.id, eng.binPath]
                if eng.id == "antigravity" { items.append("agy") }
                if eng.id == "claude" { items.append("/opt/homebrew/bin/claude") }
                return items
            }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        )
        if !trimmedBin.isEmpty && (trimmedBin == oldEngine.binPath || knownCLIBins.contains(trimmedBin)) {
            config.cliBin = ""
        }

        if newEngine.kind == .server {
            if !newEngine.defaultURL.isEmpty {
                config.localBaseURL = newEngine.defaultURL
            }
            discoveredLocalModels = newEngine.models
            if oldEngine.id != newEngine.id {
                config.localModel = newEngine.models.first ?? newEngine.defaultModel
            } else {
                let curModel = config.localModel.trimmingCharacters(in: .whitespacesAndNewlines)
                if curModel.isEmpty {
                    config.localModel = newEngine.models.first ?? newEngine.defaultModel
                }
            }
        } else {
            // CLI engines (antigravity / gemini / codex / qwen / claude): pre-populate model suggestions.
            discoveredLocalModels = newEngine.models
            let suggestions = suggestedModels(for: newEngine)
            let curModel = config.cliModel.trimmingCharacters(in: .whitespacesAndNewlines)
            let belongsToEngine = !curModel.isEmpty
                && (suggestions.contains(curModel) || curModel == newEngine.defaultModel)
            if !belongsToEngine && (oldEngine.id != newEngine.id || curModel.isEmpty) {
                if newEngine.id == "claude" && newEngine.defaultModel.isEmpty {
                    config.cliModel = "haiku"
                } else {
                    config.cliModel = newEngine.defaultModel
                }
            }
        }
    }

    /// Model suggestions for an engine: discovered models, else engine.models, else claude presets.
    func suggestedModels(for engine: LocalEngineInfo) -> [String] {
        LocalEngineInfo.suggestedModels(for: engine, discovered: discoveredLocalModels)
    }

    @discardableResult
    func saveConfig(
        newAPIKey: String? = nil,
        clearAPIKey: Bool = false,
        deepgramApiKey: String? = nil,
        clearDeepgramApiKey: Bool? = nil
    ) async -> Bool {
        let update = BrainConfigUpdate(
            config: config,
            newAPIKey: newAPIKey,
            clearAPIKey: clearAPIKey,
            deepgramApiKey: deepgramApiKey,
            clearDeepgramApiKey: clearDeepgramApiKey
        )
        return await saveConfig(update)
    }

    @discardableResult
    private func saveConfig(_ update: BrainConfigUpdate) async -> Bool {
        savingConfig = true
        configFeedback = nil
        defer { savingConfig = false }

        do {
            let updated = try await client.saveConfig(update)
            let previousProvider = lastSavedConfig.sttProvider
            let previousLang = lastSavedConfig.sttLanguage
            config = updated
            lastSavedConfig = updated
            applyLocalDeepgramKey(from: update)
            health.brainOnline = true
            configFeedback = "Налаштування збережено"
            if previousProvider != updated.sttProvider || previousLang != updated.sttLanguage {
                restartSTTCapture()
            }
            return true
        } catch {
            configFeedback = error.localizedDescription
            return false
        }
    }

    /// Re-applies STT provider/language to live pipelines without toggling capture off/on.
    private func restartSTTCapture() {
        if running {
            dgSystem.stop()
            systemStream.reset()
            liveSystemInterim = ""
            if resolveSTTProvider() == "deepgram" {
                dgSystemActive = true
                dgSystem.start(apiKey: deepgramKey, language: config.sttLanguage)
            } else {
                dgSystemActive = false
            }
        }
        if micWakeEnabled {
            dgMic.stop()
            micStream.reset()
            liveMicInterim = ""
            if resolveSTTProvider() == "deepgram" {
                dgMicActive = true
                dgMic.start(apiKey: deepgramKey, language: config.sttLanguage)
            } else {
                dgMicActive = false
            }
        }
    }

    /// GET /v1/config masks the Deepgram key, so keep a local copy for the direct Swift WebSocket.
    private func applyLocalDeepgramKey(from update: BrainConfigUpdate) {
        if update.clearDeepgramApiKey == true {
            UserDefaults.standard.removeObject(forKey: Self.deepgramKeyDefaultsKey)
        } else if let key = update.deepgramApiKey, !key.isEmpty {
            UserDefaults.standard.set(key, forKey: Self.deepgramKeyDefaultsKey)
        }
    }

    /// Validates the candidate config via `POST /v1/test` FIRST; saves only when the test succeeds,
    /// so a failing candidate never overwrites the previously working saved config.
    func saveAndTestConfig(
        newAPIKey: String? = nil,
        clearAPIKey: Bool = false,
        deepgramApiKey: String? = nil,
        clearDeepgramApiKey: Bool? = nil
    ) async {
        testingConnection = true
        lastTestResult = nil
        defer { testingConnection = false }

        let update = BrainConfigUpdate(
            config: config,
            newAPIKey: newAPIKey,
            clearAPIKey: clearAPIKey,
            deepgramApiKey: deepgramApiKey,
            clearDeepgramApiKey: clearDeepgramApiKey
        )
        let result = await client.testConnection(candidate: update)
        guard result.ok else {
            // Roll back so later unrelated saveConfig() calls can't persist the rejected candidate.
            config = lastSavedConfig
            lastTestResult = result
            configFeedback = "Конфігурацію НЕ збережено: " + result.message
                + (result.hint.isEmpty ? "" : " — " + result.hint)
            return
        }
        health.brainOnline = true
        let saved = await saveConfig(update)
        guard saved else {
            lastTestResult = ConnectionTestResult(
                ok: false,
                message: configFeedback ?? "Не вдалося зберегти конфігурацію",
                latencyMs: result.latencyMs
            )
            return
        }
        lastTestResult = result
    }

    func completeOnboarding() async {
        config.onboardingDone = true
        UserDefaults.standard.set(true, forKey: "onboardingDone")
        _ = await saveConfig()
        hud.showWithoutActivating()
    }

    // MARK: Skills CRUD

    func toggleSkill(_ skill: SkillItem, active: Bool) async {
        guard let idx = skills.firstIndex(where: { $0.id == skill.id }) else { return }
        let old = skills[idx].active
        skills[idx].active = active
        skillFeedback = nil

        let activeIDs = skills.filter(\.active).map(\.id)
        do {
            try await client.updateActiveSkills(activeIDs)
            health.brainOnline = true
        } catch {
            if case BrainClientError.offline = error {
                health.brainOnline = false
            }
            if let revertIdx = skills.firstIndex(where: { $0.id == skill.id }) {
                skills[revertIdx].active = old
            }
            skillFeedback = error.localizedDescription
        }
    }

    @discardableResult
    func createSkill(name: String, description: String = "", content: String, active: Bool = true) async -> Bool {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedContent = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty, !trimmedContent.isEmpty else {
            skillFeedback = "Вкажи назву та текст скіла"
            return false
        }
        skillFeedback = nil
        do {
            _ = try await client.saveSkill(
                name: trimmedName,
                description: description,
                content: trimmedContent,
                active: active
            )
            health.brainOnline = true
            skills = try await client.getSkills()
            skillFeedback = "✓ Скіл «\(trimmedName)» збережено"
            return true
        } catch {
            if case BrainClientError.offline = error {
                health.brainOnline = false
            }
            skillFeedback = error.localizedDescription
            return false
        }
    }

    struct SkillImportEntry: Equatable {
        let name: String
        let fileURL: URL
        let scopeURL: URL
    }

    nonisolated private static let skillTextExtensions: Set<String> = ["md", "markdown", "txt", "prompt"]
    nonisolated private static let skillArchiveExtensions: Set<String> = ["zip", "skill"]
    nonisolated private static let skippedDirectoryNames: Set<String> = [".git", "node_modules", "__macosx", ".svn", ".hg"]
    nonisolated private static let maxSkillFileBytes = 2 * 1024 * 1024
    nonisolated private static let maxArchiveBytes = 20 * 1024 * 1024

    func importSkillFiles(_ urls: [URL]) async {
        guard !urls.isEmpty else { return }
        guard !importingSkills else {
            skillFeedback = "Імпорт уже виконується — зачекай завершення"
            return
        }
        importingSkills = true
        skillFeedback = nil
        defer { importingSkills = false }

        var imported = 0
        var failed = 0
        var lastError: String?
        var tempDirs: [URL] = []
        defer {
            let fm = FileManager.default
            for dir in tempDirs {
                try? fm.removeItem(at: dir)
            }
        }

        let fm = FileManager.default
        var entries: [SkillImportEntry] = []
        var seenPaths: Set<String> = []

        for rawURL in urls {
            let scoped = rawURL.startAccessingSecurityScopedResource()
            let resolvedURL = Self.normalizeFileURL(rawURL)
            var isDir: ObjCBool = false
            let exists = fm.fileExists(atPath: resolvedURL.path, isDirectory: &isDir)
            if !exists {
                if scoped { rawURL.stopAccessingSecurityScopedResource() }
                failed += 1
                lastError = "Файл не знайдено: \(resolvedURL.lastPathComponent)"
                continue
            }

            if isDir.boolValue {
                Self.collectSkillEntries(
                    in: resolvedURL,
                    scopeURL: rawURL,
                    depth: 0,
                    maxDepth: 4,
                    into: &entries,
                    seenPaths: &seenPaths
                )
                if scoped { rawURL.stopAccessingSecurityScopedResource() }
            } else if Self.isZipArchive(resolvedURL) {
                do {
                    let extractedDir = try await Self.extractZipArchive(resolvedURL)
                    tempDirs.append(extractedDir)
                    let beforeCount = entries.count
                    Self.collectSkillEntries(
                        in: extractedDir,
                        scopeURL: extractedDir,
                        depth: 0,
                        maxDepth: 4,
                        into: &entries,
                        seenPaths: &seenPaths
                    )
                    if entries.count == beforeCount {
                        failed += 1
                        lastError = "В архіві \(resolvedURL.lastPathComponent) не знайдено .md / .txt або SKILL.md"
                    }
                } catch {
                    failed += 1
                    lastError = error.localizedDescription
                }
                if scoped { rawURL.stopAccessingSecurityScopedResource() }
            } else {
                let name = Self.derivedSkillName(for: resolvedURL)
                let key = resolvedURL.path
                if seenPaths.insert(key).inserted {
                    entries.append(SkillImportEntry(name: name, fileURL: resolvedURL, scopeURL: rawURL))
                }
                if scoped { rawURL.stopAccessingSecurityScopedResource() }
            }
        }

        if entries.isEmpty {
            skillFeedback = lastError ?? "Не знайдено .md / .txt файлів або SKILL.md у вибраній папці"
            return
        }

        var brainOffline = false
        for entry in entries {
            let scoped = entry.scopeURL.startAccessingSecurityScopedResource()
            defer { if scoped { entry.scopeURL.stopAccessingSecurityScopedResource() } }
            do {
                let text = try Self.decodeSkillText(from: entry.fileURL)
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else {
                    failed += 1
                    lastError = "Порожній файл: \(entry.fileURL.lastPathComponent)"
                    continue
                }
                _ = try await client.saveSkill(name: entry.name, content: trimmed, active: true)
                health.brainOnline = true
                imported += 1
            } catch let err as BrainClientError {
                failed += 1
                lastError = err.localizedDescription
                if case .offline = err {
                    health.brainOnline = false
                    brainOffline = true
                    break
                }
            } catch {
                failed += 1
                lastError = error.localizedDescription
            }
        }

        if !brainOffline {
            do {
                skills = try await client.getSkills()
                health.brainOnline = true
            } catch {
                if case BrainClientError.offline = error {
                    health.brainOnline = false
                }
                lastError = lastError ?? error.localizedDescription
            }
        }

        if imported > 0 && failed == 0 {
            skillFeedback = "✓ Завантажено скілів: \(imported)"
        } else if imported > 0 && failed > 0 {
            skillFeedback = "✓ Завантажено: \(imported), пропущено: \(failed) (\(lastError ?? ""))"
        } else {
            let hint = lastError ?? "перевір, чи запущений brain.py (./start.sh)"
            skillFeedback = "Помилка імпорту: \(hint)"
        }
    }

    nonisolated static func normalizeFileURL(_ url: URL) -> URL {
        let pathURL = (url as NSURL).filePathURL ?? url
        return pathURL.standardizedFileURL
    }

    nonisolated static func derivedSkillName(for fileURL: URL) -> String {
        let stem = fileURL.deletingPathExtension().lastPathComponent
        if stem.lowercased() == "skill" {
            let parent = fileURL.deletingLastPathComponent().lastPathComponent
            return parent.isEmpty ? "Скіл" : parent
        }
        return stem.isEmpty ? "Скіл" : stem
    }

    nonisolated static func collectSkillEntries(
        in dirURL: URL,
        scopeURL: URL,
        depth: Int,
        maxDepth: Int,
        into entries: inout [SkillImportEntry],
        seenPaths: inout Set<String>
    ) {
        let fm = FileManager.default
        if let skillDoc = findSkillMarkdown(in: dirURL, fm: fm) {
            let key = skillDoc.standardizedFileURL.path
            if seenPaths.insert(key).inserted {
                let folderName = dirURL.lastPathComponent
                let name = folderName.isEmpty ? "Скіл" : folderName
                entries.append(SkillImportEntry(name: name, fileURL: skillDoc, scopeURL: scopeURL))
            }
            return
        }

        guard let children = try? fm.contentsOfDirectory(
            at: dirURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsPackageDescendants]
        ) else {
            return
        }

        for child in children.sorted(by: { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }) {
            let fname = child.lastPathComponent
            if fname == ".DS_Store" || skippedDirectoryNames.contains(fname.lowercased()) {
                continue
            }
            var childIsDir: ObjCBool = false
            guard fm.fileExists(atPath: child.path, isDirectory: &childIsDir) else { continue }
            if childIsDir.boolValue {
                if depth < maxDepth {
                    collectSkillEntries(
                        in: child,
                        scopeURL: scopeURL,
                        depth: depth + 1,
                        maxDepth: maxDepth,
                        into: &entries,
                        seenPaths: &seenPaths
                    )
                }
            } else if skillTextExtensions.contains(child.pathExtension.lowercased()) {
                let key = child.standardizedFileURL.path
                if seenPaths.insert(key).inserted {
                    entries.append(SkillImportEntry(
                        name: derivedSkillName(for: child),
                        fileURL: child,
                        scopeURL: scopeURL
                    ))
                }
            }
        }
    }

    nonisolated private static func findSkillMarkdown(in dirURL: URL, fm: FileManager) -> URL? {
        for candidate in ["SKILL.md", "skill.md", "Skill.md"] {
            let url = dirURL.appendingPathComponent(candidate)
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue {
                return url
            }
        }
        return nil
    }

    private static func isZipArchive(_ url: URL) -> Bool {
        skillArchiveExtensions.contains(url.pathExtension.lowercased())
    }

    private static func extractZipArchive(_ archiveURL: URL) async throws -> URL {
        let attrs = try FileManager.default.attributesOfItem(atPath: archiveURL.path)
        if let size = attrs[.size] as? Int, size > maxArchiveBytes {
            throw NSError(
                domain: "helper",
                code: 3,
                userInfo: [NSLocalizedDescriptionKey: "Архів завеликий (>20 МБ): \(archiveURL.lastPathComponent)"]
            )
        }
        let header: Data
        do {
            let fh = try FileHandle(forReadingFrom: archiveURL)
            defer { try? fh.close() }
            header = (try? fh.read(upToCount: 4)) ?? Data()
        } catch {
            header = Data()
        }
        let magic = [UInt8](header)
        guard magic.count >= 4, magic[0] == 0x50, magic[1] == 0x4B, (magic[2] == 0x03 || magic[2] == 0x05) else {
            throw NSError(
                domain: "helper",
                code: 4,
                userInfo: [NSLocalizedDescriptionKey: "Пошкоджений або непідтримуваний архів: \(archiveURL.lastPathComponent)"]
            )
        }
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pluely-skill-import-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
                proc.arguments = ["-xk", archiveURL.path, tempDir.path]
                let errPipe = Pipe()
                proc.standardError = errPipe
                do {
                    try proc.run()
                    proc.waitUntilExit()
                    if proc.terminationStatus == 0 {
                        continuation.resume(returning: tempDir)
                    } else {
                        try? FileManager.default.removeItem(at: tempDir)
                        continuation.resume(throwing: NSError(
                            domain: "helper",
                            code: 4,
                            userInfo: [NSLocalizedDescriptionKey: "Не вдалося розпакувати архів \(archiveURL.lastPathComponent)"]
                        ))
                    }
                } catch {
                    try? FileManager.default.removeItem(at: tempDir)
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    nonisolated static func decodeSkillText(from url: URL) throws -> String {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        if let size = attrs?[.size] as? Int, size > maxSkillFileBytes {
            throw NSError(
                domain: "helper",
                code: 5,
                userInfo: [NSLocalizedDescriptionKey: "Файл завеликий (>2 МБ): \(url.lastPathComponent)"]
            )
        }
        let data = try Data(contentsOf: url)
        return try decodeSkillText(data: data, filename: url.lastPathComponent)
    }

    nonisolated static func decodeSkillText(data: Data, filename: String) throws -> String {
        guard !data.isEmpty else { return "" }
        guard data.count <= maxSkillFileBytes else {
            throw NSError(
                domain: "helper",
                code: 5,
                userInfo: [NSLocalizedDescriptionKey: "Файл завеликий (>2 МБ): \(filename)"]
            )
        }

        let bytes = [UInt8](data.prefix(8))
        let hasUTF16BOM = bytes.count >= 2 && ((bytes[0] == 0xFF && bytes[1] == 0xFE) || (bytes[0] == 0xFE && bytes[1] == 0xFF))
        let hasKnownBinaryHeader =
            bytes.starts(with: [0x25, 0x50, 0x44, 0x46]) // %PDF
            || bytes.starts(with: [0x89, 0x50, 0x4E, 0x47]) // PNG
            || bytes.starts(with: [0xFF, 0xD8, 0xFF]) // JPEG
            || bytes.starts(with: [0x47, 0x49, 0x46, 0x38]) // GIF
            || bytes.starts(with: [0x50, 0x4B, 0x03, 0x04]) // ZIP/DOCX
            || bytes.starts(with: [0xCF, 0xFA, 0xED, 0xFE]) // Mach-O

        if hasKnownBinaryHeader || (!hasUTF16BOM && data.contains(0x00)) {
            throw NSError(
                domain: "helper",
                code: 6,
                userInfo: [NSLocalizedDescriptionKey: "Файл «\(filename)» не є текстовим. Обери .md / .txt, папку зі SKILL.md або .zip/.skill архів."]
            )
        }

        let decoded: String?
        if hasUTF16BOM {
            decoded = String(data: data, encoding: .utf16)
        } else if let utf8 = String(data: data, encoding: .utf8) {
            decoded = utf8
        } else if let cp1251 = String(data: data, encoding: .windowsCP1251), Self.looksLikeReadableText(cp1251) {
            decoded = cp1251
        } else {
            decoded = nil
        }

        guard var text = decoded else {
            throw NSError(
                domain: "helper",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Не вдалося прочитати текст файлу «\(filename)» (підтримуються UTF-8, UTF-16, Windows-1251)"]
            )
        }

        while text.hasPrefix("\u{FEFF}") {
            text.removeFirst()
        }
        return text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
    }

    nonisolated private static func looksLikeReadableText(_ text: String) -> Bool {
        guard !text.isEmpty else { return true }
        var controlCount = 0
        var total = 0
        for scalar in text.unicodeScalars {
            total += 1
            let v = scalar.value
            if v < 0x20 && v != 0x09 && v != 0x0A && v != 0x0D {
                controlCount += 1
            }
        }
        return Double(controlCount) / Double(max(1, total)) < 0.02
    }

    func deleteSkill(_ skill: SkillItem) async {
        skillFeedback = nil
        do {
            try await client.deleteSkill(id: skill.id)
            health.brainOnline = true
            skills.removeAll { $0.id == skill.id }
        } catch {
            if case BrainClientError.offline = error {
                health.brainOnline = false
            }
            skillFeedback = error.localizedDescription
        }
    }

    // MARK: Audio Capture & Transcription Queue

    func toggle() {
        guard !starting else { return }
        if running {
            running = false
            systemStream.reset()
            capture.stop()
            dgSystem.stop()
            dgSystemActive = false
            systemAudioLevel = 0
            liveSystemInterim = ""
            status = "зупинено"
        } else {
            starting = true
            status = "запускаю запис…"
            let provider = resolveSTTProvider()
            Task {
                defer { starting = false }
                do {
                    try await capture.start()
                    running = true
                    if provider == "deepgram" {
                        dgSystemActive = true
                        dgSystem.start(apiKey: deepgramKey, language: config.sttLanguage)
                    } else {
                        dgSystemActive = false
                    }
                    status = "слухаю звук системи…"
                } catch {
                    running = false
                    status = "помилка: \(error.localizedDescription). Дай дозвіл Screen & System Audio Recording і перезапусти."
                }
            }
        }
    }

    private func stream(for role: SpeakerRole) -> SpeakerStream {
        role == .me ? micStream : systemStream
    }

    private func isCapturing(_ role: SpeakerRole) -> Bool {
        role == .me ? micWakeEnabled : running
    }

    private func usesDeepgram(_ role: SpeakerRole) -> Bool {
        role == .me ? dgMicActive : dgSystemActive
    }

    // Final (utterance-complete) chunks: serial queue per speaker, always applied.
    private func submitFinal(_ role: SpeakerRole, wav: Data) {
        guard isCapturing(role), !usesDeepgram(role) else { return }
        let s = stream(for: role)
        s.seq += 1
        s.minAcceptSeq = s.seq          // any interim issued before this final is now stale
        s.latestInterim = nil
        let limit = role == .me ? 4 : maxPendingChunks
        if s.pendingFinals.count >= limit { s.pendingFinals.removeFirst() }
        s.pendingFinals.append((s.seq, wav))
        guard !s.finalBusy else { return }
        s.finalBusy = true
        Task { await drainFinals(role) }
    }

    private func drainFinals(_ role: SpeakerRole) async {
        let s = stream(for: role)
        defer { s.finalBusy = false }
        while !s.pendingFinals.isEmpty {
            guard isCapturing(role) else { s.pendingFinals.removeAll(); break }
            let (seq, wav) = s.pendingFinals.removeFirst()
            if role == .me {
                await processMicFinal(seq: seq, wav: wav)
            } else {
                await processSystemFinal(seq: seq, wav: wav)
            }
        }
    }

    // Interim snapshots: only the newest is kept; run alongside finals so they never wait behind them.
    private func submitInterim(_ role: SpeakerRole, wav: Data) {
        guard isCapturing(role), !usesDeepgram(role) else { return }
        let s = stream(for: role)
        s.seq += 1
        s.latestInterim = (s.seq, wav)
        guard !s.interimBusy else { return }
        s.interimBusy = true
        Task { await drainInterims(role) }
    }

    private func drainInterims(_ role: SpeakerRole) async {
        let s = stream(for: role)
        defer { s.interimBusy = false }
        while let (seq, wav) = s.latestInterim {
            s.latestInterim = nil
            guard isCapturing(role) else { break }
            let result = await client.transcribe(wav: wav, language: config.sttLanguage)
            // Drop if a newer interim was issued/applied, or a final has been issued since.
            guard seq >= s.minAcceptSeq, seq > s.lastAppliedSeq, isCapturing(role) else { continue }
            if case .text(let text) = result {
                s.lastAppliedSeq = seq
                if role == .me { liveMicInterim = text } else { liveSystemInterim = text }
            }
        }
    }

    private func processSystemFinal(seq: Int, wav: Data) async {
        guard running else { return }
        status = "розпізнаю…"
        let result = await client.transcribe(wav: wav, language: config.sttLanguage)
        systemStream.lastAppliedSeq = max(systemStream.lastAppliedSeq, seq)
        liveSystemInterim = ""
        switch result {
        case .error(let msg):
            health.sttOnline = false
            status = msg
        case .empty:
            health.sttOnline = true
            status = running ? "слухаю звук системи…" : "зупинено"
        case .text(let text):
            health.sttOnline = true
            handleSystemTranscript(text)
            status = running ? "слухаю звук системи…" : "зупинено"
        }
    }

    private func processMicFinal(seq: Int, wav: Data) async {
        let result = await client.transcribe(wav: wav, language: config.sttLanguage)
        micStream.lastAppliedSeq = max(micStream.lastAppliedSeq, seq)
        liveMicInterim = ""
        guard micWakeEnabled else { return }
        switch result {
        case .error:
            health.sttOnline = false
            micStatus = "STT (:8786) недоступний"
        case .empty:
            health.sttOnline = true
        case .text(let spoken):
            health.sttOnline = true
            handleMicTranscript(spoken)
        }
    }

    /// Finalized interviewer/system-audio utterance (from local Whisper or Deepgram).
    private func handleSystemTranscript(_ text: String) {
        appendTranscript(.interviewer, text)
        if autoHints && MicIntent.looksLikeQuestion(text) {
            Task { await suggest(auto: true) }
        }
    }

    private func appendTranscript(_ role: SpeakerRole, _ text: String) {
        transcriptItems.append(TranscriptItem(speaker: role, text: text))
        if transcriptItems.count > maxLines {
            transcriptItems.removeFirst(transcriptItems.count - maxLines)
        }
        let tag = TranscriptFormatter.label(for: role)
        transcript.append("\(tag): \(text)")
        if transcript.count > 40 { transcript.removeFirst(transcript.count - 40) }
        appendLine(Line(text: role == .me ? "🎤 \(text)" : text, isHint: false))
    }

    // MARK: Streaming LLM

    /// Auto/⌘↩ hint from the recent speaker-tagged transcript.
    /// `auto: true` (STT-triggered) never interrupts a live answer; manual calls restart immediately.
    func suggest(auto: Bool = false) async {
        if auto && (isStreaming || thinking) { return }
        let context = TranscriptFormatter.format(transcriptItems, limit: contextTurns)
        guard !context.isEmpty else { return }
        await runStream(content: Self.hintPrompt(context: context, question: nil))
    }

    /// Answer an explicit question (manual input or a clicked transcript item). Cancels any stale stream.
    func askQuestion(_ text: String, sourceLabel: String? = nil) {
        let q = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        let context = TranscriptFormatter.format(transcriptItems, limit: contextTurns)
        let content = Self.hintPrompt(context: context, question: q)
        if let sourceLabel, !sourceLabel.isEmpty { status = "відповідаю: \(sourceLabel)" }
        Task { await runStream(content: content) }
    }

    nonisolated static func hintPrompt(context: String, question: String?) -> String {
        var out = "Транскрипт розмови ([Співрозмовник] — той, хто питає; [Я] — користувач):\n\(context.isEmpty ? "(порожньо)" : context)"
        if let question, !question.isEmpty {
            out += "\n\nПитання, на яке потрібно відповісти:\n\(question)"
        }
        return out
    }

    func stopStreaming() {
        activeStreamTask?.cancel()
        activeStreamTask = nil
        isStreaming = false
        thinking = false
    }

    private func runStream(content: String) async {
        // Newest request wins: cancel any stale in-flight stream.
        activeStreamTask?.cancel()
        let streamID = UUID()
        activeStreamID = streamID

        thinking = true
        isStreaming = false
        lastTTFTMs = nil
        showHUD()
        appendHint("")
        let hintID = hints[hints.count - 1].id

        let started = CFAbsoluteTimeGetCurrent()
        let box = StreamBuffer()
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.activeStreamID == streamID {
                    self.isStreaming = false
                    self.thinking = false
                    self.activeStreamTask = nil
                }
            }
            // UI flusher: ~40 ms cadence keeps Markdown rendering smooth.
            let flusher = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(40))
                    guard let self, self.activeStreamID == streamID else { return }
                    if let text = box.takeIfDirty() {
                        self.updateHint(id: hintID, text: text)
                    }
                }
            }
            defer { flusher.cancel() }

            do {
                let answer = try await self.client.streamHint(
                    messages: [["role": "user", "content": content]],
                    onDelta: { delta in
                        let first = box.append(delta)
                        if first {
                            let ms = Int((CFAbsoluteTimeGetCurrent() - started) * 1000)
                            // `self` is already strongly bound by the outer `guard let self`;
                            // this short-lived hop is guarded by activeStreamID.
                            Task { @MainActor in
                                guard self.activeStreamID == streamID else { return }
                                self.lastTTFTMs = ms
                                self.isStreaming = true
                                self.thinking = false
                            }
                        }
                    }
                )
                self.health.brainOnline = true
                let finalText = answer.isEmpty ? box.text.trimmingCharacters(in: .whitespacesAndNewlines) : answer
                if finalText.isEmpty {
                    self.removeHint(id: hintID)
                } else {
                    self.updateHint(id: hintID, text: finalText)
                    self.appendLine(Line(text: finalText, isHint: true))
                }
                if self.activeStreamID == streamID {
                    self.status = self.running ? "слухаю звук системи…" : "готово"
                }
            } catch is CancellationError {
                // Stopped or superseded: keep whatever partial text was already streamed.
                self.keepPartial(box, hintID: hintID)
            } catch {
                self.keepPartial(box, hintID: hintID)
                if self.activeStreamID == streamID {
                    if case BrainClientError.offline = error { self.health.brainOnline = false }
                    self.status = error.localizedDescription
                }
            }
        }
        activeStreamTask = task
        await task.value
    }

    private func updateHint(id: UUID, text: String) {
        guard let idx = hints.firstIndex(where: { $0.id == id }) else { return }
        guard hints[idx].text != text else { return }
        hints[idx].text = text
    }

    private func keepPartial(_ box: StreamBuffer, hintID: UUID) {
        let partial = box.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if partial.isEmpty {
            removeHint(id: hintID)
        } else {
            updateHint(id: hintID, text: partial)
        }
    }

    private func removeHint(id: UUID) {
        hints.removeAll { $0.id == id }
        currentHintIndex = min(max(0, currentHintIndex), max(0, hints.count - 1))
    }

    /// Thread-safe accumulator shared between the SSE delta callback and the UI flusher.
    private final class StreamBuffer: @unchecked Sendable {
        private let lock = NSLock()
        private var buf = ""
        private var dirty = false
        private var gotFirst = false

        /// Returns true on the very first non-empty token.
        func append(_ s: String) -> Bool {
            lock.withLock {
                buf += s
                dirty = true
                if !gotFirst && !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    gotFirst = true
                    return true
                }
                return false
            }
        }

        func takeIfDirty() -> String? {
            lock.withLock {
                guard dirty else { return nil }
                dirty = false
                return buf
            }
        }

        var text: String { lock.withLock { buf } }
    }

    func clear() {
        lines.removeAll()
        transcript.removeAll()
        transcriptItems.removeAll()
        liveSystemInterim = ""
        liveMicInterim = ""
        systemStream.reset()
        micStream.reset()
        clearHints()
    }

    // MARK: Screenshot-to-AI (Region & Full Screen)

    func captureAndSolveRegion(prompt: String? = nil) async {
        guard !solvingScreenshot else { return }
        solvingScreenshot = true
        defer { solvingScreenshot = false }

        let wasHUDVisible = hud.isVisible
        if wasHUDVisible {
            hud.hide()
            try? await Task.sleep(for: .milliseconds(120))
        }

        status = "обери область екрана (Esc — скасувати)…"
        do {
            guard let shot = try await ScreenCaptureService.captureInteractiveRegion() else {
                if wasHUDVisible {
                    hud.showWithoutActivating()
                }
                status = running ? "слухаю звук системи…" : "зупинено"
                return
            }
            await solveCapturedShot(shot, label: "Скріншот області", prompt: prompt)
        } catch {
            if wasHUDVisible {
                hud.showWithoutActivating()
            }
            status = "помилка скріншота: \(error.localizedDescription)"
        }
    }

    func captureAndSolveFullScreen(prompt: String? = nil) async {
        guard !solvingScreenshot else { return }
        solvingScreenshot = true
        defer { solvingScreenshot = false }

        status = "роблю скріншот екрана…"
        do {
            let shot = try await ScreenCaptureService.captureFullScreen()
            await solveCapturedShot(shot, label: "Скріншот екрана", prompt: prompt)
        } catch {
            status = "помилка скріншота: \(error.localizedDescription)"
        }
    }

    private func solveCapturedShot(_ shot: CapturedShot, label: String, prompt: String?) async {
        appendLine(Line(text: "📸 \(label)", isHint: false))
        status = "аналізую скріншот…"

        let recentContext = TranscriptFormatter.format(transcriptItems, limit: 6)
        let result = await client.solveVision(
            imageBase64: shot.imageBase64,
            mimeType: shot.mimeType,
            ocrText: shot.ocrText,
            prompt: prompt,
            context: recentContext.isEmpty ? nil : recentContext
        )

        switch result {
        case .success(let res):
            health.brainOnline = true
            appendHint(res.answer)
            appendLine(Line(text: res.answer, isHint: true))
            showHUD()
            let modeTag = res.usedVision ? "vision" : "OCR"
            status = running ? "слухаю звук системи… (скріншот: \(modeTag))" : "готово (скріншот: \(modeTag))"
        case .failure(let err):
            if case .offline = err {
                health.brainOnline = false
            }
            status = "помилка скріншота: \(err.localizedDescription)"
        }
    }

    // MARK: Microphone Wake-Phrase

    func toggleMicWake(_ enabled: Bool) {
        if !enabled {
            micListener.stop()
            dgMic.stop()
            dgMicActive = false
            micStream.reset()
            micWakeEnabled = false
            micAudioLevel = 0
            liveMicInterim = ""
            micStatus = "вимкнено"
            return
        }

        micStatus = "запит доступу…"
        let provider = resolveSTTProvider()
        Task {
            let granted = await MicWakeListener.requestPermission()
            guard granted else {
                micWakeEnabled = false
                micStatus = "немає доступу до мікрофона"
                return
            }
            do {
                try micListener.start()
                micWakeEnabled = true
                if provider == "deepgram" {
                    dgMicActive = true
                    dgMic.start(apiKey: deepgramKey, language: config.sttLanguage)
                } else {
                    dgMicActive = false
                }
                micStatus = "● Слухаю фразу…"
            } catch {
                micWakeEnabled = false
                micStatus = "помилка мікрофона: \(error.localizedDescription)"
            }
        }
    }

    /// Finalized text spoken into the microphone (local Whisper or Deepgram).
    func handleMicTranscript(_ spoken: String) {
        let text = spoken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        lastMicHeard = text

        let phrases = Self.splitPhrases(wakePhrasesText) + Self.splitPhrases(Self.defaultWakePhrases)
        if WakePhraseMatcher.matches(spoken: text, phrases: phrases) {
            let now = Date()
            guard now.timeIntervalSince(lastWakeTime) >= 3.5 else { return }
            lastWakeTime = now
            micStatus = "● Команда → скріншот!"
            Task {
                await captureAndSolveFullScreen(prompt: text)
                lastWakeTime = Date()
                try? await Task.sleep(for: .seconds(3))
                if micWakeEnabled { micStatus = "● Слухаю фразу…" }
            }
            return
        }

        guard config.micMode == "qa_and_commands" else { return }
        appendTranscript(.me, text)
        if autoHints && MicIntent.shouldAutoAnswer(text) {
            Task { await suggest(auto: true) }
        }
    }

    nonisolated static func splitPhrases(_ text: String) -> [String] {
        text.components(separatedBy: CharacterSet(charactersIn: ",;\n"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    nonisolated static func matchesWakePhrase(_ spoken: String, phrasesText: String) -> Bool {
        WakePhraseMatcher.matches(spoken: spoken, phrases: splitPhrases(phrasesText))
    }

    nonisolated static func normalizeForMatch(_ text: String) -> String {
        WakePhraseMatcher.normalize(text)
    }
}

// MARK: - Fuzzy wake-phrase matching

enum WakePhraseMatcher {
    private static let cyrillicFold: [Character: Character] = [
        "і": "и", "ї": "и", "ы": "и", "є": "е", "ё": "е", "ґ": "г",
    ]

    /// Lowercase, strip punctuation/hyphens, fold Cyrillic lookalikes, collapse whitespace.
    static func normalize(_ text: String) -> String {
        let mapped = text.lowercased().unicodeScalars.map { scalar -> Character in
            guard CharacterSet.alphanumerics.contains(scalar) else { return " " }
            let ch = Character(scalar)
            return cyrillicFold[ch] ?? ch
        }
        return String(mapped).split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    static func levenshtein(_ a: [Character], _ b: [Character]) -> Int {
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var prev = Array(0...b.count)
        var cur = [Int](repeating: 0, count: b.count + 1)
        for i in 1...a.count {
            cur[0] = i
            for j in 1...b.count {
                let cost = a[i - 1] == b[j - 1] ? 0 : 1
                cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + cost)
            }
            swap(&prev, &cur)
        }
        return prev[b.count]
    }

    static func matches(spoken: String, phrases: [String]) -> Bool {
        let spokenN = normalize(spoken)
        guard !spokenN.isEmpty else { return false }
        let spokenStripped = spokenN.replacingOccurrences(of: " ", with: "")
        let tokens = spokenN.split(separator: " ").map(String.init)

        for raw in phrases {
            let p = normalize(raw)
            guard !p.isEmpty else { continue }
            if spokenN.contains(p) { return true }

            let pStripped = p.replacingOccurrences(of: " ", with: "")
            // Space-insensitive: "screen shot" <-> "screenshot", "скрін шот" <-> "скріншот".
            if pStripped.count >= 5, spokenStripped.contains(pStripped) { return true }

            // Fuzzy token-window Levenshtein.
            let target = Array(pStripped)
            let k = p.split(separator: " ").count
            // Multi-word phrases use exact normalized/folded match (prevents past-tense false
            // positives like "я вирішив задачу" vs "виріши задачу"); single words use fuzzy Levenshtein.
            let maxDist: Int
            if k >= 2 {
                maxDist = 0
            } else {
                maxDist = target.count >= 6 ? 2 : (target.count >= 4 ? 1 : 0)
            }
            guard maxDist > 0, !tokens.isEmpty else { continue }
            let minWin = max(1, k - 1)
            let maxWin = min(tokens.count, k + 1)
            guard minWin <= maxWin else { continue }
            for size in minWin...maxWin {
                for start in 0...(tokens.count - size) {
                    let window = Array(tokens[start..<(start + size)].joined())
                    if abs(window.count - target.count) > maxDist { continue }
                    if levenshtein(window, target) <= maxDist { return true }
                }
            }
        }
        return false
    }
}

extension Helper {
    // MARK: Hints & HUD

    func appendHint(_ text: String) {
        hints.append(HintItem(text: text))
        if hints.count > maxHints {
            hints.removeFirst(hints.count - maxHints)
        }
        currentHintIndex = max(0, hints.count - 1)
    }

    func previousHint() {
        guard canGoPreviousHint else { return }
        currentHintIndex -= 1
    }

    func nextHint() {
        guard canGoNextHint else { return }
        currentHintIndex += 1
    }

    func clearHints() {
        hints.removeAll()
        currentHintIndex = 0
    }

    func toggleHUD() {
        hud.toggle()
    }

    func showHUD() {
        hud.showWithoutActivating()
    }

    func updateHUDStyle(onTop: Bool, hideFromShare: Bool) {
        hud.updateWindowStyle(onTop: onTop, hideFromShare: hideFromShare)
    }

    private func appendLine(_ line: Line) {
        lines.append(line)
        if lines.count > maxLines {
            lines.removeFirst(lines.count - maxLines)
        }
    }

    private func looksLikeQuestion(_ t: String) -> Bool {
        MicIntent.looksLikeQuestion(t)
    }
}

// MARK: - App Entry Point

@main
struct HelperApp: App {
    @StateObject private var h = Helper()

    var body: some Scene {
        Window("Claude Помічник", id: "main") {
            ContentView(h: h)
        }
        .defaultSize(width: 620, height: 660)
    }
}
