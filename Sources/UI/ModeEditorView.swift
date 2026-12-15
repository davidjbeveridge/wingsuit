import SwiftUI
import WingsuitCore
import Yams

@MainActor
public final class ModeEditorViewModel: ObservableObject {
    public enum EditorPane: String, CaseIterable, Identifiable {
        case form = "Form"
        case yaml = "Raw YAML"
        public var id: String { rawValue }
    }

    @Published public var modes: [ModeManifest] = []
    @Published public var activeModeId: String?
    @Published public var selectedModeId: String?
    @Published public var editorPane: EditorPane = .form

    // Editable Form Fields
    @Published public var modeId: String = ""
    @Published public var isNewMode: Bool = false
    @Published public var name: String = ""
    @Published public var descriptionText: String = ""
    @Published public var icon: String = "paperplane.fill"
    @Published public var accentColor: String = "#06B6D4"

    @Published public var triggerType: TriggerType = .hybridVadOrDelimiter
    @Published public var hotkey: String = "ctrl+space"
    @Published public var toggleInputHotkey: String = "cmd+d"
    @Published public var abortHotkey: String = "double_esc"
    @Published public var commandStart: String = "command"
    @Published public var commandEnd: String = "end command"
    @Published public var annotationStart: String = "annotation"
    @Published public var annotationEnd: String = "end annotation"
    @Published public var abortPhrase: String = "stop now"
    @Published public var wakePhrasesCSV: String = ""
    @Published public var speculativeEnabled: Bool = true
    @Published public var partialDebounceMs: Int = 250
    @Published public var speculativeToolsCSV: String = "ui.hover, hud.highlight_node, app.focus"

    @Published public var audioSourcesCSV: String = "mic"
    @Published public var audioProvider: String = "hex_stream"
    @Published public var diarizeChannels: Bool = false
    @Published public var visionMode: VisionMode = .dirtyRectStream
    @Published public var fpsCap: Int = 15
    @Published public var axEnabled: Bool = true
    @Published public var axMaxDepth: Int = 12
    @Published public var axIncludeOffscreen: Bool = false
    @Published public var axCacheSchemas: Bool = true

    @Published public var sharedCursorEnabled: Bool = true
    @Published public var yieldOnMove: Bool = true
    @Published public var yieldOnClick: Bool = true
    @Published public var yieldOnKey: Bool = true
    @Published public var resumeDebounceMs: Int = 1500
    @Published public var cursorSpeedPxPerSec: Double = 1800

    @Published public var visibleInScreenshare: Bool = false
    @Published public var pillStyle: String = "expanded_hybrid"
    @Published public var renderTargetsCSV: String = "floating_pill, spatial_overlay"

    @Published public var sys1Provider: String = "openai_compatible"
    @Published public var sys1ProviderId: String = ""
    @Published public var sys1BaseURL: String = "http://127.0.0.1:8000/v1"
    @Published public var sys1Model: String = "qwen-4b-mlx"
    @Published public var sys1TimeoutMs: Int = 600

    @Published public var sys2Provider: String = "opencode_or_hermes"
    @Published public var sys2ProviderId: String = ""
    @Published public var sys2Endpoint: String = "http://127.0.0.1:4096/session/pilot/message"
    @Published public var sys2EscalationCSV: String = "low_confidence, multi_step_goal, unmapped_canvas, action_failed"

    @Published public var selectedTools: Set<String> = []
    @Published public var extraToolsCSV: String = ""

    @Published public var hookOnModeEnter: String = ""
    @Published public var hookOnUtteranceCommit: String = ""
    @Published public var hookPreActionExec: String = ""
    @Published public var hookPostActionExec: String = ""

    @Published public var rawYAML: String = ""
    @Published public var yamlValidationError: String?
    @Published public var bannerMessage: String?
    @Published public var bannerIsError: Bool = false
    @Published public var providers: [ProviderProfile] = []

    public let modeManager: ModeManager
    public let providerManager: ProviderManager

