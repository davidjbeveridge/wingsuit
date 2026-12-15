import SwiftUI
import WingsuitCore

@MainActor
public final class ProviderSettingsViewModel: ObservableObject {
    @Published public var profiles: [ProviderProfile] = []
    @Published public var selectedProfileId: String?
    @Published public var draft: ProviderProfile = ProviderProfile(
        id: "custom-provider",
        name: "Custom Provider",
        kind: .customOpenAICompatible,
        baseURL: "https://api.openai.com/v1",
        defaultModel: "gpt-4.1-mini",
        authMethod: .apiKey
    )
    @Published public var isNewDraft: Bool = false
    @Published public var secretInput: String = ""
    @Published public var hasStoredSecret: Bool = false
    @Published public var oauthTokenSet: OAuthTokenSet?
    @Published public var testResult: ProviderTestResult?
    @Published public var isTesting: Bool = false
    @Published public var isAuthenticatingOAuth: Bool = false
    @Published public var bannerMessage: String?
    @Published public var bannerIsError: Bool = false

    public let providerManager: ProviderManager

    public init(providerManager: ProviderManager) {
        self.providerManager = providerManager
        reload()
    }

    public func reload(selectId: String? = nil) {
        profiles = providerManager.allProfiles()
        let targetId = selectId ?? selectedProfileId ?? profiles.first?.id
        if let targetId, let found = profiles.first(where: { $0.id == targetId }) {
            select(profile: found)
        }
    }

    public func select(profile: ProviderProfile) {
        selectedProfileId = profile.id
        draft = profile
        isNewDraft = false
        secretInput = ""
        testResult = nil
        refreshSecretState()
    }

    public func startNewProfile() {
        let newId = "provider-\(Int(Date().timeIntervalSince1970) % 100_000)"
        selectedProfileId = nil
        draft = ProviderProfile(
            id: newId,
            name: "New Provider",
            kind: .customOpenAICompatible,
            role: .both,
            baseURL: "https://api.openai.com/v1",
            defaultModel: "gpt-4.1-mini",
            authMethod: .apiKey,
            oauthConfig: OAuthConfig(),
            timeoutMs: 15_000,
            enabled: true
        )
        isNewDraft = true
        secretInput = ""
        hasStoredSecret = false
        oauthTokenSet = nil
        testResult = nil
        bannerMessage = nil
    }

    public func refreshSecretState() {
        hasStoredSecret = providerManager.hasSecret(for: draft.id)
        oauthTokenSet = providerManager.oauthTokenSet(for: draft.id)
    }

    public func saveProfile() {
        do {
            let saved = try providerManager.upsertProfile(draft)
            if !secretInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                try providerManager.setAPIKey(secretInput, for: saved.id)
                secretInput = ""
            }
            bannerIsError = false
            bannerMessage = "Saved '\(saved.name)'."
            reload(selectId: saved.id)
        } catch {
            bannerIsError = true
            bannerMessage = error.localizedDescription
        }
    }

    public func saveSecretOnly() {
        do {
            _ = try providerManager.upsertProfile(draft)
            try providerManager.setAPIKey(secretInput, for: draft.id)
            secretInput = ""
            refreshSecretState()
            bannerIsError = false
            bannerMessage = "Credential saved in macOS Keychain."
        } catch {
            bannerIsError = true
            bannerMessage = error.localizedDescription
        }
    }

    public func clearSecret() {
        do {
            try providerManager.clearSecrets(for: draft.id)
            secretInput = ""
            refreshSecretState()
            bannerIsError = false
            bannerMessage = "Cleared stored credentials for '\(draft.name)'."
        } catch {
            bannerIsError = true
            bannerMessage = error.localizedDescription
        }
    }

    public func deleteSelected() {
        guard !isNewDraft else {
            reload()
            return
        }
        do {
            try providerManager.deleteProfile(id: draft.id)
            selectedProfileId = nil
            bannerIsError = false
            bannerMessage = "Deleted '\(draft.name)'."
            reload()
        } catch {
            bannerIsError = true
            bannerMessage = error.localizedDescription
        }
    }

    public func testConnection() {
        isTesting = true
        bannerMessage = nil
        Task {
            _ = try? providerManager.upsertProfile(draft)
            let result = await providerManager.testConnection(profileId: draft.id)
            self.testResult = result
            self.isTesting = false
            if !result.discoveredModels.isEmpty {
                self.draft.availableModels = result.discoveredModels
            }
            self.reload(selectId: draft.id)
        }
    }

    public func startOAuthFlow() {
        isAuthenticatingOAuth = true
        bannerMessage = "Opening browser for OAuth sign-in…"
        bannerIsError = false
        Task {
            do {
                _ = try providerManager.upsertProfile(draft)
                let tokens = try await providerManager.startOAuthPKCE(for: draft.id)
                self.oauthTokenSet = tokens
                self.hasStoredSecret = true
                self.bannerIsError = false
                self.bannerMessage = "OAuth connected and token saved in Keychain."
            } catch {
                self.bannerIsError = true
                self.bannerMessage = error.localizedDescription
            }
            self.isAuthenticatingOAuth = false
        }
    }
}

