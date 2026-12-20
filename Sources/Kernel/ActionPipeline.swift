import Foundation
import WingsuitActuators
import WingsuitArbitration
import WingsuitCore

// MARK: - Protocol Abstractions (Allow Headless Replay & Live macOS Execution)

public protocol KernelScreenDriver: Sendable {
    func captureFrameJPEG(in bounds: SemanticRect?) async -> Data?
    func captureWorldState(includeFrame: Bool) async -> WorldState
}

public protocol KernelInputDriver: Sendable {
    func isHumanTakeoverActive() -> Bool
    func clearHumanYieldForExplicitCommand()
    func performAXPress(at screenPoint: CGPoint, expectedRole: String?) async -> Bool
    func executeSteps(_ steps: [ActionStep], mode: ModeManifest) async -> ActionExecutionResult
    func openURL(_ urlString: String) async -> Bool
    func dispatchAgent(agentId: String, prompt: String) async -> HUDResponse
    func nextCalendarEvent() async -> CalendarEventSnapshot?
    func invokeMCPTool(fullName: String, arguments: [String: JSONValue]) async -> (ok: Bool, output: String)
    func delegateToSystem2(task: String, context: String?) async -> HUDResponse
}

public extension KernelInputDriver {
    func invokeMCPTool(fullName: String, arguments: [String: JSONValue]) async -> (ok: Bool, output: String) {
        (false, "Outbound MCP client is not wired for '\(fullName)'.")
    }

    func delegateToSystem2(task: String, context: String?) async -> HUDResponse {
        await dispatchAgent(agentId: "system2", prompt: context.map { "\(task)\n\nContext:\n\($0)" } ?? task)
    }
}

public protocol KernelHUDSink: Sendable {
    func paintPreview(_ hint: SpeculativeHint, world: WorldState)
    func clearPreview()
    func pushCard(_ card: CoachCard)
    func updateStatus(_ status: HUDStatus)
    func speak(_ text: String) async
}

public enum ActionPipelineOutcome: Sendable, Equatable {
    case executed(usedNativeAX: Bool, summary: String)
    case requiresConfirmation(reason: String)
    case targetMoved(reason: String)
    case yieldedToHuman
    case blocked(reason: String)
    case failed(reason: String)
}

/// Layer 4: Headless, model-agnostic action pipeline with whole-batch validation,
/// Predictive Paint grace windows, pre-flight pixel-patch checks, and AXPress-first execution.
public final class ActionPipeline: @unchecked Sendable {
    private let screenDriver: KernelScreenDriver
    private let inputDriver: KernelInputDriver
    private let hudSink: KernelHUDSink

    public init(
        screenDriver: KernelScreenDriver,
        inputDriver: KernelInputDriver,
        hudSink: KernelHUDSink
    ) {
        self.screenDriver = screenDriver
        self.inputDriver = inputDriver
        self.hudSink = hudSink
    }