    public static let knownBuiltInTools: [String] = [
        "ui.click", "ui.double_click", "ui.right_click", "ui.hover",
        "ui.scroll", "ui.type_text", "ui.key_chord",
        "app.focus", "app.launch",
        "hud.highlight_node", "hud.draw_callout", "hud.render_card", "hud.clear",
        "routine.run", "agent.dispatch",
        "clipboard.write", "modes.upsert"
    ]

    public init(modeManager: ModeManager, providerManager: ProviderManager) {
        self.modeManager = modeManager
        self.providerManager = providerManager
        reload()
    }

    public func reload(selectId: String? = nil) {
        modes = modeManager.allModes()
        activeModeId = modeManager.activeMode()?.id
        providers = providerManager.allProfiles()

        let targetId = selectId ?? selectedModeId ?? activeModeId ?? modes.first?.id
        if let targetId, let mode = modes.first(where: { $0.id == targetId }) {
            loadIntoEditor(mode)
        }
    }

    public func loadIntoEditor(_ mode: ModeManifest) {
        selectedModeId = mode.id
        isNewMode = false
        modeId = mode.id
        name = mode.name
        descriptionText = mode.description
        icon = mode.icon
        accentColor = mode.accentColor

        triggerType = mode.trigger.type
        hotkey = mode.trigger.hotkey ?? ""
        toggleInputHotkey = mode.trigger.toggleInputHotkey ?? ""
        abortHotkey = mode.trigger.abortHotkey ?? ""
        commandStart = mode.trigger.delimiters?.effectiveCommandStart ?? "command"
        commandEnd = mode.trigger.delimiters?.effectiveCommandEnd ?? "end command"
        annotationStart = mode.trigger.delimiters?.effectiveAnnotationStart ?? "annotation"
        annotationEnd = mode.trigger.delimiters?.effectiveAnnotationEnd ?? "end annotation"
        abortPhrase = mode.trigger.delimiters?.effectiveAbort ?? "stop now"
        wakePhrasesCSV = (mode.trigger.wakePhrases ?? []).joined(separator: ", ")
        speculativeEnabled = mode.trigger.speculativeExecution?.enabled ?? false
        partialDebounceMs = mode.trigger.speculativeExecution?.partialDebounceMs ?? 250
        speculativeToolsCSV = (mode.trigger.speculativeExecution?.allowedSpeculativeTools ?? []).joined(separator: ", ")

        audioSourcesCSV = (mode.sensors.audio?.sources ?? ["mic"]).joined(separator: ", ")
        audioProvider = mode.sensors.audio?.provider ?? "hex_stream"
        diarizeChannels = mode.sensors.audio?.diarizeChannels ?? false
        visionMode = mode.sensors.vision?.mode ?? .onDemand
        fpsCap = mode.sensors.vision?.fpsCap ?? 15
        axEnabled = mode.sensors.vision?.axTree?.enabled ?? true
        axMaxDepth = mode.sensors.vision?.axTree?.maxDepth ?? 12
        axIncludeOffscreen = mode.sensors.vision?.axTree?.includeOffscreen ?? false
        axCacheSchemas = mode.sensors.vision?.axTree?.cacheAppSchemas ?? true

        sharedCursorEnabled = mode.arbitration.sharedCursor?.enabled ?? false
        yieldOnMove = mode.arbitration.sharedCursor?.yieldOnMouseMove ?? true
        yieldOnClick = mode.arbitration.sharedCursor?.yieldOnMouseClick ?? true
        yieldOnKey = mode.arbitration.sharedCursor?.yieldOnKeyDown ?? true
        resumeDebounceMs = mode.arbitration.sharedCursor?.resumeIdleDebounceMs ?? 1500
        cursorSpeedPxPerSec = mode.arbitration.sharedCursor?.cursorSpeedPxPerSec ?? 1800

        visibleInScreenshare = mode.hud.visibleInScreenshare
        pillStyle = mode.hud.pillStyle
        renderTargetsCSV = mode.hud.renderTargets.joined(separator: ", ")

        sys1Provider = mode.routing.system1?.provider ?? "openai_compatible"
        sys1ProviderId = mode.routing.system1?.providerId ?? ""
        sys1BaseURL = mode.routing.system1?.baseUrl ?? WingsuitConfig.defaultSystem1BaseURL
        sys1Model = mode.routing.system1?.model ?? "qwen-4b-mlx"
        sys1TimeoutMs = mode.routing.system1?.timeoutMs ?? 600

        sys2Provider = mode.routing.system2?.provider ?? "opencode_or_hermes"
        sys2ProviderId = mode.routing.system2?.providerId ?? ""
        sys2Endpoint = mode.routing.system2?.endpoint ?? ""
        sys2EscalationCSV = (mode.routing.system2?.escalationTriggers ?? []).joined(separator: ", ")

        let knownSet = Set(Self.knownBuiltInTools)
        selectedTools = Set(mode.tools.filter { knownSet.contains($0) })
        extraToolsCSV = mode.tools.filter { !knownSet.contains($0) }.joined(separator: ", ")

        hookOnModeEnter = mode.hooks?.onModeEnter ?? ""
        hookOnUtteranceCommit = mode.hooks?.onUtteranceCommit ?? ""
        hookPreActionExec = mode.hooks?.preActionExec ?? ""
        hookPostActionExec = mode.hooks?.postActionExec ?? ""

        rawYAML = (try? modeManager.rawYAML(for: mode.id)) ?? ""
        validateRawYAML()
        bannerMessage = nil
    }

