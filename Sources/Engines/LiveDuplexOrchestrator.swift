import Foundation
import os
import WingsuitActuators
import WingsuitCore
import WingsuitKernel
import WingsuitRouting

/// Opt-in Full-Duplex live session coordinator streaming 16 kHz mic PCM and 1 FPS JPEG screen frames
/// to Google Gemini Live (`gemini-live-duplex-1` / `gemini-live-1`), playing 24 kHz audio replies
/// with `<15ms` barge-in flush and executing declared desktop/agent/MCP tools through the Layer 4/5 Kernel.
public final class LiveDuplexOrchestrator: @unchecked Sendable {
    public static func hybridFrontEndToolDeclarations() -> [[String: Any]] {
        [[
            "function_declarations": [
                [
                    "name": "run_wingsuit_command",
                    "description": "Execute a desktop UI action, app launch/switch, calendar lookup, screen inspection, coding agent task, or routine through Wingsuit's Hybrid Cognitive Stack.",
                    "parameters": [
                        "type": "object",
                        "properties": [
                            "utterance": [
                                "type": "string",
                                "description": "Clear user command or question to execute on the desktop/Hybrid Stack"
                            ]
                        ],
                        "required": ["utterance"]
                    ]
                ]
            ]
        ]]
    }

    public static func clientToolDeclarations() -> [[String: Any]] {
        [[
            "function_declarations": [
            [
                "name": "click_control",
                "description": "Click a UI control by semantic nodeId (ax_N), visible label, or normalized 0..1000 screen coordinates.",
                "parameters": [
                    "type": "object",
                    "properties": [
                        "target": ["type": "string", "description": "Semantic node ID (e.g. ax_4) or exact visible control name"],
                        "x": ["type": "integer", "description": "Normalized horizontal coordinate 0..1000"],
                        "y": ["type": "integer", "description": "Normalized vertical coordinate 0..1000"],
                        "double_click": ["type": "boolean", "description": "Set true to double-click instead of single click"]
                    ]
                ]
            ],
            [
                "name": "type_text",
                "description": "Type text into the currently focused field or a named target control.",
                "parameters": [
                    "type": "object",
                    "properties": [
                        "text": ["type": "string", "description": "Exact text to type"],
                        "target": ["type": "string", "description": "Optional target nodeId or control label"],
                        "submit": ["type": "boolean", "description": "Press Return after typing if true"]
                    ],
                    "required": ["text"]
                ]
            ],
            [
                "name": "press_key_chord",
                "description": "Press a keyboard shortcut chord such as [\"cmd\", \"t\"] or [\"cmd\", \"shift\", \"w\"].",
                "parameters": [
                    "type": "object",
                    "properties": [
                        "keys": [
                            "type": "array",
                            "items": ["type": "string"],
                            "description": "Key names including modifiers (cmd, shift, opt, ctrl) and key"
                        ]
                    ],
                    "required": ["keys"]
                ]
            ],
            [
                "name": "scroll_screen",
                "description": "Scroll the active window up, down, left, or right.",
                "parameters": [
                    "type": "object",
                    "properties": [
                        "direction": ["type": "string", "enum": ["up", "down", "left", "right"]],
                        "amount": ["type": "integer", "description": "Scroll ticks (default 6)"]
                    ],
                    "required": ["direction"]
                ]
            ],
            [
                "name": "focus_or_launch_app",
                "description": "Focus or launch a macOS application by display name (e.g. Vivaldi, iTerm2, Calendar).",
                "parameters": [
                    "type": "object",
                    "properties": [
                        "app": ["type": "string", "description": "Application display name"]
                    ],
                    "required": ["app"]
                ]
            ],
            [
                "name": "open_url",
                "description": "Open an https:// URL or macOS deep link using the default browser or handler.",
                "parameters": [
                    "type": "object",
                    "properties": [
                        "url": ["type": "string", "description": "URL to open"]
                    ],
                    "required": ["url"]
                ]
            ],
            [
                "name": "join_next_calendar_meeting",
                "description": "Look up the next macOS Calendar appointment and open its video meeting link.",
                "parameters": [
                    "type": "object",
                    "properties": [String: Any]()
                ]
            ],
            [
                "name": "invoke_mcp_tool",
                "description": "Execute a configured outbound MCP tool (`mcp.<server>.<tool>`).",
                "parameters": [
                    "type": "object",
                    "properties": [
                        "tool_name": ["type": "string", "description": "Full MCP tool name (e.g. mcp.linear.create_issue)"],
                        "arguments": ["type": "object", "description": "JSON arguments object for the MCP tool"]
                    ],
                    "required": ["tool_name"]
                ]
            ],
            [
                "name": "delegate_to_system2",
                "description": "Escalate a complex multi-step plan, code investigation, or synthesis task to the System 2 reasoning model.",
                "parameters": [
                    "type": "object",
                    "properties": [
                        "task": ["type": "string", "description": "Detailed task description for System 2"],
                        "context": ["type": "string", "description": "Optional screen/app context"]
                    ],
                    "required": ["task"]
                ]
            ],
            [
                "name": "dispatch_coding_agent",
                "description": "Send a coding or repository task asynchronously to OpenCode, Claude Code, Codex, or Hermes.",
                "parameters": [
                    "type": "object",
                    "properties": [
                        "agent": ["type": "string", "description": "opencode | claude | codex | hermes"],
                        "prompt": ["type": "string", "description": "Prompt for the coding agent"]
                    ],
                    "required": ["agent", "prompt"]
                ]
            ]
        ]
    ]]
    }

