import AppKit
import AVFoundation
import Carbon.HIToolbox
import Foundation
import WingsuitActuators
import WingsuitArbitration
import WingsuitCore
import WingsuitRouting
import WingsuitSensors
import WingsuitUI

@main
enum WingsuitMain {
    static func main() {
        if CommandLine.arguments.contains("--mcp") {
            let semaphore = DispatchSemaphore(value: 0)
            Task.detached(priority: .userInitiated) {
                await MCPStdioBridge.run()
                semaphore.signal()
            }
            semaphore.wait()
            return
        }

        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let eventBus = EventBus()
    private let stateStore = RuntimeStateStore()
    private let toolRegistry = ExternalToolRegistry()
    private let tokens = DesignTokens.load()

    private lazy var modeManager = ModeManager(eventBus: eventBus)
    private lazy var providerManager = ProviderManager()
    private lazy var semanticMapEngine = SemanticMapEngine(eventBus: eventBus)
    private lazy var screenStream = ScreenStream(eventBus: eventBus)
    private lazy var hexAudioBridge = HexAudioBridge(eventBus: eventBus, stateStore: stateStore)
    private lazy var arbitrator = CursorArbitrator(eventBus: eventBus, stateStore: stateStore)
    private lazy var hookRunner = HookRunner()
    private lazy var actionExecutor = ActionExecutor(
        eventBus: eventBus,
        stateStore: stateStore,
        modeManager: modeManager,
        semanticMapEngine: semanticMapEngine,
        arbitrator: arbitrator,
        hookRunner: hookRunner,
        toolRegistry: toolRegistry
    )
    private lazy var system1Router = System1Router(
        eventBus: eventBus,
        stateStore: stateStore,
        toolRegistry: toolRegistry,
        providerManager: providerManager
    )
    private lazy var system2Client = System2Client(providerManager: providerManager)
    private lazy var mcpServer = MCPServer(
        modeManager: modeManager,
        eventBus: eventBus,
        stateStore: stateStore,
        semanticMapEngine: semanticMapEngine,
        toolRegistry: toolRegistry,
        actionExecutor: actionExecutor
    )
    private lazy var mcpInstaller = MCPAgentInstaller()
    private lazy var extensionServer = ExtensionServer(
        modeManager: modeManager,
        eventBus: eventBus,
        stateStore: stateStore,
        semanticMapEngine: semanticMapEngine,
        toolRegistry: toolRegistry,
        mcpServer: mcpServer
    )

    private var statusBarController: StatusBarController?
    private var floatingPillPanel: FloatingPillPanel?
    private var spatialOverlayWindow: SpatialOverlayWindow?
    private var settingsWindowController: SettingsWindowController?
    private var localKeyMonitor: Any?
    private var orchestratorTask: Task<Void, Never>?

    private var pendingDelimiterScreenshotBase64: String?
    private var pendingDelimiterMap: SemanticMap?
    private var screenshareVisibleOverride: Bool?

    func applicationDidFinishLaunching(_ notification: Notification) {
        seedDefaultModesIfNeeded()
        _ = try? modeManager.loadModes()
        modeManager.startWatching()

        let pill = FloatingPillPanel(
            eventBus: eventBus,
            modeManager: modeManager,
            tokens: tokens,
            onOpenSettings: { [weak self] in
                self?.openSettings(tab: .providers)
            }
        )
        let overlay = SpatialOverlayWindow(eventBus: eventBus, tokens: tokens)
        self.floatingPillPanel = pill
        self.spatialOverlayWindow = overlay

        self.statusBarController = StatusBarController(
            modeManager: modeManager,
            eventBus: eventBus,
            onTogglePill: { [weak self] in
                self?.floatingPillPanel?.toggleVisibility()
            },
            onToggleScreenshareVisibility: { [weak self] in
                self?.toggleScreensharePrivacy()
            },
            onOpenSettings: { [weak self] tab in
                self?.openSettings(tab: tab)
            }
        )

        installLocalShortcutMonitor()
        startEventOrchestrator()

        do {
            try extensionServer.start()
        } catch {
            NSLog("Wingsuit ExtensionServer failed to start: %@", error.localizedDescription)
        }

        _ = arbitrator.startTap()
        hexAudioBridge.start()

        if let initialMode = modeManager.activeMode() {
            Task {
                await applyActiveMode(initialMode)
            }
        }

        pill.orderFrontRegardless()
        overlay.orderFrontRegardless()
        performTCCDiagnosticsOnLaunch()
    }

    func applicationWillTerminate(_ notification: Notification) {
        orchestratorTask?.cancel()
        if let localKeyMonitor {
            NSEvent.removeMonitor(localKeyMonitor)
        }
        arbitrator.stopTap()
        hexAudioBridge.stop()
        screenStream.stopDirtyRectStream()
        modeManager.stopWatching()
        extensionServer.stop()
    }

    private func seedDefaultModesIfNeeded() {
        let fm = FileManager.default
        let modesDir = WingsuitConfig.modesDirectory
        try? fm.createDirectory(at: modesDir, withIntermediateDirectories: true)
        let existing = (try? fm.contentsOfDirectory(at: modesDir, includingPropertiesForKeys: nil)) ?? []
        if existing.contains(where: { $0.pathExtension == "yaml" || $0.pathExtension == "yml" }) {
            return
        }

        let repoModes = URL(fileURLWithPath: fm.currentDirectoryPath).appendingPathComponent("modes")
        if let files = try? fm.contentsOfDirectory(at: repoModes, includingPropertiesForKeys: nil) {
            for file in files where file.pathExtension == "yaml" {
                let dst = modesDir.appendingPathComponent(file.lastPathComponent)
                try? fm.copyItem(at: file, to: dst)
            }
        }
    }

    private func performTCCDiagnosticsOnLaunch() {
        let axTrusted = SemanticMapEngine.isAccessibilityTrusted(prompt: false)
        let screenOK = ScreenStream.hasScreenCapturePermission()
        let micAuth = AVCaptureDevice.authorizationStatus(for: .audio)
        NSLog(
            "Wingsuit TCC status — Accessibility: %@, ScreenRecording: %@, Microphone: %ld",
            axTrusted ? "granted" : "missing",
            screenOK ? "granted" : "missing",
            micAuth.rawValue
        )
    }

    private func openSettings(tab: SettingsTab) {
        if settingsWindowController == nil {
            settingsWindowController = SettingsWindowController(
                providerManager: providerManager,
                modeManager: modeManager,
                mcpInstaller: mcpInstaller
            )
        }
        settingsWindowController?.show(tab: tab)
    }

    private func toggleScreensharePrivacy() {
        let current = screenshareVisibleOverride ?? (modeManager.activeMode()?.hud.visibleInScreenshare ?? false)
        let next = !current
        screenshareVisibleOverride = next
        stateStore.updateScreenshareVisibility(next)
        eventBus.publish(.screenshareVisibilityChanged(next))
    }

    private func installLocalShortcutMonitor() {
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if event.keyCode == UInt16(kVK_Space) && flags == [.control] {
                self.eventBus.publish(.togglePillRequested)
                return nil
            }
            if event.keyCode == UInt16(kVK_ANSI_D) && flags == [.command] {
                self.eventBus.publish(.toggleInputFocusRequested)
                return nil
            }
            if event.keyCode == UInt16(kVK_ANSI_Comma) && flags == [.command] {
                self.openSettings(tab: .providers)
                return nil
            }
            if event.keyCode == UInt16(kVK_ANSI_A) && flags == [.control, .shift] {
                _ = try? self.modeManager.activateMode(id: "annotation-pipe")
                return nil
            }
            if event.keyCode == UInt16(kVK_ANSI_C) && flags == [.control, .shift] {
                _ = try? self.modeManager.activateMode(id: "hex-coach")
                return nil
            }
            return event
        }
    }

