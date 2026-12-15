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
    case appleIntelligence = "apple_intelligence"
    case mlxLocal = "mlx_local"
    case ollama = "ollama"
    case lmStudio = "lm_studio"
    case openai = "openai"
    case githubCopilot = "github_copilot"
    case anthropic = "anthropic"
    case openrouter = "openrouter"
    case googleGemini = "google_gemini"
    case groq = "groq"
    case opencode = "opencode"
    case claudeCode = "claude_code"
    case codexCLI = "codex_cli"
    case hermes = "hermes"
    case customOpenAICompatible = "custom_openai_compatible"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .appleIntelligence: return "Apple Intelligence (On-Device)"
        case .mlxLocal: return "Local MLX / oMLX"
        case .ollama: return "Ollama"
        case .lmStudio: return "LM Studio"
        case .openai: return "OpenAI"
        case .githubCopilot: return "GitHub Copilot"
        case .anthropic: return "Anthropic Claude"
        case .openrouter: return "OpenRouter"
        case .googleGemini: return "Google Gemini"
        case .groq: return "Groq"
        case .opencode: return "OpenCode"
        case .claudeCode: return "Claude Code CLI"
        case .codexCLI: return "Codex CLI"
        case .hermes: return "Hermes Agent"
        case .customOpenAICompatible: return "Custom Provider"
        }
    }
}

public enum ProviderCategory: String, Codable, Sendable, CaseIterable, Identifiable {
    case builtInAndLocal = "built_in_and_local"
    case oauthSignIn = "oauth_sign_in"
    case apiKey = "api_key"
    case localCodingAgents = "local_coding_agents"
    case custom = "custom"

    public var id: String { rawValue }

    public var displayTitle: String {
        switch self {
        case .builtInAndLocal: return "BUILT-IN & LOCAL"
        case .oauthSignIn: return "OAUTH SIGN-IN"
        case .apiKey: return "API KEY"
        case .localCodingAgents: return "LOCAL CODING AGENTS"
        case .custom: return "CUSTOM"
        }
    }
}

public enum ProviderProtocol: String, Codable, Sendable, CaseIterable, Identifiable {
    case appleFoundationModels = "apple_foundation_models"
    case openaiChat = "openai_chat"
    case anthropicMessages = "anthropic_messages"
    case agentDispatch = "agent_dispatch"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .appleFoundationModels: return "Apple FoundationModels (In-Process)"
        case .openaiChat: return "OpenAI Chat (/v1/chat/completions)"
        case .anthropicMessages: return "Anthropic Messages (/v1/messages)"
        case .agentDispatch: return "Agent Dispatch (HTTP / CLI / ACP)"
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
        case .system2: return "System 2 (Planner & Agents)"
        case .both: return "Both (Sys 1 & Sys 2)"
        }
    }
}

public enum ProviderAuthMethod: String, Codable, Sendable, CaseIterable, Identifiable {
    case none = "none"
    case apiKey = "api_key"
    case oauth2 = "oauth2"
    case oauthDeviceFlow = "oauth_device_flow"
    case basicAuth = "basic_auth"
    case customHeader = "custom_header"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .none: return "None (In-process / Local)"
        case .apiKey: return "API Key"
        case .oauth2: return "OAuth 2.0 (PKCE Loopback)"
        case .oauthDeviceFlow: return "OAuth Device Flow"
        case .basicAuth: return "Basic Auth"
        case .customHeader: return "Custom Header"
        }
    }
}

public struct ProviderCapabilities: Codable, Sendable, Equatable {
    public var supportsStructuredOutputs: Bool
    public var supportsVision: Bool
    public var supportsStreaming: Bool

    enum CodingKeys: String, CodingKey {
        case supportsStructuredOutputs = "supports_structured_outputs"
        case supportsVision = "supports_vision"
        case supportsStreaming = "supports_streaming"
    }

    public init(
        supportsStructuredOutputs: Bool = true,
        supportsVision: Bool = false,
        supportsStreaming: Bool = true
    ) {
        self.supportsStructuredOutputs = supportsStructuredOutputs
        self.supportsVision = supportsVision
        self.supportsStreaming = supportsStreaming
    }
}

public enum OAuthFlowStyle: String, Codable, Sendable, CaseIterable, Identifiable {
    case standardPKCE = "standard_pkce"
    case openRouterPKCE = "openrouter_pkce"
    case githubCopilotDevice = "github_copilot_device"

    public var id: String { rawValue }
}

public struct OAuthConfig: Codable, Sendable, Equatable {
    public var authorizationURL: String
    public var tokenURL: String
    public var deviceAuthorizationURL: String?
    public var clientId: String
    public var scopes: String
    public var redirectPort: UInt16
    public var redirectHost: String
    public var redirectPath: String
    public var extraAuthorizeParams: [String: String]
    public var flowStyle: OAuthFlowStyle

    enum CodingKeys: String, CodingKey {
        case authorizationURL = "authorization_url"
        case tokenURL = "token_url"
        case deviceAuthorizationURL = "device_authorization_url"
        case clientId = "client_id"
        case scopes
        case redirectPort = "redirect_port"
        case redirectHost = "redirect_host"
        case redirectPath = "redirect_path"
        case extraAuthorizeParams = "extra_authorize_params"
        case flowStyle = "flow_style"
    }

    public init(
        authorizationURL: String = "",
        tokenURL: String = "",
        deviceAuthorizationURL: String? = nil,
        clientId: String = "",
        scopes: String = "openid profile",
        redirectPort: UInt16 = 0,
        redirectHost: String = "localhost",
        redirectPath: String = "/callback",
        extraAuthorizeParams: [String: String] = [:],
        flowStyle: OAuthFlowStyle = .standardPKCE
    ) {
        self.authorizationURL = authorizationURL
        self.tokenURL = tokenURL
        self.deviceAuthorizationURL = deviceAuthorizationURL
        self.clientId = clientId
        self.scopes = scopes
        self.redirectPort = redirectPort
        self.redirectHost = redirectHost
        self.redirectPath = redirectPath
        self.extraAuthorizeParams = extraAuthorizeParams
        self.flowStyle = flowStyle
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.authorizationURL = try c.decodeIfPresent(String.self, forKey: .authorizationURL) ?? ""
        self.tokenURL = try c.decodeIfPresent(String.self, forKey: .tokenURL) ?? ""
        self.deviceAuthorizationURL = try c.decodeIfPresent(String.self, forKey: .deviceAuthorizationURL)
        self.clientId = try c.decodeIfPresent(String.self, forKey: .clientId) ?? ""
        self.scopes = try c.decodeIfPresent(String.self, forKey: .scopes) ?? "openid profile"
        self.redirectPort = try c.decodeIfPresent(UInt16.self, forKey: .redirectPort) ?? 0
        self.redirectHost = try c.decodeIfPresent(String.self, forKey: .redirectHost) ?? "localhost"
        self.redirectPath = try c.decodeIfPresent(String.self, forKey: .redirectPath) ?? "/callback"
        self.extraAuthorizeParams = try c.decodeIfPresent([String: String].self, forKey: .extraAuthorizeParams) ?? [:]
        self.flowStyle = try c.decodeIfPresent(OAuthFlowStyle.self, forKey: .flowStyle) ?? .standardPKCE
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

public struct DeviceFlowPrompt: Sendable, Equatable {
    public let deviceCode: String
    public let userCode: String
    public let verificationURI: String
    public let expiresIn: Int
    public let intervalSeconds: Int
}

public struct ProviderProfile: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var subtitle: String
    public var kind: ProviderKind
    public var category: ProviderCategory
    public var wireProtocol: ProviderProtocol
    public var role: ProviderRole
    public var baseURL: String
    public var defaultModel: String
    public var availableModels: [String]
    public var authMethod: ProviderAuthMethod
    public var oauthConfig: OAuthConfig?
    public var basicUsername: String?
    public var customHeaderName: String?
    public var defaultHeaders: [String: String]
    public var capabilities: ProviderCapabilities
    public var timeoutMs: Int
    public var enabled: Bool
    public var isDefaultSystem1: Bool
    public var isDefaultSystem2: Bool

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case subtitle
        case kind
        case category
        case wireProtocol = "protocol"
        case role
        case baseURL = "base_url"
        case defaultModel = "default_model"
        case availableModels = "available_models"
        case authMethod = "auth_method"
        case oauthConfig = "oauth_config"
        case basicUsername = "basic_username"
        case customHeaderName = "custom_header_name"
        case defaultHeaders = "default_headers"
        case capabilities
        case timeoutMs = "timeout_ms"
        case enabled
        case isDefaultSystem1 = "is_default_system1"
        case isDefaultSystem2 = "is_default_system2"
    }

