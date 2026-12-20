@preconcurrency import AVFoundation
@preconcurrency import Dispatch
import Foundation
import os
@preconcurrency import Speech
import WingsuitCore

public enum DelimiterEvent: Equatable, Sendable {
    case started(UtteranceKind)
    case partial(UtteranceKind, String)
    case committed(UtteranceKind, String)
    case aborted
    case passthrough(String)
}

/// Deterministic spoken delimiter finite-state machine surviving halting speech across chunks.
public struct DelimiterFSM: Sendable {
    public private(set) var phase: DelimiterPhase = .idle
    private var buffer: [String] = []

    public let annotationStart: [String]
    public let annotationEnd: [String]
    public let commandStart: [String]
    public let commandEnd: [String]
    public let abortPhrase: [String]
    public let requireExplicitCommandStart: Bool

    private let commandStartPhrases: [[String]]
    private let commandEndPhrases: [[String]]
    private let abortPhrases: [[String]]

    public init(config: DelimiterConfig? = nil, requireExplicitCommandStart: Bool = false) {
        self.annotationStart = Self.tokenizeNormalized(config?.effectiveAnnotationStart ?? "annotation")
        self.annotationEnd = Self.tokenizeNormalized(config?.effectiveAnnotationEnd ?? "end annotation")
        self.commandStart = Self.tokenizeNormalized(config?.effectiveCommandStart ?? "command")
        self.commandEnd = Self.tokenizeNormalized(config?.effectiveCommandEnd ?? "end command")
        self.abortPhrase = Self.tokenizeNormalized(config?.effectiveAbort ?? "stop now")
        self.requireExplicitCommandStart = requireExplicitCommandStart

        let startCandidates: [String] = requireExplicitCommandStart
            ? ["start command", "begin command", "wingsuit command"]
            : [config?.effectiveCommandStart ?? "command", "start command", "begin command", "wingsuit command"]
        self.commandStartPhrases = Self.uniqueSortedPhrases(startCandidates)

        let endCandidates = [
            config?.effectiveCommandEnd ?? "end command",
            "end command", "execute command", "run command", "send command", "execute"
        ]
        self.commandEndPhrases = Self.uniqueSortedPhrases(endCandidates)

        let abortCandidates = [
            config?.effectiveAbort ?? "stop now",
            "stop now", "cancel command", "scratch that", "never mind",
            "stand down", "my controls", "i have control", "manual override",
            "pause wingsuit", "wingsuit stop", "belay that", "abort"
        ]
        self.abortPhrases = Self.uniqueSortedPhrases(abortCandidates)
    }

    public mutating func reset() {
        phase = .idle
        buffer.removeAll()
    }

    /// Processes an incoming transcript chunk and emits zero or more state transitions.
    public mutating func process(chunk: String, isFinal: Bool = true) -> [DelimiterEvent] {
        let rawWords = chunk
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
        guard !rawWords.isEmpty else { return [] }

        let normalized = rawWords.map(Self.normalizeToken)
        var events: [DelimiterEvent] = []
        var passthroughWords: [String] = []
        var index = 0

        func flushPassthrough() {
            if !passthroughWords.isEmpty {
                let text = passthroughWords.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty {
                    events.append(.passthrough(text))
                }
                passthroughWords.removeAll()
            }
        }

        while index < rawWords.count {
            if let abortMatch = firstMatchingPhrase(in: abortPhrases, at: index, in: normalized) {
                passthroughWords.removeAll()
                buffer.removeAll()
                phase = .idle
                events.append(.aborted)
                index += max(1, abortMatch.count)
                continue
            }
            if phase != .idle && normalized[index] == "cancel" {
                passthroughWords.removeAll()
                buffer.removeAll()
                phase = .idle
                events.append(.aborted)
                index += 1
                continue
            }

            switch phase {
            case .idle:
                if matchesPhrase(annotationStart, at: index, in: normalized) {
                    flushPassthrough()
                    phase = .recordingAnnotation
                    buffer.removeAll()
                    events.append(.started(.annotation))
                    index += max(1, annotationStart.count)
                } else if let cmdStart = firstMatchingPhrase(in: commandStartPhrases, at: index, in: normalized) {
                    flushPassthrough()
                    phase = .recordingCommand
                    buffer.removeAll()
                    events.append(.started(.command))
                    index += max(1, cmdStart.count)
                } else {
                    passthroughWords.append(rawWords[index])
                    index += 1
                }

            case .recordingAnnotation:
                if matchesPhrase(annotationEnd, at: index, in: normalized) {
                    let committedText = buffer.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
                    buffer.removeAll()
                    phase = .idle
                    events.append(.committed(.annotation, committedText))
                    index += max(1, annotationEnd.count)
                } else {
                    buffer.append(rawWords[index])
                    index += 1
                }

            case .recordingCommand:
                if let cmdEnd = firstMatchingPhrase(in: commandEndPhrases, at: index, in: normalized) {
                    let committedText = buffer.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
                    buffer.removeAll()
                    phase = .idle
                    events.append(.committed(.command, committedText))
                    index += max(1, cmdEnd.count)
                } else {
                    buffer.append(rawWords[index])
                    index += 1
                }
            }
        }

        if phase == .idle {
            flushPassthrough()
        } else if !isFinal || !buffer.isEmpty {
            let current = buffer.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            if !current.isEmpty {
                let kind: UtteranceKind = (phase == .recordingAnnotation) ? .annotation : .command
                events.append(.partial(kind, current))
            }
        }

        return events
    }

    private func firstMatchingPhrase(in candidates: [[String]], at index: Int, in words: [String]) -> [String]? {
        for candidate in candidates {
            if matchesPhrase(candidate, at: index, in: words) {
                return candidate
            }
        }
        return nil
    }

    private static func uniqueSortedPhrases(_ rawList: [String]) -> [[String]] {
        var seen = Set<[String]>()
        var result: [[String]] = []
        for raw in rawList {
            let toks = tokenizeNormalized(raw)
            guard !toks.isEmpty, !seen.contains(toks) else { continue }
            seen.insert(toks)
            result.append(toks)
        }
        return result.sorted { $0.count > $1.count }
    }

    private func matchesPhrase(_ phrase: [String], at index: Int, in words: [String]) -> Bool {
        guard !phrase.isEmpty, index + phrase.count <= words.count else { return false }
        for offset in 0..<phrase.count {
            if words[index + offset] != phrase[offset] {
                return false
            }
        }
        return true
    }

    private static func tokenizeNormalized(_ raw: String) -> [String] {
        raw.split(whereSeparator: { $0.isWhitespace })
            .map { normalizeToken(String($0)) }
            .filter { !$0.isEmpty }
    }

    private static func normalizeToken(_ token: String) -> String {
        let trimmed = token.trimmingCharacters(in: .punctuationCharacters.union(.symbols))
        return trimmed.lowercased()
    }
}

public struct HexLocalAPIDiscovery: Codable, Sendable, Equatable {
    public let port: Int
    public let token: String
    public let apiVersion: String?
    public let pid: Int?

    public static var defaultURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: WingsuitConfig.expandTilde("~/Library/Application Support"))
        return appSupport.appendingPathComponent("hex/local-api.json")
    }

    public static func load(from url: URL = defaultURL) -> HexLocalAPIDiscovery? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(HexLocalAPIDiscovery.self, from: data)
    }
}

private struct HexStreamCreateResponse: Decodable {
    let id: String
    let ownerToken: String
}

private struct HexTranscriptLine: Decodable {
    let channel: String?
    let text: String
    let final: Bool?
}

public enum EmergencyStopAction: Sendable, Equatable {
    case abortAndOverride
    case abortAndMute
}

private struct HexCorrectionPairEntry: Decodable {
    let term: String?
    let misheard: String?
}

