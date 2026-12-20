import Foundation
import WingsuitCore
import WingsuitSensors

public struct System2EscalationRequest: Codable, Sendable {
    public let modeId: String
    public let utterance: String
    public let kind: UtteranceKind
    public let reason: String
    public let semanticMap: SemanticMap?
    public let screenshotPngBase64: String?
    public let context: [String: JSONValue]
    public let history: [UtteranceRecord]

    enum CodingKeys: String, CodingKey {
        case modeId = "mode_id"
        case utterance
        case kind
        case reason
        case semanticMap = "semantic_map"
        case screenshotPngBase64 = "screenshot_png_base64"
        case context
        case history
    }

    public init(
        modeId: String,
        utterance: String,
        kind: UtteranceKind,
        reason: String,
        semanticMap: SemanticMap?,
        screenshotPngBase64: String?,
        context: [String: JSONValue],
        history: [UtteranceRecord]
    ) {
        self.modeId = modeId
        self.utterance = utterance
        self.kind = kind
        self.reason = reason
        self.semanticMap = semanticMap
        self.screenshotPngBase64 = screenshotPngBase64
        self.context = context
        self.history = history
    }
}

public struct ModeUpsertPayload: Codable, Sendable, Equatable {
    public let id: String?
    public let yaml: String
}

public struct System2Response: Codable, Sendable, Equatable {
    public let steps: [ActionStep]?
    public let cards: [CoachCard]?
    public let overlays: [OverlayItem]?
    public let modeUpsert: ModeUpsertPayload?
    public let message: String?

    enum CodingKeys: String, CodingKey {
        case steps
        case cards
        case overlays
        case modeUpsert = "mode_upsert"
        case message
    }

    public init(
        steps: [ActionStep]? = nil,
        cards: [CoachCard]? = nil,
        overlays: [OverlayItem]? = nil,
        modeUpsert: ModeUpsertPayload? = nil,
        message: String? = nil
    ) {
        self.steps = steps
        self.cards = cards
        self.overlays = overlays
        self.modeUpsert = modeUpsert
        self.message = message
    }
}

private struct OpenCodeServiceState: Decodable {
    let url: String?
    let password: String?

    var basicAuthHeader: String? {
        guard let password, !password.isEmpty else { return nil }
        let token = Data("opencode:\(password)".utf8).base64EncodedString()
        return "Basic \(token)"
    }
}

public enum System2Error: Error, LocalizedError, Sendable {
    case missingEndpoint
    case invalidEndpoint(String)
    case httpError(Int, String)
    case cliNotFound(String)

    public var errorDescription: String? {
        switch self {
        case .missingEndpoint:
            return "No System 2 endpoint configured for active mode."
        case .invalidEndpoint(let raw):
            return "Invalid System 2 endpoint URL: \(raw)"
        case .httpError(let code, let body):
            return "System 2 endpoint returned HTTP \(code): \(body)"
        case .cliNotFound(let cli):
            return "Local coding agent CLI '\(cli)' not found in PATH."
        }
    }
}

/// System 2 deep planner & agent dispatcher supporting 3 explicit wire adapters:
/// 1. `openai_chat` (`POST /v1/chat/completions`)
/// 2. `anthropic_messages` (`POST /v1/messages` with ephemeral prompt caching)
/// 3. `agent_dispatch` (OpenCode HTTP `:4096`, `claude -p`, `codex exec`, `hermes`)
/// plus `AppleIntelligenceClient` zero-config on-device fallback.
public final class System2Client: @unchecked Sendable {
    private let providerManager: ProviderManager?
    private let appleIntelligence: AppleIntelligenceClient
    private let urlSession: URLSession
    private let openCodeStateURL: URL

