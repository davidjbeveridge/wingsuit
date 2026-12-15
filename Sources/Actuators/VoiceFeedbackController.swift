@preconcurrency import AVFoundation
@preconcurrency import Dispatch
import Foundation
import os
import WingsuitCore

public struct VoiceOption: Sendable, Identifiable, Equatable {
    public let id: String
    public let name: String
    public let language: String
    public let isEnhancedOrPremium: Bool
}

/// Modular interruptible TTS controller supporting Kokoro local HTTP (`127.0.0.1:8880`)
/// and Apple `AVSpeechSynthesizer` (preferring Enhanced/Premium voices), plus barge-in
/// cancellation and 30s conversational idle auto-revert.
public final class VoiceFeedbackController: NSObject, AVSpeechSynthesizerDelegate, @unchecked Sendable {
    private struct State: @unchecked Sendable {
        var mode: FeedbackMode = .silentHUD
        var audioPlayer: AVAudioPlayer?
        var idleRevertWorkItem: DispatchWorkItem?
        var isSpeaking = false
        var onSpeakingStateChanged: (@Sendable (Bool) -> Void)?
    }

    private let eventBus: EventBus
    private let stateStore: RuntimeStateStore
    private let settingsStore: SettingsStore
    private let urlSession: URLSession
    private let synthesizer = AVSpeechSynthesizer()
    private let lock = OSAllocatedUnfairLock(initialState: State())
    private let queue = DispatchQueue(label: "com.wingsuit.voice-feedback", qos: .userInitiated)

    public init(
        eventBus: EventBus,
        stateStore: RuntimeStateStore,
        settingsStore: SettingsStore,
        urlSession: URLSession = .shared
    ) {
        self.eventBus = eventBus
        self.stateStore = stateStore
        self.settingsStore = settingsStore
        self.urlSession = urlSession
        super.init()
        self.synthesizer.delegate = self

        let initialMode = settingsStore.current().defaultFeedbackMode
        lock.withLock { $0.mode = initialMode }
        stateStore.updateFeedbackMode(initialMode)
    }

    public func currentMode() -> FeedbackMode {
        lock.withLock { $0.mode }
    }

    public func setOnSpeakingStateChanged(_ handler: (@Sendable (Bool) -> Void)?) {
        lock.withLock { $0.onSpeakingStateChanged = handler }
    }

    public func setFeedbackMode(_ mode: FeedbackMode, persist: Bool = true) {
        lock.withLock { $0.mode = mode }
        stateStore.updateFeedbackMode(mode)
        if persist {
            settingsStore.update { $0.defaultFeedbackMode = mode }
        }
        eventBus.publish(.feedbackModeChanged(mode))

        if mode == .silentHUD {
            stopSpeaking()
            cancelIdleRevert()
        } else if mode == .conversationalVoice {
            scheduleConversationalIdleRevert()
        } else {
            cancelIdleRevert()
        }
        WingsuitLog.actuators.info("Feedback mode set to \(mode.rawValue, privacy: .public)")
    }

    @discardableResult
    public func cycleFeedbackMode() -> FeedbackMode {
        let next = currentMode().next()
        setFeedbackMode(next, persist: true)
        return next
    }

    /// Speaks a short confirmation or conversational reply depending on active `FeedbackMode`.
    public func speakIfEnabled(_ text: String, force: Bool = false) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let mode = currentMode()
        if !force && mode == .silentHUD {
            return
        }

        if mode == .conversationalVoice {
            scheduleConversationalIdleRevert()
        }

        stopSpeaking()
        let settings = settingsStore.current()

        if settings.ttsEngine == .kokoroWithAVSpeechFallback {
            if await trySpeakWithKokoro(trimmed) {
                return
            }
        }

