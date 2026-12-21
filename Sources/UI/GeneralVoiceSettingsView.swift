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
    public let onOpenModelRoles: () -> Void

    public init(
        settingsStore: SettingsStore,
        providerManager: ProviderManager? = nil,
        onFeedbackModeChanged: @escaping (FeedbackMode) -> Void = { _ in },
        onSettingsSaved: @escaping (WingsuitSettings) -> Void = { _ in },
        onTestVoice: @escaping @Sendable (String) async -> String = { _ in "" },
        onLaunchSetupWizard: @escaping () -> Void = {},
        onResetConfig: @escaping () -> Void = {},
        onOpenModelRoles: @escaping () -> Void = {}
    ) {
        self.settingsStore = settingsStore
        self.providerManager = providerManager
        self.settings = settingsStore.current()
        self.onFeedbackModeChanged = onFeedbackModeChanged
        self.onSettingsSaved = onSettingsSaved
        self.onTestVoice = onTestVoice
        self.onLaunchSetupWizard = onLaunchSetupWizard
        self.onResetConfig = onResetConfig
        self.onOpenModelRoles = onOpenModelRoles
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
        settings.cognitiveEngine = settings.operatingMode.backingCognitiveEngine
        settingsStore.save(settings)
        onFeedbackModeChanged(settings.defaultFeedbackMode)
        onSettingsSaved(settings)
        statusMessage = "Saved Mode & Behavior preferences."
    }

    public func selectOperatingMode(_ mode: OperatingModeChoice) {
        settings.operatingMode = mode
        settings.audioIOMode = mode.defaultAudioIO
        if mode == .liveDuplex {
            settings.localOnlyGuard = false
        }
        settings.cognitiveEngine = mode.backingCognitiveEngine
        save()
    }

    public func selectAudioIOMode(_ audioIO: AudioIOMode) {
        if settings.operatingMode == .liveDuplex {
            settings.audioIOMode = .liveAudio
        } else {
            settings.audioIOMode = audioIO
        }
        save()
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
            statusMessage = "Saved API key locally for \(settings.ttsEngine.displayName)."
        } catch {
            statusMessage = "Failed saving credential: \(error.localizedDescription)"
        }
    }

    public func clearTTSKey() {
        guard let providerManager else { return }
        try? providerManager.clearTTSSecret(for: settings.ttsEngine)
        refreshTTSKeyStatus()
        statusMessage = "Removed dedicated API key for \(settings.ttsEngine.displayName)."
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

                // Operating Mode Selection Cards (2 Genuine Architectures)
                sectionCard(
                    title: "Operating Mode",
                    subtitle: "Compare the baseline Skydive-style Live Duplex architecture against the composable Hybrid Stack."
                ) {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 10) {
                            ForEach(OperatingModeChoice.allCases) { mode in
                                let selected = viewModel.settings.operatingMode == mode
                                Button {
                                    viewModel.selectOperatingMode(mode)
                                } label: {
                                    VStack(alignment: .leading, spacing: 5) {
                                        HStack {
                                            Text(mode.shortTitle)
                                                .font(.system(size: 13, weight: .semibold))
                                                .foregroundStyle(.primary)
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
                                        Text(mode.subtitle)
                                            .font(.system(size: 11))
                                            .foregroundStyle(.secondary)
                                            .fixedSize(horizontal: false, vertical: true)
                                        Spacer(minLength: 2)
                                        Text(mode.pipelineSummary)
                                            .font(.system(size: 10, weight: .medium))
                                            .foregroundStyle(selected ? .cyan : .secondary)
                                    }
                                    .frame(maxWidth: .infinity, minHeight: 96, alignment: .topLeading)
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

                        if viewModel.settings.operatingMode == .hybrid {
                            Toggle("Local-Only Guard (Apple Silicon only — block all cloud API calls)", isOn: $viewModel.settings.localOnlyGuard)
                                .font(.system(size: 12))
                                .onChange(of: viewModel.settings.localOnlyGuard) { _, _ in viewModel.save() }
                        }

                        HStack {
                            Text("Pipeline: \(viewModel.settings.operatingMode.pipelineSummary(audioIO: viewModel.settings.audioIOMode))")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button {
                                viewModel.onOpenModelRoles()
                            } label: {
                                Label("Configure Model Roles →", systemImage: "arrow.triangle.branch")
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        }
                    }
                }

                // Independent Audio I/O Front-End (only configurable in Hybrid Stack)
                let duplexLocked = (viewModel.settings.operatingMode == .liveDuplex)
                sectionCard(
                    title: duplexLocked ? "Audio I/O Front-End (Built into Live Duplex)" : "Audio I/O Front-End (Independent of Cognitive Stack)",
                    subtitle: duplexLocked
                        ? "Live Duplex handles real-time voice natively — switch to Hybrid Stack to choose modular STT + TTS."
                        : "Choose whether voice input/output uses modular STT + TTS or a streaming Live Audio model."
                ) {
                    HStack(spacing: 10) {
                        ForEach(AudioIOMode.allCases) { audio in
                            let isUnavailable = duplexLocked && audio == .sttTTS
                            let selected = duplexLocked ? (audio == .liveAudio) : (viewModel.settings.audioIOMode == audio)
                            Button {
                                guard !isUnavailable else { return }
                                viewModel.selectAudioIOMode(audio)
                            } label: {
                                VStack(alignment: .leading, spacing: 5) {
                                    HStack {
                                        Image(systemName: audio.symbolName)
                                            .font(.system(size: 13, weight: .semibold))
                                            .foregroundStyle(selected ? .teal : .secondary)
                                        Text(audio.displayName)
                                            .font(.system(size: 13, weight: .semibold))
                                            .foregroundStyle(.primary)
                                        Spacer()
                                        if selected {
                                            Text(duplexLocked ? "BUILT-IN" : "ACTIVE")
                                                .font(.system(size: 9, weight: .bold))
                                                .foregroundStyle(.teal)
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 2)
                                                .background(Color.teal.opacity(0.18), in: Capsule())
                                        } else if isUnavailable {
                                            Text("HYBRID ONLY")
                                                .font(.system(size: 9, weight: .bold))
                                                .foregroundStyle(.secondary)
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 2)
                                                .background(Color.white.opacity(0.08), in: Capsule())
                                        }
                                    }
                                    Text(audio.subtitle)
                                        .font(.system(size: 11))
                                        .foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                .frame(maxWidth: .infinity, minHeight: 74, alignment: .topLeading)
                                .padding(10)
                                .background(
                                    selected ? Color.teal.opacity(0.12) : Color.white.opacity(0.04),
                                    in: RoundedRectangle(cornerRadius: 9)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 9)
                                        .stroke(selected ? Color.teal.opacity(0.7) : Color.white.opacity(0.08), lineWidth: 1)
                                )
                            }
                            .buttonStyle(.plain)
                            .disabled(isUnavailable)
                            .opacity(isUnavailable ? 0.42 : 1.0)
                        }
                    }
                }

                // Workspace Behavior & Audio Safety
                sectionCard(
                    title: "Workspace Behavior & Safety",
                    subtitle: "Control screen sharing privacy, command grace window, and hardware microphone shielding."
                ) {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 14) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Workspace Profile")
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

                        Toggle("Enable Microphone Listening Automatically on Launch (Toggle: ⌘⇧L)", isOn: $viewModel.settings.listeningEnabledByDefault)
                            .onChange(of: viewModel.settings.listeningEnabledByDefault) { _, _ in viewModel.save() }

                        VStack(alignment: .leading, spacing: 6) {
                            Text("Voice Input Trigger")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(.secondary)
                            HStack(spacing: 12) {
                                Picker("Voice Input Trigger", selection: $viewModel.settings.voiceActivationMode) {
                                    ForEach(VoiceActivationMode.allCases) { opt in
                                        Text(opt.displayName).tag(opt)
                                    }
                                }
                                .labelsHidden()
                                .frame(maxWidth: 260)
                                .onChange(of: viewModel.settings.voiceActivationMode) { _, _ in viewModel.save() }

                                if viewModel.settings.voiceActivationMode == .pushToTalk {
                                    Picker("Push-to-Talk Key", selection: $viewModel.settings.pushToTalkKey) {
                                        ForEach(PushToTalkKeyChoice.allCases) { key in
                                            Text(key.displayName).tag(key)
                                        }
                                    }
                                    .labelsHidden()
                                    .frame(maxWidth: 210)
                                    .onChange(of: viewModel.settings.pushToTalkKey) { _, _ in viewModel.save() }
                                }
                            }
                            Text(viewModel.settings.voiceActivationMode.subtitle)
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)

                            if viewModel.settings.voiceActivationMode == .pushToTalk {
                                Stepper(
                                    "Live Duplex Idle Auto-Sleep (saves spend): \(viewModel.settings.liveDuplexIdleSleepSec)s",
                                    value: $viewModel.settings.liveDuplexIdleSleepSec,
                                    in: 10...300,
                                    step: 5
                                )
                                .font(.system(size: 11.5))
                                .onChange(of: viewModel.settings.liveDuplexIdleSleepSec) { _, _ in viewModel.save() }
                            }
                        }

                        Toggle("Shield Microphone from Computer Audio (YouTube / Media Bleed Cancellation)", isOn: $viewModel.settings.suppressMicDuringSystemAudio)
                            .onChange(of: viewModel.settings.suppressMicDuringSystemAudio) { _, _ in viewModel.save() }

                        Stepper(
                            "Predictive Paint Grace Window: \(viewModel.settings.predictivePaintGraceMs) ms",
                            value: $viewModel.settings.predictivePaintGraceMs,
                            in: 0...1000,
                            step: 50
                        )
                        .font(.system(size: 12))
                        .onChange(of: viewModel.settings.predictivePaintGraceMs) { _, _ in viewModel.save() }

                        Stepper(
                            "Conversational Voice Auto-Revert Idle Timeout: \(viewModel.settings.conversationalIdleTimeoutSec)s",
                            value: $viewModel.settings.conversationalIdleTimeoutSec,
                            in: 10...300,
                            step: 5
                        )
                        .font(.system(size: 12))
                        .onChange(of: viewModel.settings.conversationalIdleTimeoutSec) { _, _ in viewModel.save() }

                        Toggle("Record Scrubbed Replay Traces (~/.config/wingsuit/traces/)", isOn: $viewModel.settings.traceRecordingEnabled)
                            .onChange(of: viewModel.settings.traceRecordingEnabled) { _, _ in viewModel.save() }
                    }
                }

                // Role Pipeline Link
                sectionCard(
                    title: "AI Models, Speech Input (STT) & Voice Output (TTS)",
                    subtitle: "Choose specific capability-filtered models and audio I/O for \(viewModel.settings.operatingMode.shortTitle)."
                ) {
                    HStack {
                        Text("Active Pipeline: \(viewModel.settings.operatingMode.pipelineSummary(audioIO: viewModel.settings.audioIOMode))")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button {
                            viewModel.onOpenModelRoles()
                        } label: {
                            Label("Open Model Roles →", systemImage: "arrow.triangle.branch")
                        }
                        .controlSize(.small)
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
                        shortcutRow("⌘ ⇧ D", "Toggle Full-Duplex Live Mode ON / OFF")
                        shortcutRow("⌘ ⇧ L", "Toggle Microphone Listening ON / OFF")
                        shortcutRow("⌘ ⇧ V", "Cycle Feedback Mode (Silent / Speak / Live)")
                        shortcutRow(viewModel.settings.pushToTalkKey.shortKeycap, "Push-to-Talk (when Push-to-Talk trigger enabled)")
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
