// Main macOS 14+ SwiftUI views: WindowAccessor, Control Center (3 tabs: Пульт / Мозок і Контекст / Скіли),
// first-run Onboarding Wizard (Steps 1-3) and the Permissions & Hotkeys sheet.
import SwiftUI
import AppKit
import UniformTypeIdentifiers

// MARK: - Window Accessor

private final class WindowObserverView: NSView {
    var configure: ((NSWindow) -> Void)?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let w = window { configure?(w) }
    }
}

struct WindowAccessor: NSViewRepresentable {
    let configure: (NSWindow) -> Void

    func makeNSView(context: Context) -> NSView {
        let v = WindowObserverView()
        v.configure = configure
        return v
    }

    func updateNSView(_ v: NSView, context: Context) {
        guard let obs = v as? WindowObserverView else { return }
        obs.configure = configure
        if let w = obs.window { configure(w) }
    }
}

// MARK: - Root Content View (Control Center)

enum AppTab: Hashable {
    case pult
    case brain
    case skills
}

@MainActor
private final class ContentViewUIState: ObservableObject {
    @Published var selectedTab: AppTab = .pult
    @Published var showPermissions = false
}

struct ContentView: View {
    @ObservedObject var h: Helper
    @AppStorage("onboardingDone") private var onboardingDone = false
    @AppStorage("alwaysOnTop") private var onTop = true
    @AppStorage("hideFromShare") private var hideFromShare = true
    @StateObject private var ui = ContentViewUIState()

    var body: some View {
        Group {
            if !onboardingDone {
                OnboardingWizardView(h: h, embedded: false) {
                    onboardingDone = true
                    ui.selectedTab = .pult
                }
            } else {
                controlCenter
            }
        }
        .frame(minWidth: 700, minHeight: 620)
        .background(WindowAccessor { w in
            w.level = onTop ? .floating : .normal
            w.sharingType = hideFromShare ? .none : .readOnly
        })
        .task {
            h.updateHUDStyle(onTop: onTop, hideFromShare: hideFromShare)
            await h.bootstrap()
        }
        .onChange(of: onTop) {
            h.updateHUDStyle(onTop: onTop, hideFromShare: hideFromShare)
        }
        .onChange(of: hideFromShare) {
            h.updateHUDStyle(onTop: onTop, hideFromShare: hideFromShare)
        }
        .sheet(isPresented: $ui.showPermissions) {
            PermissionsSheet(h: h)
        }
    }

    private var controlCenter: some View {
        VStack(spacing: 0) {
            topNavigationBar
            Divider()

            VStack(spacing: 8) {
                OfflineBrainBanner(h: h)
                    .padding(.horizontal, 14)
                    .padding(.top, h.health.brainOnline ? 0 : 8)

                Group {
                    switch ui.selectedTab {
                    case .pult:
                        PultTabView(h: h, onTop: $onTop, hideFromShare: $hideFromShare)
                    case .brain:
                        BrainContextTabView(h: h)
                    case .skills:
                        SkillsTabView(h: h)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            Divider()
            footerBar
        }
    }

    // MARK: Top navigation

    private var topNavigationBar: some View {
        HStack(spacing: 6) {
            tabButton(.pult, title: "🎛 Пульт")
            tabButton(.brain, title: "🧠 Мозок і Контекст")
            tabButton(.skills, title: "🧩 Скіли")

            Spacer(minLength: 8)

            healthDot(
                "STT",
                online: h.health.sttOnline,
                detail: h.health.sttOnline ? "STT онлайн (:8786). Натисни, щоб перевірити знову" : "STT недоступний — запусти ./start.sh"
            )
            healthDot(
                "AI",
                online: h.health.brainOnline,
                detail: h.health.brainOnline ? "Brain онлайн (:8787) · \(h.activeModeSummary)" : "Brain недоступний — запусти ./start.sh"
            )
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    private func tabButton(_ tab: AppTab, title: String) -> some View {
        let selected = ui.selectedTab == tab
        return Button {
            ui.selectedTab = tab
        } label: {
            Text(title)
                .font(.subheadline.weight(selected ? .semibold : .regular))
                .foregroundStyle(selected ? Color.accentColor : Color.primary)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(
                    Capsule().fill(selected ? Color.accentColor.opacity(0.16) : Color.clear)
                )
                .overlay(
                    Capsule().stroke(selected ? Color.accentColor.opacity(0.55) : Color.secondary.opacity(0.18), lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
    }

    private func healthDot(_ label: String, online: Bool, detail: String) -> some View {
        Button {
            Task { await h.refreshServices() }
        } label: {
            HStack(spacing: 5) {
                if h.checkingServices {
                    ProgressView().controlSize(.mini)
                } else {
                    Circle()
                        .fill(online ? Color.green : Color.red)
                        .frame(width: 8, height: 8)
                }
                Text(label)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Color.secondary.opacity(0.10), in: Capsule())
        }
        .buttonStyle(.plain)
        .help(detail)
    }

    // MARK: Footer

    private var footerBar: some View {
        HStack(spacing: 10) {
            Button {
                ui.showPermissions = true
            } label: {
                Label("Перевірити дозволи macOS", systemImage: "lock.shield")
            }
            .controlSize(.small)

            Spacer()

            if h.thinking || h.solvingScreenshot {
                ProgressView().controlSize(.mini)
            }
            Text(h.thinking ? "AI думає…" : h.status)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)

            Text(h.activeModeSummary)
                .font(.caption.weight(.semibold))
                .lineLimit(1)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Color.accentColor.opacity(0.14), in: Capsule())
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
    }
}

// MARK: - Offline Banner

struct OfflineBrainBanner: View {
    @ObservedObject var h: Helper

    var body: some View {
        if !h.health.brainOnline {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Сервіс Brain (:8787) недоступний")
                        .font(.subheadline.weight(.semibold))
                    Text("Запусти ./start.sh у терміналі, щоб зберігати налаштування та отримувати підказки.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    Task { await h.refreshServices() }
                } label: {
                    if h.checkingServices {
                        ProgressView().controlSize(.small)
                    } else {
                        Text("Перевірити сервіси")
                    }
                }
                .controlSize(.small)
                .disabled(h.checkingServices)
            }
            .padding(10)
            .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(Color.orange.opacity(0.35), lineWidth: 1)
            )
        }
    }
}

// MARK: - Permissions & Hotkeys Sheet

struct PermissionsSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var h: Helper

    private let hotkeys: [(String, String)] = [
        ("⌘R", "Увімкнути / вимкнути звук перемовин"),
        ("⇧⌘H", "Відкрити / сховати HUD (panic — без зупинки запису)"),
        ("⌃⌥S", "Скріншот області екрана → AI"),
        ("⌃⌥F", "Скріншот всього екрана → AI"),
        ("⌘↩", "Надіслати ручне питання"),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Дозволи macOS та гарячі клавіші")
                    .font(.headline)
                Spacer()
                Button("Закрити") {
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    StepThreeCheckView(h: h, showStartInfo: false)

                    GroupBox("Гарячі клавіші") {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(hotkeys, id: \.0) { key, desc in
                                HStack(spacing: 10) {
                                    Text(key)
                                        .font(.system(.caption, design: .monospaced).weight(.semibold))
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 2)
                                        .background(Color.secondary.opacity(0.15), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                                        .frame(width: 70, alignment: .leading)
                                    Text(desc)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                }
                            }
                        }
                        .padding(6)
                    }
                }
                .padding(.trailing, 4)
            }
        }
        .padding(18)
        .frame(width: 580, height: 600)
    }
}

// MARK: - Step-by-Step Onboarding Wizard (Steps 1..3, first run only)

@MainActor
private final class OnboardingWizardUIState: ObservableObject {
    @Published var step = 1
    @Published var startingWork = false
}

struct OnboardingWizardView: View {
    @ObservedObject var h: Helper
    let embedded: Bool
    let onFinish: () -> Void

    @StateObject private var ui = OnboardingWizardUIState()

