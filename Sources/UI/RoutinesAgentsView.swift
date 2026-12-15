import SwiftUI
import WingsuitCore

@MainActor
public final class RoutinesAgentsViewModel: ObservableObject {
    @Published public var routines: [RoutineManifest] = []
    @Published public var selectedRoutineId: String?
    @Published public var draft: RoutineManifest = RoutineManifest(
        id: "new-routine",
        name: "New Routine",
        slashCommand: "/new-routine",
        voiceTriggers: [],
        targetKind: .agentDispatch,
        targetAgentId: "agent-opencode",
        template: "",
        contextVariables: ["active_url", "selected_text", "ax_summary"]
    )
    @Published public var voiceTriggersCSV: String = ""
    @Published public var searchQuery: String = ""
    @Published public var agents: [LocalAgentStatus] = []
    @Published public var modes: [ModeManifest] = []
    @Published public var isNewDraft: Bool = false
    @Published public var bannerMessage: String?
    @Published public var bannerIsError: Bool = false

    public let routineManager: RoutineManager
    public let providerManager: ProviderManager
    public let modeManager: ModeManager
    public let onTestRoutine: (RoutineManifest) -> Void

    public static let availableContextVariables: [String] = [
        "active_url", "selected_text", "ax_summary", "screenshot_path", "frontmost_app"
    ]

    public init(
        routineManager: RoutineManager,
        providerManager: ProviderManager,
        modeManager: ModeManager,
        onTestRoutine: @escaping (RoutineManifest) -> Void = { _ in }
    ) {
        self.routineManager = routineManager
        self.providerManager = providerManager
        self.modeManager = modeManager
        self.onTestRoutine = onTestRoutine
    }

    public func reload(selectId: String? = nil) {
        routines = routineManager.allRoutines()
        modes = modeManager.allModes()
        let targetId = selectId ?? selectedRoutineId ?? routines.first?.id
        if let targetId, let found = routines.first(where: { $0.id == targetId }) {
            select(routine: found)
        }
        refreshAgentsAsync()
    }

    public func refreshAgentsAsync() {
        Task { @MainActor [weak self, providerManager] in
            let report = await providerManager.probeLocalServersAndAgents()
            self?.agents = report.localAgents
        }
    }

    public func select(routine: RoutineManifest) {
        selectedRoutineId = routine.id
        draft = routine
        voiceTriggersCSV = routine.voiceTriggers.joined(separator: ", ")
        isNewDraft = false
    }

    public func startNewRoutine() {
        let suffix = Int(Date().timeIntervalSince1970) % 10_000
        let newId = "routine-\(suffix)"
        selectedRoutineId = nil
        draft = RoutineManifest(
            id: newId,
            name: "Custom Routine",
            enabled: true,
            slashCommand: "/\(newId)",
            voiceTriggers: ["run \(newId)"],
            targetKind: .agentDispatch,
            targetAgentId: "agent-opencode",
            template: "Examine {{frontmost_app}} and handle the active task:\n{{selected_text}}",
            contextVariables: ["selected_text", "ax_summary"]
        )
        voiceTriggersCSV = draft.voiceTriggers.joined(separator: ", ")
        isNewDraft = true
    }

    public func saveDraft() {
        var prepared = draft
        let cleanId = prepared.id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanId.isEmpty else {
            bannerIsError = true
            bannerMessage = "Routine ID is required."
            return
        }
        prepared.id = cleanId
        if !prepared.slashCommand.hasPrefix("/") {
            prepared.slashCommand = "/" + prepared.slashCommand
        }
        prepared.voiceTriggers = voiceTriggersCSV
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        do {
            try routineManager.upsertRoutine(prepared)
            bannerIsError = false
            bannerMessage = "Saved routine '\(prepared.name)' (\(prepared.slashCommand))."
            isNewDraft = false
            reload(selectId: prepared.id)
        } catch {
            bannerIsError = true
            bannerMessage = "Save failed: \(error.localizedDescription)"
        }
    }

