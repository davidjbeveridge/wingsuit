import Foundation
import os

public enum FeedbackMode: String, Codable, Sendable, CaseIterable, Identifiable {
    case silentHUD = "silent_hud"
    case spokenSummary = "spoken_summary"
    case conversationalVoice = "conversational_voice"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .silentHUD: return "Silent HUD"
        case .spokenSummary: return "Spoken Summary"
        case .conversationalVoice: return "Conversational Voice"
        }
    }

    public var shortLabel: String {
        switch self {
        case .silentHUD: return "Silent"
        case .spokenSummary: return "Speak"
        case .conversationalVoice: return "Live Voice"
        }
    }

    public var symbolName: String {
        switch self {
        case .silentHUD: return "eye.fill"
        case .spokenSummary: return "speaker.wave.2.fill"
        case .conversationalVoice: return "waveform.circle.fill"
        }
    }

    public var subtitle: String {
        switch self {
        case .silentHUD:
            return "Visual-only status pill, highlight rings, and cards. Zero audio output."
        case .spokenSummary:
            return "Speaks a concise 1-sentence confirmation after executing an action or routine."
        case .conversationalVoice:
            return "Continuous interruptible voice loop with barge-in AEC; auto-reverts after idle timeout."
        }
    }

    public func next() -> FeedbackMode {
        switch self {
        case .silentHUD: return .spokenSummary
        case .spokenSummary: return .conversationalVoice
        case .conversationalVoice: return .silentHUD
        }
    }
}

public enum STTEngineChoice: String, Codable, Sendable, CaseIterable, Identifiable {
    case hexWithAppleFallback = "hex_with_apple_fallback"
    case appleSpeech = "apple_speech"
    case hexCLI = "hex_cli"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .hexWithAppleFallback: return "Apple Speech + Hex Vocabulary (Fast Partials)"
        case .appleSpeech: return "Apple On-Device Speech"
        case .hexCLI: return "Hex (Parakeet Local)"
        }
    }
}

public enum TTSEngineChoice: String, Codable, Sendable, CaseIterable, Identifiable {
    case appleAVSpeech = "apple_avspeech"
    case providerDefault = "provider_default"
    case openAI = "openai_tts"
    case gemini = "gemini_tts"
    case elevenLabs = "elevenlabs_tts"
    case kokoroLocal = "kokoro_with_avspeech_fallback"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .appleAVSpeech: return "macOS Built-in (Lightweight Default)"
        case .providerDefault: return "Active Voice Provider (Providers & Models)"
        case .openAI: return "OpenAI Neural Voice (gpt-4o-mini-tts)"
        case .gemini: return "Google Gemini Neural Voice"
        case .elevenLabs: return "ElevenLabs (Flash v2.5)"
        case .kokoroLocal: return "Local OpenAI-Compat TTS (Kokoro / MLX-Audio)"
        }
    }
}

public struct WingsuitSettings: Codable, Sendable, Equatable {
    public var defaultFeedbackMode: FeedbackMode
    public var sttEngine: STTEngineChoice
    public var ttsEngine: TTSEngineChoice
    public var preferredVoiceIdentifier: String?
    public var ttsVoiceName: String?
    public var ttsModel: String?
    public var ttsBaseURL: String?
    public var ttsStyleInstructions: String?
    public var conversationalIdleTimeoutSec: Int
    public var launchAtLogin: Bool
    public var listeningEnabledByDefault: Bool
    public var suppressMicDuringSystemAudio: Bool
    public var hasCompletedOnboarding: Bool

    enum CodingKeys: String, CodingKey {
        case defaultFeedbackMode = "default_feedback_mode"
        case sttEngine = "stt_engine"
        case ttsEngine = "tts_engine"
        case preferredVoiceIdentifier = "preferred_voice_identifier"
        case ttsVoiceName = "tts_voice_name"
        case ttsModel = "tts_model"
        case ttsBaseURL = "tts_base_url"
        case ttsStyleInstructions = "tts_style_instructions"
        case conversationalIdleTimeoutSec = "conversational_idle_timeout_sec"
        case launchAtLogin = "launch_at_login"
        case listeningEnabledByDefault = "listening_enabled_by_default"
        case suppressMicDuringSystemAudio = "suppress_mic_during_system_audio"
        case hasCompletedOnboarding = "has_completed_onboarding"
    }

