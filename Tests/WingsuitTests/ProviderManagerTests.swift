import Foundation
import Testing
@testable import WingsuitCore

@Suite("ProviderManager")
struct ProviderManagerTests {
    @Test("Seeds default presets and persists profiles without secrets")
    func seedsPresetsAndPersistsProfiles() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wingsuit-providers-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fileURL = tempDir.appendingPathComponent("providers.json")
        let secretStore = InMemorySecretStore()
        let manager = ProviderManager(fileURL: fileURL, secretStore: secretStore)

        let presets = manager.allProfiles()
        #expect(presets.count >= 10)
        #expect(manager.defaultProfile(for: .system1)?.id == "wingsuit-local-mlx")
        #expect(manager.defaultProfile(for: .system2)?.id == "apple-intelligence")

        try manager.setAPIKey("sk-super-secret-value", for: "openai-api")
        #expect(manager.hasSecret(for: "openai-api") == true)
        #expect(manager.authorizationHeaders(for: "openai-api")["Authorization"] == "Bearer sk-super-secret-value")

        // Ensure secret is never written into providers.json
        let jsonText = try String(contentsOf: fileURL, encoding: .utf8)
        #expect(!jsonText.contains("sk-super-secret-value"))

        // Reload from disk using same store
        let reloaded = ProviderManager(fileURL: fileURL, secretStore: secretStore)
        let reloadedOpenAI = reloaded.profile(id: "openai-api")
        #expect(reloadedOpenAI?.defaultModel == "gpt-4.1")
        #expect(reloadedOpenAI?.effectiveModel(for: .system1) == "gpt-4.1-mini")
        #expect(reloadedOpenAI?.effectiveModel(for: .voice) == "gpt-4o-mini-tts")
        #expect(reloaded.authorizationHeaders(for: "openai-api")["Authorization"] == "Bearer sk-super-secret-value")
    }

    @Test("Resolves Anthropic, OAuth2, Basic, and Custom Header auth headers")
    func resolvesAllAuthHeaderModes() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wingsuit-auth-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fileURL = tempDir.appendingPathComponent("providers.json")
        let secretStore = InMemorySecretStore()
        let manager = ProviderManager(fileURL: fileURL, secretStore: secretStore)

        try manager.setAPIKey("ant-key-123", for: "anthropic")
        let antHeaders = manager.authorizationHeaders(for: "anthropic")
        #expect(antHeaders["x-api-key"] == "ant-key-123")
        #expect(antHeaders["anthropic-version"] == "2023-06-01")

        let oauthProfile = ProviderProfile(
            id: "oauth-test",
            name: "OAuth Test",
            kind: .customOpenAICompatible,
            baseURL: "https://example.com/v1",
            defaultModel: "m1",
            authMethod: .oauth2
        )
        _ = try manager.upsertProfile(oauthProfile)
        try manager.saveOAuthTokens(OAuthTokenSet(accessToken: "oat-xyz", refreshToken: "rt-1"), for: "oauth-test")
        #expect(manager.authorizationHeaders(for: "oauth-test")["Authorization"] == "Bearer oat-xyz")

        let basicProfile = ProviderProfile(
            id: "basic-test",
            name: "Basic Test",
            kind: .opencode,
            baseURL: "http://127.0.0.1:4096",
            defaultModel: "default",
            authMethod: .basicAuth,
            basicUsername: "opencode"
        )
        _ = try manager.upsertProfile(basicProfile)
        try manager.setAPIKey("pw123", for: "basic-test")
        let expectedBasic = Data("opencode:pw123".utf8).base64EncodedString()
        #expect(manager.authorizationHeaders(for: "basic-test")["Authorization"] == "Basic \(expectedBasic)")

        let customProfile = ProviderProfile(
            id: "custom-hdr",
            name: "Custom Header",
            kind: .customOpenAICompatible,
            baseURL: "https://example.com/v1",
            defaultModel: "m2",
            authMethod: .customHeader,
            customHeaderName: "X-Wingsuit-Token"
        )
        _ = try manager.upsertProfile(customProfile)
        try manager.setAPIKey("tok-999", for: "custom-hdr")
        #expect(manager.authorizationHeaders(for: "custom-hdr")["X-Wingsuit-Token"] == "tok-999")
    }

    @Test("OAuth presets configure Codex loopback 1455, OpenRouter PKCE, Copilot Device Flow, and Local MLX timeout")
    func oauthAndLocalMLXPresets() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wingsuit-oauth-presets-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let manager = ProviderManager(
            fileURL: tempDir.appendingPathComponent("providers.json"),
            secretStore: InMemorySecretStore()
        )

        let openai = try #require(manager.profile(id: "openai-oauth"))
        #expect(openai.baseURL == "https://chatgpt.com/backend-api/codex")
        #expect(openai.oauthConfig?.redirectHost == "localhost")
        #expect(openai.oauthConfig?.redirectPort == 1455)
        #expect(openai.oauthConfig?.redirectPath == "/auth/callback")
        #expect(openai.oauthConfig?.extraAuthorizeParams["codex_cli_simplified_flow"] == "true")
        #expect(openai.oauthConfig?.extraAuthorizeParams["id_token_add_organizations"] == "true")

        let openrouter = try #require(manager.profile(id: "openrouter"))
        #expect(openrouter.oauthConfig?.flowStyle == .openRouterPKCE)

        let copilot = try #require(manager.profile(id: "github-copilot"))
        #expect(copilot.oauthConfig?.flowStyle == .githubCopilotDevice)

        let mlx = try #require(manager.profile(id: "wingsuit-local-mlx"))
        #expect(mlx.timeoutMs >= 5000)
    }

    @Test("FileSecretStore persists credentials with 0600 permissions and ProviderManager defaults to it")
    func fileSecretStorePersistenceAndPermissions() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wingsuit-secrets-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let credsURL = tempDir.appendingPathComponent("credentials.json")
        let store = FileSecretStore(fileURL: credsURL)
        try store.set("AIzaLocalTestSecret", forAccount: "google-gemini.secret")
        #expect(store.get(account: "google-gemini.secret") == "AIzaLocalTestSecret")

        let attrs = try FileManager.default.attributesOfItem(atPath: credsURL.path)
        let posix = (attrs[.posixPermissions] as? NSNumber)?.intValue
        #expect(posix == 0o600)

        let reloadedStore = FileSecretStore(fileURL: credsURL)
        #expect(reloadedStore.get(account: "google-gemini.secret") == "AIzaLocalTestSecret")

        let providersURL = tempDir.appendingPathComponent("providers.json")
        let pm = ProviderManager(fileURL: providersURL)
        #expect(pm.secretStore is FileSecretStore)
        #expect(pm.hasSecret(for: "google-gemini") == true)

        try store.delete(account: "google-gemini.secret")
        #expect(FileSecretStore(fileURL: credsURL).get(account: "google-gemini.secret") == nil)
    }
}
