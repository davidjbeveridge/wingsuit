import Foundation
import WingsuitCore
import WingsuitKernel

// MARK: - Typed Decoder-Free Judgment Primitives

public struct NoulAnswer: Sendable, Equatable {
    public let statement: String
    public let probabilityTrue: Double

    public init(statement: String, probabilityTrue: Double) {
        self.statement = statement
        self.probabilityTrue = max(0.0, min(1.0, probabilityTrue))
    }
}

public struct ChoiceAnswer: Sendable, Equatable {
    public let selectedOption: String
    public let probabilities: [String: Double]
    public let isSettled: Bool

    public init(selectedOption: String, probabilities: [String: Double], isSettled: Bool = true) {
        self.selectedOption = selectedOption
        self.probabilities = probabilities
        self.isSettled = isSettled
    }
}

public struct BoxAnswer: Sendable, Equatable {
    public let presentProbability: Double
    public let rect: NormalizedRect?

    public init(presentProbability: Double, rect: NormalizedRect?) {
        self.presentProbability = max(0.0, min(1.0, presentProbability))
        self.rect = rect
    }
}

/// Protocol implemented by TypeSafe Jev, Gemini Decision 2 / Structured LLM judge, or Deterministic local scorer.
public protocol JudgmentProvider: Sendable {
    var name: String { get }

    func noul(
        statement: String,
        trueCriterion: String,
        falseCriterion: String,
        state: [String: String]
    ) async -> NoulAnswer

    func choice(
        question: String,
        options: [String: String],
        state: [String: String]
    ) async -> ChoiceAnswer

    func box(
        query: String,
        frameJPEG: Data?,
        world: WorldState
    ) async -> BoxAnswer
}

// MARK: - 1. Native TypeSafe Jev Decision Model Client

public final class TypeSafeJevJudgmentProvider: JudgmentProvider, @unchecked Sendable {
    public let name = "typesafe_jev"
    private let apiKeyProvider: @Sendable () -> String?
    private let urlSession: URLSession
    private let fallback: any JudgmentProvider

    public init(
        apiKeyProvider: @escaping @Sendable () -> String? = { ProcessInfo.processInfo.environment["TYPESAFE_API_KEY"] },
        urlSession: URLSession = .shared,
        fallback: any JudgmentProvider = DeterministicJudgmentProvider()
    ) {
        self.apiKeyProvider = apiKeyProvider
        self.urlSession = urlSession
        self.fallback = fallback
    }

    public func noul(
        statement: String,
        trueCriterion: String,
        falseCriterion: String,
        state: [String: String]
    ) async -> NoulAnswer {
        guard let apiKey = apiKeyProvider(), !apiKey.isEmpty,
              let url = URL(string: "https://api.typesafe.ai/v1/ask") else {
            return await fallback.noul(statement: statement, trueCriterion: trueCriterion, falseCriterion: falseCriterion, state: state)
        }

        let payload: [String: Any] = [
            "state": state,
            "questions": [
                [
                    "id": "q1",
                    "type": "noul",
                    "question": statement,
                    "criteria": ["true": trueCriterion, "false": falseCriterion]
                ]
            ]
        ]

        if let data = await sendAsk(url: url, apiKey: apiKey, payload: payload),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let answers = obj["answers"] as? [String: Any],
           let q1 = answers["q1"] as? [String: Any],
           let p = (q1["probability"] as? Double) ?? (q1["p"] as? Double) {
            return NoulAnswer(statement: statement, probabilityTrue: p)
        }

        return await fallback.noul(statement: statement, trueCriterion: trueCriterion, falseCriterion: falseCriterion, state: state)
    }

    public func choice(
        question: String,
        options: [String: String],
        state: [String: String]
    ) async -> ChoiceAnswer {
        guard let apiKey = apiKeyProvider(), !apiKey.isEmpty,
              let url = URL(string: "https://api.typesafe.ai/v1/ask") else {
            return await fallback.choice(question: question, options: options, state: state)
        }

        let payload: [String: Any] = [
            "state": state,
            "questions": [
                [
                    "id": "q1",
                    "type": "choice",
                    "question": question,
                    "options": options
                ]
            ]
        ]

        if let data = await sendAsk(url: url, apiKey: apiKey, payload: payload),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let answers = obj["answers"] as? [String: Any],
           let q1 = answers["q1"] as? [String: Any],
           let probs = q1["probabilities"] as? [String: Double],
           let top = probs.max(by: { $0.value < $1.value }) {
            return ChoiceAnswer(selectedOption: top.key, probabilities: probs, isSettled: top.value >= 0.55)
        }

        return await fallback.choice(question: question, options: options, state: state)
    }

