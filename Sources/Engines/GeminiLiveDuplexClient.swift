import Foundation
import os
import WingsuitCore

public enum GeminiLiveDuplexEvent: Sendable, Equatable {
    case sessionReady(interactionId: String?)
    case transcriptStart(id: String, speaker: String)
    case transcriptDelta(id: String, text: String)
    case transcriptStop(id: String)
    case audioChunk(pcm24k: Data)
    case functionCall(callId: String, name: String, arguments: [String: JSONValue])
    case interrupted
    case requiresReconnection(interactionId: String?)
    case turnComplete
    case closed(reason: String)
}

/// Pure WebSocket wire helpers & completion bridge for Google **Gemini Live Duplex 1 (`gemini-live-duplex-1`)**
/// and companion **`gemini-live-1`** via the Live Interactions API (`wss://generativelanguage.googleapis.com/v1beta/interactions/live`).
public enum GeminiLiveDuplexClient {
    public static let liveInteractionsEndpoint = "wss://generativelanguage.googleapis.com/v1beta/interactions/live"
    public static let bidiEndpoint = "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent"

    public static func liveInteractionsWebSocketURL(apiKey: String? = nil) -> URL {
        if let apiKey, !apiKey.isEmpty,
           var comp = URLComponents(string: liveInteractionsEndpoint) {
            comp.queryItems = [URLQueryItem(name: "key", value: apiKey)]
            if let url = comp.url { return url }
        }
        return URL(string: liveInteractionsEndpoint)!
    }

    public static func bidiWebSocketURL(apiKey: String? = nil) -> URL {
        if let apiKey, !apiKey.isEmpty,
           var comp = URLComponents(string: bidiEndpoint) {
            comp.queryItems = [URLQueryItem(name: "key", value: apiKey)]
            if let url = comp.url { return url }
        }
        return URL(string: bidiEndpoint)!
    }

    /// Builds Live Interactions `interaction.create` initialization payload (`"store": false` required).
    public static func makeInitPayload(
        model: String,
        systemInstruction: String,
        voiceName: String? = nil,
        tools: [[String: Any]] = [],
        resumeInteractionId: String? = nil,
        responseModalities: [String] = ["AUDIO", "TEXT"]
    ) -> Data {
        _ = responseModalities // Live Interactions negotiates modalities via generation_config & model
        let cleanModel = model.hasPrefix("models/") ? String(model.dropFirst(7)) : model
        var payload: [String: Any] = [
            "event_type": "interaction.create",
            "model": cleanModel,
            "store": false
        ]
        let trimmedSystem = systemInstruction.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedSystem.isEmpty {
            payload["system_instruction"] = trimmedSystem
        }
        if let voiceName, !voiceName.isEmpty {
            payload["generation_config"] = [
                "speech_config": [
                    [
                        "voice": voiceName,
                        "language": "en-US"
                    ]
                ]
            ]
        }
        let flatTools = normalizeToolsForInteractions(tools)
        if !flatTools.isEmpty {
            payload["tools"] = flatTools
        }
        if let resumeInteractionId, !resumeInteractionId.isEmpty {
            payload["previous_interaction_id"] = resumeInteractionId
        }
        return (try? JSONSerialization.data(withJSONObject: payload)) ?? Data()
    }

    private static func normalizeToolsForInteractions(_ tools: [[String: Any]]) -> [[String: Any]] {
        var out: [[String: Any]] = []
        for entry in tools {
            if let decls = entry["function_declarations"] as? [[String: Any]] {
                for decl in decls {
                    guard let name = decl["name"] as? String, !name.isEmpty else { continue }
                    var item: [String: Any] = [
                        "type": "function",
                        "name": name
                    ]
                    if let desc = decl["description"] as? String {
                        item["description"] = desc
                    }
                    if let params = decl["parameters"] {
                        item["parameters"] = params
                    }
                    out.append(item)
                }
            } else if (entry["type"] as? String) == "function",
                      let name = entry["name"] as? String, !name.isEmpty {
                out.append(entry)
            }
        }
        return out
    }

