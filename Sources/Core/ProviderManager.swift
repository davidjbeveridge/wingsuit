import AppKit
import CryptoKit
import Foundation
import Network
import os
import Security

// MARK: - Secret Storage

public protocol SecretStore: Sendable {
    func get(account: String) -> String?
    func set(_ value: String, forAccount account: String) throws
    func delete(account: String) throws
}

public enum SecretStoreError: Error, LocalizedError, Sendable {
    case keychainFailure(OSStatus)
    case encodingFailure

    public var errorDescription: String? {
        switch self {
        case .keychainFailure(let status):
            if let message = SecCopyErrorMessageString(status, nil) as String? {
                return "Keychain error (\(status)): \(message)"
            }
            return "Keychain error (\(status))"
        case .encodingFailure:
            return "Failed to encode secret as UTF-8."
        }
    }
}

/// macOS Keychain-backed secret storage (`com.wingsuit.credentials`).
public final class KeychainSecretStore: SecretStore, @unchecked Sendable {
    public let service: String

    public init(service: String = "com.wingsuit.credentials") {
        self.service = service
    }

    public func get(account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    public func set(_ value: String, forAccount account: String) throws {
        guard let data = value.data(using: .utf8) else {
            throw SecretStoreError.encodingFailure
        }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: data
        ]
        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = data
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            guard addStatus == errSecSuccess else {
                throw SecretStoreError.keychainFailure(addStatus)
            }
        } else if updateStatus != errSecSuccess {
            throw SecretStoreError.keychainFailure(updateStatus)
        }
    }

    public func delete(account: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw SecretStoreError.keychainFailure(status)
        }
    }
}

/// Deterministic in-memory secret store for headless unit tests.
public final class InMemorySecretStore: SecretStore, @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock<[String: String]>(initialState: [:])

    public init() {}

    public func get(account: String) -> String? {
        lock.withLock { $0[account] }
    }

    public func set(_ value: String, forAccount account: String) throws {
        lock.withLock { $0[account] = value }
    }

    public func delete(account: String) throws {
        lock.withLock { _ = $0.removeValue(forKey: account) }
    }
}

// MARK: - Provider Models

public enum ProviderKind: String, Codable, Sendable, CaseIterable, Identifiable {
    case mlxLocal = "mlx_local"
    case ollama = "ollama"
    case openai = "openai"
    case anthropic = "anthropic"
    case openrouter = "openrouter"
    case googleGemini = "google_gemini"
    case opencode = "opencode"
    case hermes = "hermes"
    case customOpenAICompatible = "custom_openai_compatible"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .mlxLocal: return "Local MLX / OMLX"
        case .ollama: return "Ollama"
        case .openai: return "OpenAI"
        case .anthropic: return "Anthropic"
        case .openrouter: return "OpenRouter"
        case .googleGemini: return "Google Gemini"
        case .opencode: return "OpenCode"
        case .hermes: return "Hermes"
        case .customOpenAICompatible: return "Custom OpenAI-Compatible"
        }
    }
}

public enum ProviderRole: String, Codable, Sendable, CaseIterable, Identifiable {
    case system1 = "system1"
    case system2 = "system2"
    case both = "both"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .system1: return "System 1 (Fast Reflex)"
        case .system2: return "System 2 (Planner)"
        case .both: return "Both (Sys 1 & Sys 2)"
        }
    }
}

public enum ProviderAuthMethod: String, Codable, Sendable, CaseIterable, Identifiable {
    case none = "none"
    case apiKey = "api_key"
    case oauth2 = "oauth2"
    case basicAuth = "basic_auth"
    case customHeader = "custom_header"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .none: return "None"
        case .apiKey: return "API Key"
        case .oauth2: return "OAuth 2.0 (PKCE)"
        case .basicAuth: return "Basic Auth"
        case .customHeader: return "Custom Header"
        }
    }
}

public struct OAuthConfig: Codable, Sendable, Equatable {
    public var authorizationURL: String
    public var tokenURL: String
    public var clientId: String
    public var scopes: String
    public var redirectPort: UInt16

    enum CodingKeys: String, CodingKey {
        case authorizationURL = "authorization_url"
        case tokenURL = "token_url"
        case clientId = "client_id"
        case scopes
        case redirectPort = "redirect_port"
    }

