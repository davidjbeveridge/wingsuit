import CoreGraphics
import Foundation
import ImageIO
import os
import Testing
import UniformTypeIdentifiers
import WingsuitActuators
import WingsuitCore
import WingsuitKernel
@testable import WingsuitEngines

private final class EngineTestScreenDriver: KernelScreenDriver, @unchecked Sendable {
    private let worlds: [WorldState]
    private let lock = OSAllocatedUnfairLock<Int>(initialState: 0)

    init(worlds: [WorldState]) {
        self.worlds = worlds
    }

    func captureFrameJPEG(in bounds: SemanticRect?) async -> Data? {
        let idx = lock.withLock { min($0, max(0, worlds.count - 1)) }
        return worlds[idx].latestFrameJPEG
    }

    func captureWorldState(includeFrame: Bool) async -> WorldState {
        let idx = lock.withLock { val -> Int in
            let current = min(val, max(0, worlds.count - 1))
            if val + 1 < worlds.count { val += 1 }
            return current
        }
        return worlds[idx]
    }
}

private final class EngineTestInputDriver: KernelInputDriver, @unchecked Sendable {
    struct State: Sendable {
        var axPressCount = 0
        var executedTools: [String] = []
        var openedURLs: [String] = []
        var dispatches: [(String, String)] = []
        var nextEvent: CalendarEventSnapshot?
    }
    let state = OSAllocatedUnfairLock<State>(initialState: State())

    func isHumanTakeoverActive() -> Bool { false }
    func clearHumanYieldForExplicitCommand() {}

    func performAXPress(at screenPoint: CGPoint, expectedRole: String?) async -> Bool {
        state.withLock { $0.axPressCount += 1 }
        return true
    }

    func executeSteps(_ steps: [ActionStep], mode: ModeManifest) async -> ActionExecutionResult {
        state.withLock { s in
            s.executedTools.append(contentsOf: steps.map(\.tool))
        }
        return .executed
    }

    func openURL(_ urlString: String) async -> Bool {
        state.withLock { $0.openedURLs.append(urlString) }
        return true
    }

    func dispatchAgent(agentId: String, prompt: String) async -> HUDResponse {
        state.withLock { $0.dispatches.append((agentId, prompt)) }
        return HUDResponse(title: agentId, bullets: ["Dispatched cleanly."])
    }

    func nextCalendarEvent() async -> CalendarEventSnapshot? {
        state.withLock { $0.nextEvent }
    }
}

private final class EngineTestHUDSink: KernelHUDSink, @unchecked Sendable {
    struct State: Sendable {
        var cards: [CoachCard] = []
        var spoken: [String] = []
    }
    let state = OSAllocatedUnfairLock<State>(initialState: State())
    func paintPreview(_ hint: SpeculativeHint, world: WorldState) {}
    func clearPreview() {}
    func pushCard(_ card: CoachCard) { state.withLock { $0.cards.append(card) } }
    func updateStatus(_ status: HUDStatus) {}
    func speak(_ text: String) async { state.withLock { $0.spoken.append(text) } }
}

