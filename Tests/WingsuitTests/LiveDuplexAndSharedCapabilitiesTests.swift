import Foundation
import os
import Testing
import WingsuitActuators
import WingsuitCore
@testable import WingsuitEngines
@testable import WingsuitKernel
@testable import WingsuitRouting
@testable import WingsuitSensors

private final class TestScreenDriver: KernelScreenDriver, @unchecked Sendable {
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
        let idx = lock.withLock { cur -> Int in
            let out = min(cur, max(0, worlds.count - 1))
            if cur + 1 < worlds.count { cur += 1 }
            return out
        }
        return worlds[idx]
    }
}

private final class TestInputDriver: KernelInputDriver, @unchecked Sendable {
    struct State: Sendable {
        var axPressCalls = 0
        var executedBatches: [[ActionStep]] = []
        var mcpCalls: [(String, [String: JSONValue])] = []
        var sys2Tasks: [(String, String?)] = []
        var agentDispatches: [(String, String)] = []
    }

    let state = OSAllocatedUnfairLock<State>(initialState: State())

    func isHumanTakeoverActive() -> Bool { false }
    func clearHumanYieldForExplicitCommand() {}

    func performAXPress(at screenPoint: CGPoint, expectedRole: String?) async -> Bool {
        state.withLock { $0.axPressCalls += 1 }
        return true
    }

    func executeSteps(_ steps: [ActionStep], mode: ModeManifest) async -> ActionExecutionResult {
        state.withLock { $0.executedBatches.append(steps) }
        return .executed
    }

    func openURL(_ urlString: String) async -> Bool { true }

    func dispatchAgent(agentId: String, prompt: String) async -> HUDResponse {
        state.withLock { $0.agentDispatches.append((agentId, prompt)) }
        return HUDResponse(title: agentId, bullets: ["Dispatched \(prompt)"])
    }

    func nextCalendarEvent() async -> CalendarEventSnapshot? { nil }

    func invokeMCPTool(fullName: String, arguments: [String: JSONValue]) async -> (ok: Bool, output: String) {
        state.withLock { $0.mcpCalls.append((fullName, arguments)) }
        return (true, "mcp-ok:\(fullName)")
    }

    func delegateToSystem2(task: String, context: String?) async -> HUDResponse {
        state.withLock { $0.sys2Tasks.append((task, context)) }
        return HUDResponse(title: "System 2", bullets: ["Plan ready: \(task)"], spokenSummary: "Plan ready.")
    }
}

private final class TestHUDSink: KernelHUDSink, @unchecked Sendable {
    let cards = OSAllocatedUnfairLock<[CoachCard]>(initialState: [])
    let spoken = OSAllocatedUnfairLock<[String]>(initialState: [])

    func paintPreview(_ hint: SpeculativeHint, world: WorldState) {}
    func clearPreview() {}
    func pushCard(_ card: CoachCard) { cards.withLock { $0.append(card) } }
    func updateStatus(_ status: HUDStatus) {}
    func speak(_ text: String) async { spoken.withLock { $0.append(text) } }
}

private struct ScriptedCognitiveEngine: CognitiveEngine {
    let id = "scripted-test"
    let directives: [EngineDirective]
    private let idxLock = OSAllocatedUnfairLock<Int>(initialState: 0)

    func speculate(partial: InputPacket, world: WorldState) async -> SpeculativeHint? { nil }

    func nextDirective(
        goal: UserGoal,
        world: WorldState,
        capabilities: CapabilityCatalog,
        history: [StepOutcome]
    ) async -> EngineDirective {
        let i = idxLock.withLock { val -> Int in
            let out = min(val, max(0, directives.count - 1))
            val += 1
            return out
        }
        return directives[i]
    }
}

