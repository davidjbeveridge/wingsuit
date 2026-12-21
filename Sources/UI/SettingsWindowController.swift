import AppKit
import SwiftUI
import WingsuitCore
import WingsuitRouting

public enum SettingsTab: String, CaseIterable, Identifiable, Sendable {
    case providers
    case mode
    case modelRoles
    case routines
    case mcpDiagnostics

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .providers: return "Providers & Models"
        case .mode: return "Mode"
        case .modelRoles: return "Model Roles"
        case .routines: return "Routines & Agents"
        case .mcpDiagnostics: return "MCP & Diagnostics"
        }
    }

    public var icon: String {
        switch self {
        case .providers: return "key.horizontal.fill"
        case .mode: return "cpu"
        case .modelRoles: return "arrow.triangle.branch"
        case .routines: return "point.3.connected.trianglepath.dotted"
        case .mcpDiagnostics: return "network"
        }
    }

    public static func from(rawKey: String) -> SettingsTab {
        switch rawKey.lowercased() {
        case "providers", "models": return .providers
        case "general", "voice", "mode", "modes": return .mode
        case "roles", "modelroles", "model_roles": return .modelRoles
        case "routines", "agents": return .routines
        case "mcp", "diagnostics", "mcpdiagnostics", "logs": return .mcpDiagnostics
        default: return .providers
        }
    }
}

public enum ModeSubTab: String, CaseIterable, Identifiable, Sendable {
    case operatingMode = "Operating Mode & Behavior"
    case overlays = "Custom Overlays (YAML)"
    public var id: String { rawValue }
}

public enum MCPDiagnosticsSubTab: String, CaseIterable, Identifiable, Sendable {
    case mcp = "MCP & Local Agents"
    case diagnostics = "TCC & Unified Logs"
    public var id: String { rawValue }
}

@MainActor
private final class SettingsContainerModel: ObservableObject {
    @Published var selectedTab: SettingsTab = .providers
    @Published var modeSubTab: ModeSubTab = .operatingMode
    @Published var mcpDiagnosticsSubTab: MCPDiagnosticsSubTab = .mcp

    let generalVM: GeneralVoiceViewModel
    let providerVM: ProviderSettingsViewModel
    let modelRolesVM: ModelRolesViewModel
    let routineVM: RoutinesAgentsViewModel
    let modeVM: ModeEditorViewModel
    let mcpVM: MCPSettingsViewModel
    let diagnosticsVM: DiagnosticsViewModel

    init(
        settingsStore: SettingsStore,
        providerManager: ProviderManager,
        routineManager: RoutineManager,
        modeManager: ModeManager,
        mcpInstaller: MCPAgentInstaller,
        mcpClientManager: MCPClientManager?,
        onFeedbackModeChanged: @escaping (FeedbackMode) -> Void,
        onSettingsSaved: @escaping (WingsuitSettings) -> Void,
        onTestVoice: @escaping @Sendable (String) async -> String,
        onTestRoutine: @escaping (RoutineManifest) -> Void,
        onLaunchSetupWizard: @escaping () -> Void,
        onResetConfig: @escaping () -> Void,
        onToggleLiveDuplex: @escaping () -> Void
    ) {
        weak var weakSelf: SettingsContainerModel?
        let navigate: @MainActor (SettingsTab) -> Void = { tab in
            weakSelf?.selectedTab = tab
            weakSelf?.refreshTab(tab)
        }

        self.generalVM = GeneralVoiceViewModel(
            settingsStore: settingsStore,
            providerManager: providerManager,
            onFeedbackModeChanged: onFeedbackModeChanged,
            onSettingsSaved: onSettingsSaved,
            onTestVoice: onTestVoice,
            onLaunchSetupWizard: onLaunchSetupWizard,
            onResetConfig: onResetConfig,
            onOpenModelRoles: { navigate(.modelRoles) }
        )
        self.providerVM = ProviderSettingsViewModel(
            providerManager: providerManager,
            settingsStore: settingsStore,
            onOpenModelRoles: { navigate(.modelRoles) }
        )
        self.modelRolesVM = ModelRolesViewModel(
            settingsStore: settingsStore,
            providerManager: providerManager,
            onSettingsSaved: onSettingsSaved,
            onTestVoice: onTestVoice,
            onOpenProviders: { navigate(.providers) },
            onStartLiveDuplex: onToggleLiveDuplex
        )
        self.routineVM = RoutinesAgentsViewModel(
            routineManager: routineManager,
            providerManager: providerManager,
            modeManager: modeManager,
            onTestRoutine: onTestRoutine
        )
        self.modeVM = ModeEditorViewModel(modeManager: modeManager, providerManager: providerManager)
        self.mcpVM = MCPSettingsViewModel(installer: mcpInstaller, mcpClientManager: mcpClientManager)
        self.diagnosticsVM = DiagnosticsViewModel()
        weakSelf = self
    }

    func refreshTab(_ tab: SettingsTab) {
        switch tab {
        case .providers: providerVM.reload()
        case .mode:
            generalVM.reload()
            modeVM.reload()
        case .modelRoles: modelRolesVM.reload()
        case .routines: routineVM.reload()
        case .mcpDiagnostics:
            mcpVM.refresh()
            diagnosticsVM.refresh()
        }
    }
}

