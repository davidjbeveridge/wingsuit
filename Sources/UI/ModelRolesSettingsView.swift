import SwiftUI
import WingsuitActuators
import WingsuitCore
import WingsuitSensors

@MainActor
public final class ModelRolesViewModel: ObservableObject {
    @Published public var settings: WingsuitSettings
    @Published public var showUnconfiguredModels: Bool = false
    @Published public var availableVoices: [VoiceOption] = []
    @Published public var isTestingVoice: Bool = false
    @Published public var statusMessage: String?
    @Published public var hexBinaryDetectedPath: String?
    @Published public var ttsAPIKeyInput: String = ""
    @Published public var hasDedicatedTTSKey: Bool = false
    @Published public var reusingProviderKeyName: String? = nil

    public let settingsStore: SettingsStore
    public let providerManager: ProviderManager
    public let onSettingsSaved: (WingsuitSettings) -> Void
    public let onTestVoice: @Sendable (String) async -> String
    public let onOpenProviders: () -> Void
    public let onStartLiveDuplex: () -> Void

    public init(
        settingsStore: SettingsStore,
        providerManager: ProviderManager,
        onSettingsSaved: @escaping (WingsuitSettings) -> Void = { _ in },
        onTestVoice: @escaping @Sendable (String) async -> String = { _ in "" },
        onOpenProviders: @escaping () -> Void = {},
        onStartLiveDuplex: @escaping () -> Void = {}
    ) {
        self.settingsStore = settingsStore
        self.providerManager = providerManager
        var loaded = settingsStore.current()
        loaded.roleAssignments = providerManager.resolvedAssignments(from: loaded.roleAssignments)
        self.settings = loaded
        self.onSettingsSaved = onSettingsSaved
        self.onTestVoice = onTestVoice
        self.onOpenProviders = onOpenProviders
        self.onStartLiveDuplex = onStartLiveDuplex
        self.hexBinaryDetectedPath = HexAudioBridge.findHexBinaryPath()
        refreshTTSKeyStatus()
    }

    public func reload() {
        var loaded = settingsStore.current()
        loaded.roleAssignments = providerManager.resolvedAssignments(from: loaded.roleAssignments)
        settings = loaded
        hexBinaryDetectedPath = HexAudioBridge.findHexBinaryPath()
        refreshTTSKeyStatus()
        loadVoicesAsync()
    }

    public func loadVoicesAsync() {
        Task { @MainActor [weak self] in
            let loaded = await Task.detached(priority: .utility) {
                VoiceFeedbackController.availableEnglishVoices()
            }.value
            self?.availableVoices = loaded
        }
    }

    public func save(message: String? = nil) {
        settings.cognitiveEngine = settings.operatingMode.backingCognitiveEngine
        providerManager.applyRoleAssignments(settings.roleAssignments, for: settings.operatingMode)
        settingsStore.save(settings)
        onSettingsSaved(settings)
        if let message {
            statusMessage = message
        }
    }

    public func candidates(for slot: ArchitectureRoleSlot) -> [RoleModelCandidate] {
        providerManager.candidates(for: slot, includeUnconfigured: showUnconfiguredModels)
    }

    public func selectionKey(for slot: ArchitectureRoleSlot) -> String {
        switch slot {
        case .liveDuplex: return settings.roleAssignments.duplexModel?.selectionKey ?? ""
        case .fastDecision: return settings.roleAssignments.fastDecisionModel?.selectionKey ?? ""
        case .reasoner: return settings.roleAssignments.reasonerModel?.selectionKey ?? ""
        case .visionPlanner: return settings.roleAssignments.visionPlannerModel?.selectionKey ?? ""
        case .localModel: return settings.roleAssignments.localModel?.selectionKey ?? ""
        case .voiceOutput: return settings.roleAssignments.ttsModel?.selectionKey ?? ""
        }
    }

    public func setSelectionKey(_ key: String, for slot: ArchitectureRoleSlot) {
        let ref = key.isEmpty ? nil : ModelSelectionRef.fromSelectionKey(key)
        switch slot {
        case .liveDuplex: settings.roleAssignments.duplexModel = ref
        case .fastDecision: settings.roleAssignments.fastDecisionModel = ref
        case .reasoner: settings.roleAssignments.reasonerModel = ref
        case .visionPlanner: settings.roleAssignments.visionPlannerModel = ref
        case .localModel: settings.roleAssignments.localModel = ref
        case .voiceOutput:
            settings.roleAssignments.ttsModel = ref
            if let ref {
                settings.ttsEngine = .providerDefault
                settings.ttsModel = ref.modelId
            }
        }
        save(message: "Assigned \(slot.displayName).")
    }

