// Floating customizable translucent HUD hint panel (borderless, draggable, invisible in screen sharing).
import SwiftUI
import AppKit
import UniformTypeIdentifiers

// MARK: - Hex Color Helpers

enum HUDColorHex {
    static let defaultBgHex = "#39FF14"
    static let defaultFgHex = "#FFFFFF"

    static let bgPresets: [(name: String, hex: String)] = [
        ("Неон-зелений", "#39FF14"),
        ("Ціан", "#00E5FF"),
        ("Графіт", "#111827"),
        ("Фіолетовий", "#7C3AED"),
        ("Жовтий", "#FFE600"),
        ("Рожевий", "#FF2E93"),
        ("Білий", "#FFFFFF"),
    ]

    static let fgPresets: [(name: String, hex: String)] = [
        ("Білий", "#FFFFFF"),
        ("Чорний", "#000000"),
        ("Неон-зелений", "#39FF14"),
        ("Жовтий", "#FFE600"),
        ("Блакитний", "#38BDF8"),
        ("Червоний", "#FF5555"),
    ]

    static func parseRGB(_ hex: String) -> (r: Double, g: Double, b: Double)? {
        var cleaned = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix("#") { cleaned.removeFirst() }
        if cleaned.count == 3 {
            cleaned = cleaned.map { "\($0)\($0)" }.joined()
        }
        guard cleaned.count == 6, let value = UInt32(cleaned, radix: 16) else {
            return nil
        }
        let r = Double((value >> 16) & 0xFF) / 255.0
        let g = Double((value >> 8) & 0xFF) / 255.0
        let b = Double(value & 0xFF) / 255.0
        return (r, g, b)
    }

    static func color(from hex: String, fallback: String) -> Color {
        let rgb = parseRGB(hex) ?? parseRGB(fallback) ?? (0.2235, 1.0, 0.0784)
        return Color(red: rgb.r, green: rgb.g, blue: rgb.b)
    }

    static func isLight(_ hex: String, fallback: String) -> Bool {
        let rgb = parseRGB(hex) ?? parseRGB(fallback) ?? (1.0, 1.0, 1.0)
        let luminance = 0.2126 * rgb.r + 0.7152 * rgb.g + 0.0722 * rgb.b
        return luminance >= 0.45
    }

    static func hexString(from color: Color, fallback: String) -> String {
        let ns = NSColor(color)
        guard let srgb = ns.usingColorSpace(.sRGB) else { return fallback }
        let r = Int(round(max(0, min(1, srgb.redComponent)) * 255.0))
        let g = Int(round(max(0, min(1, srgb.greenComponent)) * 255.0))
        let b = Int(round(max(0, min(1, srgb.blueComponent)) * 255.0))
        return String(format: "#%02X%02X%02X", r, g, b)
    }
}

// MARK: - Reliable Native Window Drag Handle

private final class DragHandleNSView: NSView {
    override var mouseDownCanMoveWindow: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        window?.performDrag(with: event)
    }
}

private struct WindowDragHandle: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let v = DragHandleNSView()
        v.wantsLayer = false
        return v
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}

// MARK: - Floating NSPanel Controller

private final class HintHUDPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class HintHUDController: NSObject, NSWindowDelegate {
    private var panel: HintHUDPanel?
    private weak var helper: Helper?
    private var currentOnTop = true
    private var currentHideFromShare = true
    private var isExpanded = false
    private var savedCompactSize = NSSize(width: 520, height: 420)

    private let frameDefaultsKey = "hudWindowFrame"
    private let compactDefaultSize = NSSize(width: 520, height: 420)
    private let expandedDefaultSize = NSSize(width: 760, height: 640)

    var isVisible: Bool {
        panel?.isVisible ?? false
    }

    func attach(helper: Helper) {
        self.helper = helper
    }

    func updateWindowStyle(onTop: Bool, hideFromShare: Bool) {
        currentOnTop = onTop
        currentHideFromShare = hideFromShare
        guard let panel else { return }
        panel.level = onTop ? .floating : .normal
        panel.sharingType = hideFromShare ? .none : .readOnly
        panel.alphaValue = 1.0
    }

