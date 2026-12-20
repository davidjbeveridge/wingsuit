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
    @Published public var partialTranscript: String = ""
    @Published public var isInputFocused: Bool = false
    @Published public var isCompact: Bool = false
    @Published public var isListening: Bool = true
    @Published public var isLiveDuplexActive: Bool = false
    @Published public var voiceActivationMode: VoiceActivationMode = .alwaysOn
    @Published public var isPushToTalkActive: Bool = false
    @Published public var isUserOverrideActive: Bool = false
    @Published public var delimiterPhase: DelimiterPhase = .idle
    @Published public var isSystemAudioSuppressed: Bool = false
    @Published public var predictivePreview: String? = nil
    @Published public var feedbackMode: FeedbackMode = .silentHUD
    @Published public var dockPosition: PillDockPosition? = .topCenter
    @Published public var autoOrientation: PillOrientation = .horizontal
    @Published public var orientationOverride: PillOrientation? = nil
    public let tokens: DesignTokens

    public var isVerticalRail: Bool {
        !isInputFocused && ((orientationOverride ?? autoOrientation) == .vertical)
    }

    public init(tokens: DesignTokens = .load()) {
        self.tokens = tokens
    }
}

private final class ClickableCommandTextField: NSTextField {
    var onClicked: (() -> Void)?

    override func mouseDown(with event: NSEvent) {
        onClicked?()
        super.mouseDown(with: event)
    }
}

private struct HybridCommandTextField: NSViewRepresentable {
    @Binding var text: String
    @Binding var isFocused: Bool
    let placeholder: String
    let onFocusRequested: () -> Void
    let onSubmit: (String) -> Void
    let onCancel: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NSTextField {
        let field = ClickableCommandTextField()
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
        field.onClicked = onFocusRequested
        return field
    }