    /// Maps a live model function call into Layer 4 `ActionCommand`s, safety risk, and verification expectation.
    public static func mapFunctionCallToCommands(
        name: String,
        arguments: [String: JSONValue],
        world: WorldState
    ) -> (commands: [ActionCommand], risk: ActionRisk, expectation: PostCondition?) {
        switch name {
        case "click_control":
            let target = arguments["target"]?.stringValue
            let doubleClick = arguments["double_click"]?.boolValue ?? false
            let toolName = doubleClick ? "ui.double_click" : "ui.click"
            let matchedNode = resolveNode(target: target, in: world)
            var point: NormalizedPoint?
            if let x = intValue(arguments["x"]), let y = intValue(arguments["y"]) {
                point = NormalizedPoint(x: x, y: y)
            } else {
                point = matchedNode?.normalizedRect.center
            }
            let cmd = ActionCommand(
                tool: toolName,
                nodeId: matchedNode?.id ?? (target?.hasPrefix("ax_") == true ? target : nil),
                normalizedPoint: point,
                arguments: arguments
            )
            return ([cmd], .reversible, PostCondition(expectScreenChange: true))

        case "type_text":
            let text = arguments["text"]?.stringValue ?? ""
            let target = arguments["target"]?.stringValue
            let submit = arguments["submit"]?.boolValue ?? false
            var cmds: [ActionCommand] = []
            if let target, let node = resolveNode(target: target, in: world) {
                cmds.append(ActionCommand(tool: "ui.click", nodeId: node.id, normalizedPoint: node.normalizedRect.center))
            }
            cmds.append(ActionCommand(tool: "ui.type_text", arguments: ["text": .string(text)]))
            if submit {
                cmds.append(ActionCommand(tool: "ui.key_chord", arguments: ["keys": .array([.string("return")])]))
            }
            let risk: ActionRisk = looksDestructiveText(text) ? .destructive : .reversible
            return (cmds, risk, PostCondition(expectScreenChange: true))

        case "press_key_chord":
            let rawKeys = arguments["keys"]?.arrayValue?.compactMap(\.stringValue) ?? []
            let lowerSet = Set(rawKeys.map { $0.lowercased() })
            let risk: ActionRisk = (lowerSet.contains("cmd") && lowerSet.contains("q")) ? .destructive : .reversible
            let cmd = ActionCommand(tool: "ui.key_chord", arguments: ["keys": .array(rawKeys.map { .string($0) })])
            return ([cmd], risk, PostCondition(expectScreenChange: true))

        case "scroll_screen":
            let dir = (arguments["direction"]?.stringValue ?? "down").lowercased()
            let amount = max(1, intValue(arguments["amount"]) ?? 6)
            var dx = 0
            var dy = 0
            switch dir {
            case "up": dy = amount
            case "down": dy = -amount
            case "left": dx = amount
            case "right": dx = -amount
            default: dy = -amount
            }
            let cmd = ActionCommand(
                tool: "ui.scroll",
                arguments: ["delta_x": .number(Double(dx)), "delta_y": .number(Double(dy))]
            )
            return ([cmd], .zeroRisk, PostCondition(expectScreenChange: true))

        case "focus_or_launch_app":
            let app = arguments["app"]?.stringValue ?? ""
            let isRunning = world.runningApps.contains { $0.name.localizedCaseInsensitiveContains(app) }
            let tool = isRunning ? "app.focus" : "app.launch"
            let cmd = ActionCommand(tool: tool, arguments: ["app": .string(app)])
            return ([cmd], .reversible, PostCondition(expectedAppName: app, expectScreenChange: true))

        case "open_url":
            let url = arguments["url"]?.stringValue ?? ""
            let cmd = ActionCommand(tool: "system.open_url", arguments: ["url": .string(url)])
            return ([cmd], .reversible, PostCondition(expectScreenChange: true))

        case "join_next_calendar_meeting":
            return ([ActionCommand(tool: "calendar.join_next_meeting")], .reversible, PostCondition(expectScreenChange: true))

        case "invoke_mcp_tool":
            let toolName = arguments["tool_name"]?.stringValue ?? ""
            let mcpArgs = arguments["arguments"]?.objectValue ?? [:]
            let resolvedTool = toolName.hasPrefix("mcp.") ? toolName : "mcp.\(toolName)"
            let cmd = ActionCommand(tool: resolvedTool, arguments: mcpArgs)
            return ([cmd], .reversible, PostCondition(expectScreenChange: false))

        case "delegate_to_system2":
            let task = arguments["task"]?.stringValue ?? ""
            var args: [String: JSONValue] = ["task": .string(task)]
            if let ctx = arguments["context"]?.stringValue {
                args["context"] = .string(ctx)
            }
            return ([ActionCommand(tool: "delegate_to_system2", arguments: args)], .zeroRisk, PostCondition(expectScreenChange: false))

        case "dispatch_coding_agent":
            let agent = arguments["agent"]?.stringValue ?? "opencode"
            let prompt = arguments["prompt"]?.stringValue ?? ""
            let cmd = ActionCommand(
                tool: "agent.dispatch",
                arguments: ["agent": .string(agent), "prompt": .string(prompt)]
            )
            return ([cmd], .reversible, PostCondition(expectScreenChange: false))

        default:
            return ([], .zeroRisk, nil)
        }
    }

