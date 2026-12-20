import AppKit
import Foundation
import os
import WingsuitActuators
import WingsuitArbitration
import WingsuitCore
import WingsuitKernel
import WingsuitRouting
import WingsuitSensors

/// Live macOS bridge for `KernelScreenDriver` using `SemanticMapEngine` + `ScreenStream` + `DesktopContext`.
final class LiveKernelScreenDriver: KernelScreenDriver, @unchecked Sendable {
    private let semanticMapEngine: SemanticMapEngine
    private let screenStream: ScreenStream
    private let modeManager: ModeManager
    private let frameRingLock = OSAllocatedUnfairLock<[Data]>(initialState: [])

    init(
        semanticMapEngine: SemanticMapEngine,
        screenStream: ScreenStream,
        modeManager: ModeManager
    ) {
        self.semanticMapEngine = semanticMapEngine
        self.screenStream = screenStream
        self.modeManager = modeManager
    }

    func captureFrameJPEG(in bounds: SemanticRect?) async -> Data? {
        guard ScreenStream.hasScreenCapturePermission() else { return nil }
        let cropRect = bounds.flatMap { ($0.width > 50 && $0.height > 50) ? $0.cgRect : nil }
        guard let jpeg = try? await screenStream.captureJPEGSnapshot(cropRect: cropRect, maxDimension: 1280, quality: 0.70) else {
            return nil
        }
        frameRingLock.withLock { ring in
            ring.append(jpeg)
            if ring.count > 3 {
                ring.removeFirst(ring.count - 3)
            }
        }
        return jpeg
    }

    func captureWorldState(includeFrame: Bool) async -> WorldState {
        let axConfig = modeManager.activeMode()?.sensors.vision?.axTree ?? AXTreeConfig()
        var effectiveMap = semanticMapEngine.latestEffectiveMap()
        if axConfig.enabled {
            let freshAX = await semanticMapEngine.captureFrontmostMap(config: axConfig, throttleBackground: false)
            if let freshAX {
                if let augmented = effectiveMap,
                   augmented.bundleId == freshAX.bundleId,
                   augmented.windowTitle == freshAX.windowTitle {
                    effectiveMap = augmented
                } else {
                    effectiveMap = freshAX
                }
            }
        }

        let desktopContext = await DesktopContext.capture(previousApp: semanticMapEngine.previousExternalAppInfo())
        var frameData: Data?
        if includeFrame {
            frameData = await captureFrameJPEG(in: effectiveMap?.windowBounds)
            if let jpeg = frameData, let map = effectiveMap, semanticMapEngine.shouldRefreshBackgroundOCR(for: map) {
                let cropRect = (map.windowBounds.width > 50 && map.windowBounds.height > 50) ? map.windowBounds : nil
                effectiveMap = await semanticMapEngine.augmentWithOCR(
                    map: map,
                    pngData: jpeg,
                    imageBounds: cropRect,
                    force: false
                )
            } else if let jpeg = frameData, effectiveMap == nil {
                let screenSize = await MainActor.run {
                    NSScreen.screens.first?.frame.size ?? NSSize(width: 1440, height: 900)
                }
                let bounds = SemanticRect(x: 0, y: 0, width: screenSize.width, height: screenSize.height)
                effectiveMap = await semanticMapEngine.buildOCRMapFromScreenshot(
                    pngData: jpeg,
                    appName: desktopContext.frontmostAppName ?? "Screen",
                    bundleId: desktopContext.frontmostBundleId ?? "screen.ocr",
                    imageBounds: bounds
                )
            }
        }

        let ring = frameRingLock.withLock { $0 }
        return WorldStateBuilder.build(
            semanticMap: effectiveMap,
            desktopContext: desktopContext,
            latestFrameJPEG: frameData,
            frameRingBuffer: includeFrame ? ring : []
        )
    }
}

/// Live macOS bridge for `KernelInputDriver` using `CursorArbitrator`, `SemanticMapEngine.performAXPress`, `ActionExecutor`, `CalendarBridge`, and `System2Client`.
final class LiveKernelInputDriver: KernelInputDriver, @unchecked Sendable {
    private let arbitrator: CursorArbitrator
    private let semanticMapEngine: SemanticMapEngine
    private let actionExecutor: ActionExecutor
    private let system2Client: System2Client
    private let mcpClientManager: MCPClientManager
    private let calendarBridge: CalendarBridge

    init(
        arbitrator: CursorArbitrator,
        semanticMapEngine: SemanticMapEngine,
        actionExecutor: ActionExecutor,
        system2Client: System2Client,
        mcpClientManager: MCPClientManager,
        calendarBridge: CalendarBridge = CalendarBridge()
    ) {
        self.arbitrator = arbitrator
        self.semanticMapEngine = semanticMapEngine
        self.actionExecutor = actionExecutor
        self.system2Client = system2Client
        self.mcpClientManager = mcpClientManager
        self.calendarBridge = calendarBridge
    }