    public func box(query: String, frameJPEG: Data?, world: WorldState) async -> BoxAnswer {
        guard let apiKey = apiKeyProvider(), !apiKey.isEmpty,
              let frameJPEG,
              let url = URL(string: "https://api.typesafe.ai/v1/ask") else {
            return await fallback.box(query: query, frameJPEG: frameJPEG, world: world)
        }

        let b64 = frameJPEG.base64EncodedString()
        let payload: [String: Any] = [
            "state": ["screen": "data:image/jpeg;base64,\(b64)"],
            "questions": [
                ["id": "present", "type": "noul", "question": "Is \(query) visible in `screen`?"],
                ["id": "loc", "type": "box", "question": "Where is \(query) in `screen`?"]
            ]
        ]

        if let data = await sendAsk(url: url, apiKey: apiKey, payload: payload),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let answers = obj["answers"] as? [String: Any],
           let present = answers["present"] as? [String: Any],
           let loc = answers["loc"] as? [String: Any],
           let p = (present["probability"] as? Double) ?? (present["p"] as? Double),
           let box = loc["box"] as? [String: Double],
           let x = box["x"], let y = box["y"], let w = box["width"] ?? box["w"], let h = box["height"] ?? box["h"] {
            let norm = NormalizedRect(x: Int(x * 1000), y: Int(y * 1000), width: Int(w * 1000), height: Int(h * 1000))
            return BoxAnswer(presentProbability: p, rect: norm)
        }

        return await fallback.box(query: query, frameJPEG: frameJPEG, world: world)
    }

    private func sendAsk(url: URL, apiKey: String, payload: [String: Any]) async -> Data? {
        guard let body = try? JSONSerialization.data(withJSONObject: payload) else { return nil }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 3.0
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        req.httpBody = body
        guard let (data, resp) = try? await urlSession.data(for: req),
              let http = resp as? HTTPURLResponse,
              (200...299).contains(http.statusCode) else {
            return nil
        }
        return data
    }
}

// MARK: - 2. Structured LLM Judgment Adapter (Gemini / OpenAI / OpenRouter / Local MLX)

public final class StructuredLLMJudgmentProvider: JudgmentProvider, @unchecked Sendable {
    public let name = "structured_llm_judge"
    private let providerManager: ProviderManager?
    private let transport: ProviderCompletionTransport
    private let fallback: any JudgmentProvider

    public init(
        providerManager: ProviderManager?,
        transport: ProviderCompletionTransport? = nil,
        fallback: any JudgmentProvider = DeterministicJudgmentProvider()
    ) {
        self.providerManager = providerManager
        self.transport = transport ?? ProviderCompletionTransport(providerManager: providerManager)
        self.fallback = fallback
    }

    public func noul(
        statement: String,
        trueCriterion: String,
        falseCriterion: String,
        state: [String: String]
    ) async -> NoulAnswer {
        guard let profile = resolvedJudgeProfile() else {
            return await fallback.noul(statement: statement, trueCriterion: trueCriterion, falseCriterion: falseCriterion, state: state)
        }

        let sys = "Evaluate a single boolean judgment cleanly. Output JSON ONLY: {\"probability_true\": 0.0_to_1.0}."
        let user = "State: \(state)\nQuestion: \(statement)\nTrue if: \(trueCriterion)\nFalse if: \(falseCriterion)"
        if let raw = try? await transport.complete(ProviderCompletionRequest(systemPrompt: sys, userPrompt: user, maxTokens: 60), profile: profile, role: .system1),
           let data = ProviderCompletionTransport.stripCodeFences(raw).data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let p = obj["probability_true"] as? Double {
            return NoulAnswer(statement: statement, probabilityTrue: p)
        }
        return await fallback.noul(statement: statement, trueCriterion: trueCriterion, falseCriterion: falseCriterion, state: state)
    }