    private struct State: @unchecked Sendable {
        var isActive = false
        var session: GeminiLiveDuplexSession?
        var receiveTask: Task<Void, Never>?
        var frameTask: Task<Void, Never>?
        var activeMode: ModeManifest?
        var activeProfile = WorkspaceProfile.preset(for: .desktopPilot)
        var activeProviderProfile: ProviderProfile?
        var activeModelId: String = "gemini-live-duplex-1"
        var sessionStartedAt: Date = Date()
        var lastAudioSentAt: Date = .distantPast
        var lastFrameSentAt: Date = .distantPast
        var isPushToTalkMode: Bool = false
        var isPTTPressed: Bool = false
        var idleSleepTask: Task<Void, Never>?
        var transcriptBuffer = ""
        var systemInstruction = ""
        var includeVideoFrames: Bool = true
        var hybridDelegate: (@Sendable (String) async -> String)?
        var onAutoDisable: (@Sendable () -> Void)?
    }

    private let providerManager: ProviderManager
    private let settingsStore: SettingsStore?
    private let screenDriver: KernelScreenDriver
    private let inputDriver: KernelInputDriver
    private let hudSink: KernelHUDSink
    private let actionPipeline: ActionPipeline
    private let pcmPlayer: StreamingPCMPlayer
    private let eventBus: EventBus
    private let lock = OSAllocatedUnfairLock<State>(initialState: State())