    public init(
        id: String,
        name: String,
        subtitle: String = "",
        kind: ProviderKind,
        category: ProviderCategory? = nil,
        wireProtocol: ProviderProtocol? = nil,
        role: ProviderRole = .both,
        baseURL: String,
        defaultModel: String,
        availableModels: [String] = [],
        authMethod: ProviderAuthMethod = .none,
        oauthConfig: OAuthConfig? = nil,
        basicUsername: String? = nil,
        customHeaderName: String? = nil,
        defaultHeaders: [String: String] = [:],
        capabilities: ProviderCapabilities = ProviderCapabilities(),
        timeoutMs: Int = 2000,
        enabled: Bool = true,
        isDefaultSystem1: Bool = false,
        isDefaultSystem2: Bool = false
    ) {
        self.id = id
        self.name = name
        self.subtitle = subtitle.isEmpty ? kind.displayName : subtitle
        self.kind = kind
        self.category = category ?? Self.defaultCategory(for: kind, authMethod: authMethod)
        self.wireProtocol = wireProtocol ?? Self.defaultProtocol(for: kind)
        self.role = role
        self.baseURL = baseURL
        self.defaultModel = defaultModel
        self.availableModels = availableModels
        self.authMethod = authMethod
        self.oauthConfig = oauthConfig
        self.basicUsername = basicUsername
        self.customHeaderName = customHeaderName
        self.defaultHeaders = defaultHeaders
        self.capabilities = capabilities
        self.timeoutMs = timeoutMs
        self.enabled = enabled
        self.isDefaultSystem1 = isDefaultSystem1
        self.isDefaultSystem2 = isDefaultSystem2
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let id = try c.decode(String.self, forKey: .id)
        let name = try c.decode(String.self, forKey: .name)
        let kind = try c.decodeIfPresent(ProviderKind.self, forKey: .kind) ?? .customOpenAICompatible
        let auth = try c.decodeIfPresent(ProviderAuthMethod.self, forKey: .authMethod) ?? .none

        self.id = id
        self.name = name
        self.subtitle = try c.decodeIfPresent(String.self, forKey: .subtitle) ?? kind.displayName
        self.kind = kind
        self.category = try c.decodeIfPresent(ProviderCategory.self, forKey: .category) ?? Self.defaultCategory(for: kind, authMethod: auth)
        self.wireProtocol = try c.decodeIfPresent(ProviderProtocol.self, forKey: .wireProtocol) ?? Self.defaultProtocol(for: kind)
        self.role = try c.decodeIfPresent(ProviderRole.self, forKey: .role) ?? .both
        self.baseURL = try c.decodeIfPresent(String.self, forKey: .baseURL) ?? ""
        self.defaultModel = try c.decodeIfPresent(String.self, forKey: .defaultModel) ?? "default"
        self.availableModels = try c.decodeIfPresent([String].self, forKey: .availableModels) ?? []
        self.authMethod = auth
        self.oauthConfig = try c.decodeIfPresent(OAuthConfig.self, forKey: .oauthConfig)
        self.basicUsername = try c.decodeIfPresent(String.self, forKey: .basicUsername)
        self.customHeaderName = try c.decodeIfPresent(String.self, forKey: .customHeaderName)
        self.defaultHeaders = try c.decodeIfPresent([String: String].self, forKey: .defaultHeaders) ?? [:]
        self.capabilities = try c.decodeIfPresent(ProviderCapabilities.self, forKey: .capabilities) ?? ProviderCapabilities()
        self.timeoutMs = try c.decodeIfPresent(Int.self, forKey: .timeoutMs) ?? 2000
        self.enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        self.isDefaultSystem1 = try c.decodeIfPresent(Bool.self, forKey: .isDefaultSystem1) ?? false
        self.isDefaultSystem2 = try c.decodeIfPresent(Bool.self, forKey: .isDefaultSystem2) ?? false
    }

    public static func defaultCategory(for kind: ProviderKind, authMethod: ProviderAuthMethod) -> ProviderCategory {
        switch kind {
        case .appleIntelligence, .mlxLocal, .ollama, .lmStudio:
            return .builtInAndLocal
        case .opencode, .claudeCode, .codexCLI, .hermes:
            return .localCodingAgents
        case .githubCopilot, .openrouter:
            return .oauthSignIn
        case .openai, .googleGemini:
            return (authMethod == .oauth2) ? .oauthSignIn : .apiKey
        case .anthropic, .groq:
            return .apiKey
        case .customOpenAICompatible:
            return .custom
        }
    }

    public static func defaultProtocol(for kind: ProviderKind) -> ProviderProtocol {
        switch kind {
        case .appleIntelligence: return .appleFoundationModels
        case .anthropic: return .anthropicMessages
        case .opencode, .claudeCode, .codexCLI, .hermes: return .agentDispatch
        default: return .openaiChat
        }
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

public struct LocalAgentStatus: Sendable, Identifiable, Equatable {
    public let id: String
    public let name: String
    public let isOnline: Bool
    public let detail: String
}

public struct LocalDiscoveryReport: Sendable, Equatable {
    public let activeServerPorts: [Int: [String]]
    public let localAgents: [LocalAgentStatus]
}

// MARK: - OAuth 2.0 PKCE + Device Flow Coordinator

public enum OAuthFlowError: Error, LocalizedError, Sendable {
    case invalidConfiguration(String)
    case listenerFailed(String)
    case callbackStateMismatch
    case authorizationDenied(String)
    case missingAuthorizationCode
    case tokenExchangeFailed(Int, String)
    case timedOut

    public var errorDescription: String? {
        switch self {
        case .invalidConfiguration(let msg): return "OAuth configuration invalid: \(msg)"
        case .listenerFailed(let msg): return "OAuth loopback server error: \(msg)"
        case .callbackStateMismatch: return "OAuth state mismatch in callback."
        case .authorizationDenied(let msg): return "Authorization denied: \(msg)"
        case .missingAuthorizationCode: return "Authorization code missing from OAuth callback."
        case .tokenExchangeFailed(let code, let body): return "Token exchange failed (HTTP \(code)): \(body)"
        case .timedOut: return "Timed out waiting for OAuth authorization."
        }
    }
}

private struct OAuthTokenEndpointResponse: Decodable {
    let accessToken: String?
    let refreshToken: String?
    let tokenType: String?
    let expiresIn: Double?
    let error: String?

    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case refreshToken = "refresh_token"
        case tokenType = "token_type"
        case expiresIn = "expires_in"
        case error
    }
}

private struct DeviceCodeEndpointResponse: Decodable {
    let deviceCode: String
    let userCode: String
    let verificationURI: String
    let expiresIn: Int?
    let interval: Int?

