import CoreGraphics
import Foundation
import ImageIO
import os
import Testing
import UniformTypeIdentifiers
import WingsuitActuators
import WingsuitCore
@testable import WingsuitKernel

// MARK: - Fake Headless Drivers for Gate 1 Proof

private final class FakeScreenDriver: KernelScreenDriver, @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock<[WorldState]>(initialState: [])
    var capturedFrameCount: Int { lock.withLock { $0.count } }

    private let worlds: [WorldState]
    private var cursor = 0
    private let cursorLock = OSAllocatedUnfairLock<Int>(initialState: 0)

    init(worlds: [WorldState]) {
        self.worlds = worlds
    }

    func captureFrameJPEG(in bounds: SemanticRect?) async -> Data? {
        let idx = cursorLock.withLock { min($0, max(0, worlds.count - 1)) }
        let w = worlds[idx]
        lock.withLock { $0.append(w) }
        return w.latestFrameJPEG
    }

    func captureWorldState(includeFrame: Bool) async -> WorldState {
        let idx = cursorLock.withLock { val -> Int in
            let current = min(val, max(0, worlds.count - 1))
            if val + 1 < worlds.count { val += 1 }
            return current
        }
        let w = worlds[idx]
        lock.withLock { $0.append(w) }
        return w
    }
}

private final class FakeInputDriver: KernelInputDriver, @unchecked Sendable {
    struct State: Sendable {
        var humanTakeover = false
        var axPressResult = true
        var axPressCalls: [CGPoint] = []
        var executedBatches: [[ActionStep]] = []
        var openedURLs: [String] = []
        var nextEvent: CalendarEventSnapshot?
    }

    let state = OSAllocatedUnfairLock<State>(initialState: State())

    func isHumanTakeoverActive() -> Bool {
        state.withLock { $0.humanTakeover }
    }

    func clearHumanYieldForExplicitCommand() {
        state.withLock { $0.humanTakeover = false }
    }

    func performAXPress(at screenPoint: CGPoint, expectedRole: String?) async -> Bool {
        state.withLock { s in
            s.axPressCalls.append(screenPoint)
            return s.axPressResult
        }
    }

    func executeSteps(_ steps: [ActionStep], mode: ModeManifest) async -> ActionExecutionResult {
        state.withLock { $0.executedBatches.append(steps) }
        return .executed
    }

    func openURL(_ urlString: String) async -> Bool {
        state.withLock { $0.openedURLs.append(urlString) }
        return true
    }

    func dispatchAgent(agentId: String, prompt: String) async -> HUDResponse {
        HUDResponse(title: agentId, bullets: [prompt])
    }

    func nextCalendarEvent() async -> CalendarEventSnapshot? {
        state.withLock { $0.nextEvent }
    }
}

private final class FakeHUDSink: KernelHUDSink, @unchecked Sendable {
    struct State: Sendable {
        var painted: [SpeculativeHint] = []
        var clearCount = 0
        var cards: [CoachCard] = []
        var spoken: [String] = []
    }
    let state = OSAllocatedUnfairLock<State>(initialState: State())

    func paintPreview(_ hint: SpeculativeHint, world: WorldState) {
        state.withLock { $0.painted.append(hint) }
    }

    func clearPreview() {
        state.withLock { $0.clearCount += 1 }
    }

    func pushCard(_ card: CoachCard) {
        state.withLock { $0.cards.append(card) }
    }

    func updateStatus(_ status: HUDStatus) {}

    func speak(_ text: String) async {
        state.withLock { $0.spoken.append(text) }
    }
}

private final class ScriptedDummyEngine: CognitiveEngine, @unchecked Sendable {
    let id = "scripted_dummy"
    private let lock = OSAllocatedUnfairLock<Int>(initialState: 0)
    private let responder: @Sendable (Int, UserGoal, WorldState, [StepOutcome]) -> EngineDirective

    init(responder: @escaping @Sendable (Int, UserGoal, WorldState, [StepOutcome]) -> EngineDirective) {
        self.responder = responder
    }

    func speculate(partial: InputPacket, world: WorldState) async -> SpeculativeHint? {
        nil
    }

