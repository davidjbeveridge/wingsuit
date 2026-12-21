import AppKit
import AVFoundation
import SwiftUI
import WingsuitCore
import WingsuitSensors

@MainActor
public final class SetupWizardViewModel: ObservableObject {
    public enum Step: Int, CaseIterable {
        case permissions = 1
        case mode = 2
        case providers = 3
        case modelSelection = 4

        var title: String {
            switch self {
            case .permissions: return "1. Permissions"
            case .mode: return "2. Mode"
            case .providers: return "3. Providers"
            case .modelSelection: return "4. Models"
            }
        }
    }

    @Published public var currentStep: Step = .permissions
    @Published public var axGranted: Bool = false
    @Published public var screenGranted: Bool = false
    @Published public var micGranted: Bool = false
    @Published public var speechGranted: Bool = false

    @Published public var settings: WingsuitSettings
    @Published public var providerProfiles: [ProviderProfile] = []
    @Published public var activeKeyProviderId: String? = nil
    @Published public var apiKeyInput: String = ""
    @Published public var isAuthenticatingOAuth: Bool = false
    @Published public var providerNotice: String? = nil
    @Published public var providerNoticeIsError: Bool = false
    @Published public var showUnconfiguredModels: Bool = false

    @Published public var mlxReady: Bool = false
    @Published public var isDownloadingMLX: Bool = false
    @Published public var downloadProgress: Double = 0
    @Published public var downloadStatus: String = ""
    @Published public var downloadError: String?

    @Published public var liveTestSucceeded: Bool = false
    @Published public var doneButtonScreenBounds: SemanticRect?

    public let settingsStore: SettingsStore
    public let providerManager: ProviderManager
    public let eventBus: EventBus
    public let onOpenProvidersSettings: () -> Void
    public let onLiveTestTriggered: () -> Void
    public let onSettingsSaved: (WingsuitSettings) -> Void
    public let onCompleted: () -> Void

    private var pollTask: Task<Void, Never>?
    private var eventTask: Task<Void, Never>?

    public init(
        settingsStore: SettingsStore,
        providerManager: ProviderManager,
        eventBus: EventBus,
        onOpenProvidersSettings: @escaping () -> Void = {},
        onLiveTestTriggered: @escaping () -> Void = {},
        onSettingsSaved: @escaping (WingsuitSettings) -> Void = { _ in },
        onCompleted: @escaping () -> Void = {}
    ) {
        self.settingsStore = settingsStore
        self.providerManager = providerManager
        self.eventBus = eventBus
        var loaded = settingsStore.current()
        loaded.roleAssignments = providerManager.resolvedAssignments(from: loaded.roleAssignments, localOnly: loaded.localOnlyGuard)
        self.settings = loaded
        self.onOpenProvidersSettings = onOpenProvidersSettings
        self.onLiveTestTriggered = onLiveTestTriggered
        self.onSettingsSaved = onSettingsSaved
        self.onCompleted = onCompleted
        refreshStatus()
    }

    public func refreshStatus() {
        axGranted = SemanticMapEngine.isAccessibilityTrusted(prompt: false)
        screenGranted = ScreenStream.hasScreenCapturePermission()
        micGranted = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        speechGranted = HexAudioBridge.speechAuthorizationStatus() == .authorized
        mlxReady = providerManager.isLocalMLXModelReady()
        providerProfiles = providerManager.allProfiles()
        var loaded = settingsStore.current()
        loaded.roleAssignments = providerManager.resolvedAssignments(from: settings.roleAssignments, localOnly: loaded.localOnlyGuard)
        settings = loaded
    }

