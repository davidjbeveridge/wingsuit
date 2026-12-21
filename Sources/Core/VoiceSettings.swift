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

public enum VoiceActivationMode: String, Codable, Sendable, CaseIterable, Identifiable {
    case alwaysOn = "always_on"
    case pushToTalk = "push_to_talk"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .alwaysOn: return "Always-On Listening"
        case .pushToTalk: return "Push-to-Talk (Hold to Speak)"
        }
    }

    public var subtitle: String {
        switch self {
        case .alwaysOn:
            return "Continuous VAD / Speech detection and optional wake-word triggers."
        case .pushToTalk:
            return "Mic and Live Duplex stream only while holding your Push-to-Talk key — slashes API spend and eliminates false triggers."
        }
    }
}

public enum PushToTalkKeyChoice: String, Codable, Sendable, CaseIterable, Identifiable {
    case rightOption = "right_option"
    case rightCommand = "right_command"
    case fnGlobe = "fn_globe"
    case controlOption = "control_option"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .rightOption: return "Right Option (⌥)"
        case .rightCommand: return "Right Command (⌘)"
        case .fnGlobe: return "Fn / Globe Key"
        case .controlOption: return "Control + Option (⌃⌥)"
        }
    }

    public var shortKeycap: String {
        switch self {
        case .rightOption: return "Hold Right ⌥"
        case .rightCommand: return "Hold Right ⌘"
        case .fnGlobe: return "Hold Fn"
        case .controlOption: return "Hold ⌃⌥"
        }
    }
}

public enum KernelArchitectureChoice: String, Codable, Sendable, CaseIterable, Identifiable {
    case v3Kernel = "v3_kernel"
    case v2Legacy = "v2_legacy"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .v3Kernel: return "v3 Layered Kernel (Closed-Loop + Verifier)"
        case .v2Legacy: return "v2 Legacy Pipeline"
        }
    }
}

public enum AudioIOMode: String, Codable, Sendable, CaseIterable, Identifiable {
    case sttTTS = "stt_tts"
    case liveAudio = "live_audio"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .sttTTS: return "STT + TTS"
        case .liveAudio: return "Live Audio"
        }
    }

    public var shortTitle: String { displayName }

    public var symbolName: String {
        switch self {
        case .sttTTS: return "mic.and.signal.meter"
        case .liveAudio: return "waveform.circle.fill"
        }
    }

    public var subtitle: String {
        switch self {
        case .sttTTS:
            return "Modular speech input (Hex / Apple Speech) and voice output (macOS / Kokoro / Neural TTS)."
        case .liveAudio:
            return "Streaming full-duplex voice with instant barge-in fronting your cognitive stack."
        }
    }
}

public enum HybridStackPreset: String, Codable, Sendable, CaseIterable, Identifiable {
    case localFastCloudReasoner = "local_fast_cloud_reasoner"
    case allLocal = "all_local"
    case directVision = "direct_vision"
    case liveAudioHybrid = "live_audio_hybrid"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .localFastCloudReasoner: return "Local Fast + Cloud Reasoner"
        case .allLocal: return "100% Local"
        case .directVision: return "Direct Vision"
        case .liveAudioHybrid: return "Live Audio + Hybrid"
        }
    }

    public var subtitle: String {
        switch self {
        case .localFastCloudReasoner: return "Local reflex + visual grounding with cloud Reasoner escalation."
        case .allLocal: return "Apple Silicon only — zero cloud API traffic."
        case .directVision: return "Skip Fast Decision; route straight to Visual / Spatial + Reasoner."
        case .liveAudioHybrid: return "Real-time Live Audio voice front-end driving the Hybrid cognitive stack."
        }
    }
}