        speakWithAVSpeech(trimmed, voiceId: settings.preferredVoiceIdentifier)
    }

    /// Immediate barge-in stop (called when user speaks mid-TTS or triggers abort).
    public func stopSpeaking() {
        let (player, cb) = lock.withLock { state -> (PlayerBox, (@Sendable (Bool) -> Void)?) in
            let p = state.audioPlayer
            let callback = state.isSpeaking ? state.onSpeakingStateChanged : nil
            state.audioPlayer = nil
            state.isSpeaking = false
            return (PlayerBox(player: p), callback)
        }
        player.player?.stop()
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }
        cb?(false)
    }

    private struct PlayerBox: @unchecked Sendable {
        let player: AVAudioPlayer?
    }

    public func isCurrentlySpeaking() -> Bool {
        lock.withLock { $0.isSpeaking } || synthesizer.isSpeaking
    }

    public static func availableEnglishVoices() -> [VoiceOption] {
        AVSpeechSynthesisVoice.speechVoices()
            .filter { $0.language.hasPrefix("en") }
            .sorted { lhs, rhs in
                if lhs.quality != rhs.quality { return lhs.quality.rawValue > rhs.quality.rawValue }
                return lhs.name < rhs.name
            }
            .map {
                VoiceOption(
                    id: $0.identifier,
                    name: $0.name,
                    language: $0.language,
                    isEnhancedOrPremium: ($0.quality == .enhanced || $0.quality == .premium)
                )
            }
    }

    private func trySpeakWithKokoro(_ text: String) async -> Bool {
        guard let url = URL(string: "http://127.0.0.1:8880/v1/audio/speech") else { return false }
        let payload: [String: String] = [
            "model": "kokoro",
            "input": text,
            "voice": "af_heart",
            "response_format": "wav"
        ]
        guard let body = try? JSONEncoder().encode(payload) else { return false }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 1.5
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body

        do {
            let (data, response) = try await urlSession.data(for: request)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode), !data.isEmpty else {
                return false
            }
            let player = try AVAudioPlayer(data: data)
            player.prepareToPlay()
            let playerBox = PlayerBox(player: player)
            let cb = lock.withLock { state -> (@Sendable (Bool) -> Void)? in
                state.audioPlayer = playerBox.player
                state.isSpeaking = true
                return state.onSpeakingStateChanged
            }
            cb?(true)
            playerBox.player?.play()
            return true
        } catch {
            return false
        }
    }

    private func speakWithAVSpeech(_ text: String, voiceId: String?) {
        let utterance = AVSpeechUtterance(string: text)
        if let voiceId, let chosen = AVSpeechSynthesisVoice(identifier: voiceId) {
            utterance.voice = chosen
        } else if let best = AVSpeechSynthesisVoice.speechVoices()
            .filter({ $0.language.hasPrefix("en") })
            .sorted(by: { $0.quality.rawValue > $1.quality.rawValue })
            .first {
            utterance.voice = best
        }
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate * 1.06
        let cb = lock.withLock { state -> (@Sendable (Bool) -> Void)? in
            state.isSpeaking = true
            return state.onSpeakingStateChanged
        }
        cb?(true)
        synthesizer.speak(utterance)
    }

    public func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let cb = lock.withLock { state -> (@Sendable (Bool) -> Void)? in
            state.isSpeaking = false
            return state.onSpeakingStateChanged
        }
        cb?(false)
    }

    public func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        let cb = lock.withLock { state -> (@Sendable (Bool) -> Void)? in
            state.isSpeaking = false
            return state.onSpeakingStateChanged
        }
        cb?(false)
    }

    private func scheduleConversationalIdleRevert() {
        let timeoutSec = max(10, settingsStore.current().conversationalIdleTimeoutSec)
        let workItem = DispatchWorkItem { [weak self] in
            guard let self, self.currentMode() == .conversationalVoice else { return }
            self.setFeedbackMode(.silentHUD, persist: false)
            WingsuitLog.actuators.info("Conversational voice timed out after \(timeoutSec)s -> reverted to Silent HUD")
        }
        let workBox = WorkBox(item: workItem)
        lock.withLock { state in
            state.idleRevertWorkItem?.cancel()
            state.idleRevertWorkItem = workBox.item
        }
        queue.asyncAfter(deadline: .now() + .seconds(timeoutSec), execute: workItem)
    }

    private func cancelIdleRevert() {
        let item = lock.withLock { state -> WorkBox in
            let w = state.idleRevertWorkItem
            state.idleRevertWorkItem = nil
            return WorkBox(item: w)
        }
        item.item?.cancel()
    }

    private struct WorkBox: @unchecked Sendable {
        let item: DispatchWorkItem?
    }
}
