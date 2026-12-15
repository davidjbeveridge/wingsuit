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

/// Modular interruptible TTS controller supporting neural cloud/local TTS engines
/// (OpenAI, Google Gemini, ElevenLabs, local Kokoro / MLX-Audio) and lightweight macOS
/// Siri Natural / Enhanced `AVSpeechSynthesizer`, plus barge-in cancellation and 30s idle auto-revert.
public final class VoiceFeedbackController: NSObject, AVSpeechSynthesizerDelegate, @unchecked Sendable {
    private final class AudioPlayerDelegateProxy: NSObject, AVAudioPlayerDelegate, @unchecked Sendable {
        nonisolated private let onFinish: @Sendable () -> Void

        nonisolated init(onFinish: @escaping @Sendable () -> Void) {
            self.onFinish = onFinish
            super.init()
        }

        nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
            onFinish()
        }

        nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
            onFinish()
        }
    }

    private struct State: @unchecked Sendable {
        var mode: FeedbackMode = .silentHUD
        var audioPlayer: AVAudioPlayer?
        var audioPlayerDelegate: AudioPlayerDelegateProxy?
        var idleRevertWorkItem: DispatchWorkItem?
        var isSpeaking = false
        var onSpeakingStateChanged: (@Sendable (Bool) -> Void)?
    }

    private let eventBus: EventBus
    private let stateStore: RuntimeStateStore
    private let settingsStore: SettingsStore
    private let providerManager: ProviderManager?
    private let urlSession: URLSession
    private let synthesizer = AVSpeechSynthesizer()
    private let lock = OSAllocatedUnfairLock(initialState: State())
    private let queue = DispatchQueue(label: "com.wingsuit.voice-feedback", qos: .userInitiated)

    public init(
        eventBus: EventBus,
        stateStore: RuntimeStateStore,
        settingsStore: SettingsStore,
        providerManager: ProviderManager? = nil,
        urlSession: URLSession = .shared
    ) {
        self.eventBus = eventBus
        self.stateStore = stateStore
        self.settingsStore = settingsStore
        self.providerManager = providerManager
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
    @discardableResult
    public func speakIfEnabled(_ text: String, force: Bool = false) async -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "Empty text." }

        let mode = currentMode()
        if !force && mode == .silentHUD {
            return "Muted in Silent HUD mode."
        }

        if mode == .conversationalVoice {
            scheduleConversationalIdleRevert()
        }

        stopSpeaking()
        let settings = settingsStore.current()

        var fallbackNote: String?
        switch settings.ttsEngine {
        case .appleAVSpeech:
            break

        case .openAI:
            let voice = (settings.ttsVoiceName?.isEmpty == false) ? settings.ttsVoiceName! : "coral"
            if await trySpeakWithOpenAI(trimmed, settings: settings) {
                return "Played via OpenAI Neural Voice (\(voice))."
            }
            fallbackNote = "OpenAI TTS unavailable/missing key — fell back to"

        case .gemini:
            let voice = (settings.ttsVoiceName?.isEmpty == false) ? settings.ttsVoiceName! : "Kore"
            if await trySpeakWithGemini(trimmed, settings: settings) {
                return "Played via Google Gemini Neural Voice (\(voice))."
            }
            fallbackNote = "Gemini TTS unavailable/missing key — fell back to"

        case .elevenLabs:
            if await trySpeakWithElevenLabs(trimmed, settings: settings) {
                return "Played via ElevenLabs Neural Voice."
            }
            fallbackNote = "ElevenLabs TTS unavailable/missing key — fell back to"

        case .kokoroLocal:
            let voice = (settings.ttsVoiceName?.isEmpty == false) ? settings.ttsVoiceName! : "af_heart"
            if await trySpeakWithKokoroLocal(trimmed, settings: settings) {
                return "Played via Local Neural TTS (\(voice))."
            }
            fallbackNote = "Local TTS endpoint unreachable — fell back to"
        }

        let avName = speakWithAVSpeech(trimmed, voiceId: settings.preferredVoiceIdentifier)
        if let fallbackNote {
            return "\(fallbackNote) \(avName)."
        }
        return "Played via \(avName)."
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

    public static func isNoveltyVoiceIdentifier(_ id: String) -> Bool {
        let lower = id.lowercased()
        let excludedMarkers = [
            "whisper", "zarvox", "trinoids", "badnews", "goodnews",
            "albert", "bahh", "bells", "boing", "bubbles", "cellos",
            "deranged", "hysterical", "organ", "princess", "junior",
            "ralph", "fred", "kathy", "com.apple.eloquence"
        ]
        return excludedMarkers.contains(where: { lower.contains($0) })
    }

    private static func voiceQualityScore(_ voice: AVSpeechSynthesisVoice) -> Int {
        let idLower = voice.identifier.lowercased()
        if idLower.contains("com.apple.siri.natural") { return 100 }
        if voice.quality == .premium { return 90 }
        if idLower.contains("com.apple.siri") { return 80 }
        if voice.quality == .enhanced { return 70 }
        let preferredStandard = ["samantha", "daniel", "karen", "moira", "tessa", "aman", "tara"]
        if preferredStandard.contains(where: { voice.name.lowercased().contains($0) }) { return 50 }
        return 20
    }

    private static func formattedVoiceName(_ voice: AVSpeechSynthesisVoice) -> String {
        let id = voice.identifier
        if let range = id.range(of: "com.apple.siri.natural.") {
            let suffix = String(id[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !suffix.isEmpty {
                return "Siri Natural (\(suffix))"
            }
        }
        return voice.name
    }

    public static func availableEnglishVoices() -> [VoiceOption] {
        AVSpeechSynthesisVoice.speechVoices()
            .filter { $0.language.hasPrefix("en") && !isNoveltyVoiceIdentifier($0.identifier) }
            .sorted { lhs, rhs in
                let lScore = voiceQualityScore(lhs)
                let rScore = voiceQualityScore(rhs)
                if lScore != rScore { return lScore > rScore }
                if (lhs.language == "en-US") != (rhs.language == "en-US") {
                    return lhs.language == "en-US"
                }
                return lhs.name < rhs.name
            }
            .map {
                let idLower = $0.identifier.lowercased()
                let isNaturalOrEnhanced = idLower.contains("com.apple.siri.natural")
                    || $0.quality == .enhanced
                    || $0.quality == .premium
                return VoiceOption(
                    id: $0.identifier,
                    name: formattedVoiceName($0),
                    language: $0.language,
                    isEnhancedOrPremium: isNaturalOrEnhanced
                )
            }
    }

    public static func wrapPCM16AsWAV(pcmData: Data, sampleRate: Int = 24_000, channels: Int = 1) -> Data {
        let bitsPerSample = 16
        let byteRate = UInt32(sampleRate * channels * (bitsPerSample / 8))
        let blockAlign = UInt16(channels * (bitsPerSample / 8))
        let dataSize = UInt32(pcmData.count)
        let chunkSize = 36 &+ dataSize

        var wav = Data(capacity: 44 + pcmData.count)
        wav.append(contentsOf: "RIFF".utf8)
        wav.appendLittleEndian(chunkSize)
        wav.append(contentsOf: "WAVE".utf8)
        wav.append(contentsOf: "fmt ".utf8)
        wav.appendLittleEndian(UInt32(16))
        wav.appendLittleEndian(UInt16(1))
        wav.appendLittleEndian(UInt16(channels))
        wav.appendLittleEndian(UInt32(sampleRate))
        wav.appendLittleEndian(byteRate)
        wav.appendLittleEndian(blockAlign)
        wav.appendLittleEndian(UInt16(bitsPerSample))
        wav.append(contentsOf: "data".utf8)
        wav.appendLittleEndian(dataSize)
        wav.append(pcmData)
        return wav
    }

    private func playAudioData(_ data: Data) throws {
        let player = try AVAudioPlayer(data: data)
        let proxy = AudioPlayerDelegateProxy { [weak self] in
            self?.handleAudioPlayerFinished()
        }
        player.delegate = proxy
        player.prepareToPlay()
        let playerBox = PlayerBox(player: player)
        let cb = lock.withLock { state -> (@Sendable (Bool) -> Void)? in
            state.audioPlayer = playerBox.player
            state.audioPlayerDelegate = proxy
            state.isSpeaking = true
            return state.onSpeakingStateChanged
        }
        cb?(true)
        playerBox.player?.play()
    }

    private func trySpeakWithOpenAI(_ text: String, settings: WingsuitSettings) async -> Bool {
        guard let apiKey = providerManager?.resolvedOpenAITTSKey(), !apiKey.isEmpty else {
            WingsuitLog.actuators.info("OpenAI TTS skipped: no OpenAI API key in Keychain")
            return false
        }
        guard let url = URL(string: "https://api.openai.com/v1/audio/speech") else { return false }
        let model = (settings.ttsModel?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? "gpt-4o-mini-tts"
        let voice = (settings.ttsVoiceName?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? "coral"

        var payload: [String: String] = [
            "model": model,
            "voice": voice,
            "input": text,
            "response_format": "mp3"
        ]
        if model.contains("4o-mini-tts"),
           let instructions = settings.ttsStyleInstructions?.trimmingCharacters(in: .whitespacesAndNewlines),
           !instructions.isEmpty {
            payload["instructions"] = instructions
        }
        guard let body = try? JSONEncoder().encode(payload) else { return false }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 12.0
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.httpBody = body

        do {
            let (data, response) = try await urlSession.data(for: request)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode), !data.isEmpty else {
                let code = (response as? HTTPURLResponse)?.statusCode ?? -1
                WingsuitLog.actuators.error("OpenAI TTS HTTP \(code)")
                return false
            }
            try playAudioData(data)
            return true
        } catch {
            WingsuitLog.actuators.error("OpenAI TTS error: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    private func trySpeakWithGemini(_ text: String, settings: WingsuitSettings) async -> Bool {
        guard let apiKey = providerManager?.resolvedGeminiTTSKey(), !apiKey.isEmpty else {
            WingsuitLog.actuators.info("Gemini TTS skipped: no Google Gemini API key in Keychain")
            return false
        }
        let model = (settings.ttsModel?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? "gemini-2.5-flash-preview-tts"
        let voice = (settings.ttsVoiceName?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? "Kore"
        guard let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(model):generateContent") else { return false }

        let promptText: String
        if let style = settings.ttsStyleInstructions?.trimmingCharacters(in: .whitespacesAndNewlines), !style.isEmpty {
            promptText = "\(style): \(text)"
        } else {
            promptText = text
        }

        let bodyObj: [String: Any] = [
            "contents": [
                ["parts": [["text": promptText]]]
            ],
            "generationConfig": [
                "responseModalities": ["AUDIO"],
                "speechConfig": [
                    "voiceConfig": [
                        "prebuiltVoiceConfig": [
                            "voiceName": voice
                        ]
                    ]
                ]
            ]
        ]
        guard let body = try? JSONSerialization.data(withJSONObject: bodyObj) else { return false }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 15.0
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        request.httpBody = body

        do {
            let (data, response) = try await urlSession.data(for: request)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode), !data.isEmpty else {
                let code = (response as? HTTPURLResponse)?.statusCode ?? -1
                WingsuitLog.actuators.error("Gemini TTS HTTP \(code)")
                return false
            }
            guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let candidates = obj["candidates"] as? [[String: Any]],
                  let content = candidates.first?["content"] as? [String: Any],
                  let parts = content["parts"] as? [[String: Any]],
                  let inlineData = parts.compactMap({ $0["inlineData"] as? [String: Any] }).first,
                  let b64 = inlineData["data"] as? String,
                  let rawPCM = Data(base64Encoded: b64) else {
                WingsuitLog.actuators.error("Gemini TTS response missing audio inlineData")
                return false
            }

            let mime = (inlineData["mimeType"] as? String) ?? ""
            var sampleRate = 24_000
            if let rateMatch = mime.range(of: #"rate=(\d+)"#, options: .regularExpression) {
                let digits = String(mime[rateMatch]).replacingOccurrences(of: "rate=", with: "")
                if let parsed = Int(digits), parsed > 8000 {
                    sampleRate = parsed
                }
            }
            let playableData: Data
            if mime.lowercased().contains("wav") || mime.lowercased().contains("mpeg") || mime.lowercased().contains("mp3") {
                playableData = rawPCM
            } else {
                playableData = Self.wrapPCM16AsWAV(pcmData: rawPCM, sampleRate: sampleRate)
            }
            try playAudioData(playableData)
            return true
        } catch {
            WingsuitLog.actuators.error("Gemini TTS error: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    private func trySpeakWithElevenLabs(_ text: String, settings: WingsuitSettings) async -> Bool {
        guard let apiKey = providerManager?.ttsSecret(for: .elevenLabs), !apiKey.isEmpty else {
            WingsuitLog.actuators.info("ElevenLabs TTS skipped: no ElevenLabs API key in Keychain")
            return false
        }
        let voiceId = (settings.ttsVoiceName?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? "21m00Tcm4TlvDq8ikWAM"
        let modelId = (settings.ttsModel?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? "eleven_flash_v2_5"
        guard let url = URL(string: "https://api.elevenlabs.io/v1/text-to-speech/\(voiceId)?output_format=mp3_44100_128") else {
            return false
        }

        let payload: [String: String] = [
            "text": text,
            "model_id": modelId
        ]
        guard let body = try? JSONEncoder().encode(payload) else { return false }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 12.0
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("audio/mpeg", forHTTPHeaderField: "Accept")
        request.setValue(apiKey, forHTTPHeaderField: "xi-api-key")
        request.httpBody = body

        do {
            let (data, response) = try await urlSession.data(for: request)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode), !data.isEmpty else {
                let code = (response as? HTTPURLResponse)?.statusCode ?? -1
                WingsuitLog.actuators.error("ElevenLabs TTS HTTP \(code)")
                return false
            }
            try playAudioData(data)
            return true
        } catch {
            WingsuitLog.actuators.error("ElevenLabs TTS error: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    private func trySpeakWithKokoroLocal(_ text: String, settings: WingsuitSettings) async -> Bool {
        let rawBase = (settings.ttsBaseURL?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? "http://127.0.0.1:8880/v1/audio/speech"
        guard let url = URL(string: rawBase) else { return false }
        let model = (settings.ttsModel?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? "kokoro"
        let voice = (settings.ttsVoiceName?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? "af_heart"

        let payload: [String: String] = [
            "model": model,
            "input": text,
            "voice": voice,
            "response_format": "wav"
        ]
        guard let body = try? JSONEncoder().encode(payload) else { return false }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 2.5
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let bearer = providerManager?.ttsSecret(for: .kokoroLocal), !bearer.isEmpty {
            request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        }
        request.httpBody = body

        do {
            let (data, response) = try await urlSession.data(for: request)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode), !data.isEmpty else {
                return false
            }
            try playAudioData(data)
            return true
        } catch {
            return false
        }
    }

    @discardableResult
    private func speakWithAVSpeech(_ text: String, voiceId: String?) -> String {
        let utterance = AVSpeechUtterance(string: text)
        var chosenLabel = "macOS Built-in Voice"

        if let voiceId,
           !Self.isNoveltyVoiceIdentifier(voiceId),
           let chosen = AVSpeechSynthesisVoice(identifier: voiceId) {
            utterance.voice = chosen
            chosenLabel = "macOS \(Self.formattedVoiceName(chosen))"
        } else if let bestOpt = Self.availableEnglishVoices().first,
                  let best = AVSpeechSynthesisVoice(identifier: bestOpt.id) {
            utterance.voice = best
            chosenLabel = "macOS \(bestOpt.name)"
        }
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate
        let cb = lock.withLock { state -> (@Sendable (Bool) -> Void)? in
            state.isSpeaking = true
            return state.onSpeakingStateChanged
        }
        cb?(true)
        synthesizer.speak(utterance)
        return chosenLabel
    }

    private func handleAudioPlayerFinished() {
        let cb = lock.withLock { state -> (@Sendable (Bool) -> Void)? in
            state.audioPlayer = nil
            state.audioPlayerDelegate = nil
            state.isSpeaking = false
            return state.onSpeakingStateChanged
        }
        cb?(false)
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

private extension Data {
    mutating func appendLittleEndian<T: FixedWidthInteger>(_ value: T) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }
}
