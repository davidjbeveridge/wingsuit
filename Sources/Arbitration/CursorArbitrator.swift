import Carbon.HIToolbox
@preconcurrency import CoreFoundation
import CoreGraphics
@preconcurrency import Dispatch
import Foundation
import os
import WingsuitCore

public enum HIDEventKind: Sendable, Equatable {
    case mouseMoved
    case leftMouseDown
    case rightMouseDown
    case scrollWheel
    case keyDown
    case escapeKeyDown
}

public enum ArbitrationDecision: Sendable, Equatable {
    case ignoreSynthetic
    case yieldToHuman
    case hardAbort
    case none
}

private func wingsuitHIDTapCallback(
    proxy: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent,
    userInfo: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let userInfo else { return Unmanaged.passUnretained(event) }
    let arbitrator = Unmanaged<CursorArbitrator>.fromOpaque(userInfo).takeUnretainedValue()
    arbitrator.processTapEvent(type: type, event: event)
    return Unmanaged.passUnretained(event)
}

/// Passive `CGEvent` HID listener that yields immediately to untagged human input,
/// deduplicates high-frequency yield events, enforces `1500ms` idle resume debouncing,
/// and triggers hard abort on `double_esc`.
public final class CursorArbitrator: @unchecked Sendable {
    public static let syntheticEventTag: Int64 = WingsuitConfig.syntheticEventTag

    private struct State: @unchecked Sendable {
        var controlOwner: ControlOwner = .idle
        var config: SharedCursorConfig = SharedCursorConfig()
        var lastHumanInputAt: Date?
        var lastEscapePressedAt: Date?
        var isAborted: Bool = false
        var activeMotionToken: UInt64 = 0
        var resumeWorkItem: DispatchWorkItem?
        var eventTap: CFMachPort?
        var runLoopSource: CFRunLoopSource?
        var voiceActivationMode: VoiceActivationMode = .alwaysOn
        var pushToTalkKey: PushToTalkKeyChoice = .rightOption
        var isPTTPressed: Bool = false
    }

    private let eventBus: EventBus
    private let stateStore: RuntimeStateStore
    private let lock = OSAllocatedUnfairLock(initialState: State())
    private let timerQueue = DispatchQueue(label: "com.wingsuit.arbitrator", qos: .userInteractive)

    public init(eventBus: EventBus, stateStore: RuntimeStateStore) {
        self.eventBus = eventBus
        self.stateStore = stateStore
    }

    deinit {
        stopTap()
    }

    public func configure(sharedCursor: SharedCursorConfig) {
        lock.withLock { state in
            state.config = sharedCursor
        }
    }

    public func configurePushToTalk(mode: VoiceActivationMode, key: PushToTalkKeyChoice) {
        let shouldRelease = lock.withLock { state -> Bool in
            state.voiceActivationMode = mode
            state.pushToTalkKey = key
            if mode != .pushToTalk && state.isPTTPressed {
                state.isPTTPressed = false
                return true
            }
            return false
        }
        if shouldRelease {
            publish(async: true) { $0.publish(.pushToTalkStateChanged(false)) }
        }
    }

    /// Evaluates whether the selected Push-to-Talk modifier is currently held from a HID `.flagsChanged` event.
    public static func isPushToTalkModifierActive(
        key: PushToTalkKeyChoice,
        keyCode: Int,
        flags: CGEventFlags,
        isCurrentlyPressed: Bool
    ) -> Bool {
        switch key {
        case .rightOption:
            // kVK_RightOption == 61 (0x3D)
            if keyCode == kVK_RightOption {
                return flags.contains(.maskAlternate)
            }
            return isCurrentlyPressed && flags.contains(.maskAlternate)
        case .rightCommand:
            // kVK_RightCommand == 54 (0x36)
            if keyCode == kVK_RightCommand {
                return flags.contains(.maskCommand)
            }
            return isCurrentlyPressed && flags.contains(.maskCommand)
        case .fnGlobe:
            return flags.contains(.maskSecondaryFn)
        case .controlOption:
            return flags.contains(.maskControl) && flags.contains(.maskAlternate)
        }
    }

    public func currentOwner() -> ControlOwner {
        lock.withLock { $0.controlOwner }
    }

    public func isAborted() -> Bool {
        lock.withLock { $0.isAborted }
    }