    public init(
        defaultFeedbackMode: FeedbackMode = .silentHUD,
        sttEngine: STTEngineChoice = .hexWithAppleFallback,
        ttsEngine: TTSEngineChoice = .appleAVSpeech,
        preferredVoiceIdentifier: String? = nil,
        ttsVoiceName: String? = nil,
        ttsModel: String? = nil,
        ttsBaseURL: String? = nil,
        ttsStyleInstructions: String? = nil,
        conversationalIdleTimeoutSec: Int = 30,
        launchAtLogin: Bool = false,
        listeningEnabledByDefault: Bool = true,
        suppressMicDuringSystemAudio: Bool = true,
        hasCompletedOnboarding: Bool = false
    ) {
        self.defaultFeedbackMode = defaultFeedbackMode
        self.sttEngine = sttEngine
        self.ttsEngine = ttsEngine
        self.preferredVoiceIdentifier = preferredVoiceIdentifier
        self.ttsVoiceName = ttsVoiceName
        self.ttsModel = ttsModel
        self.ttsBaseURL = ttsBaseURL
        self.ttsStyleInstructions = ttsStyleInstructions
        self.conversationalIdleTimeoutSec = conversationalIdleTimeoutSec
        self.launchAtLogin = launchAtLogin
        self.listeningEnabledByDefault = listeningEnabledByDefault
        self.suppressMicDuringSystemAudio = suppressMicDuringSystemAudio
        self.hasCompletedOnboarding = hasCompletedOnboarding
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.defaultFeedbackMode = try c.decodeIfPresent(FeedbackMode.self, forKey: .defaultFeedbackMode) ?? .silentHUD
        self.sttEngine = try c.decodeIfPresent(STTEngineChoice.self, forKey: .sttEngine) ?? .hexWithAppleFallback
        self.ttsEngine = try c.decodeIfPresent(TTSEngineChoice.self, forKey: .ttsEngine) ?? .appleAVSpeech
        self.preferredVoiceIdentifier = try c.decodeIfPresent(String.self, forKey: .preferredVoiceIdentifier)
        self.ttsVoiceName = try c.decodeIfPresent(String.self, forKey: .ttsVoiceName)
        self.ttsModel = try c.decodeIfPresent(String.self, forKey: .ttsModel)
        self.ttsBaseURL = try c.decodeIfPresent(String.self, forKey: .ttsBaseURL)
        self.ttsStyleInstructions = try c.decodeIfPresent(String.self, forKey: .ttsStyleInstructions)
        self.conversationalIdleTimeoutSec = try c.decodeIfPresent(Int.self, forKey: .conversationalIdleTimeoutSec) ?? 30
        self.launchAtLogin = try c.decodeIfPresent(Bool.self, forKey: .launchAtLogin) ?? false
        self.listeningEnabledByDefault = try c.decodeIfPresent(Bool.self, forKey: .listeningEnabledByDefault) ?? true
        self.suppressMicDuringSystemAudio = try c.decodeIfPresent(Bool.self, forKey: .suppressMicDuringSystemAudio) ?? true
        self.hasCompletedOnboarding = try c.decodeIfPresent(Bool.self, forKey: .hasCompletedOnboarding) ?? false
    }
}

/// Persists global Wingsuit settings (`~/.config/wingsuit/settings.json`).
public final class SettingsStore: @unchecked Sendable {
    public let fileURL: URL
    private let lock = OSAllocatedUnfairLock<WingsuitSettings>(initialState: WingsuitSettings())

    public init(fileURL: URL = WingsuitConfig.configRootDirectory.appendingPathComponent("settings.json")) {
        self.fileURL = fileURL
        load()
    }

    public func load() {
        if let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode(WingsuitSettings.self, from: data) {
            lock.withLock { $0 = decoded }
        }
    }

    public func current() -> WingsuitSettings {
        lock.withLock { $0 }
    }

    public func update(_ transform: (inout WingsuitSettings) -> Void) {
        var next = current()
        transform(&next)
        save(next)
    }

    public func save(_ settings: WingsuitSettings) {
        lock.withLock { $0 = settings }
        let dir = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(settings) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }

    /// Resets user config directories and onboarding flag so first-launch setup can be tested cleanly.
    public static func resetAllUserConfig(
        configRoot: URL = WingsuitConfig.configRootDirectory,
        clearDefaults: Bool = true
    ) {
        let fm = FileManager.default
        if fm.fileExists(atPath: configRoot.path) {
            try? fm.removeItem(at: configRoot)
        }
        if clearDefaults {
            for key in UserDefaults.standard.dictionaryRepresentation().keys where key.hasPrefix("wingsuit.") {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
    }
}