public struct ProviderSettingsView: View {
    @ObservedObject public var viewModel: ProviderSettingsViewModel

    public init(viewModel: ProviderSettingsViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
        HSplitView {
            // Left: Provider List
            VStack(spacing: 0) {
                HStack {
                    Text("Providers & Models")
                        .font(.headline)
                    Spacer()
                    Button {
                        viewModel.startNewProfile()
                    } label: {
                        Image(systemName: "plus")
                    }
                    .help("Add Provider Profile")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)

                Divider()

                List(selection: Binding(
                    get: { viewModel.selectedProfileId },
                    set: { id in
                        if let id, let prof = viewModel.profiles.first(where: { $0.id == id }) {
                            viewModel.select(profile: prof)
                        }
                    }
                )) {
                    ForEach(viewModel.profiles) { profile in
                        HStack(spacing: 8) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(profile.name)
                                    .font(.system(size: 13, weight: .medium))
                                Text("\(profile.kind.displayName) · \(profile.defaultModel)")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            if profile.isDefaultSystem1 {
                                badge("S1", color: .cyan)
                            }
                            if profile.isDefaultSystem2 {
                                badge("S2", color: .purple)
                            }
                        }
                        .tag(profile.id)
                        .padding(.vertical, 2)
                    }
                }
                .listStyle(.sidebar)
            }
            .frame(minWidth: 230, idealWidth: 250, maxWidth: 290)

            // Right: Provider Editor
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let msg = viewModel.bannerMessage {
                        HStack(spacing: 8) {
                            Image(systemName: viewModel.bannerIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                                .foregroundStyle(viewModel.bannerIsError ? .red : .green)
                            Text(msg)
                                .font(.system(size: 12))
                            Spacer()
                        }
                        .padding(10)
                        .background((viewModel.bannerIsError ? Color.red : Color.green).opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                    }

                    GroupBox("Profile & Endpoint") {
                        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 10) {
                            GridRow {
                                Text("Profile ID").foregroundStyle(.secondary).frame(width: 115, alignment: .trailing)
                                TextField("e.g. openai", text: $viewModel.draft.id)
                                    .textFieldStyle(.roundedBorder)
                                    .disabled(!viewModel.isNewDraft)
                            }
                            GridRow {
                                Text("Display Name").foregroundStyle(.secondary).frame(width: 115, alignment: .trailing)
                                TextField("Display Name", text: $viewModel.draft.name)
                                    .textFieldStyle(.roundedBorder)
                            }
                            GridRow {
                                Text("Provider Kind").foregroundStyle(.secondary).frame(width: 115, alignment: .trailing)
                                Picker("", selection: $viewModel.draft.kind) {
                                    ForEach(ProviderKind.allCases) { kind in
                                        Text(kind.displayName).tag(kind)
                                    }
                                }
                                .labelsHidden()
                            }
                            GridRow {
                                Text("Routing Role").foregroundStyle(.secondary).frame(width: 115, alignment: .trailing)
                                Picker("", selection: $viewModel.draft.role) {
                                    ForEach(ProviderRole.allCases) { role in
                                        Text(role.displayName).tag(role)
                                    }
                                }
                                .labelsHidden()
                            }
                            GridRow {
                                Text("Base URL").foregroundStyle(.secondary).frame(width: 115, alignment: .trailing)
                                TextField("https://api.openai.com/v1", text: $viewModel.draft.baseURL)
                                    .textFieldStyle(.roundedBorder)
                            }
                            GridRow {
                                Text("Default Model").foregroundStyle(.secondary).frame(width: 115, alignment: .trailing)
                                HStack {
                                    TextField("Model ID", text: $viewModel.draft.defaultModel)
                                        .textFieldStyle(.roundedBorder)
                                    if !viewModel.draft.availableModels.isEmpty {
                                        Menu("Pick") {
                                            ForEach(viewModel.draft.availableModels, id: \.self) { m in
                                                Button(m) { viewModel.draft.defaultModel = m }
                                            }
                                        }
                                        .fixedSize()
                                    }
                                }
                            }
                            GridRow {
                                Text("Timeout (ms)").foregroundStyle(.secondary).frame(width: 115, alignment: .trailing)
                                TextField("2000", value: $viewModel.draft.timeoutMs, format: .number)
                                    .textFieldStyle(.roundedBorder)
                                    .frame(width: 120)
                            }
                            GridRow {
                                Text("Defaults").foregroundStyle(.secondary).frame(width: 115, alignment: .trailing)
                                HStack(spacing: 16) {
                                    Toggle("Enabled", isOn: $viewModel.draft.enabled)
                                    Toggle("Default Sys 1", isOn: $viewModel.draft.isDefaultSystem1)
                                    Toggle("Default Sys 2", isOn: $viewModel.draft.isDefaultSystem2)
                                }
                            }
                        }
                        .padding(8)
                    }

                    GroupBox("Authentication & Keys (Stored in macOS Keychain)") {
                        VStack(alignment: .leading, spacing: 12) {
                            HStack {
                                Text("Auth Method").foregroundStyle(.secondary).frame(width: 115, alignment: .trailing)
                                Picker("", selection: $viewModel.draft.authMethod) {
                                    ForEach(ProviderAuthMethod.allCases) { method in
                                        Text(method.displayName).tag(method)
                                    }
                                }
                                .labelsHidden()
                                Spacer()
                                if viewModel.hasStoredSecret {
                                    badge("Stored in Keychain", color: .green)
                                }
                            }

                            switch viewModel.draft.authMethod {
                            case .none:
                                Text("No authentication header will be sent (ideal for local MLX / Ollama / local OpenCode).")
                                    .font(.system(size: 12))
                                    .foregroundStyle(.secondary)
                                    .padding(.leading, 123)

                            case .apiKey:
                                secretEntryRow(label: "API Key", placeholder: viewModel.hasStoredSecret ? "•••••••• (stored in Keychain)" : "Paste API key")

                            case .basicAuth:
                                HStack {
                                    Text("Username").foregroundStyle(.secondary).frame(width: 115, alignment: .trailing)
                                    TextField("opencode", text: Binding(
                                        get: { viewModel.draft.basicUsername ?? "" },
                                        set: { viewModel.draft.basicUsername = $0 }
                                    ))
                                    .textFieldStyle(.roundedBorder)
                                }
                                secretEntryRow(label: "Password", placeholder: viewModel.hasStoredSecret ? "•••••••• (stored in Keychain)" : "Paste password")

                            case .customHeader:
                                HStack {
                                    Text("Header Name").foregroundStyle(.secondary).frame(width: 115, alignment: .trailing)
                                    TextField("X-API-Key", text: Binding(
                                        get: { viewModel.draft.customHeaderName ?? "" },
                                        set: { viewModel.draft.customHeaderName = $0 }
                                    ))
                                    .textFieldStyle(.roundedBorder)
                                }
                                secretEntryRow(label: "Header Value", placeholder: viewModel.hasStoredSecret ? "•••••••• (stored in Keychain)" : "Paste secret value")

                            case .oauth2:
                                oauthPanel
                            }
                        }
                        .padding(8)
                    }

                    if let test = viewModel.testResult {
                        HStack(spacing: 8) {
                            Image(systemName: test.ok ? "checkmark.seal.fill" : "xmark.octagon.fill")
                                .foregroundStyle(test.ok ? .green : .orange)
                            Text("\(test.message) · \(test.latencyMs)ms")
                                .font(.system(size: 12, weight: .medium))
                            Spacer()
                        }
                        .padding(10)
                        .background((test.ok ? Color.green : Color.orange).opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                    }

                    HStack {
                        Button {
                            viewModel.testConnection()
                        } label: {
                            if viewModel.isTesting {
                                ProgressView().controlSize(.small)
                            } else {
                                Label("Test Connection & Fetch Models", systemImage: "bolt.horizontal.fill")
                            }
                        }
                        .disabled(viewModel.isTesting)

                        Spacer()

                        if !viewModel.isNewDraft {
                            Button("Delete", role: .destructive) {
                                viewModel.deleteSelected()
                            }
                        }

                        Button("Save Profile") {
                            viewModel.saveProfile()
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
                .padding(18)
            }
        }
    }

    @ViewBuilder
    private func secretEntryRow(label: String, placeholder: String) -> some View {
        HStack {
            Text(label).foregroundStyle(.secondary).frame(width: 115, alignment: .trailing)
            SecureField(placeholder, text: $viewModel.secretInput)
                .textFieldStyle(.roundedBorder)
            Button("Save Key") {
                viewModel.saveSecretOnly()
            }
            .disabled(viewModel.secretInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            if viewModel.hasStoredSecret {
                Button("Clear") {
                    viewModel.clearSecret()
                }
            }
        }
    }

    private var oauthPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            let oauthBinding = Binding<OAuthConfig>(
                get: { viewModel.draft.oauthConfig ?? OAuthConfig() },
                set: { viewModel.draft.oauthConfig = $0 }
            )
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
                GridRow {
                    Text("Authorize URL").foregroundStyle(.secondary).frame(width: 115, alignment: .trailing)
                    TextField("https://.../oauth/authorize", text: oauthBinding.authorizationURL)
                        .textFieldStyle(.roundedBorder)
                }
                GridRow {
                    Text("Token URL").foregroundStyle(.secondary).frame(width: 115, alignment: .trailing)
                    TextField("https://.../oauth/token", text: oauthBinding.tokenURL)
                        .textFieldStyle(.roundedBorder)
                }
                GridRow {
                    Text("Client ID").foregroundStyle(.secondary).frame(width: 115, alignment: .trailing)
                    TextField("Client ID", text: oauthBinding.clientId)
                        .textFieldStyle(.roundedBorder)
                }
                GridRow {
                    Text("Scopes").foregroundStyle(.secondary).frame(width: 115, alignment: .trailing)
                    TextField("openid profile", text: oauthBinding.scopes)
                        .textFieldStyle(.roundedBorder)
                }
            }

            HStack(spacing: 10) {
                Spacer().frame(width: 115)
                Button {
                    viewModel.startOAuthFlow()
                } label: {
                    if viewModel.isAuthenticatingOAuth {
                        ProgressView().controlSize(.small)
                    } else {
                        Label("Sign In via Browser (PKCE)", systemImage: "safari.fill")
                    }
                }
                .disabled(viewModel.isAuthenticatingOAuth)

                if let tokens = viewModel.oauthTokenSet {
                    badge(tokens.isExpired ? "Token Expired" : "OAuth Connected", color: tokens.isExpired ? .orange : .green)
                    Button("Revoke") {
                        viewModel.clearSecret()
                    }
                }
            }

            secretEntryRow(label: "Or Bearer Token", placeholder: "Optional manual OAuth token")
        }
    }

    private func badge(_ title: String, color: Color) -> some View {
        Text(title)
            .font(.system(size: 10, weight: .semibold, design: .rounded))
            .foregroundStyle(color)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(color.opacity(0.16), in: Capsule())
    }
}