    public func choice(
        question: String,
        options: [String: String],
        state: [String: String]
    ) async -> ChoiceAnswer {
        guard let profile = resolvedJudgeProfile() else {
            return await fallback.choice(question: question, options: options, state: state)
        }

        let sys = "Pick the best option key from the provided dictionary. Output JSON ONLY: {\"selected\": \"option_key\", \"confidence\": 0.0_to_1.0}."
        let optsDesc = options.map { "\($0.key): \($0.value)" }.joined(separator: "\n")
        let user = "State: \(state)\nQuestion: \(question)\nOptions:\n\(optsDesc)"
        if let raw = try? await transport.complete(ProviderCompletionRequest(systemPrompt: sys, userPrompt: user, maxTokens: 80), profile: profile, role: .system1),
           let data = ProviderCompletionTransport.stripCodeFences(raw).data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let selected = obj["selected"] as? String,
           options.keys.contains(selected) {
            let conf = max(0.0, min(1.0, (obj["confidence"] as? Double) ?? 0.85))
            return ChoiceAnswer(selectedOption: selected, probabilities: [selected: conf], isSettled: conf >= 0.55)
        }
        return await fallback.choice(question: question, options: options, state: state)
    }

    public func box(query: String, frameJPEG: Data?, world: WorldState) async -> BoxAnswer {
        guard let profile = resolvedJudgeProfile(),
              profile.capabilities.supportsVision,
              let frameJPEG else {
            return await fallback.box(query: query, frameJPEG: frameJPEG, world: world)
        }

        let sys = "Locate the requested UI control in normalized 0..1000 image coordinates. Output JSON ONLY: {\"present\": 0.0_to_1.0, \"x\": 0..1000, \"y\": 0..1000, \"w\": 0..1000, \"h\": 0..1000}."
        if let raw = try? await transport.complete(ProviderCompletionRequest(systemPrompt: sys, userPrompt: "Locate: \(query)", imagesJPEG: [frameJPEG], maxTokens: 90), profile: profile, role: .system1),
           let data = ProviderCompletionTransport.stripCodeFences(raw).data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let p = obj["present"] as? Double,
           let x = obj["x"] as? Int, let y = obj["y"] as? Int {
            let w = (obj["w"] as? Int) ?? 60
            let h = (obj["h"] as? Int) ?? 32
            return BoxAnswer(presentProbability: p, rect: NormalizedRect(x: x, y: y, width: w, height: h))
        }
        return await fallback.box(query: query, frameJPEG: frameJPEG, world: world)
    }

    private func resolvedJudgeProfile() -> ProviderProfile? {
        if let s1 = providerManager?.defaultProfile(for: .system1), s1.wireProtocol != .appleFoundationModels {
            return s1
        }
        if let s2 = providerManager?.defaultProfile(for: .system2), s2.wireProtocol != .appleFoundationModels {
            return s2
        }
        return nil
    }
}

// MARK: - 3. Deterministic Zero-Latency Judgment Baseline

public final class DeterministicJudgmentProvider: JudgmentProvider, @unchecked Sendable {
    public let name = "deterministic_judge"

    public init() {}