    public func isHumanTakeoverActive() -> Bool {
        lock.withLock { $0.controlOwner == .human || $0.isAborted }
    }

    public func clearAbortFlag() {
        lock.withLock { $0.isAborted = false }
    }

    /// Clears human HID takeover debounce when the user explicitly commits a text or voice command.
    public func clearHumanYieldForExplicitCommand() {
        let oldWork = lock.withLock { state -> WorkItemBox in
            let w = state.resumeWorkItem
            state.resumeWorkItem = nil
            state.isAborted = false
            state.lastHumanInputAt = nil
            if state.controlOwner == .human {
                state.controlOwner = .idle
            }
            return WorkItemBox(item: w)
        }
        oldWork.item?.cancel()
        stateStore.updateControlOwner(.idle)
        eventBus.publish(.controlOwnerChanged(.idle, reason: "explicit_command"))
    }

    private struct WorkItemBox: @unchecked Sendable {
        let item: DispatchWorkItem?
    }

    @discardableResult
    public func beginAgentControl() -> UInt64 {
        let token = lock.withLock { state -> UInt64 in
            state.isAborted = false
            state.controlOwner = .agent
            state.activeMotionToken &+= 1
            return state.activeMotionToken
        }
        stateStore.updateControlOwner(.agent)
        eventBus.publish(.controlOwnerChanged(.agent, reason: "agent_started"))
        WingsuitLog.arbitration.debug("Agent control began (token=\(token))")
        return token
    }

    public func endAgentControl() {
        let shouldReset = lock.withLock { state -> Bool in
            guard state.controlOwner == .agent else { return false }
            state.controlOwner = .idle
            return true
        }
        if shouldReset {
            stateStore.updateControlOwner(.idle)
            eventBus.publish(.controlOwnerChanged(.idle, reason: "agent_completed"))
        }
    }

    public func currentMotionToken() -> UInt64 {
        lock.withLock { $0.activeMotionToken }
    }

    /// Evaluates a raw HID event synchronously (pure logic suitable for direct unit testing).
    @discardableResult
    public func handleIncomingEvent(
        kind: HIDEventKind,
        userData: Int64,
        timestamp: Date = Date(),
        config overrideConfig: SharedCursorConfig? = nil,
        asyncPublish: Bool = false
    ) -> ArbitrationDecision {
        if userData == Self.syntheticEventTag {
            return .ignoreSynthetic
        }

        enum Transition: Sendable {
            case ignore
            case hardAbort
            case yield(debounceMs: Int, transitionedToHuman: Bool)
            case none
        }

        let transition = lock.withLock { state -> Transition in
            let cfg = overrideConfig ?? state.config

            if kind == .escapeKeyDown {
                if let prevEsc = state.lastEscapePressedAt,
                   timestamp.timeIntervalSince(prevEsc) * 1000.0 <= Double(WingsuitConfig.doubleEscWindowMs) {
                    state.lastEscapePressedAt = nil
                    state.isAborted = true
                    state.controlOwner = .idle
                    state.activeMotionToken &+= 1
                    state.resumeWorkItem?.cancel()
                    state.resumeWorkItem = nil
                    return .hardAbort
                } else {
                    state.lastEscapePressedAt = timestamp
                }
            }

            guard cfg.enabled else {
                return .none
            }

            let shouldYield: Bool
            switch kind {
            case .mouseMoved:
                shouldYield = cfg.yieldOnMouseMove
            case .leftMouseDown, .rightMouseDown, .scrollWheel:
                shouldYield = cfg.yieldOnMouseClick
            case .keyDown, .escapeKeyDown:
                shouldYield = cfg.yieldOnKeyDown
            }

            guard shouldYield else {
                return .none
            }

            let wasHuman = (state.controlOwner == .human)
            state.lastHumanInputAt = timestamp
            state.controlOwner = .human
            if !wasHuman {
                state.activeMotionToken &+= 1
            }
            return .yield(debounceMs: cfg.resumeIdleDebounceMs, transitionedToHuman: !wasHuman)
        }

        switch transition {
        case .ignore:
            return .ignoreSynthetic

        case .hardAbort:
            stateStore.updateControlOwner(.idle)
            stateStore.updateHUDStatus(.idle)
            publish(async: asyncPublish) { bus in
                bus.publish(.controlOwnerChanged(.idle, reason: "double_esc"))
                bus.publish(.hardAbortTriggered(reason: "double_esc"))
                bus.publish(.hudStatusChanged(.idle))
            }
            WingsuitLog.arbitration.notice("Hard abort triggered via double_esc")
            return .hardAbort

        case .yield(let debounceMs, let transitionedToHuman):
            if transitionedToHuman {
                stateStore.updateControlOwner(.human)
                stateStore.updateHUDStatus(.humanYield)
                publish(async: asyncPublish) { bus in
                    bus.publish(.controlOwnerChanged(.human, reason: "human_hid_input"))
                    bus.publish(.hudStatusChanged(.humanYield))
                }
                WingsuitLog.arbitration.debug("Yielded control to human input")
            }
            scheduleIdleResume(debounceMs: debounceMs)
            return .yieldToHuman

        case .none:
            return .none
        }
    }