    private func startEventOrchestrator() {
        let stream = eventBus.subscribe()
        orchestratorTask = Task { [weak self] in
            for await event in stream {
                guard let self, !Task.isCancelled else { break }
                await self.handleEvent(event)
            }
        }
    }

    private func handleEvent(_ event: WingsuitEvent) async {
        switch event {
        case .modeChanged(let mode):
            await applyActiveMode(mode)

        case .delimiterStateChanged(let phase):
            if phase == .recordingAnnotation || phase == .recordingCommand {
                await captureOnDelimiterStartIfConfigured()
            }

        case .transcriptPartial(let text, _):
            guard let mode = modeManager.activeMode() else { return }
            let map = semanticMapEngine.latestMap()
            system1Router.handlePartialTranscript(text: text, mode: mode, semanticMap: map) { [weak self] step in
                guard let self else { return }
                _ = await self.actionExecutor.execute(steps: [step], mode: mode)
            }

        case .transcriptCommitted(let text, let kind, let channel, let initialContext):
            guard let mode = modeManager.activeMode() else { return }
            await processCommittedUtterance(
                text: text,
                kind: kind,
                channel: channel,
                initialContext: initialContext,
                mode: mode
            )

        case .inlineTextSubmitted(let text):
            guard let mode = modeManager.activeMode() else { return }
            let record = UtteranceRecord(channel: .mic, text: text, kind: .command, isFinal: true)
            stateStore.appendUtterance(record)
            await processCommittedUtterance(
                text: text,
                kind: .command,
                channel: .mic,
                initialContext: ["source": .string("inline_pill")],
                mode: mode
            )

        case .hardAbortTriggered:
            system1Router.cancelSpeculativeWork()
            hexAudioBridge.resetFSM()
            arbitrator.clearAbortFlag()

        case .dirtyRectsDetected:
            if let mode = modeManager.activeMode(),
               mode.sensors.vision?.axTree?.enabled == true {
                _ = await semanticMapEngine.captureFrontmostMap(config: mode.sensors.vision?.axTree ?? AXTreeConfig())
            }

        default:
            break
        }
    }

