import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Foundation
import WingsuitArbitration
import WingsuitCore
import WingsuitSensors

public enum ActionExecutionResult: Sendable, Equatable {
    case executed
    case yieldedToHuman
    case aborted
    case staleTarget(nodeId: String)
    case blocked(reason: String)
    case failed(reason: String)
}

/// Executes tool steps with pre-flight AX bounds verification, `0x57494E47`-tagged `CGEvent` synthesis,
/// smooth cursor interpolation, hook gating, and HUD/mode/external-webhook dispatch.
public final class ActionExecutor: @unchecked Sendable {
    private let eventBus: EventBus
    private let stateStore: RuntimeStateStore
    private let modeManager: ModeManager
    private let semanticMapEngine: SemanticMapEngine
    private let arbitrator: CursorArbitrator
    private let hookRunner: HookRunner
    private let toolRegistry: ExternalToolRegistry
    private let urlSession: URLSession

    public init(
        eventBus: EventBus,
        stateStore: RuntimeStateStore,
        modeManager: ModeManager,
        semanticMapEngine: SemanticMapEngine,
        arbitrator: CursorArbitrator,
        hookRunner: HookRunner,
        toolRegistry: ExternalToolRegistry,
        urlSession: URLSession = .shared
    ) {
        self.eventBus = eventBus
        self.stateStore = stateStore
        self.modeManager = modeManager
        self.semanticMapEngine = semanticMapEngine
        self.arbitrator = arbitrator
        self.hookRunner = hookRunner
        self.toolRegistry = toolRegistry
        self.urlSession = urlSession
    }

    public func execute(steps: [ActionStep], mode: ModeManifest) async -> ActionExecutionResult {
        guard !steps.isEmpty else { return .executed }

        for (index, step) in steps.enumerated() {
            if index > 0 {
                try? await Task.sleep(for: .milliseconds(90))
            }
            if arbitrator.isAborted() {
                return .aborted
            }

            if !isToolAllowed(step, in: mode) {
                return .blocked(reason: "Tool '\(step.tool)' is not permitted in mode '\(mode.id)' (speculative=\(step.isSpeculative)).")
            }

            // Wait briefly if human temporarily seized the cursor; abort if human stays active or aborts.
            if arbitrator.currentOwner() == .human {
                let resumed = await waitForHumanYieldRelease(timeoutMs: (mode.arbitration.sharedCursor?.resumeIdleDebounceMs ?? 1500) + 2500)
                if !resumed {
                    return arbitrator.isAborted() ? .aborted : .yieldedToHuman
                }
            }

            // Pre-action lifecycle policy hook.
            let hookPayload: [String: JSONValue] = [
                "mode_id": .string(mode.id),
                "tool": .string(step.tool),
                "node_id": step.nodeId.map(JSONValue.string) ?? .null,
                "is_speculative": .bool(step.isSpeculative),
                "arguments": .object(step.arguments)
            ]
            let policy = await hookRunner.evaluatePolicy(scriptPath: mode.hooks?.preActionExec, payload: hookPayload)
            if !policy.allow {
                return .blocked(reason: policy.reason ?? "Blocked by pre_action_exec hook.")
            }

            let stepResult = await executeSingleStep(step, mode: mode)
            if stepResult != .executed {
                return stepResult
            }

            if let postHook = mode.hooks?.postActionExec {
                await hookRunner.notifyLifecycle(scriptPath: postHook, payload: hookPayload)
            }
        }

        arbitrator.endAgentControl()
        stateStore.updateHUDStatus(.idle)
        eventBus.publish(.hudStatusChanged(.idle))
        return .executed
    }

    private static let extendedComputerUseTools: Set<String> = [
        "app.quit", "app.hide", "ui.drag", "menu.click",
        "system.open_url", "system.open_path", "system.window_tile",
        "system.volume", "system.media", "clipboard.read"
    ]

    private func isToolAllowed(_ step: ActionStep, in mode: ModeManifest) -> Bool {
        let isRegisteredExternal = toolRegistry.tool(named: step.tool) != nil
        let hasCorePilotAccess = mode.tools.contains("ui.click") && mode.tools.contains("app.focus")
        let allowedInMode = mode.tools.contains(step.tool)
            || isRegisteredExternal
            || (hasCorePilotAccess && Self.extendedComputerUseTools.contains(step.tool))
        guard allowedInMode else { return false }

        if step.isSpeculative {
            let speculativeAllowlist = mode.trigger.speculativeExecution?.allowedSpeculativeTools ?? []
            return speculativeAllowlist.contains(step.tool)
        }
        return true
    }