    /// Evaluates whether enough idle time has elapsed to transition back from `.human` to `.agent`.
    @discardableResult
    public func evaluateIdleResume(now: Date = Date(), config overrideConfig: SharedCursorConfig? = nil) -> Bool {
        let resumed = lock.withLock { state -> Bool in
            let cfg = overrideConfig ?? state.config
            guard state.controlOwner == .human, let lastInput = state.lastHumanInputAt else {
                return false
            }
            let elapsedMs = now.timeIntervalSince(lastInput) * 1000.0
            guard elapsedMs >= Double(cfg.resumeIdleDebounceMs) else {
                return false
            }
            state.controlOwner = .agent
            return true
        }

        if resumed {
            stateStore.updateControlOwner(.agent)
            stateStore.updateHUDStatus(.idle)
            eventBus.publish(.controlOwnerChanged(.agent, reason: "idle_debounce_elapsed"))
            eventBus.publish(.hudStatusChanged(.idle))
            WingsuitLog.arbitration.debug("Idle debounce elapsed; resumed agent control")
        }
        return resumed
    }

    public func triggerHardAbort(reason: String) {
        lock.withLock { state in
            state.isAborted = true
            state.controlOwner = .idle
            state.activeMotionToken &+= 1
            state.resumeWorkItem?.cancel()
            state.resumeWorkItem = nil
        }
        stateStore.updateControlOwner(.idle)
        stateStore.updateHUDStatus(.idle)
        eventBus.publish(.controlOwnerChanged(.idle, reason: reason))
        eventBus.publish(.hardAbortTriggered(reason: reason))
        eventBus.publish(.hudStatusChanged(.idle))
        WingsuitLog.arbitration.notice("Hard abort triggered: \(reason, privacy: .public)")
    }

    /// Installs the passive `CGEvent` HID tap on the main run loop.
    @discardableResult
    public func startTap() -> Bool {
        let alreadyInstalled = lock.withLock { $0.eventTap != nil }
        if alreadyInstalled { return true }

        let mask: CGEventMask =
            (1 << CGEventType.mouseMoved.rawValue) |
            (1 << CGEventType.leftMouseDown.rawValue) |
            (1 << CGEventType.rightMouseDown.rawValue) |
            (1 << CGEventType.scrollWheel.rawValue) |
            (1 << CGEventType.keyDown.rawValue) |
            (1 << CGEventType.keyUp.rawValue) |
            (1 << CGEventType.flagsChanged.rawValue)

        let userInfo = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cghidEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: mask,
            callback: wingsuitHIDTapCallback,
            userInfo: userInfo
        ) else {
            WingsuitLog.arbitration.error("CGEvent.tapCreate returned nil (check Accessibility/Input Monitoring TCC)")
            return false
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)

