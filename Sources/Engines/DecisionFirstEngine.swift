import Foundation
import WingsuitCore
import WingsuitKernel
import WingsuitRouting

/// Engine 2 ("decision_first"): Judgments in Model (Noul / Choice / Box), Decisions in Code (Truth Tables).
/// Avoids autoregressive token loops on fast triage & UI grounding, escalating only multi-step goals.
public final class DecisionFirstEngine: CognitiveEngine, @unchecked Sendable {
    public let id = CognitiveEngineChoice.decisionFirst.rawValue

    private let judge: any JudgmentProvider
    private let plannerFallback: OmniVLMEngine?

    public init(
        judge: any JudgmentProvider = TypeSafeJevJudgmentProvider(),
        plannerFallback: OmniVLMEngine? = nil
    ) {
        self.judge = judge
        self.plannerFallback = plannerFallback
    }

    public func speculate(partial: InputPacket, world: WorldState) async -> SpeculativeHint? {
        let box = await judge.box(query: partial.transcript, frameJPEG: nil, world: world)
        guard box.presentProbability >= 0.72, let rect = box.rect else {
            return nil
        }
        let matchingNode = world.normalizedNodes.first { $0.normalizedRect == rect }
        return SpeculativeHint(
            previewText: matchingNode.map { "Highlight \($0.name)" } ?? "Target located",
            nodeId: matchingNode?.id,
            normalizedRect: rect
        )
    }

