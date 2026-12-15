import AppKit
import AVFoundation
import SwiftUI
import WingsuitCore
import WingsuitSensors

@MainActor
public final class SetupWizardViewModel: ObservableObject {
    public enum Step: Int, CaseIterable {
        case permissions = 1
        case intelligence = 2
        case liveTest = 3

        var title: String {
            switch self {
            case .permissions: return "1. Permissions"
            case .intelligence: return "2. Intelligence"
            case .liveTest: return "3. Live Test"
            }
        }
    }

    public enum IntelligenceChoice: String, Equatable {
        case appleIntelligence
        case localMLX
        case cloudOrAgent
    }

    @Published public var currentStep: Step = .permissions
    @Published public var axGranted: Bool = false
    @Published public var screenGranted: Bool = false
    @Published public var micGranted: Bool = false
    @Published public var speechGranted: Bool = false

    @Published public var selectedIntelligence: IntelligenceChoice = .appleIntelligence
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
    public let onCompleted: () -> Void

    private var pollTask: Task<Void, Never>?
    private var eventTask: Task<Void, Never>?

    public init(
        settingsStore: SettingsStore,
        providerManager: ProviderManager,
        eventBus: EventBus,
        onOpenProvidersSettings: @escaping () -> Void = {},
        onLiveTestTriggered: @escaping () -> Void = {},
        onCompleted: @escaping () -> Void = {}
    ) {
        self.settingsStore = settingsStore
        self.providerManager = providerManager
        self.eventBus = eventBus
        self.onOpenProvidersSettings = onOpenProvidersSettings
        self.onLiveTestTriggered = onLiveTestTriggered
        self.onCompleted = onCompleted
        refreshStatus()
    }