        lock.withLock { state in
            state.eventTap = tap
            state.runLoopSource = source
        }
        WingsuitLog.arbitration.info("Passive HID CGEvent tap installed")
        return true
    }

    private struct TapResources: @unchecked Sendable {
        let tap: CFMachPort?
        let source: CFRunLoopSource?
        let workItem: DispatchWorkItem?
    }

    public func stopTap() {
        let resources = lock.withLock { state -> TapResources in
            let r = TapResources(tap: state.eventTap, source: state.runLoopSource, workItem: state.resumeWorkItem)
            state.eventTap = nil
            state.runLoopSource = nil
            state.resumeWorkItem = nil
            return r
        }
        resources.workItem?.cancel()
        if let tap = resources.tap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        if let source = resources.source {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
    }

    fileprivate func processTapEvent(type: CGEventType, event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = lock.withLock({ $0.eventTap }) {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            WingsuitLog.arbitration.error("CGEvent tap disabled (\(type.rawValue)); re-enabled")
            return
        }

        let userData = event.getIntegerValueField(.eventSourceUserData)
        if userData == Self.syntheticEventTag {
            return
        }

        if type == .flagsChanged {
            let keyCode = Int(event.getIntegerValueField(.keyboardEventKeycode))
            let flags = event.flags
            let transition: Bool? = lock.withLock { state in
                guard state.voiceActivationMode == .pushToTalk else { return nil }
                let next = Self.isPushToTalkModifierActive(
                    key: state.pushToTalkKey,
                    keyCode: keyCode,
                    flags: flags,
                    isCurrentlyPressed: state.isPTTPressed
                )
                guard next != state.isPTTPressed else { return nil }
                state.isPTTPressed = next
                return next
            }
            if let transition {
                publish(async: true) { $0.publish(.pushToTalkStateChanged(transition)) }
                WingsuitLog.arbitration.debug("Push-to-Talk state changed: \(transition, privacy: .public)")
            }
            return
        }

        if type == .keyUp {
            return
        }

        if type == .keyDown {
            let keyCode = Int(event.getIntegerValueField(.keyboardEventKeycode))
            let flags = event.flags

            // Global Control+Space toggles floating pill visibility.
            if keyCode == kVK_Space && flags.contains(.maskControl) && !flags.contains(.maskCommand) {
                publish(async: true) { $0.publish(.togglePillRequested) }
                return
            }

            // Global Cmd+Shift+D toggles Full-Duplex Live Mode.
            if keyCode == kVK_ANSI_D && flags.contains([.maskCommand, .maskShift]) && !flags.contains(.maskControl) {
                publish(async: true) { $0.publish(.toggleLiveDuplexRequested) }
                return
            }

            // Global Cmd+D focuses inline hybrid text input in the floating pill.
            if keyCode == kVK_ANSI_D && flags.contains(.maskCommand) && !flags.contains(.maskShift) && !flags.contains(.maskControl) {
                publish(async: true) { $0.publish(.toggleInputFocusRequested) }
                return
            }

            // Global Cmd+Shift+L toggles microphone listening on/off.
            if keyCode == kVK_ANSI_L && flags.contains([.maskCommand, .maskShift]) && !flags.contains(.maskControl) {
                publish(async: true) { $0.publish(.toggleListeningRequested) }
                return
            }

            // Global Cmd+Shift+V cycles feedback mode (Silent HUD / Spoken Summary / Conversational Voice).
            if keyCode == kVK_ANSI_V && flags.contains([.maskCommand, .maskShift]) && !flags.contains(.maskControl) {
                publish(async: true) { $0.publish(.cycleFeedbackModeRequested) }
                return
            }

            let kind: HIDEventKind = (keyCode == kVK_Escape) ? .escapeKeyDown : .keyDown
            handleIncomingEvent(kind: kind, userData: userData, timestamp: Date(), asyncPublish: true)
            return
        }

        let kind: HIDEventKind?
        switch type {
        case .mouseMoved:
            kind = .mouseMoved
        case .leftMouseDown:
            kind = .leftMouseDown
        case .rightMouseDown:
            kind = .rightMouseDown
        case .scrollWheel:
            kind = .scrollWheel
        default:
            kind = nil
        }

        if let kind {
            handleIncomingEvent(kind: kind, userData: userData, timestamp: Date(), asyncPublish: true)
        }
    }

    private func publish(async: Bool, _ work: @escaping @Sendable (EventBus) -> Void) {
        let bus = eventBus
        if async {
            timerQueue.async {
                work(bus)
            }
        } else {
            work(bus)
        }
    }

    private func scheduleIdleResume(debounceMs: Int) {
        let workItem = DispatchWorkItem { [weak self] in
            self?.evaluateIdleResume(now: Date())
        }
        lock.withLock { state in
            state.resumeWorkItem?.cancel()
            state.resumeWorkItem = workItem
        }
        timerQueue.asyncAfter(deadline: .now() + .milliseconds(max(50, debounceMs)), execute: workItem)
    }
}