    private let stepTitles = [
        (1, "Режим AI"),
        (2, "Скіли"),
        (3, "Перевірка та старт"),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            wizardHeader
            stepProgressBar
            OfflineBrainBanner(h: h)

            Group {
                switch ui.step {
                case 1:
                    ScrollView {
                        AIConfigEditorView(h: h, showSaveOnlyButton: false)
                            .padding(.trailing, 4)
                    }
                case 2:
                    SkillsManagerView(h: h, showSearch: false)
                default:
                    ScrollView {
                        StepThreeCheckView(h: h)
                            .padding(.trailing, 4)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider()
            wizardFooter
        }
        .padding(16)
    }

    private var wizardHeader: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(embedded ? "Майстер налаштування" : "Вітаємо у Claude Помічнику")
                    .font(.title3.weight(.bold))
                Text("Крок \(ui.step) з 3 — \(stepTitles[ui.step - 1].1)")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if embedded && ui.step != 1 {
                Button("Спочатку (Крок 1)") {
                    ui.step = 1
                }
                .controlSize(.small)
            }
        }
    }

    private var stepProgressBar: some View {
        HStack(spacing: 8) {
            ForEach(stepTitles, id: \.0) { idx, title in
                Button {
                    ui.step = idx
                } label: {
                    HStack(spacing: 6) {
                        ZStack {
                            Circle()
                                .fill(idx <= ui.step ? Color.accentColor : Color.secondary.opacity(0.25))
                                .frame(width: 22, height: 22)
                            if idx < ui.step {
                                Image(systemName: "checkmark")
                                    .font(.caption2.weight(.bold))
                                    .foregroundStyle(.white)
                            } else {
                                Text("\(idx)")
                                    .font(.caption.weight(.bold))
                                    .foregroundStyle(idx == ui.step ? .white : .secondary)
                            }
                        }
                        Text(title)
                            .font(.caption.weight(idx == ui.step ? .semibold : .regular))
                            .foregroundStyle(idx == ui.step ? .primary : .secondary)
                            .lineLimit(1)
                    }
                    .padding(.vertical, 6)
                    .padding(.horizontal, 10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(idx == ui.step ? Color.accentColor.opacity(0.12) : Color.secondary.opacity(0.06))
                    )
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var wizardFooter: some View {
        HStack {
            if ui.step > 1 {
                Button("← Назад") {
                    ui.step -= 1
                }
            }
            Spacer()
            if ui.step < 3 {
                Button("Далі →") {
                    ui.step += 1
                    if ui.step == 3 {
                        Task { await h.refreshServices() }
                    }
                }
                .buttonStyle(.borderedProminent)
            } else {
                Button {
                    ui.startingWork = true
                    Task {
                        defer { ui.startingWork = false }
                        await h.completeOnboarding()
                        onFinish()
                    }
                } label: {
                    HStack(spacing: 6) {
                        if ui.startingWork {
                            ProgressView().controlSize(.small)
                        }
                        Text("Почати роботу")
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(ui.startingWork)
            }
        }
    }
}

// MARK: - Tab 2 container: Мозок і Контекст

struct BrainContextTabView: View {
    @ObservedObject var h: Helper

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                AIConfigEditorView(h: h, showSaveOnlyButton: true)
                InterviewContextSection(h: h)
            }
            .padding(14)
        }
    }
}

// MARK: - Interview Context (CV + JD)

@MainActor
private final class InterviewContextUIState: ObservableObject {
    @Published var resumeTargeted = false
    @Published var jdTargeted = false
    @Published var resumeStatus: (text: String, isError: Bool)?
    @Published var jdStatus: (text: String, isError: Bool)?
}

struct InterviewContextSection: View {
    @ObservedObject var h: Helper
    @StateObject private var ui = InterviewContextUIState()

    private let limit = 12_000

    private static func fmt(_ n: Int) -> String {
        let f = NumberFormatter()
        f.numberStyle = .decimal
        f.groupingSeparator = "\u{00A0}"
        return f.string(from: NSNumber(value: n)) ?? "\(n)"
    }

    private func pickFile(isResume: Bool) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = DocumentTextExtractor.supportedUTTypes
        panel.message = "Оберіть PDF, DOCX, DOC, RTF, ODT, HTML, TXT або MD"
        if panel.runModal() == .OK, let url = panel.url {
            importFile(url, isResume: isResume)
        }
    }

    private func importFile(_ url: URL, isResume: Bool) {
        let limit = self.limit
        setStatus(("Читаю «\(url.lastPathComponent)»…", false), isResume: isResume)
        Task {
            let result: Result<ExtractedDocument, Error> = await Task.detached {
                Result { try DocumentTextExtractor.extract(from: url, maxChars: limit) }
            }.value
            switch result {
            case .success(let doc):
                if isResume { h.config.userResume = doc.text } else { h.config.jobDescription = doc.text }
                var msg = "✓ Завантажено: \(doc.filename) (\(Self.fmt(doc.text.count)) симв.)"
                if doc.usedOCR { msg += " (OCR)" }
                if doc.truncated {
                    msg += " — обрізано до \(Self.fmt(limit)) із \(Self.fmt(doc.originalCharCount))"
                }
                setStatus((msg, false), isResume: isResume)
                await h.saveConfig()
            case .failure(let error):
                setStatus(("✗ \(error.localizedDescription)", true), isResume: isResume)
            }
        }
    }

    private func setStatus(_ s: (text: String, isError: Bool)?, isResume: Bool) {
        if isResume { ui.resumeStatus = s } else { ui.jdStatus = s }
    }

    private func handleDrop(_ providers: [NSItemProvider], isResume: Bool) -> Bool {
        guard let p = providers.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }) else {
            return false
        }
        p.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
            var url: URL?
            if let data = item as? Data { url = URL(dataRepresentation: data, relativeTo: nil) }
            else if let u = item as? URL { url = u }
            guard let fileURL = url else { return }
            DispatchQueue.main.async { importFile(fileURL, isResume: isResume) }
        }
        return true
    }

    var body: some View {
        GroupBox("🎯 Контекст співбесіди (резюме + вакансія)") {
            VStack(alignment: .leading, spacing: 12) {
                Text("Опційно. Текст автоматично підмішується в системний промпт, щоб відповіді спиралися на твій стек і вимоги вакансії.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                contextEditor(title: "Моє резюме / стек", text: $h.config.userResume,
                              isResume: true, targeted: $ui.resumeTargeted, status: ui.resumeStatus)
                contextEditor(title: "Опис вакансії / компанії", text: $h.config.jobDescription,
                              isResume: false, targeted: $ui.jdTargeted, status: ui.jdStatus)

                HStack(spacing: 10) {
                    Button {
                        Task { await h.saveConfig() }
                    } label: {
                        HStack(spacing: 6) {
                            if h.savingConfig {
                                ProgressView().controlSize(.small)
                            }
                            Text("Зберегти контекст")
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(h.savingConfig || h.testingConnection)

                    if let feedback = h.configFeedback {
                        Text(feedback)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    Spacer()
                }
            }
            .padding(6)
        }
    }

    private func contextEditor(
        title: String,
        text: Binding<String>,
        isResume: Bool,
        targeted: Binding<Bool>,
        status: (text: String, isError: Bool)?
    ) -> some View {
        let count = text.wrappedValue.count
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Button("📎 Завантажити файл") { pickFile(isResume: isResume) }
                    .controlSize(.small)
                Button("Очистити") {
                    text.wrappedValue = ""
                    setStatus(nil, isResume: isResume)
                }
                .controlSize(.small)
                .disabled(text.wrappedValue.isEmpty)
                Text("\(Self.fmt(count)) / \(Self.fmt(limit))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(count >= limit ? Color.red : Color.secondary)
            }
            TextEditor(text: text)
                .font(.body)
                .frame(minHeight: 110, maxHeight: 170)
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(
                            targeted.wrappedValue ? Color.accentColor : Color.secondary.opacity(0.3),
                            style: StrokeStyle(lineWidth: targeted.wrappedValue ? 2 : 1,
                                               dash: targeted.wrappedValue ? [6, 4] : [])
                        )
                )
                .overlay {
                    if targeted.wrappedValue {
                        Text("Перетягніть PDF, DOCX, DOC, RTF, TXT або MD сюди")
                            .font(.callout.weight(.medium))
                            .foregroundStyle(Color.accentColor)
                            .padding(8)
                            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 6))
                            .allowsHitTesting(false)
                    }
                }
                .onDrop(of: [.fileURL], isTargeted: targeted) { providers in
                    handleDrop(providers, isResume: isResume)
                }
            if text.wrappedValue.isEmpty && status == nil {
                Text("Перетягніть PDF, DOCX, DOC, RTF, TXT або MD сюди")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            if let status {
                Text(status.text)
                    .font(.caption)
                    .foregroundStyle(status.isError ? Color.red : Color.green)
                    .lineLimit(3)
            }
        }
        .onChange(of: text.wrappedValue) {
            if text.wrappedValue.count > limit {
                text.wrappedValue = String(text.wrappedValue.prefix(limit))
            }
        }
    }
}

