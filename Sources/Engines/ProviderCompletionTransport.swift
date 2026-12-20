import Foundation
import WingsuitCore
import WingsuitKernel
import WingsuitRouting

public struct ProviderCompletionRequest: Sendable {
    public let systemPrompt: String
    public let userPrompt: String
    public let imagesJPEG: [Data]
    public let audioPCM: Data?
    public let jsonMode: Bool
    public let maxTokens: Int
    public let temperature: Double

    public init(
        systemPrompt: String,
        userPrompt: String,
        imagesJPEG: [Data] = [],
        audioPCM: Data? = nil,
        jsonMode: Bool = true,
        maxTokens: Int = 500,
        temperature: Double = 0.0
    ) {
        self.systemPrompt = systemPrompt
        self.userPrompt = userPrompt
        self.imagesJPEG = imagesJPEG
        self.audioPCM = audioPCM
        self.jsonMode = jsonMode
        self.maxTokens = maxTokens
        self.temperature = temperature
    }
}

/// Shared multi-protocol inference transport for `OmniVLMEngine`, `DecisionFirstEngine`, and `LocalCascadeEngine`.
public final class ProviderCompletionTransport: @unchecked Sendable {
    public typealias CustomHandler = @Sendable (ProviderCompletionRequest, ProviderProfile?) async throws -> String

    private let providerManager: ProviderManager?
    private let urlSession: URLSession
    private let customHandler: CustomHandler?

    public init(
        providerManager: ProviderManager? = nil,
        urlSession: URLSession = .shared,
        customHandler: CustomHandler? = nil
    ) {
        self.providerManager = providerManager
        self.urlSession = urlSession
        self.customHandler = customHandler
    }

    public func complete(
        _ request: ProviderCompletionRequest,
        profile: ProviderProfile?,
        role: ProviderRole = .system2
    ) async throws -> String {
        if let customHandler {
            return try await customHandler(request, profile)
        }
        guard let profile else {
            throw NSError(domain: "WingsuitEngines", code: 1, userInfo: [NSLocalizedDescriptionKey: "No active inference provider profile configured."])
        }

        if let budgetResult = providerManager?.usageTracker.checkBudget(for: profile),
           case .exceeded(let reason, let action, _, _) = budgetResult {
            throw ProviderBudgetExceededError(providerName: profile.name, reason: reason, action: action)
        }

        let modelId = profile.effectiveModel(for: role)
        let headers = providerManager?.authorizationHeaders(for: profile.id) ?? profile.defaultHeaders
        let base = profile.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanBase = base.hasSuffix("/") ? String(base.dropLast()) : base
        let timeoutSec = max(8.0, Double(profile.timeoutMs) / 1000.0)

        if profile.id == "openai-oauth" || cleanBase.contains("chatgpt.com/backend-api/codex") {
            return try await sendCodexResponses(
                profile: profile,
                baseURL: cleanBase,
                model: modelId,
                headers: headers,
                request: request,
                timeoutSec: timeoutSec,
                supportsVision: profile.capabilities.supportsVision
            )
        }

        if profile.wireProtocol == .anthropicMessages {
            return try await sendAnthropicMessages(
                profile: profile,
                baseURL: cleanBase,
                model: modelId,
                headers: headers,
                request: request,
                timeoutSec: timeoutSec,
                supportsVision: profile.capabilities.supportsVision
            )
        }

        if profile.wireProtocol == .geminiLiveInteractions || modelId.lowercased().contains("gemini-live") {
            let reply = try await GeminiLiveDuplexClient.completeRequest(
                request,
                model: modelId,
                headers: headers,
                urlSession: urlSession,
                timeoutSec: max(12.0, timeoutSec)
            )
            recordEstimatedCharsUsage(profile: profile, modelId: modelId, request: request, output: reply)
            return reply
        }

        if profile.id == "google-gemini" || cleanBase.contains("generativelanguage.googleapis.com") && !cleanBase.contains("/openai") {
            return try await sendGeminiNative(
                profile: profile,
                model: modelId,
                headers: headers,
                request: request,
                timeoutSec: timeoutSec,
                supportsVision: profile.capabilities.supportsVision
            )
        }

        return try await sendOpenAIChat(
            profile: profile,
            baseURL: cleanBase,
            model: modelId,
            headers: headers,
            request: request,
            timeoutSec: timeoutSec,
            supportsVision: profile.capabilities.supportsVision,
            supportsJSON: profile.capabilities.supportsStructuredOutputs
        )
    }