    public init(
        authorizationURL: String = "",
        tokenURL: String = "",
        clientId: String = "",
        scopes: String = "openid profile",
        redirectPort: UInt16 = 0
    ) {
        self.authorizationURL = authorizationURL
        self.tokenURL = tokenURL
        self.clientId = clientId
        self.scopes = scopes
        self.redirectPort = redirectPort
    }
}

public struct OAuthTokenSet: Codable, Sendable, Equatable {
    public let accessToken: String
    public let refreshToken: String?
    public let tokenType: String
    public let expiresAt: Date?

    public init(
        accessToken: String,
        refreshToken: String? = nil,
        tokenType: String = "Bearer",
        expiresAt: Date? = nil
    ) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.tokenType = tokenType
        self.expiresAt = expiresAt
    }

    public var isExpired: Bool {
        guard let expiresAt else { return false }
        return expiresAt <= Date().addingTimeInterval(30)
    }
}

public struct ProviderProfile: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var kind: ProviderKind
    public var role: ProviderRole
    public var baseURL: String
    public var defaultModel: String
    public var availableModels: [String]
    public var authMethod: ProviderAuthMethod
    public var oauthConfig: OAuthConfig?
    public var basicUsername: String?
    public var customHeaderName: String?
    public var timeoutMs: Int
    public var enabled: Bool
    public var isDefaultSystem1: Bool
    public var isDefaultSystem2: Bool

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case kind
        case role
        case baseURL = "base_url"
        case defaultModel = "default_model"
        case availableModels = "available_models"
        case authMethod = "auth_method"
        case oauthConfig = "oauth_config"
        case basicUsername = "basic_username"
        case customHeaderName = "custom_header_name"
        case timeoutMs = "timeout_ms"
        case enabled
        case isDefaultSystem1 = "is_default_system1"
        case isDefaultSystem2 = "is_default_system2"
    }

    public init(
        id: String,
        name: String,
        kind: ProviderKind,
        role: ProviderRole = .both,
        baseURL: String,
        defaultModel: String,
        availableModels: [String] = [],
        authMethod: ProviderAuthMethod = .none,
        oauthConfig: OAuthConfig? = nil,
        basicUsername: String? = nil,
        customHeaderName: String? = nil,
        timeoutMs: Int = 2000,
        enabled: Bool = true,
        isDefaultSystem1: Bool = false,
        isDefaultSystem2: Bool = false
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.role = role
        self.baseURL = baseURL
        self.defaultModel = defaultModel
        self.availableModels = availableModels
        self.authMethod = authMethod
        self.oauthConfig = oauthConfig
        self.basicUsername = basicUsername
        self.customHeaderName = customHeaderName
        self.timeoutMs = timeoutMs
        self.enabled = enabled
        self.isDefaultSystem1 = isDefaultSystem1
        self.isDefaultSystem2 = isDefaultSystem2
    }
}

public struct ProviderTestResult: Sendable, Equatable {
    public let ok: Bool
    public let httpStatus: Int?
    public let latencyMs: Int
    public let message: String
    public let discoveredModels: [String]

    public init(
        ok: Bool,
        httpStatus: Int? = nil,
        latencyMs: Int,
        message: String,
        discoveredModels: [String] = []
    ) {
        self.ok = ok
        self.httpStatus = httpStatus
        self.latencyMs = latencyMs
        self.message = message
        self.discoveredModels = discoveredModels
    }
}

// MARK: - OAuth 2.0 PKCE Loopback Coordinator

public enum OAuthFlowError: Error, LocalizedError, Sendable {
    case invalidConfiguration(String)
    case listenerFailed(String)
    case callbackStateMismatch
    case missingAuthorizationCode
    case tokenExchangeFailed(Int, String)
    case timedOut

    public var errorDescription: String? {
        switch self {
        case .invalidConfiguration(let msg): return "OAuth configuration invalid: \(msg)"
        case .listenerFailed(let msg): return "OAuth loopback server error: \(msg)"
        case .callbackStateMismatch: return "OAuth state mismatch in callback."
        case .missingAuthorizationCode: return "Authorization code missing from OAuth callback."
        case .tokenExchangeFailed(let code, let body): return "Token exchange failed (HTTP \(code)): \(body)"
        case .timedOut: return "Timed out waiting for browser OAuth sign-in."
        }
    }
}

private struct OAuthTokenEndpointResponse: Decodable {
    let accessToken: String
    let refreshToken: String?
    let tokenType: String?
    let expiresIn: Double?

    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case refreshToken = "refresh_token"
        case tokenType = "token_type"
        case expiresIn = "expires_in"
    }
}