    public init(
        providerManager: ProviderManager,
        settingsStore: SettingsStore? = nil,
        screenDriver: KernelScreenDriver,
        inputDriver: KernelInputDriver,
        hudSink: KernelHUDSink,
        pcmPlayer: StreamingPCMPlayer,
        eventBus: EventBus
    ) {
        self.providerManager = providerManager
        self.settingsStore = settingsStore
        self.screenDriver = screenDriver
        self.inputDriver = inputDriver
        self.hudSink = hudSink
        self.actionPipeline = ActionPipeline(
            screenDriver: screenDriver,
            inputDriver: inputDriver,
            hudSink: hudSink
        )
        self.pcmPlayer = pcmPlayer
        self.eventBus = eventBus
    }

    public func setOnAutoDisable(_ handler: (@Sendable () -> Void)?) {
        lock.withLock { $0.onAutoDisable = handler }
    }

    public func isActive() -> Bool {
        lock.withLock { $0.isActive }
    }

    public func setPushToTalkMode(_ enabled: Bool) {
        let cancelTask = lock.withLock { state -> Task<Void, Never>? in
            state.isPushToTalkMode = enabled
            if !enabled {
                state.isPTTPressed = false
                let t = state.idleSleepTask
                state.idleSleepTask = nil
                return t
            }
            return nil
        }
        cancelTask?.cancel()
    }

    public func setPushToTalkPressed(_ pressed: Bool) {
        let (shouldSendFrame, activeSession, shouldScheduleSleep, idleSec, prevTask) = lock.withLock {
            state -> (Bool, GeminiLiveDuplexSession?, Bool, Int, Task<Void, Never>?) in
            state.isPTTPressed = pressed
            let t = state.idleSleepTask
            if pressed {
                state.idleSleepTask = nil
                return (state.isActive && state.includeVideoFrames, state.session, false, 0, t)
            } else {
                let delay = max(5, settingsStore?.current().liveDuplexIdleSleepSec ?? 45)
                return (false, nil, state.isActive && state.isPushToTalkMode, delay, t)
            }
        }
        prevTask?.cancel()
        if shouldSendFrame, let activeSession {
            Task.detached(priority: .userInitiated) { [weak self] in
                guard let self, let jpeg = await self.screenDriver.captureFrameJPEG(in: nil), !jpeg.isEmpty else { return }
                try? await activeSession.sendScreenFrameJPEG(jpeg)
            }
        }
        if shouldScheduleSleep {
            let sleepTask = Task.detached(priority: .utility) { [weak self] in
                try? await Task.sleep(for: .seconds(idleSec))
                guard let self, !Task.isCancelled else { return }
                let stillIdle = self.lock.withLock { $0.isActive && $0.isPushToTalkMode && !$0.isPTTPressed }
                if stillIdle {
                    WingsuitLog.app.notice("LiveDuplex idle auto-sleep triggered (Push-to-Talk)")
                    self.stop()
                }
            }
            lock.withLock { $0.idleSleepTask = sleepTask }
        }
    }