    public func handleTTSEngineChanged() {
        settings.ttsVoiceName = nil
        if settings.ttsEngine != .providerDefault {
            settings.ttsModel = nil
        }
        settings.ttsStyleInstructions = nil
        ttsAPIKeyInput = ""
        refreshTTSKeyStatus()
        save(message: "Updated Voice Output (TTS).")
    }

    public func refreshTTSKeyStatus() {
        let engine = settings.ttsEngine
        hasDedicatedTTSKey = providerManager.hasTTSSecret(for: engine)
        switch engine {
        case .openAI:
            reusingProviderKeyName = (!hasDedicatedTTSKey && providerManager.resolvedOpenAITTSKey() != nil) ? "OpenAI API" : nil
        case .gemini:
            reusingProviderKeyName = (!hasDedicatedTTSKey && providerManager.resolvedGeminiTTSKey() != nil) ? "Google Gemini" : nil
        default:
            reusingProviderKeyName = nil
        }
    }

    public func saveTTSKey() {
        let trimmed = ttsAPIKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        do {
            try providerManager.setTTSSecret(trimmed, for: settings.ttsEngine)
            ttsAPIKeyInput = ""
            refreshTTSKeyStatus()
            statusMessage = "Saved API key in macOS Keychain for \(settings.ttsEngine.displayName)."
        } catch {
            statusMessage = "Failed saving Keychain secret: \(error.localizedDescription)"
        }
    }

    public func clearTTSKey() {
        try? providerManager.clearTTSSecret(for: settings.ttsEngine)
        refreshTTSKeyStatus()
        statusMessage = "Removed dedicated Keychain key."
    }

    public func testVoice() {
        guard !isTestingVoice else { return }
        isTestingVoice = true
        let sample = "Wingsuit voice output is ready. Hardware echo cancellation is active."
        let runner = onTestVoice
        Task { @MainActor [weak self] in
            let outcome = await runner(sample)
            guard let self else { return }
            self.isTestingVoice = false
            if !outcome.isEmpty {
                self.statusMessage = outcome
            }
        }
    }
}

public struct ModelRolesSettingsView: View {
    @ObservedObject public var viewModel: ModelRolesViewModel