    public func startNewMode() {
        let newId = "custom-\(Int(Date().timeIntervalSince1970) % 10_000)"
        let template = ModeManifest(
            id: newId,
            name: "Custom Mode",
            description: "User-created Wingsuit mode",
            icon: "wand.and.stars",
            accentColor: "#06B6D4",
            trigger: TriggerConfig(type: .hybridVadOrDelimiter, hotkey: "ctrl+shift+m"),
            sensors: SensorsConfig(
                audio: AudioSensorConfig(sources: ["mic"], provider: "hex_stream"),
                vision: VisionSensorConfig(mode: .onDemand, axTree: AXTreeConfig())
            ),
            arbitration: ArbitrationConfig(sharedCursor: SharedCursorConfig(enabled: true)),
            hud: HUDConfig(visibleInScreenshare: false, pillStyle: "expanded_hybrid", renderTargets: ["floating_pill", "spatial_overlay"]),
            routing: RoutingConfig(
                system1: System1Config(provider: "openai_compatible", baseUrl: WingsuitConfig.defaultSystem1BaseURL, model: "qwen-4b-mlx", timeoutMs: 600),
                system2: System2Config(provider: "opencode_or_hermes", endpoint: "http://127.0.0.1:4096/session/custom/message")
            ),
            tools: ["ui.click", "ui.hover", "hud.highlight_node", "hud.render_card", "modes.upsert"]
        )
        loadIntoEditor(template)
        selectedModeId = nil
        isNewMode = true
        rawYAML = (try? YAMLEncoder().encode(template)) ?? ""
        validateRawYAML()
    }

    public func duplicateCurrent() {
        guard !isNewMode else { return }
        let newId = "\(modeId)-copy"
        do {
            let created = try modeManager.duplicateMode(id: modeId, newId: newId, newName: "\(name) Copy")
            bannerIsError = false
            bannerMessage = "Duplicated mode as '\(created.id)'."
            reload(selectId: created.id)
        } catch {
            bannerIsError = true
            bannerMessage = error.localizedDescription
        }
    }

    public func deleteCurrent() {
        guard !isNewMode else {
            reload()
            return
        }
        do {
            let deletedId = modeId
            try modeManager.deleteMode(id: deletedId)
            selectedModeId = nil
            bannerIsError = false
            bannerMessage = "Deleted mode '\(deletedId)'."
            reload()
        } catch {
            bannerIsError = true
            bannerMessage = error.localizedDescription
        }
    }

