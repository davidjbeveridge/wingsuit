import SwiftUI
import WingsuitActuators
import WingsuitCore
import WingsuitSensors

@MainActor
public final class GeneralVoiceViewModel: ObservableObject {
    @Published public var settings: WingsuitSettings
    @Published public var availableVoices: [VoiceOption] = []
    @Published public var statusMessage: String?
    @Published public var showResetAlert: Bool = false
    @Published public var ttsAPIKeyInput: String = ""
    @Published public var hasDedicatedTTSKey: Bool = false
    @Published public var reusingProviderKeyName: String? = nil
    @Published public var hexBinaryDetectedPath: String? = nil
    @Published public var isTestingVoice: Bool = false

    public let settingsStore: SettingsStore
    public let providerManager: ProviderManager?
    public let onFeedbackModeChanged: (FeedbackMode) -> Void
    public let onSettingsSaved: (WingsuitSettings) -> Void
    public let onTestVoice: @Sendable (String) async -> String
    public let onLaunchSetupWizard: () -> Void
    public let onResetConfig: () -> Void

    public init(
        settingsStore: SettingsStore,
        providerManager: ProviderManager? = nil,
        onFeedbackModeChanged: @escaping (FeedbackMode) -> Void = { _ in },
        onSettingsSaved: @escaping (WingsuitSettings) -> Void = { _ in },
        onTestVoice: @escaping @Sendable (String) async -> String = { _ in "" },
        onLaunchSetupWizard: @escaping () -> Void = {},
        onResetConfig: @escaping () -> Void = {}
    ) {
        self.settingsStore = settingsStore
        self.providerManager = providerManager
        self.settings = settingsStore.current()
        self.onFeedbackModeChanged = onFeedbackModeChanged
        self.onSettingsSaved = onSettingsSaved
        self.onTestVoice = onTestVoice
        self.onLaunchSetupWizard = onLaunchSetupWizard
        self.onResetConfig = onResetConfig
        refreshTTSKeyStatus()
        self.hexBinaryDetectedPath = HexAudioBridge.findHexBinaryPath()
    }