    public func refreshStatus() {
        axGranted = SemanticMapEngine.isAccessibilityTrusted(prompt: false)
        screenGranted = ScreenStream.hasScreenCapturePermission()
        micGranted = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        speechGranted = HexAudioBridge.speechAuthorizationStatus() == .authorized
        mlxReady = providerManager.isLocalMLXModelReady()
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

    public func downloadLocalPilotModel() {
        selectedIntelligence = .localMLX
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
                self?.mlxReady = true
                try? providerManager.assignRoleDefault(profileId: "wingsuit-local-mlx", role: .system1)
            } catch {
                self?.downloadError = error.localizedDescription
            }
            self?.isDownloadingMLX = false
        }
    }

    public func highlightDoneButton() {
        currentStep = .liveTest
        liveTestSucceeded = true
        let bounds = doneButtonScreenBounds ?? SemanticRect(x: 640, y: 520, width: 110, height: 34)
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
        settingsStore.update { $0.hasCompletedOnboarding = true }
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
        VStack(spacing: 20) {
            // Emblem + Title
            VStack(spacing: 8) {
                emblemView
                    .frame(width: 72, height: 72)

                Text("Welcome to Wingsuit")
                    .font(.system(size: 24, weight: .bold))
                Text("Let's get you configured and gliding in under 60 seconds.")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
            }
            .padding(.top, 8)

            // 3-Step Indicator (Mockup 4)
            stepBar
                .padding(.horizontal, 28)

            // Step Content
            Group {
                switch viewModel.currentStep {
                case .permissions:
                    permissionsStepView
                case .intelligence:
                    intelligenceStepView
                case .liveTest:
                    liveTestStepView
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.horizontal, 28)

            // Footer Navigation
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
                    Button("Continue to Intelligence  ›") {
                        viewModel.currentStep = .intelligence
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.cyan)
                    .controlSize(.large)
                case .intelligence:
                    Button("Continue to 10s Live Test  ›") {
                        viewModel.currentStep = .liveTest
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.cyan)
                    .controlSize(.large)
                case .liveTest:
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
        .frame(width: 760, height: 560)
        .background(Color(red: 17 / 255, green: 21 / 255, blue: 28 / 255))
        .preferredColorScheme(.dark)
    }

    @ViewBuilder
    private var emblemView: some View {
        if let appIcon = NSApp.applicationIconImage {
            Image(nsImage: appIcon)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 16))
        } else {
            Image(systemName: "paperplane.circle.fill")
                .resizable()
                .foregroundStyle(.cyan)
        }
    }

    private var stepBar: some View {
        HStack(spacing: 12) {
            ForEach(SetupWizardViewModel.Step.allCases, id: \.rawValue) { step in
                let isDone = step.rawValue < viewModel.currentStep.rawValue
                    || (step == .liveTest && viewModel.liveTestSucceeded)
                let isCurrent = step == viewModel.currentStep

                HStack(spacing: 8) {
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
                }
                .onTapGesture {
                    viewModel.currentStep = step
                }

                if step != .liveTest {
                    Rectangle()
                        .fill(isDone ? Color.green.opacity(0.8) : Color.white.opacity(0.14))
                        .frame(height: 1.5)
                        .frame(maxWidth: .infinity)
                }
            }
        }
    }

    private var permissionsStepView: some View {
        VStack(alignment: .leading, spacing: 8) {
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
                detail: "Monitors dirty screen deltas and captures visual context for System 2 recovery.",
                granted: viewModel.screenGranted,
                buttonTitle: "Grant Screen Recording",
                action: { viewModel.requestScreenRecording() }
            )

            permissionRow(
                title: "Microphone",
                detail: "Streams speech to Hex / on-device STT with hardware echo cancellation.",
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
        .padding(9)
        .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(granted ? Color.green.opacity(0.4) : Color.white.opacity(0.08), lineWidth: 1)
        )
    }

    private var intelligenceStepView: some View {
        VStack(alignment: .leading, spacing: 11) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Choose an AI Model to Power Wingsuit")
                    .font(.system(size: 15, weight: .semibold))
                Text("Wingsuit needs an intelligence source for intent routing and UI action execution.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }

            // Card 1: Apple Intelligence
            intelligenceCard(
                choice: .appleIntelligence,
                title: "Apple Intelligence (On-Device)",
                subtitle: "Zero-config ready now",
                detail: "Runs 100% locally on the Apple Silicon Neural Engine. Fully private, zero-cost, no internet or API keys required."
            ) {
                Text("RECOMMENDED · INSTANT")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.cyan)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.cyan.opacity(0.15), in: Capsule())
            }

            // Card 2: Download Fast Local Pilot
            intelligenceCard(
                choice: .localMLX,
                title: "Download Fast Local Pilot",
                subtitle: "Qwen2.5-3B-MLX · 2.2 GB",
                detail: "Optimized local LLM for sub-180ms UI reflex grounding. One-click background download."
            ) {
                if viewModel.isDownloadingMLX {
                    VStack(alignment: .trailing, spacing: 4) {
                        ProgressView(value: viewModel.downloadProgress).frame(width: 120)
                        Text(viewModel.downloadStatus).font(.system(size: 10)).foregroundStyle(.secondary)
                    }
                } else if viewModel.mlxReady {
                    Text("Downloaded ✓")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(.green)
                } else {
                    Button {
                        viewModel.downloadLocalPilotModel()
                    } label: {
                        Label("Download (2.2 GB)", systemImage: "arrow.down.circle")
                    }
                    .buttonStyle(.bordered)
                }
            }

            // Card 3: Connect Cloud / OAuth Provider
            intelligenceCard(
                choice: .cloudOrAgent,
                title: "Connect Cloud / OAuth Provider",
                subtitle: "OpenAI, Anthropic, OpenRouter, OpenCode",
                detail: "Authenticate with OpenAI, Anthropic, Google, OpenRouter, or connect local coding agents like OpenCode and Hermes."
            ) {
                Button("Connect Provider →") {
                    viewModel.selectedIntelligence = .cloudOrAgent
                    viewModel.onOpenProvidersSettings()
                }
                .buttonStyle(.bordered)
            }

            if let err = viewModel.downloadError {
                Text(err).font(.system(size: 11)).foregroundStyle(.orange)
            }

            Spacer(minLength: 0)
        }
    }

    private func intelligenceCard<Accessory: View>(
        choice: SetupWizardViewModel.IntelligenceChoice,
        title: String,
        subtitle: String,
        detail: String,
        @ViewBuilder accessory: () -> Accessory
    ) -> some View {
        let selected = viewModel.selectedIntelligence == choice
        return HStack(alignment: .top, spacing: 12) {
            Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                .font(.system(size: 17))
                .foregroundStyle(selected ? .cyan : .secondary)
                .padding(.top, 2)

            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                Text(subtitle)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(selected ? .cyan : .secondary)
                Text(detail)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 8)

            accessory()
        }
        .padding(12)
        .contentShape(Rectangle())
        .background(
            selected ? Color.cyan.opacity(0.11) : Color.white.opacity(0.04),
            in: RoundedRectangle(cornerRadius: 10)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(selected ? Color.cyan.opacity(0.75) : Color.white.opacity(0.10), lineWidth: 1.2)
        )
        .onTapGesture {
            viewModel.selectedIntelligence = choice
        }
    }

    private var liveTestStepView: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("10-Second Interactive Test")
                .font(.system(size: 15, weight: .semibold))
            Text("Verify Wingsuit's floating pill, intent router, and click-through spatial HUD together:")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Text("⌃ Space").font(.system(size: 11, weight: .bold, design: .monospaced))
                        .padding(.horizontal, 7).padding(.vertical, 3)
                        .background(Color.cyan.opacity(0.15), in: RoundedRectangle(cornerRadius: 5))
                    Text("or").font(.system(size: 11)).foregroundStyle(.secondary)
                    Text("⌘ D").font(.system(size: 11, weight: .bold, design: .monospaced))
                        .padding(.horizontal, 7).padding(.vertical, 3)
                        .background(Color.cyan.opacity(0.15), in: RoundedRectangle(cornerRadius: 5))
                    Text("and say or type: \"Highlight the Done button\"")
                        .font(.system(size: 13, weight: .medium))
                }

                Button {
                    viewModel.highlightDoneButton()
                } label: {
                    Label("Run Highlight Test Now", systemImage: "sparkles")
                }
                .buttonStyle(.bordered)
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .stroke(Color.white.opacity(0.09), lineWidth: 1)
            )

            if viewModel.liveTestSucceeded {
                HStack(spacing: 10) {
                    Image(systemName: "checkmark.seal.fill")
                        .font(.system(size: 18))
                        .foregroundStyle(.green)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Spatial Ring Confirmed!")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.green)
                        Text("Look at the cyan spatial ring around the Done button below. Click Done to start gliding.")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.green.opacity(0.12), in: RoundedRectangle(cornerRadius: 9))
            }

            Spacer(minLength: 0)
        }
    }
}