    public func activateCurrent() {
        do {
            let activated = try modeManager.activateMode(id: modeId)
            activeModeId = activated.id
            bannerIsError = false
            bannerMessage = "Activated '\(activated.name)'."
        } catch {
            bannerIsError = true
            bannerMessage = error.localizedDescription
        }
    }

    public func applySystem1Preset(_ profileId: String) {
        sys1ProviderId = profileId
        if let profile = providers.first(where: { $0.id == profileId }) {
            sys1Provider = "openai_compatible"
            sys1BaseURL = profile.baseURL
            sys1Model = profile.defaultModel
            sys1TimeoutMs = profile.timeoutMs
        }
    }

    public func applySystem2Preset(_ profileId: String) {
        sys2ProviderId = profileId
        if let profile = providers.first(where: { $0.id == profileId }) {
            sys2Provider = profile.kind.rawValue
            if profile.kind == .opencode || profile.kind == .hermes {
                sys2Endpoint = "\(profile.baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/")))/session/\(modeId.isEmpty ? "pilot" : modeId)/message"
            } else {
                sys2Endpoint = "\(profile.baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/")))/chat/completions"
            }
        }
    }

    public func validateRawYAML() {
        do {
            _ = try modeManager.validateYAML(rawYAML)
            yamlValidationError = nil
        } catch {
            yamlValidationError = error.localizedDescription
        }
    }

    public func saveCurrentPane() {
        do {
            let saved: ModeManifest
            if editorPane == .yaml {
                saved = try modeManager.upsertModeYAML(id: nil, yaml: rawYAML)
            } else {
                let manifest = buildManifestFromForm()
                saved = try modeManager.upsertMode(manifest)
            }
            bannerIsError = false
            bannerMessage = "Saved & hot-reloaded '\(saved.id)'."
            reload(selectId: saved.id)
        } catch {
            bannerIsError = true
            bannerMessage = error.localizedDescription
        }
    }

    private func buildManifestFromForm() -> ModeManifest {
        let allTools = (Array(selectedTools) + parseCSV(extraToolsCSV)).sorted()
        let hooks: ModeHooks? = [hookOnModeEnter, hookOnUtteranceCommit, hookPreActionExec, hookPostActionExec].allSatisfy(\.isEmpty)
            ? nil
            : ModeHooks(
                onModeEnter: nonEmpty(hookOnModeEnter),
                onUtteranceCommit: nonEmpty(hookOnUtteranceCommit),
                preActionExec: nonEmpty(hookPreActionExec),
                postActionExec: nonEmpty(hookPostActionExec)
            )

        return ModeManifest(
            id: modeId.trimmingCharacters(in: .whitespacesAndNewlines),
            name: name,
            description: descriptionText,
            icon: icon,
            accentColor: accentColor,
            trigger: TriggerConfig(
                type: triggerType,
                hotkey: nonEmpty(hotkey),
                toggleInputHotkey: nonEmpty(toggleInputHotkey),
                abortHotkey: nonEmpty(abortHotkey),
                wakePhrases: parseCSVOrNil(wakePhrasesCSV),
                delimiters: DelimiterConfig(
                    start: nonEmpty(commandStart),
                    end: nonEmpty(commandEnd),
                    abort: nonEmpty(abortPhrase),
                    annotationStart: nonEmpty(annotationStart),
                    annotationEnd: nonEmpty(annotationEnd),
                    commandStart: nonEmpty(commandStart),
                    commandEnd: nonEmpty(commandEnd)
                ),
                speculativeExecution: SpeculativeExecutionConfig(
                    enabled: speculativeEnabled,
                    partialDebounceMs: partialDebounceMs,
                    allowedSpeculativeTools: parseCSV(speculativeToolsCSV)
                )
            ),
            sensors: SensorsConfig(
                audio: AudioSensorConfig(
                    sources: parseCSV(audioSourcesCSV),
                    provider: audioProvider,
                    diarizeChannels: diarizeChannels
                ),
                vision: VisionSensorConfig(
                    mode: visionMode,
                    fpsCap: fpsCap,
                    axTree: AXTreeConfig(
                        enabled: axEnabled,
                        maxDepth: axMaxDepth,
                        includeOffscreen: axIncludeOffscreen,
                        cacheAppSchemas: axCacheSchemas
                    )
                )
            ),
            arbitration: ArbitrationConfig(
                sharedCursor: SharedCursorConfig(
                    enabled: sharedCursorEnabled,
                    yieldOnMouseMove: yieldOnMove,
                    yieldOnMouseClick: yieldOnClick,
                    yieldOnKeyDown: yieldOnKey,
                    resumeIdleDebounceMs: resumeDebounceMs,
                    cursorSpeedPxPerSec: cursorSpeedPxPerSec
                )
            ),
            hud: HUDConfig(
                visibleInScreenshare: visibleInScreenshare,
                pillStyle: pillStyle,
                renderTargets: parseCSV(renderTargetsCSV)
            ),
            routing: RoutingConfig(
                system1: System1Config(
                    provider: sys1Provider,
                    providerId: nonEmpty(sys1ProviderId),
                    baseUrl: nonEmpty(sys1BaseURL),
                    model: nonEmpty(sys1Model),
                    timeoutMs: sys1TimeoutMs
                ),
                system2: System2Config(
                    provider: sys2Provider,
                    providerId: nonEmpty(sys2ProviderId),
                    endpoint: sys2Endpoint,
                    escalationTriggers: parseCSVOrNil(sys2EscalationCSV)
                )
            ),
            tools: allTools,
            hooks: hooks
        )
    }

    private func parseCSV(_ raw: String) -> [String] {
        raw.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private func parseCSVOrNil(_ raw: String) -> [String]? {
        let items = parseCSV(raw)
        return items.isEmpty ? nil : items
    }

    private func nonEmpty(_ raw: String) -> String? {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }
}

