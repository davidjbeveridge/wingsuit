import AppKit
import AVFoundation
import Carbon.HIToolbox
import Foundation
import os
import WingsuitActuators
import WingsuitArbitration
import WingsuitCore
import WingsuitEngines
import WingsuitKernel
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

/// Non-MainActor background event orchestrator so dirty-rect AX sampling, intent routing,
/// routines, System 1/2 routing, shell hooks, and action execution never block `@MainActor`.
final class WingsuitOrchestrator: @unchecked Sendable {
    private let eventBus: EventBus
    private let stateStore: RuntimeStateStore
    private let settingsStore: SettingsStore
    private let modeManager: ModeManager
    private let providerManager: ProviderManager
    private let routineManager: RoutineManager
    private let toolRegistry: ExternalToolRegistry
    private let semanticMapEngine: SemanticMapEngine
    private let screenStream: ScreenStream
    private let hexAudioBridge: HexAudioBridge
    private let arbitrator: CursorArbitrator
    private let hookRunner: HookRunner
    private let actionExecutor: ActionExecutor
    private let voiceFeedback: VoiceFeedbackController
    private let appleIntelligence: AppleIntelligenceClient
    private let autoIntentRouter: AutoIntentRouter
    private let system1Router: System1Router
    private let system2Client: System2Client
    private let engineRegistry: EngineRegistry
    private let kernelRuntime: KernelRuntime
    private let liveDuplexOrchestrator: LiveDuplexOrchestrator

    private struct State: Sendable {
        var orchestratorTask: Task<Void, Never>?
        var dirtyRectRefreshTask: Task<Void, Never>?
        var periodicPerceptionTask: Task<Void, Never>?
        var pendingDelimiterScreenshotBase64: String?
        var pendingDelimiterMap: SemanticMap?
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    init(
        eventBus: EventBus,
        stateStore: RuntimeStateStore,
        settingsStore: SettingsStore,
        modeManager: ModeManager,
        providerManager: ProviderManager,
        routineManager: RoutineManager,
        toolRegistry: ExternalToolRegistry,
        semanticMapEngine: SemanticMapEngine,
        screenStream: ScreenStream,
        hexAudioBridge: HexAudioBridge,
        arbitrator: CursorArbitrator,
        hookRunner: HookRunner,
        actionExecutor: ActionExecutor,
        voiceFeedback: VoiceFeedbackController,
        appleIntelligence: AppleIntelligenceClient,
        autoIntentRouter: AutoIntentRouter,
        system1Router: System1Router,
        system2Client: System2Client,
        engineRegistry: EngineRegistry,
        kernelRuntime: KernelRuntime,
        liveDuplexOrchestrator: LiveDuplexOrchestrator
    ) {
        self.eventBus = eventBus
        self.stateStore = stateStore
        self.settingsStore = settingsStore
        self.modeManager = modeManager
        self.providerManager = providerManager
        self.routineManager = routineManager
        self.toolRegistry = toolRegistry
        self.semanticMapEngine = semanticMapEngine
        self.screenStream = screenStream
        self.hexAudioBridge = hexAudioBridge
        self.arbitrator = arbitrator
        self.hookRunner = hookRunner
        self.actionExecutor = actionExecutor
        self.voiceFeedback = voiceFeedback
        self.appleIntelligence = appleIntelligence
        self.autoIntentRouter = autoIntentRouter
        self.system1Router = system1Router
        self.system2Client = system2Client
        self.engineRegistry = engineRegistry
        self.kernelRuntime = kernelRuntime
        self.liveDuplexOrchestrator = liveDuplexOrchestrator
    }

    func reloadKernelSettings(_ settings: WingsuitSettings) {
        providerManager.applyRoleAssignments(settings.roleAssignments, for: settings.operatingMode, localOnly: settings.localOnlyGuard)
        let isPTT = (settings.voiceActivationMode == .pushToTalk)
        arbitrator.configurePushToTalk(mode: settings.voiceActivationMode, key: settings.pushToTalkKey)
        hexAudioBridge.setPushToTalkMode(isPTT)
        liveDuplexOrchestrator.setPushToTalkMode(isPTT)
        eventBus.publish(.voiceActivationModeChanged(settings.voiceActivationMode))

        let effectiveEngineChoice = settings.operatingMode.backingCognitiveEngine
        let engine = engineRegistry.engine(for: effectiveEngineChoice)
        let profile = WorkspaceProfile.preset(for: settings.workspaceProfile)
        kernelRuntime.configure(
            engine: engine,
            profile: profile,
            predictivePaintGraceMs: settings.predictivePaintGraceMs,
            traceRecordingEnabled: settings.traceRecordingEnabled
        )
        stateStore.updateScreenshareVisibility(profile.visibleInScreenshare)
        eventBus.publish(.screenshareVisibilityChanged(profile.visibleInScreenshare))
        WingsuitLog.app.info(
            "Kernel v3 configured (mode=\(settings.operatingMode.rawValue, privacy: .public), engine=\(engine.id, privacy: .public), profile=\(profile.id.rawValue, privacy: .public), grace=\(settings.predictivePaintGraceMs)ms)"
        )
    }