public final class OAuthFlowCoordinator: @unchecked Sendable {
    private let urlSession: URLSession

    public init(urlSession: URLSession = .shared) {
        self.urlSession = urlSession
    }

    /// Runs an interactive OAuth 2.0 PKCE Authorization Code flow using a `127.0.0.1` loopback redirect.
    public func authorizeWithPKCE(
        config: OAuthConfig,
        timeoutSeconds: TimeInterval = 180
    ) async throws -> OAuthTokenSet {
        guard !config.authorizationURL.isEmpty,
              !config.tokenURL.isEmpty,
              !config.clientId.isEmpty,
              let authBase = URL(string: config.authorizationURL),
              let tokenEndpoint = URL(string: config.tokenURL) else {
            throw OAuthFlowError.invalidConfiguration("Authorization URL, Token URL, and Client ID are required.")
        }

        let codeVerifier = Self.randomURLSafeString(byteCount: 32)
        let codeChallenge = Self.sha256Base64URL(codeVerifier)
        let expectedState = Self.randomURLSafeString(byteCount: 16)

        let callbackServer = LoopbackCallbackServer(port: config.redirectPort)
        let actualPort = try await callbackServer.start()
        defer { callbackServer.stop() }

        let redirectURI = "http://127.0.0.1:\(actualPort)/callback"

        var components = URLComponents(url: authBase, resolvingAgainstBaseURL: false)
        var queryItems = components?.queryItems ?? []
        queryItems.append(contentsOf: [
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "client_id", value: config.clientId),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "scope", value: config.scopes),
            URLQueryItem(name: "state", value: expectedState),
            URLQueryItem(name: "code_challenge", value: codeChallenge),
            URLQueryItem(name: "code_challenge_method", value: "S256")
        ])
        components?.queryItems = queryItems
        guard let authorizeURL = components?.url else {
            throw OAuthFlowError.invalidConfiguration("Could not construct authorization URL.")
        }

        await MainActor.run {
            _ = NSWorkspace.shared.open(authorizeURL)
        }

        let callbackQuery = try await callbackServer.waitForCallback(timeoutSeconds: timeoutSeconds)
        guard callbackQuery["state"] == expectedState else {
            throw OAuthFlowError.callbackStateMismatch
        }
        guard let code = callbackQuery["code"], !code.isEmpty else {
            throw OAuthFlowError.missingAuthorizationCode
        }

        return try await exchangeCode(
            code: code,
            codeVerifier: codeVerifier,
            redirectURI: redirectURI,
            clientId: config.clientId,
            tokenURL: tokenEndpoint
        )
    }

    public func refresh(refreshToken: String, config: OAuthConfig) async throws -> OAuthTokenSet {
        guard let tokenEndpoint = URL(string: config.tokenURL), !config.clientId.isEmpty else {
            throw OAuthFlowError.invalidConfiguration("Token URL and Client ID are required for refresh.")
        }
        let bodyParams = [
            "grant_type": "refresh_token",
            "refresh_token": refreshToken,
            "client_id": config.clientId
        ]
        return try await postFormTokenRequest(params: bodyParams, tokenURL: tokenEndpoint, fallbackRefresh: refreshToken)
    }

    private func exchangeCode(
        code: String,
        codeVerifier: String,
        redirectURI: String,
        clientId: String,
        tokenURL: URL
    ) async throws -> OAuthTokenSet {
        let params = [
            "grant_type": "authorization_code",
            "code": code,
            "redirect_uri": redirectURI,
            "client_id": clientId,
            "code_verifier": codeVerifier
        ]
        return try await postFormTokenRequest(params: params, tokenURL: tokenURL, fallbackRefresh: nil)
    }

    private func postFormTokenRequest(
        params: [String: String],
        tokenURL: URL,
        fallbackRefresh: String?
    ) async throws -> OAuthTokenSet {
        var request = URLRequest(url: tokenURL)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let encoded = params.map { key, value in
            let k = key.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? key
            let v = value.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? value
            return "\(k)=\(v)"
        }.sorted().joined(separator: "&")
        request.httpBody = Data(encoded.utf8)

        let (data, response) = try await urlSession.data(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            let body = String(data: data, encoding: .utf8) ?? ""
            throw OAuthFlowError.tokenExchangeFailed(status, body)
        }

        let decoded = try JSONDecoder().decode(OAuthTokenEndpointResponse.self, from: data)
        let expiresAt = decoded.expiresIn.map { Date().addingTimeInterval($0) }
        return OAuthTokenSet(
            accessToken: decoded.accessToken,
            refreshToken: decoded.refreshToken ?? fallbackRefresh,
            tokenType: decoded.tokenType ?? "Bearer",
            expiresAt: expiresAt
        )
    }

    public static func randomURLSafeString(byteCount: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        _ = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    public static func sha256Base64URL(_ input: String) -> String {
        let digest = SHA256.hash(data: Data(input.utf8))
        return Data(digest).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

private final class LoopbackCallbackServer: @unchecked Sendable {
    private struct State: @unchecked Sendable {
        var listener: NWListener?
        var continuation: CheckedContinuation<[String: String], Error>?
        var settled = false
    }

    private let requestedPort: UInt16
    private let queue = DispatchQueue(label: "com.wingsuit.oauth.loopback", qos: .userInitiated)
    private let lock = OSAllocatedUnfairLock(initialState: State())

    init(port: UInt16) {
        self.requestedPort = port
    }

    func start() async throws -> UInt16 {
        let params = NWParameters.tcp
        let nwPort: NWEndpoint.Port = requestedPort == 0 ? .any : (NWEndpoint.Port(rawValue: requestedPort) ?? .any)
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: NWEndpoint.Host("127.0.0.1"), port: nwPort)

        let listener = try NWListener(using: params)
        lock.withLock { $0.listener = listener }

        return try await withCheckedThrowingContinuation { cont in
            let resumed = OSAllocatedUnfairLock<Bool>(initialState: false)
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    let already = resumed.withLock { flag -> Bool in
                        if flag { return true }
                        flag = true
                        return false
                    }
                    if !already {
                        cont.resume(returning: listener.port?.rawValue ?? self.requestedPort)
                    }
                case .failed(let error):
                    let already = resumed.withLock { flag -> Bool in
                        if flag { return true }
                        flag = true
                        return false
                    }
                    if !already {
                        cont.resume(throwing: OAuthFlowError.listenerFailed(error.localizedDescription))
                    }
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] conn in
                self?.handle(conn)
            }
            listener.start(queue: queue)
        }
    }

    func waitForCallback(timeoutSeconds: TimeInterval) async throws -> [String: String] {
        try await withCheckedThrowingContinuation { cont in
            lock.withLock { state in
                state.continuation = cont
            }
            queue.asyncAfter(deadline: .now() + timeoutSeconds) { [weak self] in
                self?.finish(with: .failure(OAuthFlowError.timedOut))
            }
        }
    }

    func stop() {
        let listener = lock.withLock { state -> ListenerWrap in
            let l = state.listener
            state.listener = nil
            return ListenerWrap(listener: l)
        }
        listener.listener?.cancel()
    }

    private struct ListenerWrap: @unchecked Sendable {
        let listener: NWListener?
    }

    private func handle(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, _, _ in
            guard let self, let data, let raw = String(data: data, encoding: .utf8) else {
                connection.cancel()
                return
            }
            let firstLine = raw.components(separatedBy: "\r\n").first ?? ""
            let parts = firstLine.split(separator: " ")
            var params: [String: String] = [:]
            if parts.count >= 2, let urlComps = URLComponents(string: "http://127.0.0.1\(parts[1])") {
                for item in urlComps.queryItems ?? [] {
                    params[item.name] = item.value ?? ""
                }
            }
            let html = """
            <html><body style="font-family:-apple-system,sans-serif;background:#0b0f17;color:#f8fafc;padding:48px;text-align:center;">
            <h2>Wingsuit Connected</h2>
            <p>OAuth authorization succeeded. You may close this window and return to Wingsuit.</p>
            </body></html>
            """
            let resp = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(html.utf8.count)\r\nConnection: close\r\n\r\n\(html)"
            connection.send(content: Data(resp.utf8), completion: .contentProcessed { _ in
                connection.cancel()
            })
            self.finish(with: .success(params))
        }
    }

    private func finish(with result: Result<[String: String], Error>) {
        let cont = lock.withLock { state -> CheckedContinuation<[String: String], Error>? in
            guard !state.settled else { return nil }
            state.settled = true
            let c = state.continuation
            state.continuation = nil
            return c
        }
        cont?.resume(with: result)
    }
}