    private func applyActiveMode(_ mode: ModeManifest) async {
        screenshareVisibleOverride = nil
        stateStore.updateScreenshareVisibility(mode.hud.visibleInScreenshare)
        hexAudioBridge.configure(for: mode)
        arbitrator.configure(sharedCursor: mode.arbitration.sharedCursor ?? SharedCursorConfig())

        if let vision = mode.sensors.vision, vision.mode == .dirtyRectStream {
            try? await screenStream.startDirtyRectStream(fpsCap: vision.fpsCap ?? 15)
        } else {
            screenStream.stopDirtyRectStream()
        }

        if let axConfig = mode.sensors.vision?.axTree, axConfig.enabled {
            _ = await semanticMapEngine.captureFrontmostMap(config: axConfig)
        }

        if let enterHook = mode.hooks?.onModeEnter {
            await hookRunner.notifyLifecycle(
                scriptPath: enterHook,
                payload: ["mode_id": .string(mode.id), "mode_name": .string(mode.name)]
            )
        }
    }

    private func captureOnDelimiterStartIfConfigured() async {
        guard let mode = modeManager.activeMode(),
              mode.sensors.vision?.mode == .onDelimiterStart else {
            return
        }
        if let axConfig = mode.sensors.vision?.axTree, axConfig.enabled {
            pendingDelimiterMap = await semanticMapEngine.captureFrontmostMap(config: axConfig)
        }
        if let pngData = try? await screenStream.capturePNGSnapshot() {
            pendingDelimiterScreenshotBase64 = pngData.base64EncodedString()
        }
    }