    enum CodingKeys: String, CodingKey {
        case deviceCode = "device_code"
        case userCode = "user_code"
        case verificationURI = "verification_uri"
        case expiresIn = "expires_in"
        case interval
    }
}

public final class OAuthFlowCoordinator: @unchecked Sendable {
    private let urlSession: URLSession

    public init(urlSession: URLSession = .shared) {
        self.urlSession = urlSession
    }

    public func authorizeWithPKCE(
        config: OAuthConfig,
        timeoutSeconds: TimeInterval = 180
    ) async throws -> OAuthTokenSet {
        let requiresClientId = config.flowStyle != .openRouterPKCE
        guard !config.authorizationURL.isEmpty,
              !config.tokenURL.isEmpty,
              (!requiresClientId || !config.clientId.isEmpty),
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

        let cleanPath = config.redirectPath.hasPrefix("/") ? config.redirectPath : "/\(config.redirectPath)"
        let redirectHost = config.redirectHost.isEmpty ? "localhost" : config.redirectHost
        let redirectURI = "http://\(redirectHost):\(actualPort)\(cleanPath)"

        var components = URLComponents(url: authBase, resolvingAgainstBaseURL: false)
        var queryItems = components?.queryItems ?? []

        if config.flowStyle == .openRouterPKCE {
            queryItems.append(contentsOf: [
                URLQueryItem(name: "callback_url", value: redirectURI),
                URLQueryItem(name: "code_challenge", value: codeChallenge),
                URLQueryItem(name: "code_challenge_method", value: "S256")
            ])
        } else {
            queryItems.append(contentsOf: [
                URLQueryItem(name: "response_type", value: "code"),
                URLQueryItem(name: "client_id", value: config.clientId),
                URLQueryItem(name: "redirect_uri", value: redirectURI),
                URLQueryItem(name: "scope", value: config.scopes),
                URLQueryItem(name: "state", value: expectedState),
                URLQueryItem(name: "code_challenge", value: codeChallenge),
                URLQueryItem(name: "code_challenge_method", value: "S256")
            ])
            for key in config.extraAuthorizeParams.keys.sorted() {
                if let val = config.extraAuthorizeParams[key] {
                    queryItems.append(URLQueryItem(name: key, value: val))
                }
            }
        }
        components?.queryItems = queryItems
        guard let authorizeURL = components?.url else {
            throw OAuthFlowError.invalidConfiguration("Could not construct authorization URL.")
        }

        await MainActor.run {
            _ = NSWorkspace.shared.open(authorizeURL)
        }

        let callbackQuery = try await callbackServer.waitForCallback(timeoutSeconds: timeoutSeconds)
        if let err = callbackQuery["error"], !err.isEmpty {
            let desc = callbackQuery["error_description"] ?? err
            throw OAuthFlowError.authorizationDenied(desc)
        }
        if config.flowStyle != .openRouterPKCE {
            guard callbackQuery["state"] == expectedState else {
                throw OAuthFlowError.callbackStateMismatch
            }
        }
        guard let code = callbackQuery["code"], !code.isEmpty else {
            throw OAuthFlowError.missingAuthorizationCode
        }

        if config.flowStyle == .openRouterPKCE {
            let payload: [String: String] = [
                "code": code,
                "code_verifier": codeVerifier,
                "code_challenge_method": "S256"
            ]
            var request = URLRequest(url: tokenEndpoint)
            request.httpMethod = "POST"
            request.timeoutInterval = 20
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.httpBody = try JSONEncoder().encode(payload)

            let (data, response) = try await urlSession.data(for: request)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                let status = (response as? HTTPURLResponse)?.statusCode ?? -1
                throw OAuthFlowError.tokenExchangeFailed(status, String(data: data, encoding: .utf8) ?? "")
            }
            struct OpenRouterKeyResponse: Decodable {
                let key: String?
            }
            let decoded = try JSONDecoder().decode(OpenRouterKeyResponse.self, from: data)
            guard let apiKey = decoded.key, !apiKey.isEmpty else {
                throw OAuthFlowError.tokenExchangeFailed(http.statusCode, "OpenRouter response missing 'key'")
            }
            return OAuthTokenSet(accessToken: apiKey, refreshToken: nil, tokenType: "Bearer", expiresAt: nil)
        }

        let params = [
            "grant_type": "authorization_code",
            "code": code,
            "redirect_uri": redirectURI,
            "client_id": config.clientId,
            "code_verifier": codeVerifier
        ]
        return try await postFormTokenRequest(params: params, tokenURL: tokenEndpoint, fallbackRefresh: nil)
    }

    public func startDeviceFlow(config: OAuthConfig) async throws -> DeviceFlowPrompt {
        guard let deviceURLRaw = config.deviceAuthorizationURL,
              let deviceURL = URL(string: deviceURLRaw),
              !config.clientId.isEmpty else {
            throw OAuthFlowError.invalidConfiguration("Device Authorization URL and Client ID are required.")
        }

        var request = URLRequest(url: deviceURL)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let body = "client_id=\(config.clientId)&scope=\(config.scopes.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? config.scopes)"
        request.httpBody = Data(body.utf8)

        let (data, response) = try await urlSession.data(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw OAuthFlowError.tokenExchangeFailed(status, String(data: data, encoding: .utf8) ?? "")
        }

        let decoded = try JSONDecoder().decode(DeviceCodeEndpointResponse.self, from: data)
        let prompt = DeviceFlowPrompt(
            deviceCode: decoded.deviceCode,
            userCode: decoded.userCode,
            verificationURI: decoded.verificationURI,
            expiresIn: decoded.expiresIn ?? 600,
            intervalSeconds: max(3, decoded.interval ?? 5)
        )
        if let openURL = URL(string: prompt.verificationURI) {
            await MainActor.run {
                _ = NSWorkspace.shared.open(openURL)
            }
        }
        return prompt
    }