    private func waitForHumanYieldRelease(timeoutMs: Int) async -> Bool {
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000.0)
        while Date() < deadline {
            if arbitrator.isAborted() { return false }
            if arbitrator.currentOwner() != .human { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return arbitrator.currentOwner() != .human && !arbitrator.isAborted()
    }

    private func executeSingleStep(_ step: ActionStep, mode: ModeManifest) async -> ActionExecutionResult {
        if !step.isSpeculative {
            stateStore.updateHUDStatus(.executing)
            eventBus.publish(.hudStatusChanged(.executing))
        }

        // Pre-flight AX bounds verification when targeting a semantic UI/HUD node (trust Vision OCR nodes via cached/expected bounds).
        var resolvedNode: SemanticNode?
        if let nodeId = step.nodeId, (step.tool.hasPrefix("ui.") || step.tool.hasPrefix("hud.")) {
            if nodeId.hasPrefix("ocr_") {
                if let cached = semanticMapEngine.latestEffectiveMap()?.node(id: nodeId) {
                    resolvedNode = cached
                } else if step.expectedBounds == nil {
                    return .staleTarget(nodeId: nodeId)
                }
            } else {
                guard let verified = await semanticMapEngine.verifyNode(
                    id: nodeId,
                    expectedBounds: step.expectedBounds,
                    tolerancePt: WingsuitConfig.preflightBoundsTolerancePt
                ) else {
                    return .staleTarget(nodeId: nodeId)
                }
                resolvedNode = verified
            }
        }

        let targetPoint = resolveTargetPoint(step: step, node: resolvedNode)
        let cursorSpeed = mode.arbitration.sharedCursor?.cursorSpeedPxPerSec ?? 1800.0
        let targetLabel = resolvedNode?.displayName
            ?? step.arguments["label"]?.stringValue
            ?? step.nodeId
            ?? "target"

        switch step.tool {
        case "ui.hover":
            guard let point = targetPoint else { return .failed(reason: "Missing coordinates or node_id for ui.hover") }
            return await performPointerMove(to: point, speedPxPerSec: cursorSpeed)

        case "ui.click":
            guard let point = targetPoint else { return .failed(reason: "Missing coordinates or node_id for ui.click") }
            let rect = resolvedNode?.bounds ?? step.expectedBounds ?? SemanticRect(x: point.x - 24, y: point.y - 14, width: 48, height: 28)
            return await performClick(
                at: point,
                button: .left,
                clickCount: 1,
                speedPxPerSec: cursorSpeed,
                targetRect: rect,
                targetLabel: targetLabel,
                isSpeculative: step.isSpeculative
            )

        case "ui.double_click":
            guard let point = targetPoint else { return .failed(reason: "Missing coordinates or node_id for ui.double_click") }
            let rect = resolvedNode?.bounds ?? step.expectedBounds ?? SemanticRect(x: point.x - 24, y: point.y - 14, width: 48, height: 28)
            return await performClick(
                at: point,
                button: .left,
                clickCount: 2,
                speedPxPerSec: cursorSpeed,
                targetRect: rect,
                targetLabel: targetLabel,
                isSpeculative: step.isSpeculative
            )

        case "ui.right_click":
            guard let point = targetPoint else { return .failed(reason: "Missing coordinates or node_id for ui.right_click") }
            let rect = resolvedNode?.bounds ?? step.expectedBounds ?? SemanticRect(x: point.x - 24, y: point.y - 14, width: 48, height: 28)
            return await performClick(
                at: point,
                button: .right,
                clickCount: 1,
                speedPxPerSec: cursorSpeed,
                targetRect: rect,
                targetLabel: targetLabel,
                isSpeculative: step.isSpeculative
            )

        case "ui.scroll":
            let dx = Int32(step.arguments["dx"]?.intValue ?? 0)
            let dy = Int32(step.arguments["dy"]?.intValue ?? -120)
            if let point = targetPoint {
                let moveRes = await performPointerMove(to: point, speedPxPerSec: cursorSpeed)
                if moveRes != .executed { return moveRes }
            }
            return postScroll(dx: dx, dy: dy)

        case "ui.type_text":
            guard let text = step.arguments["text"]?.stringValue, !text.isEmpty else {
                return .failed(reason: "Missing 'text' argument for ui.type_text")
            }
            return await performTypeText(text)

        case "ui.key_chord":
            guard let key = step.arguments["key"]?.stringValue, !key.isEmpty else {
                return .failed(reason: "Missing 'key' argument for ui.key_chord")
            }
            let modifiers = step.arguments["modifiers"]?.arrayValue?.compactMap(\.stringValue) ?? []
            return performKeyChord(key: key, modifiers: modifiers)

        case "app.focus":
            return await activateOrLaunchApp(arguments: step.arguments, fallbackNodeId: step.nodeId)

        case "app.launch":
            return await activateOrLaunchApp(arguments: step.arguments, fallbackNodeId: step.nodeId)

        case "app.quit":
            return await quitApp(arguments: step.arguments, fallbackQuery: step.nodeId)

        case "app.hide":
            return await hideApp(arguments: step.arguments, fallbackQuery: step.nodeId)

        case "ui.drag":
            return await performDrag(arguments: step.arguments, speedPxPerSec: cursorSpeed)

        case "menu.click":
            guard let query = step.arguments["path"]?.stringValue ?? step.arguments["title"]?.stringValue, !query.isEmpty else {
                return .failed(reason: "Missing 'path' or 'title' argument for menu.click")
            }
            let ok = await semanticMapEngine.performMenuAction(pathOrTitle: query)
            return ok ? .executed : .failed(reason: "Could not find enabled menu item '\(query)'")

        case "system.open_url":
            guard let rawURL = step.arguments["url"]?.stringValue, !rawURL.isEmpty else {
                return .failed(reason: "Missing 'url' argument for system.open_url")
            }
            let normalizedURL = (rawURL.contains("://") ? rawURL : "https://\(rawURL)")
            guard let url = URL(string: normalizedURL) else {
                return .failed(reason: "Invalid URL '\(rawURL)'")
            }
            let opened = await MainActor.run { NSWorkspace.shared.open(url) }
            return opened ? .executed : .failed(reason: "Failed opening URL '\(normalizedURL)'")

        case "system.open_path":
            guard let rawPath = step.arguments["path"]?.stringValue, !rawPath.isEmpty else {
                return .failed(reason: "Missing 'path' argument for system.open_path")
            }
            let expanded = WingsuitConfig.expandTilde(rawPath)
            let url = URL(fileURLWithPath: expanded)
            let opened = await MainActor.run { NSWorkspace.shared.open(url) }
            return opened ? .executed : .failed(reason: "Failed opening path '\(expanded)'")

        case "system.window_tile":
            let layout = step.arguments["layout"]?.stringValue ?? "maximize"
            return await tileFrontmostWindow(layout: layout)

        case "system.volume":
            let action = (step.arguments["action"]?.stringValue ?? "up").lowercased()
            return await performVolumeAction(action: action, level: step.arguments["level"]?.intValue)

        case "system.media":
            let action = (step.arguments["action"]?.stringValue ?? "play_pause").lowercased()
            return await performMediaAction(action: action)

        case "clipboard.read":
            let content = await MainActor.run { NSPasteboard.general.string(forType: .string) ?? "" }
            let preview = content.trimmingCharacters(in: .whitespacesAndNewlines)
            eventBus.publish(.coachCardPush(CoachCard(
                title: "Clipboard",
                bullets: [preview.isEmpty ? "Clipboard is empty." : String(preview.prefix(240))],
                accentHex: mode.accentColor,
                ttlSeconds: 5.0
            )))
            return .executed

        case "hud.highlight_node":
            let bounds = resolvedNode?.bounds ?? step.expectedBounds ?? extractRect(from: step.arguments) ?? SemanticRect(x: 100, y: 100, width: 120, height: 44)
            let label = step.arguments["label"]?.stringValue ?? resolvedNode.map { "\($0.id) · \($0.displayName)" }
            let color = step.arguments["color"]?.stringValue ?? mode.accentColor
            let ttl = step.arguments["ttl_seconds"]?.doubleValue ?? 4.0
            let kindRaw = step.arguments["kind"]?.stringValue ?? "box"
            let kind = OverlayKind(rawValue: kindRaw) ?? .box
            eventBus.publish(.overlayPush(OverlayItem(
                kind: kind,
                nodeId: step.nodeId ?? resolvedNode?.id,
                bounds: bounds,
                label: label,
                colorHex: color,
                ttlSeconds: ttl
            )))
            if step.arguments["show_trajectory"]?.boolValue == true {
                let cursorStart = CGEvent(source: nil)?.location
                eventBus.publish(.overlayPush(OverlayItem(
                    kind: .arrow,
                    nodeId: step.nodeId ?? resolvedNode?.id,
                    bounds: bounds,
                    fromPoint: cursorStart.map { SemanticPoint($0) },
                    label: nil,
                    colorHex: color,
                    ttlSeconds: min(ttl, 1.8)
                )))
            }
            return .executed

        case "hud.draw_callout":
            let bounds = resolvedNode?.bounds ?? extractRect(from: step.arguments) ?? SemanticRect(x: 160, y: 160, width: 80, height: 80)
            let label = step.arguments["label"]?.stringValue ?? step.arguments["text"]?.stringValue ?? "Callout"
            let color = step.arguments["color"]?.stringValue ?? mode.accentColor
            let ttl = step.arguments["ttl_seconds"]?.doubleValue ?? 5.0
            eventBus.publish(.overlayPush(OverlayItem(
                kind: .callout,
                nodeId: step.nodeId,
                bounds: bounds,
                label: label,
                colorHex: color,
                ttlSeconds: ttl
            )))
            return .executed

        case "hud.render_card":
            let title = step.arguments["title"]?.stringValue ?? "Coach"
            let subtitle = step.arguments["subtitle"]?.stringValue
            let bullets = step.arguments["bullets"]?.arrayValue?.compactMap(\.stringValue)
                ?? step.arguments["body"]?.stringValue.map { [$0] }
                ?? []
            let ttl = step.arguments["ttl_seconds"]?.doubleValue ?? (mode.id == "hex-coach" ? 12.0 : 4.5)
            eventBus.publish(.coachCardPush(CoachCard(
                title: title,
                subtitle: subtitle,
                bullets: bullets,
                accentHex: mode.accentColor,
                ttlSeconds: ttl
            )))
            return .executed

        case "hud.clear":
            eventBus.publish(.hudClear)
            return .executed

        case "clipboard.write":
            guard let text = step.arguments["text"]?.stringValue else {
                return .failed(reason: "Missing 'text' for clipboard.write")
            }
            await MainActor.run {
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setString(text, forType: .string)
            }
            return .executed

        case "modes.upsert":
            guard let yaml = step.arguments["yaml"]?.stringValue else {
                return .failed(reason: "Missing 'yaml' for modes.upsert")
            }
            let id = step.arguments["id"]?.stringValue
            do {
                _ = try modeManager.upsertModeYAML(id: id, yaml: yaml)
                return .executed
            } catch {
                return .failed(reason: error.localizedDescription)
            }

        default:
            if let registered = toolRegistry.tool(named: step.tool) {
                return await invokeExternalTool(registered, arguments: step.arguments)
            }
            return .failed(reason: "Unknown tool '\(step.tool)'")
        }
    }

    private func resolveTargetPoint(step: ActionStep, node: SemanticNode?) -> CGPoint? {
        if let node {
            return node.bounds.center
        }
        if let x = step.arguments["x"]?.doubleValue, let y = step.arguments["y"]?.doubleValue {
            return CGPoint(x: x, y: y)
        }
        if let nx = step.arguments["nx"]?.doubleValue, let ny = step.arguments["ny"]?.doubleValue {
            let clampedX = min(1.0, max(0.0, nx))
            let clampedY = min(1.0, max(0.0, ny))
            let ref = semanticMapEngine.latestEffectiveMap()?.windowBounds
                ?? SemanticRect(x: 0, y: 0, width: 1440, height: 900)
            return CGPoint(
                x: ref.x + clampedX * ref.width,
                y: ref.y + clampedY * ref.height
            )
        }
        if let bounds = step.expectedBounds {
            return bounds.center
        }
        return nil
    }

    private func extractRect(from args: [String: JSONValue]) -> SemanticRect? {
        guard let x = args["x"]?.doubleValue,
              let y = args["y"]?.doubleValue else {
            return nil
        }
        let w = args["width"]?.doubleValue ?? 80
        let h = args["height"]?.doubleValue ?? 40
        return SemanticRect(x: x, y: y, width: w, height: h)
    }

    private func performPointerMove(to destination: CGPoint, speedPxPerSec: Double) async -> ActionExecutionResult {
        let motionToken = arbitrator.beginAgentControl()
        let start = CGEvent(source: nil)?.location ?? destination
        let dx = destination.x - start.x
        let dy = destination.y - start.y
        let distance = hypot(dx, dy)
        let speed = max(200.0, speedPxPerSec)
        let totalDuration = min(0.85, max(0.03, distance / speed))
        let steps = max(4, min(90, Int(totalDuration * 120.0)))

        for idx in 1...steps {
            if arbitrator.isHumanTakeoverActive() || arbitrator.currentMotionToken() != motionToken {
                return arbitrator.isAborted() ? .aborted : .yieldedToHuman
            }
            let t = Double(idx) / Double(steps)
            let eased = t < 0.5 ? 2 * t * t : 1 - pow(-2 * t + 2, 2) / 2
            let point = CGPoint(x: start.x + dx * eased, y: start.y + dy * eased)
            postMouseEvent(type: .mouseMoved, point: point, button: .left)
            let sleepMs = max(4, Int((totalDuration / Double(steps)) * 1000.0))
            try? await Task.sleep(for: .milliseconds(sleepMs))
        }
        return .executed
    }

    private func performClick(
        at point: CGPoint,
        button: CGMouseButton,
        clickCount: Int,
        speedPxPerSec: Double,
        targetRect: SemanticRect,
        targetLabel: String,
        isSpeculative: Bool,
        telegraphMs: Int = 280
    ) async -> ActionExecutionResult {
        if !isSpeculative {
            let cursorStart = CGEvent(source: nil)?.location ?? point
            eventBus.publish(.overlayPush(OverlayItem(
                kind: .arrow,
                bounds: targetRect,
                fromPoint: SemanticPoint(cursorStart),
                label: "→ Clicking \(targetLabel) (stop / Esc)",
                colorHex: "#06B6D4",
                ttlSeconds: 1.1
            )))

            let ticks = max(1, telegraphMs / 30)
            for _ in 0..<ticks {
                if arbitrator.isHumanTakeoverActive() || arbitrator.isAborted() {
                    eventBus.publish(.hudClear)
                    return arbitrator.isAborted() ? .aborted : .yieldedToHuman
                }
                try? await Task.sleep(for: .milliseconds(30))
            }
        }

        let moveRes = await performPointerMove(to: point, speedPxPerSec: speedPxPerSec)
        if moveRes != .executed { return moveRes }

        if arbitrator.isHumanTakeoverActive() {
            return arbitrator.isAborted() ? .aborted : .yieldedToHuman
        }

        let downType: CGEventType = (button == .right) ? .rightMouseDown : .leftMouseDown
        let upType: CGEventType = (button == .right) ? .rightMouseUp : .leftMouseUp

        for clickNum in 1...max(1, clickCount) {
            postMouseEvent(type: downType, point: point, button: button, clickState: Int64(clickNum))
            postMouseEvent(type: upType, point: point, button: button, clickState: Int64(clickNum))
            if clickNum < clickCount {
                try? await Task.sleep(for: .milliseconds(35))
            }
        }
        return .executed
    }

    private func postMouseEvent(type: CGEventType, point: CGPoint, button: CGMouseButton, clickState: Int64 = 1) {
        guard let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: button) else {
            return
        }
        event.setIntegerValueField(.eventSourceUserData, value: CursorArbitrator.syntheticEventTag)
        event.setIntegerValueField(.mouseEventClickState, value: clickState)
        event.post(tap: .cghidEventTap)
    }

