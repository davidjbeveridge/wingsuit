import Foundation
import WingsuitCore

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

    public var errorDescription: String? {
        switch self {
        case .missingEndpoint:
            return "No System 2 endpoint configured for active mode."
        case .invalidEndpoint(let raw):
            return "Invalid System 2 endpoint URL: \(raw)"
        case .httpError(let code, let body):
            return "System 2 endpoint returned HTTP \(code): \(body)"
        }
    }
}

/// Async planner & webhook adapter for OpenCode / Hermes (`http://127.0.0.1:4096`).
public final class System2Client: @unchecked Sendable {
    private let providerManager: ProviderManager?
    private let urlSession: URLSession
    private let openCodeStateURL: URL

    public init(
        providerManager: ProviderManager? = nil,
        urlSession: URLSession = .shared,
        openCodeStateURL: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".local/state/opencode/service.json")
    ) {
        self.providerManager = providerManager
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

        let endpointRaw = (mode.routing.system2?.endpoint.isEmpty == false ? mode.routing.system2?.endpoint : resolvedProfile?.baseURL) ?? ""
        guard !endpointRaw.isEmpty else {
            throw System2Error.missingEndpoint
        }
        guard let url = URL(string: endpointRaw) else {
            throw System2Error.invalidEndpoint(endpointRaw)
        }

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let body = try encoder.encode(payload)

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = max(5.0, Double(resolvedProfile?.timeoutMs ?? 45_000) / 1000.0)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let resolvedProfile, let headers = providerManager?.authorizationHeaders(for: resolvedProfile.id), !headers.isEmpty {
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