    public func reload() {
        var loaded = settingsStore.current()
        if let legacyVoice = loaded.preferredVoiceIdentifier,
           VoiceFeedbackController.isNoveltyVoiceIdentifier(legacyVoice) {
            loaded.preferredVoiceIdentifier = nil
            settingsStore.save(loaded)
        }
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

    public func save() {
        settingsStore.save(settings)
        onFeedbackModeChanged(settings.defaultFeedbackMode)
        onSettingsSaved(settings)
        statusMessage = "Saved General & Voice preferences."
    }

    public func handleTTSEngineChanged() {
        settings.ttsVoiceName = nil
        settings.ttsModel = nil
        settings.ttsStyleInstructions = nil
        ttsAPIKeyInput = ""
        refreshTTSKeyStatus()
        save()
    }

    public func refreshTTSKeyStatus() {
        let engine = settings.ttsEngine
        hasDedicatedTTSKey = providerManager?.hasTTSSecret(for: engine) ?? false
        switch engine {
        case .openAI:
            if !hasDedicatedTTSKey, providerManager?.resolvedOpenAITTSKey() != nil {
                reusingProviderKeyName = "OpenAI API"
            } else {
                reusingProviderKeyName = nil
            }
        case .gemini:
            if !hasDedicatedTTSKey, providerManager?.resolvedGeminiTTSKey() != nil {
                reusingProviderKeyName = "Google Gemini"
            } else {
                reusingProviderKeyName = nil
            }
        default:
            reusingProviderKeyName = nil
        }
    }

    public func saveTTSKey() {
        guard let providerManager else { return }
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
        guard let providerManager else { return }
        try? providerManager.clearTTSSecret(for: settings.ttsEngine)
        refreshTTSKeyStatus()
        statusMessage = "Removed dedicated Keychain key for \(settings.ttsEngine.displayName)."
    }

    public func selectFeedbackMode(_ mode: FeedbackMode) {
        settings.defaultFeedbackMode = mode
        save()
    }

    public func testVoice() {
        guard !isTestingVoice else { return }
        isTestingVoice = true
        let sample = "Wingsuit voice feedback is ready. Hardware echo cancellation is active."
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

public struct GeneralVoiceSettingsView: View {
    @ObservedObject public var viewModel: GeneralVoiceViewModel

    public init(viewModel: GeneralVoiceViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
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

                // Feedback Mode Cards
                sectionCard(
                    title: "Default Talk-Back Feedback Mode",
                    subtitle: "Toggle any time on the floating pill or with ⌘⇧V so you are never trapped in full-duplex audio."
                ) {
                    HStack(spacing: 10) {
                        ForEach(FeedbackMode.allCases) { mode in
                            let selected = viewModel.settings.defaultFeedbackMode == mode
                            Button {
                                viewModel.selectFeedbackMode(mode)
                            } label: {
                                VStack(alignment: .leading, spacing: 6) {
                                    HStack {
                                        Image(systemName: mode.symbolName)
                                            .font(.system(size: 14, weight: .semibold))
                                            .foregroundStyle(selected ? .cyan : .secondary)
                                        Spacer()
                                        if selected {
                                            Text("ACTIVE")
                                                .font(.system(size: 9, weight: .bold))
                                                .foregroundStyle(.cyan)
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 2)
                                                .background(Color.cyan.opacity(0.18), in: Capsule())
                                        }
                                    }
                                    Text(mode.displayName)
                                        .font(.system(size: 13, weight: .semibold))
                                        .foregroundStyle(.primary)
                                    Text(mode.subtitle)
                                        .font(.system(size: 11))
                                        .foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                .frame(maxWidth: .infinity, minHeight: 92, alignment: .topLeading)
                                .padding(10)
                                .background(
                                    selected ? Color.cyan.opacity(0.12) : Color.white.opacity(0.04),
                                    in: RoundedRectangle(cornerRadius: 9)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 9)
                                        .stroke(selected ? Color.cyan.opacity(0.7) : Color.white.opacity(0.08), lineWidth: 1)
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                // Audio & Speech Engines
                sectionCard(
                    title: "Cognitive Kernel & Engine Architecture (v3)",
                    subtitle: "Switch between all 4 inference engines on the frozen 5-layer shell (or toggle v2 Legacy)."
                ) {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 14) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Runtime Kernel")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(.secondary)
                                Picker("Runtime Kernel", selection: $viewModel.settings.kernelArchitecture) {
                                    ForEach(KernelArchitectureChoice.allCases) { opt in
                                        Text(opt.displayName).tag(opt)
                                    }
                                }
                                .labelsHidden()
                                .onChange(of: viewModel.settings.kernelArchitecture) { _, _ in viewModel.save() }
                            }

                            VStack(alignment: .leading, spacing: 4) {
                                Text("Active Cognitive Engine (Layer 3)")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(.secondary)
                                Picker("Cognitive Engine", selection: $viewModel.settings.cognitiveEngine) {
                                    ForEach(CognitiveEngineChoice.allCases) { opt in
                                        Text(opt.displayName).tag(opt)
                                    }
                                }
                                .labelsHidden()
                                .onChange(of: viewModel.settings.cognitiveEngine) { _, _ in viewModel.save() }
                            }
                        }

                        HStack(spacing: 14) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Workspace Profile (Layer 6)")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(.secondary)
                                Picker("Workspace Profile", selection: $viewModel.settings.workspaceProfile) {
                                    ForEach(WorkspaceProfileChoice.allCases) { opt in
                                        Text(opt.displayName).tag(opt)
                                    }
                                }
                                .labelsHidden()
                                .onChange(of: viewModel.settings.workspaceProfile) { _, _ in viewModel.save() }
                            }

                            Spacer()
                        }

                        Stepper(
                            "Predictive Paint Grace Window: \(viewModel.settings.predictivePaintGraceMs) ms",
                            value: $viewModel.settings.predictivePaintGraceMs,
                            in: 0...1000,
                            step: 50
                        )
                        .font(.system(size: 12))
                        .onChange(of: viewModel.settings.predictivePaintGraceMs) { _, _ in viewModel.save() }

                        Toggle("Record Scrubbed Replay Traces (~/.config/wingsuit/traces/)", isOn: $viewModel.settings.traceRecordingEnabled)
                            .onChange(of: viewModel.settings.traceRecordingEnabled) { _, _ in viewModel.save() }
                    }
                }

                sectionCard(
                    title: "Audio Pipeline & Speech Engines",
                    subtitle: "Hardware Acoustic Echo Cancellation (AEC) keeps Wingsuit's talk-back from triggering your mic."
                ) {
                    VStack(alignment: .leading, spacing: 12) {
                        Toggle("Enable Microphone Listening Automatically on Launch (Toggle: ⌘⇧L)", isOn: $viewModel.settings.listeningEnabledByDefault)
                            .onChange(of: viewModel.settings.listeningEnabledByDefault) { _, _ in viewModel.save() }

                        Toggle("Shield Microphone from Computer Audio (YouTube / Media Bleed Cancellation)", isOn: $viewModel.settings.suppressMicDuringSystemAudio)
                            .onChange(of: viewModel.settings.suppressMicDuringSystemAudio) { _, _ in viewModel.save() }

                        HStack(spacing: 16) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Speech-to-Text (STT)")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(.secondary)
                                Picker("STT Engine", selection: $viewModel.settings.sttEngine) {
                                    ForEach(STTEngineChoice.allCases) { opt in
                                        Text(opt.displayName).tag(opt)
                                    }
                                }
                                .labelsHidden()
                                .onChange(of: viewModel.settings.sttEngine) { _, _ in viewModel.save() }
                            }

                            VStack(alignment: .leading, spacing: 4) {
                                Text("Talk-Back Text-to-Speech (TTS)")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(.secondary)
                                Picker("TTS Engine", selection: $viewModel.settings.ttsEngine) {
                                    ForEach(TTSEngineChoice.allCases) { opt in
                                        Text(opt.displayName).tag(opt)
                                    }
                                }
                                .labelsHidden()
                                .onChange(of: viewModel.settings.ttsEngine) { _, _ in
                                    viewModel.handleTTSEngineChanged()
                                }
                            }
                        }

                        if viewModel.settings.sttEngine == .hexCLI {
                            HStack(spacing: 8) {
                                Image(systemName: viewModel.hexBinaryDetectedPath != nil ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                    .foregroundStyle(viewModel.hexBinaryDetectedPath != nil ? .green : .orange)
                                Text(viewModel.hexBinaryDetectedPath != nil
                                    ? "Hex Parakeet ready (\(viewModel.hexBinaryDetectedPath!)) — uses VAD + `hex transcribe` cleanly alongside Hex.app."
                                    : "Hex CLI not found at /opt/homebrew/bin/hex — automatically using Apple Speech.")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                            }
                        }

                        ttsEngineDetailSection

                        Stepper(
                            "Conversational Voice Auto-Revert Idle Timeout: \(viewModel.settings.conversationalIdleTimeoutSec)s",
                            value: $viewModel.settings.conversationalIdleTimeoutSec,
                            in: 10...300,
                            step: 5
                        )
                        .font(.system(size: 12))
                        .onChange(of: viewModel.settings.conversationalIdleTimeoutSec) { _, _ in viewModel.save() }
                    }
                }

                // Global Hotkeys Reference
                sectionCard(
                    title: "Global Hotkeys & Gestures",
                    subtitle: "Always-available keyboard controls across every app."
                ) {
                    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                        shortcutRow("⌃ Space", "Show / Hide Floating Pill")
                        shortcutRow("⌘ D", "Focus Inline Hybrid Input Box")
                        shortcutRow("⌘ ⇧ L", "Toggle Microphone Listening ON / OFF")
                        shortcutRow("⌘ ⇧ V", "Cycle Feedback Mode (Silent / Speak / Live)")
                        shortcutRow("Esc × 2", "Hard Abort & Clear Spatial Overlays")
                        shortcutRow("2-Finger Swipe", "Snap Pill to 8 Edge / Corner Positions")
                    }
                }