/// Connects to Hex local API / JSONL transcript feeds / Hex CLI, meters live microphone audio
/// with ScreenCaptureKit system-audio speaker-bleed cancellation, runs instant stop + override gating,
/// populates contextual speech vocabulary, and runs optional DelimiterFSM.
public final class HexAudioBridge: @unchecked Sendable {
    private struct State: @unchecked Sendable {
        var fsm = DelimiterFSM()
        var activeMode: ModeManifest?
        var tailFileOffset: UInt64 = 0
        var tailSource: DispatchSourceFileSystemObject?
        var tailFD: Int32 = -1
        var hexStreamTask: Task<Void, Never>?
        var audioEngine: AVAudioEngine?
        var isMicRunning = false
        var isListeningEnabled = true
        var isUserOverrideActive = false
        var hexStreamConnected = false
        var speechRecognizer: SFSpeechRecognizer?
        var speechRequest: SFSpeechAudioBufferRecognitionRequest?
        var speechTask: SFSpeechRecognitionTask?
        var micFormat: AVAudioFormat?
        var speechConverter: AVAudioConverter?
        var speechTargetFormat: AVAudioFormat?
        var isTTSPlaybackActive = false
        var suppressDuringSystemAudio = true
        var recentSystemAudioPeak: Float = 0
        var lastSystemAudioPeakAt: Date = .distantPast
        var isSystemAudioSuppressed = false
        var sttEngine: STTEngineChoice = .hexWithAppleFallback
        var hexBinaryAvailable = false
        var hexPreRollSamples: [Int16] = []
        var hexUtteranceSamples: [Int16] = []
        var isRecordingHexUtterance = false
        var hexSpeechLastActiveAt: Date = .distantPast
        var dynamicVocabulary: [String] = []
        var correctionPairs: [(misheard: String, term: String)] = []
        var latestSpeechPartial: String = ""
        var noiseFloorRMS: Float = 0.02
        var lastVoiceActivityAt: Date = .distantPast
        var lastPartialUpdatedAt: Date = .distantPast
        var speechCommitWorkItem: DispatchWorkItem?
        var didRequestSpeechAuth = false
        var onSpeechActivity: (@Sendable () -> Void)?
        var liveDuplexActive = false
        var onLiveDuplexPCM16k: (@Sendable (Data) -> Void)?
        var isPushToTalkMode = false
        var isPushToTalkPressed = false
    }

    public static func shouldSuppressForSpeakerBleed(micLevel: Float, systemPeak: Float, enabled: Bool) -> Bool {
        enabled && systemPeak >= 0.035 && micLevel <= max(0.32, systemPeak * 1.85)
    }

    public static func shouldCommitUtterance(
        partial: String,
        msSinceLastVoice: Double,
        msSinceLastTextChange: Double
    ) -> Bool {
        let cleaned = partial
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet.punctuationCharacters)
        guard !cleaned.isEmpty else { return false }