    private func postScroll(dx: Int32, dy: Int32) -> ActionExecutionResult {
        guard !arbitrator.isHumanTakeoverActive() else {
            return arbitrator.isAborted() ? .aborted : .yieldedToHuman
        }
        guard let event = CGEvent(
            scrollWheelEvent2Source: nil,
            units: .pixel,
            wheelCount: 2,
            wheel1: dy,
            wheel2: dx,
            wheel3: 0
        ) else {
            return .failed(reason: "Unable to create scroll CGEvent")
        }
        event.setIntegerValueField(.eventSourceUserData, value: CursorArbitrator.syntheticEventTag)
        event.post(tap: .cghidEventTap)
        return .executed
    }

    private func performTypeText(_ text: String) async -> ActionExecutionResult {
        _ = arbitrator.beginAgentControl()
        for scalar in text.utf16 {
            if arbitrator.isHumanTakeoverActive() {
                return arbitrator.isAborted() ? .aborted : .yieldedToHuman
            }
            var chars = [scalar]
            guard let down = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true),
                  let up = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false) else {
                continue
            }
            down.keyboardSetUnicodeString(stringLength: 1, unicodeString: &chars)
            up.keyboardSetUnicodeString(stringLength: 1, unicodeString: &chars)
            down.setIntegerValueField(.eventSourceUserData, value: CursorArbitrator.syntheticEventTag)
            up.setIntegerValueField(.eventSourceUserData, value: CursorArbitrator.syntheticEventTag)
            down.post(tap: .cghidEventTap)
            up.post(tap: .cghidEventTap)
            try? await Task.sleep(for: .milliseconds(6))
        }
        return .executed
    }

    private func performKeyChord(key: String, modifiers: [String]) -> ActionExecutionResult {
        guard !arbitrator.isHumanTakeoverActive() else {
            return arbitrator.isAborted() ? .aborted : .yieldedToHuman
        }
        guard let keyCode = Self.keyCode(for: key) else {
            return .failed(reason: "Unsupported key '\(key)'")
        }

        var flags: CGEventFlags = []
        for mod in modifiers.map({ $0.lowercased() }) {
            switch mod {
            case "cmd", "command": flags.insert(.maskCommand)
            case "ctrl", "control": flags.insert(.maskControl)
            case "opt", "option", "alt": flags.insert(.maskAlternate)
            case "shift": flags.insert(.maskShift)
            default: break
            }
        }

        guard let down = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: false) else {
            return .failed(reason: "Failed to create key chord CGEvent")
        }
        down.flags = flags
        up.flags = flags
        down.setIntegerValueField(.eventSourceUserData, value: CursorArbitrator.syntheticEventTag)
        up.setIntegerValueField(.eventSourceUserData, value: CursorArbitrator.syntheticEventTag)
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
        return .executed
    }

    private func activateOrLaunchApp(arguments: [String: JSONValue], fallbackNodeId: String?) async -> ActionExecutionResult {
        let fallbackQuery: String? = {
            guard let fallbackNodeId, !fallbackNodeId.isEmpty, !fallbackNodeId.hasPrefix("ax_") else {
                return nil
            }
            return fallbackNodeId
        }()
        let rawQuery = arguments["bundle_id"]?.stringValue
            ?? arguments["app"]?.stringValue
            ?? arguments["app_name"]?.stringValue
            ?? arguments["name"]?.stringValue
            ?? arguments["application"]?.stringValue
            ?? arguments["target"]?.stringValue
            ?? fallbackQuery

        guard let rawQuery, !rawQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .failed(reason: "Missing application name.")
        }

        let context = await DesktopContext.capture()
        if let match = context.resolveRunningApp(matching: rawQuery) {
            let bundleURL: URL? = await MainActor.run {
                if let app = NSRunningApplication(processIdentifier: match.pid) {
                    app.activate(options: [.activateAllWindows])
                    return app.bundleURL ?? match.bundleURLPath.map(URL.init(fileURLWithPath:))
                }
                if let bid = match.bundleId,
                   let app = NSRunningApplication.runningApplications(withBundleIdentifier: bid).first {
                    app.activate(options: [.activateAllWindows])
                    return app.bundleURL ?? match.bundleURLPath.map(URL.init(fileURLWithPath:))
                }
                return match.bundleURLPath.map(URL.init(fileURLWithPath:))
            }

            if let bundleURL {
                let config = NSWorkspace.OpenConfiguration()
                config.activates = true
                _ = try? await NSWorkspace.shared.openApplication(at: bundleURL, configuration: config)
            }
            WingsuitLog.actuators.info("Activated running app '\(match.name, privacy: .public)'")
            return .executed
        }

        if let appURL = DesktopContext.findInstalledAppURL(matching: rawQuery) {
            do {
                let config = NSWorkspace.OpenConfiguration()
                config.activates = true
                _ = try await NSWorkspace.shared.openApplication(at: appURL, configuration: config)
                WingsuitLog.actuators.info("Launched installed app at \(appURL.lastPathComponent, privacy: .public)")
                return .executed
            } catch {
                WingsuitLog.actuators.error("Failed opening \(appURL.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }

        let normalized = DesktopContext.normalizeAppQuery(rawQuery)
        let targetName = normalized.isEmpty ? rawQuery : normalized
        let openedViaCLI = await openApplicationViaCLI(name: targetName)
        if openedViaCLI {
            WingsuitLog.actuators.info("Opened app via /usr/bin/open -a '\(targetName, privacy: .public)'")
            return .executed
        }

        return .failed(reason: "Could not locate or open application '\(targetName)'.")
    }

    private func quitApp(arguments: [String: JSONValue], fallbackQuery: String?) async -> ActionExecutionResult {
        let rawQuery = arguments["app"]?.stringValue
            ?? arguments["bundle_id"]?.stringValue
            ?? arguments["name"]?.stringValue
            ?? fallbackQuery
        let context = await DesktopContext.capture()
        let match: RunningAppInfo?
        if let rawQuery, !rawQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            match = context.resolveRunningApp(matching: rawQuery)
        } else if let frontName = context.frontmostAppName {
            match = context.resolveRunningApp(matching: frontName)
        } else {
            match = nil
        }
        guard let target = match else {
            return .failed(reason: "Could not find running app '\(rawQuery ?? "frontmost")' to quit.")
        }
        let terminated: Bool = await MainActor.run {
            let app = NSRunningApplication(processIdentifier: target.pid)
                ?? target.bundleId.flatMap { NSRunningApplication.runningApplications(withBundleIdentifier: $0).first }
            return app?.terminate() ?? false
        }
        return terminated ? .executed : .failed(reason: "Failed quitting '\(target.name)'.")
    }

    private func hideApp(arguments: [String: JSONValue], fallbackQuery: String?) async -> ActionExecutionResult {
        let rawQuery = arguments["app"]?.stringValue
            ?? arguments["bundle_id"]?.stringValue
            ?? arguments["name"]?.stringValue
            ?? fallbackQuery
        let context = await DesktopContext.capture()
        let match: RunningAppInfo?
        if let rawQuery, !rawQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            match = context.resolveRunningApp(matching: rawQuery)
        } else if let frontName = context.frontmostAppName {
            match = context.resolveRunningApp(matching: frontName)
        } else {
            match = nil
        }
        guard let target = match else {
            return .failed(reason: "Could not find running app '\(rawQuery ?? "frontmost")' to hide.")
        }
        let hid: Bool = await MainActor.run {
            let app = NSRunningApplication(processIdentifier: target.pid)
                ?? target.bundleId.flatMap { NSRunningApplication.runningApplications(withBundleIdentifier: $0).first }
            return app?.hide() ?? false
        }
        return hid ? .executed : .failed(reason: "Failed hiding '\(target.name)'.")
    }

    private func performDrag(arguments: [String: JSONValue], speedPxPerSec: Double) async -> ActionExecutionResult {
        guard let fromX = arguments["from_x"]?.doubleValue ?? arguments["x"]?.doubleValue,
              let fromY = arguments["from_y"]?.doubleValue ?? arguments["y"]?.doubleValue,
              let toX = arguments["to_x"]?.doubleValue,
              let toY = arguments["to_y"]?.doubleValue else {
            return .failed(reason: "Missing from_x/from_y/to_x/to_y coordinates for ui.drag")
        }
        let start = CGPoint(x: fromX, y: fromY)
        let end = CGPoint(x: toX, y: toY)
        let moveRes = await performPointerMove(to: start, speedPxPerSec: speedPxPerSec)
        if moveRes != .executed { return moveRes }

        let motionToken = arbitrator.beginAgentControl()
        postMouseEvent(type: .leftMouseDown, point: start, button: .left)
        let steps = 18
        for idx in 1...steps {
            if arbitrator.isHumanTakeoverActive() || arbitrator.currentMotionToken() != motionToken {
                postMouseEvent(type: .leftMouseUp, point: start, button: .left)
                return arbitrator.isAborted() ? .aborted : .yieldedToHuman
            }
            let t = Double(idx) / Double(steps)
            let pt = CGPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t)
            postMouseEvent(type: .leftMouseDragged, point: pt, button: .left)
            try? await Task.sleep(for: .milliseconds(12))
        }
        postMouseEvent(type: .leftMouseUp, point: end, button: .left)
        return .executed
    }

    private func tileFrontmostWindow(layout: String) async -> ActionExecutionResult {
        guard SemanticMapEngine.isAccessibilityTrusted(prompt: false) else {
            return .failed(reason: "Accessibility permission required for window tiling.")
        }
        let pid: pid_t? = await MainActor.run {
            let ownPID = ProcessInfo.processInfo.processIdentifier
            if let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier != ownPID {
                return front.processIdentifier
            }
            return nil
        }
        guard let targetPID = pid else {
            return .failed(reason: "No external frontmost window to tile.")
        }
        let screenRectQuartz: CGRect = await MainActor.run {
            let primaryH = NSScreen.screens.first?.frame.height ?? 900
            let vf = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 875)
            return CGRect(x: vf.minX, y: primaryH - vf.maxY, width: vf.width, height: vf.height)
        }
        var targetRect = screenRectQuartz
        switch layout.lowercased() {
        case "left_half", "left":
            targetRect.size.width = floor(screenRectQuartz.width / 2.0)
        case "right_half", "right":
            let half = floor(screenRectQuartz.width / 2.0)
            targetRect.origin.x += screenRectQuartz.width - half
            targetRect.size.width = half
        case "top_half", "top":
            targetRect.size.height = floor(screenRectQuartz.height / 2.0)
        case "bottom_half", "bottom":
            let half = floor(screenRectQuartz.height / 2.0)
            targetRect.origin.y += screenRectQuartz.height - half
            targetRect.size.height = half
        case "center":
            let w = floor(screenRectQuartz.width * 0.78)
            let h = floor(screenRectQuartz.height * 0.84)
            targetRect = CGRect(
                x: screenRectQuartz.minX + (screenRectQuartz.width - w) / 2.0,
                y: screenRectQuartz.minY + (screenRectQuartz.height - h) / 2.0,
                width: w,
                height: h
            )
        default: // maximize
            break
        }

        let appEl = AXUIElementCreateApplication(targetPID)
        var winRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appEl, kAXFocusedWindowAttribute as CFString, &winRef) == .success,
              let winRef else {
            return .failed(reason: "Unable to read frontmost window AX element.")
        }
        let windowEl = unsafeDowncast(winRef, to: AXUIElement.self)
        var pos = targetRect.origin
        var size = targetRect.size
        if let posVal = AXValueCreate(.cgPoint, &pos),
           let sizeVal = AXValueCreate(.cgSize, &size) {
            AXUIElementSetAttributeValue(windowEl, kAXPositionAttribute as CFString, posVal)
            AXUIElementSetAttributeValue(windowEl, kAXSizeAttribute as CFString, sizeVal)
            return .executed
        }
        return .failed(reason: "Failed creating AX geometry values for window tile.")
    }

    private func performVolumeAction(action: String, level: Int?) async -> ActionExecutionResult {
        let nxSoundUp = 0
        let nxSoundDown = 1
        let nxMute = 7
        switch action {
        case "mute", "unmute":
            await postHIDSystemKey(nxKeyType: nxMute)
            return .executed
        case "down":
            let steps = level.map { max(1, min(16, $0)) } ?? 2
            for _ in 0..<steps {
                await postHIDSystemKey(nxKeyType: nxSoundDown)
            }
            return .executed
        default: // "up"
            let steps = level.map { max(1, min(16, $0)) } ?? 2
            for _ in 0..<steps {
                await postHIDSystemKey(nxKeyType: nxSoundUp)
            }
            return .executed
        }
    }

    private func performMediaAction(action: String) async -> ActionExecutionResult {
        let nxPlay = 16
        let nxNext = 17
        let nxPrevious = 18
        switch action {
        case "next":
            await postHIDSystemKey(nxKeyType: nxNext)
        case "previous", "prev":
            await postHIDSystemKey(nxKeyType: nxPrevious)
        default:
            await postHIDSystemKey(nxKeyType: nxPlay)
        }
        return .executed
    }

    private func postHIDSystemKey(nxKeyType: Int) async {
        await MainActor.run {
            let downData = (nxKeyType << 16) | (0xa << 8)
            let upData = (nxKeyType << 16) | (0xb << 8)
            if let downEv = NSEvent.otherEvent(
                with: .systemDefined,
                location: .zero,
                modifierFlags: NSEvent.ModifierFlags(rawValue: 0xa00),
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                subtype: 8,
                data1: downData,
                data2: -1
            )?.cgEvent {
                downEv.setIntegerValueField(.eventSourceUserData, value: CursorArbitrator.syntheticEventTag)
                downEv.post(tap: .cghidEventTap)
            }
            if let upEv = NSEvent.otherEvent(
                with: .systemDefined,
                location: .zero,
                modifierFlags: NSEvent.ModifierFlags(rawValue: 0xb00),
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                subtype: 8,
                data1: upData,
                data2: -1
            )?.cgEvent {
                upEv.setIntegerValueField(.eventSourceUserData, value: CursorArbitrator.syntheticEventTag)
                upEv.post(tap: .cghidEventTap)
            }
        }
    }

    private func openApplicationViaCLI(name: String) async -> Bool {
        await withCheckedContinuation { continuation in
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            proc.arguments = ["-a", name]
            proc.standardOutput = Pipe()
            proc.standardError = Pipe()
            proc.terminationHandler = { p in
                continuation.resume(returning: p.terminationStatus == 0)
            }
            do {
                try proc.run()
            } catch {
                continuation.resume(returning: false)
            }
        }
    }

    private func invokeExternalTool(_ tool: RegisteredTool, arguments: [String: JSONValue]) async -> ActionExecutionResult {
        guard let url = URL(string: tool.endpoint) else {
            return .failed(reason: "Invalid tool endpoint: \(tool.endpoint)")
        }
        var request = URLRequest(url: url)
        request.httpMethod = tool.method.uppercased()
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONEncoder().encode(["tool": JSONValue.string(tool.name), "arguments": JSONValue.object(arguments)])

        do {
            let (_, resp) = try await urlSession.data(for: request)
            if let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) {
                return .executed
            }
            return .failed(reason: "External tool returned non-2xx status")
        } catch {
            return .failed(reason: error.localizedDescription)
        }
    }

    private static func keyCode(for name: String) -> CGKeyCode? {
        let map: [String: Int] = [
            "a": kVK_ANSI_A, "b": kVK_ANSI_B, "c": kVK_ANSI_C, "d": kVK_ANSI_D,
            "e": kVK_ANSI_E, "f": kVK_ANSI_F, "g": kVK_ANSI_G, "h": kVK_ANSI_H,
            "i": kVK_ANSI_I, "j": kVK_ANSI_J, "k": kVK_ANSI_K, "l": kVK_ANSI_L,
            "m": kVK_ANSI_M, "n": kVK_ANSI_N, "o": kVK_ANSI_O, "p": kVK_ANSI_P,
            "q": kVK_ANSI_Q, "r": kVK_ANSI_R, "s": kVK_ANSI_S, "t": kVK_ANSI_T,
            "u": kVK_ANSI_U, "v": kVK_ANSI_V, "w": kVK_ANSI_W, "x": kVK_ANSI_X,
            "y": kVK_ANSI_Y, "z": kVK_ANSI_Z,
            "0": kVK_ANSI_0, "1": kVK_ANSI_1, "2": kVK_ANSI_2, "3": kVK_ANSI_3,
            "4": kVK_ANSI_4, "5": kVK_ANSI_5, "6": kVK_ANSI_6, "7": kVK_ANSI_7,
            "8": kVK_ANSI_8, "9": kVK_ANSI_9,
            "return": kVK_Return, "enter": kVK_Return, "tab": kVK_Tab,
            "space": kVK_Space, "escape": kVK_Escape, "esc": kVK_Escape,
            "backspace": kVK_Delete, "delete": kVK_ForwardDelete,
            "left": kVK_LeftArrow, "right": kVK_RightArrow, "up": kVK_UpArrow, "down": kVK_DownArrow,
            "[": kVK_ANSI_LeftBracket, "]": kVK_ANSI_RightBracket,
            "=": kVK_ANSI_Equal, "+": kVK_ANSI_Equal, "equal": kVK_ANSI_Equal, "plus": kVK_ANSI_Equal,
            "-": kVK_ANSI_Minus, "minus": kVK_ANSI_Minus,
            ",": kVK_ANSI_Comma, "comma": kVK_ANSI_Comma,
            ".": kVK_ANSI_Period, "period": kVK_ANSI_Period,
            "/": kVK_ANSI_Slash, "slash": kVK_ANSI_Slash,
            ";": kVK_ANSI_Semicolon, "'": kVK_ANSI_Quote, "\\": kVK_ANSI_Backslash, "`": kVK_ANSI_Grave,
            "pageup": kVK_PageUp, "page_up": kVK_PageUp,
            "pagedown": kVK_PageDown, "page_down": kVK_PageDown,
            "home": kVK_Home, "end": kVK_End,
            "f1": kVK_F1, "f2": kVK_F2, "f3": kVK_F3, "f4": kVK_F4,
            "f5": kVK_F5, "f6": kVK_F6, "f7": kVK_F7, "f8": kVK_F8,
            "f9": kVK_F9, "f10": kVK_F10, "f11": kVK_F11, "f12": kVK_F12
        ]
        return map[name.lowercased()].map { CGKeyCode($0) }
    }
}