    func isHumanTakeoverActive() -> Bool {
        arbitrator.isHumanTakeoverActive()
    }

    func clearHumanYieldForExplicitCommand() {
        arbitrator.clearHumanYieldForExplicitCommand()
    }

    func performAXPress(at screenPoint: CGPoint, expectedRole: String?) async -> Bool {
        await semanticMapEngine.performAXPress(at: screenPoint, expectedRole: expectedRole)
    }

    func executeSteps(_ steps: [ActionStep], mode: ModeManifest) async -> ActionExecutionResult {
        await actionExecutor.execute(steps: steps, mode: mode)
    }

    func openURL(_ urlString: String) async -> Bool {
        guard let url = URL(string: urlString) else { return false }
        return await MainActor.run {
            NSWorkspace.shared.open(url)
        }
    }

    func dispatchAgent(agentId: String, prompt: String) async -> HUDResponse {
        do {
            let response = try await system2Client.dispatchToLocalAgent(agentId: agentId, prompt: prompt)
            let msg = response.message ?? "Dispatched task to \(agentId)."
            let bullets = msg.split(separator: "\n").map(String.init).prefix(4)
            return HUDResponse(
                title: agentId,
                bullets: bullets.isEmpty ? [msg] : Array(bullets),
                spokenSummary: bullets.first ?? msg
            )
        } catch {
            return HUDResponse(
                title: "Agent Dispatch Notice",
                bullets: [error.localizedDescription],
                spokenSummary: "Agent dispatch failed: \(error.localizedDescription)",
                accentHex: "#F59E0B"
            )
        }
    }

    func nextCalendarEvent() async -> CalendarEventSnapshot? {
        await calendarBridge.nextUpcomingEvent()
    }

    func invokeMCPTool(fullName: String, arguments: [String: JSONValue]) async -> (ok: Bool, output: String) {
        await mcpClientManager.invokeTool(fullName: fullName, arguments: arguments)
    }

    func delegateToSystem2(task: String, context: String?) async -> HUDResponse {
        if let card = await system2Client.answerQuery(prompt: task, screenContext: context) {
            return HUDResponse(
                title: card.title,
                bullets: card.bullets,
                spokenSummary: card.bullets.first,
                accentHex: card.accentHex,
                ttlSeconds: card.ttlSeconds
            )
        }
        return HUDResponse(
            title: "System 2",
            bullets: ["No System 2 response returned for '\(task)'."],
            spokenSummary: "System 2 did not return an answer."
        )
    }
}

/// Live HUD bridge publishing Predictive Paint highlights, coaching cards, status updates, and TTS speech.
final class LiveKernelHUDSink: KernelHUDSink, @unchecked Sendable {
    private let eventBus: EventBus
    private let stateStore: RuntimeStateStore
    private let voiceFeedback: VoiceFeedbackController
    private let appleIntelligence: AppleIntelligenceClient

    init(
        eventBus: EventBus,
        stateStore: RuntimeStateStore,
        voiceFeedback: VoiceFeedbackController,
        appleIntelligence: AppleIntelligenceClient
    ) {
        self.eventBus = eventBus
        self.stateStore = stateStore
        self.voiceFeedback = voiceFeedback
        self.appleIntelligence = appleIntelligence
    }

    func paintPreview(_ hint: SpeculativeHint, world: WorldState) {
        eventBus.publish(.predictivePreviewChanged(hint.previewText))
        if let rect = hint.normalizedRect {
            let screenRect = CoordinateSpaceMapper.toScreenRect(rect, in: world.windowBounds)
            eventBus.publish(.overlayPush(OverlayItem(
                kind: .box,
                nodeId: hint.nodeId,
                bounds: screenRect,
                label: hint.previewText,
                colorHex: hint.colorHex,
                ttlSeconds: 1.5
            )))
        }
    }

    func clearPreview() {
        eventBus.publish(.predictivePreviewChanged(nil))
        eventBus.publish(.hudClear)
    }

    func pushCard(_ card: CoachCard) {
        eventBus.publish(.coachCardPush(card))
    }

    func updateStatus(_ status: HUDStatus) {
        stateStore.updateHUDStatus(status)
        eventBus.publish(.hudStatusChanged(status))
    }

    func speak(_ text: String) async {
        let concise = await appleIntelligence.summarizeForSpeech(text)
        await voiceFeedback.speakIfEnabled(concise)
    }
}