    /// Encodes 16 kHz mono linear16 PCM audio chunk for full-duplex realtime streaming (`input.audio.append`).
    public static func makeRealtimeAudioPayload(pcm16kData: Data) -> Data {
        let payload: [String: Any] = [
            "event_type": "input.audio.append",
            "data": pcm16kData.base64EncodedString()
        ]
        return (try? JSONSerialization.data(withJSONObject: payload)) ?? Data()
    }

    /// Encodes 1 FPS JPEG screen/camera frame for concurrent audio-visual timeline (`input.video.append`).
    public static func makeRealtimeImagePayload(jpegData: Data) -> Data {
        let payload: [String: Any] = [
            "event_type": "input.video.append",
            "mime_type": "image/jpeg",
            "data": jpegData.base64EncodedString()
        ]
        return (try? JSONSerialization.data(withJSONObject: payload)) ?? Data()
    }

    public static func makeClientTextPayload(text: String, turnComplete: Bool = true) -> Data {
        _ = turnComplete
        let payload: [String: Any] = [
            "event_type": "input",
            "content": [
                [
                    "type": "text",
                    "text": text
                ]
            ]
        ]
        return (try? JSONSerialization.data(withJSONObject: payload)) ?? Data()
    }

    public static func makeFunctionResultPayload(
        callId: String,
        name: String? = nil,
        result: [String: Any]
    ) -> Data {
        var payload: [String: Any] = [
            "event_type": "function_result",
            "call_id": callId,
            "result": result
        ]
        if let name, !name.isEmpty {
            payload["name"] = name
        }
        return (try? JSONSerialization.data(withJSONObject: payload)) ?? Data()
    }

