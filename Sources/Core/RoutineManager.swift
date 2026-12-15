import Foundation
import os
import Yams

public enum RoutineTargetKind: String, Codable, Sendable, CaseIterable, Identifiable {
    case agentDispatch = "agent_dispatch"
    case shellScript = "shell_script"
    case mcpTool = "mcp_tool"
    case modeHandoff = "mode_handoff"
    case uiPrompt = "ui_prompt"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .agentDispatch: return "Agent Dispatch"
        case .shellScript: return "Shell / Script Routine"
        case .mcpTool: return "MCP Tool Call"
        case .modeHandoff: return "Mode Handoff"
        case .uiPrompt: return "UI Pilot Prompt"
        }
    }
}

public struct RoutineManifest: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var enabled: Bool
    public var slashCommand: String
    public var voiceTriggers: [String]
    public var targetKind: RoutineTargetKind
    public var targetAgentId: String?
    public var modeHandoffId: String?
    public var mcpServerName: String?
    public var mcpToolName: String?
    public var shellCommand: String?
    public var template: String
    public var contextVariables: [String]

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case enabled
        case slashCommand = "slash_command"
        case voiceTriggers = "voice_triggers"
        case targetKind = "target_kind"
        case targetAgentId = "target_agent_id"
        case modeHandoffId = "mode_handoff_id"
        case mcpServerName = "mcp_server_name"
        case mcpToolName = "mcp_tool_name"
        case shellCommand = "shell_command"
        case template
        case contextVariables = "context_variables"
    }

    public init(
        id: String,
        name: String,
        enabled: Bool = true,
        slashCommand: String,
        voiceTriggers: [String] = [],
        targetKind: RoutineTargetKind = .agentDispatch,
        targetAgentId: String? = "agent-opencode",
        modeHandoffId: String? = nil,
        mcpServerName: String? = nil,
        mcpToolName: String? = nil,
        shellCommand: String? = nil,
        template: String,
        contextVariables: [String] = []
    ) {
        self.id = id
        self.name = name
        self.enabled = enabled
        self.slashCommand = slashCommand
        self.voiceTriggers = voiceTriggers
        self.targetKind = targetKind
        self.targetAgentId = targetAgentId
        self.modeHandoffId = modeHandoffId
        self.mcpServerName = mcpServerName
        self.mcpToolName = mcpToolName
        self.shellCommand = shellCommand
        self.template = template
        self.contextVariables = contextVariables
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.name = try c.decode(String.self, forKey: .name)
        self.enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        self.slashCommand = try c.decodeIfPresent(String.self, forKey: .slashCommand) ?? "/\(self.id)"
        self.voiceTriggers = try c.decodeIfPresent([String].self, forKey: .voiceTriggers) ?? []
        self.targetKind = try c.decodeIfPresent(RoutineTargetKind.self, forKey: .targetKind) ?? .agentDispatch
        self.targetAgentId = try c.decodeIfPresent(String.self, forKey: .targetAgentId)
        self.modeHandoffId = try c.decodeIfPresent(String.self, forKey: .modeHandoffId)
        self.mcpServerName = try c.decodeIfPresent(String.self, forKey: .mcpServerName)
        self.mcpToolName = try c.decodeIfPresent(String.self, forKey: .mcpToolName)
        self.shellCommand = try c.decodeIfPresent(String.self, forKey: .shellCommand)
        self.template = try c.decodeIfPresent(String.self, forKey: .template) ?? ""
        self.contextVariables = try c.decodeIfPresent([String].self, forKey: .contextVariables) ?? []
    }
}

public enum RoutineManagerError: Error, LocalizedError, Sendable {
    case invalidRoutineId(String)
    case routineNotFound(String)

    public var errorDescription: String? {
        switch self {
        case .invalidRoutineId(let id): return "Invalid routine id '\(id)'."
        case .routineNotFound(let id): return "Routine '\(id)' not found."
        }
    }
}

/// Loads, seeds, saves, deletes, matches, and renders reusable Wingsuit routines (`~/.config/wingsuit/routines/*.yaml`).
public final class RoutineManager: @unchecked Sendable {
    public let routinesDirectory: URL
    private let lock = OSAllocatedUnfairLock<[String: RoutineManifest]>(initialState: [:])

    public init(routinesDirectory: URL = WingsuitConfig.routinesDirectory) {
        self.routinesDirectory = routinesDirectory
        loadOrSeed()
    }