public enum OperatingModeChoice: String, Codable, Sendable, CaseIterable, Identifiable {
    case liveDuplex = "live_duplex"
    case hybrid = "hybrid"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .liveDuplex: return "Live Duplex (Baseline)"
        case .hybrid: return "Hybrid Stack (Composable)"
        }
    }

    public var shortTitle: String {
        switch self {
        case .liveDuplex: return "Live Duplex"
        case .hybrid: return "Hybrid Stack"
        }
    }

    public var subtitle: String {
        switch self {
        case .liveDuplex:
            return "Proven Skydive-style architecture. One real-time multimodal model streams voice and 1 FPS screen vision with instant barge-in and optional Reasoner escalation."
        case .hybrid:
            return "Modular pipeline combining optional Fast Decision, Visual / Spatial grounding, and Deep Reasoner — mix small/local and cloud models with independent Audio I/O."
        }
    }

    public var pipelineSummary: String {
        switch self {
        case .liveDuplex: return "Live Voice & Video · Deep Reasoner"
        case .hybrid: return "Fast Decision · Visual / Spatial · Deep Reasoner"
        }
    }

    public func pipelineSummary(audioIO: AudioIOMode) -> String {
        switch self {
        case .liveDuplex:
            return "Live Voice & Video · Deep Reasoner"
        case .hybrid:
            return audioIO == .liveAudio
                ? "Live Audio · Fast Decision · Visual / Spatial · Deep Reasoner"
                : "Speech Input · Fast Decision · Visual / Spatial · Deep Reasoner · Voice Output"
        }
    }

    public var defaultAudioIO: AudioIOMode {
        switch self {
        case .liveDuplex: return .liveAudio
        case .hybrid: return .sttTTS
        }
    }

    public var backingCognitiveEngine: CognitiveEngineChoice {
        .hybrid
    }

    public func usesTurnBasedAudio(audioIO: AudioIOMode) -> Bool {
        audioIO == .sttTTS
    }

    public var usesTurnBasedAudio: Bool {
        self == .hybrid
    }

    public init(from cognitiveEngine: CognitiveEngineChoice) {
        self = .hybrid
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = (try? container.decode(String.self)) ?? "hybrid"
        switch raw {
        case "live_duplex":
            self = .liveDuplex
        case "hybrid", "omni_vlm", "decision_first", "local_cascade":
            self = .hybrid
        default:
            self = .hybrid
        }
    }
}

public struct ModelSelectionRef: Codable, Sendable, Equatable, Hashable {
    public var providerId: String
    public var modelId: String

    enum CodingKeys: String, CodingKey {
        case providerId = "provider_id"
        case modelId = "model_id"
    }

    public init(providerId: String, modelId: String) {
        self.providerId = providerId
        self.modelId = modelId
    }

    public var selectionKey: String {
        "\(providerId)::\(modelId)"
    }

    public static func fromSelectionKey(_ key: String) -> ModelSelectionRef? {
        guard let range = key.range(of: "::") else { return nil }
        let provider = String(key[..<range.lowerBound])
        let model = String(key[range.upperBound...])
        guard !provider.isEmpty, !model.isEmpty else { return nil }
        return ModelSelectionRef(providerId: provider, modelId: model)
    }
}

public struct RoleModelAssignments: Codable, Sendable, Equatable {
    public var duplexModel: ModelSelectionRef?
    public var fastDecisionModel: ModelSelectionRef?
    public var visualSpatialModel: ModelSelectionRef?
    public var reasonerModel: ModelSelectionRef?
    public var ttsModel: ModelSelectionRef?
    public var hasCustomizedRoles: Bool

    enum CodingKeys: String, CodingKey {
        case duplexModel = "duplex_model"
        case fastDecisionModel = "fast_decision_model"
        case visualSpatialModel = "visual_spatial_model"
        case reasonerModel = "reasoner_model"
        case ttsModel = "tts_model"
        case hasCustomizedRoles = "has_customized_roles"
    }

    private enum LegacyCodingKeys: String, CodingKey {
        case visionPlannerModel = "vision_planner_model"
        case localModel = "local_model"
    }