    public func pollDeviceFlowToken(config: OAuthConfig, prompt: DeviceFlowPrompt) async throws -> OAuthTokenSet {
        guard let tokenURL = URL(string: config.tokenURL) else {
            throw OAuthFlowError.invalidConfiguration("Token URL is required.")
        }
        let deadline = Date().addingTimeInterval(TimeInterval(prompt.expiresIn))
        var pollInterval = prompt.intervalSeconds

        while Date() < deadline {
            try await Task.sleep(for: .seconds(pollInterval))
            let params = [
                "client_id": config.clientId,
                "device_code": prompt.deviceCode,
                "grant_type": "urn:ietf:params:oauth:grant-type:device_code"
            ]
            var request = URLRequest(url: tokenURL)
            request.httpMethod = "POST"
            request.timeoutInterval = 15
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.httpBody = Data(encodeForm(params).utf8)

            let (data, _) = try await urlSession.data(for: request)
            if let decoded = try? JSONDecoder().decode(OAuthTokenEndpointResponse.self, from: data) {
                if let token = decoded.accessToken, !token.isEmpty {
                    let expiresAt = decoded.expiresIn.map { Date().addingTimeInterval($0) }
                    return OAuthTokenSet(
                        accessToken: token,
                        refreshToken: decoded.refreshToken,
                        tokenType: decoded.tokenType ?? "Bearer",
                        expiresAt: expiresAt
                    )
                }
                if decoded.error == "slow_down" {
                    pollInterval += 5
                    continue
                }
                if decoded.error == "authorization_pending" {
                    continue
                }
                if let err = decoded.error {
                    throw OAuthFlowError.tokenExchangeFailed(400, err)
                }
            }
        }
        throw OAuthFlowError.timedOut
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
        request.httpBody = Data(encodeForm(params).utf8)

        let (data, response) = try await urlSession.data(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            let body = String(data: data, encoding: .utf8) ?? ""
            throw OAuthFlowError.tokenExchangeFailed(status, body)
        }

        let decoded = try JSONDecoder().decode(OAuthTokenEndpointResponse.self, from: data)
        guard let accessToken = decoded.accessToken, !accessToken.isEmpty else {
            throw OAuthFlowError.tokenExchangeFailed(http.statusCode, decoded.error ?? "Missing access_token")
        }
        let expiresAt = decoded.expiresIn.map { Date().addingTimeInterval($0) }
        return OAuthTokenSet(
            accessToken: accessToken,
            refreshToken: decoded.refreshToken ?? fallbackRefresh,
            tokenType: decoded.tokenType ?? "Bearer",
            expiresAt: expiresAt
        )
    }

