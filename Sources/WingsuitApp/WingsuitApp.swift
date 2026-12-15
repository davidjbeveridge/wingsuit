import AppKit
import AVFoundation
import Carbon.HIToolbox
import Foundation
import os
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

/// Non-MainActor background event orchestrator so dirty-rect AX sampling, System 1/2 routing,
/// shell hooks, and action execution never block `@MainActor` or UI interactions.
final class WingsuitOrchestrator: @unchecked Sendable {
    private let eventBus: EventBus
    private let stateStore: RuntimeStateStore
    private let modeManager: ModeManager
    private let toolRegistry: ExternalToolRegistry
    private let semanticMapEngine: SemanticMapEngine
    private let screenStream: ScreenStream
    private let hexAudioBridge: HexAudioBridge
    private let arbitrator: CursorArbitrator
    private let hookRunner: HookRunner
    private let actionExecutor: ActionExecutor
    private let system1Router: System1Router
    private let system2Client: System2Client

    private struct State: Sendable {
        var orchestratorTask: Task<Void, Never>?
        var dirtyRectRefreshTask: Task<Void, Never>?
        var pendingDelimiterScreenshotBase64: String?
        var pendingDelimiterMap: SemanticMap?
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    init(
        eventBus: EventBus,
        stateStore: RuntimeStateStore,
        modeManager: ModeManager,
        toolRegistry: ExternalToolRegistry,
        semanticMapEngine: SemanticMapEngine,
        screenStream: ScreenStream,
        hexAudioBridge: HexAudioBridge,
        arbitrator: CursorArbitrator,
        hookRunner: HookRunner,
        actionExecutor: ActionExecutor,
        system1Router: System1Router,
        system2Client: System2Client
    ) {
        self.eventBus = eventBus
        self.stateStore = stateStore
        self.modeManager = modeManager
        self.toolRegistry = toolRegistry
        self.semanticMapEngine = semanticMapEngine
        self.screenStream = screenStream
        self.hexAudioBridge = hexAudioBridge
        self.arbitrator = arbitrator
        self.hookRunner = hookRunner
        self.actionExecutor = actionExecutor
        self.system1Router = system1Router
        self.system2Client = system2Client
    }

    func start() {
        let stream = eventBus.subscribe()
        let task = Task.detached(priority: .utility) { [weak self] in
            for await event in stream {
                guard let self, !Task.isCancelled else { break }
                await self.handleEvent(event)
            }
        }
        lock.withLock { $0.orchestratorTask = task }
    }

    func stop() {
        let (orch, dirty) = lock.withLock { state -> (Task<Void, Never>?, Task<Void, Never>?) in
            let o = state.orchestratorTask
            let d = state.dirtyRectRefreshTask
            state.orchestratorTask = nil
            state.dirtyRectRefreshTask = nil
            return (o, d)
        }
        orch?.cancel()
        dirty?.cancel()
    }

    func applyActiveMode(_ mode: ModeManifest) async {
        WingsuitLog.app.info("Applying active mode '\(mode.id, privacy: .public)'")
        stateStore.updateScreenshareVisibility(mode.hud.visibleInScreenshare)
        hexAudioBridge.configure(for: mode)
        arbitrator.configure(sharedCursor: mode.arbitration.sharedCursor ?? SharedCursorConfig())

        if let vision = mode.sensors.vision, vision.mode == .dirtyRectStream {
            do {
                try await screenStream.startDirtyRectStream(fpsCap: vision.fpsCap ?? 15)
            } catch {
                WingsuitLog.sensors.error("Dirty-rect stream failed to start: \(error.localizedDescription, privacy: .public)")
            }
        } else {
            screenStream.stopDirtyRectStream()
        }

        if let axConfig = mode.sensors.vision?.axTree, axConfig.enabled {
            _ = await semanticMapEngine.captureFrontmostMap(config: axConfig, throttleBackground: false)
        }

        if let enterHook = mode.hooks?.onModeEnter {
            await hookRunner.notifyLifecycle(
                scriptPath: enterHook,
                payload: ["mode_id": .string(mode.id), "mode_name": .string(mode.name)]
            )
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
            scheduleDirtyRectAXRefresh()

        default:
            break
        }
    }

    private func scheduleDirtyRectAXRefresh() {
        let alreadyRunning = lock.withLock { $0.dirtyRectRefreshTask != nil }
        guard !alreadyRunning else { return }

        guard let mode = modeManager.activeMode(),
              let axConfig = mode.sensors.vision?.axTree,
              axConfig.enabled else {
            return
        }

        let task = Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            _ = await self.semanticMapEngine.captureFrontmostMap(config: axConfig, throttleBackground: true)
            self.lock.withLock { $0.dirtyRectRefreshTask = nil }
        }
        lock.withLock { $0.dirtyRectRefreshTask = task }
    }