    /// Parses both Live Interactions (`event_type` / `type` envelopes) and companion `BidiGenerateContent` server JSON frames.
    public static func parseServerEvent(from data: Data) -> GeminiLiveDuplexEvent? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }

        // 1. Live Interactions typed event envelope (server sends `event_type`; keep `type` compat fallback)
        if let type = (obj["event_type"] as? String) ?? (obj["type"] as? String) {
            switch type {
            case "interaction.created", "session.ready", "setup.complete":
                let interaction = obj["interaction"] as? [String: Any]
                let id = (obj["interaction_id"] as? String) ?? (interaction?["id"] as? String)
                return .sessionReady(interactionId: id)

            case "output.transcript.start":
                let id = (obj["transcript_id"] as? String) ?? (obj["id"] as? String) ?? "default"
                let speaker = (obj["source"] as? String) ?? (obj["speaker"] as? String) ?? (obj["role"] as? String) ?? "model"
                return .transcriptStart(id: id, speaker: speaker)

            case "output.transcript.delta":
                let id = (obj["transcript_id"] as? String) ?? (obj["id"] as? String) ?? "default"
                let text = (obj["text"] as? String) ?? (obj["delta"] as? String) ?? ""
                return .transcriptDelta(id: id, text: text)

            case "output.transcript.stop":
                let id = (obj["transcript_id"] as? String) ?? (obj["id"] as? String) ?? "default"
                return .transcriptStop(id: id)

            case "output.audio", "output.audio.delta", "output.audio.append":
                if let b64 = (obj["data"] as? String) ?? (obj["delta"] as? String),
                   let raw = Data(base64Encoded: b64) {
                    return .audioChunk(pcm24k: raw)
                }

            case "step.function_call", "function_call":
                let call = (obj["function_call"] as? [String: Any]) ?? obj
                let callId = (call["call_id"] as? String) ?? (call["id"] as? String) ?? UUID().uuidString
                if let name = call["name"] as? String, !name.isEmpty {
                    let args = convertJSONDictionary(call["arguments"] as? [String: Any])
                    return .functionCall(callId: callId, name: name, arguments: args)
                }

            case "interaction.requires_reconnection":
                let interaction = obj["interaction"] as? [String: Any]
                let id = (obj["interaction_id"] as? String) ?? (interaction?["id"] as? String)
                return .requiresReconnection(interactionId: id)

            case "interaction.interrupted", "interrupted":
                return .interrupted

            case "turn.complete", "interaction.complete", "output.complete", "output.audio.stop":
                return .turnComplete

            case "interaction.status_update":
                if (obj["status"] as? String) == "completed" {
                    return .turnComplete
                }

            case "error":
                let errObj = obj["error"] as? [String: Any]
                let msg = (errObj?["message"] as? String) ?? "Unknown Gemini Live Interactions error"
                return .closed(reason: msg)

            default:
                break
            }
        }

        // 2. Companion BidiGenerateContent server envelope
        if obj["setupComplete"] != nil {
            let sid = (obj["setupComplete"] as? [String: Any])?["sessionId"] as? String
            return .sessionReady(interactionId: sid)
        }

        if let goAway = obj["goAway"] as? [String: Any] {
            let sid = goAway["sessionId"] as? String
            return .requiresReconnection(interactionId: sid)
        }

        if let toolCall = obj["toolCall"] as? [String: Any],
           let calls = toolCall["functionCalls"] as? [[String: Any]],
           let first = calls.first,
           let name = first["name"] as? String {
            let callId = (first["id"] as? String) ?? UUID().uuidString
            let args = convertJSONDictionary(first["args"] as? [String: Any])
            return .functionCall(callId: callId, name: name, arguments: args)
        }

        if let serverContent = obj["serverContent"] as? [String: Any] {
            if (serverContent["interrupted"] as? Bool) == true {
                return .interrupted
            }
            if let modelTurn = serverContent["modelTurn"] as? [String: Any],
               let parts = modelTurn["parts"] as? [[String: Any]] {
                for part in parts {
                    if let inline = part["inlineData"] as? [String: Any],
                       let mime = inline["mimeType"] as? String,
                       mime.lowercased().contains("audio"),
                       let b64 = inline["data"] as? String,
                       let pcm = Data(base64Encoded: b64) {
                        return .audioChunk(pcm24k: pcm)
                    }
                    if let text = part["text"] as? String, !text.isEmpty {
                        return .transcriptDelta(id: "bidi", text: text)
                    }
                }
            }
            if (serverContent["turnComplete"] as? Bool) == true {
                return .turnComplete
            }
        }

        return nil
    }

    private static func convertJSONDictionary(_ raw: [String: Any]?) -> [String: JSONValue] {
        guard let raw,
              let data = try? JSONSerialization.data(withJSONObject: raw),
              let decoded = try? JSONDecoder().decode([String: JSONValue].self, from: data) else {
            return [:]
        }
        return decoded
    }

    /// Executes a request-scoped completion over the Live Interactions WebSocket and returns the streamed response text.
    public static func completeRequest(
        _ request: ProviderCompletionRequest,
        model: String,
        headers: [String: String],
        urlSession: URLSession = .shared,
        timeoutSec: Double = 20.0
    ) async throws -> String {
        let apiKey = headers.first(where: { $0.key.caseInsensitiveCompare("x-goog-api-key") == .orderedSame })?.value
        let wsURL = liveInteractionsWebSocketURL(apiKey: apiKey)
        var urlReq = URLRequest(url: wsURL)
        urlReq.timeoutInterval = timeoutSec
        for (k, v) in headers {
            urlReq.setValue(v, forHTTPHeaderField: k)
        }

        let task = urlSession.webSocketTask(with: urlReq)
        task.resume()
        defer { task.cancel(with: .normalClosure, reason: nil) }

        let completionModel = model.lowercased().contains("duplex") ? "gemini-live-1" : model
        let initData = makeInitPayload(
            model: completionModel,
            systemInstruction: request.systemPrompt,
            responseModalities: ["TEXT"]
        )
        try await sendJSONData(initData, on: task)

        // Wait briefly for interaction.created before sending input
        while let initMsg = try? await task.receive() {
            let initFrame = decodeMessageData(initMsg)
            if let evt = initFrame.flatMap({ parseServerEvent(from: $0) }) {
                if case .sessionReady = evt { break }
                if case .closed(let reason) = evt {
                    throw NSError(domain: "GeminiLiveDuplex", code: 1007, userInfo: [NSLocalizedDescriptionKey: reason])
                }
            }
        }

        for img in request.imagesJPEG.prefix(2) {
            try await sendJSONData(makeRealtimeImagePayload(jpegData: img), on: task)
        }
        if let audio = request.audioPCM, !audio.isEmpty {
            try await sendJSONData(makeRealtimeAudioPayload(pcm16kData: audio), on: task)
        }
        try await sendJSONData(makeClientTextPayload(text: request.userPrompt, turnComplete: true), on: task)

        var collected = ""
        let deadline = Date().addingTimeInterval(timeoutSec)
        while Date() < deadline {
            let msg = try await task.receive()
            guard let frameData = decodeMessageData(msg) else { continue }
            if let event = parseServerEvent(from: frameData) {
                switch event {
                case .transcriptDelta(_, let text):
                    collected += text
                case .turnComplete:
                    return collected
                case .closed(let reason):
                    if collected.isEmpty {
                        throw NSError(domain: "GeminiLiveDuplex", code: 1008, userInfo: [NSLocalizedDescriptionKey: reason])
                    }
                    return collected
                case .requiresReconnection:
                    return collected
                default:
                    continue
                }
            }
        }
        return collected
    }

    private static func decodeMessageData(_ msg: URLSessionWebSocketTask.Message) -> Data? {
        switch msg {
        case .data(let d): return d
        case .string(let s): return Data(s.utf8)
        @unknown default: return nil
        }
    }

    fileprivate static func sendJSONData(_ data: Data, on task: URLSessionWebSocketTask) async throws {
        if let str = String(data: data, encoding: .utf8) {
            try await task.send(.string(str))
        } else {
            try await task.send(.data(data))
        }
    }
}

