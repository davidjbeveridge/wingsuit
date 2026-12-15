import Foundation
import WingsuitCore

public enum IntentLane: Sendable, Equatable {
    case uiPilot(utterance: String)
    case agentDispatch(agentId: String, prompt: String)
    case routine(RoutineManifest, renderedPrompt: String)
    case modeHandoff(modeId: String)
    case hudAnswer(prompt: String)
}

/// Always-On Auto Intent Router classifying utterances into `ui_pilot`, `agent_dispatch`,
/// `routine`, `mode_handoff`, or `hud_answer`.
public final class AutoIntentRouter: @unchecked Sendable {
    private let routineManager: RoutineManager
    private let modeManager: ModeManager
    private let providerManager: ProviderManager
    private let appleIntelligence: AppleIntelligenceClient

    public init(
        routineManager: RoutineManager,
        modeManager: ModeManager,
        providerManager: ProviderManager,
        appleIntelligence: AppleIntelligenceClient
    ) {
        self.routineManager = routineManager
        self.modeManager = modeManager
        self.providerManager = providerManager
        self.appleIntelligence = appleIntelligence
    }

    public func classify(
        utterance: String,
        activeAppName: String,
        contextVariables: [String: String]
    ) async -> IntentLane {
        let trimmed = utterance.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()

        // 1. Explicit Routine slash command or voice trigger phrase
        if let matched = routineManager.match(utterance: trimmed) {
            if matched.routine.targetKind == .modeHandoff, let modeId = matched.routine.modeHandoffId {
                return .modeHandoff(modeId: modeId)
            }
            var vars = contextVariables
            vars["utterance"] = matched.remainder.isEmpty ? trimmed : matched.remainder
            let rendered = RoutineManager.renderTemplate(matched.routine.template, variables: vars)
            return .routine(matched.routine, renderedPrompt: rendered)
        }

        // 2. Explicit Mode Handoff keywords
        if lower.contains("coach me") || lower.contains("interview mode") || lower.contains("switch to coach") {
            if modeManager.mode(id: "hex-coach") != nil {
                return .modeHandoff(modeId: "hex-coach")
            }
        }
        if lower.contains("annotate this") || lower.contains("annotation mode") || lower.contains("annotation pipe") {
            if modeManager.mode(id: "annotation-pipe") != nil {
                return .modeHandoff(modeId: "annotation-pipe")
            }
        }
        if lower.contains("hands-free voice") || lower.contains("continuous voice") {
            if modeManager.mode(id: "continuous-voice") != nil {
                return .modeHandoff(modeId: "continuous-voice")
            }
        }

        // 3. Explicit Coding Agent prefixes ("ask claude ...", "send to opencode ...", "codex ...", "hermes ...")
        let agentPrefixes: [(prefix: String, agentId: String)] = [
            ("ask claude", "agent-claude-code"),
            ("claude ", "agent-claude-code"),
            ("send to opencode", "agent-opencode"),
            ("ask opencode", "agent-opencode"),
            ("opencode ", "agent-opencode"),
            ("ask codex", "agent-codex"),
            ("codex ", "agent-codex"),
            ("ask hermes", "agent-hermes"),
            ("hermes ", "agent-hermes")
        ]
        for entry in agentPrefixes where lower.hasPrefix(entry.prefix) {
            let prompt = String(trimmed.dropFirst(entry.prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            return .agentDispatch(agentId: entry.agentId, prompt: prompt.isEmpty ? trimmed : prompt)
        }

        // 4. Deterministic UI action verbs stay directly on the fast ui_pilot path
        let uiVerbs = ["click ", "tap ", "press ", "hover ", "highlight ", "focus ", "open ", "type ", "scroll ", "select ", "double click", "right click"]
        if uiVerbs.contains(where: { lower.hasPrefix($0) }) {
            return .uiPilot(utterance: trimmed)
        }

        // 5. On-device Apple FoundationModels intent classification when available
        let agentIds = providerManager.profiles(in: .localCodingAgents).map(\.id)
        let routineSummaries = routineManager.allRoutines().map { "\($0.id): \($0.name)" }
        let modeIds = modeManager.allModes().map(\.id)

        if let classified = await appleIntelligence.classifyIntent(
            utterance: trimmed,
            activeApp: activeAppName,
            availableAgents: agentIds,
            routineSummaries: routineSummaries,
            modeIds: modeIds
        ) {
            switch classified.lane {
            case "agent_dispatch":
                let target = classified.targetAgentId ?? "agent-opencode"
                return .agentDispatch(agentId: target, prompt: trimmed)
            case "mode_handoff":
                if let mId = classified.modeId, modeManager.mode(id: mId) != nil {
                    return .modeHandoff(modeId: mId)
                }
            case "routine":
                if let rId = classified.routineId, let r = routineManager.routine(id: rId) {
                    let rendered = RoutineManager.renderTemplate(r.template, variables: contextVariables)
                    return .routine(r, renderedPrompt: rendered)
                }
            case "hud_answer":
                return .hudAnswer(prompt: trimmed)
            default:
                break
            }
        }

        return .uiPilot(utterance: trimmed)
    }
}