    func start() {
        let stream = eventBus.subscribe()
        let task = Task.detached(priority: .utility) { [weak self] in
            for await event in stream {
                guard let self, !Task.isCancelled else { break }
                await self.handleEvent(event)
            }
        }
        let perceptionTask = Task.detached(priority: .utility) { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(2500))
                guard let self, !Task.isCancelled else { break }
                guard self.hexAudioBridge.isListeningEnabled(),
                      ScreenStream.hasScreenCapturePermission(),
                      let mode = self.modeManager.activeMode(),
                      let axConfig = mode.sensors.vision?.axTree,
                      axConfig.enabled else {
                    continue
                }
                if let map = await self.semanticMapEngine.captureFrontmostMap(config: axConfig, throttleBackground: true),
                   self.semanticMapEngine.shouldRefreshBackgroundOCR(for: map) {
                    let cropRect = (map.windowBounds.width > 50 && map.windowBounds.height > 50) ? map.windowBounds.cgRect : nil
                    do {
                        let jpeg = try await self.screenStream.captureJPEGSnapshot(cropRect: cropRect, maxDimension: 1280, quality: 0.70)
                        _ = await self.semanticMapEngine.augmentWithOCR(
                            map: map,
                            pngData: jpeg,
                            imageBounds: cropRect.map { SemanticRect($0) },
                            force: true
                        )
                    } catch {
                        WingsuitLog.sensors.error("Periodic OCR snapshot failed: \(error.localizedDescription, privacy: .public)")
                    }
                }
            }
        }
        lock.withLock {
            $0.orchestratorTask = task
            $0.periodicPerceptionTask = perceptionTask
        }
    }

    func stop() {
        let (orch, dirty, perception) = lock.withLock { state -> (Task<Void, Never>?, Task<Void, Never>?, Task<Void, Never>?) in
            let o = state.orchestratorTask
            let d = state.dirtyRectRefreshTask
            let p = state.periodicPerceptionTask
            state.orchestratorTask = nil
            state.dirtyRectRefreshTask = nil
            state.periodicPerceptionTask = nil
            return (o, d, p)
        }
        orch?.cancel()
        dirty?.cancel()
        perception?.cancel()
    }

    func applyActiveMode(_ mode: ModeManifest) async {
        WingsuitLog.app.info("Applying active mode '\(mode.id, privacy: .public)'")
        let s = settingsStore.current()
        let screenshareVisible = (s.kernelArchitecture == .v3Kernel)
            ? WorkspaceProfile.preset(for: s.workspaceProfile).visibleInScreenshare
            : mode.hud.visibleInScreenshare
        stateStore.updateScreenshareVisibility(screenshareVisible)
        eventBus.publish(.screenshareVisibilityChanged(screenshareVisible))
        hexAudioBridge.configure(for: mode)
        arbitrator.configure(sharedCursor: mode.arbitration.sharedCursor ?? SharedCursorConfig())

        if mode.id == "continuous-voice" {
            hexAudioBridge.setListeningEnabled(true)
        }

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

    func executeRoutine(_ routine: RoutineManifest, utterance: String = "") async {
        let map = semanticMapEngine.latestMap()
        let vars = buildContextVariables(utterance: utterance, map: map, base: [:])
        let rendered = RoutineManager.renderTemplate(routine.template, variables: vars)
        await runRoutine(routine, renderedPrompt: rendered, mode: modeManager.activeMode())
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
            if settingsStore.current().kernelArchitecture == .v3Kernel {
                let packet = InputPipeline.normalize(source: .voicePartial, transcript: text)
                await kernelRuntime.handlePartial(packet: packet)
                return
            }
            let map = semanticMapEngine.latestEffectiveMap()
            if let map, semanticMapEngine.shouldRefreshBackgroundOCR(for: map) {
                preloadBackgroundOCR(for: map)
            }
            let ctx = await DesktopContext.capture(previousApp: semanticMapEngine.previousExternalAppInfo())
            system1Router.handlePartialTranscript(
                text: text,
                mode: mode,
                semanticMap: map,
                desktopContext: ctx,
                onPredictivePreview: { [eventBus] preview in
                    eventBus.publish(.predictivePreviewChanged(preview))
                }
            ) { [weak self] step in
                guard let self else { return }
                _ = await self.actionExecutor.execute(steps: [step], mode: mode)
            }

        case .semanticMapUpdated(let map):
            let effective = semanticMapEngine.latestEffectiveMap() ?? map
            let appNames = await DesktopContext.capture(previousApp: semanticMapEngine.previousExternalAppInfo()).runningApps.map(\.name)
            let nodeNames = effective.nodes.prefix(60).map(\.displayName)
            hexAudioBridge.updateContextualVocabulary(appNames + nodeNames)
            if semanticMapEngine.shouldRefreshBackgroundOCR(for: map) {
                preloadBackgroundOCR(for: map)
            }

        case .transcriptCommitted(let text, let kind, let channel, let initialContext):
            guard let mode = modeManager.activeMode() else { return }
            if settingsStore.current().kernelArchitecture == .v3Kernel {
                await runV3Kernel(
                    source: .voiceFinal,
                    text: text,
                    kind: kind,
                    channel: channel,
                    context: initialContext,
                    mode: mode
                )
                return
            }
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
            if settingsStore.current().kernelArchitecture == .v3Kernel {
                await runV3Kernel(
                    source: .inlineText,
                    text: text,
                    kind: .command,
                    channel: .mic,
                    context: ["source": .string("inline_pill")],
                    mode: mode
                )
                return
            }
            await processCommittedUtterance(
                text: text,
                kind: .command,
                channel: .mic,
                initialContext: ["source": .string("inline_pill")],
                mode: mode
            )

        case .toggleListeningRequested:
            let next = !hexAudioBridge.isListeningEnabled()
            hexAudioBridge.setListeningEnabled(next)

        case .toggleLiveDuplexRequested:
            await toggleLiveDuplex()

        case .pushToTalkStateChanged(let pressed):
            hexAudioBridge.setPushToTalkPressed(pressed)
            if settingsStore.current().audioIOMode == .liveAudio || liveDuplexOrchestrator.isActive() {
                if pressed {
                    if !liveDuplexOrchestrator.isActive() {
                        await toggleLiveDuplex()
                    } else {
                        liveDuplexOrchestrator.handleUserBargeIn()
                    }
                    liveDuplexOrchestrator.setPushToTalkPressed(true)
                } else {
                    liveDuplexOrchestrator.setPushToTalkPressed(false)
                }
            }

        case .cycleFeedbackModeRequested:
            let next = voiceFeedback.cycleFeedbackMode()
            if next != .silentHUD {
                await voiceFeedback.speakIfEnabled("Feedback mode: \(next.displayName).", force: false)
            }

        case .hardAbortTriggered:
            system1Router.cancelSpeculativeWork()
            hexAudioBridge.resetFSM()
            arbitrator.clearAbortFlag()
            voiceFeedback.stopSpeaking()
            liveDuplexOrchestrator.handleUserBargeIn()

        case .resumeFromOverrideRequested:
            hexAudioBridge.setUserOverride(false, reason: "pill_click")

        case .userOverrideChanged(let active):
            if active {
                system1Router.cancelSpeculativeWork()
                voiceFeedback.stopSpeaking()
                if liveDuplexOrchestrator.isActive() {
                    hexAudioBridge.setLiveDuplexActive(false)
                    liveDuplexOrchestrator.stop()
                }
                eventBus.publish(.hudClear)
                eventBus.publish(.coachCardPush(CoachCard(
                    title: "User Override Active",
                    bullets: ["Paused all actions. Say \"your controls\" or \"wingsuit resume\" to resume."],
                    accentHex: "#F59E0B",
                    ttlSeconds: 3.5
                )))
            } else {
                eventBus.publish(.coachCardPush(CoachCard(
                    title: "Wingsuit Resumed",
                    bullets: ["Back online. Say \"stand down\" or \"my controls\" anytime to pause."],
                    accentHex: "#06B6D4",
                    ttlSeconds: 2.5
                )))
                await voiceFeedback.speakIfEnabled("Your controls. Wingsuit is back online.")
            }

        case .dirtyRectsDetected:
            scheduleDirtyRectAXRefresh()

        default:
            break
        }
    }

    private func toggleLiveDuplex() async {
        if liveDuplexOrchestrator.isActive() {
            hexAudioBridge.setLiveDuplexActive(false)
            liveDuplexOrchestrator.stop()
            return
        }
        let mode = modeManager.activeMode() ?? ModeManifest(
            id: "auto",
            name: "Auto",
            description: "Always-on Live Duplex",
            icon: "paperplane.fill",
            accentColor: "#06B6D4",
            trigger: TriggerConfig(type: .hybridVadOrDelimiter),
            sensors: SensorsConfig(),
            arbitration: ArbitrationConfig(),
            hud: HUDConfig(visibleInScreenshare: true, pillStyle: "expanded_hybrid", renderTargets: ["floating_pill"]),
            routing: RoutingConfig(),
            tools: ["ui.click", "ui.double_click", "ui.type_text", "ui.key_chord", "ui.scroll", "app.focus", "app.launch"]
        )
        let settings = settingsStore.current()
        let includeVideo = (settings.operatingMode == .liveDuplex)
        let profile = WorkspaceProfile.preset(for: settings.workspaceProfile)
        var delegate: (@Sendable (String) async -> String)? = nil
        if !includeVideo {
            let kernel = kernelRuntime
            let store = stateStore
            delegate = { @Sendable (utterance: String) async -> String in
                let history = store.snapshot(
                    activeModeId: mode.id,
                    availableModes: [],
                    semanticMap: nil,
                    registeredTools: []
                ).recentUtterances
                let packet = InputPipeline.normalize(
                    source: .voiceFinal,
                    channel: .mic,
                    transcript: utterance,
                    delimiterKind: .command,
                    conversationHistory: history,
                    metadata: ["source": .string("live_audio_frontend")]
                )
                return await kernel.handleCommitted(packet: packet, mode: mode, conversationHistory: history)
            }
        }
        hexAudioBridge.setListeningEnabled(true)
        hexAudioBridge.setLiveDuplexActive(true)
        let started = await liveDuplexOrchestrator.start(
            mode: mode,
            profile: profile,
            includeVideoFrames: includeVideo,
            hybridDelegate: delegate
        )
        if !started {
            hexAudioBridge.setLiveDuplexActive(false)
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

    private func preloadBackgroundOCR(for map: SemanticMap) {
        guard ScreenStream.hasScreenCapturePermission() else { return }
        Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            let cropRect = (map.windowBounds.width > 50 && map.windowBounds.height > 50) ? map.windowBounds.cgRect : nil
            let jpeg: Data
            do {
                jpeg = try await self.screenStream.captureJPEGSnapshot(cropRect: cropRect, maxDimension: 1280, quality: 0.70)
            } catch {
                WingsuitLog.sensors.error("Background OCR snapshot failed: \(error.localizedDescription, privacy: .public)")
                return
            }
            let augmented = await self.semanticMapEngine.augmentWithOCR(
                map: map,
                pngData: jpeg,
                imageBounds: cropRect.map { SemanticRect($0) },
                force: true
            )
            let appNames = await DesktopContext.capture(previousApp: self.semanticMapEngine.previousExternalAppInfo()).runningApps.map(\.name)
            let nodeNames = augmented.prunedForSystem1(maxNodes: 80).map(\.displayName)
            self.hexAudioBridge.updateContextualVocabulary(appNames + nodeNames)
        }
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

    private func runV3Kernel(
        source: InputSource,
        text: String,
        kind: UtteranceKind,
        channel: AudioChannel,
        context: [String: JSONValue],
        mode: ModeManifest
    ) async {
        let lower = text.lowercased()
        if !settingsStore.current().hasCompletedOnboarding && lower.contains("highlight") && lower.contains("done") {
            eventBus.publish(.liveTestHighlightRequested)
            await voiceFeedback.speakIfEnabled("Highlighted the Done button.")
            return
        }

        let history = stateStore.snapshot(
            activeModeId: mode.id,
            availableModes: [],
            semanticMap: nil,
            registeredTools: []
        ).recentUtterances
        let packet = InputPipeline.normalize(
            source: source,
            channel: channel,
            transcript: text,
            delimiterKind: kind,
            conversationHistory: history,
            metadata: context
        )
        WingsuitLog.routing.notice("Kernel v3 processing [\(self.kernelRuntime.currentEngineId(), privacy: .public)]: \(text, privacy: .public)")
        _ = await kernelRuntime.handleCommitted(packet: packet, mode: mode, conversationHistory: history)
    }

    private func processCommittedUtterance(
        text: String,
        kind: UtteranceKind,
        channel: AudioChannel,
        initialContext: [String: JSONValue],
        mode: ModeManifest
    ) async {
        system1Router.cancelSpeculativeWork()
        arbitrator.clearHumanYieldForExplicitCommand()
        eventBus.publish(.predictivePreviewChanged(nil))
        WingsuitLog.routing.notice("Processing utterance (\(kind.rawValue, privacy: .public)) in mode '\(mode.id, privacy: .public)': \(text, privacy: .public)")

        // Onboarding 10s Live Test trigger ("Highlight the Done button")
        let lower = text.lowercased()
        if !settingsStore.current().hasCompletedOnboarding && lower.contains("highlight") && lower.contains("done") {
            eventBus.publish(.liveTestHighlightRequested)
            await voiceFeedback.speakIfEnabled("Highlighted the Done button.")
            return
        }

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
            let freshAX = await semanticMapEngine.captureFrontmostMap(config: axConfig, throttleBackground: false)
            if let freshAX,
               let augmented = semanticMapEngine.latestEffectiveMap(),
               augmented.bundleId == freshAX.bundleId,
               augmented.windowTitle == freshAX.windowTitle {
                currentMap = augmented
            } else {
                currentMap = freshAX
            }
        } else {
            currentMap = semanticMapEngine.latestEffectiveMap()
        }

        let desktopContext = await DesktopContext.capture(previousApp: semanticMapEngine.previousExternalAppInfo())

        // Always-On Intent Router when running Auto mode, explicit `/` slash command, or wake-addressed query ("Hey Wingsuit ...")
        if mode.id == "auto" ||
            mode.id == "continuous-voice" ||
            text.trimmingCharacters(in: .whitespaces).hasPrefix("/") ||
            AutoIntentRouter.extractWakeQuery(from: text) != nil {
            let vars = buildContextVariables(utterance: text, map: currentMap, base: enrichedContext)
            let appName = currentMap?.appName ?? desktopContext.frontmostAppName ?? ""
            let lane = await autoIntentRouter.classify(
                utterance: text,
                activeAppName: appName,
                contextVariables: vars,
                desktopContext: desktopContext
            )
            WingsuitLog.routing.notice("AutoIntentRouter classified '\(text, privacy: .public)' -> \(String(describing: lane), privacy: .public)")

            switch lane {
            case .ignore:
                WingsuitLog.routing.debug("Ignored non-directed speech: '\(text, privacy: .public)'")
                stateStore.updateHUDStatus(.idle)
                eventBus.publish(.hudStatusChanged(.idle))
                return

            case .routine(let routine, let renderedPrompt):
                await runRoutine(routine, renderedPrompt: renderedPrompt, mode: mode)
                return

            case .modeHandoff(let targetModeId):
                if let activated = try? modeManager.activateMode(id: targetModeId) {
                    let msg = "Switched to \(activated.name)."
                    eventBus.publish(.coachCardPush(CoachCard(
                        title: activated.name,
                        bullets: [activated.description],
                        accentHex: activated.accentColor,
                        ttlSeconds: 3.0
                    )))
                    await voiceFeedback.speakIfEnabled(msg)
                }
                return

            case .agentDispatch(let agentId, let prompt):
                await dispatchToAgent(agentId: agentId, prompt: prompt, accentHex: mode.accentColor)
                return

            case .hudAnswer(let prompt):
                stateStore.updateHUDStatus(.escalatedSys2)
                eventBus.publish(.hudStatusChanged(.escalatedSys2))
                let promptLower = prompt.lowercased()
                let screenMarkers = ["screen", "window", "this", "what am i", "what's on", "tab", "error", "button"]
                let includeScreen = screenMarkers.contains(where: { promptLower.contains($0) })
                let screenCtx: String? = includeScreen
                    ? (currentMap?.compactTSV(maxNodes: 25) ?? desktopContext.promptSummary())
                    : nil
                if let card = await system2Client.answerQuery(prompt: prompt, screenContext: screenCtx) {
                    eventBus.publish(.coachCardPush(card))
                    let spoken = await appleIntelligence.summarizeForSpeech(card.bullets.joined(separator: " "))
                    await voiceFeedback.speakIfEnabled(spoken)
                } else {
                    await escalateToSystem2(
                        utterance: text,
                        kind: kind,
                        reason: "hud_answer",
                        semanticMap: currentMap,
                        context: enrichedContext,
                        mode: mode
                    )
                }
                stateStore.updateHUDStatus(.idle)
                eventBus.publish(.hudStatusChanged(.idle))
                return

            case .uiPilot(let pilotUtterance):
                await runUIPilotPath(
                    utterance: pilotUtterance,
                    kind: kind,
                    mode: mode,
                    currentMap: currentMap,
                    desktopContext: desktopContext,
                    axConfig: axConfig,
                    enrichedContext: enrichedContext
                )
                return
            }
        }

        await runUIPilotPath(
            utterance: text,
            kind: kind,
            mode: mode,
            currentMap: currentMap,
            desktopContext: desktopContext,
            axConfig: axConfig,
            enrichedContext: enrichedContext
        )
    }

    private func runUIPilotPath(
        utterance: String,
        kind: UtteranceKind,
        mode: ModeManifest,
        currentMap: SemanticMap?,
        desktopContext: DesktopContext? = nil,
        axConfig: AXTreeConfig,
        enrichedContext: [String: JSONValue]
    ) async {
        let clauses = System1Router.splitCompoundClauses(utterance)
        var loopMap = currentMap
        var loopDesktopContext = desktopContext

        for (clauseIndex, clause) in clauses.enumerated() {
            if clauseIndex > 0 {
                try? await Task.sleep(for: .milliseconds(220))
                if axConfig.enabled {
                    loopMap = await semanticMapEngine.captureFrontmostMap(config: axConfig, throttleBackground: false)
                }
                loopDesktopContext = await DesktopContext.capture(previousApp: semanticMapEngine.previousExternalAppInfo())
            }

            let ok = await runSingleUIPilotClause(
                utterance: clause,
                kind: kind,
                mode: mode,
                currentMap: loopMap,
                desktopContext: loopDesktopContext,
                axConfig: axConfig,
                enrichedContext: enrichedContext,
                speakCompletion: clauseIndex == clauses.count - 1
            )
            if !ok {
                break
            }
        }
    }

    private func runSingleUIPilotClause(
        utterance: String,
        kind: UtteranceKind,
        mode: ModeManifest,
        currentMap: SemanticMap?,
        desktopContext: DesktopContext?,
        axConfig: AXTreeConfig,
        enrichedContext: [String: JSONValue],
        speakCompletion: Bool
    ) async -> Bool {
        var effectiveMap = semanticMapEngine.latestEffectiveMap() ?? currentMap
        if let currentMap, effectiveMap?.bundleId != currentMap.bundleId || effectiveMap?.windowTitle != currentMap.windowTitle {
            effectiveMap = currentMap
        }
        let hasOCRNodes = effectiveMap?.nodes.contains(where: { $0.id.hasPrefix("ocr_") }) == true
        let needsOCRRefresh = !hasOCRNodes || (effectiveMap.map { semanticMapEngine.shouldRefreshBackgroundOCR(for: $0) } ?? true)

        var screenshotData: Data?
        if ScreenStream.hasScreenCapturePermission(), needsOCRRefresh {
            let cropRect = (effectiveMap?.windowBounds).flatMap { ($0.width > 50 && $0.height > 50) ? $0.cgRect : nil }
            if let jpeg = try? await screenStream.captureJPEGSnapshot(cropRect: cropRect, maxDimension: 1280, quality: 0.72) {
                screenshotData = jpeg
                if let map = effectiveMap {
                    effectiveMap = await semanticMapEngine.augmentWithOCR(
                        map: map,
                        pngData: jpeg,
                        imageBounds: cropRect.map { SemanticRect($0) },
                        force: true
                    )
                } else {
                    let screenSize = await MainActor.run {
                        NSScreen.screens.first?.frame.size ?? NSSize(width: 1440, height: 900)
                    }
                    let fallbackBounds = cropRect.map { SemanticRect($0) }
                        ?? SemanticRect(x: 0, y: 0, width: screenSize.width, height: screenSize.height)
                    effectiveMap = await semanticMapEngine.buildOCRMapFromScreenshot(
                        pngData: jpeg,
                        appName: desktopContext?.frontmostAppName ?? "Screen",
                        bundleId: desktopContext?.frontmostBundleId ?? "screen.ocr",
                        imageBounds: fallbackBounds
                    )
                }
            }
        }

        let decision = await system1Router.route(
            utterance: utterance,
            kind: kind,
            mode: mode,
            semanticMap: effectiveMap,
            isSpeculative: false,
            desktopContext: desktopContext,
            screenshotJPEGData: screenshotData
        )

        switch decision {
        case .toolCall(let step, _):
            return await executePilotSteps(
                [step],
                utterance: utterance,
                kind: kind,
                effectiveMap: effectiveMap,
                axConfig: axConfig,
                enrichedContext: enrichedContext,
                mode: mode,
                speakCompletion: speakCompletion
            )

        case .toolSteps(let steps, _):
            return await executePilotSteps(
                steps,
                utterance: utterance,
                kind: kind,
                effectiveMap: effectiveMap,
                axConfig: axConfig,
                enrichedContext: enrichedContext,
                mode: mode,
                speakCompletion: speakCompletion
            )

        case .coachCard(let card):
            eventBus.publish(.coachCardPush(card))
            stateStore.updateHUDStatus(.idle)
            eventBus.publish(.hudStatusChanged(.idle))
            if speakCompletion {
                await voiceFeedback.speakIfEnabled(card.bullets.first ?? card.title)
            }
            return true

        case .escalate(let reason):
            await escalateToSystem2(
                utterance: utterance,
                kind: kind,
                reason: reason,
                semanticMap: effectiveMap ?? currentMap,
                context: enrichedContext,
                mode: mode
            )
            return false

        case .noop:
            stateStore.updateHUDStatus(.idle)
            eventBus.publish(.hudStatusChanged(.idle))
            return true
        }
    }

    @discardableResult
    private func executePilotSteps(
        _ steps: [ActionStep],
        utterance: String,
        kind: UtteranceKind,
        effectiveMap: SemanticMap?,
        axConfig: AXTreeConfig,
        enrichedContext: [String: JSONValue],
        mode: ModeManifest,
        speakCompletion: Bool = true
    ) async -> Bool {
        guard let primary = steps.first else { return false }
        WingsuitLog.actuators.notice("Executing \(steps.count) step(s) starting with '\(primary.tool, privacy: .public)' (node=\(primary.nodeId ?? "none", privacy: .public))")
        let execResult = await actionExecutor.execute(steps: steps, mode: mode)
        switch execResult {
        case .staleTarget:
            await escalateToSystem2(
                utterance: utterance,
                kind: kind,
                reason: "stale_target_bounds",
                semanticMap: await semanticMapEngine.captureFrontmostMap(config: axConfig, throttleBackground: false) ?? effectiveMap,
                context: enrichedContext,
                mode: mode
            )
            return false
        case .executed:
            if speakCompletion {
                if steps.count > 1 {
                    await voiceFeedback.speakIfEnabled("Done.")
                } else if let targetDesc = primary.nodeId ?? primary.arguments["text"]?.stringValue ?? primary.arguments["app"]?.stringValue {
                    await voiceFeedback.speakIfEnabled("Done: \(primary.tool) on \(targetDesc).")
                } else {
                    await voiceFeedback.speakIfEnabled("Executed \(primary.tool).")
                }
            }
            return true
        case .blocked(let reason), .failed(let reason):
            WingsuitLog.actuators.error("ActionExecutor \(primary.tool, privacy: .public) did not complete: \(reason, privacy: .public)")
            eventBus.publish(.coachCardPush(CoachCard(
                title: "Action Blocked / Failed",
                bullets: [reason],
                accentHex: "#F59E0B",
                ttlSeconds: 4.5
            )))
            stateStore.updateHUDStatus(.idle)
            eventBus.publish(.hudStatusChanged(.idle))
            return false
        case .yieldedToHuman:
            WingsuitLog.actuators.notice("ActionExecutor yielded to human cursor")
            stateStore.updateHUDStatus(.humanYield)
            eventBus.publish(.hudStatusChanged(.humanYield))
            return false
        case .aborted:
            stateStore.updateHUDStatus(.idle)
            eventBus.publish(.hudStatusChanged(.idle))
            return false
        }
    }

    private func runRoutine(_ routine: RoutineManifest, renderedPrompt: String, mode: ModeManifest?) async {
        let accent = mode?.accentColor ?? "#06B6D4"
        WingsuitLog.routing.info("Running routine '\(routine.id, privacy: .public)'")

        switch routine.targetKind {
        case .modeHandoff:
            if let modeId = routine.modeHandoffId, let activated = try? modeManager.activateMode(id: modeId) {
                eventBus.publish(.routineExecuted(routine.id, summary: "Switched to \(activated.name)"))
                eventBus.publish(.coachCardPush(CoachCard(
                    title: "Routine: \(routine.name)",
                    bullets: ["Switched active mode to \(activated.name)."],
                    accentHex: activated.accentColor,
                    ttlSeconds: 3.0
                )))
                await voiceFeedback.speakIfEnabled("Switched to \(activated.name).")
            }

        case .agentDispatch:
            let agentId = routine.targetAgentId ?? "agent-opencode"
            await dispatchToAgent(agentId: agentId, prompt: renderedPrompt, accentHex: accent)
            if let modeId = routine.modeHandoffId {
                _ = try? modeManager.activateMode(id: modeId)
            }

        case .shellScript:
            let cmd = RoutineManager.renderTemplate(
                routine.shellCommand ?? renderedPrompt,
                variables: buildContextVariables(utterance: renderedPrompt, map: semanticMapEngine.latestEffectiveMap(), base: [:])
            )
            let output = await runShellCommand(cmd)
            let snippet = output.isEmpty ? "Completed with no output." : String(output.prefix(240))
            eventBus.publish(.routineExecuted(routine.id, summary: snippet))
            eventBus.publish(.coachCardPush(CoachCard(
                title: "Routine: \(routine.name)",
                bullets: [snippet],
                accentHex: accent,
                ttlSeconds: 5.0
            )))
            let spoken = await appleIntelligence.summarizeForSpeech(snippet)
            await voiceFeedback.speakIfEnabled(spoken)

        case .mcpTool:
            let msg = "Dispatched MCP tool \(routine.mcpToolName ?? "tool") on \(routine.mcpServerName ?? "server")."
            eventBus.publish(.routineExecuted(routine.id, summary: msg))
            eventBus.publish(.coachCardPush(CoachCard(
                title: "Routine: \(routine.name)",
                bullets: [msg],
                accentHex: accent,
                ttlSeconds: 4.0
            )))
            await voiceFeedback.speakIfEnabled(msg)

        case .uiPrompt:
            if let active = mode ?? modeManager.activeMode() {
                let map = semanticMapEngine.latestEffectiveMap()
                await runUIPilotPath(
                    utterance: renderedPrompt,
                    kind: .command,
                    mode: active,
                    currentMap: map,
                    axConfig: active.sensors.vision?.axTree ?? AXTreeConfig(),
                    enrichedContext: [:]
                )
            }
        }
    }

    private func dispatchToAgent(agentId: String, prompt: String, accentHex: String) async {
        stateStore.updateHUDStatus(.escalatedSys2)
        eventBus.publish(.hudStatusChanged(.escalatedSys2))
        defer {
            stateStore.updateHUDStatus(.idle)
            eventBus.publish(.hudStatusChanged(.idle))
        }

        do {
            let response = try await system2Client.dispatchToLocalAgent(agentId: agentId, prompt: prompt)
            let msg = response.message ?? "Dispatched task to \(agentId)."
            let bullets = msg.split(separator: "\n").map(String.init).prefix(4)
            eventBus.publish(.coachCardPush(CoachCard(
                title: providerManager.profile(id: agentId)?.name ?? agentId,
                bullets: bullets.isEmpty ? [msg] : Array(bullets),
                accentHex: accentHex,
                ttlSeconds: 6.5
            )))
            let spoken = await appleIntelligence.summarizeForSpeech(msg)
            await voiceFeedback.speakIfEnabled(spoken)
        } catch {
            let errText = "Agent dispatch failed: \(error.localizedDescription)"
            WingsuitLog.routing.error("\(errText, privacy: .public)")
            eventBus.publish(.coachCardPush(CoachCard(
                title: "Agent Dispatch Notice",
                bullets: [errText],
                accentHex: "#F59E0B",
                ttlSeconds: 5.0
            )))
            await voiceFeedback.speakIfEnabled(errText)
        }
    }

    private func buildContextVariables(
        utterance: String,
        map: SemanticMap?,
        base: [String: JSONValue]
    ) -> [String: String] {
        var vars: [String: String] = [
            "utterance": utterance,
            "frontmost_app": map?.appName ?? "",
            "ax_summary": map?.compactTSV(maxNodes: 25) ?? "",
            "active_url": base["active_url"]?.stringValue ?? "",
            "selected_text": base["selected_text"]?.stringValue ?? "",
            "screenshot_path": base["screenshot_path"]?.stringValue ?? ""
        ]
        for (k, v) in base {
            if let s = v.stringValue {
                vars[k] = s
            }
        }
        return vars
    }

    private func runShellCommand(_ command: String) async -> String {
        await withCheckedContinuation { continuation in
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/bin/zsh")
            proc.arguments = ["-lc", command]
            let pipe = Pipe()
            proc.standardOutput = pipe
            proc.standardError = pipe
            proc.terminationHandler = { _ in
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                continuation.resume(returning: text)
            }
            do {
                try proc.run()
            } catch {
                continuation.resume(returning: error.localizedDescription)
            }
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
                } else {
                    await voiceFeedback.speakIfEnabled("Done.")
                }
            } else {
                let hasCards = !(response.cards?.isEmpty ?? true)
                if !hasCards, let message = response.message, !message.isEmpty {
                    eventBus.publish(.coachCardPush(CoachCard(
                        title: mode.name,
                        bullets: [message],
                        accentHex: mode.accentColor,
                        ttlSeconds: 4.5
                    )))
                }
                if let speechText = response.message ?? response.cards?.first?.bullets.first, !speechText.isEmpty {
                    let spoken = await appleIntelligence.summarizeForSpeech(speechText)
                    await voiceFeedback.speakIfEnabled(spoken)
                }
            }
        } catch {
            WingsuitLog.routing.error("System 2 escalation failed: \(error.localizedDescription, privacy: .public)")
            eventBus.publish(.coachCardPush(CoachCard(
                title: "Escalation Failed",
                bullets: [error.localizedDescription],
                accentHex: "#F59E0B",
                ttlSeconds: 5.0
            )))
        }

        stateStore.updateHUDStatus(.idle)
        eventBus.publish(.hudStatusChanged(.idle))
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let eventBus = EventBus()
    private let stateStore = RuntimeStateStore()
    private let settingsStore = SettingsStore()
    private let toolRegistry = ExternalToolRegistry()
    private let tokens = DesignTokens.load()
    private let watchdog = MainThreadWatchdog()

    private lazy var modeManager = ModeManager(eventBus: eventBus)
    private lazy var providerManager = ProviderManager()
    private lazy var routineManager = RoutineManager()
    private lazy var appleIntelligence = AppleIntelligenceClient()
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
    private lazy var voiceFeedback = VoiceFeedbackController(
        eventBus: eventBus,
        stateStore: stateStore,
        settingsStore: settingsStore,
        providerManager: providerManager
    )
    private lazy var autoIntentRouter = AutoIntentRouter(
        routineManager: routineManager,
        modeManager: modeManager,
        providerManager: providerManager,
        appleIntelligence: appleIntelligence
    )
    private lazy var system1Router = System1Router(
        eventBus: eventBus,
        stateStore: stateStore,
        toolRegistry: toolRegistry,
        providerManager: providerManager
    )
    private lazy var system2Client = System2Client(
        providerManager: providerManager,
        appleIntelligence: appleIntelligence
    )
    private lazy var mcpServer = MCPServer(
        modeManager: modeManager,
        eventBus: eventBus,
        stateStore: stateStore,
        semanticMapEngine: semanticMapEngine,
        toolRegistry: toolRegistry,
        actionExecutor: actionExecutor
    )
    private lazy var mcpInstaller = MCPAgentInstaller()
    private lazy var mcpClientManager = MCPClientManager(toolRegistry: toolRegistry)
    private lazy var extensionServer = ExtensionServer(
        modeManager: modeManager,
        eventBus: eventBus,
        stateStore: stateStore,
        semanticMapEngine: semanticMapEngine,
        toolRegistry: toolRegistry,
        mcpServer: mcpServer
    )
    private lazy var engineRegistry = EngineRegistry(
        providerManager: providerManager,
        appleIntelligence: appleIntelligence,
        settingsStore: settingsStore
    )
    private lazy var capabilityRegistry = CapabilityRegistry(
        routineManager: routineManager,
        providerManager: providerManager,
        toolRegistry: toolRegistry
    )
    private lazy var liveKernelScreen = LiveKernelScreenDriver(
        semanticMapEngine: semanticMapEngine,
        screenStream: screenStream,
        modeManager: modeManager
    )
    private lazy var liveKernelInput = LiveKernelInputDriver(
        arbitrator: arbitrator,
        semanticMapEngine: semanticMapEngine,
        actionExecutor: actionExecutor,
        system2Client: system2Client,
        mcpClientManager: mcpClientManager
    )
    private lazy var streamingPCMPlayer = StreamingPCMPlayer()
    private lazy var liveDuplexOrchestrator = LiveDuplexOrchestrator(
        providerManager: providerManager,
        settingsStore: settingsStore,
        screenDriver: liveKernelScreen,
        inputDriver: liveKernelInput,
        hudSink: liveKernelHUD,
        pcmPlayer: streamingPCMPlayer,
        eventBus: eventBus
    )
    private lazy var liveKernelHUD = LiveKernelHUDSink(
        eventBus: eventBus,
        stateStore: stateStore,
        voiceFeedback: voiceFeedback,
        appleIntelligence: appleIntelligence
    )
    private lazy var kernelRuntime = KernelRuntime(
        engine: engineRegistry.engine(for: settingsStore.current().cognitiveEngine),
        profile: WorkspaceProfile.preset(for: settingsStore.current().workspaceProfile),
        screenDriver: liveKernelScreen,
        inputDriver: liveKernelInput,
        hudSink: liveKernelHUD,
        capabilityRegistry: capabilityRegistry,
        traceRecorder: TraceRecorder(enabled: settingsStore.current().traceRecordingEnabled),
        predictivePaintGraceMs: settingsStore.current().predictivePaintGraceMs
    )
    private lazy var orchestrator = WingsuitOrchestrator(
        eventBus: eventBus,
        stateStore: stateStore,
        settingsStore: settingsStore,
        modeManager: modeManager,
        providerManager: providerManager,
        routineManager: routineManager,
        toolRegistry: toolRegistry,
        semanticMapEngine: semanticMapEngine,
        screenStream: screenStream,
        hexAudioBridge: hexAudioBridge,
        arbitrator: arbitrator,
        hookRunner: hookRunner,
        actionExecutor: actionExecutor,
        voiceFeedback: voiceFeedback,
        appleIntelligence: appleIntelligence,
        autoIntentRouter: autoIntentRouter,
        system1Router: system1Router,
        system2Client: system2Client,
        engineRegistry: engineRegistry,
        kernelRuntime: kernelRuntime,
        liveDuplexOrchestrator: liveDuplexOrchestrator
    )

    private var statusBarController: StatusBarController?
    private var floatingPillPanel: FloatingPillPanel?
    private var spatialOverlayWindow: SpatialOverlayWindow?
    private var settingsWindowController: SettingsWindowController?
    private var setupWizardController: SetupWizardWindowController?
    private var localKeyMonitor: Any?
    private var eventObserverTask: Task<Void, Never>?

    func applicationDidFinishLaunching(_ notification: Notification) {
        WingsuitLog.app.info("Wingsuit v2 launching")
        watchdog.start()

        seedDefaultConfigIfNeeded()
        _ = try? modeManager.loadModes()
        modeManager.startWatching()

        let launchSettings = settingsStore.current()
        hexAudioBridge.setListeningEnabled(launchSettings.listeningEnabledByDefault)
        hexAudioBridge.setSystemAudioSuppressionEnabled(launchSettings.suppressMicDuringSystemAudio)
        hexAudioBridge.setSTTEngine(launchSettings.sttEngine)
        screenStream.setOnSystemAudioLevel { [hexAudioBridge] level in
            hexAudioBridge.updateSystemAudioLevel(level)
        }
        hexAudioBridge.setOnSpeechActivity { [voiceFeedback, liveDuplexOrchestrator] in
            voiceFeedback.stopSpeaking()
            if liveDuplexOrchestrator.isActive() {
                liveDuplexOrchestrator.handleUserBargeIn()
            }
        }
        hexAudioBridge.setOnLiveDuplexPCM16k { [liveDuplexOrchestrator] pcm16k in
            liveDuplexOrchestrator.ingestMicPCM16k(pcm16k)
        }
        streamingPCMPlayer.setOnPlaybackStateChanged { [hexAudioBridge] speaking in
            hexAudioBridge.setTTSPlaybackActive(speaking)
        }
        liveDuplexOrchestrator.setOnAutoDisable { [hexAudioBridge] in
            hexAudioBridge.setLiveDuplexActive(false)
        }
        voiceFeedback.setOnSpeakingStateChanged { [hexAudioBridge, streamingPCMPlayer] speaking in
            hexAudioBridge.setTTSPlaybackActive(speaking || streamingPCMPlayer.isPlaying())
        }
        voiceFeedback.setFeedbackMode(launchSettings.defaultFeedbackMode, persist: false)
        let initialAppNames = DesktopContext.capture().runningApps.map(\.name)
        hexAudioBridge.updateContextualVocabulary(initialAppNames)

        let pill = FloatingPillPanel(
            eventBus: eventBus,
            modeManager: modeManager,
            tokens: tokens,
            onToggleListening: { [weak self] in
                guard let self else { return }
                self.hexAudioBridge.setListeningEnabled(!self.hexAudioBridge.isListeningEnabled())
            },
            onToggleLiveDuplex: { [weak self] in
                self?.eventBus.publish(.toggleLiveDuplexRequested)
            },
            onCycleFeedbackMode: { [weak self] in
                guard let self else { return }
                let next = self.voiceFeedback.cycleFeedbackMode()
                Task.detached(priority: .utility) { [voiceFeedback = self.voiceFeedback] in
                    await voiceFeedback.speakIfEnabled("Feedback mode: \(next.displayName).", force: false)
                }
            },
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
            },
            onShowSettings: { [weak self] in
                self?.openSettings(tab: nil)
            },
            onToggleListening: { [weak self] in
                guard let self else { return }
                self.hexAudioBridge.setListeningEnabled(!self.hexAudioBridge.isListeningEnabled())
            },
            onToggleLiveDuplex: { [weak self] in
                self?.eventBus.publish(.toggleLiveDuplexRequested)
            },
            onSelectFeedbackMode: { [weak self] mode in
                self?.voiceFeedback.setFeedbackMode(mode, persist: true)
            },
            onShowSetupWizard: { [weak self] in
                self?.openSetupWizard(resetToFirstStep: false)
            },
            onLaunchSetupWizard: { [weak self] in
                self?.openSetupWizard(resetToFirstStep: true)
            },
            onBringWindowsToFront: { [weak self] in
                self?.bringOpenWindowsToFront()
            },
            isSetupWizardOpen: { [weak self] in
                self?.setupWizardController?.isWindowOpen ?? false
            },
            isSettingsOpen: { [weak self] in
                self?.settingsWindowController?.isWindowOpen ?? false
            }
        )

        observeUIEvents()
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
        orchestrator.reloadKernelSettings(launchSettings)

        Task.detached(priority: .utility) { [appleIntelligence, providerManager] in
            await providerManager.syncLocalServerModels()
            await appleIntelligence.prewarm()
        }

        pill.orderFrontRegardless()
        performTCCDiagnosticsOnLaunch()

        if !launchSettings.hasCompletedOnboarding {
            openSetupWizard(resetToFirstStep: true)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        WingsuitLog.app.info("Wingsuit terminating")
        watchdog.stop()
        orchestrator.stop()
        liveDuplexOrchestrator.stop()
        eventObserverTask?.cancel()
        if let localKeyMonitor {
            NSEvent.removeMonitor(localKeyMonitor)
        }
        arbitrator.stopTap()
        hexAudioBridge.stop()
        screenStream.stopDirtyRectStream()
        modeManager.stopWatching()
        extensionServer.stop()
    }

    private func observeUIEvents() {
        let stream = eventBus.subscribe()
        eventObserverTask = Task { @MainActor [weak self] in
            for await event in stream {
                guard let self else { break }
                if case .openSettingsRequested(let tabKey) = event {
                    self.openSettings(tab: SettingsTab.from(rawKey: tabKey))
                }
            }
        }
    }

    private func seedDefaultConfigIfNeeded() {
        let fm = FileManager.default
        let modesDir = WingsuitConfig.modesDirectory
        try? fm.createDirectory(at: modesDir, withIntermediateDirectories: true)

        let modeSources: [URL?] = [
            Bundle.main.resourceURL?.appendingPathComponent("modes"),
            URL(fileURLWithPath: fm.currentDirectoryPath).appendingPathComponent("modes")
        ]
        for srcRoot in modeSources.compactMap({ $0 }) where fm.fileExists(atPath: srcRoot.path) {
            if let files = try? fm.contentsOfDirectory(at: srcRoot, includingPropertiesForKeys: nil) {
                for file in files where file.pathExtension == "yaml" || file.pathExtension == "yml" {
                    let dst = modesDir.appendingPathComponent(file.lastPathComponent)
                    if !fm.fileExists(atPath: dst.path) {
                        try? fm.copyItem(at: file, to: dst)
                    }
                }
            }
            break
        }

        let hooksDir = WingsuitConfig.hooksDirectory
        try? fm.createDirectory(at: hooksDir, withIntermediateDirectories: true)
        let hookSources: [URL?] = [
            Bundle.main.resourceURL?.appendingPathComponent("hooks"),
            URL(fileURLWithPath: fm.currentDirectoryPath).appendingPathComponent("hooks")
        ]
        for srcRoot in hookSources.compactMap({ $0 }) where fm.fileExists(atPath: srcRoot.path) {
            if let files = try? fm.contentsOfDirectory(at: srcRoot, includingPropertiesForKeys: nil) {
                for file in files where file.pathExtension == "sh" {
                    let dst = hooksDir.appendingPathComponent(file.lastPathComponent)
                    if !fm.fileExists(atPath: dst.path) {
                        try? fm.copyItem(at: file, to: dst)
                    }
                }
            }
            break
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

    private func bringOpenWindowsToFront() {
        let wizardOpen = setupWizardController?.isWindowOpen == true
        let settingsOpen = settingsWindowController?.isWindowOpen == true
        if settingsOpen {
            settingsWindowController?.show(tab: nil)
        }
        if wizardOpen {
            setupWizardController?.show(resetToFirstStep: false)
        }
        if !wizardOpen && !settingsOpen {
            openSettings(tab: nil)
        }
    }

    private func openSettings(tab: SettingsTab? = nil) {
        let isCreating = (settingsWindowController == nil)
        if settingsWindowController == nil {
            settingsWindowController = SettingsWindowController(
                settingsStore: settingsStore,
                providerManager: providerManager,
                routineManager: routineManager,
                modeManager: modeManager,
                mcpInstaller: mcpInstaller,
                mcpClientManager: mcpClientManager,
                onFeedbackModeChanged: { [weak self] mode in
                    self?.voiceFeedback.setFeedbackMode(mode, persist: true)
                },
                onSettingsSaved: { [weak self] saved in
                    guard let self else { return }
                    self.hexAudioBridge.setSystemAudioSuppressionEnabled(saved.suppressMicDuringSystemAudio)
                    self.hexAudioBridge.setSTTEngine(saved.sttEngine)
                    self.orchestrator.reloadKernelSettings(saved)
                },
                onTestVoice: { [weak self] text in
                    guard let self else { return "Unavailable" }
                    return await self.voiceFeedback.speakIfEnabled(text, force: true)
                },
                onTestRoutine: { [weak self] routine in
                    guard let self else { return }
                    Task.detached(priority: .userInitiated) { [orchestrator = self.orchestrator] in
                        await orchestrator.executeRoutine(routine, utterance: routine.slashCommand)
                    }
                },
                onLaunchSetupWizard: { [weak self] in
                    self?.openSetupWizard(resetToFirstStep: true)
                },
                onResetConfig: { [weak self] in
                    self?.resetConfigAndRelaunchWizard()
                },
                onToggleLiveDuplex: { [weak self] in
                    self?.eventBus.publish(.toggleLiveDuplexRequested)
                }
            )
        }
        settingsWindowController?.show(tab: tab ?? (isCreating ? .providers : nil))
    }

    private func openSetupWizard(resetToFirstStep: Bool = false) {
        if setupWizardController == nil {
            setupWizardController = SetupWizardWindowController(
                settingsStore: settingsStore,
                providerManager: providerManager,
                eventBus: eventBus,
                onOpenProvidersSettings: { [weak self] in
                    self?.openSettings(tab: .providers)
                },
                onLiveTestTriggered: { [weak self] in
                    guard let self else { return }
                    Task.detached(priority: .userInitiated) { [voiceFeedback = self.voiceFeedback] in
                        await voiceFeedback.speakIfEnabled("Done button highlighted. Wingsuit setup test passed.", force: true)
                    }
                },
                onSettingsSaved: { [weak self] saved in
                    guard let self else { return }
                    self.hexAudioBridge.setSystemAudioSuppressionEnabled(saved.suppressMicDuringSystemAudio)
                    self.hexAudioBridge.setSTTEngine(saved.sttEngine)
                    self.orchestrator.reloadKernelSettings(saved)
                },
                onCompleted: { [weak self] in
                    self?.floatingPillPanel?.orderFrontRegardless()
                }
            )
        }
        setupWizardController?.show(resetToFirstStep: resetToFirstStep)
    }

    private func resetConfigAndRelaunchWizard() {
        SettingsStore.resetAllUserConfig()
        seedDefaultConfigIfNeeded()
        _ = try? modeManager.loadModes()
        providerManager.loadOrSeed()
        routineManager.loadOrSeed()
        openSetupWizard(resetToFirstStep: true)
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
            if event.keyCode == UInt16(kVK_ANSI_D) && flags == [.command, .shift] {
                self.eventBus.publish(.toggleLiveDuplexRequested)
                return nil
            }
            if event.keyCode == UInt16(kVK_ANSI_D) && flags == [.command] {
                self.eventBus.publish(.toggleInputFocusRequested)
                return nil
            }
            if event.keyCode == UInt16(kVK_ANSI_L) && flags == [.command, .shift] {
                self.eventBus.publish(.toggleListeningRequested)
                return nil
            }
            if event.keyCode == UInt16(kVK_ANSI_V) && flags == [.command, .shift] {
                self.eventBus.publish(.cycleFeedbackModeRequested)
                return nil
            }
            if event.keyCode == UInt16(kVK_ANSI_Comma) && flags == [.command] {
                self.openSettings(tab: .mode)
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