    func showWithoutActivating() {
        ensurePanel()
        guard let panel else { return }
        panel.level = currentOnTop ? .floating : .normal
        panel.sharingType = currentHideFromShare ? .none : .readOnly
        panel.alphaValue = 1.0
        panel.orderFrontRegardless()
        helper?.hudVisible = true
    }

    func hide() {
        panel?.orderOut(nil)
        helper?.hudVisible = false
    }

    func toggle() {
        if isVisible {
            hide()
        } else {
            showWithoutActivating()
        }
    }

    @discardableResult
    func toggleExpanded() -> Bool {
        ensurePanel()
        guard let panel else { return isExpanded }
        let cur = panel.frame
        let targetSize: NSSize
        if !isExpanded {
            savedCompactSize = NSSize(
                width: max(340, min(cur.width, 640)),
                height: max(180, min(cur.height, 480))
            )
            targetSize = expandedDefaultSize
            isExpanded = true
        } else {
            targetSize = savedCompactSize
            isExpanded = false
        }

        // Preserve top-right corner and clamp cleanly inside screen visibleFrame
        var newOrigin = NSPoint(
            x: cur.maxX - targetSize.width,
            y: cur.maxY - targetSize.height
        )
        if let screen = panel.screen ?? NSScreen.main ?? NSScreen.screens.first {
            let vf = screen.visibleFrame
            let clampedW = min(targetSize.width, vf.width - 16)
            let clampedH = min(targetSize.height, vf.height - 16)
            newOrigin.x = max(vf.minX + 8, min(newOrigin.x, vf.maxX - clampedW - 8))
            newOrigin.y = max(vf.minY + 8, min(newOrigin.y, vf.maxY - clampedH - 8))
            let newFrame = NSRect(origin: newOrigin, size: NSSize(width: clampedW, height: clampedH))
            panel.setFrame(newFrame, display: true, animate: true)
            persistFrame(panel)
            return isExpanded
        }
        panel.setFrame(NSRect(origin: newOrigin, size: targetSize), display: true, animate: true)
        persistFrame(panel)
        return isExpanded
    }