    public func deleteSelected() {
        guard !isNewDraft, let id = selectedRoutineId else { return }
        do {
            try routineManager.deleteRoutine(id: id)
            selectedRoutineId = nil
            bannerIsError = false
            bannerMessage = "Deleted routine '\(id)'."
            reload()
        } catch {
            bannerIsError = true
            bannerMessage = "Delete failed: \(error.localizedDescription)"
        }
    }

    public func toggleContextVariable(_ variable: String) {
        if let idx = draft.contextVariables.firstIndex(of: variable) {
            draft.contextVariables.remove(at: idx)
        } else {
            draft.contextVariables.append(variable)
            if !draft.template.contains("{{\(variable)}}") {
                if !draft.template.isEmpty && !draft.template.hasSuffix("\n") {
                    draft.template += "\n"
                }
                draft.template += "{{\(variable)}}"
            }
        }
    }

    public func filteredRoutines() -> [RoutineManifest] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return routines }
        return routines.filter {
            $0.name.lowercased().contains(q)
                || $0.slashCommand.lowercased().contains(q)
                || $0.voiceTriggers.contains(where: { $0.lowercased().contains(q) })
        }
    }
}

public struct RoutinesAgentsView: View {
    @ObservedObject public var viewModel: RoutinesAgentsViewModel

    public init(viewModel: RoutinesAgentsViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Top Always-On Auto Router Banner (Mockup 2)
            autoRouterBanner

            if let msg = viewModel.bannerMessage {
                HStack(spacing: 8) {
                    Image(systemName: viewModel.bannerIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .foregroundStyle(viewModel.bannerIsError ? .red : .green)
                    Text(msg).font(.system(size: 12))
                    Spacer()
                    Button("Dismiss") { viewModel.bannerMessage = nil }
                        .buttonStyle(.borderless)
                        .font(.system(size: 11))
                }
                .padding(8)
                .background((viewModel.bannerIsError ? Color.red : Color.green).opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
            }

            // Two-column split below banner
            HStack(alignment: .top, spacing: 14) {
                leftCatalogSidebar
                    .frame(width: 265)
                rightRoutineEditor
            }
        }
        .padding(16)
    }

    private var autoRouterBanner: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Always-On Auto Router")
                .font(.system(size: 14, weight: .semibold))
            Text("Dynamically classifies user intent and dispatches tasks to immediate UI automation, local agents, custom routines, or HUD coaching overlays.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            HStack(spacing: 8) {
                laneBadge("UI Pilot", icon: "cursorarrow.click.2", color: .cyan)
                laneBadge("Agent Dispatch", icon: "terminal.fill", color: .purple)
                laneBadge("Routines", icon: "bolt.fill", color: .orange)
                laneBadge("Mode Handoff", icon: "arrow.triangle.2.circlepath", color: .green)
                Spacer()
                Button {
                    viewModel.refreshAgentsAsync()
                } label: {
                    Label("Refresh Agents", systemImage: "arrow.clockwise")
                        .font(.system(size: 11))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(12)
        .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color.white.opacity(0.08), lineWidth: 1)
        )
    }

