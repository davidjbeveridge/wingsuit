import AppKit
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
        category: .custom,
        wireProtocol: .openaiChat,
        role: .both,
        baseURL: "https://api.openai.com/v1",
        defaultModel: "gpt-4o-mini",
        authMethod: .apiKey
    )
    @Published public var isNewDraft: Bool = false
    @Published public var secretInput: String = ""
    @Published public var hasStoredSecret: Bool = false
    @Published public var oauthTokenSet: OAuthTokenSet?
    @Published public var testResult: ProviderTestResult?
    @Published public var isTesting: Bool = false
    @Published public var isAuthenticatingOAuth: Bool = false
    @Published public var deviceFlowPrompt: DeviceFlowPrompt?
    @Published public var discoveryReport: LocalDiscoveryReport?
    @Published public var mlxModelReady: Bool = false
    @Published public var isDownloadingMLX: Bool = false
    @Published public var mlxDownloadProgress: Double = 0
    @Published public var mlxDownloadStatus: String = ""
    @Published public var bannerMessage: String?
    @Published public var bannerIsError: Bool = false
    @Published public var showOAuthAdvanced: Bool = false

    public let providerManager: ProviderManager

    public init(providerManager: ProviderManager) {
        self.providerManager = providerManager
    }

    public func reload(selectId: String? = nil) {
        profiles = providerManager.allProfiles()
        mlxModelReady = providerManager.isLocalMLXModelReady()
        let targetId = selectId ?? selectedProfileId ?? profiles.first?.id
        if let targetId, let found = profiles.first(where: { $0.id == targetId }) {
            select(profile: found)
        }
        refreshDiscoveryAsync()
    }

    public func refreshDiscoveryAsync() {
        Task { @MainActor [weak self, providerManager] in
            let report = await providerManager.probeLocalServersAndAgents()
            self?.discoveryReport = report
            self?.mlxModelReady = providerManager.isLocalMLXModelReady()
        }
    }

    public func system1SummaryProfile() -> ProviderProfile? {
        providerManager.defaultProfile(for: .system1)
            ?? profiles.first(where: { $0.id == "apple-intelligence" })
    }

    public func system2SummaryProfile() -> ProviderProfile? {
        providerManager.defaultProfile(for: .system2)
            ?? profiles.first(where: { $0.id == "agent-opencode" })
            ?? profiles.first(where: { $0.id == "apple-intelligence" })
    }

    public func select(profile: ProviderProfile) {
        selectedProfileId = profile.id
        draft = profile
        isNewDraft = false
        secretInput = ""
        testResult = nil
        deviceFlowPrompt = nil
        refreshSecretState()
    }

    public func startNewCustomProvider() {
        let suffix = Int(Date().timeIntervalSince1970) % 100_000
        let newId = "custom-\(suffix)"
        selectedProfileId = nil
        draft = ProviderProfile(
            id: newId,
            name: "Custom OpenAI Provider",
            subtitle: "Custom OpenAI Chat Endpoint",
            kind: .customOpenAICompatible,
            category: .custom,
            wireProtocol: .openaiChat,
            role: .both,
            baseURL: "https://api.fireworks.ai/inference/v1",
            defaultModel: "accounts/fireworks/models/qwen2p5-72b-instruct",
            authMethod: .apiKey,
            capabilities: ProviderCapabilities(supportsStructuredOutputs: true, supportsVision: true, supportsStreaming: true),
            timeoutMs: 8000
        )
        isNewDraft = true
        secretInput = ""
        hasStoredSecret = false
        oauthTokenSet = nil
        testResult = nil
        deviceFlowPrompt = nil
    }

    public func refreshSecretState() {
        let id = draft.id
        hasStoredSecret = providerManager.hasSecret(for: id)
        oauthTokenSet = providerManager.oauthTokenSet(for: id)
    }

    public func isConfigured(_ prof: ProviderProfile) -> Bool {
        providerManager.isProfileConfigured(prof)
    }

    public func badgeText(for prof: ProviderProfile) -> (String, Color)? {
        if prof.kind == .appleIntelligence {
            return ("Ready", .green)
        }
        if prof.isDefaultSystem1 {
            return ("Active S1", .cyan)
        }
        if prof.isDefaultSystem2 {
            return ("Active S2", .purple)
        }
        if prof.kind == .mlxLocal {
            if let ports = discoveryReport?.activeServerPorts, ports[8000] != nil {
                return ("Online :8000", .green)
            }
            return mlxModelReady ? ("Downloaded", .teal) : ("Downloadable", .secondary)
        }
        if prof.kind == .ollama || prof.kind == .lmStudio {
            if let ports = discoveryReport?.activeServerPorts, (ports[11434] != nil || ports[1234] != nil || ports[18080] != nil) {
                return ("Auto-detected", .green)
            }
            return nil
        }
        if prof.category == .localCodingAgents {
            let online = discoveryReport?.localAgents.first(where: { $0.id == prof.id })?.isOnline ?? false
            return online ? ("Online", .green) : ("Not detected", .secondary)
        }
        if prof.authMethod == .oauth2 || prof.authMethod == .oauthDeviceFlow {
            return providerManager.oauthTokenSet(for: prof.id) != nil ? ("Connected", .green) : nil
        }
        if prof.authMethod != .none {
            return providerManager.hasSecret(for: prof.id) ? ("Configured", .green) : nil
        }
        return nil
    }

    public func saveDraft() {
        var prepared = draft
        let cleanId = prepared.id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanId.isEmpty else {
            bannerIsError = true
            bannerMessage = "Provider ID cannot be empty."
            return
        }
        prepared.id = cleanId
        if prepared.isDefaultSystem1 && prepared.isDefaultSystem2 {
            prepared.role = .both
        } else if prepared.isDefaultSystem1 {
            prepared.role = .system1
        } else if prepared.isDefaultSystem2 {
            prepared.role = .system2
        }

        do {
            let saved = try providerManager.upsertProfile(prepared)
            if saved.isDefaultSystem1 {
                try providerManager.assignRoleDefault(profileId: saved.id, role: .system1)
            }
            if saved.isDefaultSystem2 {
                try providerManager.assignRoleDefault(profileId: saved.id, role: .system2)
            }
            if !secretInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                try providerManager.setAPIKey(secretInput.trimmingCharacters(in: .whitespacesAndNewlines), for: saved.id)
                secretInput = ""
            }
            bannerIsError = false
            bannerMessage = "Saved '\(saved.name)'."
            isNewDraft = false
            reload(selectId: saved.id)
        } catch {
            bannerIsError = true
            bannerMessage = "Save failed: \(error.localizedDescription)"
        }
    }

    public func saveSecretOnly() {
        let trimmed = secretInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        do {
            _ = try providerManager.upsertProfile(draft)
            try providerManager.setAPIKey(trimmed, for: draft.id)
            secretInput = ""
            refreshSecretState()
            reload(selectId: draft.id)
            bannerIsError = false
            bannerMessage = "Saved credential in macOS Keychain."
        } catch {
            bannerIsError = true
            bannerMessage = "Keychain save failed: \(error.localizedDescription)"
        }
    }

    public func clearSecrets() {
        try? providerManager.clearSecrets(for: draft.id)
        refreshSecretState()
        reload(selectId: draft.id)
        bannerIsError = false
        bannerMessage = "Cleared credentials for '\(draft.name)'."
    }

    public func deleteSelected() {
        guard !isNewDraft, let id = selectedProfileId else { return }
        do {
            try providerManager.deleteProfile(id: id)
            selectedProfileId = nil
            bannerIsError = false
            bannerMessage = "Removed provider '\(id)'."
            reload()
        } catch {
            bannerIsError = true
            bannerMessage = error.localizedDescription
        }
    }

    public func testConnection() {
        saveDraft()
        let id = draft.id
        isTesting = true
        testResult = nil
        Task { @MainActor [weak self, providerManager] in
            let res = await providerManager.testConnection(profileId: id)
            self?.testResult = res
            self?.isTesting = false
            if res.ok && !res.discoveredModels.isEmpty {
                self?.reload(selectId: id)
            }
        }
    }

    public func signInOAuth(for prof: ProviderProfile? = nil) {
        let target = prof ?? draft
        if target.id == draft.id {
            saveDraft()
        }
        if target.authMethod == .oauthDeviceFlow {
            startDeviceFlow(for: target)
            return
        }
        guard target.oauthConfig?.flowStyle == .openRouterPKCE || !(target.oauthConfig?.clientId ?? "").isEmpty else {
            bannerIsError = true
            bannerMessage = "Enter OAuth Client ID for '\(target.name)' in Authentication Details first (or paste an API Key)."
            select(profile: target)
            showOAuthAdvanced = true
            return
        }
        isAuthenticatingOAuth = true
        let id = target.id
        Task { @MainActor [weak self, providerManager] in
            do {
                _ = try await providerManager.startOAuthPKCE(for: id)
                self?.bannerIsError = false
                self?.bannerMessage = "OAuth sign-in succeeded for '\(target.name)'."
                self?.reload(selectId: id)
            } catch {
                self?.bannerIsError = true
                self?.bannerMessage = "OAuth failed: \(error.localizedDescription)"
            }
            self?.isAuthenticatingOAuth = false
        }
    }

    public func startDeviceFlow(for prof: ProviderProfile) {
        let id = prof.id
        select(profile: prof)
        isAuthenticatingOAuth = true
        bannerMessage = nil
        Task { @MainActor [weak self, providerManager] in
            do {
                let prompt = try await providerManager.beginDeviceFlow(for: id)
                self?.deviceFlowPrompt = prompt
                if let url = URL(string: prompt.verificationURI) {
                    NSWorkspace.shared.open(url)
                }
                _ = try await providerManager.completeDeviceFlow(for: id, prompt: prompt)
                self?.deviceFlowPrompt = nil
                self?.bannerIsError = false
                self?.bannerMessage = "Device Flow authorized '\(prof.name)'."
                self?.reload(selectId: id)
            } catch {
                self?.bannerIsError = true
                self?.bannerMessage = "Device Flow failed: \(error.localizedDescription)"
            }
            self?.isAuthenticatingOAuth = false
        }
    }

    public func importLocalOpenAISession() {
        do {
            let imported = try providerManager.importLocalCodexOrOpenCodeOAuth()
            if imported {
                bannerIsError = false
                bannerMessage = "Imported local Codex / OpenCode ChatGPT OAuth session into Keychain."
                reload(selectId: "openai-oauth")
            } else {
                bannerIsError = true
                bannerMessage = "No local Codex (~/.codex/auth.json) or OpenCode ChatGPT session found."
            }
        } catch {
            bannerIsError = true
            bannerMessage = "Session import failed: \(error.localizedDescription)"
        }
    }

    public func downloadLocalMLX() {
        isDownloadingMLX = true
        mlxDownloadProgress = 0.05
        mlxDownloadStatus = "Starting download…"
        Task { @MainActor [weak self, providerManager] in
            do {
                try await providerManager.downloadLocalMLXModel { pct, status in
                    Task { @MainActor in
                        self?.mlxDownloadProgress = pct
                        self?.mlxDownloadStatus = status
                    }
                }
                self?.mlxModelReady = true
                self?.bannerIsError = false
                self?.bannerMessage = "Local MLX pilot model ready in ~/Library/Application Support/Wingsuit/models/."
                self?.reload(selectId: "wingsuit-local-mlx")
            } catch {
                self?.bannerIsError = true
                self?.bannerMessage = "Model download failed: \(error.localizedDescription)"
            }
            self?.isDownloadingMLX = false
        }
    }
}