private struct ModeContainerView: View {
    @ObservedObject var model: SettingsContainerModel

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Picker("Mode Settings Section", selection: $model.modeSubTab) {
                    ForEach(ModeSubTab.allCases) { sub in
                        Text(sub.rawValue).tag(sub)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 420)
                Spacer()
            }
            .padding(.horizontal, 18)
            .padding(.top, 14)

            if model.modeSubTab == .operatingMode {
                GeneralVoiceSettingsView(viewModel: model.generalVM)
            } else {
                ModeEditorView(viewModel: model.modeVM)
            }
        }
    }
}

private struct MCPDiagnosticsContainerView: View {
    @ObservedObject var model: SettingsContainerModel

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Picker("MCP or Diagnostics", selection: $model.mcpDiagnosticsSubTab) {
                    ForEach(MCPDiagnosticsSubTab.allCases) { sub in
                        Text(sub.rawValue).tag(sub)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 380)
                Spacer()
            }
            .padding(.horizontal, 18)
            .padding(.top, 14)

            if model.mcpDiagnosticsSubTab == .mcp {
                MCPSettingsView(viewModel: model.mcpVM)
            } else {
                DiagnosticsSettingsView(viewModel: model.diagnosticsVM)
            }
        }
    }
}

private struct SettingsRootView: View {
    @ObservedObject var model: SettingsContainerModel

    var body: some View {
        NavigationSplitView {
            List(SettingsTab.allCases, selection: Binding<SettingsTab?>(
                get: { model.selectedTab },
                set: {
                    if let tab = $0 {
                        model.selectedTab = tab
                        model.refreshTab(tab)
                    }
                }
            )) { tab in
                Label(tab.title, systemImage: tab.icon)
                    .tag(tab)
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 195, ideal: 215, max: 245)
        } detail: {
            switch model.selectedTab {
            case .providers:
                ProviderSettingsView(viewModel: model.providerVM)
            case .mode:
                ModeContainerView(model: model)
            case .modelRoles:
                ModelRolesSettingsView(viewModel: model.modelRolesVM)
            case .routines:
                RoutinesAgentsView(viewModel: model.routineVM)
            case .mcpDiagnostics:
                MCPDiagnosticsContainerView(model: model)
            }
        }
        .preferredColorScheme(.dark)
        .frame(minWidth: 920, minHeight: 600)
    }
}

/// Native 5-tab macOS Settings window (dark Tahoe glass styling, non-blocking async data loads).
@MainActor
public final class SettingsWindowController: NSWindowController {
    private let containerModel: SettingsContainerModel

    public init(
        settingsStore: SettingsStore = SettingsStore(),
        providerManager: ProviderManager,
        routineManager: RoutineManager = RoutineManager(),
        modeManager: ModeManager,
        mcpInstaller: MCPAgentInstaller,
        mcpClientManager: MCPClientManager? = nil,
        onFeedbackModeChanged: @escaping (FeedbackMode) -> Void = { _ in },
        onSettingsSaved: @escaping (WingsuitSettings) -> Void = { _ in },
        onTestVoice: @escaping @Sendable (String) async -> String = { _ in "" },
        onTestRoutine: @escaping (RoutineManifest) -> Void = { _ in },
        onLaunchSetupWizard: @escaping () -> Void = {},
        onResetConfig: @escaping () -> Void = {},
        onToggleLiveDuplex: @escaping () -> Void = {}
    ) {
        self.containerModel = SettingsContainerModel(
            settingsStore: settingsStore,
            providerManager: providerManager,
            routineManager: routineManager,
            modeManager: modeManager,
            mcpInstaller: mcpInstaller,
            mcpClientManager: mcpClientManager,
            onFeedbackModeChanged: onFeedbackModeChanged,
            onSettingsSaved: onSettingsSaved,
            onTestVoice: onTestVoice,
            onTestRoutine: onTestRoutine,
            onLaunchSetupWizard: onLaunchSetupWizard,
            onResetConfig: onResetConfig,
            onToggleLiveDuplex: onToggleLiveDuplex
        )

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1020, height: 680),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Wingsuit Settings"
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = NSColor(srgbRed: 22 / 255, green: 25 / 255, blue: 32 / 255, alpha: 1)
        window.minSize = NSSize(width: 920, height: 600)
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        window.hidesOnDeactivate = false
        window.isReleasedWhenClosed = false
        window.center()
        window.contentView = NSHostingView(rootView: SettingsRootView(model: containerModel))

        super.init(window: window)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public var isWindowOpen: Bool {
        window?.isVisible == true || window?.isMiniaturized == true
    }

    public func show(tab: SettingsTab? = nil, mcpSubTab: MCPDiagnosticsSubTab? = nil) {
        if let tab {
            containerModel.selectedTab = tab
        }
        if let mcpSubTab {
            containerModel.mcpDiagnosticsSubTab = mcpSubTab
        }

        // Open and focus window immediately without blocking @MainActor.
        if window?.isMiniaturized == true {
            window?.deminiaturize(nil)
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        window?.orderFrontRegardless()

        // Lightweight reloads + async background probes.
        containerModel.generalVM.reload()
        containerModel.providerVM.reload()
        containerModel.modelRolesVM.reload()
        containerModel.routineVM.reload()
        containerModel.modeVM.reload()
        if containerModel.selectedTab == .mcpDiagnostics {
            containerModel.mcpVM.refresh()
            containerModel.diagnosticsVM.refresh()
        }
    }
}