    @discardableResult
    public func start(
        mode: ModeManifest,
        profile: WorkspaceProfile,
        includeVideoFrames: Bool = true,
        hybridDelegate: (@Sendable (String) async -> String)? = nil
    ) async -> Bool {
        stop()

        let resolved = resolveGeminiCredentialsAndModel()
        if let activeProf = resolved.profile,
           case .exceeded(let reason, _, _, _) = providerManager.usageTracker.checkBudget(for: activeProf) {
            hudSink.pushCard(CoachCard(
                title: "Provider Budget Reached",
                bullets: [reason, "Increase or reset budget in Settings -> Providers & Models."],
                accentHex: "#F59E0B",
                ttlSeconds: 6.0
            ))
            eventBus.publish(.liveDuplexToggled(false))
            let autoDisable = lock.withLock { $0.onAutoDisable }
            autoDisable?()
            return false
        }

        guard let headers = resolved.headers, !headers.isEmpty else {
            hudSink.pushCard(CoachCard(
                title: "Google Gemini Key Needed",
                bullets: [
                    "Live Audio / Duplex requires a Google Gemini API key or OAuth sign-in.",
                    "Open Settings -> Providers & Models -> Google Gemini to configure."
                ],
                accentHex: "#F59E0B",
                ttlSeconds: 6.0
            ))
            eventBus.publish(.liveDuplexToggled(false))
            let autoDisable = lock.withLock { $0.onAutoDisable }
            autoDisable?()
            return false
        }

        let initialWorld = await screenDriver.captureWorldState(includeFrame: false)
        let instruction = includeVideoFrames
            ? buildSystemInstruction(mode: mode, profile: profile, world: initialWorld)
            : buildHybridAudioInstruction(mode: mode, profile: profile, world: initialWorld)
        let tools = includeVideoFrames ? Self.clientToolDeclarations() : Self.hybridFrontEndToolDeclarations()
        let session = GeminiLiveDuplexSession(model: resolved.model, headers: headers)

        lock.withLock { state in
            state.session = session
            state.activeMode = mode
            state.activeProfile = profile
            state.activeProviderProfile = resolved.profile
            state.activeModelId = resolved.model
            state.sessionStartedAt = Date()
            state.systemInstruction = instruction
            state.transcriptBuffer = ""
            state.includeVideoFrames = includeVideoFrames
            state.hybridDelegate = hybridDelegate
            state.isActive = true
        }

        do {
            try await session.connect(
                systemInstruction: instruction,
                voiceName: "Puck",
                tools: tools,
                responseModalities: ["AUDIO", "TEXT"]
            )
        } catch {
            hudSink.pushCard(CoachCard(
                title: includeVideoFrames ? "Live Duplex Connection Failed" : "Live Audio Connection Failed",
                bullets: [error.localizedDescription],
                accentHex: "#EF4444",
                ttlSeconds: 5.5
            ))
            stop()
            return false
        }

        startBackgroundLoops(session: session)
        eventBus.publish(.liveDuplexToggled(true))
        hudSink.updateStatus(.listening)
        hudSink.pushCard(CoachCard(
            title: includeVideoFrames ? "Live Duplex Active" : "Live Audio Front-End Active",
            bullets: [
                includeVideoFrames
                    ? "Streaming 16 kHz mic + 1 FPS screen context."
                    : "Streaming 16 kHz mic into your Hybrid Stack."
            ],
            accentHex: "#06B6D4",
            ttlSeconds: 3.0
        ))
        WingsuitLog.app.notice("LiveDuplexOrchestrator started (video=\(includeVideoFrames, privacy: .public), model=\(resolved.model, privacy: .public))")
        return true
    }

    public func stop() {
        let cleanup = lock.withLock { state -> (GeminiLiveDuplexSession?, Task<Void, Never>?, Task<Void, Never>?, Bool, Task<Void, Never>?) in
            let wasActive = state.isActive
            state.isActive = false
            state.isPTTPressed = false
            state.transcriptBuffer = ""
            let session = state.session
            let recv = state.receiveTask
            let frame = state.frameTask
            let sleepTask = state.idleSleepTask
            state.session = nil
            state.receiveTask = nil
            state.frameTask = nil
            state.idleSleepTask = nil
            return (session, recv, frame, wasActive, sleepTask)
        }
        cleanup.4?.cancel()
        cleanup.1?.cancel()
        cleanup.2?.cancel()
        cleanup.0?.close()
        pcmPlayer.stop()
        if cleanup.3 {
            eventBus.publish(.liveDuplexToggled(false))
            hudSink.updateStatus(.idle)
        }
    }

    public func ingestMicPCM16k(_ data: Data) {
        guard !data.isEmpty else { return }
        let session = lock.withLock { state -> GeminiLiveDuplexSession? in
            guard state.isActive else { return nil }
            if state.isPushToTalkMode && !state.isPTTPressed { return nil }
            state.lastAudioSentAt = Date()
            return state.session
        }
        guard let session else { return }
        Task.detached(priority: .userInitiated) {
            try? await session.sendAudio16k(data)
        }
    }

    public func handleUserBargeIn() {
        pcmPlayer.interruptImmediately()
        let session = lock.withLock { $0.isActive ? $0.session : nil }
        session?.markUserBargeInOrCancel()
    }