    private func laneBadge(_ title: String, icon: String, color: Color) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon)
                .font(.system(size: 10, weight: .semibold))
            Text(title)
                .font(.system(size: 11, weight: .medium))
        }
        .foregroundStyle(color)
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(color.opacity(0.14), in: RoundedRectangle(cornerRadius: 6))
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(color.opacity(0.35), lineWidth: 0.75)
        )
    }

    private var leftCatalogSidebar: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                TextField("Search routines & triggers…", text: $viewModel.searchQuery)
                    .textFieldStyle(.roundedBorder)

                // Local Coding Agents
                VStack(alignment: .leading, spacing: 6) {
                    Text("LOCAL CODING AGENTS (\(viewModel.agents.count))")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.secondary)

                    ForEach(viewModel.agents) { agent in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(agent.name)
                                .font(.system(size: 12, weight: .medium))
                            HStack(spacing: 5) {
                                Circle()
                                    .fill(agent.isOnline ? Color.green : Color.secondary.opacity(0.5))
                                    .frame(width: 6, height: 6)
                                Text(agent.isOnline ? "Online · \(agent.detail)" : agent.detail)
                                    .font(.system(size: 10))
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                        .background(Color.white.opacity(0.03), in: RoundedRectangle(cornerRadius: 7))
                    }
                }

                Divider()

                // Reusable Routines
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("REUSABLE ROUTINES (\(viewModel.routines.count))")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button {
                            viewModel.startNewRoutine()
                        } label: {
                            Image(systemName: "plus.circle")
                                .font(.system(size: 13))
                        }
                        .buttonStyle(.borderless)
                        .help("Create a new reusable routine")
                    }

                    ForEach(viewModel.filteredRoutines()) { routine in
                        let selected = !viewModel.isNewDraft && viewModel.selectedRoutineId == routine.id
                        Button {
                            viewModel.select(routine: routine)
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                HStack {
                                    Text(routine.slashCommand)
                                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                    Spacer()
                                    if !routine.enabled {
                                        Text("OFF")
                                            .font(.system(size: 9, weight: .bold))
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                Text(routine.name)
                                    .font(.system(size: 11))
                                    .foregroundStyle(.primary.opacity(0.85))
                                if let firstTrig = routine.voiceTriggers.first {
                                    Text("Trigger: \(firstTrig)")
                                        .font(.system(size: 10))
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 7)
                            .background(
                                selected ? Color.white.opacity(0.12) : Color.white.opacity(0.03),
                                in: RoundedRectangle(cornerRadius: 7)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 7)
                                    .stroke(selected ? Color.cyan.opacity(0.5) : Color.clear, lineWidth: 1)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private var rightRoutineEditor: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(viewModel.isNewDraft ? "New Routine" : "Routine Details")
                    .font(.system(size: 14, weight: .semibold))
                Spacer()
                Toggle("Enabled", isOn: $viewModel.draft.enabled)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                if !viewModel.isNewDraft && viewModel.selectedRoutineId != nil {
                    Button("Delete", role: .destructive) {
                        viewModel.deleteSelected()
                    }
                    .controlSize(.small)
                }
                Button("Save Routine") {
                    viewModel.saveDraft()
                }
                .controlSize(.small)
            }

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    labeledField("Name") {
                        TextField("Review Current PR in Arc", text: $viewModel.draft.name)
                            .textFieldStyle(.roundedBorder)
                    }
                    labeledField("Slash Command") {
                        TextField("/review-pr", text: $viewModel.draft.slashCommand)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12, design: .monospaced))
                    }
                    labeledField("Voice Triggers") {
                        VStack(alignment: .leading, spacing: 5) {
                            TextField("review pr, check pr, review current pr", text: $viewModel.voiceTriggersCSV)
                                .textFieldStyle(.roundedBorder)
                            let chips = viewModel.voiceTriggersCSV.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
                            if !chips.isEmpty {
                                HStack(spacing: 6) {
                                    ForEach(chips, id: \.self) { chip in
                                        Text(chip)
                                            .font(.system(size: 10))
                                            .padding(.horizontal, 8)
                                            .padding(.vertical, 3)
                                            .background(Color.white.opacity(0.09), in: Capsule())
                                    }
                                }
                            }
                        }
                    }

                    labeledField("Target Action") {
                        HStack(spacing: 8) {
                            Picker("Target", selection: $viewModel.draft.targetKind) {
                                ForEach(RoutineTargetKind.allCases) { kind in
                                    Text(kind.displayName).tag(kind)
                                }
                            }
                            .labelsHidden()
                            .frame(maxWidth: 200)

                            if viewModel.draft.targetKind == .agentDispatch {
                                Picker("Agent", selection: Binding(
                                    get: { viewModel.draft.targetAgentId ?? "agent-opencode" },
                                    set: { viewModel.draft.targetAgentId = $0 }
                                )) {
                                    Text("OpenCode :4096").tag("agent-opencode")
                                    Text("Claude Code CLI").tag("agent-claude-code")
                                    Text("Codex CLI").tag("agent-codex")
                                    Text("Hermes Agent").tag("agent-hermes")
                                }
                                .labelsHidden()
                            }
                        }
                    }

                    if viewModel.draft.targetKind == .shellScript {
                        labeledField("Shell Command") {
                            TextField("e.g. git status --short", text: Binding(
                                get: { viewModel.draft.shellCommand ?? "" },
                                set: { viewModel.draft.shellCommand = $0 }
                            ))
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12, design: .monospaced))
                        }
                    }

                    if viewModel.draft.targetKind == .mcpTool {
                        labeledField("MCP Tool") {
                            HStack(spacing: 8) {
                                TextField("Server (e.g. github)", text: Binding(
                                    get: { viewModel.draft.mcpServerName ?? "" },
                                    set: { viewModel.draft.mcpServerName = $0 }
                                ))
                                .textFieldStyle(.roundedBorder)
                                TextField("Tool name", text: Binding(
                                    get: { viewModel.draft.mcpToolName ?? "" },
                                    set: { viewModel.draft.mcpToolName = $0 }
                                ))
                                .textFieldStyle(.roundedBorder)
                            }
                        }
                    }

                    labeledField("Mode Handoff") {
                        Picker("Mode Handoff", selection: Binding(
                            get: { viewModel.draft.modeHandoffId ?? "" },
                            set: { viewModel.draft.modeHandoffId = $0.isEmpty ? nil : $0 }
                        )) {
                            Text("None (Remain in Auto)").tag("")
                            ForEach(viewModel.modes, id: \.id) { mode in
                                Text("Switch to \(mode.name) (\(mode.id))").tag(mode.id)
                            }
                        }
                        .labelsHidden()
                    }

                    labeledField("Instruction Template") {
                        VStack(alignment: .leading, spacing: 8) {
                            TextEditor(text: $viewModel.draft.template)
                                .font(.system(size: 12, design: .monospaced))
                                .frame(minHeight: 110)
                                .padding(6)
                                .background(Color.black.opacity(0.28), in: RoundedRectangle(cornerRadius: 8))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8)
                                        .stroke(Color.white.opacity(0.12), lineWidth: 1)
                                )

                            Text("Context Variables (Included)")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.secondary)
                            HStack(spacing: 6) {
                                ForEach(RoutinesAgentsViewModel.availableContextVariables, id: \.self) { variable in
                                    let active = viewModel.draft.contextVariables.contains(variable)
                                    Button {
                                        viewModel.toggleContextVariable(variable)
                                    } label: {
                                        Text("{{\(variable)}}")
                                            .font(.system(size: 10, design: .monospaced))
                                            .foregroundStyle(active ? .white : .secondary)
                                            .padding(.horizontal, 8)
                                            .padding(.vertical, 4)
                                            .background(
                                                active ? Color.blue.opacity(0.75) : Color.white.opacity(0.06),
                                                in: RoundedRectangle(cornerRadius: 6)
                                            )
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }
                }
            }

            Divider()

            HStack {
                Spacer()
                Button("Test Routine") {
                    viewModel.saveDraft()
                    viewModel.onTestRoutine(viewModel.draft)
                }
                Button("Save Changes") {
                    viewModel.saveDraft()
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(14)
        .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color.white.opacity(0.08), lineWidth: 1)
        )
    }

    private func labeledField<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text(label)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .frame(width: 118, alignment: .trailing)
                .padding(.top, 5)
            content()
        }
    }
}