public struct ProviderSettingsView: View {
    @ObservedObject public var viewModel: ProviderSettingsViewModel

    public init(viewModel: ProviderSettingsViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            activeSlotCards

            if let msg = viewModel.bannerMessage {
                HStack(spacing: 8) {
                    Image(systemName: viewModel.bannerIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .foregroundStyle(viewModel.bannerIsError ? .red : .green)
                    Text(msg).font(.system(size: 12))
                    Spacer()
                    Button("Dismiss") { viewModel.bannerMessage = nil }
                        .buttonStyle(.borderless)
                        .font(.system(size: 11))
                }
                .padding(8)
                .background((viewModel.bannerIsError ? Color.red : Color.green).opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
            }

            HStack(alignment: .top, spacing: 14) {
                leftProviderCatalog
                    .frame(width: 290)
                rightProviderDetails
            }
        }
        .padding(16)
    }

    private var activeSlotCards: some View {
        HStack(spacing: 12) {
            let s1 = viewModel.system1SummaryProfile()
            slotCard(
                title: "System 1 (Fast Reflex)",
                dotColor: .cyan,
                statusText: s1?.kind == .appleIntelligence ? "ZERO-CONFIG" : "ACTIVE",
                detail: s1.map { "\($0.name) · \($0.defaultModel) (\($0.timeoutMs)ms)" } ?? "Apple Intelligence · Ready Now",
                onSelect: {
                    if let s1 { viewModel.select(profile: s1) }
                }
            )

            let s2 = viewModel.system2SummaryProfile()
            slotCard(
                title: "System 2 (Deep Planner & Agents)",
                dotColor: .purple,
                statusText: s2.map { viewModel.isConfigured($0) ? "CONNECTED" : "READY" } ?? "READY",
                detail: s2.map { "\($0.name) · \($0.baseURL.isEmpty ? $0.defaultModel : $0.baseURL)" } ?? "OpenCode Local · :4096",
                onSelect: {
                    if let s2 { viewModel.select(profile: s2) }
                }
            )
        }
    }

    private func slotCard(
        title: String,
        dotColor: Color,
        statusText: String,
        detail: String,
        onSelect: @escaping () -> Void
    ) -> some View {
        Button(action: onSelect) {
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text(title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.primary)
                    Spacer()
                    HStack(spacing: 5) {
                        Circle().fill(dotColor).frame(width: 7, height: 7)
                        Text(statusText)
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(dotColor)
                    }
                }
                Text(detail)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .stroke(Color.white.opacity(0.10), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }

    private var leftProviderCatalog: some View {
        VStack(spacing: 8) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(ProviderCategory.allCases, id: \.self) { category in
                        let items = viewModel.profiles.filter { $0.category == category }
                        if !items.isEmpty {
                            VStack(alignment: .leading, spacing: 5) {
                                Text(category.displayTitle)
                                    .font(.system(size: 10, weight: .bold))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 4)

                                ForEach(items) { prof in
                                    providerSidebarRow(prof)
                                }
                            }
                        }
                    }
                }
                .padding(.vertical, 2)
            }