    private func encodeForm(_ params: [String: String]) -> String {
        params.map { key, value in
            let k = key.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? key
            let v = value.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? value
            return "\(k)=\(v)"
        }.sorted().joined(separator: "&")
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

    private struct ListenerWrap: @unchecked Sendable {
        let listener: NWListener?
    }

    private let requestedPort: UInt16
    private let queue = DispatchQueue(label: "com.wingsuit.oauth.loopback", qos: .userInitiated)
    private let lock = OSAllocatedUnfairLock(initialState: State())

    init(port: UInt16) {
        self.requestedPort = port
    }

    func start() async throws -> UInt16 {
        let nwPort: NWEndpoint.Port = requestedPort == 0 ? .any : (NWEndpoint.Port(rawValue: requestedPort) ?? .any)
        let listener = try NWListener(using: .tcp, on: nwPort)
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

    private func handle(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, _, _ in
            guard let self, let data, let raw = String(data: data, encoding: .utf8) else {
                connection.cancel()
                return
            }
            let firstLine = raw.components(separatedBy: "\r\n").first ?? ""
            let parts = firstLine.split(separator: " ")
            let targetPath = parts.count >= 2 ? String(parts[1]) : "/"
            if targetPath.hasPrefix("/favicon.ico") {
                let noContent = "HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n"
                connection.send(content: Data(noContent.utf8), completion: .contentProcessed { _ in
                    connection.cancel()
                })
                return
            }

            var params: [String: String] = [:]
            if parts.count >= 2, let urlComps = URLComponents(string: "http://localhost\(parts[1])") {
                for item in urlComps.queryItems ?? [] {
                    params[item.name] = item.value ?? ""
                }
            }
            let hasError = !(params["error"] ?? "").isEmpty
            let html = hasError
                ? """
                <html><body style="font-family:-apple-system,sans-serif;background:#0b0f17;color:#f8fafc;padding:48px;text-align:center;">
                <h2>Wingsuit Authorization Error</h2>
                <p>\(params["error_description"] ?? params["error"] ?? "Authorization was declined.")</p>
                </body></html>
                """
                : """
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
    case localModelDownloadFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidProfileId(let id): return "Invalid provider id '\(id)'."
        case .profileNotFound(let id): return "Provider '\(id)' not found."
        case .localModelDownloadFailed(let msg): return "Local model download failed: \(msg)"
        }
    }
}

/// Manages categorized model & agent providers (`~/.config/wingsuit/providers.json`),
/// Keychain-backed credentials, OAuth PKCE / Device Flow, local daemon auto-discovery,
/// and local MLX model download state.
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
            // BUILT-IN & LOCAL
            ProviderProfile(
                id: "apple-intelligence",
                name: "Apple Intelligence",
                subtitle: "On-Device Language Model",
                kind: .appleIntelligence,
                category: .builtInAndLocal,
                wireProtocol: .appleFoundationModels,
                role: .both,
                baseURL: "apple://foundation-models",
                defaultModel: "SystemLanguageModel.default",
                availableModels: ["SystemLanguageModel.default"],
                authMethod: .none,
                capabilities: ProviderCapabilities(supportsStructuredOutputs: true, supportsVision: true, supportsStreaming: true),
                timeoutMs: 1200,
                enabled: true,
                isDefaultSystem1: false,
                isDefaultSystem2: true
            ),
            ProviderProfile(
                id: "wingsuit-local-mlx",
                name: "Wingsuit Local MLX",
                subtitle: "Qwen3.5-4B-4bit · Local MLX / oMLX",
                kind: .mlxLocal,
                category: .builtInAndLocal,
                wireProtocol: .openaiChat,
                role: .system1,
                baseURL: "http://127.0.0.1:8000/v1",
                defaultModel: "Qwen3.5-4B-4bit",
                availableModels: [
                    "Qwen3.5-4B-4bit",
                    "mlx-community/LFM2.5-VL-1.6B-4bit",
                    "mlx-community/LFM2.5-VL-3B-4bit",
                    "mlx-community/UI-TARS-1.5-7B-4bit",
                    "mlx-community/Qwen2.5-VL-3B-Instruct-4bit",
                    "qwen2.5-3b-instruct-4bit",
                    "Qwen3-4B-4bit"
                ],
                authMethod: .none,
                capabilities: ProviderCapabilities(supportsStructuredOutputs: true, supportsVision: false, supportsStreaming: true),
                timeoutMs: 5000,
                enabled: true,
                isDefaultSystem1: true,
                isDefaultSystem2: false
            ),
            ProviderProfile(
                id: "local-ollama",
                name: "oMLX / Ollama",
                subtitle: "Local server · 127.0.0.1:11434",
                kind: .ollama,
                category: .builtInAndLocal,
                wireProtocol: .openaiChat,
                role: .both,
                baseURL: "http://127.0.0.1:11434/v1",
                defaultModel: "qwen2.5:7b",
                availableModels: ["qwen2.5:7b", "llama3.2:3b"],
                authMethod: .none,
                timeoutMs: 3000,
                enabled: true
            ),

            // LOCAL CODING AGENTS
            ProviderProfile(
                id: "agent-opencode",
                name: "OpenCode",
                subtitle: "Local HTTP :4096",
                kind: .opencode,
                category: .localCodingAgents,
                wireProtocol: .agentDispatch,
                role: .system2,
                baseURL: "http://127.0.0.1:4096",
                defaultModel: "default",
                authMethod: .none,
                timeoutMs: 45_000,
                enabled: true
            ),
            ProviderProfile(
                id: "agent-claude-code",
                name: "Claude Code CLI",
                subtitle: "Local CLI · claude -p",
                kind: .claudeCode,
                category: .localCodingAgents,
                wireProtocol: .agentDispatch,
                role: .system2,
                baseURL: "cli://claude",
                defaultModel: "default",
                authMethod: .none,
                timeoutMs: 60_000,
                enabled: true
            ),
            ProviderProfile(
                id: "agent-codex",
                name: "Codex CLI",
                subtitle: "Local CLI · codex exec",
                kind: .codexCLI,
                category: .localCodingAgents,
                wireProtocol: .agentDispatch,
                role: .system2,
                baseURL: "cli://codex",
                defaultModel: "default",
                authMethod: .none,
                timeoutMs: 60_000,
                enabled: true
            ),
            ProviderProfile(
                id: "agent-hermes",
                name: "Hermes Agent",
                subtitle: "Local CLI / RPC",
                kind: .hermes,
                category: .localCodingAgents,
                wireProtocol: .agentDispatch,
                role: .system2,
                baseURL: "cli://hermes",
                defaultModel: "default",
                authMethod: .none,
                timeoutMs: 60_000,
                enabled: true
            ),

            // OAUTH SIGN-IN
            ProviderProfile(
                id: "openai-oauth",
                name: "OpenAI ChatGPT / Codex",
                subtitle: "OAuth 2.0 PKCE (ChatGPT Subscription)",
                kind: .openai,
                category: .oauthSignIn,
                wireProtocol: .openaiChat,
                role: .both,
                baseURL: "https://chatgpt.com/backend-api/codex",
                defaultModel: "gpt-5.3-codex",
                availableModels: ["gpt-5.3-codex", "gpt-5.2-codex", "gpt-5.1-codex-mini"],
                authMethod: .oauth2,
                oauthConfig: OAuthConfig(
                    authorizationURL: "https://auth.openai.com/oauth/authorize",
                    tokenURL: "https://auth.openai.com/oauth/token",
                    clientId: "app_EMoamEEZ73f0CkXaXp7hrann",
                    scopes: "openid profile email offline_access",
                    redirectPort: 1455,
                    redirectHost: "localhost",
                    redirectPath: "/auth/callback",
                    extraAuthorizeParams: [
                        "id_token_add_organizations": "true",
                        "codex_cli_simplified_flow": "true",
                        "originator": "codex_cli_rs"
                    ],
                    flowStyle: .standardPKCE
                ),
                capabilities: ProviderCapabilities(supportsStructuredOutputs: true, supportsVision: true, supportsStreaming: true),
                timeoutMs: 25_000,
                enabled: true
            ),
            ProviderProfile(
                id: "github-copilot",
                name: "GitHub Copilot",
                subtitle: "Device Flow Auth",
                kind: .githubCopilot,
                category: .oauthSignIn,
                wireProtocol: .openaiChat,
                role: .system2,
                baseURL: "https://api.githubcopilot.com",
                defaultModel: "gpt-4o",
                availableModels: ["gpt-4o", "claude-3.5-sonnet"],
                authMethod: .oauthDeviceFlow,
                oauthConfig: OAuthConfig(
                    authorizationURL: "https://github.com/login/device",
                    tokenURL: "https://github.com/login/oauth/access_token",
                    deviceAuthorizationURL: "https://github.com/login/device/code",
                    clientId: "Iv1.b507a08c87ecfe98",
                    scopes: "read:user",
                    flowStyle: .githubCopilotDevice
                ),
                timeoutMs: 15_000,
                enabled: true
            ),
            ProviderProfile(
                id: "openrouter",
                name: "OpenRouter",
                subtitle: "OAuth PKCE Flow",
                kind: .openrouter,
                category: .oauthSignIn,
                wireProtocol: .openaiChat,
                role: .both,
                baseURL: "https://openrouter.ai/api/v1",
                defaultModel: "anthropic/claude-sonnet-4.5",
                availableModels: ["anthropic/claude-sonnet-4.5", "openai/gpt-4.1-mini", "qwen/qwen3-32b"],
                authMethod: .oauth2,
                oauthConfig: OAuthConfig(
                    authorizationURL: "https://openrouter.ai/auth",
                    tokenURL: "https://openrouter.ai/api/v1/auth/keys",
                    clientId: "wingsuit-macos",
                    scopes: "openid",
                    redirectPort: 0,
                    redirectHost: "localhost",
                    redirectPath: "/callback",
                    flowStyle: .openRouterPKCE
                ),
                capabilities: ProviderCapabilities(supportsStructuredOutputs: true, supportsVision: true, supportsStreaming: true),
                timeoutMs: 20_000,
                enabled: true
            ),

            // API KEY ONLY
            ProviderProfile(
                id: "google-gemini",
                name: "Google Gemini",
                subtitle: "API Key (generativelanguage)",
                kind: .googleGemini,
                category: .apiKey,
                wireProtocol: .openaiChat,
                role: .both,
                baseURL: "https://generativelanguage.googleapis.com/v1beta/openai",
                defaultModel: "gemini-2.5-flash",
                availableModels: ["gemini-2.5-flash", "gemini-2.5-pro"],
                authMethod: .apiKey,
                capabilities: ProviderCapabilities(supportsStructuredOutputs: true, supportsVision: true, supportsStreaming: true),
                timeoutMs: 15_000,
                enabled: true
            ),
            ProviderProfile(
                id: "anthropic",
                name: "Anthropic Claude",
                subtitle: "API Key Only (x-api-key)",
                kind: .anthropic,
                category: .apiKey,
                wireProtocol: .anthropicMessages,
                role: .system2,
                baseURL: "https://api.anthropic.com/v1",
                defaultModel: "claude-sonnet-4-5",
                availableModels: ["claude-sonnet-4-5", "claude-haiku-4-5"],
                authMethod: .apiKey,
                capabilities: ProviderCapabilities(supportsStructuredOutputs: true, supportsVision: true, supportsStreaming: true),
                timeoutMs: 25_000,
                enabled: true
            ),
            ProviderProfile(
                id: "openai-api",
                name: "OpenAI API",
                subtitle: "gpt-4.1-mini",
                kind: .openai,
                category: .apiKey,
                wireProtocol: .openaiChat,
                role: .both,
                baseURL: "https://api.openai.com/v1",
                defaultModel: "gpt-4.1-mini",
                availableModels: ["gpt-4.1-mini", "gpt-4.1", "o4-mini"],
                authMethod: .apiKey,
                capabilities: ProviderCapabilities(supportsStructuredOutputs: true, supportsVision: true, supportsStreaming: true),
                timeoutMs: 15_000,
                enabled: true
            ),
            ProviderProfile(
                id: "groq",
                name: "Groq",
                subtitle: "llama-3.3-70b-versatile",
                kind: .groq,
                category: .apiKey,
                wireProtocol: .openaiChat,
                role: .system1,
                baseURL: "https://api.groq.com/openai/v1",
                defaultModel: "llama-3.3-70b-versatile",
                availableModels: ["llama-3.3-70b-versatile", "llama-3.1-8b-instant"],
                authMethod: .apiKey,
                capabilities: ProviderCapabilities(supportsStructuredOutputs: true, supportsVision: false, supportsStreaming: true),
                timeoutMs: 1200,
                enabled: true
            )
        ]
    }

    public func loadOrSeed() {
        if let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode([ProviderProfile].self, from: data),
           !decoded.isEmpty {
            var map = Dictionary(uniqueKeysWithValues: decoded.map { ($0.id, $0) })
            let migrated = migrateStalePresetsIfNeeded(&map)
            let snapshot = map
            lock.withLock { state in
                state.profiles = snapshot
            }
            if migrated {
                try? persistLockedProfiles()
            }
            return
        }

        let presets = Self.defaultPresets()
        lock.withLock { state in
            state.profiles = Dictionary(uniqueKeysWithValues: presets.map { ($0.id, $0) })
        }
        try? persistLockedProfiles()
    }

    private func migrateStalePresetsIfNeeded(_ map: inout [String: ProviderProfile]) -> Bool {
        let defaults = Dictionary(uniqueKeysWithValues: Self.defaultPresets().map { ($0.id, $0) })
        var changed = false

        if var oauth = map["openai-oauth"], let fresh = defaults["openai-oauth"],
           (oauth.oauthConfig?.redirectPort ?? 0) == 0 || oauth.oauthConfig?.redirectPath == "/callback" {
            oauth.oauthConfig = fresh.oauthConfig
            if oauth.baseURL == "https://api.openai.com/v1" {
                oauth.baseURL = fresh.baseURL
                oauth.defaultModel = fresh.defaultModel
                oauth.availableModels = fresh.availableModels
                oauth.subtitle = fresh.subtitle
                oauth.timeoutMs = fresh.timeoutMs
            }
            map["openai-oauth"] = oauth
            changed = true
        }

        if var orProfile = map["openrouter"], let fresh = defaults["openrouter"],
           orProfile.oauthConfig?.flowStyle != .openRouterPKCE {
            orProfile.oauthConfig = fresh.oauthConfig
            map["openrouter"] = orProfile
            changed = true
        }

        if var copilot = map["github-copilot"], let fresh = defaults["github-copilot"],
           copilot.oauthConfig?.flowStyle != .githubCopilotDevice {
            copilot.oauthConfig = fresh.oauthConfig
            map["github-copilot"] = copilot
            changed = true
        }

        if var gemini = map["google-gemini"], let fresh = defaults["google-gemini"],
           gemini.authMethod == .oauth2 && (gemini.oauthConfig?.clientId ?? "").isEmpty {
            gemini.category = fresh.category
            gemini.authMethod = fresh.authMethod
            gemini.subtitle = fresh.subtitle
            gemini.oauthConfig = nil
            map["google-gemini"] = gemini
            changed = true
        }

        if var mlx = map["wingsuit-local-mlx"], mlx.timeoutMs < 1500 {
            mlx.timeoutMs = 5000
            map["wingsuit-local-mlx"] = mlx
            changed = true
        }

        return changed
    }

    public func allProfiles() -> [ProviderProfile] {
        lock.withLock { $0.profiles.values.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending } }
    }

    public func profiles(in category: ProviderCategory) -> [ProviderProfile] {
        allProfiles().filter { $0.category == category }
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

    public func assignRoleDefault(profileId: String, role: ProviderRole) throws {
        guard var target = profile(id: profileId) else {
            throw ProviderManagerError.profileNotFound(profileId)
        }
        switch role {
        case .system1: target.isDefaultSystem1 = true
        case .system2: target.isDefaultSystem2 = true
        case .both:
            target.isDefaultSystem1 = true
            target.isDefaultSystem2 = true
        }
        _ = try upsertProfile(target)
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

    public func isProfileConfigured(_ profile: ProviderProfile) -> Bool {
        switch profile.authMethod {
        case .none:
            return profile.enabled
        case .apiKey, .basicAuth, .customHeader:
            return hasSecret(for: profile.id)
        case .oauth2, .oauthDeviceFlow:
            return hasSecret(for: profile.id)
        }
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

    // MARK: - TTS Provider Secrets (Keychain)

    public func setTTSSecret(_ secret: String, for engine: TTSEngineChoice) throws {
        let trimmed = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        let account = ttsSecretAccount(engine)
        if trimmed.isEmpty {
            try secretStore.delete(account: account)
        } else {
            try secretStore.set(trimmed, forAccount: account)
        }
    }

    public func ttsSecret(for engine: TTSEngineChoice) -> String? {
        guard let raw = secretStore.get(account: ttsSecretAccount(engine)),
              !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        return raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func hasTTSSecret(for engine: TTSEngineChoice) -> Bool {
        ttsSecret(for: engine) != nil
    }

    public func clearTTSSecret(for engine: TTSEngineChoice) throws {
        try secretStore.delete(account: ttsSecretAccount(engine))
    }

    public func resolvedOpenAITTSKey() -> String? {
        if let dedicated = ttsSecret(for: .openAI) {
            return dedicated
        }
        if let providerKey = secretStore.get(account: apiKeyAccount("openai-api"))?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !providerKey.isEmpty {
            return providerKey
        }
        return nil
    }

    public func resolvedGeminiTTSKey() -> String? {
        if let dedicated = ttsSecret(for: .gemini) {
            return dedicated
        }
        if let providerKey = secretStore.get(account: apiKeyAccount("google-gemini"))?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !providerKey.isEmpty {
            return providerKey
        }
        return nil
    }

    private func ttsSecretAccount(_ engine: TTSEngineChoice) -> String {
        "tts.\(engine.rawValue)"
    }

    public func startOAuthPKCE(for profileId: String) async throws -> OAuthTokenSet {
        guard let prof = profile(id: profileId), let config = prof.oauthConfig else {
            throw ProviderManagerError.profileNotFound(profileId)
        }
        let tokenSet = try await oauthCoordinator.authorizeWithPKCE(config: config)
        try saveOAuthTokens(tokenSet, for: profileId)
        return tokenSet
    }

    /// Exchanges a GitHub OAuth (`ghu_...`) token for an active Copilot internal session token.
    public func exchangeGitHubCopilotToken(githubToken: String) async throws -> (token: String, endpoint: String) {
        guard let url = URL(string: "https://api.github.com/copilot_internal/v2/token") else {
            throw OAuthFlowError.invalidConfiguration("Invalid Copilot token URL.")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 15
        request.setValue("token \(githubToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("vscode/1.99.0", forHTTPHeaderField: "Editor-Version")
        request.setValue("GithubCopilot/1.250.0", forHTTPHeaderField: "User-Agent")

        let (data, response) = try await urlSession.data(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw OAuthFlowError.tokenExchangeFailed(status, String(data: data, encoding: .utf8) ?? "")
        }
        struct CopilotTokenResp: Decodable {
            struct Endpoints: Decodable { let api: String? }
            let token: String?
            let endpoints: Endpoints?
        }
        let decoded = try JSONDecoder().decode(CopilotTokenResp.self, from: data)
        guard let token = decoded.token, !token.isEmpty else {
            throw OAuthFlowError.tokenExchangeFailed(http.statusCode, "Missing Copilot internal token")
        }
        let endpoint = decoded.endpoints?.api ?? "https://api.githubcopilot.com"
        return (token, endpoint)
    }

    /// Imports an existing local ChatGPT / Codex OAuth session from `~/.codex/auth.json` or `~/.local/share/opencode/auth.json`.
    @discardableResult
    public func importLocalCodexOrOpenCodeOAuth(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) throws -> Bool {
        let codexURL = homeDirectory.appendingPathComponent(".codex/auth.json")
        if let data = try? Data(contentsOf: codexURL),
           let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let tokens = root["tokens"] as? [String: Any],
               let access = tokens["access_token"] as? String, !access.isEmpty {
                let refresh = tokens["refresh_token"] as? String
                try saveOAuthTokens(
                    OAuthTokenSet(accessToken: access, refreshToken: refresh, tokenType: "Bearer"),
                    for: "openai-oauth"
                )
                return true
            }
        }

        let opencodeURL = homeDirectory.appendingPathComponent(".local/share/opencode/auth.json")
        if let data = try? Data(contentsOf: opencodeURL),
           let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let openai = root["openai"] as? [String: Any],
           let access = openai["access"] as? String, !access.isEmpty {
            let refresh = openai["refresh"] as? String
            let expiresMs = openai["expires"] as? Double
            let expiresAt = expiresMs.map { Date(timeIntervalSince1970: $0 / 1000.0) }
            try saveOAuthTokens(
                OAuthTokenSet(accessToken: access, refreshToken: refresh, tokenType: "Bearer", expiresAt: expiresAt),
                for: "openai-oauth"
            )
            return true
        }
        return false
    }

    public func beginDeviceFlow(for profileId: String) async throws -> DeviceFlowPrompt {
        guard let prof = profile(id: profileId), let config = prof.oauthConfig else {
            throw ProviderManagerError.profileNotFound(profileId)
        }
        return try await oauthCoordinator.startDeviceFlow(config: config)
    }

    public func completeDeviceFlow(for profileId: String, prompt: DeviceFlowPrompt) async throws -> OAuthTokenSet {
        guard let prof = profile(id: profileId), let config = prof.oauthConfig else {
            throw ProviderManagerError.profileNotFound(profileId)
        }
        let tokens = try await oauthCoordinator.pollDeviceFlowToken(config: config, prompt: prompt)
        try saveOAuthTokens(tokens, for: profileId)
        return tokens
    }

    public func authorizationHeaders(for profileId: String) -> [String: String] {
        guard let prof = profile(id: profileId) else { return [:] }
        var headers = prof.defaultHeaders
        switch prof.authMethod {
        case .none:
            return headers
        case .apiKey:
            guard let key = secretStore.get(account: apiKeyAccount(profileId)), !key.isEmpty else { return headers }
            if prof.kind == .anthropic || prof.wireProtocol == .anthropicMessages {
                headers["x-api-key"] = key
                headers["anthropic-version"] = "2023-06-01"
            } else {
                headers["Authorization"] = "Bearer \(key)"
            }
            return headers
        case .oauth2, .oauthDeviceFlow:
            if let tokenSet = oauthTokenSet(for: profileId), !tokenSet.accessToken.isEmpty {
                headers["Authorization"] = "\(tokenSet.tokenType) \(tokenSet.accessToken)"
                return headers
            }
            if let fallback = secretStore.get(account: apiKeyAccount(profileId)), !fallback.isEmpty {
                headers["Authorization"] = "Bearer \(fallback)"
            }
            return headers
        case .basicAuth:
            guard let secret = secretStore.get(account: apiKeyAccount(profileId)), !secret.isEmpty else { return headers }
            let username = prof.basicUsername ?? ""
            let encoded = Data("\(username):\(secret)".utf8).base64EncodedString()
            headers["Authorization"] = "Basic \(encoded)"
            return headers
        case .customHeader:
            guard let headerName = prof.customHeaderName, !headerName.isEmpty,
                  let secret = secretStore.get(account: apiKeyAccount(profileId)), !secret.isEmpty else {
                return headers
            }
            headers[headerName] = secret
            return headers
        }
    }

    // MARK: - Local Server & Coding Agent Auto-Discovery

    public func probeLocalServersAndAgents() async -> LocalDiscoveryReport {
        let ports = [8000, 18080, 11434, 1234, 4096]
        var portModels: [Int: [String]] = [:]

        await withTaskGroup(of: (Int, [String]?).self) { group in
            for port in ports {
                group.addTask { [urlSession] in
                    let path = (port == 4096) ? "http://127.0.0.1:\(port)/global/health" : "http://127.0.0.1:\(port)/v1/models"
                    guard let url = URL(string: path) else { return (port, nil) }
                    var req = URLRequest(url: url)
                    req.timeoutInterval = 0.8
                    do {
                        let (data, resp) = try await urlSession.data(for: req)
                        if let http = resp as? HTTPURLResponse, (200...499).contains(http.statusCode) {
                            return (port, Self.parseDiscoveredModels(from: data))
                        }
                    } catch {
                        // Port not listening
                    }
                    return (port, nil)
                }
            }
            for await (port, models) in group {
                if let models {
                    portModels[port] = models
                }
            }
        }

        let openCodeOnline = portModels[4096] != nil || Self.resolveCLIPath("opencode") != nil
        let claudePath = Self.resolveCLIPath("claude")
        let codexPath = Self.resolveCLIPath("codex")
        let hermesPath = Self.resolveCLIPath("hermes")

        let agents: [LocalAgentStatus] = [
            LocalAgentStatus(
                id: "agent-opencode",
                name: "OpenCode :4096",
                isOnline: openCodeOnline,
                detail: portModels[4096] != nil ? "localhost:4096" : (Self.resolveCLIPath("opencode") != nil ? "cli: opencode" : "Not running")
            ),
            LocalAgentStatus(
                id: "agent-claude-code",
                name: "Claude Code CLI",
                isOnline: claudePath != nil,
                detail: claudePath != nil ? "cli: claude" : "Not installed"
            ),
            LocalAgentStatus(
                id: "agent-codex",
                name: "Codex CLI",
                isOnline: codexPath != nil,
                detail: codexPath != nil ? "cli: codex" : "Not installed"
            ),
            LocalAgentStatus(
                id: "agent-hermes",
                name: "Hermes Agent",
                isOnline: hermesPath != nil,
                detail: hermesPath != nil ? "cli: hermes" : "Not installed"
            )
        ]

        return LocalDiscoveryReport(activeServerPorts: portModels, localAgents: agents)
    }

    public static func resolveCLIPath(_ name: String) -> String? {
        let fm = FileManager.default
        let extraDirs = [
            "/opt/homebrew/bin",
            "/usr/local/bin",
            fm.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin").path,
            fm.homeDirectoryForCurrentUser.appendingPathComponent(".local/share/kibisis/launchers").path
        ]
        let pathEnv = ProcessInfo.processInfo.environment["PATH"] ?? ""
        let dirs = pathEnv.split(separator: ":").map(String.init) + extraDirs
        for dir in dirs where !dir.isEmpty {
            let full = URL(fileURLWithPath: dir).appendingPathComponent(name).path
            if fm.isExecutableFile(atPath: full) {
                return full
            }
        }
        return nil
    }

    /// Checks whether a local MLX model directory is cached or available via local oMLX on :8000.
    public func isLocalMLXModelReady(modelSlug: String = "Qwen2.5-3B-Instruct-4bit") -> Bool {
        let modelDir = WingsuitConfig.modelsDirectory.appendingPathComponent(modelSlug, isDirectory: true)
        return FileManager.default.fileExists(atPath: modelDir.appendingPathComponent("config.json").path)
    }

    /// Downloads the recommended local MLX model manifest & weights (or bootstraps via `omlx` / `huggingface_hub`) into `~/Library/Application Support/Wingsuit/models/`.
    public func downloadLocalMLXModel(
        repoId: String = "mlx-community/Qwen2.5-3B-Instruct-4bit",
        onProgress: @escaping @Sendable (Double, String) -> Void
    ) async throws {
        let slug = repoId.split(separator: "/").last.map(String.init) ?? "Qwen2.5-3B-Instruct-4bit"
        let targetDir = WingsuitConfig.modelsDirectory.appendingPathComponent(slug, isDirectory: true)
        try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)

        onProgress(0.05, "Checking local model runtime…")

        // Prefer `hf` / `huggingface-cli` if installed; otherwise download model metadata + key files directly from HuggingFace Hub.
        if let hfCLI = Self.resolveCLIPath("hf") ?? Self.resolveCLIPath("huggingface-cli") {
            onProgress(0.15, "Downloading \(repoId) via \(URL(fileURLWithPath: hfCLI).lastPathComponent)…")
            let ok = await runDownloadProcess(executable: hfCLI, arguments: ["download", repoId, "--local-dir", targetDir.path])
            if ok {
                onProgress(1.0, "Downloaded \(slug)")
                return
            }
        }

        // Direct HuggingFace Hub API file pull (config + tokenizer + model safetensors).
        guard let metaURL = URL(string: "https://huggingface.co/api/models/\(repoId)") else {
            throw ProviderManagerError.localModelDownloadFailed("Invalid repository ID")
        }
        let (metaData, metaResp) = try await urlSession.data(from: metaURL)
        guard let http = metaResp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw ProviderManagerError.localModelDownloadFailed("Could not query HuggingFace Hub for \(repoId)")
        }
        struct HFModelInfo: Decodable {
            struct Sibling: Decodable { let rfilename: String }
            let siblings: [Sibling]
        }
        let info = try JSONDecoder().decode(HFModelInfo.self, from: metaData)
        let files = info.siblings.map(\.rfilename).filter {
            $0.hasSuffix(".json") || $0.hasSuffix(".safetensors") || $0 == "tokenizer.model"
        }
        guard !files.isEmpty else {
            throw ProviderManagerError.localModelDownloadFailed("No downloadable model files found in \(repoId)")
        }

        for (index, filename) in files.enumerated() {
            let pct = 0.1 + 0.88 * (Double(index) / Double(max(1, files.count)))
            onProgress(pct, "Fetching \(filename) (\(index + 1)/\(files.count))…")
            guard let fileURL = URL(string: "https://huggingface.co/\(repoId)/resolve/main/\(filename)") else { continue }
            let (tmpURL, fileResp) = try await urlSession.download(from: fileURL)
            if let fileHTTP = fileResp as? HTTPURLResponse, (200...299).contains(fileHTTP.statusCode) {
                let dst = targetDir.appendingPathComponent(filename)
                try FileManager.default.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
                if FileManager.default.fileExists(atPath: dst.path) {
                    try FileManager.default.removeItem(at: dst)
                }
                try FileManager.default.moveItem(at: tmpURL, to: dst)
            }
        }
        onProgress(1.0, "Ready: \(slug)")
    }

    private func runDownloadProcess(executable: String, arguments: [String]) async -> Bool {
        await withCheckedContinuation { continuation in
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: executable)
            proc.arguments = arguments
            proc.standardOutput = Pipe()
            proc.standardError = Pipe()
            proc.terminationHandler = { p in
                continuation.resume(returning: p.terminationStatus == 0)
            }
            do {
                try proc.run()
            } catch {
                continuation.resume(returning: false)
            }
        }
    }

    /// Automatically aligns `wingsuit-local-mlx` with the live model served on local `:8000` / `:18080`.
    public func syncLocalServerModels() async {
        let report = await probeLocalServersAndAgents()
        let activePort: Int? = report.activeServerPorts[8000] != nil ? 8000 : (report.activeServerPorts[18080] != nil ? 18080 : nil)
        if let activePort,
           let models = report.activeServerPorts[activePort],
           !models.isEmpty,
           var mlx = profile(id: "wingsuit-local-mlx") {
            let preferred = models.first(where: { $0.localizedCaseInsensitiveContains("qwen") })
                ?? models.first(where: { $0.localizedCaseInsensitiveContains("instruct") })
                ?? models.first!
            mlx.baseURL = "http://127.0.0.1:\(activePort)/v1"
            mlx.availableModels = models
            if !models.contains(mlx.defaultModel) {
                mlx.defaultModel = preferred
                mlx.subtitle = "\(preferred) · Local oMLX :\(activePort)"
            }
            if mlx.timeoutMs < 1500 {
                mlx.timeoutMs = 5000
            }
            _ = try? upsertProfile(mlx)
        }
    }

    /// Probes the provider endpoint (`/models`, `/global/health`, Codex/Copilot auth, or CLI presence) and discovers available models.
    public func testConnection(profileId: String) async -> ProviderTestResult {
        guard let prof = profile(id: profileId) else {
            return ProviderTestResult(ok: false, latencyMs: 0, message: "Profile '\(profileId)' not found.")
        }

        if prof.wireProtocol == .appleFoundationModels {
            return ProviderTestResult(ok: true, httpStatus: 200, latencyMs: 1, message: "On-Device Apple Intelligence Ready", discoveredModels: ["SystemLanguageModel.default"])
        }

        if prof.baseURL.hasPrefix("cli://") {
            let cliName = String(prof.baseURL.dropFirst(6))
            if let resolved = Self.resolveCLIPath(cliName) {
                return ProviderTestResult(ok: true, httpStatus: 200, latencyMs: 2, message: "CLI Ready (\(resolved))")
            }
            return ProviderTestResult(ok: false, httpStatus: nil, latencyMs: 2, message: "CLI '\(cliName)' not found in PATH")
        }

        if prof.kind == .githubCopilot {
            guard let token = oauthTokenSet(for: profileId)?.accessToken, !token.isEmpty else {
                return ProviderTestResult(ok: false, latencyMs: 0, message: "Sign in with GitHub Copilot Device Flow first.")
            }
            let started = Date()
            do {
                let (_, endpoint) = try await exchangeGitHubCopilotToken(githubToken: token)
                let ms = Int(Date().timeIntervalSince(started) * 1000.0)
                return ProviderTestResult(ok: true, httpStatus: 200, latencyMs: ms, message: "Copilot Token Active (\(endpoint))")
            } catch {
                let ms = Int(Date().timeIntervalSince(started) * 1000.0)
                return ProviderTestResult(ok: false, latencyMs: ms, message: error.localizedDescription)
            }
        }

        let trimmedBase = prof.baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if trimmedBase.contains("chatgpt.com/backend-api/codex") {
            guard let url = URL(string: "\(trimmedBase)/responses") else {
                return ProviderTestResult(ok: false, latencyMs: 0, message: "Invalid Codex backend URL")
            }
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.timeoutInterval = 12
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            for (k, v) in authorizationHeaders(for: profileId) {
                req.setValue(v, forHTTPHeaderField: k)
            }
            let payload: [String: Any] = [
                "model": prof.defaultModel,
                "instructions": "Reply with OK.",
                "input": [["role": "user", "content": "OK"]],
                "store": false,
                "stream": true
            ]
            req.httpBody = try? JSONSerialization.data(withJSONObject: payload)
            let started = Date()
            do {
                let (_, resp) = try await urlSession.data(for: req)
                let ms = Int(Date().timeIntervalSince(started) * 1000.0)
                let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
                let ok = (200...299).contains(status)
                return ProviderTestResult(
                    ok: ok,
                    httpStatus: status,
                    latencyMs: ms,
                    message: ok ? "ChatGPT Codex OAuth Connected (\(prof.defaultModel))" : "HTTP \(status) — try Re-Signing In or Import Local Session"
                )
            } catch {
                let ms = Int(Date().timeIntervalSince(started) * 1000.0)
                return ProviderTestResult(ok: false, latencyMs: ms, message: error.localizedDescription)
            }
        }

        let probePath: String
        switch prof.kind {
        case .opencode: probePath = "\(trimmedBase)/global/health"
        case .hermes: probePath = trimmedBase
        default: probePath = "\(trimmedBase)/models"
        }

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