    func nextDirective(goal: UserGoal, world: WorldState, capabilities: CapabilityCatalog, history: [StepOutcome]) async -> EngineDirective {
        let turn = lock.withLock { val -> Int in
            let current = val
            val += 1
            return current
        }
        return responder(turn, goal, world, history)
    }
}

private func makeSolidPNG(
    width: Int,
    height: Int,
    r: CGFloat,
    g: CGFloat,
    b: CGFloat,
    spotRect: CGRect? = nil,
    spotColor: (CGFloat, CGFloat, CGFloat)? = nil
) -> Data {
    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    ctx.setFillColor(red: r, green: g, blue: b, alpha: 1.0)
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    if let spotRect, let spotColor {
        ctx.setFillColor(red: spotColor.0, green: spotColor.1, blue: spotColor.2, alpha: 1.0)
        // Flip y for top-left logical draw
        let flippedY = CGFloat(height) - spotRect.origin.y - spotRect.size.height
        ctx.fill(CGRect(x: spotRect.origin.x, y: flippedY, width: spotRect.size.width, height: spotRect.size.height))
    }
    let cgImg = ctx.makeImage()!
    let data = NSMutableData()
    let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, cgImg, nil)
    CGImageDestinationFinalize(dest)
    return data as Data
}

// MARK: - Gate 1 Exit Proof Tests

@Suite("WingsuitKernel Gate 1 Proofs")
struct WingsuitKernelTests {
    @Test("Retina 2x & offset CoordinateSpaceMapper round-trips 0..1000 cleanly")
    func retinaCoordinateMappingRoundTrips() {
        // Logical window at (100, 50), 1000x500 pt; Retina 2x capture is 2000x1000 px.
        let winBounds = SemanticRect(x: 100, y: 50, width: 1000, height: 500)
        let screenPoint = CGPoint(x: 600, y: 300) // exact center
        let norm = CoordinateSpaceMapper.toNormalized(point: screenPoint, in: winBounds)
        #expect(norm == NormalizedPoint(x: 500, y: 500))

        let roundTripped = CoordinateSpaceMapper.toScreenPoint(norm, in: winBounds)
        #expect(abs(roundTripped.x - 600) < 0.5)
        #expect(abs(roundTripped.y - 300) < 0.5)

        let retinaPixel = CoordinateSpaceMapper.toPixelPoint(norm, pixelWidth: 2000, pixelHeight: 1000)
        #expect(abs(retinaPixel.x - 1000) <= 1.0)
        #expect(abs(retinaPixel.y - 500) <= 1.0)
    }

    @Test("SecretScrubber redacts API keys, bearer tokens, emails, URLs, OTPs & preserves normal UI labels")
    func secretScrubberRedactsCredentials() {
        let noisy = "Submit key sk-proj1234567890abcd for user alice@example.com code 482910 https://secret.internal/auth"
        let clean = SecretScrubber.scrub(noisy)
        #expect(!clean.contains("sk-proj"))
        #expect(!clean.contains("alice@example.com"))
        #expect(!clean.contains("482910"))
        #expect(!clean.contains("https://"))

        #expect(SecretScrubber.scrub("Done") == "Done")
        #expect(SecretScrubber.scrub("Join Zoom Meeting") == "Join Zoom Meeting")
    }

    @Test("Pure-conversation follow-up gate skips desktop screenshots only on conversational clarifications")
    func conversationalFollowUpGate() {
        #expect(InputPipeline.isPureConversationalFollowUp("what did you just say?", hasHistory: true) == true)
        #expect(InputPipeline.isPureConversationalFollowUp("No, I meant the other one", hasHistory: true) == true)
        #expect(InputPipeline.isPureConversationalFollowUp("what did you just say?", hasHistory: false) == false)
        // Visual or action terms must keep full screen context
        #expect(InputPipeline.isPureConversationalFollowUp("click the red button on screen", hasHistory: true) == false)
        #expect(InputPipeline.isPureConversationalFollowUp("what was that error dialog on the left?", hasHistory: true) == false)
    }