// MARK: - Provider Manager

public enum ProviderManagerError: Error, LocalizedError, Sendable {
    case invalidProfileId(String)
    case profileNotFound(String)

    public var errorDescription: String? {
        switch self {
        case .invalidProfileId(let id): return "Invalid provider id '\(id)'."
        case .profileNotFound(let id): return "Provider '\(id)' not found."
        }
    }
}

/// Manages model/provider profiles (`~/.config/wingsuit/providers.json`) and Keychain-backed API keys & OAuth tokens.
public final class ProviderManager: @unchecked Sendable {
    private struct StoreState: Sendable {
        var profiles: [String: ProviderProfile] = [:]
    }

    public let fileURL: URL
    public let secretStore: SecretStore
    private let urlSession: URLSession
    private let oauthCoordinator: OAuthFlowCoordinator
    private let lock = OSAllocatedUnfairLock(initialState: StoreState())

    public init(
        fileURL: URL = WingsuitConfig.configRootDirectory.appendingPathComponent("providers.json"),
        secretStore: SecretStore = KeychainSecretStore(),
        urlSession: URLSession = .shared
    ) {
        self.fileURL = fileURL
        self.secretStore = secretStore
        self.urlSession = urlSession
        self.oauthCoordinator = OAuthFlowCoordinator(urlSession: urlSession)
        loadOrSeed()
    }

