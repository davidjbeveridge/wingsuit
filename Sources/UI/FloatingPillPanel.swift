import AppKit
import Combine
import SwiftUI
import WingsuitCore

@MainActor
public final class FloatingPillModel: ObservableObject {
    @Published public var activeMode: ModeManifest?
    @Published public var availableModes: [ModeManifest] = []
    @Published public var status: HUDStatus = .idle
    @Published public var audioLevel: Float = 0.0
    @Published public var inputText: String = ""
    @Published public var isInputFocused: Bool = false
    @Published public var isCompact: Bool = false
    public let tokens: DesignTokens

    public init(tokens: DesignTokens = .load()) {
        self.tokens = tokens
    }
}

private struct HybridCommandTextField: NSViewRepresentable {
    @Binding var text: String
    @Binding var isFocused: Bool
    let placeholder: String
    let onSubmit: (String) -> Void
    let onCancel: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 13, weight: .regular)
        field.textColor = NSColor(srgbRed: 248 / 255, green: 250 / 255, blue: 252 / 255, alpha: 1)
        field.placeholderAttributedString = NSAttributedString(
            string: placeholder,
            attributes: [
                .foregroundColor: NSColor(srgbRed: 148 / 255, green: 163 / 255, blue: 184 / 255, alpha: 0.72),
                .font: NSFont.systemFont(ofSize: 13, weight: .regular)
            ]
        )
        field.delegate = context.coordinator
        field.lineBreakMode = .byTruncatingHead
        return field
    }

    func updateNSView(_ nsView: NSTextField, context: Context) {
        if nsView.stringValue != text {
            nsView.stringValue = text
        }
        if isFocused, let window = nsView.window, window.firstResponder !== nsView.currentEditor() {
            window.makeKey()
            window.makeFirstResponder(nsView)
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: HybridCommandTextField

        init(_ parent: HybridCommandTextField) {
            self.parent = parent
        }

        func controlTextDidBeginEditing(_ obj: Notification) {
            parent.isFocused = true
        }

        func controlTextDidChange(_ obj: Notification) {
            if let field = obj.object as? NSTextField {
                parent.text = field.stringValue
            }
        }

        func controlTextDidEndEditing(_ obj: Notification) {
            parent.isFocused = false
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                let submitted = parent.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !submitted.isEmpty {
                    parent.onSubmit(submitted)
                    parent.text = ""
                }
                parent.isFocused = false
                return true
            }
            if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
                parent.isFocused = false
                parent.onCancel()
                return true
            }
            return false
        }
    }
}

public struct FloatingPillView: View {
    @ObservedObject public var model: FloatingPillModel
    public let onSelectMode: (String) -> Void
    public let onSubmitCommand: (String) -> Void
    public let onCancelInput: () -> Void
    public let onOpenSettings: () -> Void

