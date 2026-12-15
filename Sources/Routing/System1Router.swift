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
        isSpeculative: Bool = false,
        desktopContext: DesktopContext? = nil
    ) async -> System1Decision {
        if !isSpeculative {
            cancelSpeculativeWork()
        }

        if !isSpeculative, let direct = deterministicAction(
            for: utterance,
            semanticMap: semanticMap,
            mode: mode,
            desktopContext: desktopContext
        ) {
            return direct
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
        let userPrompt = buildUserPrompt(utterance: utterance, kind: kind, semanticMap: semanticMap, desktopContext: desktopContext)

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
            maxTokens: 110,
            responseFormat: schemaFormat
        )

        guard let bodyData = try? JSONEncoder().encode(bodyObj) else {
            return .escalate(reason: "encode_failed")
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = max(2.5, timeoutSec)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let resolvedProfile, let headers = providerManager?.authorizationHeaders(for: resolvedProfile.id) {
            for (header, value) in headers {
                request.setValue(value, forHTTPHeaderField: header)
            }
        }
        request.httpBody = bodyData

        do {
            let (data, response) = try await urlSession.data(for: request)
            var status = (response as? HTTPURLResponse)?.statusCode ?? 0
            var responseData = data

            // Some local servers (e.g. strict llama.cpp / oMLX grammars) reject json_schema; retry without schema once.
            if (status == 400 || status == 422), schemaFormat != nil {
                let fallbackBody = ChatCompletionRequest(
                    model: modelName,
                    messages: bodyObj.messages,
                    temperature: 0.0,
                    maxTokens: 110,
                    responseFormat: nil
                )
                if let fallbackData = try? JSONEncoder().encode(fallbackBody) {
                    request.httpBody = fallbackData
                    let (retryData, retryResp) = try await urlSession.data(for: request)
                    status = (retryResp as? HTTPURLResponse)?.statusCode ?? status
                    responseData = retryData
                }
            }

            guard (200...299).contains(status) else {
                WingsuitLog.routing.error("System 1 HTTP \(status) from \(modelName, privacy: .public)")
                return .escalate(reason: "system1_http_\(status)")
            }
            let completion = try JSONDecoder().decode(ChatCompletionResponse.self, from: responseData)
            guard let rawContent = completion.choices.first?.message.content else {
                return .escalate(reason: "empty_system1_response")
            }
            WingsuitLog.routing.notice("System 1 (\(modelName, privacy: .public)) -> \(rawContent, privacy: .public)")
            return parseModelDecision(rawContent, semanticMap: semanticMap, isSpeculative: isSpeculative)
        } catch {
            WingsuitLog.routing.error("System 1 request error (\(modelName, privacy: .public)): \(error.localizedDescription, privacy: .public)")
            return .escalate(reason: "system1_unreachable")
        }
    }

    /// Fast deterministic executor for explicit, unambiguous UI commands (works offline even before MLX/System 2 warms up).
    public func deterministicAction(
        for utterance: String,
        semanticMap: SemanticMap?,
        mode: ModeManifest,
        desktopContext: DesktopContext? = nil
    ) -> System1Decision? {
        let trimmed = utterance.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lower = trimmed.lowercased()
        let allowed = Set(mode.tools)

        // 1. Typing: "type hello world" / "write foo"
        for prefix in ["type ", "write ", "enter text "] where lower.hasPrefix(prefix) {
            guard allowed.contains("ui.type_text") else { break }
            let textToType = String(trimmed.dropFirst(prefix.count))
                .trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
            if !textToType.isEmpty {
                let step = ActionStep(tool: "ui.type_text", arguments: ["text": .string(textToType)])
                return .toolCall(step, confidence: 0.96)
            }
        }

        // 2. Scroll directions: "scroll down / up / left / right"
        if lower.hasPrefix("scroll") && allowed.contains("ui.scroll") {
            let dy: Int
            let dx: Int
            if lower.contains("up") {
                dy = 260; dx = 0
            } else if lower.contains("left") {
                dy = 0; dx = 220
            } else if lower.contains("right") {
                dy = 0; dx = -220
            } else {
                dy = -260; dx = 0
            }
            let step = ActionStep(tool: "ui.scroll", arguments: ["dx": .number(Double(dx)), "dy": .number(Double(dy))])
            return .toolCall(step, confidence: 0.94)
        }

        // 3. Key chords & editing shortcuts
        let keyMappings: [(phrases: [String], key: String, modifiers: [String])] = [
            (["press enter", "hit enter", "press return", "hit return"], "return", []),
            (["press tab", "hit tab"], "tab", []),
            (["press escape", "hit escape"], "escape", []),
            (["press space", "hit space"], "space", []),
            (["copy that", "copy selection", "command c"], "c", ["cmd"]),
            (["paste that", "paste here", "command v"], "v", ["cmd"]),
            (["undo that", "command z"], "z", ["cmd"]),
            (["new tab", "open tab"], "t", ["cmd"]),
            (["close tab"], "w", ["cmd"]),
            (["go back", "navigate back"], "[", ["cmd"]),
            (["go forward", "navigate forward"], "]", ["cmd"])
        ]
        if allowed.contains("ui.key_chord") {
            for mapping in keyMappings where mapping.phrases.contains(where: { lower == $0 || lower.hasPrefix($0 + " ") }) {
                let step = ActionStep(
                    tool: "ui.key_chord",
                    arguments: [
                        "key": .string(mapping.key),
                        "modifiers": .array(mapping.modifiers.map { .string($0) })
                    ]
                )
                return .toolCall(step, confidence: 0.94)
            }
        }

        // 4. App focus / launch ("bring Vivaldi into focus", "switch focus to vivaldi.app", "open the browser", "launch Terminal")
        let focusPrefixes = [
            "switch focus to ", "switched focus to ",
            "switch over to ", "switched over to ",
            "switch to ", "switched to ",
            "bring up ", "bring ",
            "focus on ", "focus app ", "focus ",
            "activate ", "go to app ", "go to ", "show app "
        ]
        let launchPrefixes = ["open ", "launch ", "start "]

        var matchedAppPrefix: (prefix: String, isFocus: Bool)?
        for prefix in focusPrefixes where lower.hasPrefix(prefix) {
            matchedAppPrefix = (prefix, true)
            break
        }
        if matchedAppPrefix == nil {
            for prefix in launchPrefixes where lower.hasPrefix(prefix) {
                matchedAppPrefix = (prefix, false)
                break
            }
        }

        if let matchInfo = matchedAppPrefix {
            let rawTarget = String(trimmed.dropFirst(matchInfo.prefix.count))
            let normalized = DesktopContext.normalizeAppQuery(rawTarget)
            if !normalized.isEmpty {
                let isBringPrefix = matchInfo.prefix == "bring "
                let hasFocusPhrase = lower.contains("into focus")
                    || lower.contains("to focus")
                    || lower.contains("in focus")
                    || lower.contains("to front")
                    || lower.contains("to the front")
                let runningMatch = desktopContext?.resolveRunningApp(matching: normalized)

                if !isBringPrefix || hasFocusPhrase || runningMatch != nil || DesktopContext.findInstalledAppURL(matching: normalized) != nil {
                    if let running = runningMatch, (allowed.contains("app.focus") || allowed.contains("app.launch")) {
                        var args: [String: JSONValue] = ["app": .string(running.name)]
                        if let bid = running.bundleId {
                            args["bundle_id"] = .string(bid)
                        }
                        let tool = allowed.contains("app.focus") ? "app.focus" : "app.launch"
                        return .toolCall(ActionStep(tool: tool, arguments: args), confidence: 0.96)
                    }

                    // For "open ..." / "focus ...", check if it's an in-app button when not matching a running app
                    if (matchInfo.prefix == "open " || matchInfo.prefix == "focus " || matchInfo.prefix == "focus on "),
                       let nodeMatch = fuzzyMatchNode(utterance: normalized, semanticMap: semanticMap),
                       nodeMatch.score >= 0.85,
                       allowed.contains("ui.click") {
                        let step = ActionStep(tool: "ui.click", nodeId: nodeMatch.node.id, expectedBounds: nodeMatch.node.bounds)
                        return .toolCall(step, confidence: nodeMatch.score)
                    }

                    if allowed.contains("app.focus") || allowed.contains("app.launch") {
                        let tool: String
                        if matchInfo.isFocus {
                            tool = allowed.contains("app.focus") ? "app.focus" : "app.launch"
                        } else {
                            tool = allowed.contains("app.launch") ? "app.launch" : "app.focus"
                        }
                        let step = ActionStep(tool: tool, arguments: ["app": .string(normalized)])
                        return .toolCall(step, confidence: 0.92)
                    }
                }
            }
        }

        // Bare running app name (1-3 words, e.g. "Vivaldi")
        if trimmed.split(whereSeparator: \.isWhitespace).count <= 3,
           (allowed.contains("app.focus") || allowed.contains("app.launch")),
           let running = desktopContext?.resolveRunningApp(matching: trimmed) {
            var args: [String: JSONValue] = ["app": .string(running.name)]
            if let bid = running.bundleId {
                args["bundle_id"] = .string(bid)
            }
            let tool = allowed.contains("app.focus") ? "app.focus" : "app.launch"
            return .toolCall(ActionStep(tool: tool, arguments: args), confidence: 0.91)
        }

        // 5. Targeted AX node actions: highlight, double click, right click, hover, click/tap/press
        if lower.hasPrefix("highlight ") || lower.hasPrefix("show me ") {
            if allowed.contains("hud.highlight_node"),
               let match = fuzzyMatchNode(utterance: trimmed, semanticMap: semanticMap), match.score >= 0.60 {
                let step = ActionStep(
                    tool: "hud.highlight_node",
                    nodeId: match.node.id,
                    expectedBounds: match.node.bounds,
                    arguments: ["label": .string("\(match.node.id) · \(match.node.displayName)")]
                )
                return .toolCall(step, confidence: match.score)
            }
        }

        let targetTools: [(prefixes: [String], tool: String)] = [
            (["double click ", "double-click "], "ui.double_click"),
            (["right click ", "right-click ", "context click "], "ui.right_click"),
            (["hover over ", "hover ", "move to ", "point at "], "ui.hover"),
            (["click on ", "click ", "tap on ", "tap ", "press ", "select "], "ui.click")
        ]
        for entry in targetTools {
            if entry.prefixes.contains(where: { lower.hasPrefix($0) }), allowed.contains(entry.tool) {
                if let match = fuzzyMatchNode(utterance: trimmed, semanticMap: semanticMap), match.score >= 0.62 {
                    let step = ActionStep(
                        tool: entry.tool,
                        nodeId: match.node.id,
                        expectedBounds: match.node.bounds
                    )
                    return .toolCall(step, confidence: match.score)
                }
            }
        }

        return nil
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
        Wingsuit System 1 (\(mode.id)). Return ONLY one compact JSON object.
        Allowed tools: \(allowedTools.joined(separator: ", ")).
        Speculative: \(isSpeculative).
        Examples:
        - App focus/open: {"tool":"app.focus","arguments":{"app":"Vivaldi"},"confidence":0.95,"reason":"focus app"}
        - Click element: {"tool":"ui.click","node_id":"ax_4","arguments":{},"confidence":0.95,"reason":"click button"}
        - Multi-step/unclear: {"escalate":true,"reason":"multi_step_goal","confidence":0.3}
        Rules: Put ax_N ONLY in top-level node_id (never inside arguments). Put app names ONLY in arguments.app (never in node_id). Keep reason <= 8 words.
        """
    }

    private func buildUserPrompt(
        utterance: String,
        kind: UtteranceKind,
        semanticMap: SemanticMap?,
        desktopContext: DesktopContext?
    ) -> String {
        let contextHeader = desktopContext?.promptSummary() ?? ""
        let mapTSV = semanticMap?.compactTSV(maxNodes: 45) ?? "SemanticMap: unavailable"
        if contextHeader.isEmpty {
            return "Utterance (\(kind.rawValue)): \(utterance)\n\n\(mapTSV)"
        }
        return "\(contextHeader)\nUtterance (\(kind.rawValue)): \(utterance)\n\n\(mapTSV)"
    }

    func parseModelDecision(_ raw: String, semanticMap: SemanticMap?, isSpeculative: Bool) -> System1Decision {
        let cleaned = extractFirstJSONObject(from: stripMarkdownCodeFence(raw))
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

        var args = payload.arguments ?? [:]
        var resolvedNodeId = payload.nodeId ?? args["node_id"]?.stringValue
        args.removeValue(forKey: "node_id")

        if tool == "app.focus" || tool == "app.launch" {
            if let nid = resolvedNodeId, !nid.hasPrefix("ax_") {
                if args["app"] == nil && args["app_name"] == nil && args["name"] == nil && args["bundle_id"] == nil {
                    args["app"] = .string(nid)
                }
                resolvedNodeId = nil
            }
        }

        let expectedBounds = resolvedNodeId.flatMap { id in semanticMap?.node(id: id)?.bounds }
        let step = ActionStep(
            tool: tool,
            nodeId: resolvedNodeId,
            expectedBounds: expectedBounds,
            arguments: args,
            isSpeculative: isSpeculative
        )
        return .toolCall(step, confidence: confidence)
    }

    private func extractFirstJSONObject(from text: String) -> String {
        guard let start = text.firstIndex(of: "{"),
              let end = text.lastIndex(of: "}"),
              start <= end else {
            return text
        }
        return String(text[start...end])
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