    public func execute(
        batch: [ActionCommand],
        risk: ActionRisk,
        profile: WorkspaceProfile,
        world: WorldState,
        mode: ModeManifest,
        graceMs: Int = 300
    ) async -> ActionPipelineOutcome {
        guard !batch.isEmpty else {
            return .executed(usedNativeAX: false, summary: "No actions requested.")
        }

        // 1. Whole-batch validation before executing step 1.
        for command in batch {
            if let validationError = validate(command: command, profile: profile) {
                return .blocked(reason: validationError)
            }
        }

        // 2. Destructive hold gate (never auto-executes on timer).
        if risk == .destructive {
            let desc = batch.map { "\($0.tool)" }.joined(separator: ", ")
            hudSink.pushCard(CoachCard(
                title: "Confirmation Required",
                bullets: ["Paused potentially destructive action: \(desc)", "Say \"confirm\" or perform it manually."],
                accentHex: "#F59E0B",
                ttlSeconds: 5.0
            ))
            hudSink.clearPreview()
            return .requiresConfirmation(reason: "Action batch [\(desc)] requires explicit user confirmation.")
        }

        // 3. Predictive Paint + cancelable grace window for reversible mutations.
        let hasMutating = batch.contains(where: \.mutatesState)
        if risk == .reversible && hasMutating && graceMs > 0 {
            if let firstPreview = previewHint(for: batch[0], world: world) {
                hudSink.paintPreview(firstPreview, world: world)
            }
            let cancelledByUser = await waitGraceWindow(graceMs: graceMs)
            if cancelledByUser {
                hudSink.clearPreview()
                return .yieldedToHuman
            }
        } else if let firstPreview = previewHint(for: batch[0], world: world) {
            hudSink.paintPreview(firstPreview, world: world)
        }

        defer { hudSink.clearPreview() }

        // 4. Pre-flight pixel-patch check for visual clicks when before-frame is available.
        if let clickCmd = batch.first(where: { $0.tool.contains("click") }),
           let point = resolvedNormalizedPoint(for: clickCmd, in: world),
           let beforeFrame = world.latestFrameJPEG,
           let nowFrame = await screenDriver.captureFrameJPEG(in: world.windowBounds) {
            if !PixelPatchMatcher.patchesMatch(before: beforeFrame, after: nowFrame, at: point) {
                return .targetMoved(reason: "Visual target around (\(point.x), \(point.y)) shifted during grace window.")
            }
        }

        if inputDriver.isHumanTakeoverActive() {
            return .yieldedToHuman
        }

        // 5. Execute each command cleanly.
        var usedAX = false
        var actionSteps: [ActionStep] = []
        var directSummaries: [String] = []

        for command in batch {
            if Task.isCancelled || inputDriver.isHumanTakeoverActive() {
                return .yieldedToHuman
            }

            if command.tool == "delegate_to_system2" {
                let task = command.arguments["task"]?.stringValue
                    ?? command.arguments["prompt"]?.stringValue
                    ?? command.arguments["goal"]?.stringValue
                    ?? "Analyze current context and advise next step."
                let ctx = command.arguments["context"]?.stringValue ?? world.windowTitle
                let response = await inputDriver.delegateToSystem2(task: task, context: ctx)
                hudSink.pushCard(CoachCard(
                    title: response.title,
                    bullets: response.bullets,
                    accentHex: response.accentHex,
                    ttlSeconds: response.ttlSeconds
                ))
                let msg = response.spokenSummary ?? response.bullets.first ?? response.title
                directSummaries.append(msg)
                continue
            }

            if command.tool == "agent.dispatch" {
                let agent = command.arguments["agent"]?.stringValue ?? "opencode"
                let prompt = command.arguments["prompt"]?.stringValue
                    ?? command.arguments["task"]?.stringValue
                    ?? ""
                let response = await inputDriver.dispatchAgent(agentId: agent, prompt: prompt)
                hudSink.pushCard(CoachCard(
                    title: response.title,
                    bullets: response.bullets,
                    accentHex: response.accentHex,
                    ttlSeconds: response.ttlSeconds
                ))
                let msg = response.spokenSummary ?? response.bullets.first ?? response.title
                directSummaries.append(msg)
                continue
            }

            if command.tool.hasPrefix("mcp.") {
                var mcpArgs = command.arguments
                if let explicitTool = mcpArgs["tool_name"]?.stringValue,
                   !explicitTool.isEmpty,
                   command.tool == "mcp.call" {
                    mcpArgs.removeValue(forKey: "tool_name")
                    let res = await inputDriver.invokeMCPTool(fullName: explicitTool, arguments: mcpArgs)
                    if !res.ok {
                        return .failed(reason: res.output)
                    }
                    hudSink.pushCard(CoachCard(
                        title: "MCP · \(explicitTool)",
                        bullets: [String(res.output.prefix(240))],
                        accentHex: "#8B5CF6",
                        ttlSeconds: 4.5
                    ))
                    directSummaries.append(res.output)
                    continue
                }
                let res = await inputDriver.invokeMCPTool(fullName: command.tool, arguments: mcpArgs)
                if !res.ok {
                    return .failed(reason: res.output)
                }
                hudSink.pushCard(CoachCard(
                    title: "MCP · \(command.tool)",
                    bullets: [String(res.output.prefix(240))],
                    accentHex: "#8B5CF6",
                    ttlSeconds: 4.5
                ))
                directSummaries.append(res.output)
                continue
            }

            // Built-in native EventKit calendar capability.
            if command.tool == "calendar.next_event" {
                guard let ev = await inputDriver.nextCalendarEvent() else {
                    hudSink.pushCard(CoachCard(
                        title: "Calendar",
                        bullets: ["No upcoming appointments found in the next 12 hours (check Calendar permission if needed)."],
                        accentHex: "#06B6D4",
                        ttlSeconds: 4.5
                    ))
                    return .executed(usedNativeAX: false, summary: "No upcoming calendar events found.")
                }
                let timeStr = DateFormatter.localizedString(from: ev.startDate, dateStyle: .none, timeStyle: .short)
                let linkNote = ev.joinURL.map { "Join link: \($0)" } ?? "No video link attached."
                hudSink.pushCard(CoachCard(
                    title: "Next Appointment · \(timeStr)",
                    bullets: [ev.title, linkNote],
                    accentHex: "#06B6D4",
                    ttlSeconds: 5.5
                ))
                return .executed(usedNativeAX: false, summary: "Next appointment is \(ev.title) at \(timeStr).")
            }

            if command.tool == "calendar.join_next_meeting" {
                guard let ev = await inputDriver.nextCalendarEvent() else {
                    // Fallback: launch Calendar app if EventKit returned empty or access wasn't granted yet.
                    let launchStep = ActionStep(tool: "app.launch", arguments: ["app": .string("Calendar")])
                    let res = await inputDriver.executeSteps([launchStep], mode: mode)
                    return mapExecutorResult(res, summary: "Opened Calendar to check upcoming appointments.")
                }
                if let url = ev.joinURL {
                    let opened = await inputDriver.openURL(url)
                    if opened {
                        hudSink.pushCard(CoachCard(
                            title: "Joining Meeting",
                            bullets: [ev.title, "Opened meeting link directly."],
                            accentHex: "#10B981",
                            ttlSeconds: 4.5
                        ))
                        return .executed(usedNativeAX: false, summary: "Joined \(ev.title).")
                    }
                    return .failed(reason: "Could not open meeting URL for \(ev.title).")
                } else {
                    let launchStep = ActionStep(tool: "app.launch", arguments: ["app": .string("Calendar")])
                    let res = await inputDriver.executeSteps([launchStep], mode: mode)
                    return mapExecutorResult(res, summary: "Opened Calendar for \(ev.title) (no direct join link).")
                }
            }

            // Native AXPress first when clicking the center of a known AX button (never sends a second click if AX fails).
            if command.tool == "ui.click",
               let normPt = resolvedNormalizedPoint(for: command, in: world) {
                let candidateNode = command.nodeId.flatMap { world.node(id: $0) }
                    ?? world.nearestButton(to: normPt, maxDistance: 18)
                if let buttonNode = candidateNode, buttonNode.isButton && !buttonNode.isOCR {
                    let screenPoint = CoordinateSpaceMapper.toScreenPoint(normPt, in: world.windowBounds)
                    let ok = await inputDriver.performAXPress(at: screenPoint, expectedRole: buttonNode.role)
                    if ok {
                        usedAX = true
                        continue
                    } else {
                        return .failed(reason: "Native AXPress did not confirm on '\(buttonNode.name)'; no second click sent.")
                    }
                }
            }

            actionSteps.append(toActionStep(command: command, world: world))
        }

        if !actionSteps.isEmpty {
            let result = await inputDriver.executeSteps(actionSteps, mode: mode)
            return mapExecutorResult(result, summary: "Executed \(actionSteps.count) step(s).")
        }

        let summary = directSummaries.last ?? (usedAX ? "Executed native AXPress." : "Completed.")
        return .executed(usedNativeAX: usedAX, summary: summary)
    }