            Button {
                viewModel.startNewCustomProvider()
            } label: {
                HStack {
                    Image(systemName: "plus")
                    Text("Add Custom Provider")
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
                .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(Color.white.opacity(0.12), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                )
            }
            .buttonStyle(.plain)
        }
    }

    private func providerSidebarRow(_ prof: ProviderProfile) -> some View {
        let selected = !viewModel.isNewDraft && viewModel.selectedProfileId == prof.id
        return HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(prof.name)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                Text(prof.subtitle)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)

            if let (text, color) = viewModel.badgeText(for: prof) {
                Text(text)
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(color)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(color.opacity(0.16), in: Capsule())
            } else if prof.authMethod == .oauth2 || prof.authMethod == .oauthDeviceFlow {
                Button(prof.kind == .googleGemini || prof.kind == .openrouter ? "Connect" : "Sign In") {
                    viewModel.signInOAuth(for: prof)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .contentShape(Rectangle())
        .background(
            selected ? Color.white.opacity(0.13) : Color.white.opacity(0.03),
            in: RoundedRectangle(cornerRadius: 7)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7)
                .stroke(selected ? Color.cyan.opacity(0.55) : Color.clear, lineWidth: 1)
        )
        .onTapGesture {
            viewModel.select(profile: prof)
        }
    }

    private var rightProviderDetails: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(viewModel.isNewDraft ? "New Custom Provider" : "\(viewModel.draft.name) — Provider Details")
                    .font(.system(size: 14, weight: .semibold))
                Spacer()
                if viewModel.draft.kind == .mlxLocal {
                    if viewModel.isDownloadingMLX {
                        ProgressView(value: viewModel.mlxDownloadProgress)
                            .frame(width: 110)
                        Text(viewModel.mlxDownloadStatus)
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    } else if !viewModel.mlxModelReady {
                        Button("Download Qwen2.5-3B-4bit (2.2 GB)") {
                            viewModel.downloadLocalMLX()
                        }
                        .controlSize(.small)
                    }
                }
            }

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 11) {
                    if viewModel.isNewDraft {
                        labeledRow("Name") {
                            TextField("Custom Provider", text: $viewModel.draft.name)
                                .textFieldStyle(.roundedBorder)
                        }
                    }

                    labeledRow("Role Assignment") {
                        HStack(spacing: 14) {
                            Toggle("System 1 (Fast Reflex)", isOn: $viewModel.draft.isDefaultSystem1)
                            Toggle("System 2 (Deep Planner)", isOn: $viewModel.draft.isDefaultSystem2)
                        }
                        .font(.system(size: 12))
                    }

                    labeledRow("Protocol") {
                        Picker("Protocol", selection: $viewModel.draft.wireProtocol) {
                            ForEach(ProviderProtocol.allCases) { proto in
                                Text(proto.displayName).tag(proto)
                            }
                        }
                        .labelsHidden()
                    }

                    if viewModel.draft.wireProtocol != .appleFoundationModels {
                        labeledRow("Base URL") {
                            TextField("http://127.0.0.1:8000/v1", text: $viewModel.draft.baseURL)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 12, design: .monospaced))
                        }

                        labeledRow("Model ID") {
                            HStack(spacing: 8) {
                                TextField("model-id", text: $viewModel.draft.defaultModel)
                                    .textFieldStyle(.roundedBorder)
                                    .font(.system(size: 12, design: .monospaced))

                                if !viewModel.draft.availableModels.isEmpty {
                                    Menu("Discovered (\(viewModel.draft.availableModels.count))") {
                                        ForEach(viewModel.draft.availableModels, id: \.self) { m in
                                            Button(m) {
                                                viewModel.draft.defaultModel = m
                                            }
                                        }
                                    }
                                    .frame(maxWidth: 165)
                                }
                            }
                        }
                    }

                    labeledRow("Timeout (ms)") {
                        TextField("600", value: $viewModel.draft.timeoutMs, format: .number)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 90)
                    }

                    labeledRow("Capabilities") {
                        HStack(spacing: 14) {
                            Toggle("Structured JSON", isOn: $viewModel.draft.capabilities.supportsStructuredOutputs)
                            Toggle("Vision", isOn: $viewModel.draft.capabilities.supportsVision)
                            Toggle("Streaming", isOn: $viewModel.draft.capabilities.supportsStreaming)
                        }
                        .font(.system(size: 11))
                    }

                    Divider().padding(.vertical, 2)

                    labeledRow("Authentication") {
                        VStack(alignment: .leading, spacing: 8) {
                            Picker("Authentication", selection: $viewModel.draft.authMethod) {
                                ForEach(ProviderAuthMethod.allCases) { auth in
                                    Text(auth.displayName).tag(auth)
                                }
                            }
                            .labelsHidden()

                            authDetailPanel
                        }
                    }

                    labeledRow("Keychain Status") {
                        HStack(spacing: 8) {
                            let stored = viewModel.hasStoredSecret || viewModel.oauthTokenSet != nil
                            HStack(spacing: 5) {
                                Image(systemName: stored ? "lock.fill" : (viewModel.draft.authMethod == .none ? "checkmark.shield" : "lock.open"))
                                Text(
                                    viewModel.draft.authMethod == .none
                                        ? "No credentials required"
                                        : (stored ? "Stored in macOS Keychain" : "Not configured")
                                )
                            }
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(stored || viewModel.draft.authMethod == .none ? .green : .orange)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(
                                (stored || viewModel.draft.authMethod == .none ? Color.green : Color.orange).opacity(0.14),
                                in: RoundedRectangle(cornerRadius: 6)
                            )

                            if stored {
                                Button("Clear") { viewModel.clearSecrets() }
                                    .controlSize(.small)
                            }
                        }
                    }

                    if let res = viewModel.testResult {
                        HStack(spacing: 8) {
                            Image(systemName: res.ok ? "checkmark.circle.fill" : "xmark.octagon.fill")
                                .foregroundStyle(res.ok ? .green : .red)
                            Text("\(res.message) (\(res.latencyMs) ms)")
                                .font(.system(size: 12))
                        }
                        .padding(8)
                        .background((res.ok ? Color.green : Color.red).opacity(0.12), in: RoundedRectangle(cornerRadius: 7))
                    }
                }
            }

            Divider()

            HStack(spacing: 10) {
                Button {
                    viewModel.testConnection()
                } label: {
                    if viewModel.isTesting {
                        ProgressView().controlSize(.small)
                    } else {
                        Label("Test & Fetch Models", systemImage: "bolt.fill")
                    }
                }
                .disabled(viewModel.isTesting)

                Spacer()

                Button("Save Changes") {
                    viewModel.saveDraft()
                }
                .buttonStyle(.borderedProminent)

                if !viewModel.isNewDraft && viewModel.draft.kind == .customOpenAICompatible {
                    Button("Remove Provider", role: .destructive) {
                        viewModel.deleteSelected()
                    }
                }
            }
        }
        .padding(14)
        .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color.white.opacity(0.08), lineWidth: 1)
        )
    }

    @ViewBuilder
    private var authDetailPanel: some View {
        switch viewModel.draft.authMethod {
        case .none:
            Text("No authorization headers required.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        case .apiKey, .basicAuth, .customHeader:
            HStack(spacing: 8) {
                SecureField(
                    viewModel.draft.kind == .anthropic ? "sk-ant-…" : "Paste API Key / Secret",
                    text: $viewModel.secretInput
                )
                .textFieldStyle(.roundedBorder)
                Button("Save Key") {
                    viewModel.saveSecretOnly()
                }
                .disabled(viewModel.secretInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        case .oauthDeviceFlow:
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Button(viewModel.isAuthenticatingOAuth ? "Waiting for Browser Auth…" : "Start Device Flow") {
                        viewModel.signInOAuth()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(viewModel.isAuthenticatingOAuth)
                }
                if let prompt = viewModel.deviceFlowPrompt {
                    HStack(spacing: 10) {
                        Text("Enter code at GitHub:")
                            .font(.system(size: 11))
                        Text(prompt.userCode)
                            .font(.system(size: 14, weight: .bold, design: .monospaced))
                            .foregroundStyle(.cyan)
                            .textSelection(.enabled)
                        Button("Copy Code") {
                            let pb = NSPasteboard.general
                            pb.clearContents()
                            pb.setString(prompt.userCode, forType: .string)
                        }
                        .controlSize(.mini)
                    }
                    .padding(8)
                    .background(Color.cyan.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
                }
            }
        case .oauth2:
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Button(viewModel.isAuthenticatingOAuth ? "Waiting for Callback…" : "Sign In with OAuth PKCE") {
                        viewModel.signInOAuth()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(viewModel.isAuthenticatingOAuth)

                    if viewModel.draft.id == "openai-oauth" {
                        Button("Import Local Codex / OpenCode Session") {
                            viewModel.importLocalOpenAISession()
                        }
                        .controlSize(.small)
                    }

                    Button(viewModel.showOAuthAdvanced ? "Hide Endpoints" : "OAuth Client Settings") {
                        viewModel.showOAuthAdvanced.toggle()
                    }
                    .buttonStyle(.borderless)
                    .font(.system(size: 11))
                }

                if viewModel.showOAuthAdvanced {
                    let oauthBinding = Binding<OAuthConfig>(
                        get: {
                            viewModel.draft.oauthConfig ?? OAuthConfig(
                                authorizationURL: "",
                                tokenURL: "",
                                clientId: "",
                                scopes: "openid profile"
                            )
                        },
                        set: { viewModel.draft.oauthConfig = $0 }
                    )
                    TextField("Client ID", text: oauthBinding.clientId).textFieldStyle(.roundedBorder)
                    TextField("Auth URL", text: oauthBinding.authorizationURL).textFieldStyle(.roundedBorder)
                    TextField("Token URL", text: oauthBinding.tokenURL).textFieldStyle(.roundedBorder)
                    TextField("Scopes", text: oauthBinding.scopes).textFieldStyle(.roundedBorder)
                }

                HStack(spacing: 8) {
                    SecureField("Or paste bearer key manually…", text: $viewModel.secretInput)
                        .textFieldStyle(.roundedBorder)
                    Button("Save Key") {
                        viewModel.saveSecretOnly()
                    }
                    .disabled(viewModel.secretInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }

    private func labeledRow<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text(label)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .frame(width: 120, alignment: .trailing)
                .padding(.top, 4)
            content()
        }
    }
}
