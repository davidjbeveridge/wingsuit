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

    /// Builds session initialization payload (`"store": false` required by Live Interactions API).
    public static func makeInitPayload(
        model: String,
        systemInstruction: String,
        voiceName: String? = nil,
        tools: [[String: Any]] = [],
        resumeInteractionId: String? = nil,
        responseModalities: [String] = ["TEXT"]
    ) -> Data {
        let modelPath = model.hasPrefix("models/") ? model : "models/\(model)"
        var genConfig: [String: Any] = [
            "response_modalities": responseModalities
        ]
        if let voiceName, !voiceName.isEmpty {
            genConfig["speech_config"] = [
                "voice_config": [
                    "prebuilt_voice_config": [
                        "voice_name": voiceName
                    ]
                ]
            ]
        }

        var setup: [String: Any] = [
            "model": modelPath,
            "store": false,
            "generation_config": genConfig
        ]
        if !systemInstruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            setup["system_instruction"] = [
                "parts": [["text": systemInstruction]]
            ]
        }
        if !tools.isEmpty {
            setup["tools"] = tools
        }
        if let resumeInteractionId, !resumeInteractionId.isEmpty {
            setup["interaction_id"] = resumeInteractionId
        }
        return (try? JSONSerialization.data(withJSONObject: ["setup": setup])) ?? Data()
    }

    /// Encodes 16 kHz mono linear16 PCM audio chunk for full-duplex realtime streaming.
    public static func makeRealtimeAudioPayload(pcm16kData: Data) -> Data {
        let payload: [String: Any] = [
            "realtime_input": [
                "media_chunks": [
                    [
                        "mime_type": "audio/pcm;rate=16000",
                        "data": pcm16kData.base64EncodedString()
                    ]
                ]
            ]
        ]
        return (try? JSONSerialization.data(withJSONObject: payload)) ?? Data()
    }

    /// Encodes 1 FPS JPEG screen/camera frame for concurrent audio-visual timeline.
    public static func makeRealtimeImagePayload(jpegData: Data) -> Data {
        let payload: [String: Any] = [
            "realtime_input": [
                "media_chunks": [
                    [
                        "mime_type": "image/jpeg",
                        "data": jpegData.base64EncodedString()
                    ]
                ]
            ]
        ]
        return (try? JSONSerialization.data(withJSONObject: payload)) ?? Data()
    }

    public static func makeClientTextPayload(text: String, turnComplete: Bool = true) -> Data {
        let payload: [String: Any] = [
            "client_content": [
                "turns": [
                    [
                        "role": "user",
                        "parts": [["text": text]]
                    ]
                ],
                "turn_complete": turnComplete
            ]
        ]
        return (try? JSONSerialization.data(withJSONObject: payload)) ?? Data()
    }

    public static func makeFunctionResultPayload(callId: String, result: [String: Any]) -> Data {
        let payload: [String: Any] = [
            "type": "function_result",
            "call_id": callId,
            "result": result
        ]
        return (try? JSONSerialization.data(withJSONObject: payload)) ?? Data()
    }

    /// Parses both Live Interactions (`output.transcript.*`, `step.function_call`, `interaction.requires_reconnection`)
    /// and companion `BidiGenerateContent` server JSON frames.
    public static func parseServerEvent(from data: Data) -> GeminiLiveDuplexEvent? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }

        // 1. Live Interactions typed event envelope
        if let type = obj["type"] as? String {
            switch type {
            case "interaction.created", "session.ready", "setup.complete":
                let interaction = obj["interaction"] as? [String: Any]
                let id = (interaction?["id"] as? String) ?? (obj["interaction_id"] as? String)
                return .sessionReady(interactionId: id)

            case "output.transcript.start":
                let id = (obj["transcript_id"] as? String) ?? (obj["id"] as? String) ?? "default"
                let speaker = (obj["speaker"] as? String) ?? (obj["role"] as? String) ?? "model"
                return .transcriptStart(id: id, speaker: speaker)

            case "output.transcript.delta":
                let id = (obj["transcript_id"] as? String) ?? (obj["id"] as? String) ?? "default"
                let text = (obj["text"] as? String) ?? (obj["delta"] as? String) ?? ""
                return .transcriptDelta(id: id, text: text)

            case "output.transcript.stop":
                let id = (obj["transcript_id"] as? String) ?? (obj["id"] as? String) ?? "default"
                return .transcriptStop(id: id)

            case "output.audio", "output.audio.delta":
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

            case "turn.complete", "interaction.complete", "output.complete":
                return .turnComplete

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

        let initData = makeInitPayload(
            model: model,
            systemInstruction: request.systemPrompt,
            responseModalities: ["TEXT"]
        )
        try await task.send(.data(initData))

        for img in request.imagesJPEG.prefix(2) {
            try await task.send(.data(makeRealtimeImagePayload(jpegData: img)))
        }
        if let audio = request.audioPCM, !audio.isEmpty {
            try await task.send(.data(makeRealtimeAudioPayload(pcm16kData: audio)))
        }
        try await task.send(.data(makeClientTextPayload(text: request.userPrompt, turnComplete: true)))

        var collected = ""
        let deadline = Date().addingTimeInterval(timeoutSec)
        while Date() < deadline {
            let msg = try await task.receive()
            let frameData: Data
            switch msg {
            case .data(let d): frameData = d
            case .string(let s): frameData = Data(s.utf8)
            @unknown default: continue
            }
            if let event = parseServerEvent(from: frameData) {
                switch event {
                case .transcriptDelta(_, let text):
                    collected += text
                case .turnComplete, .closed:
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
            state.isConnected = true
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
        try await task.send(.data(initData))
    }

    public func sendAudio16k(_ pcm16kData: Data) async throws {
        guard let task = lock.withLock({ $0.task }) else { return }
        try await task.send(.data(GeminiLiveDuplexClient.makeRealtimeAudioPayload(pcm16kData: pcm16kData)))
    }

    public func sendScreenFrameJPEG(_ jpegData: Data) async throws {
        guard let task = lock.withLock({ $0.task }) else { return }
        try await task.send(.data(GeminiLiveDuplexClient.makeRealtimeImagePayload(jpegData: jpegData)))
    }

    public func sendText(_ text: String) async throws {
        guard let task = lock.withLock({ $0.task }) else { return }
        try await task.send(.data(GeminiLiveDuplexClient.makeClientTextPayload(text: text)))
    }

    /// Sends a tool result ONLY if the generation token is still current (prevents stale responses after user barge-in).
    @discardableResult
    public func sendFunctionResult(
        callId: String,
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
        let payload = GeminiLiveDuplexClient.makeFunctionResultPayload(callId: callId, result: result)
        try await task.send(.data(payload))
        return true
    }

    public func receiveNextEvent() async throws -> GeminiLiveDuplexEvent? {
        guard let task = lock.withLock({ $0.task }) else { return nil }
        let msg = try await task.receive()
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