    public func startMonitoring() {
        pollTask?.cancel()
        pollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                if self?.currentStep == .permissions {
                    self?.refreshStatus()
                }
                try? await Task.sleep(for: .seconds(1))
            }
        }

        eventTask?.cancel()
        let stream = eventBus.subscribe()
        eventTask = Task { @MainActor [weak self] in
            for await event in stream {
                guard let self else { break }
                if case .liveTestHighlightRequested = event {
                    self.highlightDoneButton()
                }
            }
        }
    }

    public func stopMonitoring() {
        pollTask?.cancel()
        pollTask = nil
        eventTask?.cancel()
        eventTask = nil
    }

    public func requestAccessibility() {
        _ = SemanticMapEngine.isAccessibilityTrusted(prompt: true)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    public func requestScreenRecording() {
        _ = ScreenStream.requestScreenCapturePermission()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    public func requestMicrophone() {
        AVCaptureDevice.requestAccess(for: .audio) { _ in }
    }

    public func requestSpeechRecognition() {
        HexAudioBridge.requestSpeechAuthorization { _ in }
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_SpeechRecognition") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Step 2: Mode Selection

    public func selectMode(_ mode: OperatingModeChoice) {
        settings.operatingMode = mode
        settings.audioIOMode = mode.defaultAudioIO
        if mode == .liveDuplex {
            settings.localOnlyGuard = false
        }
        settings.cognitiveEngine = mode.backingCognitiveEngine
        settings.roleAssignments = providerManager.resolvedAssignments(from: settings.roleAssignments, localOnly: settings.localOnlyGuard)
        settingsStore.save(settings)
    }

    public func selectAudioIOMode(_ audioIO: AudioIOMode) {
        if settings.operatingMode == .liveDuplex {
            settings.audioIOMode = .liveAudio
        } else {
            settings.audioIOMode = audioIO
        }
        settingsStore.save(settings)
    }

    public func setLocalOnlyGuard(_ enabled: Bool) {
        settings.localOnlyGuard = enabled
        settings.roleAssignments = providerManager.resolvedAssignments(from: settings.roleAssignments, localOnly: enabled)
        settingsStore.save(settings)
    }

    public func applyPreset(_ preset: HybridStackPreset) {
        providerManager.applyPreset(preset, to: &settings)
        settingsStore.save(settings)
    }

    // MARK: - Step 3: Providers

    public func relevantProvidersForCurrentMode() -> [ProviderProfile] {
        let nonAgent = providerProfiles.filter { $0.enabled && $0.category != .localCodingAgents }
        if settings.operatingMode == .hybrid && settings.localOnlyGuard {
            let localOrder = ["apple-intelligence", "wingsuit-local-mlx", "local-ollama", "lm-studio"]
            let rankMap = Dictionary(uniqueKeysWithValues: localOrder.enumerated().map { ($0.element, $0.offset) })
            return nonAgent
                .filter { providerManager.isLocalProfile($0) }
                .sorted { (rankMap[$0.id] ?? 999) < (rankMap[$1.id] ?? 999) }
        }

        let preferredOrder: [String] = (settings.operatingMode == .liveDuplex || settings.audioIOMode == .liveAudio)
            ? ["google-gemini", "openai-oauth", "openai-api", "openrouter", "anthropic", "apple-intelligence", "wingsuit-local-mlx"]
            : ["apple-intelligence", "wingsuit-local-mlx", "google-gemini", "openai-oauth", "anthropic", "openrouter", "openai-api", "local-ollama"]

        let rankMap = Dictionary(uniqueKeysWithValues: preferredOrder.enumerated().map { ($0.element, $0.offset) })
        return nonAgent.sorted { lhs, rhs in
            let lr = rankMap[lhs.id] ?? 999
            let rr = rankMap[rhs.id] ?? 999
            if lr != rr { return lr < rr }
            let lc = providerManager.isProfileConfigured(lhs)
            let rc = providerManager.isProfileConfigured(rhs)
            if lc != rc { return lc && !rc }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    public func providerStatusBadge(_ prof: ProviderProfile) -> (text: String, color: Color)? {
        if prof.kind == .appleIntelligence {
            return ("Ready", .green)
        }
        if prof.kind == .mlxLocal {
            return mlxReady ? ("Downloaded", .teal) : ("Downloadable", .secondary)
        }
        if prof.authMethod == .oauth2 || prof.authMethod == .oauthDeviceFlow {
            return providerManager.oauthTokenSet(for: prof.id) != nil ? ("Connected", .green) : nil
        }
        if prof.authMethod == .none {
            return providerManager.isProfileConfigured(prof) ? ("Local", .teal) : nil
        }
        return providerManager.hasSecret(for: prof.id) ? ("Configured", .green) : nil
    }

    public func saveAPIKey(for providerId: String) {
        let trimmed = apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        do {
            try providerManager.setAPIKey(trimmed, for: providerId)
            apiKeyInput = ""
            activeKeyProviderId = nil
            providerProfiles = providerManager.allProfiles()
            settings.roleAssignments = providerManager.resolvedAssignments(from: settings.roleAssignments)
            settingsStore.save(settings)
            providerNoticeIsError = false
            providerNotice = "Saved credential locally."
        } catch {
            providerNoticeIsError = true
            providerNotice = "Failed saving credential: \(error.localizedDescription)"
        }
    }

    public func signInOAuth(for prof: ProviderProfile) {
        if prof.authMethod == .oauthDeviceFlow {
            providerNoticeIsError = true
            providerNotice = "Open Full Provider Settings to complete GitHub Device Flow."
            return
        }
        guard prof.oauthConfig?.flowStyle == .openRouterPKCE || !(prof.oauthConfig?.clientId ?? "").isEmpty else {
            providerNoticeIsError = true
            providerNotice = "Enter OAuth Client ID in Full Provider Settings or use an API Key."
            return
        }
        isAuthenticatingOAuth = true
        providerNotice = nil
        let id = prof.id
        Task { @MainActor [weak self, providerManager] in
            do {
                _ = try await providerManager.startOAuthPKCE(for: id)
                guard let self else { return }
                self.providerProfiles = providerManager.allProfiles()
                self.settings.roleAssignments = providerManager.resolvedAssignments(from: self.settings.roleAssignments)
                self.settingsStore.save(self.settings)
                self.providerNoticeIsError = false
                self.providerNotice = "Connected \(prof.name) via OAuth."
            } catch {
                self?.providerNoticeIsError = true
                self?.providerNotice = "OAuth failed: \(error.localizedDescription)"
            }
            self?.isAuthenticatingOAuth = false
        }
    }

    public func importCodexSession() {
        do {
            let imported = try providerManager.importLocalCodexOrOpenCodeOAuth()
            if imported {
                providerProfiles = providerManager.allProfiles()
                settings.roleAssignments = providerManager.resolvedAssignments(from: settings.roleAssignments)
                settingsStore.save(settings)
                providerNoticeIsError = false
                providerNotice = "Imported local Codex / OpenCode ChatGPT OAuth session."
            } else {
                providerNoticeIsError = true
                providerNotice = "No local Codex (~/.codex/auth.json) session found."
            }
        } catch {
            providerNoticeIsError = true
            providerNotice = "Import failed: \(error.localizedDescription)"
        }
    }

    public func downloadLocalPilotModel() {
        isDownloadingMLX = true
        downloadProgress = 0.04
        downloadStatus = "Preparing download…"
        downloadError = nil

        Task { @MainActor [weak self, providerManager] in
            do {
                try await providerManager.downloadLocalMLXModel { pct, status in
                    Task { @MainActor in
                        self?.downloadProgress = pct
                        self?.downloadStatus = status
                    }
                }
                guard let self else { return }
                self.mlxReady = true
                self.providerProfiles = providerManager.allProfiles()
                self.settings.roleAssignments = providerManager.resolvedAssignments(from: self.settings.roleAssignments)
                self.settingsStore.save(self.settings)
                self.providerNoticeIsError = false
                self.providerNotice = "Fast Local Pilot model downloaded and ready."
            } catch {
                self?.downloadError = error.localizedDescription
            }
            self?.isDownloadingMLX = false
        }
    }

    // MARK: - Step 4: Model Selection

    public func candidates(for slot: ArchitectureRoleSlot) -> [RoleModelCandidate] {
        providerManager.candidates(
            for: slot,
            includeUnconfigured: showUnconfiguredModels,
            localOnly: settings.localOnlyGuard
        )
    }

    public func selectionKey(for slot: ArchitectureRoleSlot) -> String {
        switch slot {
        case .liveDuplex: return settings.roleAssignments.duplexModel?.selectionKey ?? ""
        case .fastDecision: return settings.roleAssignments.fastDecisionModel?.selectionKey ?? ""
        case .visualSpatial: return settings.roleAssignments.visualSpatialModel?.selectionKey ?? ""
        case .reasoner: return settings.roleAssignments.reasonerModel?.selectionKey ?? ""
        case .voiceOutput: return settings.roleAssignments.ttsModel?.selectionKey ?? ""
        }
    }

    public func setSelectionKey(_ key: String, for slot: ArchitectureRoleSlot) {
        let ref = key.isEmpty ? nil : ModelSelectionRef.fromSelectionKey(key)
        settings.roleAssignments.hasCustomizedRoles = true
        switch slot {
        case .liveDuplex: settings.roleAssignments.duplexModel = ref
        case .fastDecision: settings.roleAssignments.fastDecisionModel = ref
        case .visualSpatial: settings.roleAssignments.visualSpatialModel = ref
        case .reasoner: settings.roleAssignments.reasonerModel = ref
        case .voiceOutput:
            settings.roleAssignments.ttsModel = ref
            if let ref {
                settings.ttsEngine = .providerDefault
                settings.ttsModel = ref.modelId
            }
        }
        settingsStore.save(settings)
    }

    public func highlightDoneButton() {
        currentStep = .modelSelection
        liveTestSucceeded = true
        let bounds = doneButtonScreenBounds ?? SemanticRect(x: 640, y: 560, width: 110, height: 34)
        eventBus.publish(
            .overlayPush(
                OverlayItem(
                    id: "wizard-done-highlight",
                    nodeId: "wizard_done_button",
                    bounds: bounds,
                    label: "Done Button — Highlight Verified!",
                    colorHex: "#06B6D4",
                    ttlSeconds: 4.5
                )
            )
        )
        eventBus.publish(
            .coachCardPush(
                CoachCard(
                    id: "wizard-test-card",
                    title: "Wingsuit Live Test Passed",
                    bullets: ["Spatial HUD highlighted the Done button. Click Done to finish setup."],
                    accentHex: "#10B981",
                    ttlSeconds: 4.5
                )
            )
        )
        onLiveTestTriggered()
    }

    public func finishSetup() {
        stopMonitoring()
        settings.hasCompletedOnboarding = true
        settings.cognitiveEngine = settings.operatingMode.backingCognitiveEngine
        providerManager.applyRoleAssignments(settings.roleAssignments, for: settings.operatingMode, localOnly: settings.localOnlyGuard)
        settingsStore.save(settings)
        onSettingsSaved(settings)
        eventBus.publish(.hudClear)
        onCompleted()
    }
}

private struct ScreenBoundsReaderView: NSViewRepresentable {
    let onBoundsChange: (SemanticRect) -> Void

    func makeNSView(context: Context) -> NSView {
        TrackingView(onBoundsChange: onBoundsChange)
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        if let tracking = nsView as? TrackingView {
            tracking.reportScreenBounds()
        }
    }

    private final class TrackingView: NSView {
        let onBoundsChange: (SemanticRect) -> Void

        init(onBoundsChange: @escaping (SemanticRect) -> Void) {
            self.onBoundsChange = onBoundsChange
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override func layout() {
            super.layout()
            reportScreenBounds()
        }

        func reportScreenBounds() {
            guard let window else { return }
            let winRect = convert(bounds, to: nil)
            let screenRect = window.convertToScreen(winRect)
            let primaryHeight = NSScreen.screens.first?.frame.height ?? (window.screen?.frame.height ?? 1080)
            let topLeftY = primaryHeight - (screenRect.origin.y + screenRect.height)
            let semantic = SemanticRect(
                x: Double(screenRect.origin.x),
                y: Double(topLeftY),
                width: Double(screenRect.width),
                height: Double(screenRect.height)
            )
            DispatchQueue.main.async { [onBoundsChange] in
                onBoundsChange(semantic)
            }
        }
    }
}

private struct SetupWizardRootView: View {
    @ObservedObject var viewModel: SetupWizardViewModel

    var body: some View {
        VStack(spacing: 18) {
            VStack(spacing: 6) {
                emblemView
                    .frame(width: 64, height: 64)

                Text("Welcome to Wingsuit")
                    .font(.system(size: 22, weight: .bold))
                Text("Configure permissions, choose your mode, connect providers, and wire your models.")
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
            }
            .padding(.top, 8)

            stepBar
                .padding(.horizontal, 28)

            Group {
                switch viewModel.currentStep {
                case .permissions:
                    permissionsStepView
                case .mode:
                    modeStepView
                case .providers:
                    providersStepView
                case .modelSelection:
                    modelSelectionStepView
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.horizontal, 28)

            HStack {
                if viewModel.currentStep != .permissions {
                    Button("Back") {
                        if let prev = SetupWizardViewModel.Step(rawValue: viewModel.currentStep.rawValue - 1) {
                            viewModel.currentStep = prev
                        }
                    }
                    .controlSize(.large)
                }

                Spacer()

                switch viewModel.currentStep {
                case .permissions:
                    Button("Continue to Mode  ›") {
                        viewModel.currentStep = .mode
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.cyan)
                    .controlSize(.large)
                case .mode:
                    Button("Continue to Providers  ›") {
                        viewModel.currentStep = .providers
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.cyan)
                    .controlSize(.large)
                case .providers:
                    Button("Continue to Models  ›") {
                        viewModel.settings.roleAssignments = viewModel.providerManager.resolvedAssignments(
                            from: viewModel.settings.roleAssignments,
                            localOnly: viewModel.settings.localOnlyGuard
                        )
                        viewModel.currentStep = .modelSelection
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.cyan)
                    .controlSize(.large)
                case .modelSelection:
                    Button("Done") {
                        viewModel.finishSetup()
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(viewModel.liveTestSucceeded ? .green : .cyan)
                    .controlSize(.large)
                    .background(
                        ScreenBoundsReaderView { rect in
                            viewModel.doneButtonScreenBounds = rect
                        }
                    )
                }
            }
            .padding(.horizontal, 28)
            .padding(.bottom, 18)
        }
        .frame(width: 820, height: 620)
        .background(Color(red: 17 / 255, green: 21 / 255, blue: 28 / 255))
        .preferredColorScheme(.dark)
    }

    @ViewBuilder
    private var emblemView: some View {
        if let appIcon = NSApp.applicationIconImage {
            Image(nsImage: appIcon)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 14))
        } else {
            Image(systemName: "paperplane.circle.fill")
                .resizable()
                .foregroundStyle(.cyan)
        }
    }

    private var stepBar: some View {
        HStack(spacing: 10) {
            ForEach(SetupWizardViewModel.Step.allCases, id: \.rawValue) { step in
                let isDone = step.rawValue < viewModel.currentStep.rawValue
                    || (step == .modelSelection && viewModel.liveTestSucceeded)
                let isCurrent = step == viewModel.currentStep

                HStack(spacing: 7) {
                    ZStack {
                        Circle()
                            .fill(isDone ? Color.green : (isCurrent ? Color.cyan : Color.white.opacity(0.12)))
                            .frame(width: 22, height: 22)
                        if isDone {
                            Image(systemName: "checkmark")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(.black)
                        } else {
                            Text("\(step.rawValue)")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(isCurrent ? .black : .secondary)
                        }
                    }
                    Text(step.title)
                        .font(.system(size: 12, weight: isCurrent ? .semibold : .medium))
                        .foregroundStyle(isDone ? .green : (isCurrent ? .primary : .secondary))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .contentShape(Rectangle())
                .onTapGesture {
                    viewModel.currentStep = step
                }

                if step != .modelSelection {
                    Rectangle()
                        .fill(isDone ? Color.green.opacity(0.8) : Color.white.opacity(0.14))
                        .frame(height: 1.5)
                        .frame(maxWidth: .infinity)
                }
            }
        }
    }

    // MARK: - Step 1: Permissions

    private var permissionsStepView: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text("Grant macOS System Permissions")
                .font(.system(size: 15, weight: .semibold))
            Text("Wingsuit updates these checkmarks live as soon as you toggle them in System Settings.")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)

            permissionRow(
                title: "Accessibility",
                detail: "Reads frontmost UI elements and dispatches cooperative mouse & keyboard actions.",
                granted: viewModel.axGranted,
                buttonTitle: "Grant Accessibility",
                action: { viewModel.requestAccessibility() }
            )

            permissionRow(
                title: "Screen Recording",
                detail: "Monitors dirty screen deltas and captures visual context for multimodal reasoning.",
                granted: viewModel.screenGranted,
                buttonTitle: "Grant Screen Recording",
                action: { viewModel.requestScreenRecording() }
            )

            permissionRow(
                title: "Microphone",
                detail: "Streams speech to Hex, on-device STT, or Live Duplex with hardware echo cancellation.",
                granted: viewModel.micGranted,
                buttonTitle: "Allow Microphone",
                action: { viewModel.requestMicrophone() }
            )

            permissionRow(
                title: "Speech Recognition",
                detail: "Transcribes voice commands locally on-device when Hex isn't running.",
                granted: viewModel.speechGranted,
                buttonTitle: "Allow Speech",
                action: { viewModel.requestSpeechRecognition() }
            )

            Spacer(minLength: 0)
        }
    }

    private func permissionRow(
        title: String,
        detail: String,
        granted: Bool,
        buttonTitle: String,
        action: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 14) {
            Image(systemName: granted ? "checkmark.circle.fill" : "circle.dashed")
                .font(.system(size: 20))
                .foregroundStyle(granted ? .green : .orange)

            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 13, weight: .semibold))
                Text(detail).font(.system(size: 11)).foregroundStyle(.secondary)
            }

            Spacer()

            if granted {
                Text("Granted")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(.green)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Color.green.opacity(0.15), in: Capsule())
            } else {
                Button(buttonTitle, action: action)
                    .buttonStyle(.bordered)
            }
        }
        .padding(10)
        .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(granted ? Color.green.opacity(0.4) : Color.white.opacity(0.08), lineWidth: 1)
        )
    }

    // MARK: - Step 2: Mode

    private var modeStepView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Choose Your Cognitive Architecture")
                        .font(.system(size: 15, weight: .semibold))
                    Text("Compare the proven Live Duplex baseline against a composable Hybrid Stack of small/local + cloud models.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }

                HStack(spacing: 12) {
                    ForEach(OperatingModeChoice.allCases) { mode in
                        let selected = viewModel.settings.operatingMode == mode
                        Button {
                            viewModel.selectMode(mode)
                        } label: {
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    Text(mode.shortTitle)
                                        .font(.system(size: 14, weight: .semibold))
                                        .foregroundStyle(.primary)
                                    Spacer()
                                    if selected {
                                        Text("SELECTED")
                                            .font(.system(size: 9, weight: .bold))
                                            .foregroundStyle(.cyan)
                                            .padding(.horizontal, 7)
                                            .padding(.vertical, 2)
                                            .background(Color.cyan.opacity(0.18), in: Capsule())
                                    }
                                }
                                Text(mode.subtitle)
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                                Spacer(minLength: 4)
                                Text("Roles: \(mode.pipelineSummary)")
                                    .font(.system(size: 10.5, weight: .medium))
                                    .foregroundStyle(selected ? .cyan : .secondary)
                            }
                            .frame(maxWidth: .infinity, minHeight: 118, alignment: .topLeading)
                            .padding(12)
                            .background(
                                selected ? Color.cyan.opacity(0.12) : Color.white.opacity(0.04),
                                in: RoundedRectangle(cornerRadius: 10)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 10)
                                    .stroke(selected ? Color.cyan.opacity(0.75) : Color.white.opacity(0.10), lineWidth: 1.1)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }

                VStack(alignment: .leading, spacing: 8) {
                    let duplexLocked = (viewModel.settings.operatingMode == .liveDuplex)
                    Text(duplexLocked ? "Audio I/O Front-End (Built into Live Duplex)" : "Audio I/O Front-End (Independent)")
                        .font(.system(size: 13.5, weight: .semibold))
                    Text(
                        duplexLocked
                            ? "Live Duplex handles real-time voice natively — switch to Hybrid Stack to choose modular STT + TTS."
                            : "Audio input/output runs independently from your reasoning stack — swap between STT + TTS and Live Audio anytime."
                    )
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)

                    HStack(spacing: 12) {
                        ForEach(AudioIOMode.allCases) { audio in
                            let isUnavailable = duplexLocked && audio == .sttTTS
                            let selected = duplexLocked ? (audio == .liveAudio) : (viewModel.settings.audioIOMode == audio)
                            Button {
                                guard !isUnavailable else { return }
                                viewModel.selectAudioIOMode(audio)
                            } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack {
                                        Image(systemName: audio.symbolName)
                                            .font(.system(size: 13, weight: .semibold))
                                            .foregroundStyle(selected ? .teal : .secondary)
                                        Text(audio.displayName)
                                            .font(.system(size: 13, weight: .semibold))
                                            .foregroundStyle(.primary)
                                        Spacer()
                                        if selected {
                                            Text(duplexLocked ? "BUILT-IN" : "SELECTED")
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
                                    in: RoundedRectangle(cornerRadius: 10)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 10)
                                        .stroke(selected ? Color.teal.opacity(0.75) : Color.white.opacity(0.10), lineWidth: 1)
                                )
                            }
                            .buttonStyle(.plain)
                            .disabled(isUnavailable)
                            .opacity(isUnavailable ? 0.42 : 1.0)
                        }
                    }
                }

                if viewModel.settings.operatingMode == .hybrid {
                    Toggle(
                        "Local-Only Guard (Apple Silicon only — restrict Step 3 & 4 to on-device / local servers)",
                        isOn: Binding(
                            get: { viewModel.settings.localOnlyGuard },
                            set: { viewModel.setLocalOnlyGuard($0) }
                        )
                    )
                    .font(.system(size: 12))
                    .padding(10)
                    .background(Color.white.opacity(0.03), in: RoundedRectangle(cornerRadius: 9))
                }
            }
            .padding(.vertical, 2)
        }
    }

    // MARK: - Step 3: Providers

    private var providersStepView: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Connect Providers & Local Engines")
                        .font(.system(size: 15, weight: .semibold))
                    Text("Recommended for \(viewModel.settings.operatingMode.shortTitle) are listed first. You assign specific models next.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Open Full Provider Settings…") {
                    viewModel.onOpenProvidersSettings()
                }
                .controlSize(.small)
            }

            if let notice = viewModel.providerNotice {
                HStack(spacing: 8) {
                    Image(systemName: viewModel.providerNoticeIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .foregroundStyle(viewModel.providerNoticeIsError ? .orange : .green)
                    Text(notice).font(.system(size: 11.5))
                    Spacer()
                    Button("Dismiss") { viewModel.providerNotice = nil }
                        .buttonStyle(.borderless)
                        .font(.system(size: 11))
                }
                .padding(8)
                .background((viewModel.providerNoticeIsError ? Color.orange : Color.green).opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
            }

            if let err = viewModel.downloadError {
                Text(err).font(.system(size: 11)).foregroundStyle(.orange)
            }

            ScrollView {
                VStack(spacing: 8) {
                    ForEach(viewModel.relevantProvidersForCurrentMode()) { prof in
                        wizardProviderRow(prof)
                    }
                }
                .padding(.vertical, 2)
            }
        }
    }

    @ViewBuilder
    private func wizardProviderRow(_ prof: ProviderProfile) -> some View {
        let isEditingKey = viewModel.activeKeyProviderId == prof.id
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(prof.name)
                            .font(.system(size: 13, weight: .semibold))
                        if let badge = viewModel.providerStatusBadge(prof) {
                            Text(badge.text)
                                .font(.system(size: 9.5, weight: .bold))
                                .foregroundStyle(badge.color)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(badge.color.opacity(0.15), in: Capsule())
                        }
                    }
                    Text(prof.subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }

                Spacer()

                if prof.kind == .mlxLocal {
                    if viewModel.isDownloadingMLX {
                        HStack(spacing: 6) {
                            ProgressView(value: viewModel.downloadProgress).frame(width: 90)
                            Text(viewModel.downloadStatus).font(.system(size: 10)).foregroundStyle(.secondary)
                        }
                    } else if !viewModel.mlxReady {
                        Button("Download (2.2 GB)") {
                            viewModel.downloadLocalPilotModel()
                        }
                        .controlSize(.small)
                    }
                } else if prof.authMethod == .oauth2 {
                    HStack(spacing: 6) {
                        if prof.id == "openai-oauth" {
                            Button("Import Codex") {
                                viewModel.importCodexSession()
                            }
                            .controlSize(.small)
                        }
                        Button(viewModel.isAuthenticatingOAuth ? "Waiting…" : "Sign In") {
                            viewModel.signInOAuth(for: prof)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(viewModel.isAuthenticatingOAuth)
                    }
                } else if prof.authMethod == .apiKey {
                    Button(isEditingKey ? "Cancel" : (viewModel.providerManager.hasSecret(for: prof.id) ? "Update Key" : "Add API Key")) {
                        viewModel.apiKeyInput = ""
                        viewModel.activeKeyProviderId = isEditingKey ? nil : prof.id
                    }
                    .controlSize(.small)
                }
            }

            if isEditingKey {
                HStack(spacing: 8) {
                    SecureField("Paste \(prof.name) API Key…", text: $viewModel.apiKeyInput)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { viewModel.saveAPIKey(for: prof.id) }
                    Button("Save Key") {
                        viewModel.saveAPIKey(for: prof.id)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(viewModel.apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .padding(10)
        .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 9))
        .overlay(
            RoundedRectangle(cornerRadius: 9)
                .stroke(Color.white.opacity(0.09), lineWidth: 1)
        )
    }

    // MARK: - Step 4: Model Selection

    private var modelSelectionStepView: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Assign Models for \(viewModel.settings.operatingMode.shortTitle)")
                        .font(.system(size: 15, weight: .semibold))
                    Text("Each role shows only models with matching capabilities from your connected providers.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Toggle("Show unconnected", isOn: $viewModel.showUnconfiguredModels)
                    .font(.system(size: 11))
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if viewModel.settings.operatingMode == .hybrid {
                        HStack(spacing: 6) {
                            Text("Presets:")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.secondary)
                            ForEach(HybridStackPreset.allCases) { preset in
                                Button(preset.displayName) {
                                    viewModel.applyPreset(preset)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                            }
                            Spacer()
                        }
                        .padding(8)
                        .background(Color.white.opacity(0.03), in: RoundedRectangle(cornerRadius: 8))
                    }

                    ForEach(viewModel.settings.operatingMode.cognitiveModelSlots) { slot in
                        wizardModelSlotCard(slot)
                    }

                    if viewModel.settings.audioIOMode == .sttTTS {
                        wizardTurnAudioCard
                    } else if viewModel.settings.operatingMode == .liveDuplex {
                        HStack(spacing: 8) {
                            Image(systemName: "waveform.and.mic")
                                .foregroundStyle(.teal)
                            Text("Voice input & output stream natively end-to-end through the selected Live Voice & Video model.")
                                .font(.system(size: 11.5))
                                .foregroundStyle(.secondary)
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 9))
                    } else {
                        wizardModelSlotCard(.liveDuplex)
                    }

                    // Compact optional HUD spatial highlight verification
                    HStack(spacing: 10) {
                        Button {
                            viewModel.highlightDoneButton()
                        } label: {
                            Label("Test Spatial Highlight", systemImage: "sparkles")
                        }
                        .buttonStyle(.bordered)

                        if viewModel.liveTestSucceeded {
                            Label("HUD ring highlighted Done button!", systemImage: "checkmark.seal.fill")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(.green)
                        } else {
                            Text("Optional: verifies Floating Pill + Spatial Overlay before finishing.")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                    .padding(10)
                    .background(Color.white.opacity(0.03), in: RoundedRectangle(cornerRadius: 9))
                }
                .padding(.vertical, 2)
            }
        }
    }

    private func wizardModelSlotCard(_ slot: ArchitectureRoleSlot) -> some View {
        let options = viewModel.candidates(for: slot)
        let currentKey = viewModel.selectionKey(for: slot)
        let title = slot.displayName(for: viewModel.settings.operatingMode)
        let isOptionalSlot = slot.isOptional(in: viewModel.settings.operatingMode)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: slot.icon)
                    .foregroundStyle(.cyan)
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                if options.isEmpty {
                    Button("Go Back to Providers") {
                        viewModel.currentStep = .providers
                    }
                    .controlSize(.mini)
                }
            }
            Text(slot.subtitle)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)

            Picker(title, selection: Binding(
                get: { currentKey },
                set: { viewModel.setSelectionKey($0, for: slot) }
            )) {
                Text(isOptionalSlot ? "Skip / None" : "Select a model…").tag("")
                ForEach(options) { candidate in
                    Text(candidate.pickerLabel).tag(candidate.id)
                }
            }
            .labelsHidden()
        }
        .padding(10)
        .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 9))
        .overlay(
            RoundedRectangle(cornerRadius: 9)
                .stroke(Color.white.opacity(0.08), lineWidth: 1)
        )
    }

    private var wizardTurnAudioCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Speech Input (STT) & Voice Output (TTS)")
                .font(.system(size: 13, weight: .semibold))
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Speech Input (STT)")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.secondary)
                    Picker("STT", selection: $viewModel.settings.sttEngine) {
                        ForEach(STTEngineChoice.allCases) { opt in
                            Text(opt.displayName).tag(opt)
                        }
                    }
                    .labelsHidden()
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text("Voice Output (TTS)")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.secondary)
                    Picker("TTS", selection: $viewModel.settings.ttsEngine) {
                        ForEach(TTSEngineChoice.allCases) { opt in
                            Text(opt.displayName).tag(opt)
                        }
                    }
                    .labelsHidden()
                }
            }
        }
        .padding(10)
        .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 9))
        .overlay(
            RoundedRectangle(cornerRadius: 9)
                .stroke(Color.white.opacity(0.08), lineWidth: 1)
        )
    }
}