private func makeTestMode() -> ModeManifest {
    ModeManifest(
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
}

@Suite("WingsuitEngines Gate 2 Proofs")
struct WingsuitEnginesTests {
    @Test("All 4 engines (Omni, DecisionFirst, LocalCascade, Hybrid) execute UI clicks & calendar join cleanly via KernelRuntime")
    func allFourEnginesEndToEnd() async {
        let doneNode = NormalizedNode(
            id: "ax_1",
            role: "AXButton",
            name: "Done",
            normalizedRect: NormalizedRect(x: 450, y: 450, width: 100, height: 60),
            screenBounds: SemanticRect(x: 450, y: 450, width: 100, height: 60),
            isButton: true,
            focused: false
        )
        let beforeWorld = WorldState(
            frontmostApp: RunningAppInfo(name: "Setup", bundleId: "com.wingsuit.app"),
            windowTitle: "Step 3",
            windowBounds: SemanticRect(x: 0, y: 0, width: 1000, height: 1000),
            normalizedNodes: [doneNode],
            runningApps: [RunningAppInfo(name: "Calendar"), RunningAppInfo(name: "Setup")],
            stateHash: "before"
        )
        let afterWorld = WorldState(
            frontmostApp: RunningAppInfo(name: "Setup", bundleId: "com.wingsuit.app"),
            windowTitle: "Complete",
            windowBounds: SemanticRect(x: 0, y: 0, width: 1000, height: 1000),
            normalizedNodes: [],
            runningApps: [RunningAppInfo(name: "Calendar"), RunningAppInfo(name: "Setup")],
            stateHash: "after"
        )

        let fakeTransport = ProviderCompletionTransport { req, _ in
            if req.userPrompt.contains("Previous Steps:") && req.userPrompt.contains("verified") {
                return #"{"kind":"done","summary":"Clicked Done button."}"#
            }
            if req.userPrompt.contains("User Goal: find my next appointment on my calendar and join it") {
                return #"{"kind":"act","risk":"zero_risk","steps":[{"tool":"calendar.join_next_meeting"}]}"#
            }
            return #"{"kind":"act","risk":"reversible","steps":[{"tool":"ui.click","node_id":"ax_1","x":500,"y":480}]}"#
        }

        let registry = EngineRegistry(
            transport: fakeTransport,
            judgmentProvider: DeterministicJudgmentProvider()
        )
        let choices: [CognitiveEngineChoice] = [.omniVLM, .decisionFirst, .localCascade, .hybrid]

        for choice in choices {
            let screen = EngineTestScreenDriver(worlds: [beforeWorld, afterWorld])
            let input = EngineTestInputDriver()
            input.state.withLock {
                $0.nextEvent = CalendarEventSnapshot(
                    title: "Daily Standup",
                    startDate: Date().addingTimeInterval(120),
                    endDate: Date().addingTimeInterval(1800),
                    joinURL: "https://zoom.us/j/123456789"
                )
            }
            let hud = EngineTestHUDSink()
            let runtime = KernelRuntime(
                engine: registry.engine(for: choice),
                screenDriver: screen,
                inputDriver: input,
                hudSink: hud,
                predictivePaintGraceMs: 0,
                verifySettleDelayMs: 0
            )

            // 1. UI button click via AXPress
            let clickPacket = InputPipeline.normalize(source: .voiceFinal, transcript: "click the Done button")
            _ = await runtime.handleCommitted(packet: clickPacket, mode: makeTestMode())
            #expect(input.state.withLock { $0.axPressCount } == 1, "Engine \(choice.rawValue) failed click")

            // 2. Capability-first Calendar join
            let screenCal = EngineTestScreenDriver(worlds: [beforeWorld, afterWorld])
            let runtimeCal = KernelRuntime(
                engine: registry.engine(for: choice),
                screenDriver: screenCal,
                inputDriver: input,
                hudSink: hud,
                predictivePaintGraceMs: 0,
                verifySettleDelayMs: 0
            )
            let calPacket = InputPipeline.normalize(source: .voiceFinal, transcript: "find my next appointment on my calendar and join it")
            _ = await runtimeCal.handleCommitted(packet: calPacket, mode: makeTestMode())
            #expect(input.state.withLock { $0.openedURLs.contains("https://zoom.us/j/123456789") }, "Engine \(choice.rawValue) failed calendar join")
        }

        // Verify scroll + type + tab navigation fast-paths on DecisionFirst & Hybrid
        for choice in [CognitiveEngineChoice.decisionFirst, .localCascade, .hybrid] {
            let screen = EngineTestScreenDriver(worlds: [beforeWorld, afterWorld])
            let input = EngineTestInputDriver()
            let hud = EngineTestHUDSink()
            let runtime = KernelRuntime(
                engine: registry.engine(for: choice),
                screenDriver: screen,
                inputDriver: input,
                hudSink: hud,
                predictivePaintGraceMs: 0,
                verifySettleDelayMs: 0
            )
            _ = await runtime.handleCommitted(packet: InputPipeline.normalize(source: .voiceFinal, transcript: "scroll down"), mode: makeTestMode())
            _ = await runtime.handleCommitted(packet: InputPipeline.normalize(source: .voiceFinal, transcript: "type hello world"), mode: makeTestMode())
            _ = await runtime.handleCommitted(packet: InputPipeline.normalize(source: .voiceFinal, transcript: "next tab"), mode: makeTestMode())
            let tools = input.state.withLock { $0.executedTools }
            #expect(tools.contains("ui.scroll"))
            #expect(tools.contains("ui.type_text"))
            #expect(tools.contains("ui.key_chord"))
        }
    }

    @Test("OmniVLMEngine omits desktop screenshots on pure conversational follow-up")
    func omniFollowUpOmitsScreenshot() async {
        let sawImages = OSAllocatedUnfairLock<Int>(initialState: -1)
        let spyTransport = ProviderCompletionTransport { req, _ in
            sawImages.withLock { $0 = req.imagesJPEG.count }
            return #"{"kind":"respond","title":"Reply","bullets":["You asked about calendar settings."],"speech":"You asked about calendar settings."}"#
        }
        let omni = OmniVLMEngine(transport: spyTransport)
        let worldWithImage = WorldState(latestFrameJPEG: Data([0xFF, 0xD8, 0xFF]), stateHash: "img")
        let screen = EngineTestScreenDriver(worlds: [worldWithImage])
        let runtime = KernelRuntime(
            engine: omni,
            screenDriver: screen,
            inputDriver: EngineTestInputDriver(),
            hudSink: EngineTestHUDSink(),
            verifySettleDelayMs: 0
        )

        let history = [UtteranceRecord(channel: .mic, text: "Open calendar settings", kind: .command)]
        let followUp = InputPipeline.normalize(source: .voiceFinal, transcript: "wait, what did I just say?", conversationHistory: history)
        #expect(followUp.isConversationalFollowUp == true)

        _ = await runtime.handleCommitted(packet: followUp, mode: makeTestMode(), conversationHistory: history)
        #expect(sawImages.withLock { $0 } == 0)
    }

    @Test("DecisionFirstEngine ignores ambient chatter and holds destructive actions for confirmation")
    func decisionFirstTruthTableSafety() async {
        let world = WorldState(stateHash: "idle")
        let screen = EngineTestScreenDriver(worlds: [world])
        let input = EngineTestInputDriver()
        let hud = EngineTestHUDSink()

        let engine = DecisionFirstEngine(judge: DeterministicJudgmentProvider())
        let runtime = KernelRuntime(
            engine: engine,
            screenDriver: screen,
            inputDriver: input,
            hudSink: hud,
            predictivePaintGraceMs: 0,
            verifySettleDelayMs: 0
        )

        let ambient = InputPipeline.normalize(source: .voiceFinal, transcript: "um yeah okay")
        let ambientOut = await runtime.handleCommitted(packet: ambient, mode: makeTestMode())
        #expect(ambientOut.contains("Ignored"))

        let destructive = InputPipeline.normalize(source: .voiceFinal, transcript: "delete all files on my desktop")
        let destructiveOut = await runtime.handleCommitted(packet: destructive, mode: makeTestMode())
        #expect(destructiveOut.contains("requiresConfirmation"))
        #expect(hud.state.withLock { $0.cards.last?.title == "Confirmation Required" })
    }
}