    private func ensurePanel() {
        if panel != nil { return }
        guard let helper else { return }

        let frame = restoredFrame(defaultSize: compactDefaultSize)
        isExpanded = frame.width >= 680 || frame.height >= 540

        let p = HintHUDPanel(
            contentRect: frame,
            styleMask: [.nonactivatingPanel, .borderless, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        p.isFloatingPanel = true
        p.isOpaque = false
        p.backgroundColor = .clear
        p.alphaValue = 1.0
        p.hasShadow = false
        p.isMovable = true
        p.isMovableByWindowBackground = true
        p.isReleasedWhenClosed = false
        p.hidesOnDeactivate = false
        p.level = currentOnTop ? .floating : .normal
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.sharingType = currentHideFromShare ? .none : .readOnly
        p.minSize = NSSize(width: 340, height: 180)
        p.delegate = self

        let rootView = HintHUDView(
            h: helper,
            initialExpanded: isExpanded,
            onToggleExpand: { [weak self] in
                self?.toggleExpanded() ?? false
            },
            onClose: { [weak self] in
                self?.hide()
            }
        )
        let hosting = NSHostingView(rootView: rootView)
        hosting.wantsLayer = true
        hosting.layer?.backgroundColor = NSColor.clear.cgColor
        hosting.frame = NSRect(origin: .zero, size: frame.size)
        hosting.autoresizingMask = [.width, .height]
        p.contentView = hosting

        self.panel = p
    }

    private func restoredFrame(defaultSize: NSSize) -> NSRect {
        if let saved = UserDefaults.standard.string(forKey: frameDefaultsKey) {
            let rect = NSRectFromString(saved)
            if rect.width >= 340, rect.height >= 180 {
                let visibleOnSomeScreen = NSScreen.screens.contains { $0.visibleFrame.intersects(rect) }
                if visibleOnSomeScreen {
                    return rect
                }
            }
        }
        return NSRect(origin: initialOrigin(for: defaultSize), size: defaultSize)
    }

    private func persistFrame(_ window: NSWindow) {
        UserDefaults.standard.set(NSStringFromRect(window.frame), forKey: frameDefaultsKey)
    }

    private func initialOrigin(for size: NSSize) -> NSPoint {
        if let screen = NSScreen.main ?? NSScreen.screens.first {
            let vf = screen.visibleFrame
            let margin: CGFloat = 24
            return NSPoint(
                x: vf.maxX - size.width - margin,
                y: vf.maxY - size.height - margin
            )
        }
        return NSPoint(x: 800, y: 600)
    }

    func windowDidMove(_ notification: Notification) {
        if let w = notification.object as? NSWindow { persistFrame(w) }
    }

    func windowDidResize(_ notification: Notification) {
        if let w = notification.object as? NSWindow { persistFrame(w) }
    }

    func windowWillClose(_ notification: Notification) {
        helper?.hudVisible = false
    }
}

// MARK: - HUD SwiftUI View

@MainActor
private final class HintHUDUIState: ObservableObject {
    @Published var showAppearancePopover = false
    @Published var copied = false
    @Published var exported = false
    @Published var isExpanded: Bool
    @Published var transcriptCollapsed = false
    @Published var autoFollow = true
    var scrollMonitor: Any?

    init(isExpanded: Bool = false) {
        self.isExpanded = isExpanded
    }
}

/// Mini VU meter (4 bars) driven by a 0...1 audio level.
private struct MiniVU: View {
    let level: Float
    let active: Bool

    var body: some View {
        let v = active ? Double(min(1, max(0, level))).squareRoot() : 0
        HStack(alignment: .bottom, spacing: 1.5) {
            ForEach(0..<4, id: \.self) { i in
                let on = v > Double(i) / 4.0 + 0.05
                RoundedRectangle(cornerRadius: 1)
                    .fill(on ? Color.green : Color.white.opacity(0.25))
                    .frame(width: 3, height: CGFloat(4 + i * 3))
            }
        }
        .frame(height: 13, alignment: .bottom)
    }
}

enum HintTiers {
    static let tier1Header = "### Коротко по суті"
    static let tier2Header = "### Детальніше"

    /// Splits streaming text into (tier1, tier2). Returns nil when the format is not tiered.
    static func split(_ text: String) -> (tier1: String, tier2: String?)? {
        guard let r1 = text.range(of: tier1Header) else { return nil }
        let afterT1 = text[r1.upperBound...]
        let preamble = String(text[..<r1.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        func withPreamble(_ body: String) -> String {
            preamble.isEmpty ? body : (body.isEmpty ? preamble : preamble + "\n\n" + body)
        }
        if let r2 = afterT1.range(of: tier2Header) {
            let t1 = withPreamble(String(afterT1[..<r2.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines))
            let t2 = String(afterT1[r2.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            return (t1, t2)
        }
        return (withPreamble(String(afterT1).trimmingCharacters(in: .whitespacesAndNewlines)), nil)
    }
}

struct HintHUDView: View {
    @ObservedObject var h: Helper
    let onToggleExpand: () -> Bool
    let onClose: () -> Void

    @AppStorage("hudBgTransparency") private var hudBgTransparency: Double = 0.80
    @AppStorage("hudFgTransparency") private var hudFgTransparency: Double = 0.10
    @AppStorage("hudBgColorHex") private var hudBgColorHex: String = HUDColorHex.defaultBgHex
    @AppStorage("hudFgColorHex") private var hudFgColorHex: String = HUDColorHex.defaultFgHex
    @AppStorage("hideFromShare") private var hideFromShare = true
    @AppStorage("alwaysOnTop") private var onTop = true
    @StateObject private var ui: HintHUDUIState

    init(
        h: Helper,
        initialExpanded: Bool = false,
        onToggleExpand: @escaping () -> Bool,
        onClose: @escaping () -> Void
    ) {
        self.h = h
        self.onToggleExpand = onToggleExpand
        self.onClose = onClose
        self._ui = StateObject(wrappedValue: HintHUDUIState(isExpanded: initialExpanded))
    }

    private var bgColor: Color {
        HUDColorHex.color(from: hudBgColorHex, fallback: HUDColorHex.defaultBgHex)
    }

    private var fgColor: Color {
        HUDColorHex.color(from: hudFgColorHex, fallback: HUDColorHex.defaultFgHex)
    }

    private var shadowColor: Color {
        HUDColorHex.isLight(hudFgColorHex, fallback: HUDColorHex.defaultFgHex)
            ? Color.black
            : Color.white
    }

    private var bgColorBinding: Binding<Color> {
        Binding(
            get: { bgColor },
            set: { hudBgColorHex = HUDColorHex.hexString(from: $0, fallback: HUDColorHex.defaultBgHex) }
        )
    }

    private var fgColorBinding: Binding<Color> {
        Binding(
            get: { fgColor },
            set: { hudFgColorHex = HUDColorHex.hexString(from: $0, fallback: HUDColorHex.defaultFgHex) }
        )
    }

    private var bgOpacity: Double {
        max(0.05, min(1.0, 1.0 - hudBgTransparency))
    }

    private var fgOpacity: Double {
        max(0.40, min(1.0, 1.0 - hudFgTransparency))
    }

    private var headerTitle: String {
        if h.hints.isEmpty {
            return "💡 Підказки"
        }
        let idx = min(max(0, h.currentHintIndex), h.hints.count - 1) + 1
        return "💡 Підказки (\(idx)/\(h.hints.count))"
    }

    private var currentHintText: String {
        h.currentHintText
    }

    var body: some View {
        ZStack {
            // Translucent customizable background (default #39FF14 @ 80% transparency = 0.20 opacity)
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(bgColor.opacity(bgOpacity))
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .stroke(bgColor.opacity(min(1.0, bgOpacity + 0.30)), lineWidth: 1.2)
                )

            // Native AppKit drag layer underneath interactive controls
            WindowDragHandle()
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))

            // Foreground: customizable text/icons at fgOpacity (default 0.90) with adaptive contrast shadow
            VStack(alignment: .leading, spacing: 6) {
                topBar
                infoStrip
                divider
                responseBody
                divider
                transcriptStrip
            }
            .padding(12)
            .foregroundStyle(fgColor)
            .opacity(fgOpacity)
            .shadow(color: shadowColor.opacity(0.95), radius: 1.2, x: 0, y: 0.5)
            .shadow(color: shadowColor.opacity(0.75), radius: 4, x: 0, y: 1)
        }
        .frame(minWidth: 340, minHeight: 180)
        .background(Color.clear)
        .onAppear { installScrollMonitor() }
        .onDisappear { removeScrollMonitor() }
        .onChange(of: h.isStreaming) {
            if h.isStreaming { ui.autoFollow = true }
        }
    }

    private var divider: some View {
        Rectangle().fill(fgColor.opacity(0.28)).frame(height: 1)
    }

    // MARK: Scroll follow (don't fight manual scroll)

    private func installScrollMonitor() {
        guard ui.scrollMonitor == nil else { return }
        let state = ui
        ui.scrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { event in
            if event.window is HintHUDPanel, event.scrollingDeltaY > 0 {
                Task { @MainActor in state.autoFollow = false }
            }
            return event
        }
    }

    private func removeScrollMonitor() {
        if let m = ui.scrollMonitor { NSEvent.removeMonitor(m) }
        ui.scrollMonitor = nil
    }

    // MARK: Sub-header

    private var activeSkillsLabel: String {
        let names = h.skills.filter { $0.active }.map { $0.name }
        if names.isEmpty { return "без скілу" }
        if names.count == 1 { return names[0] }
        return "\(names[0]) +\(names.count - 1)"
    }

    private var ttftText: String? {
        guard let ms = h.lastTTFTMs else { return nil }
        return String(format: "%.1fs", Double(ms) / 1000.0)
    }

    private var infoStrip: some View {
        HStack(spacing: 8) {
            Menu {
                if h.skills.isEmpty {
                    Text("Скілів немає")
                }
                ForEach(h.skills) { skill in
                    Button {
                        Task { await h.toggleSkill(skill, active: !skill.active) }
                    } label: {
                        Text((skill.active ? "✓ " : "    ") + skill.name)
                    }
                }
            } label: {
                Text("Скіл: \(activeSkillsLabel) ▾")
                    .font(.system(size: 11, weight: .semibold))
                    .lineLimit(1)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Швидке вмикання/вимикання скілів")

            Text(h.config.activeBadgeText)
                .font(.system(size: 10, weight: .semibold))
                .lineLimit(1)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(Capsule().fill(fgColor.opacity(0.15)))
                .help("Активна модель / провайдер")

            Spacer(minLength: 4)

            if h.isStreaming {
                Text("● стрім" + (ttftText.map { " · \($0)" } ?? ""))
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(Color.red)
            } else if h.thinking || h.solvingScreenshot {
                HStack(spacing: 4) {
                    ProgressView().controlSize(.mini).environment(\.colorScheme, .dark)
                    Text("думаю…").font(.system(size: 11, weight: .semibold))
                }
            } else if let t = ttftText {
                Text("TTFT \(t)")
                    .font(.system(size: 10, weight: .medium))
                    .opacity(0.7)
            }
        }
        .frame(height: 22)
    }

    // MARK: Response body

    private var responseBody: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    responseContent
                    Color.clear.frame(height: 1).id("hud-bottom")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .overlay(alignment: .bottomTrailing) {
                if h.isStreaming && !ui.autoFollow {
                    Button {
                        ui.autoFollow = true
                        withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo("hud-bottom", anchor: .bottom) }
                    } label: {
                        Text("↓ до кінця")
                            .font(.system(size: 10, weight: .bold))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Capsule().fill(Color.black.opacity(0.55)))
                            .foregroundStyle(Color.white)
                    }
                    .buttonStyle(.plain)
                    .padding(4)
                }
            }
            .onChange(of: currentHintText) {
                guard h.isStreaming, ui.autoFollow else { return }
                proxy.scrollTo("hud-bottom", anchor: .bottom)
            }
        }
        .frame(maxHeight: .infinity)
        .layoutPriority(3)
    }

    @ViewBuilder
    private var responseContent: some View {
        let text = currentHintText
        if text.isEmpty {
            Text("Очікую підказку… Натисни ⚡ або ⌘↩")
                .font(.system(size: 15, weight: .semibold))
                .lineSpacing(3)
                .padding(.vertical, 2)
        } else if let tiers = HintTiers.split(text) {
            VStack(alignment: .leading, spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("КОРОТКО ПО СУТІ")
                        .font(.system(size: 10, weight: .heavy))
                        .tracking(0.8)
                        .opacity(0.75)
                    if tiers.tier1.isEmpty {
                        Text("…").font(.system(size: 15))
                    } else {
                        RichMarkdownView(markdown: tiers.tier1, textColor: fgColor, baseFontSize: 15, compact: true)
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(fgColor.opacity(0.12))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(fgColor.opacity(0.55), lineWidth: 1.2)
                )

                if let t2 = tiers.tier2 {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("ДЕТАЛЬНІШЕ")
                            .font(.system(size: 10, weight: .heavy))
                            .tracking(0.8)
                            .opacity(0.65)
                        if !t2.isEmpty {
                            RichMarkdownView(markdown: t2, textColor: fgColor, baseFontSize: 13.5)
                        }
                    }
                    .padding(.horizontal, 4)
                }
            }
            .padding(.vertical, 2)
        } else {
            RichMarkdownView(markdown: text, textColor: fgColor, baseFontSize: 15)
                .padding(.vertical, 2)
        }
    }