    public static func defaultPresets() -> [ProviderProfile] {
        [
            ProviderProfile(
                id: "local-mlx",
                name: "Local MLX (OMLX)",
                kind: .mlxLocal,
                role: .system1,
                baseURL: WingsuitConfig.defaultSystem1BaseURL,
                defaultModel: "qwen-4b-mlx",
                availableModels: ["qwen-4b-mlx", "inkling-2-mini-mlx"],
                authMethod: .none,
                timeoutMs: 600,
                enabled: true,
                isDefaultSystem1: true,
                isDefaultSystem2: false
            ),
            ProviderProfile(
                id: "local-opencode",
                name: "OpenCode / Hermes Local",
                kind: .opencode,
                role: .system2,
                baseURL: WingsuitConfig.defaultSystem2BaseURL,
                defaultModel: "default",
                availableModels: [],
                authMethod: .none,
                timeoutMs: 45_000,
                enabled: true,
                isDefaultSystem1: false,
                isDefaultSystem2: true
            ),
            ProviderProfile(
                id: "openai",
                name: "OpenAI",
                kind: .openai,
                role: .both,
                baseURL: "https://api.openai.com/v1",
                defaultModel: "gpt-4.1-mini",
                availableModels: ["gpt-4.1-mini", "gpt-4.1", "o4-mini"],
                authMethod: .apiKey,
                oauthConfig: OAuthConfig(
                    authorizationURL: "https://auth.openai.com/oauth/authorize",
                    tokenURL: "https://auth.openai.com/oauth/token",
                    clientId: "",
                    scopes: "openid profile email offline_access"
                ),
                timeoutMs: 15_000,
                enabled: true
            ),
            ProviderProfile(
                id: "anthropic",
                name: "Anthropic",
                kind: .anthropic,
                role: .system2,
                baseURL: "https://api.anthropic.com/v1",
                defaultModel: "claude-sonnet-4-5",
                availableModels: ["claude-sonnet-4-5", "claude-haiku-4-5"],
                authMethod: .apiKey,
                timeoutMs: 25_000,
                enabled: true
            ),
            ProviderProfile(
                id: "openrouter",
                name: "OpenRouter",
                kind: .openrouter,
                role: .both,
                baseURL: "https://openrouter.ai/api/v1",
                defaultModel: "anthropic/claude-sonnet-4.5",
                availableModels: ["anthropic/claude-sonnet-4.5", "openai/gpt-4.1-mini"],
                authMethod: .apiKey,
                oauthConfig: OAuthConfig(
                    authorizationURL: "https://openrouter.ai/auth",
                    tokenURL: "https://openrouter.ai/api/v1/auth/keys",
                    clientId: "",
                    scopes: "openid"
                ),
                timeoutMs: 20_000,
                enabled: true
            ),
            ProviderProfile(
                id: "ollama",
                name: "Ollama Local",
                kind: .ollama,
                role: .both,
                baseURL: "http://127.0.0.1:11434/v1",
                defaultModel: "qwen2.5:7b",
                availableModels: ["qwen2.5:7b", "llama3.2:3b"],
                authMethod: .none,
                timeoutMs: 3000,
                enabled: true
            )
        ]
    }