    public func noul(
        statement: String,
        trueCriterion: String,
        falseCriterion: String,
        state: [String: String]
    ) async -> NoulAnswer {
        let utt = (state["utterance"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let lowerStmt = statement.lowercased()

        if lowerStmt.contains("destructive") {
            let destructiveWords = ["delete ", "erase", "remove all", "rm -rf", "format disk", "send email", "submit payment", "wire money"]
            let hit = destructiveWords.contains { utt.contains($0) }
            return NoulAnswer(statement: statement, probabilityTrue: hit ? 0.92 : 0.08)
        }

        if lowerStmt.contains("directed") {
            let filler: Set<String> = ["um", "uh", "hmm", "yeah", "okay", "right", "so", "well", "interesting"]
            if utt.isEmpty || filler.contains(utt) || utt.split(separator: " ").count == 1 && filler.contains(utt) {
                return NoulAnswer(statement: statement, probabilityTrue: 0.15)
            }
            if state["is_follow_up"] == "true" || utt.hasPrefix("/") || utt.contains("wingsuit") {
                return NoulAnswer(statement: statement, probabilityTrue: 0.95)
            }
            let cues = [
                "click", "press", "tap", "open", "switch", "focus", "close", "quit", "launch",
                "scroll", "type", "find", "join", "calendar", "appointment", "meeting", "tab",
                "highlight", "summarize", "explain", "what", "who", "how", "why", "delete", "run"
            ]
            if cues.contains(where: { utt.contains($0) }) {
                return NoulAnswer(statement: statement, probabilityTrue: 0.90)
            }
            return NoulAnswer(statement: statement, probabilityTrue: 0.25)
        }

        return NoulAnswer(statement: statement, probabilityTrue: 0.50)
    }

    public func choice(
        question: String,
        options: [String: String],
        state: [String: String]
    ) async -> ChoiceAnswer {
        let utt = (state["utterance"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        if options.keys.contains("calendar_meeting"),
           (utt.contains("calendar") || utt.contains("appointment") || utt.contains("meeting")) &&
           (utt.contains("join") || utt.contains("next") || utt.contains("find") || utt.contains("when")) {
            return ChoiceAnswer(selectedOption: "calendar_meeting", probabilities: ["calendar_meeting": 0.95], isSettled: true)
        }
        if state["is_follow_up"] == "true" && options.keys.contains("conversation") {
            return ChoiceAnswer(selectedOption: "conversation", probabilities: ["conversation": 0.94], isSettled: true)
        }
        if utt.hasPrefix("/"), options.keys.contains("routine") {
            return ChoiceAnswer(selectedOption: "routine", probabilities: ["routine": 0.96], isSettled: true)
        }
        if ["opencode", "claude", "codex", "hermes"].contains(where: { utt.hasPrefix("\($0) ") || utt.contains("ask \($0)") }),
           options.keys.contains("agent_dispatch") {
            return ChoiceAnswer(selectedOption: "agent_dispatch", probabilities: ["agent_dispatch": 0.92], isSettled: true)
        }
        if ["switch to ", "open ", "launch ", "focus ", "bring ", "quit ", "close "].contains(where: { utt.hasPrefix($0) || utt.contains(" \($0)") }),
           options.keys.contains("app_control"),
           !utt.contains("tab") {
            return ChoiceAnswer(selectedOption: "app_control", probabilities: ["app_control": 0.90], isSettled: true)
        }
        if ["click", "press", "tap", "button", "tab", "highlight", "type", "scroll"].contains(where: { utt.contains($0) }),
           options.keys.contains("ui_click") {
            return ChoiceAnswer(selectedOption: "ui_click", probabilities: ["ui_click": 0.89], isSettled: true)
        }
        if utt.hasSuffix("?") || utt.hasPrefix("what ") || utt.hasPrefix("who ") || utt.hasPrefix("how ") || utt.contains("wingsuit"),
           options.keys.contains("conversation") {
            return ChoiceAnswer(selectedOption: "conversation", probabilities: ["conversation": 0.86], isSettled: true)
        }
        if options.keys.contains("multi_step_goal") {
            return ChoiceAnswer(selectedOption: "multi_step_goal", probabilities: ["multi_step_goal": 0.65], isSettled: false)
        }
        let firstKey = options.keys.sorted().first ?? ""
        return ChoiceAnswer(selectedOption: firstKey, probabilities: [firstKey: 0.40], isSettled: false)
    }

    public func box(query: String, frameJPEG: Data?, world: WorldState) async -> BoxAnswer {
        let stop: Set<String> = ["click", "press", "tap", "the", "button", "link", "tab", "on", "highlight"]
        let qTokens = query.lowercased()
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init)
            .filter { !stop.contains($0) }

        guard !qTokens.isEmpty else {
            return BoxAnswer(presentProbability: 0.1, rect: nil)
        }

        var best: NormalizedNode?
        var bestScore = 0.0
        for node in world.normalizedNodes {
            let nameLower = node.name.lowercased()
            if nameLower == qTokens.joined(separator: " ") {
                return BoxAnswer(presentProbability: 0.98, rect: node.normalizedRect)
            }
            let matched = qTokens.filter { nameLower.contains($0) }.count
            if matched > 0 {
                let score = Double(matched) / Double(qTokens.count)
                if score > bestScore {
                    bestScore = score
                    best = node
                }
            }
        }
        if let best, bestScore >= 0.5 {
            return BoxAnswer(presentProbability: min(0.95, 0.55 + bestScore * 0.4), rect: best.normalizedRect)
        }
        return BoxAnswer(presentProbability: 0.1, rect: nil)
    }
}
