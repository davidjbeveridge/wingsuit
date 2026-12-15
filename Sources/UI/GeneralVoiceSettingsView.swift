import SwiftUI
import WingsuitActuators
import WingsuitCore

@MainActor
public final class GeneralVoiceViewModel: ObservableObject {
    @Published public var settings: WingsuitSettings
    @Published public var availableVoices: [VoiceOption] = []
    @Published public var statusMessage: String?
    @Published public var showResetAlert: Bool = false

    public let settingsStore: SettingsStore
    public let onFeedbackModeChanged: (FeedbackMode) -> Void
    public let onSettingsSaved: (WingsuitSettings) -> Void
    public let onTestVoice: (String) -> Void
    public let onLaunchSetupWizard: () -> Void
    public let onResetConfig: () -> Void

    public init(
        settingsStore: SettingsStore,
        onFeedbackModeChanged: @escaping (FeedbackMode) -> Void = { _ in },
        onSettingsSaved: @escaping (WingsuitSettings) -> Void = { _ in },
        onTestVoice: @escaping (String) -> Void = { _ in },
        onLaunchSetupWizard: @escaping () -> Void = {},
        onResetConfig: @escaping () -> Void = {}
    ) {
        self.settingsStore = settingsStore
        self.settings = settingsStore.current()
        self.onFeedbackModeChanged = onFeedbackModeChanged
        self.onSettingsSaved = onSettingsSaved
        self.onTestVoice = onTestVoice
        self.onLaunchSetupWizard = onLaunchSetupWizard
        self.onResetConfig = onResetConfig
    }

    public func reload() {
        settings = settingsStore.current()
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

    public func selectFeedbackMode(_ mode: FeedbackMode) {
        settings.defaultFeedbackMode = mode
        save()
    }

    public func testVoice() {
        onTestVoice("Wingsuit voice feedback is ready. Hardware echo cancellation is active.")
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
                                .onChange(of: viewModel.settings.ttsEngine) { _, _ in viewModel.save() }
                            }
                        }

                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("System Voice (AVSpeech Fallback / Selection)")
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
                                    Text("Automatic (Best Enhanced English Voice)").tag("")
                                    ForEach(viewModel.availableVoices) { voice in
                                        Text("\(voice.name) (\(voice.language))\(voice.isEnhancedOrPremium ? " ★" : "")")
                                            .tag(voice.id)
                                    }
                                }
                                .labelsHidden()
                            }

                            Button {
                                viewModel.testVoice()
                            } label: {
                                Label("Test Voice", systemImage: "speaker.wave.2")
                            }
                            .padding(.top, 16)
                        }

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
