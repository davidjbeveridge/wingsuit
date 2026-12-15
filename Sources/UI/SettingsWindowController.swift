import AppKit
import SwiftUI
import WingsuitCore
import WingsuitRouting

public enum SettingsTab: String, CaseIterable, Identifiable, Sendable {
    case providers
    case modes
    case mcp

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .providers: return "Providers & Models"
        case .modes: return "Modes"
        case .mcp: return "MCP & Local Agents"
        }
    }

    public var icon: String {
        switch self {
        case .providers: return "key.horizontal.fill"
        case .modes: return "slider.horizontal.3"
        case .mcp: return "network"
        }
    }
}

@MainActor
private final class SettingsContainerModel: ObservableObject {
    @Published var selectedTab: SettingsTab = .providers
    let providerVM: ProviderSettingsViewModel
    let modeVM: ModeEditorViewModel
    let mcpVM: MCPSettingsViewModel

    init(providerManager: ProviderManager, modeManager: ModeManager, mcpInstaller: MCPAgentInstaller) {
        self.providerVM = ProviderSettingsViewModel(providerManager: providerManager)
        self.modeVM = ModeEditorViewModel(modeManager: modeManager, providerManager: providerManager)
        self.mcpVM = MCPSettingsViewModel(installer: mcpInstaller)
    }
}

private struct SettingsRootView: View {
    @ObservedObject var model: SettingsContainerModel

    var body: some View {
        NavigationSplitView {
            List(SettingsTab.allCases, selection: Binding<SettingsTab?>(
                get: { model.selectedTab },
                set: { if let tab = $0 { model.selectedTab = tab } }
            )) { tab in
                Label(tab.title, systemImage: tab.icon)
                    .tag(tab)
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 185, ideal: 205, max: 230)
        } detail: {
            switch model.selectedTab {
            case .providers:
                ProviderSettingsView(viewModel: model.providerVM)
            case .modes:
                ModeEditorView(viewModel: model.modeVM)
            case .mcp:
                MCPSettingsView(viewModel: model.mcpVM)
            }
        }
        .frame(minWidth: 860, minHeight: 560)
    }
}

/// Native macOS Settings window for configuring model providers/keys/OAuth, editing modes, and installing MCP into local agents.
@MainActor
public final class SettingsWindowController: NSWindowController {
    private let containerModel: SettingsContainerModel

    public init(
        providerManager: ProviderManager,
        modeManager: ModeManager,
        mcpInstaller: MCPAgentInstaller
    ) {
        self.containerModel = SettingsContainerModel(
            providerManager: providerManager,
            modeManager: modeManager,
            mcpInstaller: mcpInstaller
        )

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 980, height: 660),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Wingsuit Settings & Configuration"
        window.minSize = NSSize(width: 860, height: 560)
        window.isReleasedWhenClosed = false
        window.center()
        window.contentView = NSHostingView(rootView: SettingsRootView(model: containerModel))

        super.init(window: window)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public func show(tab: SettingsTab = .providers) {
        containerModel.selectedTab = tab
        containerModel.providerVM.reload()
        containerModel.modeVM.reload()
        containerModel.mcpVM.refresh()

        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}
