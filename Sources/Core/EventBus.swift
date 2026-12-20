import Foundation
import os

public enum WingsuitEvent: Sendable {
    case modeChanged(ModeManifest)
    case modesReloaded([ModeManifest])
    case hudStatusChanged(HUDStatus)
    case controlOwnerChanged(ControlOwner, reason: String?)
    case hardAbortTriggered(reason: String)
    case audioLevelUpdated(Float)
    case transcriptPartial(text: String, channel: AudioChannel)
    case transcriptCommitted(text: String, kind: UtteranceKind, channel: AudioChannel, context: [String: JSONValue])
    case delimiterStateChanged(DelimiterPhase)
    case semanticMapUpdated(SemanticMap)
    case dirtyRectsDetected(rects: [SemanticRect], displayBounds: SemanticRect)
    case overlayPush(OverlayItem)
    case coachCardPush(CoachCard)
    case hudClear
    case screenshareVisibilityChanged(Bool)
    case togglePillRequested
    case toggleInputFocusRequested
    case inlineTextSubmitted(String)
    case dockPill(PillDockPosition)
    case listeningToggled(Bool)
    case toggleListeningRequested
    case feedbackModeChanged(FeedbackMode)
    case cycleFeedbackModeRequested
    case routineExecuted(String, summary: String)
    case openSettingsRequested(String)
    case liveTestHighlightRequested
    case systemAudioSuppressionChanged(Bool)
    case predictivePreviewChanged(String?)
    case userOverrideChanged(Bool)
    case resumeFromOverrideRequested
    case liveDuplexToggled(Bool)
    case toggleLiveDuplexRequested
    case pushToTalkStateChanged(Bool)
    case voiceActivationModeChanged(VoiceActivationMode)
}

/// Thread-safe multi-subscriber typed event bus connecting sensors, arbitrators, routers, and HUD surfaces.
public final class EventBus: @unchecked Sendable {
    private let continuations = OSAllocatedUnfairLock<[UUID: AsyncStream<WingsuitEvent>.Continuation]>(initialState: [:])

    public init() {}

    public func subscribe(bufferingPolicy: AsyncStream<WingsuitEvent>.Continuation.BufferingPolicy = .bufferingNewest(256)) -> AsyncStream<WingsuitEvent> {
        let id = UUID()
        return AsyncStream(bufferingPolicy: bufferingPolicy) { continuation in
            continuations.withLock { map in
                map[id] = continuation
            }
            continuation.onTermination = { [weak self] _ in
                self?.removeSubscription(id: id)
            }
        }
    }

    public func publish(_ event: WingsuitEvent) {
        let snapshot = continuations.withLock { Array($0.values) }
        for continuation in snapshot {
            continuation.yield(event)
        }
    }

    private func removeSubscription(id: UUID) {
        _ = continuations.withLock { $0.removeValue(forKey: id) }
    }
}