    public var body: some View {
        let tokens = model.tokens
        let pillWidth = model.isCompact ? tokens.geometry.floatingPill.widthCompactPt : tokens.geometry.floatingPill.widthDefaultPt
        let pillHeight = tokens.geometry.floatingPill.heightPt
        let cornerRadius = tokens.geometry.floatingPill.cornerRadiusPt

        let modeColorHex = model.activeMode?.accentColor ?? tokens.colors.accent.pilotCyan
        let modeAccent = Color(wingsuitRGBA: modeColorHex, fallback: .cyan)
        let indicator = tokens.indicator(for: model.status)
        let statusColor = Color(wingsuitRGBA: indicator.dotColor, fallback: .gray)

        HStack(spacing: 10) {
            // Live Audio Waveform Visualizer
            AudioWaveformBars(level: model.audioLevel, accent: modeAccent)
                .frame(width: 28, height: 18)

            // Clickable Mode Switcher Badge
            Menu {
                ForEach(model.availableModes) { mode in
                    Button {
                        onSelectMode(mode.id)
                    } label: {
                        HStack {
                            Text(mode.name)
                            if mode.id == model.activeMode?.id {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: model.activeMode?.icon ?? "paperplane.fill")
                        .font(.system(size: 10, weight: .semibold))
                    Text((model.activeMode?.id ?? "PILOT").uppercased())
                        .font(.system(size: tokens.typography.modeBadge.sizePt, weight: .semibold, design: .rounded))
                        .tracking(tokens.typography.modeBadge.tracking ?? 0.4)
                }
                .foregroundStyle(modeAccent)
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(modeAccent.opacity(0.14), in: Capsule())
                .overlay(Capsule().strokeBorder(modeAccent.opacity(0.35), lineWidth: 0.75))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()

            // Inline Hybrid Text Input (shown in expanded mode)
            if !model.isCompact {
                HybridCommandTextField(
                    text: $model.inputText,
                    isFocused: $model.isInputFocused,
                    placeholder: "Type command or speak… (⌘D)",
                    onSubmit: onSubmitCommand,
                    onCancel: onCancelInput
                )
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color(wingsuitRGBA: tokens.colors.surface.inputFill, fallback: .white.opacity(0.07)))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(model.isInputFocused ? modeAccent.opacity(0.65) : Color.clear, lineWidth: 1)
                )
            } else {
                Spacer(minLength: 4)
            }

            // Action / Yield Status Pill
            HStack(spacing: 5) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 6, height: 6)
                Text(indicator.label)
                    .font(.system(size: 10, weight: .semibold, design: .rounded))
                    .tracking(0.3)
                    .foregroundStyle(statusColor)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(statusColor.opacity(0.15), in: Capsule())
            .overlay(Capsule().strokeBorder(statusColor.opacity(0.35), lineWidth: 0.75))
            .fixedSize()

            Button(action: onOpenSettings) {
                Image(systemName: "gearshape.fill")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Color(wingsuitRGBA: tokens.colors.text.secondary, fallback: .gray))
                    .frame(width: 24, height: 24)
                    .background(Color.white.opacity(0.06), in: Circle())
            }
            .buttonStyle(.plain)
            .help("Open Wingsuit Settings (Providers, Modes, MCP)")
        }
        .padding(.horizontal, 12)
        .frame(width: pillWidth, height: pillHeight)
        .background(
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(Color(wingsuitRGBA: tokens.colors.surface.pillBackground, fallback: Color.black.opacity(0.78)))
        )
        .overlay(
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .strokeBorder(
                    model.status == .humanYield
                        ? Color(wingsuitRGBA: tokens.colors.accent.yieldAmber).opacity(0.7)
                        : Color(wingsuitRGBA: tokens.colors.surface.borderHairline, fallback: .white.opacity(0.14)),
                    lineWidth: 1
                )
        )
        .shadow(
            color: .black.opacity(tokens.geometry.floatingPill.shadowOpacity),
            radius: tokens.geometry.floatingPill.shadowRadiusPt,
            x: 0,
            y: 8
        )
    }
}

private struct AudioWaveformBars: View {
    let level: Float
    let accent: Color

    private let weights: [CGFloat] = [0.45, 0.75, 1.0, 0.85, 0.65, 0.9, 0.5]

    var body: some View {
        HStack(spacing: 2) {
            ForEach(Array(weights.enumerated()), id: \.offset) { _, weight in
                let activeHeight = max(3, min(16, 3 + CGFloat(level) * 14 * weight))
                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(accent.opacity(level > 0.03 ? 0.95 : 0.45))
                    .frame(width: 2.2, height: activeHeight)
                    .animation(.easeOut(duration: 0.08), value: level)
            }
        }
    }
}

/// Non-activating glassmorphic floating pill panel (`⌃Space` toggle, `⌘D` inline hybrid input).
@MainActor
public final class FloatingPillPanel: NSPanel {
    public let model: FloatingPillModel
    private let eventBus: EventBus
    private let modeManager: ModeManager
    private let onOpenSettings: @MainActor () -> Void
    private var eventTask: Task<Void, Never>?
    private var isRestoringPosition = false

    public init(
        eventBus: EventBus,
        modeManager: ModeManager,
        tokens: DesignTokens = .load(),
        onOpenSettings: @escaping @MainActor () -> Void = {}
    ) {
        self.model = FloatingPillModel(tokens: tokens)
        self.eventBus = eventBus
        self.modeManager = modeManager
        self.onOpenSettings = onOpenSettings

        let initialFrame = NSRect(
            x: 0,
            y: 0,
            width: tokens.geometry.floatingPill.widthDefaultPt,
            height: tokens.geometry.floatingPill.heightPt
        )
        super.init(
            contentRect: initialFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        self.isFloatingPanel = true
        self.level = .floating
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        self.isOpaque = false
        self.backgroundColor = .clear
        self.hasShadow = false
        self.isMovableByWindowBackground = true

        model.availableModes = modeManager.allModes()
        if let active = modeManager.activeMode() {
            applyMode(active)
        }

        let rootView = FloatingPillView(
            model: model,
            onSelectMode: { [weak modeManager] modeId in
                _ = try? modeManager?.activateMode(id: modeId)
            },
            onSubmitCommand: { [weak self] text in
                self?.resignKeyFocus()
                self?.eventBus.publish(.inlineTextSubmitted(text))
            },
            onCancelInput: { [weak self] in
                self?.resignKeyFocus()
            },
            onOpenSettings: onOpenSettings
        )
        self.contentView = NSHostingView(rootView: rootView)

        positionForCurrentScreen()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(windowDidMoveNotification),
            name: NSWindow.didMoveNotification,
            object: self
        )

        subscribeToEvents()
    }