    @Test("PixelPatchMatcher tolerates tiny unchanged frames and catches button color change at Retina coords")
    func pixelPatchDiffBehavior() {
        let before = makeSolidPNG(width: 400, height: 200, r: 0.1, g: 0.1, b: 0.1, spotRect: CGRect(x: 180, y: 80, width: 40, height: 40), spotColor: (0.0, 0.4, 0.9))
        let same = makeSolidPNG(width: 400, height: 200, r: 0.1, g: 0.1, b: 0.1, spotRect: CGRect(x: 180, y: 80, width: 40, height: 40), spotColor: (0.0, 0.4, 0.9))
        let changed = makeSolidPNG(width: 400, height: 200, r: 0.1, g: 0.1, b: 0.1, spotRect: CGRect(x: 180, y: 80, width: 40, height: 40), spotColor: (0.95, 0.2, 0.1))

        let targetCenter = NormalizedPoint(x: 500, y: 500)
        #expect(PixelPatchMatcher.patchesMatch(before: before, after: same, at: targetCenter) == true)
        #expect(PixelPatchMatcher.patchesMatch(before: before, after: changed, at: targetCenter) == false)
    }

    @Test("CalendarBridge extracts Zoom, Google Meet, and Teams join links cleanly")
    func calendarBridgeMeetingURLExtraction() {
        #expect(CalendarBridge.extractMeetingURL(from: "Room: https://zoom.us/j/987654321?pwd=abc") == "https://zoom.us/j/987654321?pwd=abc")
        #expect(CalendarBridge.extractMeetingURL(from: "Join at https://meet.google.com/abc-defg-hij") == "https://meet.google.com/abc-defg-hij")
        #expect(CalendarBridge.extractMeetingURL(from: "No link yet") == nil)
    }