public struct ModeEditorView: View {
    @ObservedObject public var viewModel: ModeEditorViewModel

    public init(viewModel: ModeEditorViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
        HSplitView {
            // Left: Modes Sidebar
            VStack(spacing: 0) {
                HStack {
                    Text("Modes")
                        .font(.headline)
                    Spacer()
                    Button {
                        viewModel.startNewMode()
                    } label: {
                        Image(systemName: "plus")
                    }
                    .help("Create New Mode")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)

                Divider()

                List(selection: Binding(
                    get: { viewModel.selectedModeId },
                    set: { id in
                        if let id, let mode = viewModel.modes.first(where: { $0.id == id }) {
                            viewModel.loadIntoEditor(mode)
                        }
                    }
                )) {
                    ForEach(viewModel.modes) { mode in
                        HStack(spacing: 8) {
                            Image(systemName: mode.icon)
                                .foregroundStyle(Color(wingsuitRGBA: mode.accentColor, fallback: .cyan))
                            VStack(alignment: .leading, spacing: 2) {
                                Text(mode.name)
                                    .font(.system(size: 13, weight: .medium))
                                Text(mode.id)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if mode.id == viewModel.activeModeId {
                                Text("ACTIVE")
                                    .font(.system(size: 9, weight: .bold, design: .rounded))
                                    .foregroundStyle(.green)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color.green.opacity(0.16), in: Capsule())
                            }
                        }
                        .tag(mode.id)
                        .padding(.vertical, 2)
                    }
                }
                .listStyle(.sidebar)
            }
            .frame(minWidth: 220, idealWidth: 240, maxWidth: 280)

            // Right: Mode Form / YAML Editor
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    Picker("Editor Mode", selection: $viewModel.editorPane) {
                        ForEach(ModeEditorViewModel.EditorPane.allCases) { pane in
                            Text(pane.rawValue).tag(pane)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 200)

                    Spacer()

                    if !viewModel.isNewMode {
                        Button("Activate") {
                            viewModel.activateCurrent()
                        }
                        Button("Duplicate") {
                            viewModel.duplicateCurrent()
                        }
                        Button("Delete", role: .destructive) {
                            viewModel.deleteCurrent()
                        }
                    }

                    Button("Save & Hot-Reload") {
                        viewModel.saveCurrentPane()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(viewModel.editorPane == .yaml && viewModel.yamlValidationError != nil)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)

                Divider()

                if let msg = viewModel.bannerMessage {
                    HStack {
                        Image(systemName: viewModel.bannerIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                            .foregroundStyle(viewModel.bannerIsError ? .red : .green)
                        Text(msg).font(.system(size: 12))
                        Spacer()
                    }
                    .padding(10)
                    .background((viewModel.bannerIsError ? Color.red : Color.green).opacity(0.12))
                }

                if viewModel.editorPane == .yaml {
                    yamlEditorPane
                } else {
                    formEditorPane
                }
            }
        }
    }

    private var yamlEditorPane: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                if let err = viewModel.yamlValidationError {
                    Label(err, systemImage: "xmark.octagon.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.red)
                } else {
                    Label("Valid YAML manifest", systemImage: "checkmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.green)
                }
                Spacer()
                Button("Revert") {
                    viewModel.reload(selectId: viewModel.selectedModeId)
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 10)

            TextEditor(text: $viewModel.rawYAML)
                .font(.system(size: 12, design: .monospaced))
                .onChange(of: viewModel.rawYAML) { _, _ in
                    viewModel.validateRawYAML()
                }
                .padding(8)
        }
    }

    private var formEditorPane: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                GroupBox("Identity") {
                    Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
                        GridRow {
                            Text("Mode ID").foregroundStyle(.secondary).frame(width: 130, alignment: .trailing)
                            TextField("pilot", text: $viewModel.modeId)
                                .textFieldStyle(.roundedBorder)
                                .disabled(!viewModel.isNewMode)
                        }
                        GridRow {
                            Text("Name").foregroundStyle(.secondary).frame(width: 130, alignment: .trailing)
                            TextField("Desktop Pilot", text: $viewModel.name)
                                .textFieldStyle(.roundedBorder)
                        }
                        GridRow {
                            Text("Description").foregroundStyle(.secondary).frame(width: 130, alignment: .trailing)
                            TextField("Description", text: $viewModel.descriptionText)
                                .textFieldStyle(.roundedBorder)
                        }
                        GridRow {
                            Text("Icon & Accent").foregroundStyle(.secondary).frame(width: 130, alignment: .trailing)
                            HStack {
                                TextField("paperplane.fill", text: $viewModel.icon)
                                    .textFieldStyle(.roundedBorder)
                                TextField("#06B6D4", text: $viewModel.accentColor)
                                    .textFieldStyle(.roundedBorder)
                                    .frame(width: 100)
                                ForEach(["#06B6D4", "#10B981", "#8B5CF6", "#F59E0B"], id: \.self) { hex in
                                    Circle()
                                        .fill(Color(wingsuitRGBA: hex))
                                        .frame(width: 16, height: 16)
                                        .onTapGesture { viewModel.accentColor = hex }
                                }
                            }
                        }
                    }
                    .padding(8)
                }