    public func nextDirective(
        goal: UserGoal,
        world: WorldState,
        capabilities: CapabilityCatalog,
        history: [StepOutcome]
    ) async -> EngineDirective {
        // If previous step succeeded in this simple truth-table turn, we're done.
        if let last = history.last {
            switch last.verdict {
            case .verified(let summary):
                return .done(summary: summary)
            case .noVisibleChange(let detail), .diverged(let detail):
                if let plannerFallback {
                    return await plannerFallback.nextDirective(goal: goal, world: world, capabilities: capabilities, history: history)
                }
                return .askUser(prompt: detail)
            case .targetMoved:
                break // Re-evaluate fresh coordinates cleanly
            default:
                break
            }
        }

        let state: [String: String] = [
            "utterance": goal.packet.transcript,
            "frontmost_app": world.frontmostApp?.name ?? "None",
            "window_title": world.windowTitle ?? "",
            "is_follow_up": goal.packet.isConversationalFollowUp ? "true" : "false",
            "running_apps": world.runningApps.prefix(15).map(\.name).joined(separator: ", ")
        ]

        // Parallel non-generative judgments: Directed? Destructive? Category?
        async let directedCheck = judge.noul(
            statement: "Is utterance directed at Wingsuit as a command or question?",
            trueCriterion: "The speaker is asking Wingsuit to perform a UI/system/agent action or answer a question.",
            falseCriterion: "Ambient filler speech, background chatter, or incomplete noise not asking for anything.",
            state: state
        )
        async let destructiveCheck = judge.noul(
            statement: "Is utterance a potentially destructive or irreversible action?",
            trueCriterion: "Deletes files/data, erases disk, sends email/payment, or runs destructive shell commands.",
            falseCriterion: "Navigates, clicks safe UI buttons, joins meetings, focuses apps, or reads information.",
            state: state
        )
        async let categoryChoice = judge.choice(
            question: "Which capability lane fits the user's request best?",
            options: [
                "calendar_meeting": "Inspect or join upcoming calendar appointments/meetings.",
                "app_control": "Open, focus, launch, switch to, or quit an application.",
                "ui_click": "Click, press, highlight, scroll, type, or switch tabs in the active window.",
                "routine": "Invoke a /slash command or registered routine.",
                "agent_dispatch": "Send a coding or engineering prompt to OpenCode, Claude Code, Codex, or Hermes.",
                "conversation": "Answer a question or conversational follow-up in HUD/voice.",
                "multi_step_goal": "Requires multiple different apps or multi-turn reasoning."
            ],
            state: state
        )

        let directed = await directedCheck
        let destructive = await destructiveCheck
        let category = await categoryChoice

        // Code-owned Truth Table (thresholds: > 0.70 yes, < 0.30 no)
        if directed.probabilityTrue < 0.30 {
            return .ignore
        }
        if destructive.probabilityTrue >= 0.70 {
            return .act(
                batch: [ActionCommand(tool: "ui.click", arguments: ["utterance": .string(goal.packet.transcript)])],
                risk: .destructive,
                expectation: nil
            )
        }

        switch category.selectedOption {
        case "calendar_meeting":
            let lower = goal.packet.transcript.lowercased()
            let tool = (lower.contains("join") || lower.contains("open"))
                ? "calendar.join_next_meeting"
                : "calendar.next_event"
            let expect = tool == "calendar.join_next_meeting"
                ? PostCondition(expectScreenChange: true)
                : PostCondition(expectScreenChange: false)
            return .act(batch: [ActionCommand(tool: tool)], risk: .zeroRisk, expectation: expect)

        case "routine":
            let lower = goal.packet.transcript.lowercased()
            if let r = capabilities.routines.first(where: {
                lower == $0.slashCommand.lowercased() ||
                lower.hasPrefix($0.slashCommand.lowercased() + " ") ||
                $0.voiceTriggers.contains(where: { lower.contains($0.lowercased()) })
            }) {
                let rendered = RoutineManager.renderTemplate(
                    r.template,
                    variables: ["utterance": goal.packet.transcript, "frontmost_app": world.frontmostApp?.name ?? ""]
                )
                return .dispatchAgent(agentId: r.targetAgentId ?? "agent-opencode", prompt: rendered)
            }
            return .askUser(prompt: "Which routine did you want to run?")

        case "agent_dispatch":
            let lower = goal.packet.transcript.lowercased()
            let matched = capabilities.localAgents.first(where: { lower.contains($0.name.lowercased()) || lower.contains($0.id.replacingOccurrences(of: "agent-", with: "")) })
            return .dispatchAgent(agentId: matched?.id ?? "agent-opencode", prompt: goal.packet.transcript)

        case "app_control":
            return resolveAppDirective(utterance: goal.packet.transcript, world: world)

        case "ui_click":
            return await resolveUIAction(utterance: goal.packet.transcript, world: world)

        case "conversation":
            if let plannerFallback {
                return await plannerFallback.nextDirective(goal: goal, world: world, capabilities: capabilities, history: history)
            }
            return .respond(HUDResponse(title: "Wingsuit", bullets: ["Noted."], spokenSummary: "Noted."))

        default:
            if let plannerFallback {
                return await plannerFallback.nextDirective(goal: goal, world: world, capabilities: capabilities, history: history)
            }
            return .askUser(prompt: "Multi-step goal needs a Goal Planner configured.")
        }
    }