    /// Executes a declared client function call through Layer 4/5 and sends its result only if `generationToken` is current.
    @discardableResult
    public func handleFunctionCall(
        on session: GeminiLiveDuplexSession,
        callId: String,
        name: String,
        arguments: [String: JSONValue],
        generationToken: UInt64,
        mode: ModeManifest,
        profile: WorkspaceProfile
    ) async -> (outcome: ActionPipelineOutcome, sentResult: Bool) {
        if name == "run_wingsuit_command", let delegate = lock.withLock({ $0.hybridDelegate }) {
            let utterance = arguments["utterance"]?.stringValue ?? ""
            let summary = await delegate(utterance)
            let sent = (try? await session.sendFunctionResult(
                callId: callId,
                name: name,
                result: ["ok": true, "summary": summary],
                forGeneration: generationToken
            )) ?? false
            return (.executed(usedNativeAX: false, summary: summary), sent)
        }

        let world = await screenDriver.captureWorldState(includeFrame: true)
        let mapped = Self.mapFunctionCallToCommands(name: name, arguments: arguments, world: world)

        guard !mapped.commands.isEmpty else {
            let sent = (try? await session.sendFunctionResult(
                callId: callId,
                name: name,
                result: ["ok": false, "error": "Unknown tool '\(name)'."],
                forGeneration: generationToken
            )) ?? false
            return (.failed(reason: "Unknown tool '\(name)'."), sent)
        }

        let outcome = await actionPipeline.execute(
            batch: mapped.commands,
            risk: mapped.risk,
            profile: profile,
            world: world,
            mode: mode,
            graceMs: 250
        )
        let (verdict, afterWorld) = await ActionVerifier.verify(
            batch: mapped.commands,
            expectation: mapped.expectation,
            outcome: outcome,
            beforeWorld: world,
            screenDriver: screenDriver,
            settleDelayMs: 120
        )

        var resultObj: [String: Any] = [
            "frontmost_app": afterWorld.frontmostApp?.name ?? "",
            "window_title": afterWorld.windowTitle ?? ""
        ]
        switch verdict {
        case .verified(let summary):
            resultObj["ok"] = true
            resultObj["summary"] = summary
        case .requiresConfirmation(let detail):
            resultObj["ok"] = false
            resultObj["needs_confirmation"] = true
            resultObj["summary"] = detail
        case .yieldedToHuman:
            resultObj["ok"] = false
            resultObj["yielded_to_human"] = true
            resultObj["summary"] = "User took physical control."
        case .targetMoved(let detail), .noVisibleChange(let detail), .diverged(let detail):
            resultObj["ok"] = false
            resultObj["summary"] = detail
        case .blocked(let reason), .breakerTripped(let reason):
            resultObj["ok"] = false
            resultObj["summary"] = reason
        }

        let sent = (try? await session.sendFunctionResult(
            callId: callId,
            name: name,
            result: resultObj,
            forGeneration: generationToken
        )) ?? false
        return (outcome, sent)
    }

    // MARK: - Private Loops & Helpers

