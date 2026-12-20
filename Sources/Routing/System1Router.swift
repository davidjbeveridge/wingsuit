import Foundation
import os
import WingsuitCore
import WingsuitSensors

public enum System1Decision: Sendable, Equatable {
    case toolCall(ActionStep, confidence: Double)
    case toolSteps([ActionStep], confidence: Double)
    case coachCard(CoachCard)
    case escalate(reason: String)
    case noop
}

private struct ChatCompletionRequest: Encodable {
    enum MessageContent: Encodable {
        case text(String)
        case multimodal(text: String, jpegBase64: String)

        func encode(to encoder: Encoder) throws {
            switch self {
            case .text(let s):
                var container = encoder.singleValueContainer()
                try container.encode(s)
            case .multimodal(let text, let jpegBase64):
                var container = encoder.unkeyedContainer()
                let textPart: [String: JSONValue] = [
                    "type": .string("text"),
                    "text": .string(text)
                ]
                let mime = jpegBase64.hasPrefix("iVBORw0KGgo") ? "image/png" : "image/jpeg"
                let imagePart: [String: JSONValue] = [
                    "type": .string("image_url"),
                    "image_url": .object([
                        "url": .string("data:\(mime);base64,\(jpegBase64)")
                    ])
                ]
                try container.encode(textPart)
                try container.encode(imagePart)
            }
        }
    }

    struct Message: Encodable {
        let role: String
        let content: MessageContent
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

private struct System1StepPayload: Decodable {
    let tool: String
    let nodeId: String?
    let arguments: [String: JSONValue]?

    enum CodingKeys: String, CodingKey {
        case tool
        case nodeId = "node_id"
        case arguments
    }
}

private struct System1ModelPayload: Decodable {
    let escalate: Bool?
    let reason: String?
    let confidence: Double?
    let tool: String?
    let nodeId: String?
    let arguments: [String: JSONValue]?
    let steps: [System1StepPayload]?
    let cardTitle: String?
    let cardBullets: [String]?

    enum CodingKeys: String, CodingKey {
        case escalate
        case reason
        case confidence
        case tool
        case nodeId = "node_id"
        case arguments
        case steps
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

    /// Phase A: Fast deterministic predictive painting (<80ms) + debounced MLX fallback over pruned AX nodes.
    public func handlePartialTranscript(
        text: String,
        mode: ModeManifest,
        semanticMap: SemanticMap?,
        desktopContext: DesktopContext? = nil,
        onPredictivePreview: (@Sendable (String?) -> Void)? = nil,
        onSpeculativeStep: @escaping @Sendable (ActionStep) async -> Void
    ) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            onPredictivePreview?(nil)
            return
        }

        let spec = mode.trigger.speculativeExecution
        let specEnabled = spec?.enabled ?? true
        let allowedSpec = spec?.allowedSpeculativeTools ?? ["hud.highlight_node", "ui.hover"]
        guard specEnabled else { return }