        let lower = cleaned.lowercased()
        let tokens = lower.split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "'" }).map(String.init)
        guard let lastToken = tokens.last else { return false }

        let danglingTokens: Set<String> = [
            "to", "the", "a", "an", "at", "on", "in", "for", "with",
            "and", "or", "but", "of", "from", "into", "my", "that",
            "as", "you", "your", "focus", "switch", "open", "click",
            "look", "go", "let's", "lets", "can", "will"
        ]
        if danglingTokens.contains(lastToken) {
            return msSinceLastVoice >= 950 && msSinceLastTextChange >= 850
        }

        let conciseVerbs = [
            "focus ", "open ", "switch ", "click ", "tap ", "scroll ",
            "highlight ", "tab ", "next tab", "previous tab", "look at "
        ]
        let isConciseCommand = tokens.count <= 6 && conciseVerbs.contains(where: { lower.hasPrefix($0) || lower.contains("tab ") })
        if isConciseCommand {
            return msSinceLastVoice >= 520 && msSinceLastTextChange >= 480
        }

        return msSinceLastVoice >= 750 && msSinceLastTextChange >= 650
    }

    public static func detectEmergencyStop(_ partial: String, isRecordingDelimited: Bool = false) -> EmergencyStopAction? {
        let lower = partial
            .lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet.punctuationCharacters)
        guard !lower.isEmpty else { return nil }

        let mutePhrases = ["stop listening", "mute mic", "mute microphone"]
        if mutePhrases.contains(where: { lower.contains($0) }) {
            return .abortAndMute
        }

        let overridePhrases = [
            "stand down", "my controls", "i have control", "manual override",
            "pause wingsuit", "stop now", "stop stop", "wingsuit stop",
            "cancel command", "scratch that", "never mind", "belay that", "abort"
        ]
        if overridePhrases.contains(where: { lower.contains($0) }) || lower == "cancel" || lower.hasSuffix(" cancel") {
            return .abortAndOverride
        }
        if isRecordingDelimited {
            let tokens = lower.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
            if tokens.contains("cancel") {
                return .abortAndOverride
            }
        }
        return nil
    }

    public static func detectOverrideResume(_ partial: String) -> Bool {
        let lower = partial
            .lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet.punctuationCharacters)
        guard !lower.isEmpty else { return false }
        let resumePhrases = [
            "your controls", "wingsuit resume", "resume wingsuit",
            "wingsuit online", "wingsuit wake up", "autopilot on"
        ]
        return resumePhrases.contains(where: { lower.contains($0) })
    }

    public static func startsWithCommandStartDelimiter(_ partial: String) -> Bool {
        let lower = partial.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        return [
            "start command", "begin command", "wingsuit command",
            "start annotation", "annotation "
        ].contains(where: { lower.hasPrefix($0) || lower == "annotation" })
    }

    public static func containsCommandEndDelimiter(_ partial: String) -> Bool {
        let lower = partial
            .lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet.punctuationCharacters)
        return lower.hasSuffix(" execute")
            || lower == "execute"
            || lower.contains("end command")
            || lower.contains("execute command")
            || lower.contains("run command")
            || lower.contains("send command")
    }

    public static func speechAuthorizationStatus() -> SFSpeechRecognizerAuthorizationStatus {
        SFSpeechRecognizer.authorizationStatus()
    }

    public static func requestSpeechAuthorization(completion: (@Sendable (Bool) -> Void)? = nil) {
        SFSpeechRecognizer.requestAuthorization { status in
            completion?(status == .authorized)
        }
    }

    private let eventBus: EventBus
    private let stateStore: RuntimeStateStore
    private let transcriptFileURL: URL
    private let hexDiscoveryURL: URL
    private let lock = OSAllocatedUnfairLock(initialState: State())
    private let ioQueue = DispatchQueue(label: "com.wingsuit.hex-bridge", qos: .userInitiated)
    private let hexTranscribeQueue = DispatchQueue(label: "com.wingsuit.hex-transcribe", qos: .userInitiated)
    private let urlSession: URLSession

    public init(
        eventBus: EventBus,
        stateStore: RuntimeStateStore,
        transcriptFileURL: URL = WingsuitConfig.transcriptFileURL,
        hexDiscoveryURL: URL = HexLocalAPIDiscovery.defaultURL
    ) {
        self.eventBus = eventBus
        self.stateStore = stateStore
        self.transcriptFileURL = transcriptFileURL
        self.hexDiscoveryURL = hexDiscoveryURL

        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 3600
        cfg.timeoutIntervalForResource = 86400
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.urlSession = URLSession(configuration: cfg)
        let hasHex = Self.findHexBinaryPath() != nil
        lock.withLock { $0.hexBinaryAvailable = hasHex }
        loadHexVocabularyAndCorrections()
    }

    deinit {
        stop()
    }

    public func configure(for mode: ModeManifest) {
        lock.withLock { state in
            state.activeMode = mode
            state.fsm = DelimiterFSM(
                config: mode.trigger.delimiters,
                requireExplicitCommandStart: mode.trigger.type == .hybridVadOrDelimiter
            )
        }
        eventBus.publish(.delimiterStateChanged(.idle))
    }

    public func isUserOverrideActive() -> Bool {
        lock.withLock { $0.isUserOverrideActive }
    }

    public func setUserOverride(_ active: Bool, reason: String? = nil) {
        let changed = lock.withLock { state -> Bool in
            let diff = state.isUserOverrideActive != active
            state.isUserOverrideActive = active
            if active {
                state.fsm.reset()
                state.speechCommitWorkItem?.cancel()
                state.speechCommitWorkItem = nil
                state.latestSpeechPartial = ""
            }
            return diff
        }
        guard changed else { return }
        let hudStatus: HUDStatus = active ? .humanYield : .idle
        stateStore.updateHUDStatus(hudStatus)
        eventBus.publish(.userOverrideChanged(active))
        eventBus.publish(.delimiterStateChanged(.idle))
        eventBus.publish(.hudStatusChanged(hudStatus))
        eventBus.publish(.predictivePreviewChanged(active ? "OVERRIDE · say 'your controls'" : nil))
        WingsuitLog.sensors.notice("User Override \(active ? "ENABLED" : "RESUMED", privacy: .public) (reason=\(reason ?? "none", privacy: .public))")
    }

    public func setOnSpeechActivity(_ handler: (@Sendable () -> Void)?) {
        lock.withLock { $0.onSpeechActivity = handler }
    }

    public func setOnLiveDuplexPCM16k(_ handler: (@Sendable (Data) -> Void)?) {
        lock.withLock { $0.onLiveDuplexPCM16k = handler }
    }

    public func setLiveDuplexActive(_ active: Bool) {
        let changed = lock.withLock { state -> Bool in
            let prev = state.liveDuplexActive
            state.liveDuplexActive = active
            if active {
                state.speechCommitWorkItem?.cancel()
                state.speechCommitWorkItem = nil
                state.latestSpeechPartial = ""
                state.isRecordingHexUtterance = false
                state.hexUtteranceSamples.removeAll(keepingCapacity: false)
                state.hexPreRollSamples.removeAll(keepingCapacity: false)
            }
            return prev != active
        }
        if changed {
            WingsuitLog.sensors.notice("HexAudioBridge liveDuplexActive=\(active, privacy: .public)")
        }
    }

    public func isLiveDuplexActive() -> Bool {
        lock.withLock { $0.liveDuplexActive }
    }

    public func setPushToTalkMode(_ enabled: Bool) {
        lock.withLock { state in
            state.isPushToTalkMode = enabled
            if !enabled {
                state.isPushToTalkPressed = false
            } else {
                state.speechCommitWorkItem?.cancel()
                state.speechCommitWorkItem = nil
                state.latestSpeechPartial = ""
                state.isRecordingHexUtterance = false
                state.hexUtteranceSamples.removeAll(keepingCapacity: false)
            }
        }
        WingsuitLog.sensors.notice("HexAudioBridge pushToTalkMode=\(enabled, privacy: .public)")
    }

    public func setPushToTalkPressed(_ pressed: Bool) {
        enum Action { case none, commitHex([Int16]), commitAppleSpeech }
        let action = lock.withLock { state -> Action in
            state.isPushToTalkPressed = pressed
            guard state.isPushToTalkMode else { return .none }
            if pressed {
                state.speechCommitWorkItem?.cancel()
                state.speechCommitWorkItem = nil
                state.latestSpeechPartial = ""
                state.hexUtteranceSamples = state.hexPreRollSamples
                state.isRecordingHexUtterance = (state.sttEngine == .hexCLI && state.hexBinaryAvailable)
                state.hexSpeechLastActiveAt = Date()
                return .none
            } else {
                if state.isRecordingHexUtterance {
                    let captured = state.hexUtteranceSamples
                    state.hexUtteranceSamples.removeAll(keepingCapacity: false)
                    state.isRecordingHexUtterance = false
                    if captured.count >= 1600 {
                        return .commitHex(captured)
                    }
                    return .none
                }
                if !state.latestSpeechPartial.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return .commitAppleSpeech
                }
                return .none
            }
        }
        switch action {
        case .none: break
        case .commitHex(let samples):
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.transcribeSamplesWithHex(samples)
            }
        case .commitAppleSpeech:
            commitPendingSpeechTranscript()
        }
    }

    public func setTTSPlaybackActive(_ active: Bool) {
        lock.withLock { $0.isTTSPlaybackActive = active }
    }

    public func setSystemAudioSuppressionEnabled(_ enabled: Bool) {
        let shouldPublishClear = lock.withLock { state -> Bool in
            state.suppressDuringSystemAudio = enabled
            if !enabled && state.isSystemAudioSuppressed {
                state.isSystemAudioSuppressed = false
                return true
            }
            return false
        }
        if shouldPublishClear {
            eventBus.publish(.systemAudioSuppressionChanged(false))
        }
    }

    public func updateSystemAudioLevel(_ level: Float) {
        let now = Date()
        let transition: Bool? = lock.withLock { state in
            if level > state.recentSystemAudioPeak || now.timeIntervalSince(state.lastSystemAudioPeakAt) > 0.35 {
                state.recentSystemAudioPeak = level
            } else {
                state.recentSystemAudioPeak = max(level, state.recentSystemAudioPeak * 0.85)
            }
            if level >= 0.035 {
                state.lastSystemAudioPeakAt = now
            } else if state.isSystemAudioSuppressed && now.timeIntervalSince(state.lastSystemAudioPeakAt) > 0.55 {
                state.recentSystemAudioPeak = 0
                state.isSystemAudioSuppressed = false
                return false
            }
            return nil
        }
        if let suppressed = transition {
            eventBus.publish(.systemAudioSuppressionChanged(suppressed))
        }
    }

    public func setSTTEngine(_ engine: STTEngineChoice) {
        let hasHex = Self.findHexBinaryPath() != nil
        let changed = lock.withLock { state -> Bool in
            let diff = state.sttEngine != engine
            state.sttEngine = engine
            state.hexBinaryAvailable = hasHex
            state.hexPreRollSamples.removeAll(keepingCapacity: false)
            state.hexUtteranceSamples.removeAll(keepingCapacity: false)
            state.isRecordingHexUtterance = false
            return diff
        }
        guard changed, isListeningEnabled() else { return }
        if engine == .hexCLI {
            stopBuiltInSpeechRecognition()
            if hasHex {
                WingsuitLog.sensors.notice("Hex Parakeet STT active via VAD + hex transcribe")
            } else {
                WingsuitLog.sensors.warning("Hex CLI binary not found; falling back to Apple Speech")
                ioQueue.async { [weak self] in
                    self?.startBuiltInSpeechRecognitionIfAuthorized()
                }
            }
        } else {
            ioQueue.async { [weak self] in
                self?.startBuiltInSpeechRecognitionIfAuthorized()
            }
        }
    }

    public func updateContextualVocabulary(_ terms: [String]) {
        let cleaned = Array(Set(
            terms.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { $0.count >= 2 && $0.count <= 48 }
        )).sorted()
        lock.withLock { state in
            state.dynamicVocabulary = Array(cleaned.prefix(180))
        }
    }

    public func loadHexVocabularyAndCorrections() {
        var pairs: [(misheard: String, term: String)] = [
            ("eye term two", "iTerm2"),
            ("eye term", "iTerm2"),
            ("i term", "iTerm2"),
            ("eye turn", "iTerm2"),
            ("vivelle", "Vivaldi"),
            ("vivaldy", "Vivaldi"),
            ("vivalde", "Vivaldi"),
            ("ex code", "Xcode"),
            ("wing suit", "Wingsuit"),
            ("wings suit", "Wingsuit")
        ]
        var vocabTerms: [String] = []

        let hexSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("hex", isDirectory: true)
            ?? URL(fileURLWithPath: WingsuitConfig.expandTilde("~/Library/Application Support/hex"))

        let corrURL = hexSupport.appendingPathComponent("correction-pairs.json")
        if let data = try? Data(contentsOf: corrURL),
           let decoded = try? JSONDecoder().decode([HexCorrectionPairEntry].self, from: data) {
            for item in decoded {
                if let mis = item.misheard?.trimmingCharacters(in: .whitespacesAndNewlines),
                   let term = item.term?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !mis.isEmpty, !term.isEmpty {
                    pairs.append((mis.lowercased(), term))
                    vocabTerms.append(term)
                }
            }
        }

        let settingsURL = hexSupport.appendingPathComponent("settings.json")
        if let data = try? Data(contentsOf: settingsURL),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let vocabArr = obj["vocabulary"] as? [[String: Any]] {
            for entry in vocabArr {
                if let word = entry["word"] as? String ?? entry["term"] as? String, !word.isEmpty {
                    vocabTerms.append(word)
                }
            }
        }

        let sortedPairs = pairs.sorted { $0.misheard.count > $1.misheard.count }
        let immutableVocab = vocabTerms
        lock.withLock { state in
            state.correctionPairs = sortedPairs
            if !immutableVocab.isEmpty {
                state.dynamicVocabulary = Array(Set(state.dynamicVocabulary + immutableVocab)).sorted()
            }
        }
    }

    public func applyTranscriptCorrections(_ raw: String) -> String {
        let pairs = lock.withLock { $0.correctionPairs }
        var result = raw
        for pair in pairs {
            let escaped = NSRegularExpression.escapedPattern(for: pair.misheard)
            if let regex = try? NSRegularExpression(pattern: "\\b\(escaped)\\b", options: [.caseInsensitive]) {
                let range = NSRange(result.startIndex..<result.endIndex, in: result)
                result = regex.stringByReplacingMatches(in: result, range: range, withTemplate: pair.term)
            }
        }
        return result
    }

    public func isListeningEnabled() -> Bool {
        lock.withLock { $0.isListeningEnabled }
    }

    public func setListeningEnabled(_ enabled: Bool) {
        lock.withLock { $0.isListeningEnabled = enabled }
        stateStore.updateListening(enabled)
        eventBus.publish(.listeningToggled(enabled))
        if enabled {
            ioQueue.async { [weak self] in
                self?.startMicLevelMeterIfAuthorized()
            }
        } else {
            let engine = lock.withLock { state -> EngineBox in
                let e = state.audioEngine
                state.audioEngine = nil
                state.micFormat = nil
                state.isMicRunning = false
                state.hexPreRollSamples.removeAll(keepingCapacity: false)
                state.hexUtteranceSamples.removeAll(keepingCapacity: false)
                state.isRecordingHexUtterance = false
                return EngineBox(engine: e)
            }
            stopBuiltInSpeechRecognition()
            engine.engine?.stop()
            engine.engine?.inputNode.removeTap(onBus: 0)
            eventBus.publish(.audioLevelUpdated(0))
        }
        WingsuitLog.sensors.info("Listening toggled \(enabled ? "ON" : "OFF", privacy: .public)")
    }

    private struct EngineBox: @unchecked Sendable {
        let engine: AVAudioEngine?
    }

    public func start() {
        startTranscriptFileTail()
        startHexStreamIfAvailable()
        ioQueue.async { [weak self] in
            self?.startMicLevelMeterIfAuthorized()
        }
    }

    private struct StopResources: @unchecked Sendable {
        let tailSource: DispatchSourceFileSystemObject?
        let streamTask: Task<Void, Never>?
        let engine: AVAudioEngine?
    }

    public func stop() {
        let resources = lock.withLock { state -> StopResources in
            let r = StopResources(tailSource: state.tailSource, streamTask: state.hexStreamTask, engine: state.audioEngine)
            state.tailSource = nil
            state.tailFD = -1
            state.hexStreamTask = nil
            state.audioEngine = nil
            state.isMicRunning = false
            state.hexPreRollSamples.removeAll(keepingCapacity: false)
            state.hexUtteranceSamples.removeAll(keepingCapacity: false)
            state.isRecordingHexUtterance = false
            return r
        }
        stopBuiltInSpeechRecognition()
        resources.tailSource?.cancel()
        resources.streamTask?.cancel()
        resources.engine?.stop()
        resources.engine?.inputNode.removeTap(onBus: 0)
    }

    public func resetFSM() {
        lock.withLock { $0.fsm.reset() }
        eventBus.publish(.delimiterStateChanged(.idle))
    }

    /// Unified transcript ingestion entry point for Hex streams, JSONL tail, pill input, and tests.
    public func ingestTranscript(_ text: String, channel: AudioChannel = .mic, isFinal: Bool = true, bypassListeningGate: Bool = false) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        if !bypassListeningGate && !isListeningEnabled() {
            return
        }

        if !bypassListeningGate && isUserOverrideActive() {
            if Self.detectOverrideResume(trimmed) {
                setUserOverride(false, reason: "voice_resume")
            }
            return
        }

        let (mode, events, phase) = lock.withLock { state -> (ModeManifest?, [DelimiterEvent], DelimiterPhase) in
            let events = state.fsm.process(chunk: trimmed, isFinal: isFinal)
            return (state.activeMode, events, state.fsm.phase)
        }

        eventBus.publish(.delimiterStateChanged(phase))

        for event in events {
            switch event {
            case .started(let kind):
                let status: HUDStatus = (kind == .annotation) ? .listening : .speculating
                stateStore.updateHUDStatus(status)
                eventBus.publish(.hudStatusChanged(status))
            case .partial(let kind, let partialText):
                if kind == .command {
                    eventBus.publish(.transcriptPartial(text: partialText, channel: channel))
                }
            case .committed(let kind, let committedText):
                guard !committedText.isEmpty else { continue }
                let record = UtteranceRecord(channel: channel, text: committedText, kind: kind, isFinal: true)
                stateStore.appendUtterance(record)
                eventBus.publish(.transcriptCommitted(text: committedText, kind: kind, channel: channel, context: [:]))
            case .aborted:
                eventBus.publish(.hardAbortTriggered(reason: "spoken_stop_now"))
                setUserOverride(true, reason: "fsm_aborted")
            case .passthrough(let passthroughText):
                handlePassthrough(passthroughText, mode: mode, channel: channel, isFinal: isFinal)
            }
        }
    }

    private func handlePassthrough(_ text: String, mode: ModeManifest?, channel: AudioChannel, isFinal: Bool) {
        guard let mode else {
            if isFinal {
                let record = UtteranceRecord(channel: channel, text: text, kind: .command, isFinal: true)
                stateStore.appendUtterance(record)
                eventBus.publish(.transcriptCommitted(text: text, kind: .command, channel: channel, context: [:]))
            } else {
                eventBus.publish(.transcriptPartial(text: text, channel: channel))
            }
            return
        }

        switch mode.trigger.type {
        case .explicitDelimiters:
            // Explicit delimiter modes ignore speech outside delimiter blocks unless wake/chat isn't required.
            break
        case .hybridVadOrDelimiter:
            if isFinal {
                let record = UtteranceRecord(channel: channel, text: text, kind: .command, isFinal: true)
                stateStore.appendUtterance(record)
                eventBus.publish(.transcriptCommitted(text: text, kind: .command, channel: channel, context: [:]))
            } else {
                eventBus.publish(.transcriptPartial(text: text, channel: channel))
            }
        case .continuousWithWakeOrHotkey:
            let lower = text.lowercased()
            let wakePhrases = (mode.trigger.wakePhrases ?? []).map { $0.lowercased() }
            let isWake = wakePhrases.contains(where: { lower.contains($0) }) || channel == .systemAudio
            if isFinal {
                let kind: UtteranceKind = isWake ? .wakeup : .chat
                let record = UtteranceRecord(channel: channel, text: text, kind: kind, isFinal: true)
                stateStore.appendUtterance(record)
                eventBus.publish(.transcriptCommitted(text: text, kind: kind, channel: channel, context: [:]))
            } else {
                eventBus.publish(.transcriptPartial(text: text, channel: channel))
            }
        }
    }

    private func startMicLevelMeterIfAuthorized() {
        guard isListeningEnabled() else { return }
        let auth = AVCaptureDevice.authorizationStatus(for: .audio)
        guard auth == .authorized else { return }

        let alreadyRunning = lock.withLock { $0.isMicRunning }
        guard !alreadyRunning else { return }

        let engine = AVAudioEngine()
        let inputNode = engine.inputNode
        let format = inputNode.outputFormat(forBus: 0)
        guard format.channelCount > 0, format.sampleRate > 0 else {
            WingsuitLog.sensors.error("Invalid mic input format: ch=\(format.channelCount) sr=\(format.sampleRate)")
            return
        }

        let formatBox = FormatBox(format: format)
        lock.withLock { $0.micFormat = formatBox.format }
        WingsuitLog.sensors.notice("Mic format: sampleRate=\(Int(format.sampleRate)), channels=\(format.channelCount)")

        let bus = eventBus
        let bridgeLock = lock
        let transcribeQueue = hexTranscribeQueue
        let hasHex = Self.findHexBinaryPath() != nil
        bridgeLock.withLock { $0.hexBinaryAvailable = hasHex }
        let throttleState = OSAllocatedUnfairLock<(lastSent: Date, lastValue: Float)>(
            initialState: (.distantPast, -1)
        )
        startBuiltInSpeechRecognitionIfAuthorized()

        inputNode.installTap(onBus: 0, bufferSize: 2048, format: format) { [weak self] buffer, _ in
            guard let samples = buffer.floatChannelData?[0] else { return }
            let frameCount = Int(buffer.frameLength)
            guard frameCount > 0 else { return }
            var sum: Float = 0
            for i in 0..<frameCount {
                let s = samples[i]
                sum += s * s
            }
            let rms = sqrt(sum / Float(frameCount))
            let normalized = min(1.0, max(0.0, rms * 14.0))

            let ttsActive = bridgeLock.withLock { $0.isTTSPlaybackActive }
            if normalized >= (ttsActive ? 0.35 : 0.22) {
                let cb = bridgeLock.withLock { $0.onSpeechActivity }
                cb?()
            }

            let nowForBleed = Date()
            let (suppressForBleed, bleedTransition) = bridgeLock.withLock { state -> (Bool, Bool?) in
                let peakValid = nowForBleed.timeIntervalSince(state.lastSystemAudioPeakAt) <= 0.55
                let effectivePeak: Float = peakValid ? state.recentSystemAudioPeak : 0
                if !peakValid && state.recentSystemAudioPeak > 0 {
                    state.recentSystemAudioPeak = 0
                }
                let shouldSuppress = Self.shouldSuppressForSpeakerBleed(
                    micLevel: normalized,
                    systemPeak: effectivePeak,
                    enabled: state.suppressDuringSystemAudio
                )
                var transition: Bool?
                if shouldSuppress != state.isSystemAudioSuppressed {
                    state.isSystemAudioSuppressed = shouldSuppress
                    transition = shouldSuppress
                }
                if shouldSuppress {
                    state.speechCommitWorkItem?.cancel()
                    state.speechCommitWorkItem = nil
                    state.latestSpeechPartial = ""
                }
                return (shouldSuppress, transition)
            }

            if let bleedTransition {
                bus.publish(.systemAudioSuppressionChanged(bleedTransition))
            }

            let (duplexActive, duplexHandler, listeningNow, pttMode, pttPressed) = bridgeLock.withLock {
                ($0.liveDuplexActive, $0.onLiveDuplexPCM16k, $0.isListeningEnabled, $0.isPushToTalkMode, $0.isPushToTalkPressed)
            }
            let pttAllowsAudio = !pttMode || pttPressed

            if duplexActive && !suppressForBleed && listeningNow && pttAllowsAudio {
                let pcm16k = Self.downsampleBufferToPCM16kData(buffer)
                if !pcm16k.isEmpty {
                    duplexHandler?(pcm16k)
                }
            }

            if !ttsActive && !suppressForBleed && !duplexActive && pttAllowsAudio {
                let isHexVADMode = bridgeLock.withLock { state -> Bool in
                    state.sttEngine == .hexCLI && state.hexBinaryAvailable
                }
                let hexSamples: [Int16] = isHexVADMode ? Self.downsampleTo16kMonoPCM16(buffer) : []

                let utteranceToTranscribe: [Int16]? = bridgeLock.withLock { state in
                    if normalized < max(0.055, state.noiseFloorRMS * 1.8) {
                        state.noiseFloorRMS = state.noiseFloorRMS * 0.96 + normalized * 0.04
                    }
                    let speechActiveThreshold = max(0.065, state.noiseFloorRMS * 2.4)
                    let isActiveSpeech = normalized >= speechActiveThreshold
                    if isActiveSpeech {
                        state.lastVoiceActivityAt = nowForBleed
                    }

                    guard isHexVADMode, !hexSamples.isEmpty else { return nil }
                    state.hexPreRollSamples.append(contentsOf: hexSamples)
                    if state.hexPreRollSamples.count > 6400 {
                        state.hexPreRollSamples.removeFirst(state.hexPreRollSamples.count - 6400)
                    }

                    if pttMode && pttPressed {
                        if !state.isRecordingHexUtterance {
                            state.isRecordingHexUtterance = true
                            state.hexUtteranceSamples = state.hexPreRollSamples
                        } else {
                            state.hexUtteranceSamples.append(contentsOf: hexSamples)
                        }
                        state.hexSpeechLastActiveAt = nowForBleed
                        if state.hexUtteranceSamples.count >= 240_000 {
                            let captured = state.hexUtteranceSamples
                            state.hexUtteranceSamples.removeAll(keepingCapacity: false)
                            state.isRecordingHexUtterance = false
                            return captured
                        }
                        return nil
                    }

                    if isActiveSpeech {
                        if !state.isRecordingHexUtterance {
                            state.isRecordingHexUtterance = true
                            state.hexUtteranceSamples = state.hexPreRollSamples
                        } else {
                            state.hexUtteranceSamples.append(contentsOf: hexSamples)
                        }
                        state.hexSpeechLastActiveAt = nowForBleed
                        if state.hexUtteranceSamples.count >= 240_000 {
                            let captured = state.hexUtteranceSamples
                            state.hexUtteranceSamples.removeAll(keepingCapacity: false)
                            state.isRecordingHexUtterance = false
                            return captured
                        }
                    } else if state.isRecordingHexUtterance {
                        state.hexUtteranceSamples.append(contentsOf: hexSamples)
                        let silenceElapsed = nowForBleed.timeIntervalSince(state.hexSpeechLastActiveAt)
                        if silenceElapsed >= 0.55 || state.hexUtteranceSamples.count >= 240_000 {
                            let captured = state.hexUtteranceSamples
                            state.hexUtteranceSamples.removeAll(keepingCapacity: false)
                            state.isRecordingHexUtterance = false
                            if captured.count >= 4000 {
                                return captured
                            }
                        }
                    }
                    return nil
                }

                if let captured = utteranceToTranscribe {
                    transcribeQueue.async { [weak self] in
                        self?.transcribeSamplesWithHex(captured)
                    }
                }

                let reqBox = bridgeLock.withLock { state -> SpeechTapState in
                    SpeechTapState(
                        request: state.speechRequest,
                        converter: state.speechConverter,
                        targetFormat: state.speechTargetFormat
                    )
                }
                if let activeRequest = reqBox.request {
                    Self.appendConvertedBuffer(
                        buffer,
                        to: activeRequest,
                        converter: reqBox.converter,
                        targetFormat: reqBox.targetFormat
                    )
                }
            } else {
                bridgeLock.withLock { state in
                    state.isRecordingHexUtterance = false
                    state.hexUtteranceSamples.removeAll(keepingCapacity: false)
                    state.hexPreRollSamples.removeAll(keepingCapacity: false)
                }
            }

            let now = Date()
            let shouldSend = throttleState.withLock { state -> Bool in
                guard now.timeIntervalSince(state.lastSent) >= 0.05 else { return false }
                guard abs(normalized - state.lastValue) >= 0.015 || (normalized < 0.01 && state.lastValue >= 0.01) else {
                    return false
                }
                state.lastSent = now
                state.lastValue = normalized
                return true
            }
            if shouldSend {
                bus.publish(.audioLevelUpdated(normalized))
            }
        }

        do {
            try engine.start()
            lock.withLock { state in
                state.audioEngine = engine
                state.isMicRunning = true
            }
            WingsuitLog.sensors.notice("Mic audio + built-in speech pipeline started (speechAuth=\(SFSpeechRecognizer.authorizationStatus().rawValue))")
        } catch {
            stopBuiltInSpeechRecognition()
            inputNode.removeTap(onBus: 0)
            WingsuitLog.sensors.error("Failed to start AVAudioEngine mic meter: \(error.localizedDescription, privacy: .public)")
        }
    }

    private static func appendConvertedBuffer(
        _ inputBuffer: AVAudioPCMBuffer,
        to request: SFSpeechAudioBufferRecognitionRequest,
        converter: AVAudioConverter?,
        targetFormat: AVAudioFormat?
    ) {
        guard let converter, let targetFormat, inputBuffer.format != targetFormat else {
            request.append(inputBuffer)
            return
        }

        let ratio = targetFormat.sampleRate / max(1.0, inputBuffer.format.sampleRate)
        let capacity = AVAudioFrameCount(max(256, ceil(Double(inputBuffer.frameLength) * ratio) + 64))
        guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else {
            request.append(inputBuffer)
            return
        }

        let inputState = OSAllocatedUnfairLock<Bool>(initialState: false)
        var convertError: NSError?
        let box = PCMBufferBox(buffer: inputBuffer)
        let status = converter.convert(to: outputBuffer, error: &convertError) { _, outStatus in
            let alreadyProvided = inputState.withLock { provided -> Bool in
                if provided { return true }
                provided = true
                return false
            }
            if alreadyProvided {
                outStatus.pointee = .noDataNow
                return nil
            }
            outStatus.pointee = .haveData
            return box.buffer
        }
        if status != .error, outputBuffer.frameLength > 0 {
            request.append(outputBuffer)
        }
    }

    private func startBuiltInSpeechRecognitionIfAuthorized() {
        guard isListeningEnabled() else { return }
        let (hexActive, selectedEngine, hasHex) = lock.withLock { ($0.hexStreamConnected, $0.sttEngine, $0.hexBinaryAvailable) }
        guard !hexActive else { return }
        if selectedEngine == .hexCLI && hasHex {
            WingsuitLog.sensors.notice("Hex Parakeet STT active via VAD + hex transcribe")
            return
        }
        if selectedEngine == .hexCLI {
            WingsuitLog.sensors.warning("Hex CLI binary not found; falling back to Apple Speech")
        }

        let authStatus = SFSpeechRecognizer.authorizationStatus()
        if authStatus == .notDetermined {
            let shouldAsk = lock.withLock { state -> Bool in
                guard !state.didRequestSpeechAuth else { return false }
                state.didRequestSpeechAuth = true
                return true
            }
            if shouldAsk {
                Self.requestSpeechAuthorization { [weak self] granted in
                    if granted {
                        self?.ioQueue.async { [weak self] in
                            self?.startBuiltInSpeechRecognitionIfAuthorized()
                        }
                    }
                }
            }
            return
        }
        guard authStatus == .authorized else { return }

        let alreadyRunning = lock.withLock { $0.speechTask != nil }
        guard !alreadyRunning else { return }

        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US")) ?? SFSpeechRecognizer(),
              recognizer.isAvailable else {
            WingsuitLog.sensors.error("SFSpeechRecognizer unavailable")
            return
        }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.taskHint = .dictation
        request.shouldReportPartialResults = true
        if recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
        }
        let dynamicVocab = lock.withLock { $0.dynamicVocabulary }
        let coreStrings = [
            "Wingsuit", "Hey Wingsuit", "OK Wingsuit", "Ask Wingsuit",
            "iTerm2", "iTerm", "Vivaldi", "Safari", "Arc", "Finder", "Xcode",
            "Terminal", "Ghostty", "Cursor", "Visual Studio Code", "Obsidian", "Slack",
            "Codex", "Hermes", "OpenCode", "Claude",
            "focus", "switch to", "switch back", "tab", "tab one", "tab two", "tab three",
            "next tab", "previous tab", "scroll up", "scroll down", "highlight", "stop listening",
            "default browser", "the browser", "last application", "previous window",
            "start command", "begin command", "end command", "execute command", "execute",
            "cancel", "cancel command", "scratch that", "never mind",
            "stand down", "my controls", "your controls", "wingsuit resume", "autopilot on"
        ]
        let combinedVocab = Array(Set(coreStrings + dynamicVocab)).sorted()
        request.contextualStrings = Array(combinedVocab.prefix(250))

        let micFmt = lock.withLock { FormatBox(format: $0.micFormat) }.format
        let desiredFormat = request.nativeAudioFormat
        let converter = micFmt.flatMap { AVAudioConverter(from: $0, to: desiredFormat) }

        let reqBox = SpeechRequestBox(
            request: request,
            recognizer: recognizer,
            converter: converter,
            targetFormat: desiredFormat
        )
        lock.withLock { state in
            state.speechRecognizer = reqBox.recognizer
            state.speechRequest = reqBox.request
            state.speechConverter = reqBox.converter
            state.speechTargetFormat = reqBox.targetFormat
            state.latestSpeechPartial = ""
        }

        let task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            guard let self else { return }
            if let result {
                let rawTranscript = result.bestTranscription.formattedString
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let transcript = self.applyTranscriptCorrections(rawTranscript)
                if !transcript.isEmpty {
                    let (suppressed, overrideActive, fsmPhase) = self.lock.withLock {
                        ($0.isSystemAudioSuppressed, $0.isUserOverrideActive, $0.fsm.phase)
                    }
                    if suppressed { return }

                    if overrideActive {
                        if Self.detectOverrideResume(transcript) {
                            WingsuitLog.sensors.notice("Voice resume from User Override: '\(transcript, privacy: .public)'")
                            self.lock.withLock { state in
                                state.speechCommitWorkItem?.cancel()
                                state.speechCommitWorkItem = nil
                                state.latestSpeechPartial = ""
                            }
                            self.setUserOverride(false, reason: "voice_resume")
                            self.stopBuiltInSpeechRecognition()
                            if self.isListeningEnabled() {
                                self.ioQueue.asyncAfter(deadline: .now() + .milliseconds(120)) { [weak self] in
                                    self?.startBuiltInSpeechRecognitionIfAuthorized()
                                }
                            }
                        }
                        return
                    }

                    let isChanged = self.lock.withLock { state -> Bool in
                        let changed = state.latestSpeechPartial != transcript
                        if changed {
                            state.latestSpeechPartial = transcript
                            state.lastPartialUpdatedAt = Date()
                        }
                        return changed
                    }
                    let isDelimited = fsmPhase != .idle || Self.startsWithCommandStartDelimiter(transcript)
                    if let emergency = Self.detectEmergencyStop(transcript, isRecordingDelimited: isDelimited) {
                        WingsuitLog.sensors.notice("Instant emergency stop detected in partial: '\(transcript, privacy: .public)'")
                        self.lock.withLock { state in
                            state.speechCommitWorkItem?.cancel()
                            state.speechCommitWorkItem = nil
                            state.latestSpeechPartial = ""
                            state.fsm.reset()
                        }
                        self.eventBus.publish(.delimiterStateChanged(.idle))
                        self.eventBus.publish(.predictivePreviewChanged(nil))
                        self.eventBus.publish(.hardAbortTriggered(reason: emergency == .abortAndMute ? "spoken_emergency_stop" : "spoken_override"))
                        if emergency == .abortAndMute {
                            self.setListeningEnabled(false)
                        } else {
                            self.setUserOverride(true, reason: "spoken_override")
                            self.stopBuiltInSpeechRecognition()
                            if self.isListeningEnabled() {
                                self.ioQueue.asyncAfter(deadline: .now() + .milliseconds(120)) { [weak self] in
                                    self?.startBuiltInSpeechRecognitionIfAuthorized()
                                }
                            }
                        }
                        return
                    }

                    if isDelimited && Self.containsCommandEndDelimiter(transcript) {
                        WingsuitLog.sensors.notice("End-command delimiter detected; committing immediately: '\(transcript, privacy: .public)'")
                        self.commitPendingSpeechTranscript()
                        self.stopBuiltInSpeechRecognition()
                        if self.isListeningEnabled() {
                            self.ioQueue.asyncAfter(deadline: .now() + .milliseconds(80)) { [weak self] in
                                self?.startBuiltInSpeechRecognitionIfAuthorized()
                            }
                        }
                        return
                    }

                    if result.isFinal {
                        WingsuitLog.sensors.notice("Speech final: \(transcript, privacy: .public)")
                        self.commitPendingSpeechTranscript()
                    } else if isChanged {
                        WingsuitLog.sensors.notice("Speech partial: \(transcript, privacy: .public)")
                        self.handleBuiltInSpeechPartial(transcript)
                        self.scheduleSpeechSilenceCommit(for: transcript)
                    }
                }
            }

            if let error {
                let nsErr = error as NSError
                // Ignore routine cancellation / end-of-speech recycle codes
                if !(nsErr.domain == "kAFAssistantErrorDomain" && (nsErr.code == 216 || nsErr.code == 203 || nsErr.code == 1110)) {
                    WingsuitLog.sensors.error("Speech recognition error (\(nsErr.domain, privacy: .public) \(nsErr.code)): \(error.localizedDescription, privacy: .public)")
                }
            }

            if error != nil || (result?.isFinal ?? false) {
                self.commitPendingSpeechTranscript()
                self.stopBuiltInSpeechRecognition()
                if self.isListeningEnabled() {
                    self.ioQueue.asyncAfter(deadline: .now() + .milliseconds(250)) { [weak self] in
                        self?.startBuiltInSpeechRecognitionIfAuthorized()
                    }
                }
            }
        }

        let taskBox = SpeechTaskBox(task: task)
        lock.withLock { state in
            state.speechTask = taskBox.task
        }
        WingsuitLog.sensors.notice("Started on-device Apple Speech recognition fallback (onDevice=\(recognizer.supportsOnDeviceRecognition), targetSR=\(Int(desiredFormat.sampleRate)), ch=\(desiredFormat.channelCount))")
    }

    private func handleBuiltInSpeechPartial(_ partial: String) {
        let phase = lock.withLock { $0.fsm.phase }
        let isRecording = phase != .idle || Self.startsWithCommandStartDelimiter(partial)
        if isRecording {
            eventBus.publish(.predictivePreviewChanged("⏺ Recording… say 'execute' or 'cancel'"))
            return
        }
        eventBus.publish(.transcriptPartial(text: partial, channel: .mic))
    }

    private func scheduleSpeechSilenceCommit(for partial: String = "") {
        lock.withLock { state in
            if state.lastPartialUpdatedAt == .distantPast {
                state.lastPartialUpdatedAt = Date()
            }
            if state.lastVoiceActivityAt == .distantPast {
                state.lastVoiceActivityAt = Date()
            }
        }
        scheduleSpeechCommitCheck()
    }

    private func scheduleSpeechCommitCheck() {
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let now = Date()
            let (partial, msVoice, msText) = self.lock.withLock { state -> (String, Double, Double) in
                let msV = now.timeIntervalSince(state.lastVoiceActivityAt) * 1000.0
                let msT = now.timeIntervalSince(state.lastPartialUpdatedAt) * 1000.0
                return (state.latestSpeechPartial, msV, msT)
            }
            guard !partial.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }

            if Self.shouldCommitUtterance(
                partial: partial,
                msSinceLastVoice: msVoice,
                msSinceLastTextChange: msText
            ) {
                self.commitPendingSpeechTranscript()
                self.stopBuiltInSpeechRecognition()
                if self.isListeningEnabled() {
                    self.ioQueue.asyncAfter(deadline: .now() + .milliseconds(80)) { [weak self] in
                        self?.startBuiltInSpeechRecognitionIfAuthorized()
                    }
                }
            } else {
                self.scheduleSpeechCommitCheck()
            }
        }
        let workBox = SpeechWorkBox(work: work)
        lock.withLock { state in
            state.speechCommitWorkItem?.cancel()
            state.speechCommitWorkItem = workBox.work
        }
        ioQueue.asyncAfter(deadline: .now() + .milliseconds(100), execute: work)
    }

    // MARK: - Hex CLI (VAD-segmented `hex transcribe --json`)

    public static func findHexBinaryPath() -> String? {
        let candidates = [
            "/opt/homebrew/bin/hex",
            "/usr/local/bin/hex",
            "/Applications/Hex.app/Contents/MacOS/hex"
        ]
        return candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) })
    }

    public static func encodeWAV16kMono(samples: [Int16]) -> Data {
        let dataSize = UInt32(samples.count * 2)
        let chunkSize = 36 &+ dataSize
        var wav = Data(capacity: 44 + Int(dataSize))
        wav.append(contentsOf: "RIFF".utf8)
        wav.appendUInt32LE(chunkSize)
        wav.append(contentsOf: "WAVE".utf8)
        wav.append(contentsOf: "fmt ".utf8)
        wav.appendUInt32LE(16)      // PCM header size
        wav.appendUInt16LE(1)       // Linear PCM
        wav.appendUInt16LE(1)       // Mono
        wav.appendUInt32LE(16_000)  // Sample rate
        wav.appendUInt32LE(32_000)  // Byte rate
        wav.appendUInt16LE(2)       // Block align
        wav.appendUInt16LE(16)      // Bits per sample
        wav.append(contentsOf: "data".utf8)
        wav.appendUInt32LE(dataSize)
        samples.withUnsafeBufferPointer { buf in
            for sample in buf {
                var le = sample.littleEndian
                withUnsafeBytes(of: &le) { wav.append(contentsOf: $0) }
            }
        }
        return wav
    }

    public static func parseHexTranscribeJSON(_ data: Data) -> String? {
        struct Reply: Decodable {
            let status: String?
            let text: String?
        }
        guard let decoded = try? JSONDecoder().decode(Reply.self, from: data),
              decoded.status == "transcript",
              let text = decoded.text?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else {
            return nil
        }
        return text
    }

    /// Resamples mono Float32 PCM at `sourceSampleRate` into 16 kHz signed little-endian Int16 PCM `Data`.
    public static func downsampleFloatToPCM16k(samples: [Float], sourceSampleRate: Double) -> Data {
        guard !samples.isEmpty, sourceSampleRate > 0 else { return Data() }
        return samples.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return Data() }
            let pcm = downsampleFloatPointerTo16kMonoInt16(base, count: buf.count, sampleRate: sourceSampleRate)
            var out = Data(capacity: pcm.count * 2)
            for s in pcm {
                out.appendUInt16LE(UInt16(bitPattern: s))
            }
            return out
        }
    }

    private static func downsampleBufferToPCM16kData(_ buffer: AVAudioPCMBuffer) -> Data {
        let pcm = downsampleTo16kMonoPCM16(buffer)
        guard !pcm.isEmpty else { return Data() }
        var out = Data(capacity: pcm.count * 2)
        for s in pcm {
            out.appendUInt16LE(UInt16(bitPattern: s))
        }
        return out
    }

    private static func downsampleTo16kMonoPCM16(_ buffer: AVAudioPCMBuffer) -> [Int16] {
        guard let floatData = buffer.floatChannelData?[0] else { return [] }
        let inputCount = Int(buffer.frameLength)
        let inputRate = buffer.format.sampleRate
        return downsampleFloatPointerTo16kMonoInt16(floatData, count: inputCount, sampleRate: inputRate)
    }

    private static func downsampleFloatPointerTo16kMonoInt16(
        _ floatData: UnsafePointer<Float>,
        count inputCount: Int,
        sampleRate inputRate: Double
    ) -> [Int16] {
        guard inputCount > 0, inputRate > 0 else { return [] }

        if abs(inputRate - 16_000.0) < 1.0 {
            var out = [Int16]()
            out.reserveCapacity(inputCount)
            for i in 0..<inputCount {
                let clamped = max(-1.0 as Float, min(1.0 as Float, floatData[i]))
                out.append(Int16(clamped * 32767.0))
            }
            return out
        }

        let step = inputRate / 16_000.0
        let outputCount = max(1, Int(Double(inputCount) / step))
        var out = [Int16]()
        out.reserveCapacity(outputCount)
        var pos = 0.0
        for _ in 0..<outputCount {
            let i0 = min(inputCount - 1, Int(pos))
            let i1 = min(inputCount - 1, i0 + 1)
            let frac = Float(pos - Double(i0))
            let sample = floatData[i0] + (floatData[i1] - floatData[i0]) * frac
            let clamped = max(-1.0 as Float, min(1.0 as Float, sample))
            out.append(Int16(clamped * 32767.0))
            pos += step
        }
        return out
    }

    private func transcribeSamplesWithHex(_ samples: [Int16]) {
        guard isListeningEnabled(), !samples.isEmpty else { return }
        guard let hexPath = Self.findHexBinaryPath() else { return }

        let started = Date()
        let wavData = Self.encodeWAV16kMono(samples: samples)
        let tmpURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("wingsuit-hex-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: tmpURL) }

        do {
            try wavData.write(to: tmpURL, options: .atomic)
        } catch {
            WingsuitLog.sensors.error("Failed writing temporary WAV for Hex: \(error.localizedDescription, privacy: .public)")
            return
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: hexPath)
        proc.arguments = ["transcribe", "--json", tmpURL.path]
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        do {
            try proc.run()
            let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            let elapsedMs = Int(Date().timeIntervalSince(started) * 1000.0)

            if proc.terminationStatus == 0, let rawText = Self.parseHexTranscribeJSON(outData) {
                let text = applyTranscriptCorrections(rawText)
                guard !text.isEmpty else { return }
                WingsuitLog.sensors.notice("Hex Parakeet (\(elapsedMs)ms): '\(text, privacy: .public)'")
                if isUserOverrideActive() {
                    if Self.detectOverrideResume(text) {
                        setUserOverride(false, reason: "hex_transcribe_resume")
                    }
                    return
                }
                if let emergency = Self.detectEmergencyStop(text) {
                    eventBus.publish(.hardAbortTriggered(reason: "hex_transcribe_stop"))
                    if emergency == .abortAndMute {
                        setListeningEnabled(false)
                    } else {
                        setUserOverride(true, reason: "hex_transcribe_override")
                    }
                    return
                }
                ingestTranscript(text, channel: .mic, isFinal: true)
            } else if proc.terminationStatus != 0 && proc.terminationStatus != 4 {
                let errStr = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                WingsuitLog.sensors.error("hex transcribe exited \(proc.terminationStatus): \(errStr, privacy: .public)")
            }
        } catch {
            WingsuitLog.sensors.error("Failed running hex transcribe: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func commitPendingSpeechTranscript() {
        let pending = lock.withLock { state -> String in
            state.speechCommitWorkItem?.cancel()
            state.speechCommitWorkItem = nil
            let text = state.latestSpeechPartial.trimmingCharacters(in: .whitespacesAndNewlines)
            state.latestSpeechPartial = ""
            return text
        }
        guard !pending.isEmpty else { return }
        WingsuitLog.sensors.notice("Committed built-in speech utterance: \(pending, privacy: .public)")
        ingestTranscript(pending, channel: .mic, isFinal: true)
    }

    private func stopBuiltInSpeechRecognition() {
        let box = lock.withLock { state -> SpeechTeardownBox in
            state.speechCommitWorkItem?.cancel()
            state.speechCommitWorkItem = nil
            state.latestSpeechPartial = ""
            let b = SpeechTeardownBox(request: state.speechRequest, task: state.speechTask)
            state.speechRequest = nil
            state.speechTask = nil
            state.speechRecognizer = nil
            state.speechConverter = nil
            state.speechTargetFormat = nil
            return b
        }
        box.request?.endAudio()
        box.task?.cancel()
    }

    private struct FormatBox: @unchecked Sendable {
        let format: AVAudioFormat?
    }

    private struct PCMBufferBox: @unchecked Sendable {
        let buffer: AVAudioPCMBuffer
    }

    private struct SpeechTapState: @unchecked Sendable {
        let request: SFSpeechAudioBufferRecognitionRequest?
        let converter: AVAudioConverter?
        let targetFormat: AVAudioFormat?
    }

    private struct SpeechRequestBox: @unchecked Sendable {
        let request: SFSpeechAudioBufferRecognitionRequest
        let recognizer: SFSpeechRecognizer
        let converter: AVAudioConverter?
        let targetFormat: AVAudioFormat
    }

    private struct SpeechTaskBox: @unchecked Sendable {
        let task: SFSpeechRecognitionTask?
    }

    private struct SpeechWorkBox: @unchecked Sendable {
        let work: DispatchWorkItem
    }

    private struct SpeechTeardownBox: @unchecked Sendable {
        let request: SFSpeechAudioBufferRecognitionRequest?
        let task: SFSpeechRecognitionTask?
    }

    private func startTranscriptFileTail() {
        let dir = transcriptFileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: transcriptFileURL.path) {
            FileManager.default.createFile(atPath: transcriptFileURL.path, contents: nil)
        }

        let fd = open(transcriptFileURL.path, O_RDONLY | O_EVTONLY)
        guard fd >= 0 else { return }

        var st = stat()
        let initialOffset: UInt64 = (fstat(fd, &st) == 0 && st.st_size > 0) ? UInt64(st.st_size) : 0

        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .extend, .rename, .delete],
            queue: ioQueue
        )

        source.setEventHandler { [weak self] in
            self?.readAppendedTranscriptLines()
        }
        source.setCancelHandler {
            close(fd)
        }

        lock.withLock { state in
            state.tailSource?.cancel()
            state.tailFD = fd
            state.tailFileOffset = initialOffset
            state.tailSource = source
        }
        source.resume()
    }

    private func readAppendedTranscriptLines() {
        let offset = lock.withLock { $0.tailFileOffset }
        guard let handle = try? FileHandle(forReadingFrom: transcriptFileURL) else { return }
        defer { try? handle.close() }

        let endOffset = (try? handle.seekToEnd()) ?? 0
        let readStart = offset <= endOffset ? offset : 0
        try? handle.seek(toOffset: readStart)
        guard let data = try? handle.readToEnd(), !data.isEmpty else { return }

        lock.withLock { $0.tailFileOffset = readStart + UInt64(data.count) }
        guard let text = String(data: data, encoding: .utf8) else { return }

        for line in text.split(whereSeparator: \.isNewline) {
            let lineStr = String(line).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !lineStr.isEmpty else { continue }
            if let lineData = lineStr.data(using: .utf8),
               let parsed = try? JSONDecoder().decode(HexTranscriptLine.self, from: lineData) {
                let channel: AudioChannel = (parsed.channel == "system_audio") ? .systemAudio : .mic
                ingestTranscript(parsed.text, channel: channel, isFinal: parsed.final ?? true)
            } else {
                ingestTranscript(lineStr, channel: .mic, isFinal: true)
            }
        }
    }

    private func startHexStreamIfAvailable() {
        guard let discovery = HexLocalAPIDiscovery.load(from: hexDiscoveryURL) else { return }
        let task = Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            await self.connectHexCapabilitiesAndEvents(discovery: discovery)
        }
        lock.withLock { state in
            state.hexStreamTask?.cancel()
            state.hexStreamTask = task
        }
    }

    private func connectHexCapabilitiesAndEvents(discovery: HexLocalAPIDiscovery) async {
        guard let capURL = URL(string: "http://127.0.0.1:\(discovery.port)/capabilities") else { return }
        var capReq = URLRequest(url: capURL)
        capReq.timeoutInterval = 2.0
        capReq.setValue("Bearer \(discovery.token)", forHTTPHeaderField: "Authorization")

        guard let (_, resp) = try? await urlSession.data(for: capReq),
              let http = resp as? HTTPURLResponse,
              http.statusCode == 200 else {
            return
        }

        // Subscribe to passive Hex global transcript events if exposed, without seizing exclusive mic streams when idle.
        guard let eventsURL = URL(string: "http://127.0.0.1:\(discovery.port)/events") else { return }
        var sseReq = URLRequest(url: eventsURL)
        sseReq.setValue("Bearer \(discovery.token)", forHTTPHeaderField: "Authorization")
        sseReq.setValue("text/event-stream", forHTTPHeaderField: "Accept")

        do {
            let (bytes, response) = try await urlSession.bytes(for: sseReq)
            guard let sseHTTP = response as? HTTPURLResponse, (200...299).contains(sseHTTP.statusCode) else { return }
            lock.withLock { $0.hexStreamConnected = true }
            stopBuiltInSpeechRecognition()
            for try await line in bytes.lines {
                if Task.isCancelled { break }
                if line.hasPrefix("data:") {
                    let payload = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
                    if let data = payload.data(using: .utf8),
                       let parsed = try? JSONDecoder().decode(HexTranscriptLine.self, from: data) {
                        let channel: AudioChannel = (parsed.channel == "system_audio") ? .systemAudio : .mic
                        ingestTranscript(parsed.text, channel: channel, isFinal: parsed.final ?? true)
                    }
                }
            }
        } catch {
            // Hex global /events SSE is optional; local transcript JSONL tail & direct input remain active.
        }
    }
}

private extension Data {
    mutating func appendUInt16LE(_ value: UInt16) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }

    mutating func appendUInt32LE(_ value: UInt32) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }
}