    public init(
        duplexModel: ModelSelectionRef? = nil,
        fastDecisionModel: ModelSelectionRef? = nil,
        visualSpatialModel: ModelSelectionRef? = nil,
        reasonerModel: ModelSelectionRef? = nil,
        ttsModel: ModelSelectionRef? = nil,
        hasCustomizedRoles: Bool = false
    ) {
        self.duplexModel = duplexModel
        self.fastDecisionModel = fastDecisionModel
        self.visualSpatialModel = visualSpatialModel
        self.reasonerModel = reasonerModel
        self.ttsModel = ttsModel
        self.hasCustomizedRoles = hasCustomizedRoles
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let legacy = try decoder.container(keyedBy: LegacyCodingKeys.self)

        self.duplexModel = try c.decodeIfPresent(ModelSelectionRef.self, forKey: .duplexModel)
        let fast = try c.decodeIfPresent(ModelSelectionRef.self, forKey: .fastDecisionModel)
        let legacyLocal = try legacy.decodeIfPresent(ModelSelectionRef.self, forKey: .localModel)
        self.fastDecisionModel = fast ?? legacyLocal

        let visual = try c.decodeIfPresent(ModelSelectionRef.self, forKey: .visualSpatialModel)
        let legacyVision = try legacy.decodeIfPresent(ModelSelectionRef.self, forKey: .visionPlannerModel)
        self.visualSpatialModel = visual ?? legacyVision

        self.reasonerModel = try c.decodeIfPresent(ModelSelectionRef.self, forKey: .reasonerModel)
        self.ttsModel = try c.decodeIfPresent(ModelSelectionRef.self, forKey: .ttsModel)
        self.hasCustomizedRoles = try c.decodeIfPresent(Bool.self, forKey: .hasCustomizedRoles) ?? false
    }
}

public enum CognitiveEngineChoice: String, Codable, Sendable, CaseIterable, Identifiable {
    case hybrid = "hybrid"
    case omniVLM = "omni_vlm"
    case decisionFirst = "decision_first"
    case localCascade = "local_cascade"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .hybrid: return "Hybrid (Decision Reflex + Adaptive Planner)"
        case .omniVLM: return "Omni VLM (End-to-End Multimodal)"
        case .decisionFirst: return "Decision-First (Jev / Decision Model + Truth Tables)"
        case .localCascade: return "Local Cascade (Offline Apple Silicon Stack)"
        }
    }
}

public enum WorkspaceProfileChoice: String, Codable, Sendable, CaseIterable, Identifiable {
    case desktopPilot = "desktop_pilot"
    case devAnnotation = "dev_annotation"
    case liveCallCoach = "live_call_coach"
    case meetingTranscription = "meeting_transcription"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .desktopPilot: return "Desktop Pilot (Full Control)"
        case .devAnnotation: return "Dev Annotation (Bug / Screen Bundles)"
        case .liveCallCoach: return "Live Call Coach (Read-Only + Hidden)"
        case .meetingTranscription: return "Meeting Transcription (Read-Only)"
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
    public var voiceActivationMode: VoiceActivationMode
    public var pushToTalkKey: PushToTalkKeyChoice
    public var liveDuplexIdleSleepSec: Int
    public var suppressMicDuringSystemAudio: Bool
    public var hasCompletedOnboarding: Bool
    public var kernelArchitecture: KernelArchitectureChoice
    public var operatingMode: OperatingModeChoice
    public var audioIOMode: AudioIOMode
    public var localOnlyGuard: Bool
    public var roleAssignments: RoleModelAssignments
    public var cognitiveEngine: CognitiveEngineChoice
    public var workspaceProfile: WorkspaceProfileChoice
    public var predictivePaintGraceMs: Int
    public var traceRecordingEnabled: Bool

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
        case voiceActivationMode = "voice_activation_mode"
        case pushToTalkKey = "push_to_talk_key"
        case liveDuplexIdleSleepSec = "live_duplex_idle_sleep_sec"
        case suppressMicDuringSystemAudio = "suppress_mic_during_system_audio"
        case hasCompletedOnboarding = "has_completed_onboarding"
        case kernelArchitecture = "kernel_architecture"
        case operatingMode = "operating_mode"
        case audioIOMode = "audio_io_mode"
        case localOnlyGuard = "local_only_guard"
        case roleAssignments = "role_assignments"
        case cognitiveEngine = "cognitive_engine"
        case workspaceProfile = "workspace_profile"
        case predictivePaintGraceMs = "predictive_paint_grace_ms"
        case traceRecordingEnabled = "trace_recording_enabled"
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
        voiceActivationMode: VoiceActivationMode = .alwaysOn,
        pushToTalkKey: PushToTalkKeyChoice = .rightOption,
        liveDuplexIdleSleepSec: Int = 45,
        suppressMicDuringSystemAudio: Bool = true,
        hasCompletedOnboarding: Bool = false,
        kernelArchitecture: KernelArchitectureChoice = .v3Kernel,
        operatingMode: OperatingModeChoice = .hybrid,
        audioIOMode: AudioIOMode? = nil,
        localOnlyGuard: Bool = false,
        roleAssignments: RoleModelAssignments = RoleModelAssignments(),
        cognitiveEngine: CognitiveEngineChoice = .hybrid,
        workspaceProfile: WorkspaceProfileChoice = .desktopPilot,
        predictivePaintGraceMs: Int = 300,
        traceRecordingEnabled: Bool = false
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
        self.voiceActivationMode = voiceActivationMode
        self.pushToTalkKey = pushToTalkKey
        self.liveDuplexIdleSleepSec = liveDuplexIdleSleepSec
        self.suppressMicDuringSystemAudio = suppressMicDuringSystemAudio
        self.hasCompletedOnboarding = hasCompletedOnboarding
        self.kernelArchitecture = kernelArchitecture
        self.operatingMode = operatingMode
        self.audioIOMode = operatingMode == .liveDuplex ? .liveAudio : (audioIOMode ?? operatingMode.defaultAudioIO)
        self.localOnlyGuard = localOnlyGuard
        self.roleAssignments = roleAssignments
        self.cognitiveEngine = operatingMode.backingCognitiveEngine
        self.workspaceProfile = workspaceProfile
        self.predictivePaintGraceMs = predictivePaintGraceMs
        self.traceRecordingEnabled = traceRecordingEnabled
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
        self.voiceActivationMode = try c.decodeIfPresent(VoiceActivationMode.self, forKey: .voiceActivationMode) ?? .alwaysOn
        self.pushToTalkKey = try c.decodeIfPresent(PushToTalkKeyChoice.self, forKey: .pushToTalkKey) ?? .rightOption
        self.liveDuplexIdleSleepSec = try c.decodeIfPresent(Int.self, forKey: .liveDuplexIdleSleepSec) ?? 45
        self.suppressMicDuringSystemAudio = try c.decodeIfPresent(Bool.self, forKey: .suppressMicDuringSystemAudio) ?? true
        self.hasCompletedOnboarding = try c.decodeIfPresent(Bool.self, forKey: .hasCompletedOnboarding) ?? false
        self.kernelArchitecture = try c.decodeIfPresent(KernelArchitectureChoice.self, forKey: .kernelArchitecture) ?? .v3Kernel