                // Voice Control Keywords
                sectionCard(
                    title: "Voice Control Delimiters & Override Mode",
                    subtitle: "Quick commands run automatically; optional delimiters buffer long multi-pause commands."
                ) {
                    VStack(spacing: 8) {
                        shortcutRow("hey wingsuit <question>", "Ask Wingsuit any general or screen-aware question (HUD + spoken answer)")
                        shortcutRow("start command … execute", "Buffer a long multi-pause command until 'execute' or 'end command'")
                        shortcutRow("cancel / scratch that / stand down / my controls", "Abort command immediately & enter User Override Mode")
                        shortcutRow("your controls / wingsuit resume / autopilot on", "Exit User Override & resume Wingsuit actions")
                        shortcutRow("stop listening / mute mic", "Mute microphone listening immediately")
                    }
                }

                // Setup & Config Lifecycle
                sectionCard(
                    title: "Onboarding & Configuration Management",
                    subtitle: "Re-run the 60-second First-Launch Setup Wizard or wipe user settings cleanly."
                ) {
                    HStack(spacing: 12) {
                        Button {
                            viewModel.onLaunchSetupWizard()
                        } label: {
                            Label("Launch Setup Wizard…", systemImage: "wand.and.stars")
                        }
                        .buttonStyle(.borderedProminent)

                        Button(role: .destructive) {
                            viewModel.showResetAlert = true
                        } label: {
                            Label("Reset All Configuration…", systemImage: "trash")
                        }

                        Spacer()
                    }
                }
            }
            .padding(20)
        }
        .alert("Reset Wingsuit Configuration?", isPresented: $viewModel.showResetAlert) {
            Button("Cancel", role: .cancel) {}
            Button("Reset & Relaunch Wizard", role: .destructive) {
                viewModel.onResetConfig()
            }
        } message: {
            Text("This removes ~/.config/wingsuit/ providers, routines, custom settings, and resets onboarding so you can walk through First-Launch Setup cleanly. Your macOS TCC permissions remain intact.")
        }
    }

    @ViewBuilder
    private var ttsEngineDetailSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            switch viewModel.settings.ttsEngine {
            case .appleAVSpeech:
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("System Voice (Siri Natural / Enhanced)")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                        Picker(
                            "Voice",
                            selection: Binding(
                                get: { viewModel.settings.preferredVoiceIdentifier ?? "" },
                                set: { newVal in
                                    viewModel.settings.preferredVoiceIdentifier = newVal.isEmpty ? nil : newVal
                                    viewModel.save()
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
                    }
                    testVoiceButton
                        .padding(.top, 16)
                }

            case .openAI:
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Voice")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                        Picker("OpenAI Voice", selection: optionalStringBinding(\.ttsVoiceName, defaultValue: "coral")) {
                            ForEach(["coral", "ash", "ballad", "sage", "verse", "alloy", "nova", "echo", "onyx", "shimmer"], id: \.self) { v in
                                Text(v).tag(v)
                            }
                        }
                        .labelsHidden()
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Model")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                        Picker("OpenAI TTS Model", selection: optionalStringBinding(\.ttsModel, defaultValue: "gpt-4o-mini-tts")) {
                            Text("gpt-4o-mini-tts (Expressive)").tag("gpt-4o-mini-tts")
                            Text("tts-1 (Low Latency)").tag("tts-1")
                            Text("tts-1-hd (HD)").tag("tts-1-hd")
                        }
                        .labelsHidden()
                    }
                    testVoiceButton
                        .padding(.top, 16)
                }
                TextField(
                    "Voice tone instructions (optional, e.g. Warm conversational tone, crisp pacing)",
                    text: optionalTextBinding(\.ttsStyleInstructions)
                )
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 11))
                .onSubmit { viewModel.save() }
                ttsKeychainRow(placeholder: "OpenAI API Key (sk-..., optional if already set in Providers)")

            case .gemini:
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Gemini Prebuilt Voice")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                        Picker("Gemini Voice", selection: optionalStringBinding(\.ttsVoiceName, defaultValue: "Kore")) {
                            ForEach(["Kore", "Puck", "Charon", "Fenrir", "Aoede", "Leda", "Zephyr", "Orus"], id: \.self) { v in
                                Text(v).tag(v)
                            }
                        }
                        .labelsHidden()
                    }
                    testVoiceButton
                        .padding(.top, 16)
                }
                ttsKeychainRow(placeholder: "Google Gemini API Key (optional if already set in Providers)")

            case .elevenLabs:
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Preset Voice")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                        Picker("ElevenLabs Voice", selection: optionalStringBinding(\.ttsVoiceName, defaultValue: "21m00Tcm4TlvDq8ikWAM")) {
                            Text("Rachel (Warm Neutral)").tag("21m00Tcm4TlvDq8ikWAM")
                            Text("Aria (Expressive)").tag("9BWtsMINqrJLrRacOk9x")
                            Text("Sarah (Soft Conversational)").tag("EXAVITQu4vr4xnSDxMaL")
                            Text("Roger (Confident)").tag("CwhRBWXzGAHq8TQ4Fs17")
                            Text("Adam (Deep)").tag("pNInz6obpgDQGcFmaJgB")
                            Text("Charlie (Casual)").tag("IKne3meq5aSn9XLyUdCD")
                        }
                        .labelsHidden()
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Custom Voice ID")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                        TextField("Voice ID", text: optionalTextBinding(\.ttsVoiceName))
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 11))
                            .frame(width: 190)
                            .onSubmit { viewModel.save() }
                    }
                    testVoiceButton
                        .padding(.top, 16)
                }
                ttsKeychainRow(placeholder: "ElevenLabs API Key (xi-api-key)")

            case .kokoroLocal:
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Local TTS Endpoint (OpenAI /v1/audio/speech)")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                        TextField("http://127.0.0.1:8880/v1/audio/speech", text: optionalTextBinding(\.ttsBaseURL))
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 11))
                            .onSubmit { viewModel.save() }
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Voice")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                        TextField("af_heart", text: optionalTextBinding(\.ttsVoiceName))
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 11))
                            .frame(width: 110)
                            .onSubmit { viewModel.save() }
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Model")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                        TextField("kokoro", text: optionalTextBinding(\.ttsModel))
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 11))
                            .frame(width: 110)
                            .onSubmit { viewModel.save() }
                    }
                    testVoiceButton
                        .padding(.top, 16)
                }
                ttsKeychainRow(placeholder: "Optional Bearer Token (leave blank for local unauthenticated servers)")

            case .providerDefault:
                VStack(alignment: .leading, spacing: 6) {
                    if let voiceProf = viewModel.providerManager?.defaultProfile(for: .voice) {
                        HStack(spacing: 8) {
                            Label(
                                "Active Voice Provider: \(voiceProf.name) (\(voiceProf.effectiveModel(for: .voice)))",
                                systemImage: "waveform.circle.fill"
                            )
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.orange)
                            Spacer()
                            testVoiceButton
                        }
                    } else {
                        HStack(spacing: 8) {
                            Label(
                                "No Voice / TTS provider assigned in Providers & Models — falling back to macOS Built-in Voice.",
                                systemImage: "info.circle"
                            )
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            Spacer()
                            testVoiceButton
                        }
                    }
                    HStack(spacing: 8) {
                        Text("Preferred Voice Name (optional)")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                        TextField("coral / Kore / af_heart", text: optionalTextBinding(\.ttsVoiceName))
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 11))
                            .frame(width: 180)
                    }
                }
            }
        }
        .padding(10)
        .background(Color.white.opacity(0.03), in: RoundedRectangle(cornerRadius: 8))
    }

    private var testVoiceButton: some View {
        Button {
            viewModel.testVoice()
        } label: {
            Label(viewModel.isTestingVoice ? "Speaking…" : "Test Voice", systemImage: "speaker.wave.2")
        }
        .disabled(viewModel.isTestingVoice)
    }

    private func ttsKeychainRow(placeholder: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                SecureField(placeholder, text: $viewModel.ttsAPIKeyInput)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11))
                Button("Save Key") {
                    viewModel.saveTTSKey()
                }
                .disabled(viewModel.ttsAPIKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                if viewModel.hasDedicatedTTSKey {
                    Button("Clear") {
                        viewModel.clearTTSKey()
                    }
                }
            }
            if viewModel.hasDedicatedTTSKey {
                Label("Dedicated API key stored in macOS Keychain", systemImage: "lock.shield.fill")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.green)
            } else if let reused = viewModel.reusingProviderKeyName {
                Label("Reusing \(reused) API key from Providers (or enter a dedicated key above)", systemImage: "checkmark.seal.fill")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.cyan)
            } else if viewModel.settings.ttsEngine != .kokoroLocal {
                Label("No key configured yet — automatically falls back to macOS neural voice", systemImage: "info.circle")
                    .font(.system(size: 10))
                    .foregroundStyle(.orange)
            }
        }
    }

    private func optionalStringBinding(_ keyPath: WritableKeyPath<WingsuitSettings, String?>, defaultValue: String) -> Binding<String> {
        Binding(
            get: {
                let raw = viewModel.settings[keyPath: keyPath] ?? ""
                return raw.isEmpty ? defaultValue : raw
            },
            set: { newVal in
                let trimmed = newVal.trimmingCharacters(in: .whitespacesAndNewlines)
                viewModel.settings[keyPath: keyPath] = trimmed.isEmpty ? nil : trimmed
                viewModel.save()
            }
        )
    }

    private func optionalTextBinding(_ keyPath: WritableKeyPath<WingsuitSettings, String?>) -> Binding<String> {
        Binding(
            get: { viewModel.settings[keyPath: keyPath] ?? "" },
            set: { newVal in
                viewModel.settings[keyPath: keyPath] = newVal.isEmpty ? nil : newVal
                viewModel.save()
            }
        )
    }

    private func shortcutRow(_ keys: String, _ desc: String) -> some View {
        HStack(spacing: 8) {
            Text(keys)
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundStyle(.cyan)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Color.cyan.opacity(0.14), in: RoundedRectangle(cornerRadius: 5))
            Text(desc)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            Spacer()
        }
        .padding(7)
        .background(Color.white.opacity(0.03), in: RoundedRectangle(cornerRadius: 7))
    }

    private func sectionCard<Content: View>(
        title: String,
        subtitle: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13, weight: .semibold))
                Text(subtitle).font(.system(size: 11)).foregroundStyle(.secondary)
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
