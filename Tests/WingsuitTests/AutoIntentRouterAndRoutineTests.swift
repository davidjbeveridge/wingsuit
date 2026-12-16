import Foundation
import Testing
@testable import WingsuitActuators
@testable import WingsuitArbitration
@testable import WingsuitCore
@testable import WingsuitRouting
@testable import WingsuitSensors

@Suite("AutoIntentRouter, Routines & v2 Core")
struct AutoIntentRouterAndRoutineTests {
    @Test("RoutineManager seeds defaults, matches slash and voice triggers, and renders variables")
    func routineMatchingAndTemplates() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wingsuit-routines-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let manager = RoutineManager(routinesDirectory: tempDir)
        let routines = manager.allRoutines()
        #expect(routines.count >= 3)

        let matchedSlash = try #require(manager.match(utterance: "/review-pr focus on error handling"))
        #expect(matchedSlash.routine.id == "review-pr")
        #expect(matchedSlash.remainder == "focus on error handling")

        let matchedVoice = try #require(manager.match(utterance: "please fix build errors"))
        #expect(matchedVoice.routine.id == "fix-build")

        let rendered = RoutineManager.renderTemplate(
            "Check {{active_url}} in {{frontmost_app}}: {{utterance}}",
            variables: ["active_url": "https://github.com/org/repo/pull/1", "frontmost_app": "Arc", "utterance": "now"]
        )
        #expect(rendered == "Check https://github.com/org/repo/pull/1 in Arc: now")
    }

    @Test("AutoIntentRouter classifies UI Pilot, Agent Dispatch, Routine, and Mode Handoff lanes")
    func autoIntentClassification() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wingsuit-router-\(UUID().uuidString)", isDirectory: true)
        let modesDir = tempDir.appendingPathComponent("modes", isDirectory: true)
        let routinesDir = tempDir.appendingPathComponent("routines", isDirectory: true)
        try FileManager.default.createDirectory(at: modesDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: routinesDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let repoModes = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("modes", isDirectory: true)
        for file in (try? FileManager.default.contentsOfDirectory(at: repoModes, includingPropertiesForKeys: nil)) ?? [] {
            try? FileManager.default.copyItem(at: file, to: modesDir.appendingPathComponent(file.lastPathComponent))
        }

        let bus = EventBus()
        let modeManager = ModeManager(modesDirectory: modesDir, eventBus: bus)
        _ = try modeManager.loadModes()
        let routineManager = RoutineManager(routinesDirectory: routinesDir)
        let providerManager = ProviderManager(
            fileURL: tempDir.appendingPathComponent("providers.json"),
            secretStore: InMemorySecretStore()
        )
        let router = AutoIntentRouter(
            routineManager: routineManager,
            modeManager: modeManager,
            providerManager: providerManager,
            appleIntelligence: AppleIntelligenceClient()
        )

        let laneRoutine = await router.classify(utterance: "/review-pr", activeAppName: "Arc", contextVariables: ["active_url": "https://example.com"])
        if case .routine(let r, _) = laneRoutine {
            #expect(r.id == "review-pr")
        } else {
            Issue.record("Expected .routine lane for /review-pr")
        }

        let laneHandoff = await router.classify(utterance: "coach me on this call", activeAppName: "Zoom", contextVariables: [:])
        #expect(laneHandoff == .modeHandoff(modeId: "hex-coach"))

        let laneAgent = await router.classify(utterance: "ask claude explain the build error", activeAppName: "Terminal", contextVariables: [:])
        #expect(laneAgent == .agentDispatch(agentId: "agent-claude-code", prompt: "explain the build error"))

        let lanePilot = await router.classify(utterance: "click Submit", activeAppName: "Safari", contextVariables: [:])
        #expect(lanePilot == .uiPilot(utterance: "click Submit"))
    }

    @Test("SemanticMap prunes non-interactive nodes and produces compact TSV for System 1")
    func semanticMapPruningAndTSV() {
        var nodes: [SemanticNode] = []
        for i in 1...60 {
            let role = (i % 2 == 0) ? "AXButton" : "AXGroup"
            let bounds = SemanticRect(x: Double(i * 10), y: 100, width: 80, height: 28)
            nodes.append(
                SemanticNode(
                    id: "ax_\(i)",
                    role: role,
                    title: "Item \(i)",
                    focused: i == 40,
                    bounds: bounds,
                    normalizedBounds: bounds
                )
            )
        }
        let map = SemanticMap(
            bundleId: "com.apple.Safari",
            appName: "Safari",
            windowTitle: "Demo",
            windowBounds: SemanticRect(x: 0, y: 0, width: 1200, height: 800),
            nodes: nodes
        )

        let pruned = map.prunedForSystem1(maxNodes: 20)
        #expect(pruned.count == 20)
        #expect(pruned.allSatisfy { $0.role == "AXButton" })
        #expect(pruned.first?.id == "ax_40") // focused node prioritized first

        let tsv = map.compactTSV(maxNodes: 10)
        #expect(tsv.contains("ax_40|btn|\"Item 40\""))
    }

    @Test("SettingsStore saves and reloads Voice & Onboarding settings")
    func settingsStorePersistence() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wingsuit-settings-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let settingsURL = tempDir.appendingPathComponent("settings.json")
        let store = SettingsStore(fileURL: settingsURL)
        #expect(store.current().hasCompletedOnboarding == false)

        store.update { s in
            s.defaultFeedbackMode = .spokenSummary
            s.hasCompletedOnboarding = true
            s.conversationalIdleTimeoutSec = 45
        }

        let reloaded = SettingsStore(fileURL: settingsURL)
        #expect(reloaded.current().defaultFeedbackMode == .spokenSummary)
        #expect(reloaded.current().hasCompletedOnboarding == true)
        #expect(reloaded.current().conversationalIdleTimeoutSec == 45)
    }

    @Test("System1Router deterministic fast-path handles click, type, scroll, open, and highlight")
    func system1DeterministicFastPath() {
        let bus = EventBus()
        let store = RuntimeStateStore()
        let router = System1Router(
            eventBus: bus,
            stateStore: store,
            toolRegistry: ExternalToolRegistry()
        )
        let mode = ModeManifest(
            id: "auto",
            name: "Auto",
            description: "Test",
            icon: "paperplane",
            accentColor: "#06B6D4",
            trigger: TriggerConfig(type: .hybridVadOrDelimiter),
            sensors: SensorsConfig(),
            arbitration: ArbitrationConfig(),
            hud: HUDConfig(visibleInScreenshare: false, pillStyle: "expanded_hybrid", renderTargets: ["floating_pill"]),
            routing: RoutingConfig(),
            tools: ["ui.click", "ui.type_text", "ui.scroll", "app.launch", "hud.highlight_node", "ui.key_chord"]
        )
        let bounds = SemanticRect(x: 300, y: 200, width: 120, height: 36)
        let map = SemanticMap(
            bundleId: "com.apple.Safari",
            appName: "Safari",
            windowTitle: "Browser",
            windowBounds: SemanticRect(x: 0, y: 0, width: 1400, height: 900),
            nodes: [
                SemanticNode(id: "ax_1", role: "AXButton", title: "Submit", bounds: bounds, normalizedBounds: bounds)
            ]
        )

        if case .toolCall(let clickStep, _) = router.deterministicAction(for: "click Submit", semanticMap: map, mode: mode) {
            #expect(clickStep.tool == "ui.click")
            #expect(clickStep.nodeId == "ax_1")
        } else {
            Issue.record("Expected ui.click for 'click Submit'")
        }

        if case .toolCall(let typeStep, _) = router.deterministicAction(for: "type hello world", semanticMap: map, mode: mode) {
            #expect(typeStep.tool == "ui.type_text")
            #expect(typeStep.arguments["text"]?.stringValue == "hello world")
        } else {
            Issue.record("Expected ui.type_text for 'type hello world'")
        }

        if case .toolCall(let scrollStep, _) = router.deterministicAction(for: "scroll down", semanticMap: map, mode: mode) {
            #expect(scrollStep.tool == "ui.scroll")
            #expect((scrollStep.arguments["dy"]?.intValue ?? 0) < 0)
        } else {
            Issue.record("Expected ui.scroll for 'scroll down'")
        }

        if case .toolCall(let launchStep, _) = router.deterministicAction(for: "open Safari", semanticMap: map, mode: mode) {
            #expect(launchStep.tool == "app.launch")
            #expect(launchStep.arguments["app"]?.stringValue == "Safari")
        } else {
            Issue.record("Expected app.launch for 'open Safari'")
        }

        if case .toolCall(let hlStep, _) = router.deterministicAction(for: "highlight Submit", semanticMap: map, mode: mode) {
            #expect(hlStep.tool == "hud.highlight_node")
            #expect(hlStep.nodeId == "ax_1")
        } else {
            Issue.record("Expected hud.highlight_node for 'highlight Submit'")
        }
    }

    @Test("CursorArbitrator clearHumanYieldForExplicitCommand releases human yield immediately")
    func clearHumanYieldExplicitCommand() {
        let bus = EventBus()
        let store = RuntimeStateStore()
        let arbitrator = CursorArbitrator(eventBus: bus, stateStore: store)
        arbitrator.configure(sharedCursor: SharedCursorConfig(enabled: true, yieldOnMouseMove: true, yieldOnMouseClick: true, yieldOnKeyDown: true))

        let yieldOutcome = arbitrator.handleIncomingEvent(kind: .keyDown, userData: 0, timestamp: Date(), asyncPublish: false)
        #expect(yieldOutcome == .yieldToHuman)
        #expect(arbitrator.currentOwner() == .human)

        arbitrator.clearHumanYieldForExplicitCommand()
        #expect(arbitrator.currentOwner() == .idle)
        #expect(arbitrator.isAborted() == false)
    }

    @Test("DesktopContext normalizes app queries and resolves running apps and aliases")
    func desktopContextNormalizationAndResolution() {
        #expect(DesktopContext.normalizeAppQuery("Vivaldi") == "Vivaldi")
        #expect(DesktopContext.normalizeAppQuery("vivaldi.app") == "vivaldi")
        #expect(DesktopContext.normalizeAppQuery("the Vivaldi into focus") == "Vivaldi")
        #expect(DesktopContext.normalizeAppQuery("the browser") == "browser")

        let ctx = DesktopContext(
            frontmostAppName: "iTerm2",
            frontmostBundleId: "com.googlecode.iterm2",
            runningApps: [
                RunningAppInfo(name: "iTerm2", bundleId: "com.googlecode.iterm2", pid: 100),
                RunningAppInfo(name: "Vivaldi", bundleId: "com.vivaldi.Vivaldi", pid: 200),
                RunningAppInfo(name: "Finder", bundleId: "com.apple.finder", pid: 300)
            ]
        )

        #expect(ctx.resolveRunningApp(matching: "Vivaldi")?.name == "Vivaldi")
        #expect(ctx.resolveRunningApp(matching: "vivaldi.app")?.name == "Vivaldi")
        #expect(ctx.resolveRunningApp(matching: "Vivaldi into focus")?.name == "Vivaldi")
        #expect(ctx.resolveRunningApp(matching: "the browser")?.name == "Vivaldi")
        #expect(ctx.resolveRunningApp(matching: "terminal")?.name == "iTerm2")
    }

    @Test("AutoIntentRouter fast-paths app switch/bring/focus phrases to uiPilot")
    func autoIntentFastPathAppControl() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wingsuit-fastpath-\(UUID().uuidString)", isDirectory: true)
        let modesDir = tempDir.appendingPathComponent("modes", isDirectory: true)
        let routinesDir = tempDir.appendingPathComponent("routines", isDirectory: true)
        try FileManager.default.createDirectory(at: modesDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: routinesDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let bus = EventBus()
        let modeManager = ModeManager(modesDirectory: modesDir, eventBus: bus)
        let routineManager = RoutineManager(routinesDirectory: routinesDir)
        let providerManager = ProviderManager(
            fileURL: tempDir.appendingPathComponent("providers.json"),
            secretStore: InMemorySecretStore()
        )
        let router = AutoIntentRouter(
            routineManager: routineManager,
            modeManager: modeManager,
            providerManager: providerManager,
            appleIntelligence: AppleIntelligenceClient()
        )
        let ctx = DesktopContext(
            frontmostAppName: "iTerm2",
            runningApps: [RunningAppInfo(name: "Vivaldi", bundleId: "com.vivaldi.Vivaldi", pid: 200)]
        )

        #expect(await router.classify(utterance: "Bring Vivaldi into focus", activeAppName: "iTerm2", contextVariables: [:], desktopContext: ctx) == .uiPilot(utterance: "Bring Vivaldi into focus"))
        #expect(await router.classify(utterance: "Switch focus to vivaldi.app", activeAppName: "iTerm2", contextVariables: [:], desktopContext: ctx) == .uiPilot(utterance: "Switch focus to vivaldi.app"))
        #expect(await router.classify(utterance: "Switched to Vivaldi", activeAppName: "iTerm2", contextVariables: [:], desktopContext: ctx) == .uiPilot(utterance: "Switched to Vivaldi"))
        #expect(await router.classify(utterance: "Open the browser", activeAppName: "iTerm2", contextVariables: [:], desktopContext: ctx) == .uiPilot(utterance: "Open the browser"))
    }

    @Test("System1Router deterministic app focus/launch with DesktopContext and parseModelDecision normalization")
    func system1AppFocusAndModelNormalization() throws {
        let bus = EventBus()
        let store = RuntimeStateStore()
        let router = System1Router(
            eventBus: bus,
            stateStore: store,
            toolRegistry: ExternalToolRegistry()
        )
        let mode = ModeManifest(
            id: "auto",
            name: "Auto",
            description: "Test",
            icon: "paperplane",
            accentColor: "#06B6D4",
            trigger: TriggerConfig(type: .hybridVadOrDelimiter),
            sensors: SensorsConfig(),
            arbitration: ArbitrationConfig(),
            hud: HUDConfig(visibleInScreenshare: false, pillStyle: "expanded_hybrid", renderTargets: ["floating_pill"]),
            routing: RoutingConfig(),
            tools: ["ui.click", "ui.type_text", "ui.scroll", "app.focus", "app.launch", "hud.highlight_node", "ui.key_chord"]
        )
        let ctx = DesktopContext(
            frontmostAppName: "iTerm2",
            runningApps: [RunningAppInfo(name: "Vivaldi", bundleId: "com.vivaldi.Vivaldi", pid: 200)]
        )
        let bounds = SemanticRect(x: 300, y: 200, width: 120, height: 36)
        let map = SemanticMap(
            bundleId: "com.googlecode.iterm2",
            appName: "iTerm2",
            windowTitle: "Shell",
            windowBounds: SemanticRect(x: 0, y: 0, width: 1400, height: 900),
            nodes: [
                SemanticNode(id: "ax_1", role: "AXButton", title: "Submit", bounds: bounds, normalizedBounds: bounds)
            ]
        )

        for phrase in ["Bring Vivaldi into focus", "Switch focus to vivaldi.app", "Switched to Vivaldi", "Open the browser"] {
            if case .toolCall(let step, _) = router.deterministicAction(for: phrase, semanticMap: map, mode: mode, desktopContext: ctx) {
                #expect(step.tool == "app.focus")
                #expect(step.arguments["app"]?.stringValue == "Vivaldi")
                #expect(step.arguments["bundle_id"]?.stringValue == "com.vivaldi.Vivaldi")
            } else {
                Issue.record("Expected app.focus for '\(phrase)'")
            }
        }

        if case .toolCall(let clickStep, _) = router.deterministicAction(for: "click Submit", semanticMap: map, mode: mode, desktopContext: ctx) {
            #expect(clickStep.tool == "ui.click")
            #expect(clickStep.nodeId == "ax_1")
        } else {
            Issue.record("Expected ui.click for 'click Submit'")
        }

        // Normalize app name wrongly placed in node_id
        let appNodeDecision = router.parseModelDecision(
            #"{"tool":"app.launch","node_id":"vivaldi.app","arguments":{},"confidence":0.95}"#,
            semanticMap: map,
            isSpeculative: false
        )
        if case .toolCall(let step, _) = appNodeDecision {
            #expect(step.tool == "app.launch")
            #expect(step.nodeId == nil)
            #expect(step.arguments["app"]?.stringValue == "vivaldi.app")
        } else {
            Issue.record("Expected normalized app.launch toolCall")
        }

        // Normalize node_id wrongly nested inside arguments
        let nestedNodeDecision = router.parseModelDecision(
            #"{"tool":"ui.click","arguments":{"node_id":"ax_1"},"confidence":0.9}"#,
            semanticMap: map,
            isSpeculative: false
        )
        if case .toolCall(let step, _) = nestedNodeDecision {
            #expect(step.tool == "ui.click")
            #expect(step.nodeId == "ax_1")
            #expect(step.arguments["node_id"] == nil)
        } else {
            Issue.record("Expected normalized ui.click toolCall")
        }

        // Verify CoachCard compact default TTL
        let card = CoachCard(title: "Notice", bullets: ["Done"])
        #expect(card.ttlSeconds == 4.5)
    }

    @Test("HexAudioBridge speaker-bleed cancellation and instant emergency stop detection")
    func speakerBleedAndEmergencyStop() {
        #expect(HexAudioBridge.shouldSuppressForSpeakerBleed(micLevel: 0.14, systemPeak: 0.12, enabled: true) == true)
        #expect(HexAudioBridge.shouldSuppressForSpeakerBleed(micLevel: 0.45, systemPeak: 0.12, enabled: true) == false)
        #expect(HexAudioBridge.shouldSuppressForSpeakerBleed(micLevel: 0.14, systemPeak: 0.01, enabled: true) == false)
        #expect(HexAudioBridge.shouldSuppressForSpeakerBleed(micLevel: 0.14, systemPeak: 0.12, enabled: false) == false)

        #expect(HexAudioBridge.detectEmergencyStop("stop listening") == .abortAndMute)
        #expect(HexAudioBridge.detectEmergencyStop("mute microphone") == .abortAndMute)
        #expect(HexAudioBridge.detectEmergencyStop("mute mic") == .abortAndMute)
        #expect(HexAudioBridge.detectEmergencyStop("Stop stop stop") == .abortAndOverride)
        #expect(HexAudioBridge.detectEmergencyStop("stand down") == .abortAndOverride)
        #expect(HexAudioBridge.detectEmergencyStop("my controls") == .abortAndOverride)
        #expect(HexAudioBridge.detectEmergencyStop("scratch that") == .abortAndOverride)
        #expect(HexAudioBridge.detectEmergencyStop("never mind") == .abortAndOverride)
        #expect(HexAudioBridge.detectEmergencyStop("start command rm -rf just kidding cancel", isRecordingDelimited: true) == .abortAndOverride)
        #expect(HexAudioBridge.detectEmergencyStop("stop now") == .abortAndOverride)
        #expect(HexAudioBridge.detectEmergencyStop("abort") == .abortAndOverride)
        #expect(HexAudioBridge.detectEmergencyStop("open vivaldi") == nil)

        #expect(HexAudioBridge.detectOverrideResume("your controls") == true)
        #expect(HexAudioBridge.detectOverrideResume("wingsuit resume") == true)
        #expect(HexAudioBridge.detectOverrideResume("autopilot on") == true)
        #expect(HexAudioBridge.detectOverrideResume("open browser") == false)
    }

    @Test("HexAudioBridge User Override Mode drops incoming commands until explicit voice resume")
    func userOverrideModeGating() async throws {
        let bus = EventBus()
        let store = RuntimeStateStore()
        let tempTranscript = FileManager.default.temporaryDirectory
            .appendingPathComponent("wingsuit-override-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: tempTranscript) }

        let bridge = HexAudioBridge(
            eventBus: bus,
            stateStore: store,
            transcriptFileURL: tempTranscript
        )

        #expect(bridge.isUserOverrideActive() == false)
        bridge.ingestTranscript("stand down", channel: .mic, isFinal: true)
        #expect(bridge.isUserOverrideActive() == true)

        // While override is active, spoken commands are ignored and never recorded to utterance history
        bridge.ingestTranscript("open Safari", channel: .mic, isFinal: true)
        let beforeResume = store.snapshot(activeModeId: "auto", availableModes: [], semanticMap: nil, registeredTools: [])
        #expect(beforeResume.recentUtterances.isEmpty)

        // Saying resume phrase exits override WITHOUT dispatching the resume phrase itself as a command
        bridge.ingestTranscript("your controls", channel: .mic, isFinal: true)
        #expect(bridge.isUserOverrideActive() == false)
        let afterResume = store.snapshot(activeModeId: "auto", availableModes: [], semanticMap: nil, registeredTools: [])
        #expect(afterResume.recentUtterances.isEmpty)

        // Subsequent command processes normally again
        bridge.ingestTranscript("open Safari", channel: .mic, isFinal: true)
        let afterCommand = store.snapshot(activeModeId: "auto", availableModes: [], semanticMap: nil, registeredTools: [])
        #expect(afterCommand.recentUtterances.map(\.text) == ["open Safari"])
    }

    @Test("DesktopContext default browser priority, phonetic normalization, and fuzzy app matching")
    func desktopContextDefaultBrowserAndPhonetics() {
        let ctx = DesktopContext(
            frontmostAppName: "Vivaldi",
            frontmostBundleId: "com.vivaldi.Vivaldi",
            runningApps: [
                RunningAppInfo(name: "iTerm2", bundleId: "com.googlecode.iterm2", pid: 101),
                RunningAppInfo(name: "Safari", bundleId: "com.apple.Safari", pid: 102),
                RunningAppInfo(name: "Vivaldi", bundleId: "com.vivaldi.Vivaldi", pid: 103)
            ],
            defaultBrowserName: "Vivaldi",
            defaultBrowserBundleId: "com.vivaldi.Vivaldi",
            previousApp: RunningAppInfo(name: "iTerm2", bundleId: "com.googlecode.iterm2", pid: 101)
        )

        #expect(ctx.resolveRunningApp(matching: "the browser")?.name == "Vivaldi")
        #expect(ctx.resolveRunningApp(matching: "eye term")?.name == "iTerm2")
        #expect(ctx.resolveRunningApp(matching: "eye term.app")?.name == "iTerm2")
        #expect(ctx.resolveRunningApp(matching: "vivelle")?.name == "Vivaldi")
    }

    @Test("System1Router handles tab switching, previous app, and conversational lead-in fast-path")
    func tabPreviousAppAndConversationalFastPath() {
        let bus = EventBus()
        let store = RuntimeStateStore()
        let router = System1Router(
            eventBus: bus,
            stateStore: store,
            toolRegistry: ExternalToolRegistry()
        )
        let mode = ModeManifest(
            id: "auto",
            name: "Auto",
            description: "Test",
            icon: "paperplane",
            accentColor: "#06B6D4",
            trigger: TriggerConfig(type: .hybridVadOrDelimiter),
            sensors: SensorsConfig(),
            arbitration: ArbitrationConfig(),
            hud: HUDConfig(visibleInScreenshare: false, pillStyle: "expanded_hybrid", renderTargets: ["floating_pill"]),
            routing: RoutingConfig(),
            tools: ["ui.click", "ui.key_chord", "app.focus", "app.launch", "hud.highlight_node"]
        )
        let ctx = DesktopContext(
            frontmostAppName: "Vivaldi",
            frontmostBundleId: "com.vivaldi.Vivaldi",
            runningApps: [
                RunningAppInfo(name: "iTerm2", bundleId: "com.googlecode.iterm2", pid: 101),
                RunningAppInfo(name: "Vivaldi", bundleId: "com.vivaldi.Vivaldi", pid: 103)
            ],
            defaultBrowserName: "Vivaldi",
            defaultBrowserBundleId: "com.vivaldi.Vivaldi",
            previousApp: RunningAppInfo(name: "iTerm2", bundleId: "com.googlecode.iterm2", pid: 101)
        )
        let tabBounds = SemanticRect(x: 320, y: 40, width: 120, height: 26)
        let winBounds = SemanticRect(x: 0, y: 0, width: 1400, height: 900)
        let mapWithTabs = SemanticMap(
            bundleId: "com.googlecode.iterm2",
            appName: "iTerm2",
            windowTitle: "agy",
            windowBounds: winBounds,
            nodes: [
                SemanticNode(id: "ax_1", role: "AXWindow", title: "agy", bounds: winBounds, normalizedBounds: winBounds),
                SemanticNode(id: "ax_2", role: "AXGroup", title: "YouTube", bounds: winBounds, normalizedBounds: winBounds),
                SemanticNode(id: "ax_3", role: "AXRadioButton", title: "Kin", tabIndex: 3, bounds: tabBounds, normalizedBounds: tabBounds)
            ]
        )

        // Excludes whole-window containers and formats tab#3 cleanly
        let pruned = mapWithTabs.prunedForSystem1()
        #expect(pruned.count == 1)
        #expect(pruned.first?.id == "ax_3")
        #expect(mapWithTabs.compactTSV().contains("ax_3|tab#3|\"Kin\""))

        // Clicking tab 3 directly when AX tab is present
        for tabUtterance in ["Focus tab three", "All right can I term will you focus on tab three please"] {
            if case .toolCall(let step, _) = router.deterministicAction(for: tabUtterance, semanticMap: mapWithTabs, mode: mode, desktopContext: ctx) {
                #expect(step.tool == "ui.click")
                #expect(step.nodeId == "ax_3")
            } else {
                Issue.record("Expected ui.click on tab 3 for '\(tabUtterance)'")
            }
        }

        // Falling back to Cmd+3 when tab nodes are unavailable
        let emptyMap = SemanticMap(bundleId: "com.googlecode.iterm2", appName: "iTerm2", windowTitle: "agy", windowBounds: winBounds, nodes: [])
        if case .toolCall(let chordStep, _) = router.deterministicAction(for: "Focus tab three", semanticMap: emptyMap, mode: mode, desktopContext: ctx) {
            #expect(chordStep.tool == "ui.key_chord")
            #expect(chordStep.arguments["key"]?.stringValue == "3")
        } else {
            Issue.record("Expected ui.key_chord Cmd+3 fallback")
        }

        // Conversational lead-in to default browser
        if case .toolCall(let browserStep, _) = router.deterministicAction(for: "Let's go look at the browser", semanticMap: emptyMap, mode: mode, desktopContext: ctx) {
            #expect(browserStep.tool == "app.focus")
            #expect(browserStep.arguments["app"]?.stringValue == "Vivaldi")
        } else {
            Issue.record("Expected app.focus Vivaldi for conversational lead-in")
        }

        // Switch back to previous application window
        if case .toolCall(let prevStep, _) = router.deterministicAction(for: "Switch back to the last application window", semanticMap: emptyMap, mode: mode, desktopContext: ctx) {
            #expect(prevStep.tool == "app.focus")
            #expect(prevStep.arguments["app"]?.stringValue == "iTerm2")
        } else {
            Issue.record("Expected app.focus iTerm2 for previous app switch")
        }
    }

    @Test("AutoIntentRouter fast-paths conversational UI and never auto-dispatches ambient chatter to coding agents")
    func autoIntentConversationalAndSafeAmbientGate() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wingsuit-ambient-\(UUID().uuidString)", isDirectory: true)
        let modesDir = tempDir.appendingPathComponent("modes", isDirectory: true)
        let routinesDir = tempDir.appendingPathComponent("routines", isDirectory: true)
        try FileManager.default.createDirectory(at: modesDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: routinesDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let bus = EventBus()
        let modeManager = ModeManager(modesDirectory: modesDir, eventBus: bus)
        let routineManager = RoutineManager(routinesDirectory: routinesDir)
        let providerManager = ProviderManager(
            fileURL: tempDir.appendingPathComponent("providers.json"),
            secretStore: InMemorySecretStore()
        )
        let router = AutoIntentRouter(
            routineManager: routineManager,
            modeManager: modeManager,
            providerManager: providerManager,
            appleIntelligence: AppleIntelligenceClient()
        )
        let ctx = DesktopContext(
            frontmostAppName: "iTerm2",
            runningApps: [RunningAppInfo(name: "Vivaldi", bundleId: "com.vivaldi.Vivaldi", pid: 200)],
            defaultBrowserName: "Vivaldi"
        )

        #expect(await router.classify(utterance: "Let's go look at the browser", activeAppName: "iTerm2", contextVariables: [:], desktopContext: ctx) == .uiPilot(utterance: "Let's go look at the browser"))
        #expect(await router.classify(utterance: "Switch back to the last application window", activeAppName: "Vivaldi", contextVariables: [:], desktopContext: ctx) == .uiPilot(utterance: "Switch back to the last application window"))

        let ambientLane = await router.classify(
            utterance: "A massive project that's gonna take tens of millions of dollars",
            activeAppName: "Vivaldi",
            contextVariables: [:],
            desktopContext: ctx
        )
        switch ambientLane {
        case .agentDispatch:
            Issue.record("Unaddressed ambient chatter must never auto-dispatch to a coding agent")
        default:
            break
        }
    }

    @Test("HexAudioBridge shouldCommitUtterance gates on active audio VAD and dangling tokens")
    func vadEndOfSpeechGate() {
        // Still actively speaking in mic stream -> do NOT commit even if transcript text paused 600ms
        #expect(HexAudioBridge.shouldCommitUtterance(partial: "Switch to browser", msSinceLastVoice: 180, msSinceLastTextChange: 600) == false)

        // Dangling incomplete ending -> wait longer (950ms voice silence / 850ms text quiet)
        #expect(HexAudioBridge.shouldCommitUtterance(partial: "Make sure that as you", msSinceLastVoice: 600, msSinceLastTextChange: 600) == false)
        #expect(HexAudioBridge.shouldCommitUtterance(partial: "Switch to", msSinceLastVoice: 600, msSinceLastTextChange: 600) == false)
        #expect(HexAudioBridge.shouldCommitUtterance(partial: "Look at the", msSinceLastVoice: 600, msSinceLastTextChange: 600) == false)
        #expect(HexAudioBridge.shouldCommitUtterance(partial: "Make sure that as you", msSinceLastVoice: 980, msSinceLastTextChange: 900) == true)

        // Concise complete command commits promptly once voice halts >= 520ms
        #expect(HexAudioBridge.shouldCommitUtterance(partial: "Switch to browser", msSinceLastVoice: 540, msSinceLastTextChange: 500) == true)
    }

    @Test("SemanticMap ranks ocr_chrome first and System1Router / AutoIntentRouter resolve browser OCR tabs")
    func ocrChromeTabsAndFastPath() async throws {
        let winBounds = SemanticRect(x: 0, y: 39, width: 1800, height: 1089)
        let bodyRect = SemanticRect(x: 400, y: 400, width: 200, height: 30)
        let tabRect = SemanticRect(x: 240, y: 52, width: 140, height: 24)
        let map = SemanticMap(
            bundleId: "com.vivaldi.Vivaldi",
            appName: "Vivaldi",
            windowTitle: "YouTube",
            windowBounds: winBounds,
            nodes: [
                SemanticNode(id: "ax_1", role: "AXWindow", title: "YouTube", bounds: winBounds, normalizedBounds: winBounds),
                SemanticNode(id: "ocr_1", role: "AXButton", subrole: "ocr_text", title: "Harness warning", bounds: bodyRect, normalizedBounds: bodyRect),
                SemanticNode(id: "ocr_2", role: "AXButton", subrole: "ocr_chrome", title: "Walmart.com | Save Money", bounds: tabRect, normalizedBounds: tabRect)
            ]
        )

        let pruned = map.prunedForSystem1(maxNodes: 10)
        #expect(pruned.first?.id == "ocr_2")
        #expect(map.compactTSV().contains("ocr_2|ui_tab|\"Walmart.com | Save Money\""))

        let bus = EventBus()
        let store = RuntimeStateStore()
        let router = System1Router(eventBus: bus, stateStore: store, toolRegistry: ExternalToolRegistry())
        let mode = ModeManifest(
            id: "auto",
            name: "Auto",
            description: "Test",
            icon: "paperplane",
            accentColor: "#06B6D4",
            trigger: TriggerConfig(type: .hybridVadOrDelimiter),
            sensors: SensorsConfig(),
            arbitration: ArbitrationConfig(),
            hud: HUDConfig(visibleInScreenshare: false, pillStyle: "expanded_hybrid", renderTargets: ["floating_pill"]),
            routing: RoutingConfig(),
            tools: ["ui.click", "app.focus", "hud.highlight_node"]
        )
        let ctx = DesktopContext(
            frontmostAppName: "Vivaldi",
            runningApps: [RunningAppInfo(name: "Vivaldi", bundleId: "com.vivaldi.Vivaldi", pid: 200)],
            defaultBrowserName: "Vivaldi"
        )

        for phrase in ["Let's look at the Walmart tab", "Look at the Walmart", "walmart.com tab switch"] {
            if case .toolCall(let step, _) = router.deterministicAction(for: phrase, semanticMap: map, mode: mode, desktopContext: ctx) {
                #expect(step.tool == "ui.click")
                #expect(step.nodeId == "ocr_2")
                #expect(step.expectedBounds == tabRect)
            } else {
                Issue.record("Expected deterministic ui.click on ocr_2 for '\(phrase)'")
            }
        }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wingsuit-tabfast-\(UUID().uuidString)", isDirectory: true)
        let modesDir = tempDir.appendingPathComponent("modes", isDirectory: true)
        let routinesDir = tempDir.appendingPathComponent("routines", isDirectory: true)
        try FileManager.default.createDirectory(at: modesDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: routinesDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let intentRouter = AutoIntentRouter(
            routineManager: RoutineManager(routinesDirectory: routinesDir),
            modeManager: ModeManager(modesDirectory: modesDir, eventBus: bus),
            providerManager: ProviderManager(fileURL: tempDir.appendingPathComponent("providers.json"), secretStore: InMemorySecretStore()),
            appleIntelligence: AppleIntelligenceClient()
        )
        #expect(await intentRouter.classify(utterance: "Let's look at the Walmart tab", activeAppName: "Vivaldi", contextVariables: [:], desktopContext: ctx) == .uiPilot(utterance: "Let's look at the Walmart tab"))
        #expect(await intentRouter.classify(utterance: "Look at the Walmart", activeAppName: "Vivaldi", contextVariables: [:], desktopContext: ctx) == .uiPilot(utterance: "Look at the Walmart"))
        #expect(await intentRouter.classify(utterance: "walmart.com tab switch", activeAppName: "Vivaldi", contextVariables: [:], desktopContext: ctx) == .uiPilot(utterance: "walmart.com tab switch"))
    }

    @Test("Wake-addressed assistant queries vs UI commands and reserved stop/resume words")
    func wakeQueryAndOverrideExclusion() async throws {
        #expect(AutoIntentRouter.extractWakeQuery(from: "Hey Wingsuit, what is on my screen?") == "what is on my screen?")
        #expect(AutoIntentRouter.extractWakeQuery(from: "Wingsuit: explain this Swift error") == "explain this Swift error")
        #expect(AutoIntentRouter.extractWakeQuery(from: "OK Wingsuit how many tabs are open") == "how many tabs are open")
        #expect(AutoIntentRouter.extractWakeQuery(from: "wingsuit stop") == nil)
        #expect(AutoIntentRouter.extractWakeQuery(from: "wingsuit resume") == nil)
        #expect(AutoIntentRouter.extractWakeQuery(from: "wingsuit online") == nil)
        #expect(AutoIntentRouter.extractWakeQuery(from: "wingsuit command") == nil)

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wingsuit-wake-\(UUID().uuidString)", isDirectory: true)
        let modesDir = tempDir.appendingPathComponent("modes", isDirectory: true)
        let routinesDir = tempDir.appendingPathComponent("routines", isDirectory: true)
        try FileManager.default.createDirectory(at: modesDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: routinesDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let bus = EventBus()
        let intentRouter = AutoIntentRouter(
            routineManager: RoutineManager(routinesDirectory: routinesDir),
            modeManager: ModeManager(modesDirectory: modesDir, eventBus: bus),
            providerManager: ProviderManager(fileURL: tempDir.appendingPathComponent("providers.json"), secretStore: InMemorySecretStore()),
            appleIntelligence: AppleIntelligenceClient()
        )
        let ctx = DesktopContext(frontmostAppName: "Xcode", runningApps: [])

        #expect(await intentRouter.classify(utterance: "Hey Wingsuit, what is on my screen?", activeAppName: "Xcode", contextVariables: [:], desktopContext: ctx) == .hudAnswer(prompt: "what is on my screen?"))
        #expect(await intentRouter.classify(utterance: "Wingsuit, click the Done button", activeAppName: "Wingsuit", contextVariables: [:], desktopContext: ctx) == .uiPilot(utterance: "click the Done button"))
    }

    @Test("System1 deterministic coverage: setup buttons, macOS shortcuts, multi-step find/navigate & hallucination guard")
    func system1ExtendedDeterministicAndHallucinationGuard() {
        let bus = EventBus()
        let store = RuntimeStateStore()
        let router = System1Router(eventBus: bus, stateStore: store, toolRegistry: ExternalToolRegistry())
        let mode = ModeManifest(
            id: "auto",
            name: "Auto",
            description: "Test",
            icon: "paperplane",
            accentColor: "#06B6D4",
            trigger: TriggerConfig(type: .hybridVadOrDelimiter),
            sensors: SensorsConfig(),
            arbitration: ArbitrationConfig(),
            hud: HUDConfig(visibleInScreenshare: false, pillStyle: "expanded_hybrid", renderTargets: ["floating_pill"]),
            routing: RoutingConfig(),
            tools: ["ui.click", "ui.key_chord", "ui.type_text", "app.focus", "hud.highlight_node"]
        )

        let doneRect = SemanticRect(x: 520, y: 580, width: 110, height: 34)
        let runTestRect = SemanticRect(x: 340, y: 580, width: 160, height: 34)
        let setupMap = SemanticMap(
            timestamp: Date(),
            bundleId: "com.wingsuit.app",
            appName: "Wingsuit",
            windowTitle: "Wingsuit Setup",
            windowBounds: SemanticRect(x: 100, y: 100, width: 700, height: 550),
            nodes: [
                SemanticNode(id: "ax_1", role: "AXButton", title: "Done", bounds: doneRect, normalizedBounds: doneRect),
                SemanticNode(id: "ax_2", role: "AXButton", title: "Run Highlight Test", bounds: runTestRect, normalizedBounds: runTestRect)
            ]
        )

        if case .toolCall(let doneClick, _) = router.deterministicAction(for: "Click the done button", semanticMap: setupMap, mode: mode) {
            #expect(doneClick.tool == "ui.click")
            #expect(doneClick.nodeId == "ax_1")
        } else {
            Issue.record("Expected deterministic click on Done button")
        }

        if case .toolCall(let runClick, _) = router.deterministicAction(for: "Run highlight test now", semanticMap: setupMap, mode: mode) {
            #expect(runClick.tool == "ui.click")
            #expect(runClick.nodeId == "ax_2")
        } else {
            Issue.record("Expected deterministic click on Run Highlight Test button")
        }

        if case .toolCall(let closeChord, _) = router.deterministicAction(for: "Close Wingsuit setup", semanticMap: setupMap, mode: mode) {
            #expect(closeChord.tool == "ui.key_chord")
            #expect(closeChord.arguments["key"] == .string("w"))
            #expect(closeChord.arguments["modifiers"] == .array([.string("cmd")]))
        } else {
            Issue.record("Expected cmd+w for Close Wingsuit setup")
        }

        if case .toolCall(let refreshChord, _) = router.deterministicAction(for: "Refresh", semanticMap: setupMap, mode: mode) {
            #expect(refreshChord.tool == "ui.key_chord")
            #expect(refreshChord.arguments["key"] == .string("r"))
        } else {
            Issue.record("Expected cmd+r for Refresh")
        }

        if case .toolCall(let minChord, _) = router.deterministicAction(for: "Minimize window", semanticMap: setupMap, mode: mode) {
            #expect(minChord.tool == "ui.key_chord")
            #expect(minChord.arguments["key"] == .string("m"))
        } else {
            Issue.record("Expected cmd+m for Minimize window")
        }

        if case .toolCall(let zoomChord, _) = router.deterministicAction(for: "Zoom in", semanticMap: setupMap, mode: mode) {
            #expect(zoomChord.tool == "ui.key_chord")
            #expect(zoomChord.arguments["key"] == .string("="))
        } else {
            Issue.record("Expected cmd+= for Zoom in")
        }

        if case .toolSteps(let findSteps, _) = router.deterministicAction(for: "Find Walmart", semanticMap: setupMap, mode: mode) {
            #expect(findSteps.count == 3)
            #expect(findSteps[0].tool == "ui.key_chord")
            #expect(findSteps[0].arguments["key"] == .string("f"))
            #expect(findSteps[1].tool == "ui.type_text")
            #expect(findSteps[1].arguments["text"] == .string("Walmart"))
            #expect(findSteps[2].tool == "ui.key_chord")
            #expect(findSteps[2].arguments["key"] == .string("return"))
        } else {
            Issue.record("Expected 3-step find sequence for 'Find Walmart'")
        }

        if case .toolSteps(let navSteps, _) = router.deterministicAction(for: "Go to github.com", semanticMap: setupMap, mode: mode) {
            #expect(navSteps.count == 3)
            #expect(navSteps[0].arguments["key"] == .string("l"))
            #expect(navSteps[1].arguments["text"] == .string("github.com"))
            #expect(navSteps[2].arguments["key"] == .string("return"))
        } else {
            Issue.record("Expected 3-step URL sequence for 'Go to github.com'")
        }

        // Hallucinated node_id rejection
        let rawHallucination = #"{"tool":"ui.click","node_id":"ax_99","arguments":{},"confidence":0.92}"#
        let parsedMissingMap = router.parseModelDecision(rawHallucination, semanticMap: nil, isSpeculative: false)
        #expect(parsedMissingMap == .escalate(reason: "hallucinated_node_id_ax_99"))
        let parsedMissingNode = router.parseModelDecision(rawHallucination, semanticMap: setupMap, isSpeculative: false)
        #expect(parsedMissingNode == .escalate(reason: "hallucinated_node_id_ax_99"))
    }

    @Test("HexAudioBridge WAV encoding and hex transcribe --json parsing")
    func hexTranscribeWAVAndJSONHelpers() {
        let samples: [Int16] = [0, 1000, -1000, 32767, -32768]
        let wav = HexAudioBridge.encodeWAV16kMono(samples: samples)
        #expect(wav.count == 44 + samples.count * 2)
        #expect(String(data: wav.subdata(in: 0..<4), encoding: .ascii) == "RIFF")
        #expect(String(data: wav.subdata(in: 8..<12), encoding: .ascii) == "WAVE")
        #expect(String(data: wav.subdata(in: 36..<40), encoding: .ascii) == "data")

        let okJSON = Data(#"{"version":6,"status":"transcript","text":"  Click Done  "}"#.utf8)
        #expect(HexAudioBridge.parseHexTranscribeJSON(okJSON) == "Click Done")

        let silentJSON = Data(#"{"version":6,"status":"error","code":"no-speech","message":"no speech"}"#.utf8)
        #expect(HexAudioBridge.parseHexTranscribeJSON(silentJSON) == nil)
    }

    @Test("Configurable Neural TTS settings backward compatibility, novelty filter, WAV wrapper & Keychain reuse")
    func neuralTTSSettingsNoveltyAndKeychain() throws {
        let defaults = WingsuitSettings()
        #expect(defaults.ttsEngine == .appleAVSpeech)

        let legacyJSON = Data(#"{"tts_engine":"kokoro_with_avspeech_fallback","stt_engine":"hex_cli"}"#.utf8)
        let decodedLegacy = try JSONDecoder().decode(WingsuitSettings.self, from: legacyJSON)
        #expect(decodedLegacy.ttsEngine == .kokoroLocal)
        #expect(decodedLegacy.sttEngine == .hexCLI)

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wingsuit-ttssettings-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = SettingsStore(fileURL: tempDir.appendingPathComponent("settings.json"))
        var updated = WingsuitSettings(
            ttsEngine: .openAI,
            ttsVoiceName: "coral",
            ttsModel: "gpt-4o-mini-tts",
            ttsBaseURL: "https://example.local/v1/audio/speech",
            ttsStyleInstructions: "Warm and natural"
        )
        store.save(updated)
        store.load()
        updated = store.current()
        #expect(updated.ttsEngine == .openAI)
        #expect(updated.ttsVoiceName == "coral")
        #expect(updated.ttsModel == "gpt-4o-mini-tts")
        #expect(updated.ttsStyleInstructions == "Warm and natural")

        #expect(VoiceFeedbackController.isNoveltyVoiceIdentifier("com.apple.speech.synthesis.voice.Whisper"))
        #expect(VoiceFeedbackController.isNoveltyVoiceIdentifier("com.apple.eloquence.en-US.Reed"))
        #expect(!VoiceFeedbackController.isNoveltyVoiceIdentifier("com.apple.siri.natural.Nora"))

        let pcm = Data([0x01, 0x00, 0xFF, 0x7F])
        let geminiWav = VoiceFeedbackController.wrapPCM16AsWAV(pcmData: pcm, sampleRate: 24_000)
        #expect(geminiWav.count == 48)
        #expect(String(data: geminiWav.subdata(in: 0..<4), encoding: .ascii) == "RIFF")

        let secrets = InMemorySecretStore()
        let pm = ProviderManager(fileURL: tempDir.appendingPathComponent("providers.json"), secretStore: secrets)
        try pm.setAPIKey("sk-provider-openai", for: "openai-api")
        try pm.setAPIKey("gem-provider-key", for: "google-gemini")
        #expect(pm.resolvedOpenAITTSKey() == "sk-provider-openai")
        #expect(pm.resolvedGeminiTTSKey() == "gem-provider-key")

        try pm.setTTSSecret("sk-dedicated-tts", for: .openAI)
        #expect(pm.hasTTSSecret(for: .openAI))
        #expect(pm.resolvedOpenAITTSKey() == "sk-dedicated-tts")
        try pm.clearTTSSecret(for: .openAI)
        #expect(!pm.hasTTSSecret(for: .openAI))
        #expect(pm.resolvedOpenAITTSKey() == "sk-provider-openai")
    }

    @Test("Deep computer use: quit System Preferences, compound clauses, named/Quick-Search browser tabs, visual OCR & VLM recovery")
    func deepComputerUseAndVisualGrounding() async throws {
        let bus = EventBus()
        let store = RuntimeStateStore()
        let router = System1Router(eventBus: bus, stateStore: store, toolRegistry: ExternalToolRegistry())
        let mode = ModeManifest(
            id: "auto",
            name: "Auto",
            description: "Test",
            icon: "paperplane",
            accentColor: "#06B6D4",
            trigger: TriggerConfig(type: .hybridVadOrDelimiter),
            sensors: SensorsConfig(),
            arbitration: ArbitrationConfig(),
            hud: HUDConfig(visibleInScreenshare: false, pillStyle: "expanded_hybrid", renderTargets: ["floating_pill"]),
            routing: RoutingConfig(),
            tools: ["ui.click", "ui.key_chord", "ui.type_text", "app.focus", "app.launch", "hud.highlight_node"]
        )

        let sysSettingsRect = SemanticRect(x: 300, y: 300, width: 140, height: 32)
        let settingsMap = SemanticMap(
            timestamp: Date(),
            bundleId: "com.apple.systempreferences",
            appName: "System Settings",
            windowTitle: "System Settings",
            windowBounds: SemanticRect(x: 100, y: 100, width: 800, height: 600),
            nodes: [
                SemanticNode(id: "ax_27", role: "AXButton", title: "System Settings", bounds: sysSettingsRect, normalizedBounds: sysSettingsRect)
            ],
            menuItems: [MenuBarItemInfo(title: "Quit System Settings", path: "System Settings > Quit System Settings", shortcut: "⌘Q")]
        )
        #expect(settingsMap.compactTSV().contains("Menus: System Settings > Quit System Settings[⌘Q]"))

        let sysCtx = DesktopContext(
            frontmostAppName: "System Settings",
            frontmostBundleId: "com.apple.systempreferences",
            runningApps: [
                RunningAppInfo(name: "System Settings", bundleId: "com.apple.systempreferences", pid: 500),
                RunningAppInfo(name: "Vivaldi", bundleId: "com.vivaldi.Vivaldi", pid: 501)
            ],
            defaultBrowserName: "Vivaldi",
            defaultBrowserBundleId: "com.vivaldi.Vivaldi"
        )

        for phrase in ["Close the system preferences app.", "I want you to quit system settings"] {
            if case .toolCall(let step, _) = router.deterministicAction(for: phrase, semanticMap: settingsMap, mode: mode, desktopContext: sysCtx) {
                #expect(step.tool == "app.quit")
                #expect(step.arguments["app"] == .string("System Settings"))
            } else {
                Issue.record("Expected deterministic app.quit for '\(phrase)'")
            }
        }

        // Compound clause splitting
        #expect(System1Router.splitCompoundClauses("Go to my browser, find the Gemini tab") == ["Go to my browser", "find the Gemini tab"])
        #expect(System1Router.splitCompoundClauses("In the browser, click on Christmas Gift Ideas") == ["Switch to the browser", "click on Christmas Gift Ideas"])
        #expect(System1Router.splitCompoundClauses("Click Save and Continue") == ["Click Save and Continue"])

        // Off-screen browser tab fallback (Vivaldi F2, Chrome Cmd+Shift+A)
        let vivaldiSparseMap = SemanticMap(
            timestamp: Date(),
            bundleId: "com.vivaldi.Vivaldi",
            appName: "Vivaldi",
            windowTitle: "Work",
            windowBounds: SemanticRect(x: 0, y: 39, width: 1800, height: 1089),
            nodes: []
        )
        let vivaldiCtx = DesktopContext(
            frontmostAppName: "Vivaldi",
            frontmostBundleId: "com.vivaldi.Vivaldi",
            runningApps: [RunningAppInfo(name: "Vivaldi", bundleId: "com.vivaldi.Vivaldi", pid: 501)],
            defaultBrowserName: "Vivaldi"
        )
        if case .toolSteps(let steps, _) = router.deterministicAction(for: "find the Gemini tab", semanticMap: vivaldiSparseMap, mode: mode, desktopContext: vivaldiCtx) {
            #expect(steps.count == 3)
            #expect(steps[0].arguments["key"] == .string("f2"))
            #expect(steps[1].arguments["text"] == .string("gemini"))
            #expect(steps[2].arguments["key"] == .string("return"))
        } else {
            Issue.record("Expected Vivaldi F2 tab search steps when Gemini tab isn't visible")
        }

        let chromeCtx = DesktopContext(
            frontmostAppName: "Google Chrome",
            frontmostBundleId: "com.google.Chrome",
            runningApps: [RunningAppInfo(name: "Google Chrome", bundleId: "com.google.Chrome", pid: 502)]
        )
        if case .toolSteps(let steps, _) = router.deterministicAction(for: "switch to the Gemini tab", semanticMap: nil, mode: mode, desktopContext: chromeCtx) {
            #expect(steps.count == 3)
            #expect(steps[0].arguments["key"] == .string("a"))
            #expect(steps[0].arguments["modifiers"] == .array([.string("cmd"), .string("shift")]))
        } else {
            Issue.record("Expected Chrome Cmd+Shift+A tab search steps")
        }

        // Visual body & tab OCR matching + AutoIntentRouter "Locate ..."
        let geminiTabRect = SemanticRect(x: 100, y: 50, width: 160, height: 28)
        let christmasRect = SemanticRect(x: 60, y: 340, width: 190, height: 26)
        let vivaldiOCRMap = SemanticMap(
            timestamp: Date(),
            bundleId: "com.vivaldi.Vivaldi",
            appName: "Vivaldi",
            windowTitle: "Gemini",
            windowBounds: SemanticRect(x: 0, y: 39, width: 1800, height: 1089),
            nodes: [
                SemanticNode(id: "ocr_5", role: "AXButton", subrole: "ocr_chrome", title: "Google Gemini", bounds: geminiTabRect, normalizedBounds: geminiTabRect),
                SemanticNode(id: "ocr_20", role: "AXButton", subrole: "ocr_text", title: "Christmas Gift Ideas", bounds: christmasRect, normalizedBounds: christmasRect)
            ]
        )

        if case .toolCall(let tabStep, _) = router.deterministicAction(for: "find the Gemini tab", semanticMap: vivaldiOCRMap, mode: mode, desktopContext: vivaldiCtx) {
            #expect(tabStep.tool == "ui.click")
            #expect(tabStep.nodeId == "ocr_5")
        } else {
            Issue.record("Expected OCR tab click on ocr_5")
        }

        if case .toolCall(let bodyStep, _) = router.deterministicAction(for: "Locate conversation Christmas gift ideas", semanticMap: vivaldiOCRMap, mode: mode, desktopContext: vivaldiCtx) {
            #expect(bodyStep.tool == "ui.click")
            #expect(bodyStep.nodeId == "ocr_20")
        } else {
            Issue.record("Expected OCR body click on ocr_20")
        }

        // System capabilities: tiling, volume, media, folder, menu
        if case .toolCall(let tileStep, _) = router.deterministicAction(for: "Tile left", semanticMap: vivaldiOCRMap, mode: mode) {
            #expect(tileStep.tool == "system.window_tile")
            #expect(tileStep.arguments["layout"] == .string("left_half"))
        } else {
            Issue.record("Expected system.window_tile left_half")
        }
        if case .toolCall(let volStep, _) = router.deterministicAction(for: "Volume up", semanticMap: vivaldiOCRMap, mode: mode) {
            #expect(volStep.tool == "system.volume")
            #expect(volStep.arguments["action"] == .string("up"))
        } else {
            Issue.record("Expected system.volume up")
        }
        if case .toolCall(let mediaStep, _) = router.deterministicAction(for: "Next track", semanticMap: vivaldiOCRMap, mode: mode) {
            #expect(mediaStep.tool == "system.media")
            #expect(mediaStep.arguments["action"] == .string("next"))
        } else {
            Issue.record("Expected system.media next")
        }
        if case .toolCall(let dirStep, _) = router.deterministicAction(for: "Open downloads", semanticMap: vivaldiOCRMap, mode: mode) {
            #expect(dirStep.tool == "system.open_path")
            #expect(dirStep.arguments["path"] == .string("~/Downloads"))
        } else {
            Issue.record("Expected system.open_path ~/Downloads")
        }
        if case .toolCall(let menuStep, _) = router.deterministicAction(for: "Menu Duplicate Tab", semanticMap: vivaldiOCRMap, mode: mode) {
            #expect(menuStep.tool == "menu.click")
            #expect(menuStep.arguments["path"] == .string("Duplicate Tab"))
        } else {
            Issue.record("Expected menu.click Duplicate Tab")
        }

        // VLM ax_20 -> ocr_20 remapping, normalized coord click, multi-step VLM JSON, and true hallucination rejection
        let axForOcrJSON = #"{"tool":"ui.click","node_id":"ax_20","arguments":{},"confidence":0.93,"reason":"click Christmas Gift Ideas"}"#
        if case .toolCall(let remapped, _) = router.parseModelDecision(axForOcrJSON, semanticMap: vivaldiOCRMap, isSpeculative: false) {
            #expect(remapped.nodeId == "ocr_20")
            #expect(remapped.expectedBounds == christmasRect)
        } else {
            Issue.record("Expected ax_20 to remap cleanly to ocr_20")
        }

        let coordJSON = #"{"tool":"ui.click","arguments":{"nx":0.25,"ny":0.5},"confidence":0.88,"reason":"click icon"}"#
        if case .toolCall(let coordStep, _) = router.parseModelDecision(coordJSON, semanticMap: vivaldiOCRMap, isSpeculative: false) {
            #expect(coordStep.tool == "ui.click")
            #expect(coordStep.nodeId == nil)
            #expect(coordStep.arguments["nx"] == .number(0.25))
        } else {
            Issue.record("Expected normalized coordinate click")
        }

        let multiStepJSON = #"{"steps":[{"tool":"ui.key_chord","arguments":{"key":"f2","modifiers":[]}},{"tool":"ui.type_text","arguments":{"text":"Gemini"}}],"confidence":0.91}"#
        if case .toolSteps(let modelSteps, _) = router.parseModelDecision(multiStepJSON, semanticMap: vivaldiOCRMap, isSpeculative: false) {
            #expect(modelSteps.count == 2)
        } else {
            Issue.record("Expected multi-step System 1 VLM response")
        }

        let fakeMissingJSON = #"{"tool":"ui.click","node_id":"ax_99","arguments":{},"confidence":0.90,"reason":"click nonexistent widget"}"#
        #expect(router.parseModelDecision(fakeMissingJSON, semanticMap: vivaldiOCRMap, isSpeculative: false) == .escalate(reason: "hallucinated_node_id_ax_99"))

        // AutoIntentRouter keeps "Locate ..." and "In the browser, click ..." on .uiPilot
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wingsuit-deep-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let intentRouter = AutoIntentRouter(
            routineManager: RoutineManager(routinesDirectory: tempDir.appendingPathComponent("routines")),
            modeManager: ModeManager(modesDirectory: tempDir.appendingPathComponent("modes"), eventBus: bus),
            providerManager: ProviderManager(fileURL: tempDir.appendingPathComponent("providers.json"), secretStore: InMemorySecretStore()),
            appleIntelligence: AppleIntelligenceClient()
        )
        #expect(await intentRouter.classify(utterance: "Locate conversation Christmas gift ideas", activeAppName: "Vivaldi", contextVariables: [:], desktopContext: vivaldiCtx) == .uiPilot(utterance: "Locate conversation Christmas gift ideas"))
        #expect(await intentRouter.classify(utterance: "In the browser, click on Christmas Gift Ideas", activeAppName: "Vivaldi", contextVariables: [:], desktopContext: vivaldiCtx) == .uiPilot(utterance: "In the browser, click on Christmas Gift Ideas"))
    }

    @Test("Codex model family discovery (Astra/Terra/Sol/Luna), per-role selection, backward decode & legacy preset migration")
    func codexModelFamilyDiscoveryAndMigration() throws {
        let codexPayload = Data(#"""
        {
          "client_version": "0.178.0",
          "models": [
            {"slug": "gpt-6-luna", "display_name": "GPT-6-Luna", "description": "Fast affordable model", "visibility": "list", "supported_in_api": true, "priority": 9},
            {"slug": "gpt-6.3-astra", "display_name": "GPT-6.3-Astra", "description": "Deep planner", "visibility": "list", "supported_in_api": true, "priority": 1},
            {"slug": "gpt-6.1-terra", "display_name": "GPT-6.1 Terra", "description": "Vision & computer use", "visibility": "list", "supported_in_api": true, "priority": 5},
            {"slug": "gpt-6.2-sol", "display_name": "GPT-6.2-Sol", "description": "Fast balanced coding", "visibility": "list", "supported_in_api": true, "priority": 3},
            {"slug": "gpt-reserve", "display_name": "GPT-Reserve", "description": "Hidden", "visibility": "hide", "supported_in_api": true, "priority": 4},
            {"slug": "caveman-auto", "display_name": "Auto", "description": "Auto", "visibility": "list", "supported_in_api": true, "priority": 14}
          ]
        }
        """#.utf8)

        let parsed = ProviderManager.parseCodexModelsPayload(from: codexPayload)
        #expect(parsed.map(\.id) == ["gpt-6.3-astra", "gpt-6.2-sol", "gpt-6.1-terra", "gpt-6-luna"])
        #expect(parsed.map(\.family) == ["Astra", "Sol", "Terra", "Luna"])
        #expect(parsed[2].roleHint == "Vision & Computer Use")

        // Per-role model resolution
        let profileWithRoles = ProviderProfile(
            id: "openai-oauth",
            name: "ChatGPT",
            kind: .openai,
            baseURL: "https://chatgpt.com/backend-api/codex",
            defaultModel: "gpt-6.3-astra",
            system1Model: "gpt-6.1-terra"
        )
        #expect(profileWithRoles.effectiveModel(for: .system2) == "gpt-6.3-astra")
        #expect(profileWithRoles.effectiveModel(for: .system1) == "gpt-6.1-terra")

        // Backward decode without new keys + legacy migration
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wingsuit-codex-mig-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let legacyProvidersJSON = Data(#"""
        [
          {
            "id": "openai-oauth",
            "name": "OpenAI ChatGPT / Codex",
            "kind": "openai",
            "category": "oauth_sign_in",
            "protocol": "openai_chat",
            "role": "both",
            "base_url": "https://chatgpt.com/backend-api/codex",
            "default_model": "gpt-5.3-codex",
            "available_models": ["gpt-5.3-codex", "gpt-5.2-codex", "gpt-5.1-codex-mini"],
            "auth_method": "oauth2",
            "timeout_ms": 25000,
            "enabled": true
          }
        ]
        """#.utf8)
        let providersURL = tempDir.appendingPathComponent("providers.json")
        try legacyProvidersJSON.write(to: providersURL)

        let pm = ProviderManager(fileURL: providersURL, secretStore: InMemorySecretStore())
        let migrated = try #require(pm.profile(id: "openai-oauth"))
        #expect(!migrated.availableModelCatalog.isEmpty)
        let families = Set(migrated.availableModelCatalog.map(\.family))
        #expect(families.contains("Astra"))
        #expect(families.contains("Terra"))
        #expect(families.contains("Sol"))
        #expect(families.contains("Luna"))
        #expect(migrated.defaultModel != "gpt-5.3-codex")
    }

    @Test("Universal model autodetection (OpenRouter modalities, Google AI Studio, oMLX VLM) & independent Voice role selection")
    func universalModelAutodetectionAndVoiceRole() throws {
        let openRouterPayload = Data(#"""
        {
          "data": [
            {
              "id": "openai/gpt-4o-audio-preview",
              "name": "OpenAI: GPT-4o Audio Preview",
              "description": "Multimodal audio input and spoken audio output",
              "architecture": {
                "input_modalities": ["text", "audio"],
                "output_modalities": ["text", "audio"]
              }
            },
            {
              "id": "qwen/qwen2.5-vl-7b-instruct",
              "name": "Qwen 2.5 VL 7B",
              "description": "Fast visual language model",
              "architecture": {
                "input_modalities": ["text", "image"],
                "output_modalities": ["text"]
              }
            }
          ]
        }
        """#.utf8)

        let openRouterParsed = ProviderManager.parseRichModelsPayload(from: openRouterPayload)
        #expect(openRouterParsed.count == 2)
        let audioModel = try #require(openRouterParsed.first(where: { $0.id == "openai/gpt-4o-audio-preview" }))
        #expect(audioModel.supportsVoice)
        #expect(audioModel.capabilities.contains(.voice))
        let qwenVL = try #require(openRouterParsed.first(where: { $0.id == "qwen/qwen2.5-vl-7b-instruct" }))
        #expect(qwenVL.supportsVision)
        #expect(qwenVL.supportsSystem1)

        let geminiPayload = Data(#"""
        {
          "models": [
            {
              "name": "models/gemini-2.5-flash",
              "displayName": "Gemini 2.5 Flash",
              "description": "Fast multimodal model",
              "supportedGenerationMethods": ["generateContent", "countTokens"]
            },
            {
              "name": "models/gemini-2.5-flash-preview-tts",
              "displayName": "Gemini 2.5 Flash Preview TTS",
              "description": "Native text-to-speech voice model",
              "supportedGenerationMethods": ["generateContent"]
            },
            {
              "name": "models/text-embedding-004",
              "displayName": "Text Embedding 004",
              "supportedGenerationMethods": ["embedContent"]
            }
          ]
        }
        """#.utf8)

        let geminiParsed = ProviderManager.parseRichModelsPayload(from: geminiPayload)
        #expect(geminiParsed.map(\.id) == ["gemini-2.5-flash", "gemini-2.5-flash-preview-tts"])
        #expect(geminiParsed[0].supportsSystem1)
        #expect(geminiParsed[0].supportsVision)
        #expect(geminiParsed[1].supportsVoice)

        let omlxPayload = Data(#"""
        {
          "data": [
            {"id": "mlx-community/Qwen2.5-VL-3B-Instruct-4bit", "model_type": "vlm"}
          ]
        }
        """#.utf8)
        let omlxParsed = ProviderManager.parseRichModelsPayload(from: omlxPayload)
        #expect(omlxParsed.count == 1)
        #expect(omlxParsed[0].supportsVision)
        #expect(omlxParsed[0].supportsSystem1)

        // Independent System 1, System 2, Voice selection & single-active isDefaultVoice exclusivity
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wingsuit-voice-role-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let pm = ProviderManager(
            fileURL: tempDir.appendingPathComponent("providers.json"),
            secretStore: InMemorySecretStore()
        )
        var gemini = try #require(pm.profile(id: "google-gemini"))
        gemini.system1Model = "gemini-2.5-flash"
        gemini.defaultModel = "gemini-2.5-pro"
        gemini.voiceModel = "gemini-2.5-flash-preview-tts"
        gemini.isDefaultVoice = true
        try pm.upsertProfile(gemini)

        #expect(gemini.effectiveModel(for: .system1) == "gemini-2.5-flash")
        #expect(gemini.effectiveModel(for: .system2) == "gemini-2.5-pro")
        #expect(gemini.effectiveModel(for: .voice) == "gemini-2.5-flash-preview-tts")
        #expect(pm.defaultProfile(for: .voice)?.id == "google-gemini")

        // Enabling isDefaultVoice on OpenRouter clears it on Google Gemini
        var openRouter = try #require(pm.profile(id: "openrouter"))
        openRouter.voiceModel = "openai/gpt-4o-audio-preview"
        openRouter.isDefaultVoice = true
        try pm.upsertProfile(openRouter)

        #expect(pm.defaultProfile(for: .voice)?.id == "openrouter")
        #expect(pm.profile(id: "google-gemini")?.isDefaultVoice == false)
    }
}
