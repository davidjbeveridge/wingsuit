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
    @Published public var dockPosition: PillDockPosition? = .topCenter
    public let tokens: DesignTokens

    public var isVerticalRail: Bool {
        (dockPosition?.isVertical ?? false) && !isInputFocused
    }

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
    public let onRequestInputFocus: () -> Void
    public let onOpenSettings: () -> Void

    public var body: some View {
        let tokens = model.tokens
        let targetSize = PillPositionEngine.size(
            for: model.dockPosition,
            isCompact: model.isCompact,
            isInputFocused: model.isInputFocused,
            tokens: tokens
        )
        let cornerRadius = model.isVerticalRail ? 24.0 : tokens.geometry.floatingPill.cornerRadiusPt

        let modeColorHex = model.activeMode?.accentColor ?? tokens.colors.accent.pilotCyan
        let modeAccent = Color(wingsuitRGBA: modeColorHex, fallback: .cyan)
        let indicator = tokens.indicator(for: model.status)
        let statusColor = Color(wingsuitRGBA: indicator.dotColor, fallback: .gray)

        Group {
            if model.isVerticalRail {
                verticalRailContent(tokens: tokens, modeAccent: modeAccent, statusColor: statusColor, statusLabel: indicator.label)
            } else {
                horizontalPillContent(tokens: tokens, modeAccent: modeAccent, statusColor: statusColor, statusLabel: indicator.label)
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
        HStack(spacing: 9) {
            DragGripHandle(vertical: false)

            AudioWaveformBars(level: model.audioLevel, accent: modeAccent)
                .frame(width: 26, height: 18)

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

            if !model.isCompact || model.isInputFocused {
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

            HStack(spacing: 5) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 6, height: 6)
                Text(statusLabel)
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
        .padding(.horizontal, 11)
    }

    @ViewBuilder
    private func verticalRailContent(
        tokens: DesignTokens,
        modeAccent: Color,
        statusColor: Color,
        statusLabel: String
    ) -> some View {
        VStack(spacing: 11) {
            DragGripHandle(vertical: true)

            AudioWaveformBars(level: model.audioLevel, accent: modeAccent)
                .frame(width: 26, height: 18)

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
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(modeAccent)
                    .frame(width: 32, height: 32)
                    .background(modeAccent.opacity(0.16), in: Circle())
                    .overlay(Circle().strokeBorder(modeAccent.opacity(0.38), lineWidth: 0.8))
            }
            .menuStyle(.borderlessButton)
            .help("Mode: \(model.activeMode?.name ?? "Pilot")")

            Button(action: onRequestInputFocus) {
                Image(systemName: "keyboard")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Color(wingsuitRGBA: tokens.colors.text.primary, fallback: .white))
                    .frame(width: 32, height: 32)
                    .background(Color(wingsuitRGBA: tokens.colors.surface.inputFill, fallback: .white.opacity(0.08)), in: Circle())
            }
            .buttonStyle(.plain)
            .help("Type Command (⌘D)")

            Circle()
                .fill(statusColor)
                .frame(width: 10, height: 10)
                .shadow(color: statusColor.opacity(0.65), radius: 5)
                .padding(6)
                .background(statusColor.opacity(0.14), in: Circle())
                .help("Status: \(statusLabel)")

            Spacer(minLength: 0)

            Button(action: onOpenSettings) {
                Image(systemName: "gearshape.fill")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Color(wingsuitRGBA: tokens.colors.text.secondary, fallback: .gray))
                    .frame(width: 30, height: 30)
                    .background(Color.white.opacity(0.06), in: Circle())
            }
            .buttonStyle(.plain)
            .help("Open Wingsuit Settings")
        }
        .padding(.vertical, 12)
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
                let activeHeight = max(3, min(16, 3 + CGFloat(level) * 14 * weight))
                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(accent.opacity(level > 0.03 ? 0.95 : 0.45))
                    .frame(width: 2.2, height: activeHeight)
                    .animation(.easeOut(duration: 0.08), value: level)
            }
        }
    }
}

/// Non-activating glassmorphic floating pill panel supporting freeform drag,
/// two-finger swipe flinging to 8 perimeter dock slots (including vertical left/right rails),
/// `⌃Space` toggle, and `⌘D` inline hybrid input.
@MainActor
public final class FloatingPillPanel: NSPanel {
    public let model: FloatingPillModel
    private let eventBus: EventBus
    private let modeManager: ModeManager
    private let onOpenSettings: @MainActor () -> Void
    private var eventTask: Task<Void, Never>?
    private var isRestoringPosition = false
    private var currentPlacement: PillPlacement = .docked(.topCenter)