/// First-launch 3-step Setup Wizard (< 60 seconds to working out-of-the-box state).
@MainActor
public final class SetupWizardWindowController: NSWindowController, NSWindowDelegate {
    private let viewModel: SetupWizardViewModel

    public init(
        settingsStore: SettingsStore,
        providerManager: ProviderManager,
        eventBus: EventBus,
        onOpenProvidersSettings: @escaping () -> Void = {},
        onLiveTestTriggered: @escaping () -> Void = {},
        onCompleted: @escaping () -> Void = {}
    ) {
        var holder: SetupWizardWindowController?
        self.viewModel = SetupWizardViewModel(
            settingsStore: settingsStore,
            providerManager: providerManager,
            eventBus: eventBus,
            onOpenProvidersSettings: onOpenProvidersSettings,
            onLiveTestTriggered: onLiveTestTriggered,
            onCompleted: {
                holder?.close()
                onCompleted()
            }
        )

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 760, height: 560),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "Wingsuit Setup"
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = NSColor(srgbRed: 17 / 255, green: 21 / 255, blue: 28 / 255, alpha: 1)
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

    public func show() {
        viewModel.refreshStatus()
        viewModel.startMonitoring()
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    public func windowWillClose(_ notification: Notification) {
        viewModel.stopMonitoring()
    }
}