    private func startBackgroundLoops(session: GeminiLiveDuplexSession) {
        let frameTask = Task.detached(priority: .utility) { [weak self, weak session] in
            var activeSecondAccum: Double = 0
            while let self, let session, !Task.isCancelled, self.isActive() {
                let now = Date()
                let (shouldStream, sendVideo, needsAudioKeepalive, needsVideoFrame, prof, modelId, startedAt) = self.lock.withLock { state in
                    let stream = !state.isPushToTalkMode || state.isPTTPressed
                    let audioGap = now.timeIntervalSince(state.lastAudioSentAt)
                    let frameGap = now.timeIntervalSince(state.lastFrameSentAt)
                    let keepalive = stream && audioGap >= 0.45
                    let frame = stream && state.includeVideoFrames && frameGap >= 0.95
                    if keepalive { state.lastAudioSentAt = now }
                    if frame { state.lastFrameSentAt = now }
                    return (
                        stream,
                        state.includeVideoFrames,
                        keepalive,
                        frame,
                        state.activeProviderProfile,
                        state.activeModelId,
                        state.sessionStartedAt
                    )
                }
                if shouldStream {
                    // Send continuous 100ms silence PCM16 keepalive if mic is silent/suppressed so duplex timeline stays alive
                    if needsAudioKeepalive {
                        try? await session.sendAudio16k(Data(count: 3200))
                    }
                    if sendVideo && needsVideoFrame,
                       let jpeg = await self.screenDriver.captureFrameJPEG(in: nil),
                       !jpeg.isEmpty {
                        try? await session.sendScreenFrameJPEG(jpeg)
                    }
                    activeSecondAccum += 0.4
                    if activeSecondAccum >= 5.0 {
                        let chunk = activeSecondAccum
                        activeSecondAccum = 0
                        if let prof {
                            self.providerManager.usageTracker.recordLiveStreaming(
                                provider: prof,
                                modelId: modelId,
                                seconds: chunk
                            )
                            let elapsed = Date().timeIntervalSince(startedAt)
                            if case .exceeded(let reason, _, _, _) = self.providerManager.usageTracker.checkBudget(
                                for: prof,
                                currentSessionSeconds: elapsed
                            ) {
                                self.hudSink.pushCard(CoachCard(
                                    title: "Live Duplex Budget Reached",
                                    bullets: [reason],
                                    accentHex: "#F59E0B",
                                    ttlSeconds: 5.5
                                ))
                                self.stop()
                                break
                            }
                        }
                    }
                }
                try? await Task.sleep(for: .milliseconds(400))
            }
        }

        let receiveTask = Task.detached(priority: .userInitiated) { [weak self, weak session] in
            while let self, let session, !Task.isCancelled, self.isActive() {
                do {
                    guard let event = try await session.receiveNextEvent() else { continue }
                    await self.process(event: event, on: session)
                } catch {
                    if !Task.isCancelled && self.isActive() {
                        WingsuitLog.app.error("LiveDuplexOrchestrator stream error: \(error.localizedDescription, privacy: .public)")
                        self.hudSink.pushCard(CoachCard(
                            title: "Live Duplex Disconnected",
                            bullets: [error.localizedDescription],
                            accentHex: "#F59E0B",
                            ttlSeconds: 4.5
                        ))
                        self.stop()
                    }
                    break
                }
            }
        }

        lock.withLock { state in
            state.frameTask = frameTask
            state.receiveTask = receiveTask
        }
    }

    private func process(event: GeminiLiveDuplexEvent, on session: GeminiLiveDuplexSession) async {
        switch event {
        case .sessionReady:
            WingsuitLog.app.debug("LiveDuplexOrchestrator received sessionReady")

        case .audioChunk(let pcm24k):
            pcmPlayer.enqueuePCM24k(pcm24k)

        case .transcriptStart:
            lock.withLock { $0.transcriptBuffer = "" }

        case .transcriptDelta(_, let text):
            let updated = lock.withLock { state -> String in
                state.transcriptBuffer += text
                return state.transcriptBuffer
            }
            eventBus.publish(.predictivePreviewChanged(String(updated.suffix(120))))

        case .transcriptStop, .turnComplete:
            let finalText = lock.withLock { state -> String in
                let text = state.transcriptBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
                state.transcriptBuffer = ""
                return text
            }
            eventBus.publish(.predictivePreviewChanged(nil))
            if !finalText.isEmpty {
                hudSink.pushCard(CoachCard(
                    title: "Wingsuit Live",
                    bullets: [finalText],
                    accentHex: "#06B6D4",
                    ttlSeconds: 4.5
                ))
            }

        case .interrupted:
            handleUserBargeIn()

        case .functionCall(let callId, let name, let args):
            let snapshot = lock.withLock { ($0.activeMode, $0.activeProfile) }
            guard let mode = snapshot.0 else { break }
            let token = session.currentGenerationToken()
            Task.detached(priority: .userInitiated) { [weak self, weak session] in
                guard let self, let session else { return }
                _ = await self.handleFunctionCall(
                    on: session,
                    callId: callId,
                    name: name,
                    arguments: args,
                    generationToken: token,
                    mode: mode,
                    profile: snapshot.1
                )
            }

        case .requiresReconnection:
            let (instruction, videoOn) = lock.withLock { ($0.systemInstruction, $0.includeVideoFrames) }
            let tools = videoOn ? Self.clientToolDeclarations() : Self.hybridFrontEndToolDeclarations()
            try? await session.connect(
                systemInstruction: instruction,
                voiceName: "Puck",
                tools: tools,
                responseModalities: ["AUDIO", "TEXT"]
            )

        case .closed(let reason):
            WingsuitLog.app.error("LiveDuplex closed: \(reason, privacy: .public)")
            hudSink.pushCard(CoachCard(
                title: "Live Duplex Closed",
                bullets: [reason],
                accentHex: "#F59E0B",
                ttlSeconds: 5.0
            ))
            stop()
        }
    }