    func updateNSView(_ nsView: NSTextField, context: Context) {
        if nsView.stringValue != text {
            nsView.stringValue = text
        }
        if nsView.placeholderAttributedString?.string != placeholder {
            nsView.placeholderAttributedString = NSAttributedString(
                string: placeholder,
                attributes: [
                    .foregroundColor: NSColor(srgbRed: 148 / 255, green: 163 / 255, blue: 184 / 255, alpha: 0.85),
                    .font: NSFont.systemFont(ofSize: 13, weight: .regular)
                ]
            )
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
    public let onRequestInputFocus: () -> Void
    public let onToggleListening: () -> Void
    public let onToggleLiveDuplex: () -> Void
    public let onCycleFeedbackMode: () -> Void
    public let onToggleOrientation: () -> Void
    public let onResumeOverride: () -> Void
    public let onOpenSettings: () -> Void

    public var body: some View {
        let tokens = model.tokens
        let targetSize = PillPositionEngine.size(
            for: model.dockPosition,
            isCompact: model.isCompact,
            isInputFocused: model.isInputFocused,
            orientationOverride: model.orientationOverride,
            autoOrientation: model.autoOrientation,
            tokens: tokens
        )
        let cornerRadius = model.isVerticalRail ? 24.0 : tokens.geometry.floatingPill.cornerRadiusPt

        let modeColorHex = model.activeMode?.accentColor ?? tokens.colors.accent.pilotCyan
        let modeAccent = Color(wingsuitRGBA: modeColorHex, fallback: .cyan)
        let indicator = tokens.indicator(for: model.status)
        let statusColor: Color = {
            if model.isUserOverrideActive {
                return Color(wingsuitRGBA: tokens.colors.accent.yieldAmber, fallback: .orange)
            } else if model.delimiterPhase == .recordingCommand {
                return Color(wingsuitRGBA: tokens.colors.accent.pilotCyan, fallback: .cyan)
            } else {
                return Color(wingsuitRGBA: indicator.dotColor, fallback: .gray)
            }
        }()
        let statusLabel: String = {
            if model.isUserOverrideActive {
                return "OVERRIDE"
            } else if model.isPushToTalkActive {
                return "TALKING"
            } else if model.delimiterPhase == .recordingCommand {
                return "RECORDING"
            } else if model.voiceActivationMode == .pushToTalk && model.status == .idle {
                return "PTT"
            } else {
                return indicator.label
            }
        }()

        Group {
            if model.isVerticalRail {
                verticalRailContent(tokens: tokens, modeAccent: modeAccent, statusColor: statusColor, statusLabel: statusLabel)
            } else {
                horizontalPillContent(tokens: tokens, modeAccent: modeAccent, statusColor: statusColor, statusLabel: statusLabel)
            }
        }
        .frame(width: targetSize.width, height: targetSize.height)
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

    @ViewBuilder
    private func horizontalPillContent(
        tokens: DesignTokens,
        modeAccent: Color,
        statusColor: Color,
        statusLabel: String
    ) -> some View {
        HStack(spacing: 8) {
            DragGripHandle(vertical: false)

            // Mic Listening Toggle Button + Waveform + Speaker-Bleed Shield indicator
            Button(action: onToggleListening) {
                HStack(spacing: 4) {
                    Image(systemName: model.isSystemAudioSuppressed ? "speaker.slash.fill" : (model.isListening ? "mic.fill" : "mic.slash.fill"))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(
                            model.isSystemAudioSuppressed
                                ? Color(wingsuitRGBA: tokens.colors.accent.yieldAmber, fallback: .orange)
                                : (model.isListening ? modeAccent : Color(wingsuitRGBA: tokens.colors.text.muted, fallback: .gray))
                        )
                    AudioWaveformBars(level: (model.isListening && !model.isSystemAudioSuppressed) ? model.audioLevel : 0, accent: model.isListening ? modeAccent : .gray)
                        .frame(width: 22, height: 16)
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
                .background(
                    (model.isSystemAudioSuppressed ? Color.orange : (model.isListening ? modeAccent : Color.gray)).opacity(0.12),
                    in: Capsule()
                )
            }
            .buttonStyle(.plain)
            .help(model.isSystemAudioSuppressed ? "Mic Shielded (Computer Audio Playing)" : (model.isListening ? "Listening ON — Click to Mute (⌘⇧L)" : "Listening OFF — Click to Unmute (⌘⇧L)"))

            // Mode Switcher Menu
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
                    Text((model.activeMode?.id ?? "AUTO").uppercased())
                        .font(.system(size: tokens.typography.modeBadge.sizePt, weight: .semibold, design: .rounded))
                        .tracking(tokens.typography.modeBadge.tracking ?? 0.4)
                }
                .foregroundStyle(modeAccent)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(modeAccent.opacity(0.14), in: Capsule())
                .overlay(Capsule().strokeBorder(modeAccent.opacity(0.35), lineWidth: 0.75))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()

            // Click-to-focus Inline Hybrid Input + Live Predictive Preview
            if !model.isCompact || model.isInputFocused {
                let placeholderText: String = {
                    if let preview = model.predictivePreview, !preview.isEmpty, !model.partialTranscript.isEmpty {
                        return "🎙 \(model.partialTranscript)  \(preview)"
                    } else if let preview = model.predictivePreview, !preview.isEmpty {
                        return preview
                    } else if !model.partialTranscript.isEmpty {
                        return "🎙 \(model.partialTranscript)"
                    } else {
                        return "Ask or command… (⌘D)"
                    }
                }()
                HybridCommandTextField(
                    text: $model.inputText,
                    isFocused: $model.isInputFocused,
                    placeholder: placeholderText,
                    onFocusRequested: onRequestInputFocus,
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
                .contentShape(Rectangle())
                .onTapGesture {
                    onRequestInputFocus()
                }
            } else {
                Spacer(minLength: 4)
            }

            // Live Full-Duplex Toggle
            Button(action: onToggleLiveDuplex) {
                HStack(spacing: 4) {
                    Circle()
                        .fill(model.isLiveDuplexActive ? Color(red: 0.02, green: 0.71, blue: 0.83) : Color.gray.opacity(0.6))
                        .frame(width: 6, height: 6)
                    Text("LIVE")
                        .font(.system(size: 10, weight: .bold, design: .rounded))
                        .tracking(0.4)
                        .foregroundStyle(
                            model.isLiveDuplexActive
                                ? Color(red: 0.02, green: 0.71, blue: 0.83)
                                : Color(wingsuitRGBA: tokens.colors.text.secondary, fallback: .gray)
                        )
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 4)
                .background(
                    (model.isLiveDuplexActive ? Color(red: 0.02, green: 0.71, blue: 0.83).opacity(0.18) : Color.white.opacity(0.06)),
                    in: Capsule()
                )
                .overlay(
                    Capsule().strokeBorder(
                        model.isLiveDuplexActive ? Color(red: 0.02, green: 0.71, blue: 0.83).opacity(0.55) : Color.clear,
                        lineWidth: 0.8
                    )
                )
                .fixedSize()
            }
            .buttonStyle(.plain)
            .help(model.isLiveDuplexActive ? "Full-Duplex Live ON — Click to Stop (⌘⇧D)" : "Full-Duplex Live OFF — Click to Start (⌘⇧D)")

            // Feedback / Talk-Back Mode Toggle
            Button(action: onToggleLiveDuplex) {
                Image(systemName: model.isLiveDuplexActive ? "waveform.circle.fill" : "waveform.circle")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(model.isLiveDuplexActive ? Color(red: 0.02, green: 0.71, blue: 0.83) : .gray)
                    .frame(width: 30, height: 30)
                    .background((model.isLiveDuplexActive ? Color(red: 0.02, green: 0.71, blue: 0.83) : Color.gray).opacity(0.15), in: Circle())
            }
            .buttonStyle(.plain)
            .help(model.isLiveDuplexActive ? "Full-Duplex Live ON (⌘⇧D)" : "Full-Duplex Live OFF (⌘⇧D)")

            Button(action: onCycleFeedbackMode) {
                Image(systemName: model.feedbackMode.symbolName)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(
                        model.feedbackMode == .silentHUD
                            ? Color(wingsuitRGBA: tokens.colors.text.secondary, fallback: .gray)
                            : modeAccent
                    )
                    .frame(width: 24, height: 24)
                    .background(
                        (model.feedbackMode == .silentHUD ? Color.white.opacity(0.06) : modeAccent.opacity(0.18)),
                        in: Circle()
                    )
            }
            .buttonStyle(.plain)
            .help("Feedback Mode: \(model.feedbackMode.displayName) — Click to cycle (⌘⇧V)")

            // Status Pill (clickable to resume when User Override is active)
            Button {
                if model.isUserOverrideActive {
                    onResumeOverride()
                }
            } label: {
                HStack(spacing: 5) {
                    Circle()
                        .fill(statusColor)
                        .frame(width: 6, height: 6)
                    Text(statusLabel)
                        .font(.system(size: 10, weight: .semibold, design: .rounded))
                        .tracking(0.3)
                        .foregroundStyle(statusColor)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(statusColor.opacity(0.15), in: Capsule())
                .overlay(Capsule().strokeBorder(statusColor.opacity(0.35), lineWidth: 0.75))
                .fixedSize()
            }
            .buttonStyle(.plain)
            .help(model.isUserOverrideActive ? "User Override Active — say 'your controls' or click to resume" : "HUD Status: \(statusLabel)")

            // Orientation Toggle (Horizontal <-> Vertical)
            Button(action: onToggleOrientation) {
                Image(systemName: "rectangle.portrait")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Color(wingsuitRGBA: tokens.colors.text.secondary, fallback: .gray))
                    .frame(width: 24, height: 24)
                    .background(Color.white.opacity(0.06), in: Circle())
            }
            .buttonStyle(.plain)
            .help("Switch to Vertical Layout")

            // Settings Gear
            Button(action: onOpenSettings) {
                Image(systemName: "gearshape.fill")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Color(wingsuitRGBA: tokens.colors.text.secondary, fallback: .gray))
                    .frame(width: 24, height: 24)
                    .background(Color.white.opacity(0.06), in: Circle())
            }
            .buttonStyle(.plain)
            .help("Open Wingsuit Settings (⌘,)")
        }
        .padding(.horizontal, 10)
    }

    @ViewBuilder
    private func verticalRailContent(
        tokens: DesignTokens,
        modeAccent: Color,
        statusColor: Color,
        statusLabel: String
    ) -> some View {
        VStack(spacing: 9) {
            DragGripHandle(vertical: true)

            Button(action: onToggleListening) {
                Image(systemName: model.isListening ? "mic.fill" : "mic.slash.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(model.isListening ? modeAccent : .gray)
                    .frame(width: 30, height: 30)
                    .background((model.isListening ? modeAccent : Color.gray).opacity(0.15), in: Circle())
            }
            .buttonStyle(.plain)
            .help(model.isListening ? "Listening ON (⌘⇧L)" : "Listening OFF (⌘⇧L)")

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
                Image(systemName: model.activeMode?.icon ?? "paperplane.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(modeAccent)
                    .frame(width: 30, height: 30)
                    .background(modeAccent.opacity(0.16), in: Circle())
                    .overlay(Circle().strokeBorder(modeAccent.opacity(0.38), lineWidth: 0.8))
            }
            .menuStyle(.borderlessButton)
            .help("Mode: \(model.activeMode?.name ?? "Auto")")

            Button(action: onRequestInputFocus) {
                Image(systemName: "keyboard")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Color(wingsuitRGBA: tokens.colors.text.primary, fallback: .white))
                    .frame(width: 30, height: 30)
                    .background(Color(wingsuitRGBA: tokens.colors.surface.inputFill, fallback: .white.opacity(0.08)), in: Circle())
            }
            .buttonStyle(.plain)
            .help("Type Command (⌘D)")

            Button(action: onToggleLiveDuplex) {
                Image(systemName: model.isLiveDuplexActive ? "waveform.circle.fill" : "waveform.circle")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(model.isLiveDuplexActive ? Color(red: 0.02, green: 0.71, blue: 0.83) : .gray)
                    .frame(width: 30, height: 30)
                    .background((model.isLiveDuplexActive ? Color(red: 0.02, green: 0.71, blue: 0.83) : Color.gray).opacity(0.15), in: Circle())
            }
            .buttonStyle(.plain)
            .help(model.isLiveDuplexActive ? "Full-Duplex Live ON (⌘⇧D)" : "Full-Duplex Live OFF (⌘⇧D)")

            Button(action: onCycleFeedbackMode) {
                Image(systemName: model.feedbackMode.symbolName)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(model.feedbackMode == .silentHUD ? .gray : modeAccent)
                    .frame(width: 30, height: 30)
                    .background(Color.white.opacity(0.06), in: Circle())
            }
            .buttonStyle(.plain)
            .help("Feedback: \(model.feedbackMode.displayName) (⌘⇧V)")

            Circle()
                .fill(statusColor)
                .frame(width: 8, height: 8)
                .shadow(color: statusColor.opacity(0.65), radius: 4)
                .help("Status: \(statusLabel)")

            Button(action: onToggleOrientation) {
                Image(systemName: "rectangle")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(Color(wingsuitRGBA: tokens.colors.text.secondary, fallback: .gray))
                    .frame(width: 28, height: 28)
                    .background(Color.white.opacity(0.06), in: Circle())
            }
            .buttonStyle(.plain)
            .help("Switch to Horizontal Layout")

            Spacer(minLength: 0)

            Button(action: onOpenSettings) {
                Image(systemName: "gearshape.fill")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Color(wingsuitRGBA: tokens.colors.text.secondary, fallback: .gray))
                    .frame(width: 28, height: 28)
                    .background(Color.white.opacity(0.06), in: Circle())
            }
            .buttonStyle(.plain)
            .help("Open Wingsuit Settings (⌘,)")
        }
        .padding(.vertical, 10)
    }
}

private struct DragGripHandle: View {
    let vertical: Bool

    var body: some View {
        Group {
            if vertical {
                VStack(spacing: 2.5) {
                    ForEach(0..<2, id: \.self) { _ in
                        HStack(spacing: 2.5) {
                            ForEach(0..<3, id: \.self) { _ in
                                Circle().fill(Color.white.opacity(0.32)).frame(width: 2.5, height: 2.5)
                            }
                        }
                    }
                }
            } else {
                HStack(spacing: 2.5) {
                    ForEach(0..<2, id: \.self) { _ in
                        VStack(spacing: 2.5) {
                            ForEach(0..<3, id: \.self) { _ in
                                Circle().fill(Color.white.opacity(0.32)).frame(width: 2.5, height: 2.5)
                            }
                        }
                    }
                }
            }
        }
        .padding(3)
        .help("Drag freely or two-finger swipe to fling to edge")
    }
}

private struct AudioWaveformBars: View {
    let level: Float
    let accent: Color

    private let weights: [CGFloat] = [0.45, 0.75, 1.0, 0.85, 0.65, 0.9, 0.5]

    var body: some View {
        HStack(spacing: 2) {
            ForEach(Array(weights.enumerated()), id: \.offset) { _, weight in
                let activeHeight = max(3, min(14, 3 + CGFloat(level) * 12 * weight))
                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(accent.opacity(level > 0.03 ? 0.95 : 0.45))
                    .frame(width: 2.0, height: activeHeight)
                    .animation(.easeOut(duration: 0.08), value: level)
            }
        }
    }
}

/// Non-activating glassmorphic floating pill panel supporting click-friendly freeform drag (5pt threshold),
/// two-finger swipe flinging to 8 perimeter dock slots (including vertical left/right rails),
/// `⌃Space` toggle, `⌘D` / click-to-focus inline input, listening toggle, and feedback mode cycle.
@MainActor
public final class FloatingPillPanel: NSPanel {
    public let model: FloatingPillModel
    private let eventBus: EventBus
    private let modeManager: ModeManager
    private let onToggleListening: @MainActor () -> Void
    private let onToggleLiveDuplex: @MainActor () -> Void
    private let onCycleFeedbackMode: @MainActor () -> Void
    private let onOpenSettings: @MainActor () -> Void
    private var eventTask: Task<Void, Never>?
    private var isRestoringPosition = false
    private var currentPlacement: PillPlacement = .docked(.topCenter)

    // Threshold-gated freeform drag state so normal SwiftUI button clicks always deliver cleanly
    private var pendingMouseDownScreen: NSPoint?
    private var pendingDragOrigin: NSPoint = .zero
    private var pendingStartedInTextField = false
    private var isDraggingPanel = false

    // Two-finger swipe gesture accumulator
    private var swipeDeltaX: CGFloat = 0
    private var swipeDeltaY: CGFloat = 0
    private var swipeDirectionInverted = false
    private var isTrackingSwipe = false

    public init(
        eventBus: EventBus,
        modeManager: ModeManager,
        tokens: DesignTokens = .load(),
        onToggleListening: @escaping @MainActor () -> Void = {},
        onToggleLiveDuplex: @escaping @MainActor () -> Void = {},
        onCycleFeedbackMode: @escaping @MainActor () -> Void = {},
        onOpenSettings: @escaping @MainActor () -> Void = {}
    ) {
        self.model = FloatingPillModel(tokens: tokens)
        self.eventBus = eventBus
        self.modeManager = modeManager
        self.onToggleListening = onToggleListening
        self.onToggleLiveDuplex = onToggleLiveDuplex
        self.onCycleFeedbackMode = onCycleFeedbackMode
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
        self.isMovableByWindowBackground = false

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
            onRequestInputFocus: { [weak self] in
                self?.focusHybridInput()
            },
            onToggleListening: onToggleListening,
            onToggleLiveDuplex: onToggleLiveDuplex,
            onCycleFeedbackMode: onCycleFeedbackMode,
            onToggleOrientation: { [weak self] in
                self?.toggleOrientation()
            },
            onResumeOverride: { [weak self] in
                self?.eventBus.publish(.resumeFromOverrideRequested)
            },
            onOpenSettings: onOpenSettings
        )
        self.contentView = NSHostingView(rootView: rootView)

        positionForCurrentScreen()
        subscribeToEvents()
    }

    deinit {
        eventTask?.cancel()
    }

    public override var canBecomeKey: Bool {
        model.isInputFocused
    }

    public override var canBecomeMain: Bool {
        false
    }

    public override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .scrollWheel:
            if handleSwipeScrollEvent(event) {
                return
            }

        case .leftMouseDown:
            pendingMouseDownScreen = NSEvent.mouseLocation
            pendingDragOrigin = frame.origin
            isDraggingPanel = false
            pendingStartedInTextField = isHitInsideTextInput(event)
            if pendingStartedInTextField {
                focusHybridInput()
            }
            super.sendEvent(event)
            return

        case .leftMouseDragged:
            if let downPoint = pendingMouseDownScreen, !pendingStartedInTextField {
                let nowLoc = NSEvent.mouseLocation
                let dx = nowLoc.x - downPoint.x
                let dy = nowLoc.y - downPoint.y
                if isDraggingPanel || hypot(dx, dy) >= 5.0 {
                    isDraggingPanel = true
                    let candidate = NSRect(
                        x: pendingDragOrigin.x + dx,
                        y: pendingDragOrigin.y + dy,
                        width: frame.width,
                        height: frame.height
                    )
                    let screen = self.screen ?? NSScreen.main ?? NSScreen.screens.first
                    let clamped = screen.map { PillPositionEngine.clampFrame(candidate, to: $0.visibleFrame) } ?? candidate
                    isRestoringPosition = true
                    setFrameOrigin(clamped.origin)
                    isRestoringPosition = false
                    if case .docked = currentPlacement {
                        model.dockPosition = nil
                        currentPlacement = .freeform(x: clamped.origin.x, y: clamped.origin.y)
                    } else {
                        currentPlacement = .freeform(x: clamped.origin.x, y: clamped.origin.y)
                    }
                    return
                }
            }

        case .leftMouseUp:
            let wasDragging = isDraggingPanel
            pendingMouseDownScreen = nil
            pendingStartedInTextField = false
            isDraggingPanel = false
            if wasDragging {
                if let screen = self.screen ?? NSScreen.main ?? NSScreen.screens.first {
                    let edgeOrientation = PillPositionEngine.autoOrientation(for: frame, in: screen.visibleFrame)
                    if edgeOrientation != model.autoOrientation || model.orientationOverride != nil {
                        model.autoOrientation = edgeOrientation
                        model.orientationOverride = nil
                        UserDefaults.standard.removeObject(forKey: orientationOverrideDefaultsKey(for: screen))
                        resizeForCurrentPlacement(animated: true)
                    }
                }
                currentPlacement = .freeform(x: frame.origin.x, y: frame.origin.y)
                savePlacement(currentPlacement)
                return
            }

        default:
            break
        }
        super.sendEvent(event)
    }

    private func isHitInsideTextInput(_ event: NSEvent) -> Bool {
        guard let contentView else { return false }
        var cursor = contentView.hitTest(event.locationInWindow)
        while let view = cursor {
            if view is NSTextView || view is NSTextField {
                return true
            }
            if view === contentView { break }
            cursor = view.superview
        }
        return false
    }

    private func handleSwipeScrollEvent(_ event: NSEvent) -> Bool {
        guard event.hasPreciseScrollingDeltas else { return false }
        if event.momentumPhase != [] {
            return true
        }

        switch event.phase {
        case .began:
            isTrackingSwipe = true
            swipeDeltaX = event.scrollingDeltaX
            swipeDeltaY = event.scrollingDeltaY
            swipeDirectionInverted = event.isDirectionInvertedFromDevice
            return true
        case .changed:
            if !isTrackingSwipe {
                isTrackingSwipe = true
                swipeDeltaX = 0
                swipeDeltaY = 0
            }
            swipeDeltaX += event.scrollingDeltaX
            swipeDeltaY += event.scrollingDeltaY
            swipeDirectionInverted = event.isDirectionInvertedFromDevice
            return true
        case .ended, .cancelled:
            guard isTrackingSwipe else { return false }
            isTrackingSwipe = false
            let vec = PillPositionEngine.screenSpaceVector(
                scrollingDeltaX: swipeDeltaX,
                scrollingDeltaY: swipeDeltaY,
                isDirectionInvertedFromDevice: swipeDirectionInverted
            )
            swipeDeltaX = 0
            swipeDeltaY = 0
            if event.phase == .ended,
               let target = PillPositionEngine.nextPosition(from: model.dockPosition, swipeVector: vec) {
                dock(to: target, animated: true)
            }
            return true
        default:
            return false
        }
    }

    public func dock(to position: PillDockPosition, animated: Bool = true) {
        model.dockPosition = position
        model.orientationOverride = nil
        if let screen = self.screen ?? NSScreen.main ?? NSScreen.screens.first {
            UserDefaults.standard.removeObject(forKey: orientationOverrideDefaultsKey(for: screen))
            let prelimSize = PillPositionEngine.size(
                for: position,
                isCompact: model.isCompact,
                isInputFocused: false,
                tokens: model.tokens
            )
            let prelimFrame = PillPositionEngine.frame(
                for: position,
                in: screen.visibleFrame,
                size: prelimSize,
                edgeMargin: model.tokens.geometry.floatingPill.topScreenOffsetPt
            )
            let edgeOrientation = PillPositionEngine.autoOrientation(for: prelimFrame, in: screen.visibleFrame)
            model.autoOrientation = (position.isVertical || edgeOrientation == .vertical) ? .vertical : .horizontal
        } else {
            model.autoOrientation = position.isVertical ? .vertical : .horizontal
        }
        currentPlacement = .docked(position)
        resizeForCurrentPlacement(animated: animated)
        savePlacement(currentPlacement)
        WingsuitLog.ui.debug("Docked pill to \(position.rawValue, privacy: .public)")
    }

    public func toggleOrientation() {
        let next: PillOrientation = model.isVerticalRail ? .horizontal : .vertical
        model.orientationOverride = next
        if let screen = self.screen ?? NSScreen.main ?? NSScreen.screens.first {
            UserDefaults.standard.set(next.rawValue, forKey: orientationOverrideDefaultsKey(for: screen))
        }
        resizeForCurrentPlacement(animated: true)
        if case .freeform = currentPlacement {
            currentPlacement = .freeform(x: frame.origin.x, y: frame.origin.y)
            savePlacement(currentPlacement)
        }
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
        if !model.isInputFocused {
            model.isInputFocused = true
            resizeForCurrentPlacement(animated: true)
        }
        makeKey()
    }

    public func resignKeyFocus() {
        guard model.isInputFocused else { return }
        model.isInputFocused = false
        makeFirstResponder(nil)
        resignKey()
        resizeForCurrentPlacement(animated: true)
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
                case .transcriptPartial(let partial, _):
                    self.model.partialTranscript = partial
                case .predictivePreviewChanged(let preview):
                    self.model.predictivePreview = preview
                case .systemAudioSuppressionChanged(let suppressed):
                    self.model.isSystemAudioSuppressed = suppressed
                case .transcriptCommitted, .hardAbortTriggered, .hudClear:
                    self.model.partialTranscript = ""
                    self.model.predictivePreview = nil
                case .listeningToggled(let listening):
                    self.model.isListening = listening
                case .liveDuplexToggled(let active):
                    self.model.isLiveDuplexActive = active
                case .pushToTalkStateChanged(let pressed):
                    self.model.isPushToTalkActive = pressed
                case .voiceActivationModeChanged(let mode):
                    self.model.voiceActivationMode = mode
                case .userOverrideChanged(let active):
                    self.model.isUserOverrideActive = active
                case .delimiterStateChanged(let phase):
                    self.model.delimiterPhase = phase
                case .feedbackModeChanged(let fbMode):
                    self.model.feedbackMode = fbMode
                case .screenshareVisibilityChanged(let visible):
                    self.setScreenshareVisible(visible)
                case .togglePillRequested:
                    self.toggleVisibility()
                case .toggleInputFocusRequested:
                    self.focusHybridInput()
                case .dockPill(let position):
                    self.dock(to: position, animated: true)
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
        resizeForCurrentPlacement(animated: false)
    }

    private func resizeForCurrentPlacement(animated: Bool) {
        guard let screen = self.screen ?? NSScreen.main ?? NSScreen.screens.first else { return }
        let targetSize = PillPositionEngine.size(
            for: model.dockPosition,
            isCompact: model.isCompact,
            isInputFocused: model.isInputFocused,
            orientationOverride: model.orientationOverride,
            autoOrientation: model.autoOrientation,
            tokens: model.tokens
        )

        let nextFrame: NSRect
        if let dock = model.dockPosition {
            let margin = model.tokens.geometry.floatingPill.topScreenOffsetPt
            nextFrame = PillPositionEngine.frame(for: dock, in: screen.visibleFrame, size: targetSize, edgeMargin: margin)
        } else {
            nextFrame = PillPositionEngine.anchoredFrame(
                from: frame,
                newSize: targetSize,
                in: screen.visibleFrame,
                margin: model.tokens.geometry.floatingPill.topScreenOffsetPt
            )
            currentPlacement = .freeform(x: nextFrame.origin.x, y: nextFrame.origin.y)
        }

        isRestoringPosition = true
        if animated {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.22
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                self.animator().setFrame(nextFrame, display: true)
            } completionHandler: { [weak self] in
                Task { @MainActor in
                    self?.isRestoringPosition = false
                }
            }
        } else {
            setFrame(nextFrame, display: true)
            isRestoringPosition = false
        }
    }

    private func positionForCurrentScreen() {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        isRestoringPosition = true
        defer { isRestoringPosition = false }

        if let rawOverride = UserDefaults.standard.string(forKey: orientationOverrideDefaultsKey(for: screen)),
           let overrideOrientation = PillOrientation(rawValue: rawOverride) {
            model.orientationOverride = overrideOrientation
        } else {
            model.orientationOverride = nil
        }

        if let data = UserDefaults.standard.data(forKey: placementDefaultsKey(for: screen)),
           let saved = try? JSONDecoder().decode(PillPlacement.self, from: data) {
            currentPlacement = saved
            switch saved {
            case .docked(let dock):
                model.dockPosition = dock
                model.autoOrientation = dock.isVertical ? .vertical : .horizontal
                let targetSize = PillPositionEngine.size(
                    for: dock,
                    isCompact: model.isCompact,
                    isInputFocused: model.isInputFocused,
                    orientationOverride: model.orientationOverride,
                    autoOrientation: model.autoOrientation,
                    tokens: model.tokens
                )
                let rect = PillPositionEngine.frame(
                    for: dock,
                    in: screen.visibleFrame,
                    size: targetSize,
                    edgeMargin: model.tokens.geometry.floatingPill.topScreenOffsetPt
                )
                setFrame(rect, display: true)
                return
            case .freeform(let x, let y):
                model.dockPosition = nil
                let probe = CGRect(x: x, y: y, width: 48, height: 48)
                model.autoOrientation = PillPositionEngine.autoOrientation(for: probe, in: screen.visibleFrame)
                let targetSize = PillPositionEngine.size(
                    for: nil,
                    isCompact: model.isCompact,
                    isInputFocused: model.isInputFocused,
                    orientationOverride: model.orientationOverride,
                    autoOrientation: model.autoOrientation,
                    tokens: model.tokens
                )
                let candidate = NSRect(x: x, y: y, width: targetSize.width, height: targetSize.height)
                if screen.visibleFrame.intersects(candidate) {
                    setFrame(PillPositionEngine.clampFrame(candidate, to: screen.visibleFrame), display: true)
                    return
                }
            }
        }

        currentPlacement = .docked(.topCenter)
        model.dockPosition = .topCenter
        model.autoOrientation = .horizontal
        let targetSize = PillPositionEngine.size(
            for: .topCenter,
            isCompact: model.isCompact,
            isInputFocused: model.isInputFocused,
            orientationOverride: model.orientationOverride,
            autoOrientation: model.autoOrientation,
            tokens: model.tokens
        )
        let defaultRect = PillPositionEngine.frame(
            for: .topCenter,
            in: screen.visibleFrame,
            size: targetSize,
            edgeMargin: model.tokens.geometry.floatingPill.topScreenOffsetPt
        )
        setFrame(defaultRect, display: true)
    }

    private func savePlacement(_ placement: PillPlacement) {
        guard let screen = self.screen ?? NSScreen.main ?? NSScreen.screens.first else { return }
        if let data = try? JSONEncoder().encode(placement) {
            UserDefaults.standard.set(data, forKey: placementDefaultsKey(for: screen))
        }
    }

    private func placementDefaultsKey(for screen: NSScreen) -> String {
        let number = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.intValue ?? 0
        return "wingsuit.pillPlacement.display.\(number)"
    }

    private func orientationOverrideDefaultsKey(for screen: NSScreen) -> String {
        let number = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.intValue ?? 0
        return "wingsuit.pillOrientation.display.\(number)"
    }
}