    private func validate(command: ActionCommand, profile: WorkspaceProfile) -> String? {
        let guiTools: Set<String> = [
            "ui.click", "ui.double_click", "ui.right_click", "ui.hover",
            "ui.drag", "ui.scroll", "ui.type_text", "ui.key_chord", "menu.click"
        ]
        if guiTools.contains(command.tool) && !profile.allowsGUIActuation {
            return "GUI actuation ('\(command.tool)') is disabled in profile '\(profile.name)'."
        }
        if command.tool.hasPrefix("mcp.") && !profile.allowedCapabilities.contains(.mcpTool) {
            return "MCP tools are disabled in profile '\(profile.name)'."
        }
        return nil
    }

    private func waitGraceWindow(graceMs: Int) async -> Bool {
        let deadline = Date().addingTimeInterval(Double(graceMs) / 1000.0)
        while Date() < deadline {
            if Task.isCancelled || inputDriver.isHumanTakeoverActive() {
                return true
            }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return Task.isCancelled || inputDriver.isHumanTakeoverActive()
    }

    private func previewHint(for command: ActionCommand, world: WorldState) -> SpeculativeHint? {
        let rect: NormalizedRect? = {
            if let nodeId = command.nodeId, let node = world.node(id: nodeId) {
                return node.normalizedRect
            }
            if let pt = command.normalizedPoint {
                return NormalizedRect(x: max(0, pt.x - 16), y: max(0, pt.y - 12), width: 32, height: 24)
            }
            return nil
        }()
        let label = command.nodeId.flatMap { world.node(id: $0)?.name }
            ?? command.arguments["app"]?.stringValue
            ?? command.tool
        return SpeculativeHint(previewText: label, nodeId: command.nodeId, normalizedRect: rect, colorHex: "#06B6D4")
    }

    private func resolvedNormalizedPoint(for command: ActionCommand, in world: WorldState) -> NormalizedPoint? {
        if let pt = command.normalizedPoint {
            return pt
        }
        if let nodeId = command.nodeId, let node = world.node(id: nodeId) {
            return node.normalizedRect.center
        }
        return nil
    }

    private func toActionStep(command: ActionCommand, world: WorldState) -> ActionStep {
        var args = command.arguments
        if command.tool == "ui.click" || command.tool == "ui.double_click" || command.tool == "ui.right_click" || command.tool == "ui.hover",
           let pt = resolvedNormalizedPoint(for: command, in: world),
           args["x"] == nil {
            let screenPt = CoordinateSpaceMapper.toScreenPoint(pt, in: world.windowBounds)
            args["x"] = .number(screenPt.x)
            args["y"] = .number(screenPt.y)
        }
        let bounds = command.nodeId.flatMap { world.node(id: $0)?.screenBounds }
        return ActionStep(tool: command.tool, nodeId: command.nodeId, expectedBounds: bounds, arguments: args)
    }

    private func mapExecutorResult(_ result: ActionExecutionResult, summary: String) -> ActionPipelineOutcome {
        switch result {
        case .executed:
            return .executed(usedNativeAX: false, summary: summary)
        case .yieldedToHuman, .aborted:
            return .yieldedToHuman
        case .staleTarget(let nodeId):
            return .targetMoved(reason: "Target \(nodeId) shifted or disappeared before execution.")
        case .blocked(let reason):
            return .blocked(reason: reason)
        case .failed(let reason):
            return .failed(reason: reason)
        }
    }
}