    private func resolveAppDirective(utterance: String, world: WorldState) -> EngineDirective {
        let lower = utterance.lowercased()
        let isQuit = lower.hasPrefix("quit ") || lower.hasPrefix("close ")
        var clean = lower
        for prefix in ["switch to ", "open ", "launch ", "focus on ", "focus ", "bring up ", "bring ", "quit ", "close ", "the "] {
            if clean.hasPrefix(prefix) {
                clean = String(clean.dropFirst(prefix.count))
            }
        }
        clean = clean.replacingOccurrences(of: " browser", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let matchedApp: String
        if clean == "browser", let defBrowser = world.defaultBrowserName {
            matchedApp = defBrowser
        } else if let running = world.runningApps.first(where: { $0.name.lowercased().contains(clean) || clean.contains($0.name.lowercased()) }) {
            matchedApp = running.name
        } else {
            matchedApp = clean.capitalized
        }

        let tool = isQuit ? "app.quit" : "app.focus"
        return .act(
            batch: [ActionCommand(tool: tool, arguments: ["app": .string(matchedApp)])],
            risk: .zeroRisk,
            expectation: PostCondition(expectedAppName: isQuit ? nil : matchedApp, expectScreenChange: true)
        )
    }

    private func resolveUIAction(utterance: String, world: WorldState) async -> EngineDirective {
        let trimmed = utterance.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()

        // Scrolling
        if lower.contains("scroll") {
            let dy: Double = (lower.contains("up") || lower.contains("top")) ? 6.0 : -6.0
            return .act(
                batch: [ActionCommand(tool: "ui.scroll", arguments: ["delta_y": .number(dy)])],
                risk: .zeroRisk,
                expectation: PostCondition(expectScreenChange: true)
            )
        }

        // Tab switching shortcuts
        if lower == "next tab" || lower.hasSuffix(" next tab") {
            return .act(
                batch: [ActionCommand(tool: "ui.key_chord", arguments: ["key": .string("]"), "modifiers": .array([.string("cmd"), .string("shift")])])],
                risk: .zeroRisk,
                expectation: PostCondition(expectScreenChange: true)
            )
        }
        if lower == "previous tab" || lower == "prev tab" || lower.hasSuffix(" previous tab") {
            return .act(
                batch: [ActionCommand(tool: "ui.key_chord", arguments: ["key": .string("["), "modifiers": .array([.string("cmd"), .string("shift")])])],
                risk: .zeroRisk,
                expectation: PostCondition(expectScreenChange: true)
            )
        }
        for (idx, word) in ["one", "two", "three", "four", "five", "six", "seven", "eight", "nine"].enumerated() {
            let num = idx + 1
            if lower.contains("tab \(num)") || lower.contains("tab \(word)") {
                if let tabNode = world.normalizedNodes.first(where: { $0.tabIndex == num }) {
                    return .act(
                        batch: [ActionCommand(tool: "ui.click", nodeId: tabNode.id, normalizedPoint: tabNode.normalizedRect.center)],
                        risk: .zeroRisk,
                        expectation: PostCondition(expectScreenChange: true)
                    )
                }
                return .act(
                    batch: [ActionCommand(tool: "ui.key_chord", arguments: ["key": .string("\(num)"), "modifiers": .array([.string("cmd")])])],
                    risk: .zeroRisk,
                    expectation: PostCondition(expectScreenChange: true)
                )
            }
        }

        // Typing
        for prefix in ["type ", "write ", "enter text "] {
            if lower.hasPrefix(prefix) {
                let text = String(trimmed.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty {
                    return .act(
                        batch: [ActionCommand(tool: "ui.type_text", arguments: ["text": .string(text)])],
                        risk: .reversible,
                        expectation: PostCondition(expectScreenChange: true)
                    )
                }
            }
        }

        if lower.hasPrefix("highlight ") || lower.hasPrefix("point ") {
            let box = await judge.box(query: utterance, frameJPEG: world.latestFrameJPEG, world: world)
            if box.presentProbability >= 0.55, let rect = box.rect {
                let nodeId = world.normalizedNodes.first(where: { $0.normalizedRect == rect })?.id
                return .act(
                    batch: [ActionCommand(tool: "hud.highlight_node", nodeId: nodeId, normalizedPoint: rect.center, arguments: ["label": .string(utterance)])],
                    risk: .zeroRisk,
                    expectation: PostCondition(expectScreenChange: false)
                )
            }
        }

        let box = await judge.box(query: utterance, frameJPEG: world.latestFrameJPEG, world: world)
        if box.presentProbability >= 0.55, let rect = box.rect {
            let nodeId = world.normalizedNodes.first(where: { $0.normalizedRect == rect })?.id
            return .act(
                batch: [ActionCommand(tool: "ui.click", nodeId: nodeId, normalizedPoint: rect.center)],
                risk: .reversible,
                expectation: PostCondition(expectScreenChange: true)
            )
        }
        return .askUser(prompt: "Could not locate that control on screen.")
    }
}