    private func captureOnDelimiterStartIfConfigured() async {
        guard let mode = modeManager.activeMode(),
              mode.sensors.vision?.mode == .onDelimiterStart else {
            return
        }
        var capturedMap: SemanticMap?
        if let axConfig = mode.sensors.vision?.axTree, axConfig.enabled {
            capturedMap = await semanticMapEngine.captureFrontmostMap(config: axConfig, throttleBackground: false)
        }
        var screenshotBase64: String?
        if let pngData = try? await screenStream.capturePNGSnapshot() {
            screenshotBase64 = pngData.base64EncodedString()
        }
        let finalMap = capturedMap
        let finalScreenshot = screenshotBase64
        lock.withLock { state in
            state.pendingDelimiterMap = finalMap
            state.pendingDelimiterScreenshotBase64 = finalScreenshot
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
        WingsuitLog.routing.info("Processing utterance (\(kind.rawValue, privacy: .public)) in mode '\(mode.id, privacy: .public)'")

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
        let cachedDelimiterMap = lock.withLock { state -> SemanticMap? in
            let m = state.pendingDelimiterMap
            state.pendingDelimiterMap = nil
            return m
        }

        let currentMap: SemanticMap?
        if let cachedDelimiterMap {
            currentMap = cachedDelimiterMap
        } else if axConfig.enabled {
            currentMap = await semanticMapEngine.captureFrontmostMap(config: axConfig, throttleBackground: false)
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
                    semanticMap: await semanticMapEngine.captureFrontmostMap(config: axConfig, throttleBackground: false),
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
        WingsuitLog.routing.info("Escalating to System 2 (reason=\(reason, privacy: .public))")

        var screenshotBase64 = lock.withLock { state -> String? in
            let s = state.pendingDelimiterScreenshotBase64
            state.pendingDelimiterScreenshotBase64 = nil
            return s
        }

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
                    WingsuitLog.actuators.error("System 2 step aborted due to stale target bounds for \(nodeId, privacy: .public)")
                }
            } else if let message = response.message, !message.isEmpty {
                eventBus.publish(.coachCardPush(CoachCard(
                    title: mode.name,
                    bullets: [message],
                    accentHex: mode.accentColor
                )))
            }
        } catch {
            WingsuitLog.routing.error("System 2 escalation failed: \(error.localizedDescription, privacy: .public)")
        }

        stateStore.updateHUDStatus(.idle)
        eventBus.publish(.hudStatusChanged(.idle))
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let eventBus = EventBus()
    private let stateStore = RuntimeStateStore()
    private let toolRegistry = ExternalToolRegistry()
    private let tokens = DesignTokens.load()
    private let watchdog = MainThreadWatchdog()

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
    private lazy var orchestrator = WingsuitOrchestrator(
        eventBus: eventBus,
        stateStore: stateStore,
        modeManager: modeManager,
        toolRegistry: toolRegistry,
        semanticMapEngine: semanticMapEngine,
        screenStream: screenStream,
        hexAudioBridge: hexAudioBridge,
        arbitrator: arbitrator,
        hookRunner: hookRunner,
        actionExecutor: actionExecutor,
        system1Router: system1Router,
        system2Client: system2Client
    )

    private var statusBarController: StatusBarController?
    private var floatingPillPanel: FloatingPillPanel?
    private var spatialOverlayWindow: SpatialOverlayWindow?
    private var settingsWindowController: SettingsWindowController?
    private var localKeyMonitor: Any?
    private var modeObserverTask: Task<Void, Never>?

    func applicationDidFinishLaunching(_ notification: Notification) {
        WingsuitLog.app.info("Wingsuit launching")
        watchdog.start()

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
        orchestrator.start()

        do {
            try extensionServer.start()
            WingsuitLog.routing.info("ExtensionServer + MCP listening on 127.0.0.1:\(WingsuitConfig.extensionServerPort)")
        } catch {
            WingsuitLog.routing.error("ExtensionServer failed to start: \(error.localizedDescription, privacy: .public)")
        }

        _ = arbitrator.startTap()
        hexAudioBridge.start()

        if let initialMode = modeManager.activeMode() {
            Task.detached(priority: .utility) { [orchestrator] in
                await orchestrator.applyActiveMode(initialMode)
            }
        }

        pill.orderFrontRegardless()
        performTCCDiagnosticsOnLaunch()
    }

    func applicationWillTerminate(_ notification: Notification) {
        WingsuitLog.app.info("Wingsuit terminating")
        watchdog.stop()
        orchestrator.stop()
        modeObserverTask?.cancel()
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
        WingsuitLog.app.info(
            "TCC status — Accessibility: \(axTrusted ? "granted" : "missing", privacy: .public), ScreenRecording: \(screenOK ? "granted" : "missing", privacy: .public), Microphone: \(micAuth.rawValue)"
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
        let current = stateStore.snapshot(
            activeModeId: modeManager.activeMode()?.id,
            availableModes: [],
            semanticMap: nil,
            registeredTools: []
        ).visibleInScreenshare
        let next = !current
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
}