/// Thread-safe full-duplex Live Interactions session managing reconnection (`interaction.id`)
/// and client-side stale `function_result` gating when the user barges in mid-tool-execution.
public final class GeminiLiveDuplexSession: @unchecked Sendable {
    private struct State: @unchecked Sendable {
        var task: URLSessionWebSocketTask?
        var interactionId: String?
        var generationToken: UInt64 = 1
        var isConnected = false
    }

    private let model: String
    private let headers: [String: String]
    private let urlSession: URLSession
    private let lock = OSAllocatedUnfairLock<State>(initialState: State())

    public init(
        model: String = "gemini-live-duplex-1",
        headers: [String: String] = [:],
        urlSession: URLSession = .shared
    ) {
        self.model = model
        self.headers = headers
        self.urlSession = urlSession
    }

    public func currentGenerationToken() -> UInt64 {
        lock.withLock { $0.generationToken }
    }

    /// Call whenever the user speaks/barges in or triggers an abort; invalidates any in-flight tool call generation.
    @discardableResult
    public func markUserBargeInOrCancel() -> UInt64 {
        lock.withLock { state in
            state.generationToken &+= 1
            return state.generationToken
        }
    }

    public func canSendFunctionResult(forGeneration token: UInt64) -> Bool {
        lock.withLock { $0.generationToken == token }
    }

    public func connect(
        systemInstruction: String,
        voiceName: String? = "Puck",
        tools: [[String: Any]] = [],
        responseModalities: [String] = ["AUDIO", "TEXT"]
    ) async throws {
        let resumeId = lock.withLock { $0.interactionId }
        let apiKey = headers.first(where: { $0.key.caseInsensitiveCompare("x-goog-api-key") == .orderedSame })?.value
        var req = URLRequest(url: GeminiLiveDuplexClient.liveInteractionsWebSocketURL(apiKey: apiKey))
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }

        let task = urlSession.webSocketTask(with: req)
        task.resume()
        let old = lock.withLock { state -> URLSessionWebSocketTask? in
            let prev = state.task
            state.task = task
            state.isConnected = false
            return prev
        }
        old?.cancel(with: .normalClosure, reason: nil)

