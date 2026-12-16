import Foundation
import WingsuitCore

public enum IntentLane: Sendable, Equatable {
    case uiPilot(utterance: String)
    case agentDispatch(agentId: String, prompt: String)
    case routine(RoutineManifest, renderedPrompt: String)
    case modeHandoff(modeId: String)
    case hudAnswer(prompt: String)
    case ignore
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

    /// Extracts a wake-addressed assistant query (`"Hey Wingsuit ..."`, `"OK Wingsuit ..."`, `"Ask Wingsuit ..."`, `"Wingsuit, ..."`)
    /// while preserving reserved control/override phrases (`"wingsuit stop"`, `"wingsuit resume"`, `"wingsuit online"`, `"wingsuit command"`).
    public static func extractWakeQuery(from utterance: String) -> String? {
        let trimmed = utterance.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lower = trimmed.lowercased()

        let reservedAfterWake = [
            "stop", "pause", "mute", "off", "stand down", "abort", "cancel",
            "resume", "online", "wake up", "back", "on", "command", "end command"
        ]

        let wakePrefixes = ["hey wingsuit", "ok wingsuit", "okay wingsuit", "ask wingsuit", "wingsuit"]
        for prefix in wakePrefixes {
            guard lower.hasPrefix(prefix) else { continue }
            let remainderStart = trimmed.index(trimmed.startIndex, offsetBy: prefix.count)
            if remainderStart < trimmed.endIndex {
                let nextChar = trimmed[remainderStart]
                guard nextChar.isWhitespace || nextChar == "," || nextChar == ":" || nextChar == "." else {
                    continue
                }
            }
            let rest = String(trimmed[remainderStart...])
                .trimmingCharacters(in: CharacterSet(charactersIn: ",:. \t\n\r"))
            guard !rest.isEmpty else { return nil }
            let restLower = rest.lowercased()
            if reservedAfterWake.contains(where: { restLower == $0 || restLower.hasPrefix($0 + " ") }) {
                return nil
            }
            return rest
        }
        return nil
    }

    public func classify(
        utterance: String,
        activeAppName: String,
        contextVariables: [String: String],
        desktopContext: DesktopContext? = nil
    ) async -> IntentLane {
        let trimmed = utterance.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()

        // 0. Wake-addressed queries ("Hey Wingsuit ...", "Wingsuit, ...")
        if let wakeQuery = Self.extractWakeQuery(from: trimmed) {
            if let coreLane = classifyDeterministicCore(
                trimmed: wakeQuery,
                lower: wakeQuery.lowercased(),
                contextVariables: contextVariables,
                desktopContext: desktopContext
            ) {
                return coreLane
            }
            return .hudAnswer(prompt: wakeQuery)
        }

        if let coreLane = classifyDeterministicCore(
            trimmed: trimmed,
            lower: lower,
            contextVariables: contextVariables,
            desktopContext: desktopContext
        ) {
            return coreLane
        }

        // 5. On-device Apple FoundationModels intent classification when available
        let agentIds = providerManager.profiles(in: .localCodingAgents).map(\.id)
        let routineSummaries = routineManager.allRoutines().map { "\($0.id): \($0.name)" }
        let modeIds = modeManager.allModes().map(\.id)
        let openApps = desktopContext?.runningApps.map(\.name) ?? []

        if let classified = await appleIntelligence.classifyIntent(
            utterance: trimmed,
            activeApp: activeAppName,
            openApps: openApps,
            availableAgents: agentIds,
            routineSummaries: routineSummaries,
            modeIds: modeIds
        ) {
            switch classified.lane {
            case "agent_dispatch":
                // Safety gate: unaddressed speech without an explicit agent prefix/routine must never auto-invoke CLI agents.
                return .ignore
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
            case "ignore", "noop":
                return .ignore
            default:
                break
            }
        }

        return .uiPilot(utterance: trimmed)
    }

    private func classifyDeterministicCore(
        trimmed: String,
        lower: String,
        contextVariables: [String: String],
        desktopContext: DesktopContext?
    ) -> IntentLane? {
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

        // 4. Deterministic UI & app-control action verbs stay directly on the fast ui_pilot path (0ms)
        let uiVerbs = [
            "click ", "tap ", "press ", "hit ", "hover ", "move to ", "point at ",
            "highlight ", "focus ", "open ", "launch ", "start ", "run ", "switch ", "switched ",
            "bring ", "activate ", "go to ", "show ", "hide ", "minimize", "close ",
            "quit ", "exit ", "terminate ", "type ", "write ", "enter text ", "scroll ", "select ", "select all",
            "locate ", "find ", "drag ", "tile ", "snap ", "maximize", "center window", "move window",
            "volume ", "turn up", "turn down", "mute", "unmute", "louder", "quieter",
            "next track", "next song", "previous track", "previous song", "menu ",
            "double click", "double-click", "right click", "right-click",
            "new tab", "new window", "close tab", "next tab", "previous tab", "go back", "go forward",
            "refresh", "reload", "full screen", "fullscreen", "open settings", "preferences",
            "copy ", "paste ", "cut", "undo", "redo", "save", "read clipboard", "what's in clipboard",
            "zoom in", "zoom out", "reset zoom", "page up", "page down",
            "play", "pause", "search for ", "google ",
            "in the browser", "in vivaldi", "in safari", "in chrome", "in arc", "in terminal",
            "let's go look at", "let's look at", "lets look at",
            "look at ", "let's switch to", "let's open", "take me to", "pull up",
            "go look at", "switch back", "last app", "previous app",
            "last application", "previous window", "last window"
        ]
        let cleanedForPilot = System1Router.stripConversationalLeadIn(trimmed).lowercased()
        if uiVerbs.contains(where: { lower.hasPrefix($0) || cleanedForPilot.hasPrefix($0) || (lower.contains($0) && $0.contains("tab")) }) ||
            lower.contains("tab switch") ||
            lower.contains("switch tab") ||
            lower.contains("into focus") ||
            lower.contains("to focus") ||
            lower.contains("to front") ||
            lower.contains("to the front") {
            return .uiPilot(utterance: trimmed)
        }

        let wordCount = cleanedForPilot.split(whereSeparator: \.isWhitespace).count
        if wordCount <= 3 {
            let norm = DesktopContext.phoneticNormalizeAppQuery(cleanedForPilot).lowercased()
            if desktopContext?.resolveRunningApp(matching: cleanedForPilot) != nil ||
                ["browser", "web browser", "default browser"].contains(norm) {
                return .uiPilot(utterance: trimmed)
            }
        }

        return nil
    }
}