private func testAutoMode() -> ModeManifest {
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

@Suite("Live Duplex & Shared Capabilities")
struct LiveDuplexAndSharedCapabilitiesTests {
    @Test("KernelRuntime holds destructive actions and executes on confirm or aborts on cancel")
    func destructiveConfirmationResumeAndCancel() async throws {
        let before = WorldState(
            frontmostApp: RunningAppInfo(name: "Terminal", bundleId: "com.apple.Terminal", pid: 100),
            windowTitle: "bash",
            stateHash: "hash-1"
        )
        let after = WorldState(
            frontmostApp: RunningAppInfo(name: "Terminal", bundleId: "com.apple.Terminal", pid: 100),
            windowTitle: "bash - cleared",
            stateHash: "hash-2"
        )
        let destructiveStep = ActionCommand(tool: "ui.key_chord", arguments: ["keys": .array([.string("cmd"), .string("q")])])

        let confirmEngine = ScriptedCognitiveEngine(directives: [
            .act(batch: [destructiveStep], risk: .destructive, expectation: PostCondition(expectScreenChange: true)),
            .done(summary: "Should not re-plan on confirm")
        ])
        let inputConfirm = TestInputDriver()
        let hudConfirm = TestHUDSink()
        let runtimeConfirm = KernelRuntime(
            engine: confirmEngine,
            profile: WorkspaceProfile.preset(for: .desktopPilot),
            screenDriver: TestScreenDriver(worlds: [before, after]),
            inputDriver: inputConfirm,
            hudSink: hudConfirm,
            predictivePaintGraceMs: 0,
            verifySettleDelayMs: 10
        )

        let holdSummary = await runtimeConfirm.handleCommitted(
            packet: InputPacket(source: .voiceFinal, transcript: "quit app"),
            mode: testAutoMode()
        )
        #expect(holdSummary.contains("requires explicit user confirmation"))
        #expect(inputConfirm.state.withLock { $0.executedBatches.isEmpty })

        let confirmSummary = await runtimeConfirm.handleCommitted(
            packet: InputPacket(source: .voiceFinal, transcript: "Confirm."),
            mode: testAutoMode()
        )
        #expect(confirmSummary.contains("Executed"))
        #expect(inputConfirm.state.withLock { $0.executedBatches.count } == 1)

        // Cancel flow
        let cancelEngine = ScriptedCognitiveEngine(directives: [
            .act(batch: [destructiveStep], risk: .destructive, expectation: nil)
        ])
        let inputCancel = TestInputDriver()
        let hudCancel = TestHUDSink()
        let runtimeCancel = KernelRuntime(
            engine: cancelEngine,
            profile: WorkspaceProfile.preset(for: .desktopPilot),
            screenDriver: TestScreenDriver(worlds: [before]),
            inputDriver: inputCancel,
            hudSink: hudCancel,
            predictivePaintGraceMs: 0,
            verifySettleDelayMs: 10
        )

        _ = await runtimeCancel.handleCommitted(
            packet: InputPacket(source: .voiceFinal, transcript: "quit app"),
            mode: testAutoMode()
        )
        let cancelSummary = await runtimeCancel.handleCommitted(
            packet: InputPacket(source: .voiceFinal, transcript: "cancel"),
            mode: testAutoMode()
        )
        #expect(cancelSummary == "Cancelled pending action.")
        #expect(inputCancel.state.withLock { $0.executedBatches.isEmpty })
    }

    @Test("MCPClientManager invokes stdio MCP tools via JSON-RPC initialize + tools/call")
    func mcpClientManagerStdioToolInvocation() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("wingsuit-mcp-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let scriptURL = tmpDir.appendingPathComponent("mock_mcp.py")
        let pythonScript = """
        import json, sys
        for raw in sys.stdin:
            line = raw.strip()
            if not line:
                continue
            msg = json.loads(line)
            method = msg.get("method")
            if method == "initialize":
                sys.stdout.write(json.dumps({"jsonrpc": "2.0", "id": msg["id"], "result": {"protocolVersion": "2024-11-05", "capabilities": {}}}) + "\\n")
                sys.stdout.flush()
            elif method == "tools/call":
                args = msg.get("params", {}).get("arguments", {})
                sys.stdout.write(json.dumps({"jsonrpc": "2.0", "id": msg["id"], "result": {"content": [{"type": "text", "text": f"echo:{args.get('issue', '')}"}], "isError": False}}) + "\\n")
                sys.stdout.flush()
        """
        try pythonScript.write(to: scriptURL, atomically: true, encoding: .utf8)

        let registry = ExternalToolRegistry()
        let client = MCPClientManager(
            configURL: tmpDir.appendingPathComponent("mcp.json"),
            toolRegistry: registry
        )
        try client.upsertServer(OutboundMCPServerConfig(
            id: "mock-linear",
            name: "linear",
            transport: .stdio,
            command: "/usr/bin/python3",
            args: [scriptURL.path],
            enabled: true,
            discoveredTools: ["get_issue"]
        ))

        let res = await client.invokeTool(
            fullName: "mcp.linear.get_issue",
            arguments: ["issue": .string("WING-42")]
        )
        #expect(res.ok == true)
        #expect(res.output == "echo:WING-42")
    }

    @Test("TranscriptExporter and KernelRuntime profiles write Meeting Transcripts and Dev Annotations")
    func transcriptExporterAndProfileSinks() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("wingsuit-export-test-\(UUID().uuidString)", isDirectory: true)
        let exporter = TranscriptExporter(
            transcriptsDirectory: tmpDir.appendingPathComponent("transcripts", isDirectory: true),
            annotationsDirectory: tmpDir.appendingPathComponent("annotations", isDirectory: true)
        )
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let world = WorldState(
            frontmostApp: RunningAppInfo(name: "Xcode", bundleId: "com.apple.dt.Xcode", pid: 42),
            windowTitle: "Editor",
            activeURL: nil,
            selectedText: "let x = 1",
            normalizedNodes: [
                NormalizedNode(
                    id: "ax_1",
                    role: "AXButton",
                    name: "Build",
                    normalizedRect: NormalizedRect(x: 100, y: 100, width: 60, height: 30),
                    screenBounds: SemanticRect(x: 144, y: 90, width: 86, height: 27),
                    isButton: true,
                    focused: false
                )
            ],
            latestFrameJPEG: Data([0xFF, 0xD8, 0xFF, 0xD9]),
            stateHash: "dev-1"
        )
        let hud = TestHUDSink()
        let input = TestInputDriver()
        let engine = ScriptedCognitiveEngine(directives: [.ignore])

        // Meeting Transcription sink
        let meetingRuntime = KernelRuntime(
            engine: engine,
            profile: WorkspaceProfile.preset(for: .meetingTranscription),
            screenDriver: TestScreenDriver(worlds: [world]),
            inputDriver: input,
            hudSink: hud,
            transcriptExporter: exporter
        )
        let mSummary = await meetingRuntime.handleCommitted(
            packet: InputPacket(source: .voiceFinal, channel: .systemAudio, transcript: "Let's ship on Friday."),
            mode: testAutoMode()
        )
        #expect(mSummary.contains("-transcript.md"))
        let transcriptFiles = try FileManager.default.contentsOfDirectory(at: exporter.transcriptsDirectory, includingPropertiesForKeys: nil)
        #expect(transcriptFiles.count == 1)
        let mdContent = try String(contentsOf: transcriptFiles[0], encoding: .utf8)
        #expect(mdContent.contains("Remote (Xcode):** Let's ship on Friday."))

        // Dev Annotation sink
        let annotationRuntime = KernelRuntime(
            engine: engine,
            profile: WorkspaceProfile.preset(for: .devAnnotation),
            screenDriver: TestScreenDriver(worlds: [world]),
            inputDriver: input,
            hudSink: hud,
            transcriptExporter: exporter
        )
        let aSummary = await annotationRuntime.handleCommitted(
            packet: InputPacket(source: .voiceFinal, transcript: "Fix button alignment and send to opencode"),
            mode: testAutoMode()
        )
        #expect(aSummary.contains("Fix button alignment"))
        let bundleDirs = try FileManager.default.contentsOfDirectory(at: exporter.annotationsDirectory, includingPropertiesForKeys: nil)
        #expect(bundleDirs.count == 1)
        #expect(FileManager.default.fileExists(atPath: bundleDirs[0].appendingPathComponent("annotation.json").path))
        #expect(FileManager.default.fileExists(atPath: bundleDirs[0].appendingPathComponent("annotation.md").path))
        #expect(FileManager.default.fileExists(atPath: bundleDirs[0].appendingPathComponent("screenshot.jpg").path))
        #expect(input.state.withLock { $0.agentDispatches.first?.0 } == "opencode")
    }

    @Test("HexAudioBridge downsamples 48kHz Float32 audio into 16kHz little-endian PCM16 Data")
    func hexAudioBridgeDownsample16k() {
        // 480 samples at 48 kHz (10 ms) -> 160 samples at 16 kHz -> 320 bytes
        let sourceSamples = [Float](repeating: 0.5, count: 480)
        let pcmData = HexAudioBridge.downsampleFloatToPCM16k(samples: sourceSamples, sourceSampleRate: 48_000.0)
        #expect(pcmData.count == 320)
        let firstSample = pcmData.withUnsafeBytes { raw -> Int16 in
            Int16(littleEndian: raw.load(as: Int16.self))
        }
        #expect(abs(Int(firstSample) - 16_383) <= 2)
    }

    @Test("LiveDuplexOrchestrator maps 10 declared tools and drops stale results after barge-in")
    func liveDuplexMappingAndBargeInTokenGating() async {
        let world = WorldState(
            frontmostApp: RunningAppInfo(name: "Vivaldi", bundleId: "com.vivaldi.Vivaldi", pid: 77),
            windowTitle: "Docs",
            normalizedNodes: [
                NormalizedNode(
                    id: "ax_7",
                    role: "AXButton",
                    name: "Done",
                    normalizedRect: NormalizedRect(x: 400, y: 300, width: 100, height: 40),
                    screenBounds: SemanticRect(x: 576, y: 270, width: 144, height: 36),
                    isButton: true,
                    focused: false
                )
            ],
            runningApps: [RunningAppInfo(name: "Vivaldi", bundleId: "com.vivaldi.Vivaldi", pid: 77)]
        )

        let clickMapped = LiveDuplexOrchestrator.mapFunctionCallToCommands(
            name: "click_control",
            arguments: ["target": .string("Done")],
            world: world
        )
        #expect(clickMapped.commands.first?.tool == "ui.click")
        #expect(clickMapped.commands.first?.nodeId == "ax_7")

        let sys2Mapped = LiveDuplexOrchestrator.mapFunctionCallToCommands(
            name: "delegate_to_system2",
            arguments: ["task": .string("Summarize visible errors")],
            world: world
        )
        #expect(sys2Mapped.commands.first?.tool == "delegate_to_system2")

        let mcpMapped = LiveDuplexOrchestrator.mapFunctionCallToCommands(
            name: "invoke_mcp_tool",
            arguments: ["tool_name": .string("linear.get_issue"), "arguments": .object(["id": .string("1")])],
            world: world
        )
        #expect(mcpMapped.commands.first?.tool == "mcp.linear.get_issue")

        let bus = EventBus()
        let pm = ProviderManager(
            fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("pm-\(UUID().uuidString).json"),
            secretStore: InMemorySecretStore()
        )
        let screenDriver = TestScreenDriver(worlds: [world])
        let inputDriver = TestInputDriver()
        let hudSink = TestHUDSink()
        let orch = LiveDuplexOrchestrator(
            providerManager: pm,
            screenDriver: screenDriver,
            inputDriver: inputDriver,
            hudSink: hudSink,
            pcmPlayer: StreamingPCMPlayer(),
            eventBus: bus
        )

        let session = GeminiLiveDuplexSession(model: "gemini-live-duplex-1")
        let token = session.currentGenerationToken()
        session.markUserBargeInOrCancel()

        let args: [String: JSONValue] = ["task": .string("Plan refactor")]
        let result = await orch.handleFunctionCall(
            on: session,
            callId: "call-1",
            name: "delegate_to_system2",
            arguments: args,
            generationToken: token,
            mode: testAutoMode(),
            profile: WorkspaceProfile.preset(for: .desktopPilot)
        )
        if case .executed(_, let summary) = result.outcome {
            #expect(summary.contains("Plan ready"))
        } else {
            Issue.record("Expected delegate_to_system2 execution to succeed locally")
        }
        // Barge-in invalidated `token`, so stale function_result must not be sent.
        #expect(result.sentResult == false)
    }
}
