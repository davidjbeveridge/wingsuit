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
    public let settingsStore: SettingsStore?

    public init(providerManager: ProviderManager, settingsStore: SettingsStore? = nil) {
        self.providerManager = providerManager
        self.settingsStore = settingsStore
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

    public func voiceSummaryProfile() -> ProviderProfile? {
        providerManager.defaultProfile(for: .voice)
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
        let activeRoles = [
            prof.isDefaultSystem1 ? "S1" : nil,
            prof.isDefaultSystem2 ? "S2" : nil,
            prof.isDefaultVoice ? "Voice" : nil
        ].compactMap { $0 }
        if !activeRoles.isEmpty {
            let color: Color = prof.isDefaultSystem1 ? .cyan : (prof.isDefaultSystem2 ? .purple : .orange)
            let label = activeRoles.count == 1
                ? "Active \(activeRoles[0])"
                : "Active \(activeRoles.joined(separator: "+"))"
            return (label, color)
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
            if saved.isDefaultVoice {
                try providerManager.assignRoleDefault(profileId: saved.id, role: .voice)
                settingsStore?.update { $0.ttsEngine = .providerDefault }
            } else if settingsStore?.current().ttsEngine == .providerDefault,
                      providerManager.defaultProfile(for: .voice) == nil {
                settingsStore?.update { $0.ttsEngine = .appleAVSpeech }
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
        HStack(spacing: 10) {
            let s1 = viewModel.system1SummaryProfile()
            slotCard(
                title: "System 1 (Fast / Visual)",
                dotColor: .cyan,
                statusText: s1?.kind == .appleIntelligence ? "ZERO-CONFIG" : "ACTIVE",
                detail: s1.map { "\($0.name) · \($0.effectiveModel(for: .system1)) (\($0.timeoutMs)ms)" } ?? "Apple Intelligence · Ready Now",
                onSelect: {
                    if let s1 { viewModel.select(profile: s1) }
                }
            )

            let s2 = viewModel.system2SummaryProfile()
            slotCard(
                title: "System 2 (Deep Planner)",
                dotColor: .purple,
                statusText: s2.map { viewModel.isConfigured($0) ? "CONNECTED" : "READY" } ?? "READY",
                detail: s2.map {
                    let target = $0.effectiveModel(for: .system2)
                    return "\($0.name) · \(target.isEmpty ? $0.baseURL : target)"
                } ?? "OpenCode Local · :4096",
                onSelect: {
                    if let s2 { viewModel.select(profile: s2) }
                }
            )

            let voice = viewModel.voiceSummaryProfile()
            slotCard(
                title: "Voice / TTS",
                dotColor: .orange,
                statusText: voice.map { viewModel.isConfigured($0) ? "ACTIVE" : "READY" } ?? "BUILT-IN",
                detail: voice.map { "\($0.name) · \($0.effectiveModel(for: .voice))" } ?? "macOS Built-in · Lightweight Default",
                onSelect: {
                    if let voice {
                        viewModel.select(profile: voice)
                    } else if let firstVoiceCapable = viewModel.profiles.first(where: {
                        $0.id == "google-gemini" || $0.id == "openrouter" || $0.id == "openai-api"
                    }) {
                        viewModel.select(profile: firstVoiceCapable)
                    }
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
                        HStack(spacing: 12) {
                            Toggle("System 1 (Fast Reflex)", isOn: $viewModel.draft.isDefaultSystem1)
                            Toggle("System 2 (Deep Planner)", isOn: $viewModel.draft.isDefaultSystem2)
                            Toggle("Voice / TTS", isOn: $viewModel.draft.isDefaultVoice)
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

                        labeledRow("System 2 / Primary") {
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 8) {
                                    TextField("model-id", text: $viewModel.draft.defaultModel)
                                        .textFieldStyle(.roundedBorder)
                                        .font(.system(size: 12, design: .monospaced))

                                    modelCatalogMenu(
                                        selected: $viewModel.draft.defaultModel,
                                        catalog: effectiveCatalog,
                                        roleFilter: .system2
                                    )
                                }
                                modelCapabilityFooter(for: viewModel.draft.defaultModel, in: effectiveCatalog)
                            }
                        }

                        if showSeparateSystem1Row {
                            labeledRow("System 1 Model") {
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack(spacing: 8) {
                                        TextField(
                                            "Same as primary (\(viewModel.draft.defaultModel))",
                                            text: Binding(
                                                get: { viewModel.draft.system1Model ?? "" },
                                                set: { viewModel.draft.system1Model = $0.isEmpty ? nil : $0 }
                                            )
                                        )
                                        .textFieldStyle(.roundedBorder)
                                        .font(.system(size: 12, design: .monospaced))

                                        modelCatalogMenu(
                                            selected: Binding(
                                                get: { viewModel.draft.system1Model ?? "" },
                                                set: { viewModel.draft.system1Model = $0.isEmpty ? nil : $0 }
                                            ),
                                            catalog: effectiveCatalog,
                                            roleFilter: .system1
                                        )
                                    }
                                    let activeS1 = (viewModel.draft.system1Model?.isEmpty == false)
                                        ? viewModel.draft.system1Model!
                                        : viewModel.draft.defaultModel
                                    modelCapabilityFooter(for: activeS1, in: effectiveCatalog)
                                }
                            }
                        }

                        if showVoiceModelRow {
                            labeledRow("Voice / TTS Model") {
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack(spacing: 8) {
                                        TextField(
                                            "Optional voice model (e.g. gemini-2.5-flash-preview-tts)",
                                            text: Binding(
                                                get: { viewModel.draft.voiceModel ?? "" },
                                                set: { viewModel.draft.voiceModel = $0.isEmpty ? nil : $0 }
                                            )
                                        )
                                        .textFieldStyle(.roundedBorder)
                                        .font(.system(size: 12, design: .monospaced))

                                        modelCatalogMenu(
                                            selected: Binding(
                                                get: { viewModel.draft.voiceModel ?? "" },
                                                set: { viewModel.draft.voiceModel = $0.isEmpty ? nil : $0 }
                                            ),
                                            catalog: effectiveCatalog,
                                            roleFilter: .voice
                                        )
                                    }
                                    let activeVoice = viewModel.draft.effectiveModel(for: .voice)
                                    modelCapabilityFooter(for: activeVoice, in: effectiveCatalog)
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

    private var effectiveCatalog: [DiscoveredModelInfo] {
        if !viewModel.draft.availableModelCatalog.isEmpty {
            return viewModel.draft.availableModelCatalog
        }
        return viewModel.draft.availableModels.enumerated().map { idx, slug in
            let caps = ProviderManager.inferModelCapabilities(slug: slug, displayName: slug)
            return DiscoveredModelInfo(
                id: slug,
                displayName: slug,
                family: caps.family,
                roleHint: caps.roleHint,
                priority: idx + 1,
                capabilities: caps.capabilities
            )
        }
    }

    private var showSeparateSystem1Row: Bool {
        if viewModel.draft.isDefaultSystem1 { return true }
        if let s1 = viewModel.draft.system1Model, !s1.isEmpty { return true }
        if effectiveCatalog.count > 1 { return true }
        return Set(effectiveCatalog.map(\.family)).count > 1
    }

    private var showVoiceModelRow: Bool {
        if viewModel.draft.isDefaultVoice { return true }
        if let v = viewModel.draft.voiceModel, !v.isEmpty { return true }
        if effectiveCatalog.contains(where: \.supportsVoice) { return true }
        let id = viewModel.draft.id
        return id == "google-gemini" || id == "openrouter" || id == "openai-api"
    }

    private static let familyPriority = ["Astra", "Terra", "Sol", "Luna", "Gemini Live", "Gemini", "GPT", "Claude", "Qwen", "DeepSeek", "Llama", "Voice / TTS"]

    private static func orderedFamilies(for catalog: [DiscoveredModelInfo]) -> [String] {
        let present = Set(catalog.map(\.family))
        var ordered = familyPriority.filter { present.contains($0) }
        let remaining = present
            .filter { $0 != "Other" && !ordered.contains($0) }
            .sorted()
        ordered.append(contentsOf: remaining)
        if present.contains("Other") {
            ordered.append("Other")
        }
        return ordered
    }

    private static func familySectionTitle(_ family: String) -> String {
        switch family {
        case "Astra": return "Astra — Deep Planner"
        case "Terra": return "Terra — Vision & Computer Use"
        case "Sol": return "Sol — Fast Balanced & Coding"
        case "Luna": return "Luna — Fast Reflex"
        case "Gemini Live": return "Gemini Live — Full-Duplex Audio-Visual"
        case "Gemini": return "Gemini — Multimodal Reasoning & Flash"
        case "GPT": return "GPT — OpenAI Reasoning & Vision"
        case "Claude": return "Claude — Anthropic Models"
        case "Voice / TTS": return "Voice / TTS — Neural Speech"
        case "Other": return "Other Models"
        default: return family
        }
    }

    private func modelMatchesRole(_ model: DiscoveredModelInfo, role: ProviderRole) -> Bool {
        switch role {
        case .system1: return model.supportsSystem1
        case .system2, .both: return model.supportsSystem2
        case .voice: return model.supportsVoice
        }
    }

    private func modelMenuItemLabel(_ item: DiscoveredModelInfo) -> String {
        let base = item.displayName.lowercased() == item.id.lowercased()
            ? item.id
            : "\(item.displayName) (\(item.id))"
        let tags = item.capabilities.map(\.displayName).joined(separator: ", ")
        return tags.isEmpty ? base : "\(base) [\(tags)]"
    }

    @ViewBuilder
    private func modelCatalogMenu(
        selected: Binding<String>,
        catalog: [DiscoveredModelInfo],
        roleFilter: ProviderRole
    ) -> some View {
        let prioritized = catalog.filter { modelMatchesRole($0, role: roleFilter) }
        let fallback = catalog.filter { !modelMatchesRole($0, role: roleFilter) }
        let sortedMatches = prioritized.sorted { lhs, rhs in
            if lhs.supportsVision != rhs.supportsVision {
                return lhs.supportsVision && !rhs.supportsVision
            }
            return (lhs.priority ?? 999) < (rhs.priority ?? 999)
        }
        let labelCount = prioritized.isEmpty ? catalog.count : prioritized.count
        let menuTitle = prioritized.isEmpty
            ? "Discovered (\(catalog.count))"
            : "\(roleFilter == .system1 ? "S1" : (roleFilter == .voice ? "Voice" : "S2")) (\(labelCount)/\(catalog.count))"

        if !catalog.isEmpty {
            Menu(menuTitle) {
                let hasDistinctFamilies = Set(catalog.map(\.family)).contains(where: { $0 != "Other" })
                if hasDistinctFamilies {
                    ForEach(Self.orderedFamilies(for: catalog), id: \.self) { fam in
                        let items = (prioritized.isEmpty ? catalog : sortedMatches).filter { $0.family == fam }
                        if !items.isEmpty {
                            Section(Self.familySectionTitle(fam)) {
                                ForEach(items.prefix(25)) { item in
                                    Button(modelMenuItemLabel(item)) {
                                        selected.wrappedValue = item.id
                                    }
                                }
                            }
                        }
                    }
                    if !prioritized.isEmpty && !fallback.isEmpty {
                        Menu("Other Models (\(fallback.count))") {
                            ForEach(fallback.prefix(25)) { item in
                                Button(modelMenuItemLabel(item)) {
                                    selected.wrappedValue = item.id
                                }
                            }
                        }
                    }
                } else {
                    if !sortedMatches.isEmpty {
                        Section("Detected for \(roleFilter.displayName)") {
                            ForEach(sortedMatches.prefix(30)) { item in
                                Button(modelMenuItemLabel(item)) {
                                    selected.wrappedValue = item.id
                                }
                            }
                        }
                    }
                    if catalog.count > 30 {
                        let vendors = groupedCatalogByVendor(catalog)
                        Section("Browse by Provider") {
                            ForEach(vendors, id: \.0) { vendor, items in
                                Menu("\(vendor) (\(items.count))") {
                                    ForEach(items.prefix(30)) { item in
                                        Button(modelMenuItemLabel(item)) {
                                            selected.wrappedValue = item.id
                                        }
                                    }
                                }
                            }
                        }
                    } else if !fallback.isEmpty {
                        Section("All Discovered") {
                            ForEach(fallback.prefix(25)) { item in
                                Button(modelMenuItemLabel(item)) {
                                    selected.wrappedValue = item.id
                                }
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: 165)
        }
    }

    private func groupedCatalogByVendor(_ catalog: [DiscoveredModelInfo]) -> [(String, [DiscoveredModelInfo])] {
        var buckets: [String: [DiscoveredModelInfo]] = [:]
        for item in catalog {
            let vendor: String
            if let slash = item.id.firstIndex(of: "/") {
                vendor = String(item.id[..<slash])
            } else {
                vendor = "other"
            }
            buckets[vendor, default: []].append(item)
        }
        return buckets.sorted { $0.key < $1.key }
    }

    @ViewBuilder
    private func modelCapabilityFooter(for modelId: String, in catalog: [DiscoveredModelInfo]) -> some View {
        let trimmed = modelId.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            let resolvedCaps: [ModelCapabilityTag] = {
                if let match = catalog.first(where: { $0.id == trimmed }), !match.capabilities.isEmpty {
                    return match.capabilities
                }
                return ProviderManager.inferModelCapabilities(slug: trimmed, displayName: trimmed).capabilities
            }()
            HStack(spacing: 6) {
                ForEach(resolvedCaps, id: \.self) { cap in
                    Text(cap.displayName)
                        .font(.system(size: 9, weight: .semibold))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(capabilityColor(cap).opacity(0.16), in: Capsule())
                        .foregroundStyle(capabilityColor(cap))
                }
                if let hint = modelHintText(for: trimmed, in: catalog) {
                    Text(hint)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
    }

    private func capabilityColor(_ tag: ModelCapabilityTag) -> Color {
        switch tag {
        case .system1: return .cyan
        case .system2: return .purple
        case .vision: return .blue
        case .voice: return .orange
        }
    }

    private func modelHintText(for modelId: String, in catalog: [DiscoveredModelInfo]) -> String? {
        let trimmed = modelId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let match = catalog.first(where: { $0.id == trimmed }) {
            let role = match.roleHint ?? match.family
            if let desc = match.description, !desc.isEmpty {
                return "\(match.family) · \(role) — \(desc)"
            }
            return match.family == "Other" ? match.roleHint : "\(match.family) · \(role)"
        }
        let meta = ProviderManager.classifyModelFamily(slug: trimmed)
        guard meta.family != "Other" else { return nil }
        return "\(meta.family) · \(meta.roleHint)"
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