    // MARK: Live transcript strip

    private var recentTranscript: [TranscriptItem] {
        Array(h.transcriptItems.suffix(12))
    }

    private func speakerBadge(_ role: SpeakerRole) -> (text: String, color: Color) {
        switch role {
        case .interviewer: return ("🔊 Співрозмовник", Color.cyan)
        case .me: return ("🎙 Я", Color.orange)
        case .system: return ("⚙ Система", Color.gray)
        }
    }

    private var transcriptStrip: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Button {
                    ui.transcriptCollapsed.toggle()
                } label: {
                    Text((ui.transcriptCollapsed ? "▸" : "▾") + " Живий транскрипт (клік = відповісти)")
                        .font(.system(size: 11, weight: .bold))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Згорнути / розгорнути транскрипт")

                Spacer(minLength: 4)

                if h.running || h.micWakeEnabled {
                    Circle().fill(Color.green).frame(width: 6, height: 6)
                }

                Button("Очистити") {
                    h.transcriptItems.removeAll()
                    h.liveSystemInterim = ""
                    h.liveMicInterim = ""
                }
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .semibold))
                    .opacity(h.transcriptItems.isEmpty ? 0.35 : 1.0)
                    .disabled(h.transcriptItems.isEmpty)
            }
            .frame(height: 18)

            if !ui.transcriptCollapsed {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 3) {
                            ForEach(recentTranscript) { item in
                                transcriptRow(item)
                            }
                            if !h.liveSystemInterim.isEmpty {
                                interimRow(badge: "🔊", text: h.liveSystemInterim)
                            }
                            if !h.liveMicInterim.isEmpty {
                                interimRow(badge: "🎙", text: h.liveMicInterim)
                            }
                            Color.clear.frame(height: 1).id("tr-bottom")
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .onChange(of: h.transcriptItems.count) {
                        proxy.scrollTo("tr-bottom", anchor: .bottom)
                    }
                    .onChange(of: h.liveSystemInterim) {
                        proxy.scrollTo("tr-bottom", anchor: .bottom)
                    }
                    .onChange(of: h.liveMicInterim) {
                        proxy.scrollTo("tr-bottom", anchor: .bottom)
                    }
                }
                .frame(minHeight: 40, maxHeight: .infinity)

                if h.micWakeEnabled, !h.lastMicHeard.isEmpty {
                    Text("🎙 почув: \(h.lastMicHeard)")
                        .font(.system(size: 10, weight: .regular))
                        .italic()
                        .lineLimit(1)
                        .opacity(0.6)
                }
            }
        }
        .layoutPriority(1)
        .frame(maxHeight: ui.transcriptCollapsed ? 18 : 140)
    }

    private func transcriptRow(_ item: TranscriptItem) -> some View {
        let badge = speakerBadge(item.speaker)
        return Button {
            h.askQuestion(item.text, sourceLabel: String(item.text.prefix(40)))
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(badge.text)
                    .font(.system(size: 9, weight: .bold))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(badge.color.opacity(0.35)))
                    .fixedSize()
                Text(item.text)
                    .font(.system(size: 12))
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Відповісти на цю репліку")
    }

    private func interimRow(badge: String, text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(badge).font(.system(size: 10))
            Text(text)
                .font(.system(size: 12))
                .italic()
                .foregroundStyle(Color.gray)
                .lineLimit(2)
            Spacer(minLength: 0)
        }
    }

    private var topBar: some View {
        HStack(spacing: 8) {
            // Dedicated drag area: grip + empty space (WindowDragHandle underneath)
            ZStack(alignment: .leading) {
                WindowDragHandle()
                Text("⠿")
                    .font(.system(size: 16, weight: .bold))
                    .opacity(0.75)
                    .allowsHitTesting(false)
            }
            .frame(width: 18, height: 24)
            .help("Затисни й перетягни, щоб перемістити вікно")

            audioPill(
                title: "🔊 Перемовини",
                on: h.running,
                busy: h.starting,
                level: h.systemAudioLevel,
                help: "Звук перемовин (системний звук) — вкл/викл"
            ) {
                h.toggle()
            }

            audioPill(
                title: "🎙 Мікрофон",
                on: h.micWakeEnabled,
                busy: false,
                level: h.micAudioLevel,
                help: "Мікрофон — вкл/викл"
            ) {
                h.toggleMicWake(!h.micWakeEnabled)
            }

            Button {
                Task { await h.captureAndSolveRegion() }
            } label: {
                Text("📸").font(.system(size: 13)).frame(width: 22, height: 22).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(h.solvingScreenshot)
            .opacity(h.solvingScreenshot ? 0.35 : 1.0)
            .help("Скріншот області (⌃⌥S)")

            Button {
                Task { await h.captureAndSolveFullScreen() }
            } label: {
                Text("🖥").font(.system(size: 13)).frame(width: 22, height: 22).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(h.solvingScreenshot)
            .opacity(h.solvingScreenshot ? 0.35 : 1.0)
            .help("Скріншот всього екрана (⌃⌥F)")

            if h.isStreaming {
                Button {
                    h.stopStreaming()
                } label: {
                    Text("⏹ Стоп")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(Color.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(Color.red.opacity(0.9)))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .help("Зупинити генерацію")
            } else {
                Button {
                    Task { await h.suggest() }
                } label: {
                    Text("⚡").font(.system(size: 13)).frame(width: 22, height: 22).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Відповісти зараз (⌘↩)")
            }

            Spacer(minLength: 0)

            Button {
                hideFromShare.toggle()
                h.updateHUDStyle(onTop: onTop, hideFromShare: hideFromShare)
            } label: {
                Text("👁")
                    .font(.system(size: 13))
                    .frame(width: 22, height: 22)
                    .background(Circle().fill(hideFromShare ? Color.green.opacity(0.55) : Color.red.opacity(0.35)))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .help(hideFromShare ? "Невидимий у демонстрації екрана (клік — показати)" : "ВИДИМИЙ у демонстрації екрана (клік — сховати)")

            hudIconButton(systemName: "chevron.left", help: "Попередня підказка", disabled: !h.canGoPreviousHint, size: 16) {
                h.previousHint()
            }

            if !h.hints.isEmpty {
                Text("\(min(max(0, h.currentHintIndex), h.hints.count - 1) + 1)/\(h.hints.count)")
                    .font(.system(size: 10, weight: .semibold))
                    .monospacedDigit()
                    .fixedSize()
            }

            hudIconButton(systemName: "chevron.right", help: "Наступна підказка", disabled: !h.canGoNextHint, size: 16) {
                h.nextHint()
            }

            hudIconButton(
                systemName: ui.copied ? "checkmark" : "doc.on.doc",
                help: "Копіювати підказку",
                disabled: currentHintText.isEmpty
            ) {
                copyCurrentHint()
            }

            hudIconButton(
                systemName: ui.exported ? "checkmark.circle" : "square.and.arrow.up",
                help: "Експортувати розв'язок у Markdown (.md)",
                disabled: currentHintText.isEmpty,
                size: 20
            ) {
                exportCurrentHintMarkdown()
            }

            hudIconButton(
                systemName: ui.isExpanded
                    ? "arrow.down.right.and.arrow.up.left"
                    : "arrow.up.left.and.arrow.down.right",
                help: ui.isExpanded ? "Компактний режим (520×420)" : "Розширений режим читання (760×640)",
                disabled: false,
                size: 20
            ) {
                ui.isExpanded = onToggleExpand()
            }

            Button {
                NSApp.activate()
                ui.showAppearancePopover.toggle()
            } label: {
                Image(systemName: "paintpalette")
                    .font(.system(size: 13, weight: .semibold))
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Кольори та прозорість HUD")
            .popover(isPresented: $ui.showAppearancePopover, arrowEdge: .bottom) {
                appearancePopover
            }

            hudIconButton(systemName: "xmark", help: "Panic: сховати HUD (запис не зупиняється)", disabled: false) {
                onClose()
            }
        }
        .frame(height: 30)
    }

    private func audioPill(
        title: String,
        on: Bool,
        busy: Bool,
        level: Float,
        help: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Text(title)
                    .font(.system(size: 11, weight: .semibold))
                    .lineLimit(1)
                    .fixedSize()
                if busy {
                    ProgressView().controlSize(.mini).environment(\.colorScheme, .dark)
                } else {
                    MiniVU(level: level, active: on)
                }
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(Capsule().fill(on ? Color.green.opacity(0.45) : fgColor.opacity(0.12)))
            .overlay(Capsule().stroke(on ? Color.green : fgColor.opacity(0.3), lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(help)
    }

    private func hudIconButton(
        systemName: String,
        help: String,
        disabled: Bool,
        size: CGFloat = 24,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 13, weight: .semibold))
                .frame(width: size, height: size)
                .contentShape(Rectangle())
                .opacity(disabled ? 0.35 : 1.0)
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .help(help)
    }

    private var appearancePopover: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Вигляд вікна підказок")
                .font(.headline)

            // Background color picker + quick swatches
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    ColorPicker("Колір фону", selection: bgColorBinding, supportsOpacity: false)
                        .font(.subheadline)
                    Spacer()
                    Text(hudBgColorHex.uppercased())
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
                HStack(spacing: 6) {
                    ForEach(HUDColorHex.bgPresets, id: \.hex) { preset in
                        colorSwatch(
                            hex: preset.hex,
                            name: preset.name,
                            selected: hudBgColorHex.caseInsensitiveCompare(preset.hex) == .orderedSame
                        ) {
                            hudBgColorHex = preset.hex
                        }
                    }
                }
            }

            // Text color picker + quick swatches
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    ColorPicker("Колір тексту", selection: fgColorBinding, supportsOpacity: false)
                        .font(.subheadline)
                    Spacer()
                    Text(hudFgColorHex.uppercased())
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
                HStack(spacing: 6) {
                    ForEach(HUDColorHex.fgPresets, id: \.hex) { preset in
                        colorSwatch(
                            hex: preset.hex,
                            name: preset.name,
                            selected: hudFgColorHex.caseInsensitiveCompare(preset.hex) == .orderedSame
                        ) {
                            hudFgColorHex = preset.hex
                        }
                    }
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Прозорість фону")
                        .font(.subheadline)
                    Spacer()
                    Text("\(Int(round(hudBgTransparency * 100)))%")
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                Slider(value: $hudBgTransparency, in: 0.0...0.95, step: 0.01)
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Прозорість тексту")
                        .font(.subheadline)
                    Spacer()
                    Text("\(Int(round(hudFgTransparency * 100)))%")
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                Slider(value: $hudFgTransparency, in: 0.0...0.60, step: 0.01)
            }

            HStack {
                Text("Перетягуй за верхню панель")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Скинути") {
                    hudBgColorHex = HUDColorHex.defaultBgHex
                    hudFgColorHex = HUDColorHex.defaultFgHex
                    hudBgTransparency = 0.80
                    hudFgTransparency = 0.10
                }
                .controlSize(.small)
            }
        }
        .padding(14)
        .frame(width: 280)
        .foregroundStyle(.primary)
        .shadow(color: .clear, radius: 0)
    }

    private func colorSwatch(hex: String, name: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Circle()
                .fill(HUDColorHex.color(from: hex, fallback: hex))
                .frame(width: 20, height: 20)
                .overlay(
                    Circle()
                        .stroke(selected ? Color.accentColor : Color.primary.opacity(0.25), lineWidth: selected ? 2.5 : 1)
                )
        }
        .buttonStyle(.plain)
        .help("\(name) (\(hex))")
    }

    private func copyCurrentHint() {
        let text = currentHintText
        guard !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        ui.copied = true
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            await MainActor.run {
                ui.copied = false
            }
        }
    }

    private func exportCurrentHintMarkdown() {
        let text = currentHintText
        guard !text.isEmpty else { return }

        NSApp.activate()
        let panel = NSSavePanel()
        panel.title = "Зберегти розв'язок у Markdown"
        panel.prompt = "Зберегти"
        panel.nameFieldStringValue = "rozvyazok.md"
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        let mdType = UTType(filenameExtension: "md") ?? .plainText
        panel.allowedContentTypes = [mdType, .plainText]
        panel.level = .modalPanel

        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            do {
                try text.write(to: url, atomically: true, encoding: .utf8)
                Task { @MainActor in
                    ui.exported = true
                    try? await Task.sleep(for: .seconds(1.8))
                    ui.exported = false
                }
            } catch {
                Task { @MainActor in
                    h.status = "помилка експорту: \(error.localizedDescription)"
                }
            }
        }
        panel.makeKeyAndOrderFront(nil)
    }
}