    public static func defaultRoutines() -> [RoutineManifest] {
        [
            RoutineManifest(
                id: "review-pr",
                name: "Review Current PR in Arc",
                enabled: true,
                slashCommand: "/review-pr",
                voiceTriggers: ["review pr", "check pr", "review current pr"],
                targetKind: .agentDispatch,
                targetAgentId: "agent-opencode",
                modeHandoffId: nil,
                template: "Analyze the active pull request at {{active_url}}. Read the visible PR diff, summarize changes, verify test coverage, and flag any architecture concerns.",
                contextVariables: ["active_url", "selected_text", "ax_summary"]
            ),
            RoutineManifest(
                id: "fix-build",
                name: "Send Terminal Error to OpenCode",
                enabled: true,
                slashCommand: "/fix-build",
                voiceTriggers: ["fix build", "fix error", "debug this error"],
                targetKind: .agentDispatch,
                targetAgentId: "agent-opencode",
                modeHandoffId: nil,
                template: "Diagnose and fix this build/runtime error from {{frontmost_bundle_id}}:\n\n{{selected_text}}\n\nVisible window summary:\n{{ax_summary}}",
                contextVariables: ["selected_text", "ax_summary", "frontmost_bundle_id"]
            ),
            RoutineManifest(
                id: "coach-call",
                name: "Switch to Stealth Call Coach",
                enabled: true,
                slashCommand: "/coach-call",
                voiceTriggers: ["coach call", "coach me on this call", "interview mode"],
                targetKind: .modeHandoff,
                targetAgentId: nil,
                modeHandoffId: "hex-coach",
                template: "Activating Stealth Call Coach mode (screen-share invisible).",
                contextVariables: []
            )
        ]
    }

    public func loadOrSeed() {
        let fm = FileManager.default
        try? fm.createDirectory(at: routinesDirectory, withIntermediateDirectories: true)
        let files = (try? fm.contentsOfDirectory(at: routinesDirectory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        let yamlFiles = files.filter { ["yaml", "yml"].contains($0.pathExtension.lowercased()) }

        if yamlFiles.isEmpty {
            for routine in Self.defaultRoutines() {
                _ = try? upsertRoutine(routine)
            }
            return
        }

        let decoder = YAMLDecoder()
        var map: [String: RoutineManifest] = [:]
        for file in yamlFiles {
            if let text = try? String(contentsOf: file, encoding: .utf8),
               let parsed = try? decoder.decode(RoutineManifest.self, from: text) {
                map[parsed.id] = parsed
            }
        }
        let snapshot = map
        lock.withLock { $0 = snapshot }
    }

    public func allRoutines() -> [RoutineManifest] {
        lock.withLock { $0.values.sorted { $0.slashCommand < $1.slashCommand } }
    }

    public func routine(id: String) -> RoutineManifest? {
        lock.withLock { $0[id] }
    }

    @discardableResult
    public func upsertRoutine(_ routine: RoutineManifest) throws -> RoutineManifest {
        let trimmed = routine.id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.range(of: "^[a-zA-Z0-9_-]+$", options: .regularExpression) != nil else {
            throw RoutineManagerError.invalidRoutineId(routine.id)
        }
        var copy = routine
        copy.id = trimmed
        let encoder = YAMLEncoder()
        let yaml = try encoder.encode(copy)
        try FileManager.default.createDirectory(at: routinesDirectory, withIntermediateDirectories: true)
        let url = routinesDirectory.appendingPathComponent("\(trimmed).yaml")
        try yaml.write(to: url, atomically: true, encoding: .utf8)

        let stored = copy
        lock.withLock { $0[trimmed] = stored }
        return stored
    }

    public func deleteRoutine(id: String) throws {
        let url = routinesDirectory.appendingPathComponent("\(id).yaml")
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
        let removed = lock.withLock { $0.removeValue(forKey: id) }
        if removed == nil {
            throw RoutineManagerError.routineNotFound(id)
        }
    }

    /// Matches an utterance against slash commands (`/review-pr ...`) or voice trigger phrases.
    public func match(utterance: String) -> (routine: RoutineManifest, remainder: String)? {
        let trimmed = utterance.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        let active = allRoutines().filter(\.enabled)

        // 1. Slash command prefix match
        for routine in active {
            let cmd = routine.slashCommand.lowercased()
            if !cmd.isEmpty, lower == cmd || lower.hasPrefix(cmd + " ") {
                let remainder = String(trimmed.dropFirst(cmd.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                return (routine, remainder)
            }
        }

        // 2. Voice trigger phrase match
        for routine in active {
            for trigger in routine.voiceTriggers {
                let normTrigger = trigger.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if !normTrigger.isEmpty && (lower == normTrigger || lower.hasPrefix(normTrigger + " ") || lower.contains(normTrigger)) {
                    let remainder = lower == normTrigger ? "" : trimmed
                    return (routine, remainder)
                }
            }
        }

        return nil
    }

    /// Interpolates `{{variable}}` placeholders in a routine's template.
    public static func renderTemplate(_ template: String, variables: [String: String]) -> String {
        var result = template
        for (key, value) in variables {
            result = result.replacingOccurrences(of: "{{\(key)}}", with: value)
        }
        return result
    }
}