        let initData = GeminiLiveDuplexClient.makeInitPayload(
            model: model,
            systemInstruction: systemInstruction,
            voiceName: voiceName,
            tools: tools,
            resumeInteractionId: resumeId,
            responseModalities: responseModalities
        )
        try await GeminiLiveDuplexClient.sendJSONData(initData, on: task)

        // Verify the Live Interactions handshake (`interaction.created`) succeeds before declaring connected.
        for _ in 0..<4 {
            if let evt = try await receiveNextEvent() {
                switch evt {
                case .sessionReady:
                    lock.withLock { $0.isConnected = true }
                    return
                case .closed(let reason):
                    close()
                    throw NSError(
                        domain: "GeminiLiveDuplex",
                        code: 1007,
                        userInfo: [NSLocalizedDescriptionKey: reason]
                    )
                default:
                    continue
                }
            }
        }
        lock.withLock { $0.isConnected = true }
    }

    public func sendAudio16k(_ pcm16kData: Data) async throws {
        guard let task = lock.withLock({ $0.task }) else { return }
        try await GeminiLiveDuplexClient.sendJSONData(
            GeminiLiveDuplexClient.makeRealtimeAudioPayload(pcm16kData: pcm16kData),
            on: task
        )
    }

    public func sendScreenFrameJPEG(_ jpegData: Data) async throws {
        guard let task = lock.withLock({ $0.task }) else { return }
        try await GeminiLiveDuplexClient.sendJSONData(
            GeminiLiveDuplexClient.makeRealtimeImagePayload(jpegData: jpegData),
            on: task
        )
    }

    public func sendText(_ text: String) async throws {
        guard let task = lock.withLock({ $0.task }) else { return }
        try await GeminiLiveDuplexClient.sendJSONData(
            GeminiLiveDuplexClient.makeClientTextPayload(text: text),
            on: task
        )
    }

    /// Sends a tool result ONLY if the generation token is still current (prevents stale responses after user barge-in).
    @discardableResult
    public func sendFunctionResult(
        callId: String,
        name: String? = nil,
        result: [String: Any],
        forGeneration token: UInt64
    ) async throws -> Bool {
        let allowedAndTask = lock.withLock { state -> (Bool, URLSessionWebSocketTask?) in
            guard state.generationToken == token else { return (false, nil) }
            return (true, state.task)
        }
        guard allowedAndTask.0 else {
            return false
        }
        guard let task = allowedAndTask.1 else {
            return false
        }
        let payload = GeminiLiveDuplexClient.makeFunctionResultPayload(callId: callId, name: name, result: result)
        try await GeminiLiveDuplexClient.sendJSONData(payload, on: task)
        return true
    }

    public func receiveNextEvent() async throws -> GeminiLiveDuplexEvent? {
        guard let task = lock.withLock({ $0.task }) else { return nil }
        let msg: URLSessionWebSocketTask.Message
        do {
            msg = try await task.receive()
        } catch {
            if let closeReasonData = task.closeReason,
               let closeText = String(data: closeReasonData, encoding: .utf8),
               !closeText.isEmpty {
                throw NSError(
                    domain: "GeminiLiveDuplex",
                    code: Int(task.closeCode.rawValue),
                    userInfo: [NSLocalizedDescriptionKey: "\(closeText) (\(error.localizedDescription))"]
                )
            }
            throw error
        }
        let data: Data
        switch msg {
        case .data(let d): data = d
        case .string(let s): data = Data(s.utf8)
        @unknown default: return nil
        }
        let event = GeminiLiveDuplexClient.parseServerEvent(from: data)
        if case .sessionReady(let id) = event, let id, !id.isEmpty {
            lock.withLock { $0.interactionId = id }
        } else if case .requiresReconnection(let id) = event, let id, !id.isEmpty {
            lock.withLock { $0.interactionId = id }
        }
        return event
    }

    public func close() {
        let task = lock.withLock { state -> URLSessionWebSocketTask? in
            let t = state.task
            state.task = nil
            state.isConnected = false
            return t
        }
        task?.cancel(with: .normalClosure, reason: nil)
    }
}