    private func sendOpenAIChat(
        profile: ProviderProfile,
        baseURL: String,
        model: String,
        headers: [String: String],
        request: ProviderCompletionRequest,
        timeoutSec: Double,
        supportsVision: Bool,
        supportsJSON: Bool
    ) async throws -> String {
        let endpoint = baseURL.hasSuffix("/chat/completions") ? baseURL : "\(baseURL)/chat/completions"
        guard let url = URL(string: endpoint) else {
            throw NSError(domain: "WingsuitEngines", code: 2, userInfo: [NSLocalizedDescriptionKey: "Invalid OpenAI-compatible URL: \(endpoint)"])
        }

        let userContent: Any
        if supportsVision && !request.imagesJPEG.isEmpty {
            var parts: [[String: Any]] = [["type": "text", "text": request.userPrompt]]
            for img in request.imagesJPEG.prefix(3) {
                let b64 = img.base64EncodedString()
                let mime = b64.hasPrefix("iVBORw0KGgo") ? "image/png" : "image/jpeg"
                parts.append([
                    "type": "image_url",
                    "image_url": ["url": "data:\(mime);base64,\(b64)"]
                ])
            }
            userContent = parts
        } else {
            userContent = request.userPrompt
        }

        var bodyObj: [String: Any] = [
            "model": model,
            "temperature": request.temperature,
            "max_tokens": request.maxTokens,
            "messages": [
                ["role": "system", "content": request.systemPrompt],
                ["role": "user", "content": userContent]
            ]
        ]
        if request.jsonMode && supportsJSON {
            bodyObj["response_format"] = ["type": "json_object"]
        }

        let data = try JSONSerialization.data(withJSONObject: bodyObj)
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = timeoutSec
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        req.httpBody = data

        let (respData, resp) = try await urlSession.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
            throw NSError(domain: "WingsuitEngines", code: code, userInfo: [NSLocalizedDescriptionKey: "OpenAI-compat HTTP \(code)"])
        }
        guard let json = try JSONSerialization.jsonObject(with: respData) as? [String: Any],
              let choices = json["choices"] as? [[String: Any]],
              let message = choices.first?["message"] as? [String: Any],
              let content = message["content"] as? String else {
            throw NSError(domain: "WingsuitEngines", code: 3, userInfo: [NSLocalizedDescriptionKey: "Missing choices[0].message.content"])
        }
        if let usage = json["usage"] as? [String: Any] {
            let inTok = (usage["prompt_tokens"] as? Int) ?? max(1, (request.systemPrompt.count + request.userPrompt.count) / 4)
            let outTok = (usage["completion_tokens"] as? Int) ?? max(1, content.count / 4)
            let explicitCost = usage["cost"] as? Double
            providerManager?.usageTracker.recordTokenUsage(
                provider: profile,
                modelId: model,
                inputTokens: inTok,
                outputTokens: outTok,
                explicitCostUSD: explicitCost
            )
        } else {
            recordEstimatedCharsUsage(profile: profile, modelId: model, request: request, output: content)
        }
        return content
    }

    private func sendCodexResponses(
        profile: ProviderProfile,
        baseURL: String,
        model: String,
        headers: [String: String],
        request: ProviderCompletionRequest,
        timeoutSec: Double,
        supportsVision: Bool
    ) async throws -> String {
        let endpoint = baseURL.hasSuffix("/responses") ? baseURL : "\(baseURL)/responses"
        guard let url = URL(string: endpoint) else {
            throw NSError(domain: "WingsuitEngines", code: 2, userInfo: [NSLocalizedDescriptionKey: "Invalid Codex URL: \(endpoint)"])
        }

        var contentItems: [[String: Any]] = [
            ["type": "input_text", "text": request.userPrompt]
        ]
        if supportsVision, let firstImg = request.imagesJPEG.last {
            let b64 = firstImg.base64EncodedString()
            let mime = b64.hasPrefix("iVBORw0KGgo") ? "image/png" : "image/jpeg"
            contentItems.append([
                "type": "input_image",
                "image_url": "data:\(mime);base64,\(b64)"
            ])
        }

        let payload: [String: Any] = [
            "model": model,
            "instructions": request.systemPrompt,
            "input": [["role": "user", "content": contentItems]],
            "store": false,
            "stream": true
        ]
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = timeoutSec
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (respData, resp) = try await urlSession.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
            throw NSError(domain: "WingsuitEngines", code: code, userInfo: [NSLocalizedDescriptionKey: "Codex HTTP \(code)"])
        }
        let text = extractCodexSSEText(from: respData)
        recordEstimatedCharsUsage(profile: profile, modelId: model, request: request, output: text)
        return text
    }

    private func sendAnthropicMessages(
        profile: ProviderProfile,
        baseURL: String,
        model: String,
        headers: [String: String],
        request: ProviderCompletionRequest,
        timeoutSec: Double,
        supportsVision: Bool
    ) async throws -> String {
        let endpoint = baseURL.hasSuffix("/messages") ? baseURL : "\(baseURL)/messages"
        guard let url = URL(string: endpoint) else {
            throw NSError(domain: "WingsuitEngines", code: 2, userInfo: [NSLocalizedDescriptionKey: "Invalid Anthropic URL: \(endpoint)"])
        }

        var parts: [[String: Any]] = []
        if supportsVision {
            for img in request.imagesJPEG.prefix(2) {
                let b64 = img.base64EncodedString()
                let mime = b64.hasPrefix("iVBORw0KGgo") ? "image/png" : "image/jpeg"
                parts.append([
                    "type": "image",
                    "source": ["type": "base64", "media_type": mime, "data": b64]
                ])
            }
        }
        parts.append(["type": "text", "text": request.userPrompt])

        let payload: [String: Any] = [
            "model": model,
            "max_tokens": request.maxTokens,
            "system": request.systemPrompt,
            "messages": [["role": "user", "content": parts]]
        ]

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = timeoutSec
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (respData, resp) = try await urlSession.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
            throw NSError(domain: "WingsuitEngines", code: code, userInfo: [NSLocalizedDescriptionKey: "Anthropic HTTP \(code)"])
        }
        guard let obj = try JSONSerialization.jsonObject(with: respData) as? [String: Any],
              let content = obj["content"] as? [[String: Any]],
              let text = content.first(where: { $0["type"] as? String == "text" })?["text"] as? String else {
            throw NSError(domain: "WingsuitEngines", code: 3, userInfo: [NSLocalizedDescriptionKey: "Anthropic response missing text content"])
        }
        if let usage = obj["usage"] as? [String: Any] {
            let inTok = (usage["input_tokens"] as? Int) ?? max(1, (request.systemPrompt.count + request.userPrompt.count) / 4)
            let outTok = (usage["output_tokens"] as? Int) ?? max(1, text.count / 4)
            providerManager?.usageTracker.recordTokenUsage(
                provider: profile,
                modelId: model,
                inputTokens: inTok,
                outputTokens: outTok
            )
        } else {
            recordEstimatedCharsUsage(profile: profile, modelId: model, request: request, output: text)
        }
        return text
    }

    private func sendGeminiNative(
        profile: ProviderProfile,
        model: String,
        headers: [String: String],
        request: ProviderCompletionRequest,
        timeoutSec: Double,
        supportsVision: Bool
    ) async throws -> String {
        let cleanModel = model.hasPrefix("models/") ? String(model.dropFirst("models/".count)) : model
        guard let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(cleanModel):generateContent") else {
            throw NSError(domain: "WingsuitEngines", code: 2, userInfo: [NSLocalizedDescriptionKey: "Invalid Gemini URL"])
        }

        var parts: [[String: Any]] = [["text": "\(request.systemPrompt)\n\n\(request.userPrompt)"]]
        if supportsVision {
            for img in request.imagesJPEG.prefix(2) {
                parts.append([
                    "inlineData": ["mimeType": "image/jpeg", "data": img.base64EncodedString()]
                ])
            }
        }
        var genConfig: [String: Any] = ["temperature": request.temperature]
        if request.jsonMode {
            genConfig["responseMimeType"] = "application/json"
        }

        let payload: [String: Any] = [
            "contents": [["parts": parts]],
            "generationConfig": genConfig
        ]
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = timeoutSec
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (respData, resp) = try await urlSession.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
            throw NSError(domain: "WingsuitEngines", code: code, userInfo: [NSLocalizedDescriptionKey: "Gemini HTTP \(code)"])
        }
        guard let obj = try JSONSerialization.jsonObject(with: respData) as? [String: Any],
              let candidates = obj["candidates"] as? [[String: Any]],
              let content = candidates.first?["content"] as? [String: Any],
              let resParts = content["parts"] as? [[String: Any]],
              let text = resParts.compactMap({ $0["text"] as? String }).first else {
            throw NSError(domain: "WingsuitEngines", code: 3, userInfo: [NSLocalizedDescriptionKey: "Gemini response missing text part"])
        }
        if let usage = obj["usageMetadata"] as? [String: Any] {
            let inTok = (usage["promptTokenCount"] as? Int) ?? max(1, (request.systemPrompt.count + request.userPrompt.count) / 4)
            let outTok = (usage["candidatesTokenCount"] as? Int) ?? max(1, text.count / 4)
            providerManager?.usageTracker.recordTokenUsage(
                provider: profile,
                modelId: model,
                inputTokens: inTok,
                outputTokens: outTok
            )
        } else {
            recordEstimatedCharsUsage(profile: profile, modelId: model, request: request, output: text)
        }
        return text
    }

    private func recordEstimatedCharsUsage(
        profile: ProviderProfile,
        modelId: String,
        request: ProviderCompletionRequest,
        output: String
    ) {
        let inTok = max(1, (request.systemPrompt.count + request.userPrompt.count) / 4) + (request.imagesJPEG.count * 258)
        let outTok = max(1, output.count / 4)
        providerManager?.usageTracker.recordTokenUsage(
            provider: profile,
            modelId: modelId,
            inputTokens: inTok,
            outputTokens: outTok
        )
    }

    private func extractCodexSSEText(from data: Data) -> String {
        guard let raw = String(data: data, encoding: .utf8) else { return "" }
        var deltas = ""
        for line in raw.components(separatedBy: .newlines) {
            guard line.hasPrefix("data: ") else { continue }
            let jsonStr = String(line.dropFirst(6)).trimmingCharacters(in: .whitespaces)
            guard jsonStr != "[DONE]",
                  let d = jsonStr.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { continue }
            if let type = obj["type"] as? String, type == "response.output_text.delta",
               let delta = obj["delta"] as? String {
                deltas += delta
            } else if let text = obj["output_text"] as? String, !text.isEmpty {
                return text
            }
        }
        return deltas
    }

    public static func stripCodeFences(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("```") {
            if let firstNL = text.firstIndex(of: "\n") {
                text = String(text[text.index(after: firstNL)...])
            }
            if text.hasSuffix("```") {
                text = String(text.dropLast(3))
            }
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