    deinit {
        eventTask?.cancel()
        NotificationCenter.default.removeObserver(self)
    }

    public override var canBecomeKey: Bool {
        model.isInputFocused
    }

    public override var canBecomeMain: Bool {
        false
    }

    public func toggleVisibility() {
        if isVisible {
            resignKeyFocus()
            orderOut(nil)
        } else {
            positionForCurrentScreen()
            orderFrontRegardless()
        }
    }

    public func focusHybridInput() {
        if !isVisible {
            positionForCurrentScreen()
            orderFrontRegardless()
        }
        if model.isCompact {
            model.isCompact = false
            resizeToCurrentStyle()
        }
        model.isInputFocused = true
        makeKey()
    }

    public func resignKeyFocus() {
        model.isInputFocused = false
        makeFirstResponder(nil)
        resignKey()
    }

    public func setScreenshareVisible(_ visible: Bool) {
        sharingType = visible ? .readOnly : .none
    }

    private func subscribeToEvents() {
        let stream = eventBus.subscribe()
        eventTask = Task { @MainActor [weak self] in
            for await event in stream {
                guard let self else { break }
                switch event {
                case .modeChanged(let mode):
                    self.applyMode(mode)
                case .modesReloaded(let modes):
                    self.model.availableModes = modes
                case .hudStatusChanged(let status):
                    self.model.status = status
                case .audioLevelUpdated(let level):
                    self.model.audioLevel = level
                case .screenshareVisibilityChanged(let visible):
                    self.setScreenshareVisible(visible)
                case .togglePillRequested:
                    self.toggleVisibility()
                case .toggleInputFocusRequested:
                    self.focusHybridInput()
                default:
                    break
                }
            }
        }
    }

    private func applyMode(_ mode: ModeManifest) {
        model.activeMode = mode
        model.isCompact = (mode.hud.pillStyle == "compact_status" || mode.hud.pillStyle == "minimal_stealth")
        setScreenshareVisible(mode.hud.visibleInScreenshare)
        resizeToCurrentStyle()
    }

    private func resizeToCurrentStyle() {
        let width = model.isCompact
            ? model.tokens.geometry.floatingPill.widthCompactPt
            : model.tokens.geometry.floatingPill.widthDefaultPt
        let height = model.tokens.geometry.floatingPill.heightPt
        var nextFrame = frame
        let centerX = nextFrame.midX
        nextFrame.size = NSSize(width: width, height: height)
        nextFrame.origin.x = centerX - width / 2.0
        isRestoringPosition = true
        setFrame(nextFrame, display: true)
        isRestoringPosition = false
    }

    private func positionForCurrentScreen() {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        let key = positionDefaultsKey(for: screen)
        isRestoringPosition = true
        defer { isRestoringPosition = false }

        if let saved = UserDefaults.standard.string(forKey: key) {
            let point = NSPointFromString(saved)
            let width = model.isCompact
                ? model.tokens.geometry.floatingPill.widthCompactPt
                : model.tokens.geometry.floatingPill.widthDefaultPt
            let height = model.tokens.geometry.floatingPill.heightPt
            let candidate = NSRect(origin: point, size: NSSize(width: width, height: height))
            if screen.visibleFrame.intersects(candidate) {
                setFrame(candidate, display: true)
                return
            }
        }

        let width = model.isCompact
            ? model.tokens.geometry.floatingPill.widthCompactPt
            : model.tokens.geometry.floatingPill.widthDefaultPt
        let height = model.tokens.geometry.floatingPill.heightPt
        let x = screen.visibleFrame.midX - width / 2.0
        let y = screen.visibleFrame.maxY - model.tokens.geometry.floatingPill.topScreenOffsetPt - height
        setFrame(NSRect(x: x, y: y, width: width, height: height), display: true)
    }

    @objc private func windowDidMoveNotification() {
        guard !isRestoringPosition, let screen = self.screen ?? NSScreen.main else { return }
        let key = positionDefaultsKey(for: screen)
        UserDefaults.standard.set(NSStringFromPoint(frame.origin), forKey: key)
    }

    private func positionDefaultsKey(for screen: NSScreen) -> String {
        let number = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.intValue ?? 0
        return "wingsuit.pillOrigin.display.\(number)"
    }
}