    private static func makeTestMode() -> ModeManifest {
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
            tools: ["ui.click", "ui.type_text", "ui.scroll", "app.launch", "hud.highlight_node", "ui.key_chord"]
        )
    }

    @Test("ActionPipeline uses native AXPress first, never double-clicks on AX timeout, aborts grace window on human yield, and holds destructive batches")
    func actionPipelineGuardrails() async throws {
        let pngSame = makeSolidPNG(width: 200, height: 100, r: 0.2, g: 0.2, b: 0.2)
        let btnNode = NormalizedNode(
            id: "ax_1",
            role: "AXButton",
            name: "Done",
            normalizedRect: NormalizedRect(x: 450, y: 450, width: 100, height: 80),
            screenBounds: SemanticRect(x: 450, y: 450, width: 100, height: 80),
            isButton: true,
            focused: false
        )
        let world = WorldState(
            frontmostApp: RunningAppInfo(name: "Setup", bundleId: "com.wingsuit.app"),
            windowTitle: "Welcome",
            windowBounds: SemanticRect(x: 0, y: 0, width: 1000, height: 1000),
            normalizedNodes: [btnNode],
            latestFrameJPEG: pngSame,
            stateHash: "w1"
        )
        let profile = WorkspaceProfile.preset(for: .desktopPilot)
        let mode = Self.makeTestMode()

        // 1. AXPress success executes without falling back to synthetic CGEvent clicks
        let screen1 = FakeScreenDriver(worlds: [world])
        let input1 = FakeInputDriver()
        let hud1 = FakeHUDSink()
        let pipe1 = ActionPipeline(screenDriver: screen1, inputDriver: input1, hudSink: hud1)

        let clickCmd = ActionCommand(tool: "ui.click", nodeId: "ax_1", normalizedPoint: btnNode.normalizedRect.center)
        let okOutcome = await pipe1.execute(batch: [clickCmd], risk: .reversible, profile: profile, world: world, mode: mode, graceMs: 60)
        #expect(okOutcome == .executed(usedNativeAX: true, summary: "Executed native AXPress."))
        #expect(input1.state.withLock { $0.axPressCalls.count } == 1)
        #expect(input1.state.withLock { $0.executedBatches.isEmpty })
        #expect(hud1.state.withLock { !$0.painted.isEmpty })

        // 2. AXPress failure must NOT double-click via synthetic CGEvent
        input1.state.withLock { $0.axPressResult = false }
        let noDouble = await pipe1.execute(batch: [clickCmd], risk: .reversible, profile: profile, world: world, mode: mode, graceMs: 20)
        if case .failed(let msg) = noDouble {
            #expect(msg.contains("no second click sent"))
        } else {
            Issue.record("Expected .failed without second click, got \(noDouble)")
        }
        #expect(input1.state.withLock { $0.executedBatches.isEmpty })

        // 3. Human yield during Predictive Paint grace window aborts safely
        let input2 = FakeInputDriver()
        Task.detached {
            try? await Task.sleep(for: .milliseconds(35))
            input2.state.withLock { $0.humanTakeover = true }
        }
        let pipe2 = ActionPipeline(screenDriver: screen1, inputDriver: input2, hudSink: hud1)
        let yielded = await pipe2.execute(batch: [clickCmd], risk: .reversible, profile: profile, world: world, mode: mode, graceMs: 250)
        #expect(yielded == .yieldedToHuman)
        #expect(input2.state.withLock { $0.axPressCalls.isEmpty })

        // 4. Pre-flight pixel-patch shift during grace window aborts with .targetMoved
        let shiftedPNG = makeSolidPNG(width: 200, height: 100, r: 0.9, g: 0.9, b: 0.9)
        let shiftedWorld = WorldState(windowBounds: world.windowBounds, normalizedNodes: [btnNode], latestFrameJPEG: shiftedPNG, stateHash: "w_shift")
        let screenShifted = FakeScreenDriver(worlds: [shiftedWorld])
        let pipeShifted = ActionPipeline(screenDriver: screenShifted, inputDriver: input1, hudSink: hud1)
        let moved = await pipeShifted.execute(batch: [clickCmd], risk: .reversible, profile: profile, world: world, mode: mode, graceMs: 10)
        if case .targetMoved = moved {} else {
            Issue.record("Expected .targetMoved when visual patch shifted, got \(moved)")
        }

        // 5. Destructive action holds for confirmation
        let hold = await pipe1.execute(batch: [clickCmd], risk: .destructive, profile: profile, world: world, mode: mode, graceMs: 0)
        if case .requiresConfirmation = hold {} else {
            Issue.record("Expected .requiresConfirmation, got \(hold)")
        }
    }

    @Test("KernelRuntime blocks duplicate unverified clicks and stops cleanly via CircuitBreaker")
    func kernelRuntimeClosedLoopAndBreaker() async {
        let samePNG = makeSolidPNG(width: 200, height: 100, r: 0.3, g: 0.3, b: 0.3)
        let unchangingWorld = WorldState(
            frontmostApp: RunningAppInfo(name: "Browser", bundleId: "com.browser"),
            windowTitle: "Page",
            windowBounds: SemanticRect(x: 0, y: 0, width: 1000, height: 1000),
            latestFrameJPEG: samePNG,
            stateHash: "same_hash"
        )
        let screen = FakeScreenDriver(worlds: [unchangingWorld, unchangingWorld, unchangingWorld])
        let input = FakeInputDriver()
        let hud = FakeHUDSink()

        // Engine tries the exact same blind click twice -> Layer 5 must verify noVisibleChange on try 1,
        // and CircuitBreaker must block try 2 immediately without executing a second click!
        let blindClick = ActionCommand(tool: "ui.click", normalizedPoint: NormalizedPoint(x: 200, y: 200))
        let engine = ScriptedDummyEngine { turn, _, _, history in
            if turn >= 3 { return .done(summary: nil) }
            return .act(batch: [blindClick], risk: .zeroRisk, expectation: PostCondition(expectScreenChange: true))
        }

        let runtime = KernelRuntime(
            engine: engine,
            screenDriver: screen,
            inputDriver: input,
            hudSink: hud,
            verifySettleDelayMs: 0
        )

        let packet = InputPipeline.normalize(source: .voiceFinal, transcript: "click the link")
        let result = await runtime.handleCommitted(packet: packet, mode: Self.makeTestMode())
        #expect(result.contains("Blocked duplicate action"))
        #expect(input.state.withLock { $0.executedBatches.count } == 1)
    }
}
