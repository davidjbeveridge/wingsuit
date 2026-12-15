import Foundation
import os
import WingsuitCore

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

    enum CodingKeys: String, CodingKey {
        case model
        case messages
        case temperature
        case maxTokens = "max_tokens"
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

/// Fast local System 1 reflex router talking to an OpenAI-compatible MLX endpoint (`127.0.0.1:8000/v1`)
/// with `250ms` speculative partial-transcript execution for non-destructive tools.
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

    /// Debounces partial transcript hypotheses (`250ms` by default) and triggers speculative non-destructive tools.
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

    /// Evaluates a committed utterance against System 1 or signals escalation to System 2.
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

        // Fast local deterministic match for direct node IDs (`ax_42`) during speculative tracking.
        if isSpeculative, let direct = fastHeuristicMatch(utterance: utterance, mode: mode, semanticMap: semanticMap) {
            return direct
        }

        let resolvedProfile: ProviderProfile?
        if let providerId = sys1.providerId, let byId = providerManager?.profile(id: providerId) {
            resolvedProfile = byId
        } else if let explicitBase = sys1.baseUrl, let matched = providerManager?.matchProfile(byBaseURL: explicitBase) {
            resolvedProfile = matched
        } else {
            resolvedProfile = providerManager?.defaultProfile(for: .system1)
        }

        let baseUrlString = (sys1.baseUrl ?? resolvedProfile?.baseURL ?? WingsuitConfig.defaultSystem1BaseURL)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: "\(baseUrlString)/chat/completions") else {
            return .escalate(reason: "invalid_system1_url")
        }

        let timeoutSec = Double(sys1.timeoutMs ?? resolvedProfile?.timeoutMs ?? 600) / 1000.0
        let modelName = sys1.model ?? resolvedProfile?.defaultModel ?? "qwen-4b-mlx"
        let allowedTools: [String]
        if isSpeculative {
            allowedTools = mode.trigger.speculativeExecution?.allowedSpeculativeTools ?? []
        } else {
            allowedTools = mode.tools + toolRegistry.allTools().map(\.name)
        }

        let systemPrompt = buildSystemPrompt(mode: mode, allowedTools: allowedTools, isSpeculative: isSpeculative)
        let userPrompt = buildUserPrompt(utterance: utterance, kind: kind, semanticMap: semanticMap)

        let bodyObj = ChatCompletionRequest(
            model: modelName,
            messages: [
                .init(role: "system", content: systemPrompt),
                .init(role: "user", content: userPrompt)
            ],
            temperature: 0.0,
            maxTokens: 256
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

    private func fastHeuristicMatch(
        utterance: String,
        mode: ModeManifest,
        semanticMap: SemanticMap?
    ) -> System1Decision? {
        guard let map = semanticMap else { return nil }
        let lower = utterance.lowercased()
        let allowed = mode.trigger.speculativeExecution?.allowedSpeculativeTools ?? []
        guard let tool = allowed.contains("hud.highlight_node") ? "hud.highlight_node" : allowed.first else {
            return nil
        }

        for node in map.nodes {
            let name = node.displayName.lowercased()
            if name.count >= 3 && lower.contains(name) {
                let step = ActionStep(
                    tool: tool,
                    nodeId: node.id,
                    expectedBounds: node.bounds,
                    arguments: ["label": .string("\(node.id) · \(node.displayName)")],
                    isSpeculative: true
                )
                return .toolCall(step, confidence: 0.78)
            }
        }
        return nil
    }

    private func buildSystemPrompt(mode: ModeManifest, allowedTools: [String], isSpeculative: Bool) -> String {
        """
        You are Wingsuit System 1 (\(mode.id)). Return ONLY compact JSON, no markdown.
        Schema:
        {"escalate":false,"confidence":0.9,"tool":"ui.click","node_id":"ax_1","arguments":{},"reason":""}
        Or for coach card:
        {"escalate":false,"confidence":0.9,"tool":"hud.render_card","card_title":"...","card_bullets":["..."]}
        Or escalate multi-step/ambiguous tasks:
        {"escalate":true,"reason":"multi_step_goal","confidence":0.3}
        Allowed tools: \(allowedTools.joined(separator: ", ")).
        Speculative partial mode: \(isSpeculative).
        """
    }

    private func buildUserPrompt(utterance: String, kind: UtteranceKind, semanticMap: SemanticMap?) -> String {
        let nodesSummary: String
        if let map = semanticMap {
            let topNodes = map.nodes.prefix(60).map { node in
                "\(node.id)[\(node.role)] '\(node.displayName)' @(\(Int(node.bounds.x)),\(Int(node.bounds.y)),\(Int(node.bounds.width))x\(Int(node.bounds.height)))"
            }.joined(separator: "\n")
            nodesSummary = "App: \(map.appName) (\(map.bundleId))\nWindow: \(map.windowTitle ?? "")\nNodes:\n\(topNodes)"
        } else {
            nodesSummary = "SemanticMap: unavailable"
        }
        return "Utterance (\(kind.rawValue)): \(utterance)\n\n\(nodesSummary)"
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
}