    private func processCommittedUtterance(
        text: String,
        kind: UtteranceKind,
        channel: AudioChannel,
        initialContext: [String: JSONValue],
        mode: ModeManifest
    ) async {
        system1Router.cancelSpeculativeWork()
        arbitrator.clearAbortFlag()

        var payload: [String: JSONValue] = [
            "mode_id": .string(mode.id),
            "utterance": .string(text),
            "kind": .string(kind.rawValue),
            "channel": .string(channel.rawValue),
            "context": .object(initialContext)
        ]

        if let hookPath = mode.hooks?.onUtteranceCommit {
            payload = await hookRunner.transformPayload(scriptPath: hookPath, payload: payload)
        }

        let enrichedContext = payload["context"]?.objectValue ?? initialContext
        let axConfig = mode.sensors.vision?.axTree ?? AXTreeConfig()
        let currentMap: SemanticMap?
        if let cachedDelimiterMap = pendingDelimiterMap {
            currentMap = cachedDelimiterMap
            pendingDelimiterMap = nil
        } else if axConfig.enabled {
            currentMap = await semanticMapEngine.captureFrontmostMap(config: axConfig)
        } else {
            currentMap = semanticMapEngine.latestMap()
        }

        let decision = await system1Router.route(
            utterance: text,
            kind: kind,
            mode: mode,
            semanticMap: currentMap,
            isSpeculative: false
        )

        switch decision {
        case .toolCall(let step, _):
            let execResult = await actionExecutor.execute(steps: [step], mode: mode)
            if case .staleTarget = execResult {
                await escalateToSystem2(
                    utterance: text,
                    kind: kind,
                    reason: "stale_target_bounds",
                    semanticMap: await semanticMapEngine.captureFrontmostMap(config: axConfig),
                    context: enrichedContext,
                    mode: mode
                )
            }

        case .coachCard(let card):
            eventBus.publish(.coachCardPush(card))
            stateStore.updateHUDStatus(.idle)
            eventBus.publish(.hudStatusChanged(.idle))

        case .escalate(let reason):
            await escalateToSystem2(
                utterance: text,
                kind: kind,
                reason: reason,
                semanticMap: currentMap,
                context: enrichedContext,
                mode: mode
            )

        case .noop:
            stateStore.updateHUDStatus(.idle)
            eventBus.publish(.hudStatusChanged(.idle))
        }
    }

    private func escalateToSystem2(
        utterance: String,
        kind: UtteranceKind,
        reason: String,
        semanticMap: SemanticMap?,
        context: [String: JSONValue],
        mode: ModeManifest
    ) async {
        stateStore.updateHUDStatus(.escalatedSys2)
        eventBus.publish(.hudStatusChanged(.escalatedSys2))

        var screenshotBase64 = pendingDelimiterScreenshotBase64
        pendingDelimiterScreenshotBase64 = nil

        if screenshotBase64 == nil,
           mode.sensors.vision?.mode != .off,
           ScreenStream.hasScreenCapturePermission(),
           (reason == "unmapped_canvas" || reason == "low_confidence" || mode.sensors.vision?.mode == .onDelimiterStart) {
            screenshotBase64 = (try? await screenStream.capturePNGSnapshot())?.base64EncodedString()
        }

        let snapshot = stateStore.snapshot(
            activeModeId: mode.id,
            availableModes: modeManager.allModes().map(\.id),
            semanticMap: semanticMap,
            registeredTools: toolRegistry.allTools()
        )

        let req = System2EscalationRequest(
            modeId: mode.id,
            utterance: utterance,
            kind: kind,
            reason: reason,
            semanticMap: semanticMap,
            screenshotPngBase64: screenshotBase64,
            context: context,
            history: snapshot.recentUtterances
        )

        do {
            let response = try await system2Client.escalate(request: req, mode: mode)

            if let modeUpsert = response.modeUpsert {
                _ = try? modeManager.upsertModeYAML(id: modeUpsert.id, yaml: modeUpsert.yaml)
            }
            if let overlays = response.overlays {
                for overlay in overlays {
                    eventBus.publish(.overlayPush(overlay))
                }
            }
            if let cards = response.cards {
                for card in cards {
                    eventBus.publish(.coachCardPush(card))
                }
            }
            if let steps = response.steps, !steps.isEmpty {
                let res = await actionExecutor.execute(steps: steps, mode: mode)
                if case .staleTarget(let nodeId) = res {
                    NSLog("Wingsuit System 2 step aborted due to stale target bounds for %@", nodeId)
                }
            } else if let message = response.message, !message.isEmpty {
                eventBus.publish(.coachCardPush(CoachCard(
                    title: mode.name,
                    bullets: [message],
                    accentHex: mode.accentColor
                )))
            }
        } catch {
            NSLog("Wingsuit System 2 escalation error: %@", error.localizedDescription)
        }

        stateStore.updateHUDStatus(.idle)
        eventBus.publish(.hudStatusChanged(.idle))
    }
}