// MARK: - AI Config Editor (Wizard Step 1 & Tab 2)

@MainActor
private final class AIConfigEditorUIState: ObservableObject {
    @Published var apiKeyInput = ""
    @Published var revealAPIKey = false
    @Published var selectedLocalKind: LocalEngineKind = .cli
    @Published var manualLocalModel = false
    @Published var copiedInstallHint = false
}

struct AIConfigEditorView: View {
    @ObservedObject var h: Helper
    let showSaveOnlyButton: Bool

    @StateObject private var ui = AIConfigEditorUIState()

    private static let apiModelPresets: [String: [String]] = [
        "deepseek": ["deepseek-chat", "deepseek-reasoner"],
        "openai": ["gpt-4o-mini", "gpt-4o"],
        "openrouter": ["openai/gpt-4o-mini"],
        "anthropic": ["claude-3-5-haiku-latest", "claude-3-5-sonnet-latest"],
        "gemini": ["gemini-2.5-flash", "gemini-2.5-pro"],
    ]

    private var currentPreset: ProviderPreset {
        ProviderPreset.find(h.config.provider)
    }

    private var selectedLocalEngine: LocalEngineInfo {
        h.currentLocalEngine
    }

    private var enginesInSelectedKind: [LocalEngineInfo] {
        h.localEngines.filter { $0.kind == ui.selectedLocalKind }
    }