    public init(
        providerManager: ProviderManager? = nil,
        appleIntelligence: AppleIntelligenceClient = AppleIntelligenceClient(),
        urlSession: URLSession = .shared,
        openCodeStateURL: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".local/state/opencode/service.json")
    ) {
        self.providerManager = providerManager
        self.appleIntelligence = appleIntelligence
        self.urlSession = urlSession
        self.openCodeStateURL = openCodeStateURL
    }

    public func escalate(
        request payload: System2EscalationRequest,
        mode: ModeManifest
    ) async throws -> System2Response {
        let resolvedProfile: ProviderProfile?
        if let providerId = mode.routing.system2?.providerId, let byId = providerManager?.profile(id: providerId) {
            resolvedProfile = byId
        } else if let endpoint = mode.routing.system2?.endpoint, let matched = providerManager?.matchProfile(byBaseURL: endpoint) {
            resolvedProfile = matched
        } else {
            resolvedProfile = providerManager?.defaultProfile(for: .system2)
        }

        if let profile = resolvedProfile {
            if profile.wireProtocol != .appleFoundationModels,
               case .exceeded(let reason, let action, _, _) = providerManager?.usageTracker.checkBudget(for: profile) {
                if action == .fallbackToLocal {
                    if let card = await appleIntelligence.generateCardResponse(prompt: payload.utterance, title: "Local Fallback (Budget)") {
                        return System2Response(cards: [card], message: card.bullets.first)
                    }
                }
                let card = CoachCard(
                    title: "Provider Budget Reached",
                    bullets: [reason],
                    accentHex: "#F59E0B",
                    ttlSeconds: 4.5
                )
                return System2Response(cards: [card], message: reason)
            }

            switch profile.wireProtocol {
            case .appleFoundationModels:
                if payload.reason == "hud_answer" {
                    if let card = await appleIntelligence.generateCardResponse(prompt: payload.utterance, title: "Apple Intelligence") {
                        return System2Response(cards: [card], message: card.bullets.first)
                    }
                    return System2Response(message: "Apple Intelligence unavailable on this Mac.")
                } else {
                    let snippet = String(payload.utterance.prefix(64))
                    let card = CoachCard(
                        title: "Action Not Matched",
                        bullets: ["Couldn't run \"\(snippet)\" as a desktop action."],
                        accentHex: "#F59E0B",
                        ttlSeconds: 3.5
                    )
                    return System2Response(cards: [card], message: nil)
                }

            case .anthropicMessages:
                return try await invokeAnthropicMessages(payload: payload, profile: profile, mode: mode)

            case .openaiChat, .geminiLiveInteractions:
                return try await invokeOpenAIChat(payload: payload, profile: profile, mode: mode)

            case .agentDispatch:
                if profile.baseURL.hasPrefix("cli://") {
                    return try await dispatchToLocalAgent(agentId: profile.id, prompt: payload.utterance)
                }
                let endpointRaw = (mode.routing.system2?.endpoint.isEmpty == false ? mode.routing.system2?.endpoint : nil)
                    ?? "\(profile.baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/")))/session/\(mode.id)/message"
                return try await postAgentWebhook(payload: payload, endpointRaw: endpointRaw, profile: profile)
            }
        }

        guard let endpointRaw = mode.routing.system2?.endpoint, !endpointRaw.isEmpty else {
            throw System2Error.missingEndpoint
        }
        return try await postAgentWebhook(payload: payload, endpointRaw: endpointRaw, profile: nil)
    }

    /// Direct background prompt dispatch to a named local coding agent (`OpenCode`, `Claude Code`, `Codex`, `Hermes`).
    public func dispatchToLocalAgent(agentId: String, prompt: String) async throws -> System2Response {
        let profile = providerManager?.profile(id: agentId)
        let kind = profile?.kind ?? inferKind(agentId: agentId)

        switch kind {
        case .opencode:
            let base = (profile?.baseURL ?? WingsuitConfig.defaultSystem2BaseURL).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if let httpResp = try? await postAgentWebhook(
                payload: System2EscalationRequest(
                    modeId: "auto",
                    utterance: prompt,
                    kind: .command,
                    reason: "agent_dispatch",
                    semanticMap: nil,
                    screenshotPngBase64: nil,
                    context: [:],
                    history: []
                ),
                endpointRaw: "\(base)/session/wingsuit/message",
                profile: profile
            ) {
                return httpResp
            }
            return try await runAgentCLI(binary: "opencode", arguments: ["run", prompt])

        case .claudeCode:
            return try await runAgentCLI(binary: "claude", arguments: ["-p", prompt, "--output-format", "text"])

        case .codexCLI:
            return try await runAgentCLI(binary: "codex", arguments: ["exec", "--skip-git-repo-check", prompt])

        case .hermes:
            return try await runAgentCLI(binary: "hermes", arguments: ["-z", prompt])

        default:
            if let profile {
                return try await invokeOpenAIChat(
                    payload: System2EscalationRequest(
                        modeId: "auto",
                        utterance: prompt,
                        kind: .command,
                        reason: "agent_dispatch",
                        semanticMap: nil,
                        screenshotPngBase64: nil,
                        context: [:],
                        history: []
                    ),
                    profile: profile,
                    mode: nil
                )
            }
            throw System2Error.missingEndpoint
        }
    }

    /// Answers a conversational or screen-aware assistant query (`"Hey Wingsuit ..."`)
    /// using the configured System 2 provider (OpenAI / Anthropic / OpenRouter / Gemini) or Apple Intelligence fallback.
    public func answerQuery(prompt: String, screenContext: String? = nil) async -> CoachCard? {
        let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPrompt.isEmpty else { return nil }

        let userText: String
        if let screenContext, !screenContext.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            userText = "Active screen context:\n\(screenContext)\n\nQuestion: \(trimmedPrompt)"
        } else {
            userText = trimmedPrompt
        }

        let sysPrompt = """
        You are Wingsuit, a concise macOS voice & desktop assistant.
        Answer directly in 1 to 4 brief, helpful sentences or bullet points without JSON or markdown headers.
        """

        if let profile = providerManager?.defaultProfile(for: .system2) {
            if profile.wireProtocol != .appleFoundationModels,
               case .exceeded(let reason, let action, _, _) = providerManager?.usageTracker.checkBudget(for: profile) {
                if action == .fallbackToLocal {
                    if let card = await appleIntelligence.generateCardResponse(prompt: userText, title: "Wingsuit Local") {
                        return CoachCard(
                            title: card.title,
                            bullets: card.bullets,
                            accentHex: card.accentHex,
                            ttlSeconds: card.ttlSeconds
                        )
                    }
                }
                return CoachCard(
                    title: "Provider Budget Reached",
                    bullets: [reason],
                    accentHex: "#F59E0B",
                    ttlSeconds: 4.5
                )
            }

            do {
                switch profile.wireProtocol {
                case .openaiChat, .geminiLiveInteractions:
                    let text = try await invokeOpenAIChatText(
                        systemPrompt: sysPrompt,
                        userText: userText,
                        profile: profile
                    )
                    providerManager?.usageTracker.recordTokenUsage(
                        provider: profile,
                        modelId: profile.effectiveModel(for: .system2),
                        inputTokens: max(1, (sysPrompt.count + userText.count) / 4),
                        outputTokens: max(1, text.count / 4)
                    )
                    if let card = Self.makeAnswerCard(title: profile.name, text: text) {
                        return card
                    }
                case .anthropicMessages:
                    let text = try await invokeAnthropicText(
                        systemPrompt: sysPrompt,
                        userText: userText,
                        profile: profile
                    )
                    providerManager?.usageTracker.recordTokenUsage(
                        provider: profile,
                        modelId: profile.effectiveModel(for: .system2),
                        inputTokens: max(1, (sysPrompt.count + userText.count) / 4),
                        outputTokens: max(1, text.count / 4)
                    )
                    if let card = Self.makeAnswerCard(title: profile.name, text: text) {
                        return card
                    }
                case .appleFoundationModels, .agentDispatch:
                    break
                }
            } catch {
                WingsuitLog.routing.warning("System 2 query answer failed (\(profile.name, privacy: .public)): \(error.localizedDescription, privacy: .public); falling back to Apple Intelligence")
            }
        }

        if let card = await appleIntelligence.generateCardResponse(prompt: userText, title: "Wingsuit") {
            return CoachCard(
                id: card.id,
                title: card.title,
                subtitle: card.subtitle,
                bullets: card.bullets,
                accentHex: card.accentHex,
                ttlSeconds: 8.5
            )
        }
        return nil
    }

    private static func makeAnswerCard(title: String, text: String) -> CoachCard? {
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        let lines = cleaned
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "^[-*•]\\s*", with: "", options: .regularExpression) }
            .filter { !$0.isEmpty }
        let bullets = lines.isEmpty ? [String(cleaned.prefix(400))] : Array(lines.prefix(4)).map { String($0.prefix(240)) }
        return CoachCard(
            title: title,
            bullets: bullets,
            accentHex: "#8B5CF6",
            ttlSeconds: 8.5
        )
    }

    // MARK: - Wire Adapters

    private func invokeOpenAIChat(
        payload: System2EscalationRequest,
        profile: ProviderProfile,
        mode: ModeManifest?
    ) async throws -> System2Response {
        let sysPrompt = """
        You are Wingsuit System 2 planner. Reply with JSON matching:
        {"steps":[{"tool":"ui.click","node_id":"ax_1","arguments":{}}],"cards":[{"title":"...","bullets":["..."]}],"message":"short 1-sentence summary"}
        """
        let mapTSV = payload.semanticMap?.compactTSV(maxNodes: 45) ?? "No semantic map"
        let userText = "Utterance: \(payload.utterance)\nReason: \(payload.reason)\n\(mapTSV)"
        let content = try await invokeOpenAIChatText(systemPrompt: sysPrompt, userText: userText, profile: profile)
        return parseModelJSONOrText(content, title: mode?.name ?? profile.name)
    }

    private func invokeOpenAIChatText(
        systemPrompt: String,
        userText: String,
        profile: ProviderProfile
    ) async throws -> String {
        let base = profile.baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))

        if base.contains("chatgpt.com/backend-api/codex") {
            return try await invokeChatGPTCodexText(
                baseURL: base,
                profile: profile,
                systemPrompt: systemPrompt,
                userText: userText
            )
        }

        var endpointBase = base
        var extraHeaders = providerManager?.authorizationHeaders(for: profile.id) ?? [:]
        if profile.kind == .githubCopilot,
           let ghToken = providerManager?.oauthTokenSet(for: profile.id)?.accessToken,
           let exchanged = try? await providerManager?.exchangeGitHubCopilotToken(githubToken: ghToken) {
            endpointBase = exchanged.endpoint.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            extraHeaders["Authorization"] = "Bearer \(exchanged.token)"
            extraHeaders["Editor-Version"] = "vscode/1.99.0"
            extraHeaders["Openai-Intent"] = "conversation-panel"
        }

        guard let url = URL(string: "\(endpointBase)/chat/completions") else {
            throw System2Error.invalidEndpoint(profile.baseURL)
        }

        let reqBody: [String: JSONValue] = [
            "model": .string(profile.effectiveModel(for: .system2)),
            "temperature": .number(0.1),
            "messages": .array([
                .object(["role": .string("system"), "content": .string(systemPrompt)]),
                .object(["role": .string("user"), "content": .string(userText)])
            ])
        ]

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = max(5.0, Double(profile.timeoutMs) / 1000.0)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        for (h, v) in extraHeaders {
            req.setValue(v, forHTTPHeaderField: h)
        }
        req.httpBody = try JSONEncoder().encode(reqBody)

        let (data, response) = try await urlSession.data(for: req)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw System2Error.httpError(status, String(data: data, encoding: .utf8) ?? "")
        }

        struct OpenAIComp: Decodable {
            struct Choice: Decodable {
                struct Msg: Decodable { let content: String? }
                let message: Msg
            }
            let choices: [Choice]
        }
        let decoded = try JSONDecoder().decode(OpenAIComp.self, from: data)
        return decoded.choices.first?.message.content ?? ""
    }

    private func invokeChatGPTCodexText(
        baseURL: String,
        profile: ProviderProfile,
        systemPrompt: String,
        userText: String
    ) async throws -> String {
        guard let url = URL(string: "\(baseURL)/responses") else {
            throw System2Error.invalidEndpoint(baseURL)
        }
        let body: [String: Any] = [
            "model": profile.effectiveModel(for: .system2),
            "instructions": systemPrompt,
            "input": [["role": "user", "content": userText]],
            "store": false,
            "stream": true
        ]
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = max(10.0, Double(profile.timeoutMs) / 1000.0)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        for (h, v) in providerManager?.authorizationHeaders(for: profile.id) ?? [:] {
            req.setValue(v, forHTTPHeaderField: h)
        }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await urlSession.data(for: req)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw System2Error.httpError(status, String(data: data, encoding: .utf8) ?? "")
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
        return accumulated.isEmpty ? rawText : accumulated
    }

    private func invokeAnthropicMessages(
        payload: System2EscalationRequest,
        profile: ProviderProfile,
        mode: ModeManifest?
    ) async throws -> System2Response {
        let mapTSV = payload.semanticMap?.compactTSV(maxNodes: 45) ?? "No semantic map"
        let sysPrompt = """
        You are Wingsuit System 2 planner. Reply with JSON:
        {"steps":[{"tool":"ui.click","node_id":"ax_1","arguments":{}}],"cards":[{"title":"...","bullets":["..."]}],"message":"short 1-sentence summary"}
        """
        let text = try await invokeAnthropicText(
            systemPrompt: sysPrompt,
            userText: "Utterance: \(payload.utterance)\n\(mapTSV)",
            profile: profile
        )
        return parseModelJSONOrText(text, title: mode?.name ?? "Claude")
    }

    private func invokeAnthropicText(
        systemPrompt: String,
        userText: String,
        profile: ProviderProfile
    ) async throws -> String {
        let base = profile.baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: "\(base)/messages") else {
            throw System2Error.invalidEndpoint(profile.baseURL)
        }

        let reqBody: [String: JSONValue] = [
            "model": .string(profile.effectiveModel(for: .system2)),
            "max_tokens": .number(1024),
            "system": .array([
                .object([
                    "type": .string("text"),
                    "text": .string(systemPrompt),
                    "cache_control": .object(["type": .string("ephemeral")])
                ])
            ]),
            "messages": .array([
                .object([
                    "role": .string("user"),
                    "content": .string(userText)
                ])
            ])
        ]

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = max(5.0, Double(profile.timeoutMs) / 1000.0)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        for (h, v) in providerManager?.authorizationHeaders(for: profile.id) ?? [:] {
            req.setValue(v, forHTTPHeaderField: h)
        }
        req.httpBody = try JSONEncoder().encode(reqBody)

        let (data, response) = try await urlSession.data(for: req)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw System2Error.httpError(status, String(data: data, encoding: .utf8) ?? "")
        }

        struct AnthropicResp: Decodable {
            struct Block: Decodable { let type: String; let text: String? }
            let content: [Block]
        }
        let decoded = try JSONDecoder().decode(AnthropicResp.self, from: data)
        return decoded.content.compactMap(\.text).joined(separator: "\n")
    }

    private func postAgentWebhook(
        payload: System2EscalationRequest,
        endpointRaw: String,
        profile: ProviderProfile?
    ) async throws -> System2Response {
        guard let url = URL(string: endpointRaw) else {
            throw System2Error.invalidEndpoint(endpointRaw)
        }

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let body = try encoder.encode(payload)

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = max(5.0, Double(profile?.timeoutMs ?? 45_000) / 1000.0)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let profile, let headers = providerManager?.authorizationHeaders(for: profile.id), !headers.isEmpty {
            for (header, value) in headers {
                request.setValue(value, forHTTPHeaderField: header)
            }
        } else if let auth = loadOpenCodeAuthHeader(for: url) {
            request.setValue(auth, forHTTPHeaderField: "Authorization")
        }
        request.httpBody = body

        let (data, response) = try await urlSession.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw System2Error.httpError(-1, "Non-HTTP response")
        }
        guard (200...299).contains(http.statusCode) else {
            let text = String(data: data, encoding: .utf8) ?? ""
            throw System2Error.httpError(http.statusCode, text)
        }

        if data.isEmpty {
            return System2Response()
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let parsed = try? decoder.decode(System2Response.self, from: data) {
            return parsed
        }
        let plainText = String(data: data, encoding: .utf8)
        return System2Response(message: plainText)
    }

    private func runAgentCLI(binary: String, arguments: [String]) async throws -> System2Response {
        guard let execPath = ProviderManager.resolveCLIPath(binary) else {
            throw System2Error.cliNotFound(binary)
        }
        return try await withCheckedThrowingContinuation { continuation in
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: execPath)
            proc.arguments = arguments
            let stdout = Pipe()
            let stderr = Pipe()
            proc.standardOutput = stdout
            proc.standardError = stderr
            proc.terminationHandler = { p in
                let outData = stdout.fileHandleForReading.readDataToEndOfFile()
                let errData = stderr.fileHandleForReading.readDataToEndOfFile()
                let outText = String(data: outData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let errText = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if p.terminationStatus == 0 {
                    let preview = String(outText.prefix(500))
                    continuation.resume(returning: System2Response(
                        cards: [CoachCard(title: binary.capitalized, bullets: preview.isEmpty ? ["Completed"] : [preview])],
                        message: preview.isEmpty ? "Dispatched to \(binary)." : preview
                    ))
                } else {
                    continuation.resume(throwing: System2Error.httpError(Int(p.terminationStatus), errText.isEmpty ? outText : errText))
                }
            }
            do {
                try proc.run()
            } catch {
                continuation.resume(throwing: error)
            }
        }
    }

    private func parseModelJSONOrText(_ raw: String, title: String) -> System2Response {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("```") {
            let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
            if lines.count >= 3 {
                text = lines.dropFirst().dropLast().joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        if let data = text.data(using: .utf8),
           let parsed = try? JSONDecoder().decode(System2Response.self, from: data) {
            return parsed
        }
        return System2Response(
            cards: text.isEmpty ? nil : [CoachCard(title: title, bullets: [String(text.prefix(400))])],
            message: text
        )
    }

    private func inferKind(agentId: String) -> ProviderKind {
        if agentId.contains("claude") { return .claudeCode }
        if agentId.contains("codex") { return .codexCLI }
        if agentId.contains("hermes") { return .hermes }
        return .opencode
    }

    private func loadOpenCodeAuthHeader(for targetURL: URL) -> String? {
        guard let data = try? Data(contentsOf: openCodeStateURL),
              let state = try? JSONDecoder().decode(OpenCodeServiceState.self, from: data),
              let stateURLString = state.url,
              let stateURL = URL(string: stateURLString),
              stateURL.host == targetURL.host,
              stateURL.port == targetURL.port else {
            return nil
        }
        return state.basicAuthHeader
    }
}
