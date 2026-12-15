import Foundation
import os
import WingsuitCore
import WingsuitSensors

public enum System1Decision: Sendable, Equatable {
    case toolCall(ActionStep, confidence: Double)
    case coachCard(CoachCard)
    case escalate(reason: String)
    case noop
}

private struct ChatCompletionRequest: Encodable {
    struct Message: Encodable {
        let role: String
        let content: String
    }

    let model: String
    let messages: [Message]
    let temperature: Double
    let maxTokens: Int
    let responseFormat: JSONValue?

    enum CodingKeys: String, CodingKey {
        case model
        case messages
        case temperature
        case maxTokens = "max_tokens"
        case responseFormat = "response_format"
    }
}

private struct ChatCompletionResponse: Decodable {
    struct Choice: Decodable {
        struct Message: Decodable {
            let content: String?
        }
        let message: Message
    }
    let choices: [Choice]
}

private struct System1ModelPayload: Decodable {
    let escalate: Bool?
    let reason: String?
    let confidence: Double?
    let tool: String?
    let nodeId: String?
    let arguments: [String: JSONValue]?
    let cardTitle: String?
    let cardBullets: [String]?

    enum CodingKeys: String, CodingKey {
        case escalate
        case reason
        case confidence
        case tool
        case nodeId = "node_id"
        case arguments
        case cardTitle = "card_title"
        case cardBullets = "card_bullets"
    }
}