    private var apiModelSuggestions: [String] {
        var list = [currentPreset.defaultModel].filter { !$0.isEmpty }
        for m in Self.apiModelPresets[currentPreset.id] ?? [] where !list.contains(m) {
            list.append(m)
        }
        return list
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Обери спосіб підключення AI")
                .font(.headline)

            HStack(spacing: 10) {
                modeCard(
                    mode: .api,
                    title: "Через API",
                    subtitle: "DeepSeek, OpenAI, OpenRouter, Gemini, Anthropic, Custom",
                    icon: "cloud",
                    badge: "⚡ Швидкий SSE <1с"
                )
                modeCard(
                    mode: .cli,
                    title: "Локально (CLI / Сервери)",
                    subtitle: "CLI-агенти (Claude, Antigravity, Gemini, Qwen, Codex) або Ollama / LM Studio / llama.cpp / MLX без API-ключів",
                    icon: "laptopcomputer",
                    badge: nil
                )
            }

            if h.config.mode == .cli {
                localSettingsCard
            } else {
                apiSettingsCard
            }

            testActionSection
        }
        .onAppear {
            ui.selectedLocalKind = h.currentLocalEngine.kind
        }
        .onChange(of: h.config.localEngine) {
            let kind = h.currentLocalEngine.kind
            if ui.selectedLocalKind != kind {
                ui.selectedLocalKind = kind
            }
            ui.copiedInstallHint = false
            ui.manualLocalModel = false
        }
    }

    private func modeCard(mode: AIMode, title: String, subtitle: String, icon: String, badge: String?) -> some View {
        let selected = h.config.mode == mode
        return Button {
            h.config.mode = mode
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Image(systemName: icon)
                        .font(.title3)
                        .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                    Spacer()
                    if let badge {
                        Text(badge)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(Color.green)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Color.green.opacity(0.14), in: Capsule())
                    }
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(selected ? Color.accentColor : Color.secondary.opacity(0.5))
                }
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(12)
            .frame(maxWidth: .infinity, minHeight: 98, alignment: .topLeading)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(selected ? Color.accentColor.opacity(0.10) : Color(nsColor: .controlBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(selected ? Color.accentColor : Color.secondary.opacity(0.25), lineWidth: selected ? 1.8 : 1)
            )
        }
        .buttonStyle(.plain)
    }

    private var localSettingsCard: some View {
        let engine = selectedLocalEngine
        let columns = [
            GridItem(.flexible(), spacing: 8),
            GridItem(.flexible(), spacing: 8),
        ]

        return GroupBox("Локальне підключення") {
            VStack(alignment: .leading, spacing: 10) {
                // Category switcher + refresh status button
                HStack(spacing: 8) {
                    Picker("", selection: Binding(
                        get: { ui.selectedLocalKind },
                        set: { newKind in
                            ui.selectedLocalKind = newKind
                            if h.currentLocalEngine.kind != newKind {
                                let candidates = h.localEngines.filter { $0.kind == newKind }
                                if let preferred = candidates.first(where: \.available) ?? candidates.first {
                                    h.selectLocalEngine(preferred.id)
                                }
                            }
                        }
                    )) {
                        ForEach(LocalEngineKind.allCases) { kind in
                            Text(kind.title).tag(kind)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()

                    Button {
                        Task { await h.refreshLocalEngines() }
                    } label: {
                        HStack(spacing: 4) {
                            if h.refreshingEngines {
                                ProgressView().controlSize(.mini)
                            } else {
                                Image(systemName: "arrow.clockwise")
                            }
                            Text("Оновити статус")
                        }
                    }
                    .controlSize(.small)
                    .disabled(h.refreshingEngines)
                }

                // 2-column grid of local engines
                LazyVGrid(columns: columns, spacing: 8) {
                    ForEach(enginesInSelectedKind) { item in
                        localEngineTile(item, selected: item.id == engine.id)
                    }
                }

                // Install / startup helper banner when selected engine is unavailable
                if !engine.available && !engine.installHint.isEmpty {
                    HStack(spacing: 8) {
                        Image(systemName: "info.circle.fill")
                            .foregroundStyle(.orange)
                        Text(engine.installHint)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.primary)
                            .textSelection(.enabled)
                            .lineLimit(3)
                        Spacer(minLength: 6)
                        Button(ui.copiedInstallHint ? "✓ Скопійовано" : "Копіювати") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(engine.installHint, forType: .string)
                            ui.copiedInstallHint = true
                            Task {
                                try? await Task.sleep(for: .seconds(1.5))
                                await MainActor.run {
                                    ui.copiedInstallHint = false
                                }
                            }
                        }
                        .controlSize(.small)
                    }
                    .padding(8)
                    .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .stroke(Color.orange.opacity(0.30), lineWidth: 1)
                    )
                }

                Divider()

                // Engine-specific fields
                if engine.kind == .cli {
                    localCLIFields(for: engine)
                } else {
                    localServerFields(for: engine)
                }

                // Footer skills badge
                HStack(spacing: 6) {
                    Text("✦ Активні скіли (\(h.activeSkillsCount)) автоматично застосовуються в цьому локальному рушії")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.top, 2)
            }
            .padding(6)
        }
    }

    private func localEngineTile(_ item: LocalEngineInfo, selected: Bool) -> some View {
        let statusLabel: String
        if item.kind == .cli {
            statusLabel = item.available ? "Встановлено" : "Не знайдено"
        } else {
            statusLabel = item.available ? "Працює" : "Не запущено"
        }

        return Button {
            h.selectLocalEngine(item.id)
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(item.name)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Spacer(minLength: 2)
                    if selected {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(Color.accentColor)
                    }
                }
                HStack(spacing: 4) {
                    Text(item.available ? "●" : "○")
                        .font(.caption2)
                        .foregroundStyle(item.available ? Color.green : Color.orange)
                    Text(statusLabel)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(item.available ? Color.green : Color.orange)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(selected ? Color.accentColor.opacity(0.12) : Color(nsColor: .controlBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .stroke(selected ? Color.accentColor : Color.secondary.opacity(0.22), lineWidth: selected ? 1.6 : 1)
            )
        }
        .buttonStyle(.plain)
    }

    /// De-duplicated, capped list of model chips (keeps order).
    private func uniqueChips(_ models: [String]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for m in models {
            let t = m.trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty, seen.insert(t).inserted { out.append(t) }
            if out.count >= 24 { break }
        }
        return out
    }

    private func modelChips(_ models: [String], current: String, onPick: @escaping (String) -> Void) -> some View {
        let chips = uniqueChips(models)
        return LazyVGrid(columns: [GridItem(.adaptive(minimum: 84), spacing: 6, alignment: .leading)], alignment: .leading, spacing: 6) {
            ForEach(chips, id: \.self) { preset in
                Button(preset) {
                    onPick(preset)
                }
                .controlSize(.mini)
                .buttonStyle(.bordered)
                .tint(current == preset ? .accentColor : .secondary)
            }
        }
    }

    private func localCLIFields(for engine: LocalEngineInfo) -> some View {
        let binPlaceholder: String = {
            if !engine.binPath.isEmpty { return engine.binPath }
            if engine.id == "antigravity" { return "agy (автовизначення)" }
            if engine.id == "custom_cli" { return "my-agent (опційно)" }
            return "\(engine.id) (автовизначення)"
        }()

        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Шлях / команда (опц.):")
                    .font(.caption)
                    .frame(width: 145, alignment: .leading)
                TextField(binPlaceholder, text: $h.config.cliBin)
                    .textFieldStyle(.roundedBorder)
            }

            cliModelPicker(for: engine)

            if engine.id == "custom_cli" {
                HStack {
                    Text("Шаблон команди:")
                        .font(.caption)
                        .frame(width: 145, alignment: .leading)
                    TextField("my-agent -p \"{prompt}\"", text: $h.config.customCLICmd)
                        .textFieldStyle(.roundedBorder)
                }
                Text("Використайте {prompt} (і опційно {model}) для підстановки запиту")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.leading, 149)
            }
        }
    }

    /// Unified model picker for ALL CLI engines (claude / antigravity / gemini / codex / qwen / custom).
    private func cliModelPicker(for engine: LocalEngineInfo) -> some View {
        let suggestions = h.suggestedModels(for: engine)
        let modelPlaceholder: String = {
            if engine.id == "claude" { return "haiku (або sonnet / opus)" }
            if !engine.defaultModel.isEmpty { return engine.defaultModel }
            return "За замовчуванням CLI"
        }()

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("Модель (опц.):")
                    .font(.caption)
                    .frame(width: 145, alignment: .leading)
                TextField(modelPlaceholder, text: $h.config.cliModel)
                    .textFieldStyle(.roundedBorder)

                Button {
                    Task { await h.discoverLocalModels(engine: engine.id, baseURL: "") }
                } label: {
                    HStack(spacing: 4) {
                        if h.discoveringModels {
                            ProgressView().controlSize(.mini)
                        }
                        Text("Оновити моделі")
                    }
                }
                .controlSize(.small)
                .disabled(h.discoveringModels)
            }

            if !suggestions.isEmpty {
                HStack(alignment: .top, spacing: 0) {
                    Spacer().frame(width: 151)
                    modelChips(suggestions, current: h.config.cliModel) { picked in
                        h.config.cliModel = picked
                    }
                }
            }

            if let err = h.localModelsError {
                Text(err)
                    .font(.caption2)
                    .foregroundStyle(.red)
                    .padding(.leading, 151)
            } else if !h.discoveredLocalModels.isEmpty {
                Text("Знайдено моделей: \(h.discoveredLocalModels.count)")
                    .font(.caption2)
                    .foregroundStyle(.green)
                    .padding(.leading, 151)
            }
        }
    }

    private func localServerFields(for engine: LocalEngineInfo) -> some View {
        let urlPlaceholder = engine.defaultURL.isEmpty ? "http://127.0.0.1:8000/v1" : engine.defaultURL
        let hasDiscovered = !h.discoveredLocalModels.isEmpty

        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Base URL:")
                    .font(.caption)
                    .frame(width: 85, alignment: .leading)
                TextField(urlPlaceholder, text: $h.config.localBaseURL)
                    .textFieldStyle(.roundedBorder)
            }

            HStack(spacing: 6) {
                Text("Модель:")
                    .font(.caption)
                    .frame(width: 85, alignment: .leading)

                if hasDiscovered && !ui.manualLocalModel {
                    Picker("", selection: Binding(
                        get: {
                            if h.discoveredLocalModels.contains(h.config.localModel) {
                                return h.config.localModel
                            }
                            return h.discoveredLocalModels.first ?? ""
                        },
                        set: { h.config.localModel = $0 }
                    )) {
                        ForEach(h.discoveredLocalModels, id: \.self) { m in
                            Text(m).tag(m)
                        }
                    }
                    .labelsHidden()

                    Button("Вручну") {
                        ui.manualLocalModel = true
                    }
                    .controlSize(.small)
                } else {
                    TextField("напр. qwen2.5:7b або llama3.2", text: $h.config.localModel)
                        .textFieldStyle(.roundedBorder)

                    if hasDiscovered {
                        Button("Зі списку") {
                            ui.manualLocalModel = false
                            if !h.discoveredLocalModels.contains(h.config.localModel),
                               let first = h.discoveredLocalModels.first {
                                h.config.localModel = first
                            }
                        }
                        .controlSize(.small)
                    }
                }

                Button {
                    Task {
                        await h.discoverLocalModels(engine: engine.id, baseURL: h.config.localBaseURL)
                        if !h.discoveredLocalModels.isEmpty {
                            ui.manualLocalModel = false
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        if h.discoveringModels {
                            ProgressView().controlSize(.mini)
                        }
                        Text("Оновити моделі")
                    }
                }
                .controlSize(.small)
                .disabled(h.discoveringModels)
            }

            if let err = h.localModelsError {
                Text(err)
                    .font(.caption2)
                    .foregroundStyle(.red)
                    .padding(.leading, 89)
            } else if hasDiscovered {
                Text("Знайдено моделей: \(h.discoveredLocalModels.count)")
                    .font(.caption2)
                    .foregroundStyle(.green)
                    .padding(.leading, 89)
            }
        }
    }

    private var apiSettingsCard: some View {
        GroupBox("Налаштування API провайдера") {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Провайдер:")
                        .frame(width: 100, alignment: .leading)
                    Picker("", selection: Binding(
                        get: { h.config.provider },
                        set: { newProvider in
                            h.config.provider = newProvider
                            let preset = ProviderPreset.find(newProvider)
                            if preset.id != "custom" {
                                h.config.apiBaseURL = preset.baseURL
                                h.config.apiModel = preset.defaultModel
                            }
                        }
                    )) {
                        ForEach(ProviderPreset.all) { preset in
                            Text(preset.name).tag(preset.id)
                        }
                    }
                    .labelsHidden()

                    if let portalURL = currentPreset.portalURL {
                        Button("Отримати ключ ↗") {
                            NSWorkspace.shared.open(portalURL)
                        }
                        .controlSize(.small)
                    }
                }

                HStack {
                    Text("Base URL:")
                        .frame(width: 100, alignment: .leading)
                    TextField("https://api.deepseek.com/v1", text: $h.config.apiBaseURL)
                        .textFieldStyle(.roundedBorder)
                }

                HStack {
                    Text("Модель:")
                        .frame(width: 100, alignment: .leading)
                    TextField("deepseek-chat", text: $h.config.apiModel)
                        .textFieldStyle(.roundedBorder)
                }

                let suggestions = apiModelSuggestions
                if !suggestions.isEmpty {
                    HStack(alignment: .top, spacing: 0) {
                        Spacer().frame(width: 104)
                        modelChips(suggestions, current: h.config.apiModel) { picked in
                            h.config.apiModel = picked
                        }
                    }
                }

                HStack {
                    Text("API-ключ:")
                        .frame(width: 100, alignment: .leading)
                    Group {
                        if ui.revealAPIKey {
                            TextField("Встав новий ключ (sk-...)", text: $ui.apiKeyInput)
                        } else {
                            SecureField("Встав новий ключ (sk-...)", text: $ui.apiKeyInput)
                        }
                    }
                    .textFieldStyle(.roundedBorder)

                    Button {
                        ui.revealAPIKey.toggle()
                    } label: {
                        Image(systemName: ui.revealAPIKey ? "eye.slash" : "eye")
                    }
                    .buttonStyle(.borderless)
                    .help(ui.revealAPIKey ? "Сховати ключ" : "Показати ключ")
                }

                if h.config.hasAPIKey {
                    HStack(spacing: 8) {
                        Spacer().frame(width: 100)
                        Label(
                            "Ключ збережено (\(h.config.apiKeyMasked.isEmpty ? "••••" : h.config.apiKeyMasked))",
                            systemImage: "key.fill"
                        )
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.green)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.green.opacity(0.12), in: Capsule())

                        Spacer()

                        Button("Очистити ключ", role: .destructive) {
                            ui.apiKeyInput = ""
                            Task {
                                await h.saveConfig(clearAPIKey: true)
                            }
                        }
                        .controlSize(.small)
                        .disabled(h.savingConfig)
                    }
                }
            }
            .padding(6)
        }
    }

    private var testActionSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Button {
                    let keyToSend = ui.apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
                    Task {
                        await h.saveAndTestConfig(newAPIKey: keyToSend.isEmpty ? nil : keyToSend)
                        if h.lastTestResult?.ok == true {
                            ui.apiKeyInput = ""
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        if h.testingConnection {
                            ProgressView().controlSize(.small)
                        }
                        Text("Перевірити і зберегти")
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(h.testingConnection || h.savingConfig)

                if showSaveOnlyButton {
                    Button("Зберегти без перевірки") {
                        let keyToSend = ui.apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
                        Task {
                            let ok = await h.saveConfig(newAPIKey: keyToSend.isEmpty ? nil : keyToSend)
                            if ok { ui.apiKeyInput = "" }
                        }
                    }
                    .disabled(h.savingConfig || h.testingConnection)
                }

                if h.testingConnection {
                    Text("Перевіряю підключення…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if let feedback = h.configFeedback, h.lastTestResult == nil {
                    Text(feedback)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if let res = h.lastTestResult, !h.testingConnection {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: res.ok ? "checkmark.circle.fill" : "xmark.octagon.fill")
                        .foregroundStyle(res.ok ? .green : .red)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(res.ok
                             ? "✓ Збережено · TTFT \(res.latencyMs) мс"
                             : "✗ НЕ збережено · \(res.latencyMs) мс")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(res.ok ? .green : .red)
                        if !res.message.isEmpty {
                            Text(res.message)
                                .font(.caption)
                                .foregroundStyle(res.ok ? Color.primary : Color.red)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        if !res.ok && !res.hint.isEmpty {
                            Label(res.hint, systemImage: "lightbulb")
                                .font(.caption)
                                .foregroundStyle(.orange)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Spacer()
                }
                .padding(10)
                .background((res.ok ? Color.green : Color.red).opacity(0.10), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
        }
    }
}

// MARK: - Skills Tab Manager

@MainActor
private final class SkillsManagerUIState: ObservableObject {
    @Published var searchText = ""
    @Published var showCreateSheet = false
    @Published var inspectedSkill: SkillItem?
    @Published var isDropTargeted = false
}

struct SkillsManagerView: View {
    @ObservedObject var h: Helper
    let showSearch: Bool

    @StateObject private var ui = SkillsManagerUIState()

    private var filteredSkills: [SkillItem] {
        let q = ui.searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return h.skills }
        return h.skills.filter {
            $0.name.localizedCaseInsensitiveContains(q)
                || $0.description.localizedCaseInsensitiveContains(q)
                || $0.content.localizedCaseInsensitiveContains(q)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Required banner explaining universal skill application
            HStack(spacing: 8) {
                Image(systemName: "info.circle.fill")
                    .foregroundStyle(Color.accentColor)
                Text("Обрані скіли автоматично застосовуються в обох режимах — і через Локальний CLI, і через API")
                    .font(.caption.weight(.medium))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.accentColor.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

            HStack(spacing: 8) {
                if showSearch {
                    TextField("Пошук скілів…", text: $ui.searchText)
                        .textFieldStyle(.roundedBorder)
                }

                Button {
                    openSkillFilePanel()
                } label: {
                    HStack(spacing: 5) {
                        if h.importingSkills {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: "square.and.arrow.down")
                        }
                        Text(h.importingSkills ? "Завантаження…" : "Завантажити скіл")
                    }
                }
                .disabled(h.importingSkills)
                .help("Обери .md / .txt файл, .zip/.skill архів або папку зі SKILL.md")

                Button {
                    ui.showCreateSheet = true
                } label: {
                    Label("Створити скіл", systemImage: "plus")
                }
                .buttonStyle(.borderedProminent)
            }

            if let feedback = h.skillFeedback {
                let isSuccess = feedback.hasPrefix("✓")
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: isSuccess ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(isSuccess ? .green : .red)
                        .font(.caption)
                    Text(feedback)
                        .font(.caption)
                        .foregroundStyle(isSuccess ? .green : .red)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background(
                    (isSuccess ? Color.green : Color.red).opacity(0.10),
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                )
            }

            GroupBox("Доступні скіли (\(h.activeSkillsCount)/\(h.skills.count) активних)") {
                if filteredSkills.isEmpty {
                    VStack(spacing: 6) {
                        Image(systemName: "sparkles")
                            .font(.title2)
                            .foregroundStyle(.secondary)
                        Text(h.skills.isEmpty ? "Скілів ще немає. Завантаж .md / .txt файл або створи новий." : "За запитом нічого не знайдено.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(20)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 8) {
                            ForEach(filteredSkills) { skill in
                                skillRow(skill)
                            }
                        }
                        .padding(4)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(ui.isDropTargeted ? Color.accentColor : Color.clear, lineWidth: 2)
            )
            .onDrop(of: [.fileURL], isTargeted: $ui.isDropTargeted) { providers in
                handleDroppedProviders(providers)
            }
        }
        .sheet(isPresented: $ui.showCreateSheet) {
            CreateSkillSheet { name, desc, content in
                let ok = await h.createSkill(name: name, description: desc, content: content, active: true)
                return ok ? nil : (h.skillFeedback ?? "Не вдалося зберегти скіл")
            }
        }
        .sheet(item: $ui.inspectedSkill) { skill in
            SkillDetailSheet(skill: skill)
        }
    }

    private func skillRow(_ skill: SkillItem) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Toggle("", isOn: Binding(
                get: { skill.active },
                set: { newVal in
                    Task { await h.toggleSkill(skill, active: newVal) }
                }
            ))
            .toggleStyle(.switch)
            .labelsHidden()

            VStack(alignment: .leading, spacing: 2) {
                Text(skill.name)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                Text(skill.shortSummary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }

            Spacer(minLength: 8)

            Button {
                ui.inspectedSkill = skill
            } label: {
                Image(systemName: "eye")
            }
            .buttonStyle(.borderless)
            .help("Переглянути вміст скіла")

            Button(role: .destructive) {
                Task { await h.deleteSkill(skill) }
            } label: {
                Image(systemName: "trash")
                    .foregroundStyle(.red)
            }
            .buttonStyle(.borderless)
            .help("Видалити скіл")
        }
        .padding(8)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func openSkillFilePanel() {
        guard !h.importingSkills else { return }

        let panel = NSOpenPanel()
        panel.title = "Оберіть файл скіла (.md, .txt, .zip) або папку зі SKILL.md"
        panel.prompt = "Завантажити"
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.showsHiddenFiles = true
        panel.resolvesAliases = true
        // Use modalPanel level and standalone presentation so the dialog always stays above
        // .floating main windows and never attaches as a broken sheet to the borderless HUD panel.
        panel.level = .modalPanel

        NSApp.activate()
        panel.begin { response in
            guard response == .OK else { return }
            let selectedURLs = panel.urls
            guard !selectedURLs.isEmpty else { return }
            Task { @MainActor in
                await h.importSkillFiles(selectedURLs)
            }
        }
        panel.makeKeyAndOrderFront(nil)
    }

    private func handleDroppedProviders(_ providers: [NSItemProvider]) -> Bool {
        let matching = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
        guard !matching.isEmpty else { return false }

        let group = DispatchGroup()
        let lock = NSLock()
        var collected: [URL] = []

        for provider in matching {
            group.enter()
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                defer { group.leave() }
                guard let url = Self.extractDroppedFileURL(from: item) else { return }
                lock.lock()
                collected.append(url)
                lock.unlock()
            }
        }

        group.notify(queue: .main) {
            let urls = collected
            Task { @MainActor in
                if urls.isEmpty {
                    h.skillFeedback = "Помилка імпорту: не вдалося прочитати перетягнутий файл"
                } else {
                    await h.importSkillFiles(urls)
                }
            }
        }
        return true
    }

    private static func extractDroppedFileURL(from item: NSSecureCoding?) -> URL? {
        let rawURL: URL?
        if let direct = item as? URL {
            rawURL = direct
        } else if let nsurl = item as? NSURL {
            rawURL = nsurl as URL
        } else if let data = item as? Data {
            if let parsed = URL(dataRepresentation: data, relativeTo: nil) {
                rawURL = parsed
            } else if let str = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
                !str.isEmpty
            {
                rawURL = str.hasPrefix("file://") ? URL(string: str) : URL(fileURLWithPath: str)
            } else {
                rawURL = nil
            }
        } else if let str = item as? String {
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            rawURL = trimmed.hasPrefix("file://") ? URL(string: trimmed) : URL(fileURLWithPath: trimmed)
        } else {
            rawURL = nil
        }
        guard let url = rawURL else { return nil }
        return Helper.normalizeFileURL(url)
    }
}

@MainActor
private final class CreateSkillSheetUIState: ObservableObject {
    @Published var name = ""
    @Published var description = ""
    @Published var content = ""
    @Published var saving = false
    @Published var errorMessage: String?
}

struct CreateSkillSheet: View {
    @Environment(\.dismiss) private var dismiss
    let onSave: (String, String, String) async -> String?

    @StateObject private var ui = CreateSkillSheetUIState()

    private func buildFrontmatterContent() -> String {
        let cleanName = ui.name
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
        let cleanDesc = ui.description
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
        let rawBody = ui.content.trimmingCharacters(in: .whitespacesAndNewlines)
        var fm = "---\nname: \(cleanName)\n"
        if !cleanDesc.isEmpty {
            fm += "description: \(cleanDesc)\n"
        }
        fm += "---\n\n"
        return fm + rawBody
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Створити новий скіл")
                .font(.headline)

            TextField("Назва скіла (наприклад: Технічна співбесіда)", text: $ui.name)
                .textFieldStyle(.roundedBorder)

            TextField("Короткий опис (необов'язково)", text: $ui.description)
                .textFieldStyle(.roundedBorder)

            Text("Інструкції / промпт скіла:")
                .font(.subheadline)

            TextEditor(text: $ui.content)
                .font(.system(.body, design: .monospaced))
                .frame(minHeight: 180)
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(Color.secondary.opacity(0.3), lineWidth: 1)
                )

            if let err = ui.errorMessage {
                Text(err)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Spacer()
                Button("Скасувати") {
                    dismiss()
                }
                Button {
                    ui.saving = true
                    ui.errorMessage = nil
                    let payloadContent = buildFrontmatterContent()
                    Task {
                        let error = await onSave(ui.name, ui.description, payloadContent)
                        ui.saving = false
                        if let error {
                            ui.errorMessage = error
                        } else {
                            dismiss()
                        }
                    }
                } label: {
                    if ui.saving {
                        ProgressView().controlSize(.small)
                    } else {
                        Text("Зберегти")
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(ui.saving || ui.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || ui.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(18)
        .frame(width: 480, height: 390)
    }
}

struct SkillDetailSheet: View {
    @Environment(\.dismiss) private var dismiss
    let skill: SkillItem

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(skill.name)
                        .font(.headline)
                    if !skill.description.isEmpty {
                        Text(skill.description)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Text(skill.active ? "Активний" : "Вимкнений")
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background((skill.active ? Color.green : Color.secondary).opacity(0.15), in: Capsule())
            }

            Divider()

            ScrollView {
                Text(skill.content.isEmpty ? "(Порожній скіл)" : skill.content)
                    .font(.system(.body, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }

            HStack {
                Spacer()
                Button("Закрити") {
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(18)
        .frame(width: 500, height: 380)
    }
}

// MARK: - Health Check & Permissions (Wizard Step 3 + Permissions sheet)

struct StepThreeCheckView: View {
    @ObservedObject var h: Helper
    var showStartInfo: Bool = true

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            GroupBox("Стан локальних сервісів") {
                VStack(alignment: .leading, spacing: 10) {
                    serviceRow(
                        title: "STT — Whisper (:8786)",
                        online: h.health.sttOnline,
                        detail: h.health.sttOnline ? "Готовий розпізнавати звук дзвінка" : "Недоступний — запусти ./start.sh"
                    )
                    Divider()
                    serviceRow(
                        title: "Brain — AI Проксі (:8787)",
                        online: h.health.brainOnline,
                        detail: h.health.brainOnline ? "Працює · \(h.activeModeSummary)" : "Недоступний — запусти ./start.sh"
                    )
                    Divider()
                    HStack {
                        Label("Активні скіли: \(h.activeSkillsCount) з \(h.skills.count)", systemImage: "sparkles")
                            .font(.subheadline)
                        Spacer()
                        Button {
                            Task { await h.refreshServices() }
                        } label: {
                            HStack(spacing: 6) {
                                if h.checkingServices {
                                    ProgressView().controlSize(.small)
                                }
                                Text("Перевірити сервіси")
                            }
                        }
                        .disabled(h.checkingServices)
                    }
                }
                .padding(6)
            }

            GroupBox("Дозволи macOS") {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Щоб слухати звук співрозмовника у Zoom / Meet / Teams та робити скріншоти екрана, macOS потребує дозвіл Screen & System Audio Recording для «Claude Помічник».")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    HStack(spacing: 10) {
                        Button {
                            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                                NSWorkspace.shared.open(url)
                            }
                        } label: {
                            Label("Відкрити Screen Recording налаштування", systemImage: "lock.shield")
                        }

                        Spacer()

                        let granted = ScreenCaptureService.hasScreenRecordingPermission
                        HStack(spacing: 5) {
                            Circle()
                                .fill(granted ? Color.green : Color.orange)
                                .frame(width: 8, height: 8)
                            Text(granted ? "Дозвіл активний" : "Потрібен дозвіл")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(granted ? .green : .orange)
                        }
                    }

                    Text("Додаток підписаний постійним локальним сертифікатом — достатньо надати дозвіл один раз і перезапустити програму; після майбутніх оновлень дозвіл зберігатиметься автоматично.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    Divider()

                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("🎙 Мікрофон (для питань та голосової команди)")
                                .font(.subheadline.weight(.semibold))
                            Text("Дозволяє розпізнавати твої питання та запускати скріншот голосом, наприклад: «скріншот» або «виріши задачу».")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Мікрофон") {
                            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
                                NSWorkspace.shared.open(url)
                            }
                        }
                        .controlSize(.small)
                    }

                    Text("Глобальні гарячі клавіші: ⌃⌥S — область екрана, ⌃⌥F — весь екран.")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                }
                .padding(6)
            }

            if showStartInfo {
                GroupBox("Що станеться після натискання «Почати роботу»") {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("• Відкриється Control Center та плаваюче HUD-вікно підказок (невидиме під час демонстрації екрана).")
                        Text("• На вкладці «Пульт» увімкни «Звук перемовин» (⌘R), коли почнеться дзвінок.")
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(6)
                }
            }
        }
    }

    private func serviceRow(title: String, online: Bool, detail: String) -> some View {
        HStack(spacing: 10) {
            Circle()
                .fill(online ? Color.green : Color.red)
                .frame(width: 11, height: 11)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Text(online ? "Онлайн" : "Офлайн")
                .font(.caption.weight(.semibold))
                .foregroundStyle(online ? .green : .red)
        }
    }
}

// MARK: - Tab 1: Пульт (Live Session & Audio)

/// Animated bar-style VU meter driven by a normalized 0...1 level.
struct LevelMeterView: View {
    let level: Float
    let active: Bool

    private let barCount = 20

    private func barColor(_ index: Int) -> Color {
        if index >= 16 { return .red }
        if index >= 12 { return .yellow }
        return .green
    }

    var body: some View {
        let clamped = max(0, min(1, level))
        return HStack(spacing: 2) {
            ForEach(0..<barCount, id: \.self) { i in
                let lit = active && clamped > Float(i) / Float(barCount)
                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .fill(lit ? barColor(i) : Color.secondary.opacity(0.18))
                    .frame(height: 14)
            }
        }
        .animation(.easeOut(duration: 0.08), value: clamped)
        .accessibilityLabel("Рівень сигналу")
    }
}

private struct PowerSwitchButton: View {
    let isOn: Bool
    let busy: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if busy {
                    ProgressView().controlSize(.mini)
                } else {
                    Circle()
                        .fill(isOn ? Color.white : Color.secondary)
                        .frame(width: 8, height: 8)
                }
                Text(isOn ? "ВКЛ" : "ВИМК")
                    .font(.callout.weight(.bold))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .frame(minWidth: 88)
            .foregroundStyle(isOn ? Color.white : Color.primary)
            .background(Capsule().fill(isOn ? Color.green : Color.secondary.opacity(0.22)))
        }
        .buttonStyle(.plain)
        .disabled(busy)
    }
}

private struct AudioCardContainer<Content: View>: View {
    let isActive: Bool
    let content: Content

    init(isActive: Bool, @ViewBuilder content: () -> Content) {
        self.isActive = isActive
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            content
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(isActive ? Color.green.opacity(0.07) : Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(isActive ? Color.green.opacity(0.55) : Color.secondary.opacity(0.25), lineWidth: isActive ? 1.6 : 1)
        )
    }
}

private enum SessionEntry: Identifiable {
    case transcript(TranscriptItem)
    case hint(HintItem)

    var id: UUID {
        switch self {
        case .transcript(let t): return t.id
        case .hint(let hint): return hint.id
        }
    }

    var timestamp: Date {
        switch self {
        case .transcript(let t): return t.timestamp
        case .hint(let hint): return hint.timestamp
        }
    }
}

@MainActor
private final class PultUIState: ObservableObject {
    @Published var askText = ""
    @Published var deepgramKeyInput = ""
    @Published var revealDeepgramKey = false
}

struct PultTabView: View {
    @ObservedObject var h: Helper
    @Binding var onTop: Bool
    @Binding var hideFromShare: Bool

    @StateObject private var ui = PultUIState()

    private var sttProviderBinding: Binding<String> {
        Binding(
            get: { h.config.sttProvider },
            set: { newValue in
                h.config.sttProvider = newValue
                Task { await h.saveConfig() }
            }
        )
    }

    private var sttLanguageBinding: Binding<String> {
        Binding(
            get: { h.config.sttLanguage },
            set: { newValue in
                h.config.sttLanguage = newValue
                Task { await h.saveConfig() }
            }
        )
    }

    private var micModeBinding: Binding<String> {
        Binding(
            get: { h.config.micMode },
            set: { newValue in
                h.config.micMode = newValue
                Task { await h.saveConfig() }
            }
        )
    }

    private var sessionEntries: [SessionEntry] {
        var all: [SessionEntry] = []
        for item in h.transcriptItems { all.append(.transcript(item)) }
        for hint in h.hints { all.append(.hint(hint)) }
        return all.sorted { $0.timestamp < $1.timestamp }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top, spacing: 12) {
                    systemAudioCard
                    micCard
                }

                quickControlsRow
                askBar
                sessionHistory
            }
            .padding(14)
        }
    }

    // MARK: Card 1 — system audio

    private var systemAudioCard: some View {
        AudioCardContainer(isActive: h.running) {
            HStack(alignment: .center, spacing: 8) {
                Text("🔊 Звук перемовин (Zoom / Meet / Teams)")
                    .font(.subheadline.weight(.bold))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                PowerSwitchButton(isOn: h.running, busy: h.starting) {
                    h.toggle()
                }
                .keyboardShortcut("r", modifiers: [.command])
                .help("Увімкнути / вимкнути запис звуку системи (⌘R)")
            }

            LevelMeterView(level: h.systemAudioLevel, active: h.running)

            Text(h.status)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(2)

            Toggle("Авто-відповідь на питання", isOn: $h.autoHints)
                .toggleStyle(.switch)
                .font(.caption)

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                Text("Рушій STT")
                    .font(.caption.weight(.semibold))
                Picker("", selection: sttProviderBinding) {
                    Text("Локально").tag("local")
                    Text("Deepgram Nova-3 WS").tag("deepgram")
                }
                .pickerStyle(.segmented)
                .labelsHidden()

                Picker("", selection: sttLanguageBinding) {
                    Text("Авто UK+EN").tag("auto")
                    Text("Українська").tag("uk")
                    Text("English").tag("en")
                }
                .pickerStyle(.segmented)
                .labelsHidden()

                if h.running || h.micWakeEnabled {
                    Text("Зміна рушія / мови застосується після повторного ввімкнення звуку.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                if h.config.sttProvider == "deepgram" {
                    deepgramKeyBlock
                }

                if let notice = h.sttNotice {
                    Label(notice, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var deepgramKeyBlock: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Group {
                    if ui.revealDeepgramKey {
                        TextField("Deepgram API-ключ", text: $ui.deepgramKeyInput)
                    } else {
                        SecureField("Deepgram API-ключ", text: $ui.deepgramKeyInput)
                    }
                }
                .textFieldStyle(.roundedBorder)
                .font(.caption)

                Button {
                    ui.revealDeepgramKey.toggle()
                } label: {
                    Image(systemName: ui.revealDeepgramKey ? "eye.slash" : "eye")
                }
                .buttonStyle(.borderless)

                Button("Зберегти") {
                    let key = ui.deepgramKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !key.isEmpty else { return }
                    Task {
                        let ok = await h.saveConfig(deepgramApiKey: key)
                        if ok { ui.deepgramKeyInput = "" }
                    }
                }
                .controlSize(.small)
                .disabled(h.savingConfig || ui.deepgramKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            if h.config.deepgramKeySet {
                HStack(spacing: 6) {
                    Label(
                        "Ключ збережено\(h.config.deepgramKeyHint.isEmpty ? "" : " (\(h.config.deepgramKeyHint))")",
                        systemImage: "key.fill"
                    )
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.green)
                    Spacer()
                    Button("Очистити", role: .destructive) {
                        ui.deepgramKeyInput = ""
                        Task { await h.saveConfig(clearDeepgramApiKey: true) }
                    }
                    .controlSize(.mini)
                    .disabled(h.savingConfig)
                }
            } else {
                Label("Ключ не задано — буде використано локальний STT", systemImage: "exclamationmark.circle")
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }
        }
    }

    // MARK: Card 2 — microphone

    private var micCard: some View {
        AudioCardContainer(isActive: h.micWakeEnabled) {
            HStack(alignment: .center, spacing: 8) {
                Text("🎙 Мій мікрофон")
                    .font(.subheadline.weight(.bold))
                Spacer(minLength: 4)
                PowerSwitchButton(isOn: h.micWakeEnabled, busy: false) {
                    h.toggleMicWake(!h.micWakeEnabled)
                }
                .help("Увімкнути / вимкнути мікрофон")
            }

            LevelMeterView(level: h.micAudioLevel, active: h.micWakeEnabled)

            VStack(alignment: .leading, spacing: 4) {
                Text("Режим")
                    .font(.caption.weight(.semibold))
                Picker("", selection: micModeBinding) {
                    Text("Питання + Команди").tag("qa_and_commands")
                    Text("Тільки команди скріну").tag("commands_only")
                }
                .pickerStyle(.menu)
                .labelsHidden()
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Фрази для скріншота (через кому)")
                    .font(.caption.weight(.semibold))
                TextField("скріншот, виріши задачу, screenshot", text: $h.wakePhrasesText)
                    .textFieldStyle(.roundedBorder)
                    .font(.caption)
            }

            Divider()

            VStack(alignment: .leading, spacing: 3) {
                Text(h.micStatus)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(h.micWakeEnabled ? Color.green : Color.secondary)
                    .lineLimit(2)
                Text("Останнє почуте: \(h.lastMicHeard.isEmpty ? "—" : h.lastMicHeard)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
                    .textSelection(.enabled)
            }
        }
    }

    // MARK: Quick controls

    private var quickControlsRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Button {
                    h.toggleHUD()
                } label: {
                    Text(h.hudVisible ? "💡 Сховати HUD (⇧⌘H)" : "💡 Відкрити HUD (⇧⌘H)")
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut("h", modifiers: [.command, .shift])

                Button {
                    Task { await h.captureAndSolveRegion() }
                } label: {
                    HStack(spacing: 5) {
                        if h.solvingScreenshot {
                            ProgressView().controlSize(.mini)
                        }
                        Text("📸 Область (⌃⌥S)")
                    }
                }
                .disabled(h.solvingScreenshot)

                Button {
                    Task { await h.captureAndSolveFullScreen() }
                } label: {
                    Text("🖥 Екран (⌃⌥F)")
                }
                .disabled(h.solvingScreenshot)

                Spacer()
            }

            HStack(spacing: 16) {
                Toggle("Невидимий у демці", isOn: $hideFromShare)
                    .toggleStyle(.switch)
                    .font(.caption)

                Toggle("Поверх вікон", isOn: $onTop)
                    .toggleStyle(.switch)
                    .font(.caption)

                Spacer()
            }
        }
        .padding(10)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    // MARK: Manual question

    private var askBar: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                TextField("Запитати вручну або вставити текст...", text: $ui.askText)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit {
                        sendManualQuestion()
                    }

                if h.isStreaming {
                    Button("⏹ Стоп") {
                        h.stopStreaming()
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .keyboardShortcut(.return, modifiers: [.command])
                } else {
                    Button("Надіслати (⌘↩)") {
                        sendManualQuestion()
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.return, modifiers: [.command])
                    .disabled(ui.askText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }

                Button("⚡ З транскрипту") {
                    Task { await h.suggest() }
                }
                .disabled(h.thinking || h.isStreaming || h.transcriptItems.isEmpty)
                .help("Відповісти на останні репліки розмови")
            }

            HStack(spacing: 8) {
                if h.thinking {
                    ProgressView().controlSize(.mini)
                    Text("AI думає…")
                } else if h.isStreaming {
                    Text("● генерує…")
                        .foregroundStyle(Color.green)
                }
                if let ms = h.lastTTFTMs {
                    Text("TTFT \(ms) мс")
                }
                Spacer()
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
    }

    private func sendManualQuestion() {
        let q = ui.askText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        h.askQuestion(q, sourceLabel: "ручне питання")
        ui.askText = ""
    }

    // MARK: Session history

    private func speakerTitle(_ role: SpeakerRole) -> String {
        switch role {
        case .interviewer: return "🔊 Співрозмовник"
        case .me: return "🎙 Я"
        case .system: return "ℹ️ Система"
        }
    }

    private var sessionHistory: some View {
        let entries = sessionEntries
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("ІСТОРІЯ СЕСІЇ (Транскрипт + Відповіді)")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Очистити") {
                    h.clear()
                }
                .controlSize(.small)
                .disabled(entries.isEmpty && h.liveSystemInterim.isEmpty && h.liveMicInterim.isEmpty)

                Button("Експорт .md") {
                    exportMarkdown(entries)
                }
                .controlSize(.small)
                .disabled(entries.isEmpty)
            }

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        if entries.isEmpty && h.liveSystemInterim.isEmpty && h.liveMicInterim.isEmpty {
                            Text("Увімкни «Звук перемовин» (⌘R) — репліки співрозмовника з'являться тут, а відповіді AI — у HUD і в цій стрічці. Клік по репліці = відповісти на неї.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .padding(.top, 6)
                        }

                        ForEach(entries) { entry in
                            entryRow(entry)
                        }

                        if !h.liveSystemInterim.isEmpty {
                            interimRow(title: "🔊 Співрозмовник", text: h.liveSystemInterim)
                        }
                        if !h.liveMicInterim.isEmpty {
                            interimRow(title: "🎙 Я", text: h.liveMicInterim)
                        }

                        Color.clear
                            .frame(height: 1)
                            .id("session-bottom")
                    }
                    .padding(8)
                }
                .frame(height: 300)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .onChange(of: entries.count) {
                    proxy.scrollTo("session-bottom", anchor: .bottom)
                }
            }
        }
    }

    @ViewBuilder
    private func entryRow(_ entry: SessionEntry) -> some View {
        switch entry {
        case .transcript(let item):
            Button {
                h.askQuestion(item.text, sourceLabel: String(item.text.prefix(40)))
            } label: {
                HStack(alignment: .top, spacing: 6) {
                    Text(speakerTitle(item.speaker))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(item.speaker == .me ? Color.blue : Color.orange)
                    Text(item.text)
                        .font(.callout)
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Клік — згенерувати відповідь на цю репліку")

        case .hint(let hint):
            VStack(alignment: .leading, spacing: 6) {
                Text("💡 Відповідь")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
                if hint.text.isEmpty {
                    Text("● генерує…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    RichMarkdownView(
                        markdown: hint.text,
                        textColor: .primary,
                        baseFontSize: 13.5,
                        compact: true
                    )
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                Color.accentColor.opacity(0.08),
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(Color.accentColor.opacity(0.22), lineWidth: 1)
            )
        }
    }

    private func interimRow(title: String, text: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            Text(text)
                .font(.callout.italic())
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func exportMarkdown(_ entries: [SessionEntry]) {
        var out = "# Сесія співбесіди\n\n"
        for entry in entries {
            switch entry {
            case .transcript(let item):
                out += "**\(speakerTitle(item.speaker)):** \(item.text)\n\n"
            case .hint(let hint):
                let body = hint.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !body.isEmpty else { continue }
                out += "### 💡 Відповідь\n\n\(body)\n\n---\n\n"
            }
        }
        let content = out

        let stamp = ISO8601DateFormatter().string(from: Date())
            .replacingOccurrences(of: ":", with: "-")
        let panel = NSSavePanel()
        panel.title = "Експорт сесії у Markdown"
        panel.prompt = "Зберегти"
        panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
        panel.nameFieldStringValue = "session-\(stamp).md"
        panel.level = .modalPanel

        NSApp.activate()
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            try? content.write(to: url, atomically: true, encoding: .utf8)
        }
        panel.makeKeyAndOrderFront(nil)
    }
}

// MARK: - Tab 3: Скіли

struct SkillsTabView: View {
    @ObservedObject var h: Helper

    var body: some View {
        SkillsManagerView(h: h, showSearch: true)
            .padding(14)
    }
}