/// First-launch 4-step Setup Wizard: Permissions -> Mode -> Providers -> Model Selection.
@MainActor
public final class SetupWizardWindowController: NSWindowController, NSWindowDelegate {
    private let viewModel: SetupWizardViewModel

    public init(
        settingsStore: SettingsStore,
        providerManager: ProviderManager,
        eventBus: EventBus,
        onOpenProvidersSettings: @escaping () -> Void = {},
        onLiveTestTriggered: @escaping () -> Void = {},
        onSettingsSaved: @escaping (WingsuitSettings) -> Void = { _ in },
        onCompleted: @escaping () -> Void = {}
    ) {
        var holder: SetupWizardWindowController?
        self.viewModel = SetupWizardViewModel(
            settingsStore: settingsStore,
            providerManager: providerManager,
            eventBus: eventBus,
            onOpenProvidersSettings: onOpenProvidersSettings,
            onLiveTestTriggered: onLiveTestTriggered,
            onSettingsSaved: onSettingsSaved,
            onCompleted: {
                holder?.close()
                onCompleted()
            }
        )

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 820, height: 620),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Wingsuit Setup"
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = NSColor(srgbRed: 17 / 255, green: 21 / 255, blue: 28 / 255, alpha: 1)
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        window.hidesOnDeactivate = false
        window.isReleasedWhenClosed = false
        window.center()
        window.contentView = NSHostingView(rootView: SetupWizardRootView(viewModel: viewModel))

        super.init(window: window)
        holder = self
        window.delegate = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public var isWindowOpen: Bool {
        window?.isVisible == true || window?.isMiniaturized == true
    }

    public func show(resetToFirstStep: Bool = false) {
        if resetToFirstStep {
            viewModel.currentStep = .permissions
        }
        viewModel.refreshStatus()
        viewModel.startMonitoring()
        if window?.isMiniaturized == true {
            window?.deminiaturize(nil)
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        window?.orderFrontRegardless()
    }

    public func windowWillClose(_ notification: Notification) {
        viewModel.stopMonitoring()
    }
}