        let rawEngineString = try c.decodeIfPresent(String.self, forKey: .cognitiveEngine)
        let rawModeString = try c.decodeIfPresent(String.self, forKey: .operatingMode)
        let decodedEngine = try c.decodeIfPresent(CognitiveEngineChoice.self, forKey: .cognitiveEngine) ?? .hybrid
        let decodedOpMode = try c.decodeIfPresent(OperatingModeChoice.self, forKey: .operatingMode) ?? OperatingModeChoice(from: decodedEngine)

        self.operatingMode = decodedOpMode
        let decodedAudio = try c.decodeIfPresent(AudioIOMode.self, forKey: .audioIOMode) ?? decodedOpMode.defaultAudioIO
        self.audioIOMode = decodedOpMode == .liveDuplex ? .liveAudio : decodedAudio

        let explicitLocalGuard = try c.decodeIfPresent(Bool.self, forKey: .localOnlyGuard)
        if let explicitLocalGuard {
            self.localOnlyGuard = explicitLocalGuard
        } else {
            self.localOnlyGuard = (rawModeString == "local_cascade" || rawEngineString == "local_cascade")
        }

        let explicitAssignments = try c.decodeIfPresent(RoleModelAssignments.self, forKey: .roleAssignments)
        let isLegacyOmni = (rawModeString == "omni_vlm" || rawEngineString == "omni_vlm")
        if var assignments = explicitAssignments {
            if isLegacyOmni && assignments.fastDecisionModel == nil {
                assignments.hasCustomizedRoles = true
            }
            self.roleAssignments = assignments
        } else {
            var migrated = RoleModelAssignments()
            if isLegacyOmni {
                migrated.hasCustomizedRoles = true
            }
            self.roleAssignments = migrated
        }

        self.cognitiveEngine = decodedOpMode.backingCognitiveEngine
        self.workspaceProfile = try c.decodeIfPresent(WorkspaceProfileChoice.self, forKey: .workspaceProfile) ?? .desktopPilot
        self.predictivePaintGraceMs = try c.decodeIfPresent(Int.self, forKey: .predictivePaintGraceMs) ?? 300
        self.traceRecordingEnabled = try c.decodeIfPresent(Bool.self, forKey: .traceRecordingEnabled) ?? false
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