    private func resolveGeminiCredentialsAndModel() -> (headers: [String: String]?, model: String, profile: ProviderProfile?) {
        let assigned = settingsStore?.current().roleAssignments.duplexModel
        let targetProviderId = assigned?.providerId ?? "google-gemini"
        let envKey = ProcessInfo.processInfo.environment["GEMINI_API_KEY"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard let prof = providerManager.profile(id: targetProviderId) ?? providerManager.profile(id: "google-gemini") else {
            if let envKey, !envKey.isEmpty {
                return (["x-goog-api-key": envKey], assigned?.modelId ?? "gemini-live-duplex-1", nil)
            }
            return (nil, assigned?.modelId ?? "gemini-live-duplex-1", nil)
        }

        let configuredModel = assigned?.modelId
            ?? prof.voiceModel
            ?? (prof.defaultModel.lowercased().contains("live") ? prof.defaultModel : "gemini-live-duplex-1")

        var rawHeaders = providerManager.authorizationHeaders(for: prof.id)
        if let bearer = rawHeaders["Authorization"] {
            let token = bearer.replacingOccurrences(of: "Bearer ", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
            if prof.kind == .googleGemini && (prof.authMethod == .apiKey || token.hasPrefix("AIza")) {
                rawHeaders.removeValue(forKey: "Authorization")
                rawHeaders["x-goog-api-key"] = token
            }
        }
        if rawHeaders.isEmpty, prof.kind == .googleGemini, let envKey, !envKey.isEmpty {
            rawHeaders["x-goog-api-key"] = envKey
        }
        return (rawHeaders.isEmpty ? nil : rawHeaders, configuredModel, prof)
    }

    private func buildHybridAudioInstruction(mode: ModeManifest, profile: WorkspaceProfile, world: WorldState) -> String {
        let appName = world.frontmostApp?.name ?? "Unknown"
        return """
        You are the real-time voice front-end for Wingsuit's Hybrid Cognitive Stack on macOS.
        Active Profile: \(profile.name) (\(mode.id)). Frontmost App: \(appName).
        Speak naturally and concisely. For any request that inspects the screen, clicks, types, opens/switches apps, checks calendar, runs a routine, or dispatches a coding agent, call `run_wingsuit_command` immediately with the user's command and report back only what it returns.
        """
    }

    private func buildSystemInstruction(mode: ModeManifest, profile: WorkspaceProfile, world: WorldState) -> String {
        let appName = world.frontmostApp?.name ?? "Unknown"
        let winTitle = world.windowTitle ?? ""
        let controls = world.normalizedNodes.prefix(25).map {
            "\($0.id)|\($0.role)|\($0.name)|(\($0.normalizedRect.x),\($0.normalizedRect.y))"
        }.joined(separator: "\n")
        return """
        You are Wingsuit in Full-Duplex Live Mode on macOS.
        Active Profile: \(profile.name) (\(mode.id)). GUI actuation allowed: \(profile.allowsGUIActuation).
        Frontmost App: \(appName) — \(winTitle)
        Available controls (0..1000 coords):
        \(controls)
        Use concise spoken replies. Call the provided tools immediately for desktop, app, calendar, MCP, or agent actions, and confirm clearly only what the tool returned.
        """
    }

    private static func resolveNode(target: String?, in world: WorldState) -> NormalizedNode? {
        guard let target, !target.isEmpty else { return nil }
        if let exact = world.node(id: target) {
            return exact
        }
        let lower = target.lowercased()
        return world.normalizedNodes.first { $0.name.lowercased() == lower }
            ?? world.normalizedNodes.first { $0.name.lowercased().contains(lower) }
    }

    private static func intValue(_ val: JSONValue?) -> Int? {
        guard let val else { return nil }
        switch val {
        case .number(let d): return Int(d.rounded())
        case .string(let s): return Int(s)
        default: return nil
        }
    }

    private static func looksDestructiveText(_ text: String) -> Bool {
        let lower = text.lowercased()
        return lower.contains("rm -rf") || lower.contains("drop table") || lower.contains("sudo rm")
    }
}