        let task = Task { [weak self] in
            // 60ms deterministic predictive paint (app target, tab, or AX element)
            do {
                try await Task.sleep(for: .milliseconds(60))
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }

            if let det = self.deterministicAction(
                for: trimmed,
                semanticMap: semanticMap,
                mode: mode,
                desktopContext: desktopContext
            ), case .toolCall(let detStep, _) = det {
                if let nodeId = detStep.nodeId, let node = semanticMap?.node(id: nodeId) {
                    let preview = "→ \(node.displayName)"
                    onPredictivePreview?(preview)
                    if allowedSpec.contains("hud.highlight_node") {
                        let paintStep = ActionStep(
                            tool: "hud.highlight_node",
                            nodeId: node.id,
                            expectedBounds: node.bounds,
                            arguments: [
                                "label": .string(preview),
                                "ttl_seconds": .number(1.8),
                                "show_trajectory": .bool(true)
                            ],
                            isSpeculative: true
                        )
                        self.stateStore.updateHUDStatus(.speculating)
                        self.eventBus.publish(.hudStatusChanged(.speculating))
                        await onSpeculativeStep(paintStep)
                    }
                    return
                } else if detStep.tool == "app.focus" || detStep.tool == "app.launch",
                          let appName = detStep.arguments["app"]?.stringValue {
                    onPredictivePreview?("→ Focus \(appName)")
                    self.stateStore.updateHUDStatus(.speculating)
                    self.eventBus.publish(.hudStatusChanged(.speculating))
                    return
                } else if detStep.tool == "ui.key_chord",
                          let key = detStep.arguments["key"]?.stringValue {
                    let preview = (1...9).map(String.init).contains(key) ? "→ Tab \(key)" : "→ Key \(key)"
                    onPredictivePreview?(preview)
                    return
                }
            }

            if let fuzzy = self.fuzzyMatchNode(utterance: trimmed, semanticMap: semanticMap) {
                if fuzzy.score >= 0.72 {
                    let preview = "→ \(fuzzy.node.displayName)"
                    onPredictivePreview?(preview)
                    let tool = allowedSpec.contains("hud.highlight_node")
                        ? "hud.highlight_node"
                        : (allowedSpec.first ?? "hud.highlight_node")
                    if allowedSpec.contains(tool) {
                        let directStep = ActionStep(
                            tool: tool,
                            nodeId: fuzzy.node.id,
                            expectedBounds: fuzzy.node.bounds,
                            arguments: [
                                "label": .string(preview),
                                "ttl_seconds": .number(1.8),
                                "show_trajectory": .bool(true)
                            ],
                            isSpeculative: true
                        )
                        self.stateStore.updateHUDStatus(.speculating)
                        self.eventBus.publish(.hudStatusChanged(.speculating))
                        await onSpeculativeStep(directStep)
                    }
                    return
                } else if fuzzy.score < 0.45 {
                    onPredictivePreview?(nil)
                    return
                }
            } else {
                onPredictivePreview?(nil)
                return
            }

            // Fuzzy score in 0.45...0.72 -> optional MLX speculative lookup if configured
            guard mode.routing.system1?.provider == "openai_compatible" else { return }
            let extraDelay = max(0, (spec?.partialDebounceMs ?? 120) - 60)
            if extraDelay > 0 {
                try? await Task.sleep(for: .milliseconds(extraDelay))
            }
            guard !Task.isCancelled else { return }

            let decision = await self.route(
                utterance: trimmed,
                kind: .command,
                mode: mode,
                semanticMap: semanticMap,
                isSpeculative: true,
                desktopContext: desktopContext
            )
            guard !Task.isCancelled else { return }

            if case .toolCall(let step, let confidence) = decision,
               confidence >= 0.55,
               allowedSpec.contains(step.tool) {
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
        desktopContext: DesktopContext? = nil,
        screenshotJPEGData: Data? = nil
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

        if let resolvedProfile,
           case .exceeded(let reason, _, _, _) = providerManager?.usageTracker.checkBudget(for: resolvedProfile) {
            WingsuitLog.routing.notice("System 1 skipped due to budget limit: \(reason, privacy: .public)")
            return .escalate(reason: "budget_exceeded")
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
        let timeoutSec = Double(resolvedProfile?.timeoutMs ?? sys1.timeoutMs ?? 600) / 1000.0
        let modelName = resolvedProfile?.effectiveModel(for: .system1) ?? sys1.model ?? "qwen2.5-3b-instruct-4bit"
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

        let lowerModel = modelName.lowercased()
        let supportsVision = (resolvedProfile?.capabilities.supportsVision ?? false)
            || lowerModel.contains("-vl")
            || lowerModel.contains("vlm")
            || lowerModel.contains("vision")
            || lowerModel.contains("qwen3.5")
            || lowerModel.contains("inkling")
            || lowerModel.contains("llava")
            || lowerModel.contains("pixtral")
            || lowerModel.contains("ui-tars")
            || lowerModel.contains("terra")
            || lowerModel.contains("astra")
            || lowerModel.contains("sol")
            || lowerModel.contains("luna")
            || lowerModel.contains("gpt-6")
            || lowerModel.contains("gpt-5")

        if baseUrlString.contains("chatgpt.com/backend-api/codex") {
            return await routeViaCodexResponses(
                baseURL: baseUrlString,
                modelName: modelName,
                systemPrompt: systemPrompt,
                userPrompt: userPrompt,
                screenshotJPEGData: screenshotJPEGData,
                supportsVision: supportsVision,
                timeoutSec: timeoutSec,
                profile: resolvedProfile,
                semanticMap: semanticMap,
                isSpeculative: isSpeculative
            )
        }

        guard let url = URL(string: "\(baseUrlString)/chat/completions") else {
            return .escalate(reason: "invalid_system1_url")
        }

        let userMessage: ChatCompletionRequest.Message
        if supportsVision, let screenshotJPEGData {
            userMessage = .init(role: "user", content: .multimodal(text: userPrompt, jpegBase64: screenshotJPEGData.base64EncodedString()))
        } else {
            userMessage = .init(role: "user", content: .text(userPrompt))
        }

        let bodyObj = ChatCompletionRequest(
            model: modelName,
            messages: [
                .init(role: "system", content: .text(systemPrompt)),
                userMessage
            ],
            temperature: 0.0,
            maxTokens: 260,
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
                    maxTokens: 260,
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
            if let resolvedProfile {
                providerManager?.usageTracker.recordTokenUsage(
                    provider: resolvedProfile,
                    modelId: modelName,
                    inputTokens: max(1, (systemPrompt.count + userPrompt.count) / 4),
                    outputTokens: max(1, rawContent.count / 4)
                )
            }
            WingsuitLog.routing.notice("System 1 (\(modelName, privacy: .public)) -> \(rawContent, privacy: .public)")
            return parseModelDecision(rawContent, semanticMap: semanticMap, isSpeculative: isSpeculative)
        } catch {
            WingsuitLog.routing.error("System 1 request error (\(modelName, privacy: .public)): \(error.localizedDescription, privacy: .public)")
            return .escalate(reason: "system1_unreachable")
        }
    }

    private func routeViaCodexResponses(
        baseURL: String,
        modelName: String,
        systemPrompt: String,
        userPrompt: String,
        screenshotJPEGData: Data?,
        supportsVision: Bool,
        timeoutSec: Double,
        profile: ProviderProfile?,
        semanticMap: SemanticMap?,
        isSpeculative: Bool
    ) async -> System1Decision {
        guard let url = URL(string: "\(baseURL)/responses") else {
            return .escalate(reason: "invalid_system1_url")
        }

        func buildRequestBody(includeImage: Bool) -> Data? {
            var contentItems: [[String: Any]] = [
                ["type": "input_text", "text": userPrompt]
            ]
            if includeImage, let screenshotJPEGData {
                let b64 = screenshotJPEGData.base64EncodedString()
                let mime = b64.hasPrefix("iVBORw0KGgo") ? "image/png" : "image/jpeg"
                contentItems.append([
                    "type": "input_image",
                    "image_url": "data:\(mime);base64,\(b64)"
                ])
            }
            let payload: [String: Any] = [
                "model": modelName,
                "instructions": systemPrompt,
                "input": [["role": "user", "content": contentItems]],
                "store": false,
                "stream": true
            ]
            return try? JSONSerialization.data(withJSONObject: payload)
        }

        func makeRequest(body: Data) -> URLRequest {
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.timeoutInterval = max(6.0, timeoutSec)
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
            if let profile, let headers = providerManager?.authorizationHeaders(for: profile.id) {
                for (h, v) in headers {
                    req.setValue(v, forHTTPHeaderField: h)
                }
            }
            req.httpBody = body
            return req
        }

        guard let initialBody = buildRequestBody(includeImage: supportsVision && screenshotJPEGData != nil) else {
            return .escalate(reason: "encode_failed")
        }

        do {
            var (data, response) = try await urlSession.data(for: makeRequest(body: initialBody))
            var status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if status == 400 && supportsVision && screenshotJPEGData != nil,
               let textOnlyBody = buildRequestBody(includeImage: false) {
                (data, response) = try await urlSession.data(for: makeRequest(body: textOnlyBody))
                status = (response as? HTTPURLResponse)?.statusCode ?? status
            }
            guard (200...299).contains(status) else {
                WingsuitLog.routing.error("System 1 Codex HTTP \(status) from \(modelName, privacy: .public)")
                return .escalate(reason: "system1_http_\(status)")
            }

            let rawText = String(data: data, encoding: .utf8) ?? ""
            var accumulated = ""
            for line in rawText.split(separator: "\n") {
                guard line.hasPrefix("data:") else { continue }
                let jsonStr = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
                guard jsonStr != "[DONE]",
                      let jData = jsonStr.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: jData) as? [String: Any] else {
                    continue
                }
                if let type = obj["type"] as? String, type == "response.output_text.delta",
                   let delta = obj["delta"] as? String {
                    accumulated += delta
                } else if let outputText = obj["output_text"] as? String, accumulated.isEmpty {
                    accumulated = outputText
                }
            }
            let content = accumulated.isEmpty ? rawText : accumulated
            WingsuitLog.routing.notice("System 1 Codex (\(modelName, privacy: .public)) -> \(content, privacy: .public)")
            return parseModelDecision(content, semanticMap: semanticMap, isSpeculative: isSpeculative)
        } catch {
            WingsuitLog.routing.error("System 1 Codex request error (\(modelName, privacy: .public)): \(error.localizedDescription, privacy: .public)")
            return .escalate(reason: "system1_unreachable")
        }
    }

    public static func stripConversationalLeadIn(_ raw: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let leadingFillers = [
            "all right ", "alright ", "okay ", "ok ", "hey wingsuit ", "wingsuit ", "hey ",
            "i want you to ", "i need you to ", "please go ahead and ", "go ahead and ", "can you please ",
            "please ", "can you ", "could you ", "would you ", "will you ",
            "on the screen ", "on screen ",
            "let's go look at ", "lets go look at ", "let's look at ", "lets look at ",
            "go look at ", "look at ", "let's switch to ", "lets switch to ", "let's open ", "lets open ",
            "take me to ", "pull up "
        ]
        var changed = true
        while changed {
            changed = false
            let lower = value.lowercased()
            for filler in leadingFillers where lower.hasPrefix(filler) {
                value = String(value.dropFirst(filler.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                changed = true
                break
            }
            if lower.hasPrefix("can iterm will you ") || lower.hasPrefix("can i term will you ") {
                value = String(value.dropFirst(lower.hasPrefix("can iterm will you ") ? 19 : 20))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                changed = true
            }
        }

        let trailingFillers = [" please", " thanks", " thank you", " now"]
        changed = true
        while changed {
            changed = false
            let lower = value.lowercased()
            for filler in trailingFillers where lower.hasSuffix(filler) {
                value = String(value.dropLast(filler.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                changed = true
                break
            }
        }
        return value.trimmingCharacters(in: CharacterSet(charactersIn: ".!? "))
    }

    public static func parseTabNumber(from lower: String) -> Int? {
        let wordMap: [(token: String, num: Int)] = [
            ("1", 1), ("one", 1), ("first", 1),
            ("2", 2), ("two", 2), ("second", 2),
            ("3", 3), ("three", 3), ("third", 3),
            ("4", 4), ("four", 4), ("fourth", 4),
            ("5", 5), ("five", 5), ("fifth", 5),
            ("6", 6), ("six", 6), ("sixth", 6),
            ("7", 7), ("seven", 7), ("seventh", 7),
            ("8", 8), ("eight", 8), ("eighth", 8),
            ("9", 9), ("nine", 9), ("ninth", 9)
        ]
        let tokens = lower.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
        guard let tabPos = tokens.firstIndex(of: "tab") else { return nil }
        if tabPos + 1 < tokens.count {
            let nextTok = tokens[tabPos + 1]
            if let hit = wordMap.first(where: { $0.token == nextTok }) {
                return hit.num
            }
        }
        if tabPos > 0 {
            let prevTok = tokens[tabPos - 1]
            if let hit = wordMap.first(where: { $0.token == prevTok }) {
                return hit.num
            }
        }
        return nil
    }

    /// Fast deterministic executor for explicit, unambiguous UI commands (works offline even before MLX/System 2 warms up).
    public func deterministicAction(
        for utterance: String,
        semanticMap: SemanticMap?,
        mode: ModeManifest,
        desktopContext: DesktopContext? = nil
    ) -> System1Decision? {
        let stripped = Self.stripConversationalLeadIn(utterance)
        let trimmed = stripped.isEmpty ? utterance.trimmingCharacters(in: .whitespacesAndNewlines) : stripped
        guard !trimmed.isEmpty else { return nil }
        let lower = trimmed.lowercased()
        var allowed = Set(mode.tools)
        if allowed.contains("ui.click") && allowed.contains("app.focus") {
            allowed.formUnion([
                "app.quit", "app.hide", "ui.drag", "menu.click",
                "system.open_url", "system.open_path", "system.window_tile",
                "system.volume", "system.media", "clipboard.read"
            ])
        }

        // Priority 1: Tab switching ("Focus tab three", "next tab", "previous tab", named tab)
        if lower == "next tab" || lower.hasSuffix(" next tab"), allowed.contains("ui.key_chord") {
            let step = ActionStep(tool: "ui.key_chord", arguments: ["key": .string("]"), "modifiers": .array([.string("cmd"), .string("shift")])])
            return .toolCall(step, confidence: 0.96)
        }
        if lower == "previous tab" || lower == "prev tab" || lower == "prior tab" || lower.hasSuffix(" previous tab"),
           allowed.contains("ui.key_chord") {
            let step = ActionStep(tool: "ui.key_chord", arguments: ["key": .string("["), "modifiers": .array([.string("cmd"), .string("shift")])])
            return .toolCall(step, confidence: 0.96)
        }
        if let tabNum = Self.parseTabNumber(from: lower) {
            if allowed.contains("ui.click"),
               let tabNode = semanticMap?.nodes.first(where: { $0.tabIndex == tabNum }) {
                let step = ActionStep(tool: "ui.click", nodeId: tabNode.id, expectedBounds: tabNode.bounds)
                return .toolCall(step, confidence: 0.97)
            }
            if allowed.contains("ui.key_chord") {
                let step = ActionStep(tool: "ui.key_chord", arguments: ["key": .string("\(tabNum)"), "modifiers": .array([.string("cmd")])])
                return .toolCall(step, confidence: 0.94)
            }
        }
        if allowed.contains("menu.click"), lower.hasPrefix("menu ") {
            let menuQuery = String(trimmed.dropFirst(5)).trimmingCharacters(in: .whitespacesAndNewlines)
            if !menuQuery.isEmpty {
                return .toolCall(ActionStep(tool: "menu.click", arguments: ["path": .string(menuQuery)]), confidence: 0.92)
            }
        }

        if lower.contains("tab"), !lower.hasPrefix("menu "), allowed.contains("ui.click"), let semanticMap {
            let tabPool = semanticMap.nodes.filter { $0.tabIndex != nil || $0.subrole == "ocr_chrome" }
            let searchPool = tabPool.isEmpty ? semanticMap.prunedForSystem1(maxNodes: 80) : tabPool
            let rawWords = lower
                .replacingOccurrences(of: ".com", with: "")
                .replacingOccurrences(of: ".org", with: "")
                .replacingOccurrences(of: ".io", with: "")
                .replacingOccurrences(of: ".net", with: "")
                .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
                .map(String.init)
            let stop: Set<String> = ["switch", "to", "focus", "on", "tab", "open", "the", "go", "look", "at", "my", "please", "find", "locate", "show"]
            let queryTokens = rawWords.filter { !stop.contains($0) }
            if !queryTokens.isEmpty,
               !searchPool.isEmpty,
               let namedTab = searchPool.first(where: { node in
                   let nameLower = node.displayName.lowercased()
                   return queryTokens.contains(where: { $0.count >= 3 && nameLower.contains($0) })
               }) {
                let step = ActionStep(tool: "ui.click", nodeId: namedTab.id, expectedBounds: namedTab.bounds)
                return .toolCall(step, confidence: 0.94)
            }
        }

        // Named browser tab search fallback when tab isn't visible in current OCR strip
        if lower.contains("tab"),
           !lower.hasPrefix("menu "),
           !lower.contains("new tab"),
           !lower.contains("close tab"),
           !lower.contains("next tab"),
           !lower.contains("previous tab"),
           allowed.contains("ui.key_chord") && allowed.contains("ui.type_text") {
            let rawWords = lower
                .replacingOccurrences(of: ".com", with: "")
                .replacingOccurrences(of: ".org", with: "")
                .replacingOccurrences(of: ".io", with: "")
                .replacingOccurrences(of: ".net", with: "")
                .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
                .map(String.init)
            let stop: Set<String> = ["switch", "to", "focus", "on", "tab", "open", "the", "go", "look", "at", "my", "please", "find", "locate", "show"]
            let queryTokens = rawWords.filter { !stop.contains($0) && $0.count >= 2 }
            let browserBids = [
                "com.vivaldi.vivaldi", "com.google.chrome", "com.brave.browser",
                "company.thebrowser.browser", "com.apple.safari", "com.microsoft.edgemac"
            ]
            let activeBid = (desktopContext?.frontmostBundleId ?? semanticMap?.bundleId ?? "").lowercased()
            let activeName = (desktopContext?.frontmostAppName ?? semanticMap?.appName ?? "").lowercased()
            let isBrowserFront = browserBids.contains(activeBid) || ["vivaldi", "chrome", "arc", "safari", "brave", "edge"].contains(where: { activeName.contains($0) })
            if !queryTokens.isEmpty, isBrowserFront {
                let queryText = queryTokens.joined(separator: " ")
                if activeBid == "com.vivaldi.vivaldi" || activeName.contains("vivaldi") {
                    let steps = [
                        ActionStep(tool: "ui.key_chord", arguments: ["key": .string("f2"), "modifiers": .array([])]),
                        ActionStep(tool: "ui.type_text", arguments: ["text": .string(queryText)]),
                        ActionStep(tool: "ui.key_chord", arguments: ["key": .string("return"), "modifiers": .array([])])
                    ]
                    return .toolSteps(steps, confidence: 0.90)
                } else if activeBid == "com.apple.safari" || activeName.contains("safari") {
                    let steps = [
                        ActionStep(tool: "ui.key_chord", arguments: ["key": .string("\\"), "modifiers": .array([.string("cmd"), .string("shift")])])
                    ]
                    return .toolSteps(steps, confidence: 0.85)
                } else {
                    let steps = [
                        ActionStep(tool: "ui.key_chord", arguments: ["key": .string("a"), "modifiers": .array([.string("cmd"), .string("shift")])]),
                        ActionStep(tool: "ui.type_text", arguments: ["text": .string(queryText)]),
                        ActionStep(tool: "ui.key_chord", arguments: ["key": .string("return"), "modifiers": .array([])])
                    ]
                    return .toolSteps(steps, confidence: 0.90)
                }
            }
        }

        // Priority 2: Previous / last app switching
        let previousAppPhrases = [
            "switch back", "go back to the last app", "last app", "previous app",
            "last application", "previous application", "last window", "previous window",
            "last application window", "switch back to the last"
        ]
        if previousAppPhrases.contains(where: { lower == $0 || lower.contains($0) }) {
            if let prev = desktopContext?.previousApp, (allowed.contains("app.focus") || allowed.contains("app.launch")) {
                var args: [String: JSONValue] = ["app": .string(prev.name)]
                if let bid = prev.bundleId { args["bundle_id"] = .string(bid) }
                let tool = allowed.contains("app.focus") ? "app.focus" : "app.launch"
                return .toolCall(ActionStep(tool: tool, arguments: args), confidence: 0.96)
            }
            if allowed.contains("ui.key_chord") {
                let step = ActionStep(tool: "ui.key_chord", arguments: ["key": .string("tab"), "modifiers": .array([.string("cmd")])])
                return .toolCall(step, confidence: 0.91)
            }
        }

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

        // 3. Key chords & editing / macOS window shortcuts
        let keyMappings: [(phrases: [String], key: String, modifiers: [String])] = [
            (["press enter", "hit enter", "press return", "hit return"], "return", []),
            (["press tab", "hit tab"], "tab", []),
            (["press escape", "hit escape"], "escape", []),
            (["press space", "hit space"], "space", []),
            (["copy that", "copy selection", "command c"], "c", ["cmd"]),
            (["paste that", "paste here", "command v"], "v", ["cmd"]),
            (["undo that", "command z"], "z", ["cmd"]),
            (["redo that", "redo"], "z", ["cmd", "shift"]),
            (["select all", "highlight all"], "a", ["cmd"]),
            (["save file", "save changes", "save"], "s", ["cmd"]),
            (["cut that", "cut selection", "cut"], "x", ["cmd"]),
            (["new tab", "open tab"], "t", ["cmd"]),
            (["new window", "open new window"], "n", ["cmd"]),
            (["close tab"], "w", ["cmd"]),
            (["close window", "close this window", "close current window", "close setup", "close wingsuit setup", "close settings", "close panel"], "w", ["cmd"]),
            (["minimize window", "minimize this window", "minimize"], "m", ["cmd"]),
            (["hide window", "hide this app", "hide app", "hide this"], "h", ["cmd"]),
            (["quit this app", "quit current app"], "q", ["cmd"]),
            (["full screen", "fullscreen", "toggle full screen", "enter full screen", "exit full screen"], "f", ["cmd", "ctrl"]),
            (["refresh page", "refresh", "reload page", "reload"], "r", ["cmd"]),
            (["open settings", "open preferences", "settings", "preferences"], ",", ["cmd"]),
            (["go back", "navigate back"], "[", ["cmd"]),
            (["go forward", "navigate forward"], "]", ["cmd"]),
            (["zoom in", "make bigger"], "=", ["cmd"]),
            (["zoom out", "make smaller"], "-", ["cmd"]),
            (["reset zoom", "actual size"], "0", ["cmd"]),
            (["page down", "next page"], "pagedown", []),
            (["page up", "previous page"], "pageup", []),
            (["scroll to top", "top of page", "go to top"], "up", ["cmd"]),
            (["scroll to bottom", "bottom of page", "go to bottom"], "down", ["cmd"]),
            (["play pause", "toggle play", "play", "pause"], "space", [])
        ]
        if allowed.contains("ui.key_chord") {
            if ["quit", "quit app", "quit this app"].contains(lower) {
                let step = ActionStep(
                    tool: "ui.key_chord",
                    arguments: ["key": .string("q"), "modifiers": .array([.string("cmd")])]
                )
                return .toolCall(step, confidence: 0.95)
            }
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

        // 3.5 Multi-step find, web search, and URL navigation
        if allowed.contains("ui.key_chord") && allowed.contains("ui.type_text") {
            for findPrefix in ["search page for ", "find in page ", "find "] where lower.hasPrefix(findPrefix) {
                let query = String(trimmed.dropFirst(findPrefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                if !query.isEmpty && !lower.contains("finder") {
                    let steps = [
                        ActionStep(tool: "ui.key_chord", arguments: ["key": .string("f"), "modifiers": .array([.string("cmd")])]),
                        ActionStep(tool: "ui.type_text", arguments: ["text": .string(query)]),
                        ActionStep(tool: "ui.key_chord", arguments: ["key": .string("return"), "modifiers": .array([])])
                    ]
                    return .toolSteps(steps, confidence: 0.93)
                }
            }

            for searchPrefix in ["search web for ", "search for ", "google "] where lower.hasPrefix(searchPrefix) {
                let query = String(trimmed.dropFirst(searchPrefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                if !query.isEmpty {
                    let steps = [
                        ActionStep(tool: "ui.key_chord", arguments: ["key": .string("l"), "modifiers": .array([.string("cmd")])]),
                        ActionStep(tool: "ui.type_text", arguments: ["text": .string(query)]),
                        ActionStep(tool: "ui.key_chord", arguments: ["key": .string("return"), "modifiers": .array([])])
                    ]
                    return .toolSteps(steps, confidence: 0.93)
                }
            }

            for navPrefix in ["navigate to ", "go to ", "open "] where lower.hasPrefix(navPrefix) {
                let rawDest = String(trimmed.dropFirst(navPrefix.count))
                    .trimmingCharacters(in: CharacterSet(charactersIn: " .,!?\"'"))
                let destLower = rawDest.lowercased()
                if Self.looksLikeURLOrDomain(destLower) {
                    let steps = [
                        ActionStep(tool: "ui.key_chord", arguments: ["key": .string("l"), "modifiers": .array([.string("cmd")])]),
                        ActionStep(tool: "ui.type_text", arguments: ["text": .string(rawDest)]),
                        ActionStep(tool: "ui.key_chord", arguments: ["key": .string("return"), "modifiers": .array([])])
                    ]
                    return .toolSteps(steps, confidence: 0.94)
                }
            }
        }

        // 3.6 Quit / Close / Hide Application by name (before UI fuzzy matching!)
        let quitPrefixes = ["quit app ", "quit ", "close app ", "close ", "exit ", "terminate "]
        if allowed.contains("app.quit") {
            for prefix in quitPrefixes where lower.hasPrefix(prefix) {
                let rawTarget = String(trimmed.dropFirst(prefix.count))
                let normalized = DesktopContext.phoneticNormalizeAppQuery(rawTarget)
                let normLower = normalized.lowercased()
                let isWindowPhrase = ["tab", "window", "this window", "current window", "setup", "wingsuit setup", "panel", "settings"]
                    .contains(normLower)
                if !normalized.isEmpty, !isWindowPhrase {
                    if let running = desktopContext?.resolveRunningApp(matching: rawTarget) {
                        var args: [String: JSONValue] = ["app": .string(running.name)]
                        if let bid = running.bundleId { args["bundle_id"] = .string(bid) }
                        return .toolCall(ActionStep(tool: "app.quit", arguments: args), confidence: 0.95)
                    }
                    if ["system settings", "system preferences", "activity monitor"].contains(normLower)
                        || lower.hasSuffix(" app") || lower.hasSuffix(" application") {
                        return .toolCall(ActionStep(tool: "app.quit", arguments: ["app": .string(normalized)]), confidence: 0.93)
                    }
                }
            }
        }
        if allowed.contains("app.hide"), lower.hasPrefix("hide ") {
            let rawTarget = String(trimmed.dropFirst(5))
            if let running = desktopContext?.resolveRunningApp(matching: rawTarget) {
                var args: [String: JSONValue] = ["app": .string(running.name)]
                if let bid = running.bundleId { args["bundle_id"] = .string(bid) }
                return .toolCall(ActionStep(tool: "app.hide", arguments: args), confidence: 0.94)
            }
        }

        // 3.7 Window tiling, Volume / Media, Folders, Menu Bar & Clipboard
        if allowed.contains("system.window_tile") {
            let tileMappings: [(phrases: [String], layout: String)] = [
                (["tile left", "snap left", "left half", "move window left", "snap window left"], "left_half"),
                (["tile right", "snap right", "right half", "move window right", "snap window right"], "right_half"),
                (["tile top", "snap top", "top half"], "top_half"),
                (["tile bottom", "snap bottom", "bottom half"], "bottom_half"),
                (["maximize window", "maximize", "full screen window"], "maximize"),
                (["center window", "center this window"], "center")
            ]
            for mapping in tileMappings where mapping.phrases.contains(where: { lower == $0 || lower.hasPrefix($0 + " ") }) {
                return .toolCall(ActionStep(tool: "system.window_tile", arguments: ["layout": .string(mapping.layout)]), confidence: 0.95)
            }
        }
        if allowed.contains("system.volume") {
            if ["volume up", "turn up volume", "turn up the volume", "louder", "increase volume"].contains(lower) {
                return .toolCall(ActionStep(tool: "system.volume", arguments: ["action": .string("up")]), confidence: 0.95)
            }
            if ["volume down", "turn down volume", "turn down the volume", "quieter", "lower volume", "decrease volume"].contains(lower) {
                return .toolCall(ActionStep(tool: "system.volume", arguments: ["action": .string("down")]), confidence: 0.95)
            }
            if ["mute audio", "mute volume", "mute sound"].contains(lower) {
                return .toolCall(ActionStep(tool: "system.volume", arguments: ["action": .string("mute")]), confidence: 0.95)
            }
            if ["unmute", "unmute audio", "unmute volume"].contains(lower) {
                return .toolCall(ActionStep(tool: "system.volume", arguments: ["action": .string("unmute")]), confidence: 0.95)
            }
        }
        if allowed.contains("system.media") {
            if ["next track", "next song", "skip track", "skip song"].contains(lower) {
                return .toolCall(ActionStep(tool: "system.media", arguments: ["action": .string("next")]), confidence: 0.95)
            }
            if ["previous track", "previous song", "prev track"].contains(lower) {
                return .toolCall(ActionStep(tool: "system.media", arguments: ["action": .string("previous")]), confidence: 0.95)
            }
        }
        if allowed.contains("system.open_path") {
            let folderMap: [(phrases: [String], path: String)] = [
                (["open downloads", "open downloads folder", "show downloads"], "~/Downloads"),
                (["open desktop", "open desktop folder"], "~/Desktop"),
                (["open documents", "open documents folder"], "~/Documents"),
                (["open home folder"], "~")
            ]
            for item in folderMap where item.phrases.contains(lower) {
                return .toolCall(ActionStep(tool: "system.open_path", arguments: ["path": .string(item.path)]), confidence: 0.94)
            }
        }
        if allowed.contains("clipboard.read"), ["read clipboard", "what's in clipboard", "show clipboard"].contains(lower) {
            return .toolCall(ActionStep(tool: "clipboard.read", arguments: [:]), confidence: 0.94)
        }
        if allowed.contains("menu.click"), lower.hasPrefix("menu ") {
            let menuQuery = String(trimmed.dropFirst(5)).trimmingCharacters(in: .whitespacesAndNewlines)
            if !menuQuery.isEmpty {
                return .toolCall(ActionStep(tool: "menu.click", arguments: ["path": .string(menuQuery)]), confidence: 0.92)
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

        // Bare running app or browser alias (1-3 words, e.g. "Vivaldi", "browser", "the browser", "eye term")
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
        let normalizedStandalone = DesktopContext.phoneticNormalizeAppQuery(trimmed).lowercased()
        if ["browser", "web browser", "default browser"].contains(normalizedStandalone),
           (allowed.contains("app.focus") || allowed.contains("app.launch")) {
            let target = desktopContext?.defaultBrowserName ?? "browser"
            let tool = allowed.contains("app.focus") ? "app.focus" : "app.launch"
            return .toolCall(ActionStep(tool: tool, arguments: ["app": .string(target)]), confidence: 0.91)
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

        let targetTools: [(prefixes: [String], tool: String, minScore: Double)] = [
            (["double click ", "double-click "], "ui.double_click", 0.62),
            (["right click ", "right-click ", "context click "], "ui.right_click", 0.62),
            (["hover over ", "hover ", "move to ", "point at "], "ui.hover", 0.62),
            (["run ", "execute ", "trigger "], "ui.click", 0.72),
            (["locate ", "find button ", "click on ", "click ", "tap on ", "tap ", "press ", "select "], "ui.click", 0.60)
        ]
        for entry in targetTools {
            if entry.prefixes.contains(where: { lower.hasPrefix($0) }), allowed.contains(entry.tool) {
                if let match = fuzzyMatchNode(utterance: trimmed, semanticMap: semanticMap), match.score >= entry.minScore {
                    let step = ActionStep(
                        tool: entry.tool,
                        nodeId: match.node.id,
                        expectedBounds: match.node.bounds
                    )
                    return .toolCall(step, confidence: match.score)
                }
            }
        }

        // 6. Direct high-confidence visible/OCR target match (e.g. "Look at the Walmart")
        if allowed.contains("ui.click"),
           let match = fuzzyMatchNode(utterance: trimmed, semanticMap: semanticMap),
           match.score >= 0.78 {
            let step = ActionStep(tool: "ui.click", nodeId: match.node.id, expectedBounds: match.node.bounds)
            return .toolCall(step, confidence: match.score)
        }

        return nil
    }

    private static func looksLikeURLOrDomain(_ rawLower: String) -> Bool {
        guard !rawLower.isEmpty,
              !rawLower.contains(" "),
              !rawLower.hasSuffix(".app") else {
            return false
        }
        if rawLower.hasPrefix("http://") || rawLower.hasPrefix("https://") || rawLower.hasPrefix("localhost") {
            return true
        }
        return rawLower.range(
            of: #"^[a-z0-9-]+(\.[a-z0-9-]+)+(\:[0-9]+)?(/.*)?$"#,
            options: .regularExpression
        ) != nil
    }

    /// Splits multi-clause utterances (e.g. `"Go to my browser, find the Gemini tab"`,
    /// `"In the browser, click on Christmas Gift Ideas"`, `"Switch to Vivaldi and refresh"`)
    /// sequentially while preserving single-clause targets like `"Click Save and Continue"`.
    public static func splitCompoundClauses(_ utterance: String) -> [String] {
        let trimmed = utterance.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let lower = trimmed.lowercased()

        // Context prefix conversion: "In the browser, click X" -> ["Switch to the browser", "click X"]
        if lower.hasPrefix("in ") || lower.hasPrefix("on ") {
            if let commaIdx = trimmed.firstIndex(of: ",") {
                let rawAppPart = String(trimmed[..<commaIdx])
                    .replacingOccurrences(of: #"^(?:in|on)\s+"#, with: "", options: [.regularExpression, .caseInsensitive])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let afterComma = String(trimmed[trimmed.index(after: commaIdx)...])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !rawAppPart.isEmpty,
                   rawAppPart.split(whereSeparator: \.isWhitespace).count <= 4,
                   startsWithActionVerb(afterComma) {
                    return ["Switch to \(rawAppPart)"] + splitCompoundClauses(afterComma)
                }
            }
        }

        let delimiters = [", then ", "; ", " and then ", " then ", ", ", " and "]
        for delim in delimiters {
            if let range = lower.range(of: delim) {
                let left = String(trimmed[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                let right = String(trimmed[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !left.isEmpty, !right.isEmpty, startsWithActionVerb(right) {
                    return [left] + splitCompoundClauses(right)
                }
            }
        }
        return [trimmed]
    }

    private static func startsWithActionVerb(_ clause: String) -> Bool {
        let l = stripConversationalLeadIn(clause).lowercased()
        let actionPrefixes = [
            "click ", "tap ", "press ", "hit ", "hover ", "highlight ", "locate ",
            "find ", "open ", "launch ", "switch ", "focus ", "go to ", "navigate to ",
            "type ", "write ", "scroll ", "close ", "quit ", "minimize", "maximize",
            "tile ", "snap ", "refresh", "reload", "select ", "google ", "search ", "menu "
        ]
        return actionPrefixes.contains(where: { l.hasPrefix($0) || l == $0.trimmingCharacters(in: .whitespaces) })
    }

    public func fuzzyMatchNode(utterance: String, semanticMap: SemanticMap?) -> (node: SemanticNode, score: Double)? {
        guard let map = semanticMap else { return nil }
        let candidates = map.prunedForSystem1(maxNodes: 120)
        let uttLower = utterance.lowercased()
            .replacingOccurrences(of: ".com", with: "")
            .replacingOccurrences(of: ".org", with: "")
            .replacingOccurrences(of: ".io", with: "")
            .replacingOccurrences(of: ".net", with: "")
        let uttTokens = Set(uttLower.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init))
        let stopWords: Set<String> = [
            "the", "a", "an", "click", "tap", "press", "hover", "highlight", "locate",
            "on", "button", "tab", "switch", "look", "at", "open", "focus", "find",
            "conversation", "chat", "item", "link", "option", "entry",
            "please", "let's", "lets", "go", "to", "com", "org", "io", "net"
        ]
        let queryTokens = uttTokens.subtracting(stopWords)
        guard !queryTokens.isEmpty else { return nil }

        var bestNode: SemanticNode?
        var bestScore = 0.0

        for node in candidates {
            let nameLower = node.displayName.lowercased()
            let tabBoost = (node.tabIndex != nil || node.subrole == "ocr_chrome") ? 0.08 : 0.0

            if nameLower.count >= 2 && uttLower.contains(nameLower) {
                let score = min(0.98, 0.90 + tabBoost)
                if score > bestScore {
                    bestScore = score
                    bestNode = node
                }
                continue
            }

            if queryTokens.contains(where: { $0.count >= 4 && nameLower.contains($0) }) {
                let score = min(0.96, 0.86 + tabBoost)
                if score > bestScore {
                    bestScore = score
                    bestNode = node
                }
                continue
            }

            let nodeTokens = Set(nameLower.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init))
            guard !nodeTokens.isEmpty else { continue }
            let overlap = queryTokens.intersection(nodeTokens).count
            let rawScore = Double(overlap) / Double(max(queryTokens.count, nodeTokens.count))
            let score = overlap > 0 ? min(0.95, rawScore + tabBoost) : 0.0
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
        Wingsuit macOS System 1 (\(mode.id)). Return ONLY one compact JSON object.
        Built-in tools: ui.click, ui.double_click, ui.right_click, ui.hover, ui.scroll, ui.drag, ui.type_text, ui.key_chord, app.focus, app.launch, app.quit, app.hide, menu.click, system.open_url, system.open_path, system.window_tile, system.volume, system.media, hud.highlight_node, clipboard.read, clipboard.write, hud.render_card.
        Extra mode/MCP tools: \(allowedTools.joined(separator: ", ")).
        Speculative: \(isSpeculative).
        Examples:
        - Click element from list: {"tool":"ui.click","node_id":"ocr_12","arguments":{},"confidence":0.95,"reason":"click target text"}
        - Click visual icon by normalized coords (0..1): {"tool":"ui.click","arguments":{"nx":0.18,"ny":0.42},"confidence":0.85,"reason":"click icon"}
        - Focus/quit app: {"tool":"app.quit","arguments":{"app":"System Settings"},"confidence":0.95,"reason":"quit app"}
        - Menu item: {"tool":"menu.click","arguments":{"path":"File > New Tab"},"confidence":0.94,"reason":"menu item"}
        - Multi-step sequence: {"steps":[{"tool":"app.focus","arguments":{"app":"Vivaldi"}},{"tool":"ui.key_chord","arguments":{"key":"f2","modifiers":[]}},{"tool":"ui.type_text","arguments":{"text":"Gemini"}}],"confidence":0.9,"reason":"find browser tab"}
        - Multi-step/unclear: {"escalate":true,"reason":"multi_step_goal","confidence":0.3}
        CRITICAL RULES:
        1) Copy node_id EXACTLY as printed (`ax_N` OR `ocr_N`) — NEVER convert `ocr_N` into `ax_N`.
        2) NEVER invent a node_id not listed in the semantic table; use `arguments.nx`/`ny` (0..1 normalized within window) for unlabeled icons visible in the screenshot.
        3) Put app names in `arguments.app`, never in `node_id`.
        """
    }

    private func buildUserPrompt(
        utterance: String,
        kind: UtteranceKind,
        semanticMap: SemanticMap?,
        desktopContext: DesktopContext?
    ) -> String {
        let contextHeader = desktopContext?.promptSummary() ?? ""
        let mapTSV = semanticMap?.compactTSV(maxNodes: 80) ?? "SemanticMap: unavailable"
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

        if let rawSteps = payload.steps, !rawSteps.isEmpty {
            var resolvedSteps: [ActionStep] = []
            for rawStep in rawSteps {
                switch resolveModelStep(
                    tool: rawStep.tool,
                    rawNodeId: rawStep.nodeId,
                    rawArgs: rawStep.arguments ?? [:],
                    reason: payload.reason,
                    semanticMap: semanticMap,
                    isSpeculative: isSpeculative
                ) {
                case .success(let step):
                    resolvedSteps.append(step)
                case .failure(let err):
                    return .escalate(reason: err.reason)
                }
            }
            return resolvedSteps.count == 1
                ? .toolCall(resolvedSteps[0], confidence: confidence)
                : .toolSteps(resolvedSteps, confidence: confidence)
        }

        guard let tool = payload.tool, !tool.isEmpty else {
            return .escalate(reason: "missing_tool")
        }

        switch resolveModelStep(
            tool: tool,
            rawNodeId: payload.nodeId,
            rawArgs: payload.arguments ?? [:],
            reason: payload.reason,
            semanticMap: semanticMap,
            isSpeculative: isSpeculative
        ) {
        case .success(let step):
            return .toolCall(step, confidence: confidence)
        case .failure(let err):
            return .escalate(reason: err.reason)
        }
    }

    private struct EscalationReasonError: Error {
        let reason: String
    }

    private func resolveModelStep(
        tool: String,
        rawNodeId: String?,
        rawArgs: [String: JSONValue],
        reason: String?,
        semanticMap: SemanticMap?,
        isSpeculative: Bool
    ) -> Result<ActionStep, EscalationReasonError> {
        var args = rawArgs
        var resolvedNodeId = rawNodeId ?? args["node_id"]?.stringValue
        args.removeValue(forKey: "node_id")

        if tool == "app.focus" || tool == "app.launch" || tool == "app.quit" || tool == "app.hide" {
            if let nid = resolvedNodeId, !nid.hasPrefix("ax_") && !nid.hasPrefix("ocr_") {
                if args["app"] == nil && args["app_name"] == nil && args["name"] == nil && args["bundle_id"] == nil {
                    args["app"] = .string(nid)
                }
                resolvedNodeId = nil
            }
        }

        if let nid = resolvedNodeId, semanticMap?.node(id: nid) == nil {
            // 1. Recover if the VLM emitted "ax_N" for an existing "ocr_N" entry
            if nid.hasPrefix("ax_") {
                let candidateOCR = "ocr_" + String(nid.dropFirst(3))
                if semanticMap?.node(id: candidateOCR) != nil {
                    resolvedNodeId = candidateOCR
                }
            }
            // 2. Keep pure coordinate targeting if valid x/y or nx/ny was supplied
            if let stillMissing = resolvedNodeId, semanticMap?.node(id: stillMissing) == nil {
                let hasCoords = (args["x"]?.doubleValue != nil && args["y"]?.doubleValue != nil)
                    || (args["nx"]?.doubleValue != nil && args["ny"]?.doubleValue != nil)
                if hasCoords {
                    resolvedNodeId = nil
                } else if let reason, !reason.isEmpty,
                          let matched = fuzzyMatchNode(utterance: reason, semanticMap: semanticMap),
                          matched.score >= 0.78 {
                    resolvedNodeId = matched.node.id
                } else {
                    return .failure(EscalationReasonError(reason: "hallucinated_node_id_\(stillMissing)"))
                }
            }
        }

        let expectedBounds = resolvedNodeId.flatMap { id in semanticMap?.node(id: id)?.bounds }
        return .success(ActionStep(
            tool: tool,
            nodeId: resolvedNodeId,
            expectedBounds: expectedBounds,
            arguments: args,
            isSpeculative: isSpeculative
        ))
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
                    "arguments": .object(["type": .string("object")]),
                    "steps": .object([
                        "type": .string("array"),
                        "items": .object([
                            "type": .string("object"),
                            "properties": .object([
                                "tool": .object(["type": .string("string")]),
                                "node_id": .object(["type": .string("string")]),
                                "arguments": .object(["type": .string("object")])
                            ])
                        ])
                    ])
                ])
            ])
        ])
    ])
}