    // Drag tracking state (freeform drag without activating the panel)
    private var isDraggingPanel = false
    private var dragInitialMouseScreen: NSPoint = .zero
    private var dragInitialOrigin: NSPoint = .zero

    // Two-finger swipe gesture accumulator
    private var swipeDeltaX: CGFloat = 0
    private var swipeDeltaY: CGFloat = 0
    private var swipeDirectionInverted = false
    private var isTrackingSwipe = false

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
            if shouldBeginFreeformDrag(for: event) {
                isDraggingPanel = true
                dragInitialMouseScreen = NSEvent.mouseLocation
                dragInitialOrigin = frame.origin
                return
            }
        case .leftMouseDragged:
            if isDraggingPanel {
                let nowLoc = NSEvent.mouseLocation
                let dx = nowLoc.x - dragInitialMouseScreen.x
                let dy = nowLoc.y - dragInitialMouseScreen.y
                let candidate = NSRect(
                    x: dragInitialOrigin.x + dx,
                    y: dragInitialOrigin.y + dy,
                    width: frame.width,
                    height: frame.height
                )
                let screen = self.screen ?? NSScreen.main ?? NSScreen.screens.first
                let clamped = screen.map { PillPositionEngine.clampFrame(candidate, to: $0.visibleFrame) } ?? candidate
                isRestoringPosition = true
                setFrameOrigin(clamped.origin)
                isRestoringPosition = false
                if hypot(dx, dy) > 4 {
                    if case .docked = currentPlacement {
                        model.dockPosition = nil
                        currentPlacement = .freeform(x: clamped.origin.x, y: clamped.origin.y)
                        resizeForCurrentPlacement(animated: false)
                    } else {
                        currentPlacement = .freeform(x: clamped.origin.x, y: clamped.origin.y)
                    }
                }
                return
            }
        case .leftMouseUp:
            if isDraggingPanel {
                isDraggingPanel = false
                savePlacement(currentPlacement)
                return
            }
        default:
            break
        }
        super.sendEvent(event)
    }

    private func shouldBeginFreeformDrag(for event: NSEvent) -> Bool {
        guard let contentView else { return false }
        let hit = contentView.hitTest(event.locationInWindow)
        // Do not hijack clicks targeting text fields/editors or interactive AppKit controls.
        var cursor: NSView? = hit
        while let view = cursor {
            if view is NSTextView || view is NSTextField || view is NSButton {
                return false
            }
            if view === contentView {
                break
            }
            cursor = view.superview
        }
        return true
    }

    private func handleSwipeScrollEvent(_ event: NSEvent) -> Bool {
        guard event.hasPreciseScrollingDeltas else { return false }
        // Ignore post-release inertia momentum events so one swipe triggers one clean dock jump.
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
        currentPlacement = .docked(position)
        resizeForCurrentPlacement(animated: animated)
        savePlacement(currentPlacement)
        WingsuitLog.ui.debug("Docked pill to \(position.rawValue, privacy: .public)")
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
        model.isInputFocused = true
        resizeForCurrentPlacement(animated: true)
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
            tokens: model.tokens
        )

        let nextFrame: NSRect
        if let dock = model.dockPosition {
            let margin = model.tokens.geometry.floatingPill.topScreenOffsetPt
            nextFrame = PillPositionEngine.frame(for: dock, in: screen.visibleFrame, size: targetSize, edgeMargin: margin)
        } else {
            let centerX = frame.midX
            let centerY = frame.midY
            let raw = NSRect(
                x: centerX - targetSize.width / 2.0,
                y: centerY - targetSize.height / 2.0,
                width: targetSize.width,
                height: targetSize.height
            )
            nextFrame = PillPositionEngine.clampFrame(raw, to: screen.visibleFrame)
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

        if let data = UserDefaults.standard.data(forKey: placementDefaultsKey(for: screen)),
           let saved = try? JSONDecoder().decode(PillPlacement.self, from: data) {
            currentPlacement = saved
            switch saved {
            case .docked(let dock):
                model.dockPosition = dock
                let targetSize = PillPositionEngine.size(
                    for: dock,
                    isCompact: model.isCompact,
                    isInputFocused: model.isInputFocused,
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
                let targetSize = PillPositionEngine.size(
                    for: nil,
                    isCompact: model.isCompact,
                    isInputFocused: model.isInputFocused,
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
        let targetSize = PillPositionEngine.size(
            for: .topCenter,
            isCompact: model.isCompact,
            isInputFocused: model.isInputFocused,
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
}