                GroupBox("Routing & Providers") {
                    Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
                        GridRow {
                            Text("System 1 Preset").foregroundStyle(.secondary).frame(width: 130, alignment: .trailing)
                            Picker("", selection: Binding(
                                get: { viewModel.sys1ProviderId },
                                set: { viewModel.applySystem1Preset($0) }
                            )) {
                                Text("Custom / Inline").tag("")
                                ForEach(viewModel.providers) { p in
                                    Text("\(p.name) (\(p.defaultModel))").tag(p.id)
                                }
                            }
                            .labelsHidden()
                        }
                        GridRow {
                            Text("System 1 Mode").foregroundStyle(.secondary).frame(width: 130, alignment: .trailing)
                            Picker("", selection: $viewModel.sys1Provider) {
                                Text("OpenAI-Compatible").tag("openai_compatible")
                                Text("Deterministic Delimiter FSM").tag("deterministic_delimiter_fsm")
                            }
                            .labelsHidden()
                        }
                        GridRow {
                            Text("System 1 Base URL").foregroundStyle(.secondary).frame(width: 130, alignment: .trailing)
                            TextField("http://127.0.0.1:8000/v1", text: $viewModel.sys1BaseURL)
                                .textFieldStyle(.roundedBorder)
                        }
                        GridRow {
                            Text("System 1 Model").foregroundStyle(.secondary).frame(width: 130, alignment: .trailing)
                            HStack {
                                TextField("qwen-4b-mlx", text: $viewModel.sys1Model)
                                    .textFieldStyle(.roundedBorder)
                                TextField("600", value: $viewModel.sys1TimeoutMs, format: .number)
                                    .textFieldStyle(.roundedBorder)
                                    .frame(width: 80)
                                Text("ms").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Divider()
                        GridRow {
                            Text("System 2 Preset").foregroundStyle(.secondary).frame(width: 130, alignment: .trailing)
                            Picker("", selection: Binding(
                                get: { viewModel.sys2ProviderId },
                                set: { viewModel.applySystem2Preset($0) }
                            )) {
                                Text("Custom / Inline").tag("")
                                ForEach(viewModel.providers) { p in
                                    Text(p.name).tag(p.id)
                                }
                            }
                            .labelsHidden()
                        }
                        GridRow {
                            Text("System 2 Endpoint").foregroundStyle(.secondary).frame(width: 130, alignment: .trailing)
                            TextField("http://127.0.0.1:4096/session/pilot/message", text: $viewModel.sys2Endpoint)
                                .textFieldStyle(.roundedBorder)
                        }
                    }
                    .padding(8)
                }

                GroupBox("Trigger, Delimiters & Speculation") {
                    Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
                        GridRow {
                            Text("Trigger Type").foregroundStyle(.secondary).frame(width: 130, alignment: .trailing)
                            Picker("", selection: $viewModel.triggerType) {
                                Text("Hybrid VAD / Delimiter").tag(TriggerType.hybridVadOrDelimiter)
                                Text("Explicit Delimiters").tag(TriggerType.explicitDelimiters)
                                Text("Continuous + Wake/Hotkey").tag(TriggerType.continuousWithWakeOrHotkey)
                            }
                            .labelsHidden()
                        }
                        GridRow {
                            Text("Hotkeys").foregroundStyle(.secondary).frame(width: 130, alignment: .trailing)
                            HStack {
                                TextField("ctrl+space", text: $viewModel.hotkey).textFieldStyle(.roundedBorder)
                                TextField("cmd+d", text: $viewModel.toggleInputHotkey).textFieldStyle(.roundedBorder)
                                TextField("double_esc", text: $viewModel.abortHotkey).textFieldStyle(.roundedBorder)
                            }
                        }
                        GridRow {
                            Text("Command Delimiters").foregroundStyle(.secondary).frame(width: 130, alignment: .trailing)
                            HStack {
                                TextField("command", text: $viewModel.commandStart).textFieldStyle(.roundedBorder)
                                TextField("end command", text: $viewModel.commandEnd).textFieldStyle(.roundedBorder)
                                TextField("stop now", text: $viewModel.abortPhrase).textFieldStyle(.roundedBorder)
                            }
                        }
                        GridRow {
                            Text("Annotation Delims").foregroundStyle(.secondary).frame(width: 130, alignment: .trailing)
                            HStack {
                                TextField("annotation", text: $viewModel.annotationStart).textFieldStyle(.roundedBorder)
                                TextField("end annotation", text: $viewModel.annotationEnd).textFieldStyle(.roundedBorder)
                            }
                        }
                        GridRow {
                            Text("Speculative Exec").foregroundStyle(.secondary).frame(width: 130, alignment: .trailing)
                            HStack {
                                Toggle("Enabled", isOn: $viewModel.speculativeEnabled)
                                TextField("250", value: $viewModel.partialDebounceMs, format: .number)
                                    .textFieldStyle(.roundedBorder)
                                    .frame(width: 70)
                                Text("ms debounce").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        GridRow {
                            Text("Speculative Tools").foregroundStyle(.secondary).frame(width: 130, alignment: .trailing)
                            TextField("ui.hover, hud.highlight_node, app.focus", text: $viewModel.speculativeToolsCSV)
                                .textFieldStyle(.roundedBorder)
                        }
                    }
                    .padding(8)
                }

                GroupBox("Sensors, Arbitration & HUD") {
                    Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
                        GridRow {
                            Text("Vision Mode").foregroundStyle(.secondary).frame(width: 130, alignment: .trailing)
                            HStack {
                                Picker("", selection: $viewModel.visionMode) {
                                    Text("Dirty-Rect Stream").tag(VisionMode.dirtyRectStream)
                                    Text("On Delimiter Start").tag(VisionMode.onDelimiterStart)
                                    Text("On Demand").tag(VisionMode.onDemand)
                                    Text("Off").tag(VisionMode.off)
                                }
                                .labelsHidden()
                                Toggle("AX Tree", isOn: $viewModel.axEnabled)
                                Toggle("Diarize Audio", isOn: $viewModel.diarizeChannels)
                            }
                        }
                        GridRow {
                            Text("Shared Cursor").foregroundStyle(.secondary).frame(width: 130, alignment: .trailing)
                            HStack {
                                Toggle("Enabled", isOn: $viewModel.sharedCursorEnabled)
                                Toggle("Move", isOn: $viewModel.yieldOnMove)
                                Toggle("Click", isOn: $viewModel.yieldOnClick)
                                Toggle("Key", isOn: $viewModel.yieldOnKey)
                                TextField("1500", value: $viewModel.resumeDebounceMs, format: .number)
                                    .textFieldStyle(.roundedBorder)
                                    .frame(width: 70)
                                Text("ms").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        GridRow {
                            Text("HUD & Privacy").foregroundStyle(.secondary).frame(width: 130, alignment: .trailing)
                            HStack {
                                Toggle("Visible in Screen-Share", isOn: $viewModel.visibleInScreenshare)
                                Picker("Pill", selection: $viewModel.pillStyle) {
                                    Text("Expanded Hybrid").tag("expanded_hybrid")
                                    Text("Compact Status").tag("compact_status")
                                    Text("Minimal Stealth").tag("minimal_stealth")
                                }
                                .frame(width: 190)
                            }
                        }
                    }
                    .padding(8)
                }

                GroupBox("Allowed Tools & Lifecycle Hooks") {
                    VStack(alignment: .leading, spacing: 10) {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 155), alignment: .leading)], spacing: 6) {
                            ForEach(ModeEditorViewModel.knownBuiltInTools, id: \.self) { tool in
                                Toggle(tool, isOn: Binding(
                                    get: { viewModel.selectedTools.contains(tool) },
                                    set: { isOn in
                                        if isOn { viewModel.selectedTools.insert(tool) }
                                        else { viewModel.selectedTools.remove(tool) }
                                    }
                                ))
                                .font(.system(size: 11, design: .monospaced))
                            }
                        }

                        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                            GridRow {
                                Text("Extra Tools").foregroundStyle(.secondary).frame(width: 130, alignment: .trailing)
                                TextField("custom_tool_1, custom_tool_2", text: $viewModel.extraToolsCSV).textFieldStyle(.roundedBorder)
                            }
                            GridRow {
                                Text("on_utterance_commit").foregroundStyle(.secondary).frame(width: 130, alignment: .trailing)
                                TextField("~/.config/wingsuit/hooks/enrich_active_context.sh", text: $viewModel.hookOnUtteranceCommit).textFieldStyle(.roundedBorder)
                            }
                            GridRow {
                                Text("pre_action_exec").foregroundStyle(.secondary).frame(width: 130, alignment: .trailing)
                                TextField("~/.config/wingsuit/hooks/safety_policy.sh", text: $viewModel.hookPreActionExec).textFieldStyle(.roundedBorder)
                            }
                        }
                    }
                    .padding(8)
                }
            }
            .padding(16)
        }
    }
}