/// Fast local System 1 reflex router with pruned AX compact TSV serialization,
/// `response_format` JSON schema enforcement, and a Two-Phase Speculative Gate:
/// Phase A (partial): deterministic fuzzy score (`>0.80` zero-latency highlight, `0.45...0.80` MLX);
/// Phase B (commit): full action execution or System 2 escalation.
public final class System1Router: @unchecked Sendable {
    private let eventBus: EventBus
    private let stateStore: RuntimeStateStore
    private let toolRegistry: ExternalToolRegistry
    private let providerManager: ProviderManager?
    private let urlSession: URLSession
    private let speculativeTaskLock = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)

    public init(
        eventBus: EventBus,
        stateStore: RuntimeStateStore,
        toolRegistry: ExternalToolRegistry,
        providerManager: ProviderManager? = nil,
        urlSession: URLSession = .shared
    ) {
        self.eventBus = eventBus
        self.stateStore = stateStore
        self.toolRegistry = toolRegistry
        self.providerManager = providerManager
        self.urlSession = urlSession
    }

    public func cancelSpeculativeWork() {
        let task = speculativeTaskLock.withLock { current -> Task<Void, Never>? in
            let old = current
            current = nil
            return old
        }
        task?.cancel()
    }

    /// Phase A: 250ms debounced speculative tracking over pruned AX nodes.
    public func handlePartialTranscript(
        text: String,
        mode: ModeManifest,
        semanticMap: SemanticMap?,
        onSpeculativeStep: @escaping @Sendable (ActionStep) async -> Void
    ) {
        guard let spec = mode.trigger.speculativeExecution,
              spec.enabled,
              !spec.allowedSpeculativeTools.isEmpty,
              mode.routing.system1?.provider == "openai_compatible" else {
            return
        }

        let debounceMs = max(50, spec.partialDebounceMs)
        let task = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(debounceMs))
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }

            // Phase A step 1: 0ms deterministic fuzzy match against pruned AX node titles
            if let fuzzy = self.fuzzyMatchNode(utterance: text, semanticMap: semanticMap) {
                let tool = spec.allowedSpeculativeTools.contains("hud.highlight_node")
                    ? "hud.highlight_node"
                    : (spec.allowedSpeculativeTools.first ?? "hud.highlight_node")

                if fuzzy.score >= 0.80 {
                    let directStep = ActionStep(
                        tool: tool,
                        nodeId: fuzzy.node.id,
                        expectedBounds: fuzzy.node.bounds,
                        arguments: ["label": .string("\(fuzzy.node.id) · \(fuzzy.node.displayName)")],
                        isSpeculative: true
                    )
                    self.stateStore.updateHUDStatus(.speculating)
                    self.eventBus.publish(.hudStatusChanged(.speculating))
                    await onSpeculativeStep(directStep)
                    return
                } else if fuzzy.score < 0.45 {
                    return
                }
            } else {
                return
            }

            // Phase A step 2: fuzzy score in 0.45...0.80 -> query System 1 MLX restricted to highlight/hover
            let decision = await self.route(
                utterance: text,
                kind: .command,
                mode: mode,
                semanticMap: semanticMap,
                isSpeculative: true
            )
            guard !Task.isCancelled else { return }

            if case .toolCall(let step, let confidence) = decision,
               confidence >= 0.55,
               spec.allowedSpeculativeTools.contains(step.tool) {
                self.stateStore.updateHUDStatus(.speculating)
                self.eventBus.publish(.hudStatusChanged(.speculating))
                let speculativeStep = ActionStep(
                    tool: step.tool,
                    nodeId: step.nodeId,
                    expectedBounds: step.expectedBounds,
                    arguments: step.arguments,
                    isSpeculative: true
                )
                await onSpeculativeStep(speculativeStep)
            }
        }

        let previous = speculativeTaskLock.withLock { current -> Task<Void, Never>? in
            let old = current
            current = task
            return old
        }
        previous?.cancel()
    }

    /// Phase B: Evaluates a committed utterance against System 1 or signals escalation to System 2.
    public func route(
        utterance: String,
        kind: UtteranceKind,
        mode: ModeManifest,
        semanticMap: SemanticMap?,
        isSpeculative: Bool = false
    ) async -> System1Decision {
        if !isSpeculative {
            cancelSpeculativeWork()
        }

        guard let sys1 = mode.routing.system1 else {
            return .escalate(reason: "no_system1_configured")
        }

        if sys1.provider == "deterministic_delimiter_fsm" {
            return .escalate(reason: "deterministic_pipe_forward")
        }

        guard sys1.provider == "openai_compatible" else {
            return .escalate(reason: "unsupported_system1_provider")
        }

        let resolvedProfile: ProviderProfile?
        if let providerId = sys1.providerId, let byId = providerManager?.profile(id: providerId) {
            resolvedProfile = byId
        } else if let explicitBase = sys1.baseUrl, let matched = providerManager?.matchProfile(byBaseURL: explicitBase) {
            resolvedProfile = matched
        } else {
            resolvedProfile = providerManager?.defaultProfile(for: .system1)
        }

        // Apple on-device SystemLanguageModel is never used for UI clicking due to guardrails/4K ceiling.
        if resolvedProfile?.wireProtocol == .appleFoundationModels {
            if let fuzzy = fuzzyMatchNode(utterance: utterance, semanticMap: semanticMap), fuzzy.score >= 0.85 {
                let lower = utterance.lowercased()
                if lower.hasPrefix("highlight ") {
                    let step = ActionStep(
                        tool: "hud.highlight_node",
                        nodeId: fuzzy.node.id,
                        expectedBounds: fuzzy.node.bounds,
                        arguments: ["label": .string("\(fuzzy.node.id) · \(fuzzy.node.displayName)")],
                        isSpeculative: isSpeculative
                    )
                    return .toolCall(step, confidence: fuzzy.score)
                }
            }
            return .escalate(reason: "apple_fm_delegates_ui_to_system2")
        }

        let baseUrlString = (resolvedProfile?.baseURL ?? sys1.baseUrl ?? WingsuitConfig.defaultSystem1BaseURL)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: "\(baseUrlString)/chat/completions") else {
            return .escalate(reason: "invalid_system1_url")
        }

        let timeoutSec = Double(resolvedProfile?.timeoutMs ?? sys1.timeoutMs ?? 600) / 1000.0
        let modelName = resolvedProfile?.defaultModel ?? sys1.model ?? "qwen2.5-3b-instruct-4bit"
        let allowedTools: [String]
        if isSpeculative {
            allowedTools = mode.trigger.speculativeExecution?.allowedSpeculativeTools ?? []
        } else {
            allowedTools = mode.tools + toolRegistry.allTools().map(\.name)
        }

        let systemPrompt = buildSystemPrompt(mode: mode, allowedTools: allowedTools, isSpeculative: isSpeculative)
        let userPrompt = buildUserPrompt(utterance: utterance, kind: kind, semanticMap: semanticMap)

        let schemaFormat: JSONValue? = (resolvedProfile?.capabilities.supportsStructuredOutputs ?? true)
            ? Self.system1ResponseSchema
            : nil

        let bodyObj = ChatCompletionRequest(
            model: modelName,
            messages: [
                .init(role: "system", content: systemPrompt),
                .init(role: "user", content: userPrompt)
            ],
            temperature: 0.0,
            maxTokens: 200,
            responseFormat: schemaFormat
        )

        guard let bodyData = try? JSONEncoder().encode(bodyObj) else {
            return .escalate(reason: "encode_failed")
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = max(0.25, timeoutSec)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let resolvedProfile, let headers = providerManager?.authorizationHeaders(for: resolvedProfile.id) {
            for (header, value) in headers {
                request.setValue(value, forHTTPHeaderField: header)
            }
        }
        request.httpBody = bodyData

        do {
            let (data, response) = try await urlSession.data(for: request)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                return .escalate(reason: "system1_http_error")
            }
            let completion = try JSONDecoder().decode(ChatCompletionResponse.self, from: data)
            guard let rawContent = completion.choices.first?.message.content else {
                return .escalate(reason: "empty_system1_response")
            }
            return parseModelDecision(rawContent, semanticMap: semanticMap, isSpeculative: isSpeculative)
        } catch {
            return .escalate(reason: "system1_unreachable")
        }
    }

    public func fuzzyMatchNode(utterance: String, semanticMap: SemanticMap?) -> (node: SemanticNode, score: Double)? {
        guard let map = semanticMap else { return nil }
        let candidates = map.prunedForSystem1(maxNodes: 45)
        let uttLower = utterance.lowercased()
        let uttTokens = Set(uttLower.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init))
        let stopWords: Set<String> = ["the", "a", "an", "click", "tap", "press", "hover", "highlight", "on", "button"]
        let queryTokens = uttTokens.subtracting(stopWords)
        guard !queryTokens.isEmpty else { return nil }

        var bestNode: SemanticNode?
        var bestScore = 0.0

        for node in candidates {
            let nameLower = node.displayName.lowercased()
            if nameLower.count >= 2 && uttLower.contains(nameLower) {
                let score = 0.92
                if score > bestScore {
                    bestScore = score
                    bestNode = node
                }
                continue
            }
            let nodeTokens = Set(nameLower.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init))
            guard !nodeTokens.isEmpty else { continue }
            let overlap = queryTokens.intersection(nodeTokens).count
            let score = Double(overlap) / Double(max(queryTokens.count, nodeTokens.count))
            if score > bestScore {
                bestScore = score
                bestNode = node
            }
        }

        if let bestNode, bestScore > 0 {
            return (bestNode, bestScore)
        }
        return nil
    }

    private func buildSystemPrompt(mode: ModeManifest, allowedTools: [String], isSpeculative: Bool) -> String {
        """
        Wingsuit System 1 (\(mode.id)). Return ONLY compact JSON.
        Allowed tools: \(allowedTools.joined(separator: ", ")).
        Speculative: \(isSpeculative).
        If multi-step or ambiguous, set {"escalate":true,"reason":"multi_step_goal","confidence":0.3}.
        """
    }

    private func buildUserPrompt(utterance: String, kind: UtteranceKind, semanticMap: SemanticMap?) -> String {
        let mapTSV = semanticMap?.compactTSV(maxNodes: 45) ?? "SemanticMap: unavailable"
        return "Utterance (\(kind.rawValue)): \(utterance)\n\n\(mapTSV)"
    }

    private func parseModelDecision(_ raw: String, semanticMap: SemanticMap?, isSpeculative: Bool) -> System1Decision {
        let cleaned = stripMarkdownCodeFence(raw)
        guard let data = cleaned.data(using: .utf8),
              let payload = try? JSONDecoder().decode(System1ModelPayload.self, from: data) else {
            return .escalate(reason: "invalid_json_from_system1")
        }

        if payload.escalate == true {
            return .escalate(reason: payload.reason ?? "system1_requested_escalation")
        }

        let confidence = payload.confidence ?? 0.75
        if confidence < 0.6 && !isSpeculative {
            return .escalate(reason: "low_confidence")
        }

        if payload.tool == "hud.render_card" || payload.cardTitle != nil {
            let card = CoachCard(
                title: payload.cardTitle ?? "Coach",
                bullets: payload.cardBullets ?? []
            )
            return .coachCard(card)
        }

        guard let tool = payload.tool, !tool.isEmpty else {
            return .escalate(reason: "missing_tool")
        }

        let expectedBounds = payload.nodeId.flatMap { id in semanticMap?.node(id: id)?.bounds }
        let step = ActionStep(
            tool: tool,
            nodeId: payload.nodeId,
            expectedBounds: expectedBounds,
            arguments: payload.arguments ?? [:],
            isSpeculative: isSpeculative
        )
        return .toolCall(step, confidence: confidence)
    }

    private func stripMarkdownCodeFence(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("```") {
            let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
            if lines.count >= 3 {
                text = lines.dropFirst().dropLast().joined(separator: "\n")
            }
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static let system1ResponseSchema: JSONValue = .object([
        "type": .string("json_schema"),
        "json_schema": .object([
            "name": .string("wingsuit_system1_action"),
            "schema": .object([
                "type": .string("object"),
                "properties": .object([
                    "escalate": .object(["type": .string("boolean")]),
                    "reason": .object(["type": .string("string")]),
                    "confidence": .object(["type": .string("number")]),
                    "tool": .object(["type": .string("string")]),
                    "node_id": .object(["type": .string("string")]),
                    "arguments": .object(["type": .string("object")])
                ])
            ])
        ])
    ])
}