    public init(viewModel: ModelRolesViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                headerCard

                if let msg = viewModel.statusMessage {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                        Text(msg).font(.system(size: 12))
                        Spacer()
                        Button("Dismiss") { viewModel.statusMessage = nil }
                            .buttonStyle(.borderless)
                            .font(.system(size: 11))
                    }
                    .padding(10)
                    .background(Color.green.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                }

                // Active AI Model Role Cards (filtered strictly to active Mode)
                ForEach(viewModel.settings.operatingMode.requiredModelSlots.filter { $0 != .voiceOutput }) { slot in
                    modelRoleCard(slot)
                }

                // Audio Roles (Mode-aware)
                if viewModel.settings.operatingMode.usesTurnBasedAudio {
                    speechInputRoleCard
                    voiceOutputRoleCard
                } else {
                    duplexAudioNoticeCard
                }
            }
            .padding(20)
        }
    }

    private var headerCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Connect Models to Active Mode Roles")
                        .font(.system(size: 15, weight: .semibold))
                    Text("Only capability-matched models from your connected providers are shown for each role.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }

                Spacer()

                VStack(alignment: .trailing, spacing: 3) {
                    Text("ACTIVE MODE")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.secondary)
                    Picker("Mode", selection: $viewModel.settings.operatingMode) {
                        ForEach(OperatingModeChoice.allCases) { mode in
                            Text(mode.shortTitle).tag(mode)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 195)
                    .onChange(of: viewModel.settings.operatingMode) { _, newMode in
                        viewModel.save(message: "Switched to \(newMode.shortTitle) mode.")
                    }
                }
            }

            HStack(spacing: 8) {
                Text("Pipeline:")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                pipelineChips
                Spacer()
                Toggle("Show unconnected providers", isOn: $viewModel.showUnconfiguredModels)
                    .font(.system(size: 11))
            }
        }
        .padding(14)
        .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color.cyan.opacity(0.28), lineWidth: 1)
        )
    }

    @ViewBuilder
    private var pipelineChips: some View {
        let stages = viewModel.settings.operatingMode.pipelineSummary
            .components(separatedBy: " · ")
        HStack(spacing: 6) {
            ForEach(Array(stages.enumerated()), id: \.offset) { idx, stage in
                if idx > 0 {
                    Image(systemName: "arrow.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                Text(stage)
                    .font(.system(size: 10, weight: .semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.cyan.opacity(0.14), in: Capsule())
                    .foregroundStyle(.cyan)
            }
        }
    }

    private func modelRoleCard(_ slot: ArchitectureRoleSlot) -> some View {
        let options = viewModel.candidates(for: slot)
        let currentKey = viewModel.selectionKey(for: slot)
        let selectedCandidate = options.first(where: { $0.id == currentKey })

        return roleCardContainer(
            title: slot.displayName,
            subtitle: slot.subtitle,
            icon: slot.icon,
            accent: slot == .liveDuplex || slot == .fastDecision ? .cyan : (slot == .reasoner ? .purple : .blue)
        ) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    Picker(slot.displayName, selection: Binding(
                        get: { currentKey },
                        set: { viewModel.setSelectionKey($0, for: slot) }
                    )) {
                        Text(slot == .reasoner ? "Optional / None" : "Select a model…").tag("")
                        ForEach(options) { candidate in
                            Text(candidate.pickerLabel).tag(candidate.id)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 460, alignment: .leading)

                    if let chosen = selectedCandidate {
                        HStack(spacing: 5) {
                            ForEach(chosen.capabilities, id: \.self) { cap in
                                Text(cap.displayName)
                                    .font(.system(size: 9, weight: .semibold))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color.white.opacity(0.08), in: Capsule())
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }

                    Spacer()

                    Button("Connect Provider →") {
                        viewModel.onOpenProviders()
                    }
                    .buttonStyle(.borderless)
                    .font(.system(size: 11))
                }

                if options.isEmpty {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text("No connected provider currently exposes a \(slot.displayName.lowercased()) model. Connect one under Providers & Models or toggle 'Show unconnected providers'.")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                } else if let chosen = selectedCandidate, !chosen.isProviderConfigured {
                    HStack(spacing: 8) {
                        Image(systemName: "key.fill")
                            .foregroundStyle(.orange)
                        Text("\(chosen.providerName) needs credentials before it can run live.")
                            .font(.system(size: 11))
                            .foregroundStyle(.orange)
                        Button("Configure Key / OAuth →") {
                            viewModel.onOpenProviders()
                        }
                        .controlSize(.mini)
                    }
                }
            }
        }
    }

    private var speechInputRoleCard: some View {
        let allowedSTT: [STTEngineChoice] = viewModel.settings.operatingMode == .localCascade
            ? [.appleSpeech, .hexCLI, .hexWithAppleFallback]
            : STTEngineChoice.allCases

        return roleCardContainer(
            title: "Speech Input (STT)",
            subtitle: "Transcribes spoken commands and updates live partials for instant predictive previews.",
            icon: "mic.fill",
            accent: .green
        ) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 12) {
                    Picker("STT Engine", selection: $viewModel.settings.sttEngine) {
                        ForEach(allowedSTT) { opt in
                            Text(opt.displayName).tag(opt)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 420)
                    .onChange(of: viewModel.settings.sttEngine) { _, _ in
                        viewModel.save(message: "Updated Speech Input (STT).")
                    }
                    Spacer()
                }

                if viewModel.settings.sttEngine == .hexCLI {
                    HStack(spacing: 6) {
                        Image(systemName: viewModel.hexBinaryDetectedPath != nil ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .foregroundStyle(viewModel.hexBinaryDetectedPath != nil ? .green : .orange)
                        Text(viewModel.hexBinaryDetectedPath != nil
                            ? "Hex Parakeet ready (\(viewModel.hexBinaryDetectedPath!))."
                            : "Hex CLI not found at /opt/homebrew/bin/hex — automatically using Apple Speech.")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private var voiceOutputRoleCard: some View {
        let voiceCandidates = viewModel.candidates(for: .voiceOutput)

        return roleCardContainer(
            title: "Voice Output (TTS)",
            subtitle: "Speaks brief confirmations and conversational replies (when Feedback Mode is not Silent HUD).",
            icon: "speaker.wave.2.fill",
            accent: .orange
        ) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 12) {
                    Picker("Voice Engine", selection: $viewModel.settings.ttsEngine) {
                        ForEach(TTSEngineChoice.allCases) { opt in
                            Text(opt.displayName).tag(opt)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 380)
                    .onChange(of: viewModel.settings.ttsEngine) { _, _ in
                        viewModel.handleTTSEngineChanged()
                    }

                    Button {
                        viewModel.testVoice()
                    } label: {
                        Label(viewModel.isTestingVoice ? "Speaking…" : "Test Voice", systemImage: "speaker.wave.2")
                    }
                    .disabled(viewModel.isTestingVoice)

                    Spacer()
                }

                if viewModel.settings.ttsEngine == .providerDefault {
                    HStack(spacing: 10) {
                        Picker("Voice Model", selection: Binding(
                            get: { viewModel.selectionKey(for: .voiceOutput) },
                            set: { viewModel.setSelectionKey($0, for: .voiceOutput) }
                        )) {
                            Text("Select a Voice / TTS model…").tag("")
                            ForEach(voiceCandidates) { candidate in
                                Text(candidate.pickerLabel).tag(candidate.id)
                            }
                        }
                        .labelsHidden()
                        .frame(maxWidth: 420)

                        if voiceCandidates.isEmpty {
                            Button("Connect Voice Provider →") {
                                viewModel.onOpenProviders()
                            }
                            .controlSize(.small)
                        }
                    }
                } else if viewModel.settings.ttsEngine == .appleAVSpeech {
                    HStack(spacing: 10) {
                        Text("System Voice")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                        Picker(
                            "System Voice",
                            selection: Binding(
                                get: { viewModel.settings.preferredVoiceIdentifier ?? "" },
                                set: { newVal in
                                    viewModel.settings.preferredVoiceIdentifier = newVal.isEmpty ? nil : newVal
                                    viewModel.save(message: "Updated system voice.")
                                }
                            )
                        ) {
                            Text("Automatic (Best Neural / Siri Natural Voice)").tag("")
                            ForEach(viewModel.availableVoices) { voice in
                                Text("\(voice.name) (\(voice.language))\(voice.isEnhancedOrPremium ? " ★" : "")")
                                    .tag(voice.id)
                            }
                        }
                        .labelsHidden()
                        .frame(maxWidth: 360)
                    }
                }

                if [.openAI, .gemini, .elevenLabs, .kokoroLocal].contains(viewModel.settings.ttsEngine) {
                    VStack(alignment: .leading, spacing: 6) {
                        if viewModel.settings.ttsEngine == .kokoroLocal {
                            HStack(spacing: 8) {
                                TextField("http://127.0.0.1:8880/v1/audio/speech", text: Binding(
                                    get: { viewModel.settings.ttsBaseURL ?? "" },
                                    set: { viewModel.settings.ttsBaseURL = $0.isEmpty ? nil : $0 }
                                ))
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 11, design: .monospaced))
                                .onSubmit { viewModel.save() }

                                TextField("Voice (af_heart)", text: Binding(
                                    get: { viewModel.settings.ttsVoiceName ?? "" },
                                    set: { viewModel.settings.ttsVoiceName = $0.isEmpty ? nil : $0 }
                                ))
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 140)
                                .onSubmit { viewModel.save() }
                            }
                        }
                        HStack(spacing: 8) {
                            SecureField("Optional dedicated API key (leave blank to reuse Provider key)", text: $viewModel.ttsAPIKeyInput)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 11))
                            Button("Save Key") { viewModel.saveTTSKey() }
                                .disabled(viewModel.ttsAPIKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            if viewModel.hasDedicatedTTSKey {
                                Button("Clear") { viewModel.clearTTSKey() }
                            }
                        }
                        if viewModel.hasDedicatedTTSKey {
                            Label("Dedicated API key stored in Keychain", systemImage: "lock.shield.fill")
                                .font(.system(size: 10))
                                .foregroundStyle(.green)
                        } else if let reused = viewModel.reusingProviderKeyName {
                            Label("Reusing \(reused) key from Providers", systemImage: "checkmark.seal.fill")
                                .font(.system(size: 10))
                                .foregroundStyle(.cyan)
                        }
                    }
                }
            }
        }
    }

    private var duplexAudioNoticeCard: some View {
        roleCardContainer(
            title: "Integrated Audio I/O",
            subtitle: "Handled directly by the Live Voice & Video model — no separate STT or TTS model required.",
            icon: "waveform.and.mic",
            accent: .teal
        ) {
            HStack(spacing: 12) {
                Text("16 kHz microphone input and 24 kHz neural audio replies stream end-to-end with <15ms barge-in interruption.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Toggle Live Duplex (⌘⇧D)") {
                    viewModel.onStartLiveDuplex()
                }
                .controlSize(.small)
            }
        }
    }

    private func roleCardContainer<Content: View>(
        title: String,
        subtitle: String,
        icon: String,
        accent: Color,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(accent)
                    .frame(width: 24, height: 24)
                    .background(accent.opacity(0.15), in: RoundedRectangle(cornerRadius: 6))
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.system(size: 13, weight: .semibold))
                    Text(subtitle).font(.system(size: 11)).foregroundStyle(.secondary)
                }
            }
            content()
        }
        .padding(14)
        .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color.white.opacity(0.08), lineWidth: 1)
        )
    }
}