    public func loadOrSeed() {
        if let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode([ProviderProfile].self, from: data),
           !decoded.isEmpty {
            lock.withLock { state in
                state.profiles = Dictionary(uniqueKeysWithValues: decoded.map { ($0.id, $0) })
            }
            return
        }

        let presets = Self.defaultPresets()
        lock.withLock { state in
            state.profiles = Dictionary(uniqueKeysWithValues: presets.map { ($0.id, $0) })
        }
        try? persistLockedProfiles()
    }

    public func allProfiles() -> [ProviderProfile] {
        lock.withLock { $0.profiles.values.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending } }
    }

    public func profile(id: String) -> ProviderProfile? {
        lock.withLock { $0.profiles[id] }
    }

    public func defaultProfile(for role: ProviderRole) -> ProviderProfile? {
        lock.withLock { state in
            let values = state.profiles.values.filter(\.enabled)
            switch role {
            case .system1:
                return values.first(where: \.isDefaultSystem1)
                    ?? values.first(where: { $0.role == .system1 || $0.role == .both })
            case .system2:
                return values.first(where: \.isDefaultSystem2)
                    ?? values.first(where: { $0.role == .system2 || $0.role == .both })
            case .both:
                return values.first
            }
        }
    }

    public func matchProfile(byBaseURL baseURL: String) -> ProviderProfile? {
        let normalized = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
        return lock.withLock { state in
            state.profiles.values.first {
                $0.baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased() == normalized
            }
        }
    }

    @discardableResult
    public func upsertProfile(_ profile: ProviderProfile) throws -> ProviderProfile {
        let trimmedId = profile.id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedId.isEmpty,
              trimmedId.range(of: "^[a-zA-Z0-9_-]+$", options: .regularExpression) != nil else {
            throw ProviderManagerError.invalidProfileId(profile.id)
        }

        var normalized = profile
        normalized.id = trimmedId
        let finalProfile = normalized

        lock.withLock { state in
            if finalProfile.isDefaultSystem1 {
                for key in state.profiles.keys where key != trimmedId {
                    state.profiles[key]?.isDefaultSystem1 = false
                }
            }
            if finalProfile.isDefaultSystem2 {
                for key in state.profiles.keys where key != trimmedId {
                    state.profiles[key]?.isDefaultSystem2 = false
                }
            }
            state.profiles[trimmedId] = finalProfile
        }
        try persistLockedProfiles()
        return finalProfile
    }

    public func deleteProfile(id: String) throws {
        let removed = lock.withLock { $0.profiles.removeValue(forKey: id) }
        guard removed != nil else {
            throw ProviderManagerError.profileNotFound(id)
        }
        try? clearSecrets(for: id)
        try persistLockedProfiles()
    }

    // MARK: - Credentials & Secrets

    public func setAPIKey(_ secret: String, for profileId: String) throws {
        let trimmed = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            try secretStore.delete(account: apiKeyAccount(profileId))
        } else {
            try secretStore.set(trimmed, forAccount: apiKeyAccount(profileId))
        }
    }

    public func hasSecret(for profileId: String) -> Bool {
        if let key = secretStore.get(account: apiKeyAccount(profileId)), !key.isEmpty {
            return true
        }
        if let token = oauthTokenSet(for: profileId), !token.accessToken.isEmpty {
            return true
        }
        return false
    }

    public func saveOAuthTokens(_ tokens: OAuthTokenSet, for profileId: String) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(tokens)
        guard let json = String(data: data, encoding: .utf8) else {
            throw SecretStoreError.encodingFailure
        }
        try secretStore.set(json, forAccount: oauthAccount(profileId))
    }

    public func oauthTokenSet(for profileId: String) -> OAuthTokenSet? {
        guard let raw = secretStore.get(account: oauthAccount(profileId)),
              let data = raw.data(using: .utf8) else {
            return nil
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(OAuthTokenSet.self, from: data)
    }

    public func clearSecrets(for profileId: String) throws {
        try secretStore.delete(account: apiKeyAccount(profileId))
        try secretStore.delete(account: oauthAccount(profileId))
    }

    public func startOAuthPKCE(for profileId: String) async throws -> OAuthTokenSet {
        guard let prof = profile(id: profileId), let config = prof.oauthConfig else {
            throw ProviderManagerError.profileNotFound(profileId)
        }
        let tokenSet = try await oauthCoordinator.authorizeWithPKCE(config: config)
        try saveOAuthTokens(tokenSet, for: profileId)
        return tokenSet
    }

    public func authorizationHeaders(for profileId: String) -> [String: String] {
        guard let prof = profile(id: profileId) else { return [:] }
        switch prof.authMethod {
        case .none:
            return [:]
        case .apiKey:
            guard let key = secretStore.get(account: apiKeyAccount(profileId)), !key.isEmpty else { return [:] }
            if prof.kind == .anthropic {
                return [
                    "x-api-key": key,
                    "anthropic-version": "2023-06-01"
                ]
            }
            return ["Authorization": "Bearer \(key)"]
        case .oauth2:
            if let tokenSet = oauthTokenSet(for: profileId), !tokenSet.accessToken.isEmpty {
                return ["Authorization": "\(tokenSet.tokenType) \(tokenSet.accessToken)"]
            }
            if let fallback = secretStore.get(account: apiKeyAccount(profileId)), !fallback.isEmpty {
                return ["Authorization": "Bearer \(fallback)"]
            }
            return [:]
        case .basicAuth:
            guard let secret = secretStore.get(account: apiKeyAccount(profileId)), !secret.isEmpty else { return [:] }
            let username = prof.basicUsername ?? ""
            let encoded = Data("\(username):\(secret)".utf8).base64EncodedString()
            return ["Authorization": "Basic \(encoded)"]
        case .customHeader:
            guard let headerName = prof.customHeaderName, !headerName.isEmpty,
                  let secret = secretStore.get(account: apiKeyAccount(profileId)), !secret.isEmpty else {
                return [:]
            }
            return [headerName: secret]
        }
    }

    /// Probes the provider endpoint (`/models` or base URL) and discovers available models.
    public func testConnection(profileId: String) async -> ProviderTestResult {
        guard let prof = profile(id: profileId) else {
            return ProviderTestResult(ok: false, latencyMs: 0, message: "Profile '\(profileId)' not found.")
        }

        let trimmedBase = prof.baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let probePath = (prof.kind == .opencode || prof.kind == .hermes) ? trimmedBase : "\(trimmedBase)/models"
        guard let url = URL(string: probePath) else {
            return ProviderTestResult(ok: false, latencyMs: 0, message: "Invalid base URL: \(prof.baseURL)")
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = max(2.0, Double(prof.timeoutMs) / 1000.0)
        for (k, v) in authorizationHeaders(for: profileId) {
            request.setValue(v, forHTTPHeaderField: k)
        }

        let started = Date()
        do {
            let (data, response) = try await urlSession.data(for: request)
            let elapsedMs = Int(Date().timeIntervalSince(started) * 1000.0)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let ok = (200...299).contains(status)
            let discovered = Self.parseDiscoveredModels(from: data)

            if ok && !discovered.isEmpty {
                var updated = prof
                updated.availableModels = discovered
                _ = try? upsertProfile(updated)
            }

            let msg = ok
                ? (discovered.isEmpty ? "Connected (HTTP \(status))" : "Connected · \(discovered.count) model(s)")
                : "HTTP \(status)"
            return ProviderTestResult(
                ok: ok,
                httpStatus: status,
                latencyMs: elapsedMs,
                message: msg,
                discoveredModels: discovered
            )
        } catch {
            let elapsedMs = Int(Date().timeIntervalSince(started) * 1000.0)
            return ProviderTestResult(
                ok: false,
                httpStatus: nil,
                latencyMs: elapsedMs,
                message: error.localizedDescription
            )
        }
    }

    private static func parseDiscoveredModels(from data: Data) -> [String] {
        struct ModelsEnvelope: Decodable {
            struct Entry: Decodable { let id: String }
            let data: [Entry]?
        }
        guard let envelope = try? JSONDecoder().decode(ModelsEnvelope.self, from: data),
              let entries = envelope.data else {
            return []
        }
        return entries.map(\.id)
    }

    private func apiKeyAccount(_ profileId: String) -> String {
        "\(profileId).secret"
    }

    private func oauthAccount(_ profileId: String) -> String {
        "\(profileId).oauth"
    }

    private func persistLockedProfiles() throws {
        let profiles = allProfiles()
        let dir = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(profiles)
        try data.write(to: fileURL, options: .atomic)
    }
}
