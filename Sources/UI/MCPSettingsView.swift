import AppKit
import SwiftUI
import WingsuitCore
import WingsuitRouting

@MainActor
public final class MCPSettingsViewModel: ObservableObject {
    public enum SubPane: String, CaseIterable, Identifiable {
        case inbound = "Inbound MCP & Agents"
        case outbound = "Outbound MCP Client"
        public var id: String { rawValue }
    }

    @Published public var subPane: SubPane = .inbound
    @Published public var agents: [MCPAgentDescriptor] = []
    @Published public var selectedTransports: [String: MCPTransportOption] = [:]
    @Published public var outboundServers: [OutboundMCPServerConfig] = []
    @Published public var isLoading: Bool = false
    @Published public var bannerMessage: String?
    @Published public var bannerIsError: Bool = false
    @Published public var showCatalog: Bool = false
    @Published public var showUndetected: Bool = false

    // New Outbound MCP Server sheet/inline fields
    @Published public var newServerName: String = ""
    @Published public var newServerTransport: MCPTransportOption = .stdio
    @Published public var newServerCommand: String = "npx"
    @Published public var newServerArgsCSV: String = "-y, @modelcontextprotocol/server-filesystem, ~"
    @Published public var newServerURL: String = "http://127.0.0.1:3000/mcp"

    public let installer: MCPAgentInstaller
    public let mcpClientManager: MCPClientManager?

    public init(installer: MCPAgentInstaller, mcpClientManager: MCPClientManager? = nil) {
        self.installer = installer
        self.mcpClientManager = mcpClientManager
    }

    public func refresh() {
        isLoading = true
        let clientMgr = mcpClientManager
        let inst = installer
        Task { @MainActor [weak self] in
            let inspected = await Task.detached(priority: .utility) {
                inst.inspectAgents()
            }.value
            let outbound = clientMgr?.allServers() ?? []

            guard let self else { return }
            self.agents = inspected
            self.outboundServers = outbound
            for agent in inspected where self.selectedTransports[agent.id] == nil {
                self.selectedTransports[agent.id] = agent.installedTransport ?? .stdio
            }
            self.isLoading = false
        }
    }

    public func install(agentId: String) {
        let transport = selectedTransports[agentId] ?? .stdio
        let inst = installer
        Task { @MainActor [weak self] in
            do {
                let updated = try await Task.detached(priority: .userInitiated) {
                    try inst.install(agentId: agentId, transport: transport)
                }.value
                self?.bannerIsError = false
                self?.bannerMessage = "Installed Wingsuit MCP in \(updated.name) (\(updated.configURL.path))."
                self?.refresh()
            } catch {
                self?.bannerIsError = true
                self?.bannerMessage = error.localizedDescription
            }
        }
    }

    public func uninstall(agentId: String) {
        let inst = installer
        Task { @MainActor [weak self] in
            do {
                let updated = try await Task.detached(priority: .userInitiated) {
                    try inst.uninstall(agentId: agentId)
                }.value
                self?.bannerIsError = false
                self?.bannerMessage = "Removed Wingsuit MCP from \(updated.name)."
                self?.refresh()
            } catch {
                self?.bannerIsError = true
                self?.bannerMessage = error.localizedDescription
            }
        }
    }

    public func installAllDetected() {
        let inst = installer
        Task { @MainActor [weak self] in
            do {
                _ = try await Task.detached(priority: .userInitiated) {
                    try inst.installAllDetected(transport: .stdio)
                }.value
                self?.bannerIsError = false
                self?.bannerMessage = "Installed Wingsuit MCP for all locally detected agents."
                self?.refresh()
            } catch {
                self?.bannerIsError = true
                self?.bannerMessage = error.localizedDescription
            }
        }
    }

    public func importFromLocalAgents() {
        guard let mgr = mcpClientManager else { return }
        Task { @MainActor [weak self] in
            do {
                let count = try await Task.detached(priority: .userInitiated) {
                    try mgr.importFromLocalAgents()
                }.value
                self?.outboundServers = mgr.allServers()
                self?.bannerIsError = false
                self?.bannerMessage = count > 0
                    ? "Imported \(count) external MCP server(s) from Claude Desktop / OpenCode."
                    : "No new external MCP servers found in Claude Desktop or OpenCode configs."
            } catch {
                self?.bannerIsError = true
                self?.bannerMessage = "Import failed: \(error.localizedDescription)"
            }
        }
    }

    public func addOutboundServer() {
        guard let mgr = mcpClientManager else { return }
        let name = newServerName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        let id = name.lowercased().replacingOccurrences(of: " ", with: "-")
        let args = newServerArgsCSV.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        let server = OutboundMCPServerConfig(
            id: id,
            name: name,
            transport: newServerTransport,
            command: newServerTransport == .stdio ? newServerCommand : nil,
            args: newServerTransport == .stdio ? args : [],
            url: newServerTransport == .http ? newServerURL : nil,
            enabled: true
        )
        do {
            try mgr.upsertServer(server)
            outboundServers = mgr.allServers()
            newServerName = ""
            bannerIsError = false
            bannerMessage = "Added outbound MCP server '\(server.name)'."
        } catch {
            bannerIsError = true
            bannerMessage = error.localizedDescription
        }
    }

    public func refreshOutboundTools(serverId: String) {
        guard let mgr = mcpClientManager else { return }
        Task { @MainActor [weak self] in
            do {
                let tools = try await mgr.refreshTools(serverId: serverId)
                self?.outboundServers = mgr.allServers()
                self?.bannerIsError = false
                self?.bannerMessage = "Discovered \(tools.count) tool(s) from '\(serverId)'."
            } catch {
                self?.bannerIsError = true
                self?.bannerMessage = "Probe failed for '\(serverId)': \(error.localizedDescription)"
            }
        }
    }

    public func removeOutboundServer(id: String) {
        guard let mgr = mcpClientManager else { return }
        do {
            try mgr.removeServer(id: id)
            outboundServers = mgr.allServers()
            bannerIsError = false
            bannerMessage = "Removed outbound MCP server '\(id)'."
        } catch {
            bannerIsError = true
            bannerMessage = error.localizedDescription
        }
    }

    public func copyToClipboard(_ text: String, label: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        bannerIsError = false
        bannerMessage = "Copied \(label) to clipboard."
    }

    public func revealConfig(url: URL) {
        if FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            NSWorkspace.shared.open(url.deletingLastPathComponent())
        }
    }
}

public struct MCPSettingsView: View {
    @ObservedObject public var viewModel: MCPSettingsViewModel

    public init(viewModel: MCPSettingsViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Picker("MCP Direction", selection: $viewModel.subPane) {
                        ForEach(MCPSettingsViewModel.SubPane.allCases) { pane in
                            Text(pane.rawValue).tag(pane)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(maxWidth: 420)

                    Spacer()

                    if viewModel.isLoading {
                        ProgressView().controlSize(.small)
                    }
                }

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
                    .padding(10)
                    .background((viewModel.bannerIsError ? Color.red : Color.green).opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                }

                if viewModel.subPane == .inbound {
                    inboundView
                } else {
                    outboundView
                }
            }
            .padding(18)
        }
        .onAppear {
            if viewModel.agents.isEmpty && !viewModel.isLoading {
                viewModel.refresh()
            }
        }
    }

    @ViewBuilder
    private var inboundView: some View {
        GroupBox("Wingsuit Inbound MCP Server Endpoints") {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Streamable HTTP Endpoint")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Text(viewModel.installer.httpEndpointURL)
                            .font(.system(size: 12, design: .monospaced))
                            .textSelection(.enabled)
                    }
                    Spacer()
                    Button("Copy URL") {
                        viewModel.copyToClipboard(viewModel.installer.httpEndpointURL, label: "HTTP MCP URL")
                    }
                }

                Divider()

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Stdio Bridge Command")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Text("\(viewModel.installer.executablePath) --mcp")
                            .font(.system(size: 12, design: .monospaced))
                            .textSelection(.enabled)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer()
                    Button("Copy Command") {
                        viewModel.copyToClipboard("\(viewModel.installer.executablePath) --mcp", label: "stdio command")
                    }
                    Button("Copy JSON Snippet") {
                        viewModel.copyToClipboard(viewModel.installer.snippetJSON(), label: "MCP JSON snippet")
                    }
                }

                DisclosureGroup("Exposed MCP Tools (\(MCPServer.catalogTools.count)) & Resources (\(MCPServer.catalogResources.count))", isExpanded: $viewModel.showCatalog) {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(MCPServer.catalogTools) { tool in
                            HStack(alignment: .top, spacing: 8) {
                                Text(tool.name)
                                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(.cyan)
                                    .frame(width: 175, alignment: .leading)
                                Text(tool.description)
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Divider()
                        ForEach(MCPServer.catalogResources) { res in
                            HStack(alignment: .top, spacing: 8) {
                                Text(res.uri)
                                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(.purple)
                                    .frame(width: 175, alignment: .leading)
                                Text(res.description)
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .padding(.top, 6)
                }
                .font(.system(size: 12, weight: .medium))
            }
            .padding(8)
        }

        let detected = viewModel.agents.filter(\.isDetected)
        let undetected = viewModel.agents.filter { !$0.isDetected }

        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("Locally Detected Agents (\(detected.count))")
                    .font(.headline)
                Text("Existing agent configs are updated non-destructively with a `.wingsuit.bak` backup.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                viewModel.refresh()
            } label: {
                Label("Refresh", systemImage: "arrow.clockwise")
            }
            Button {
                viewModel.installAllDetected()
            } label: {
                Label("Install All Detected", systemImage: "square.and.arrow.down.on.square")
            }
            .buttonStyle(.borderedProminent)
            .disabled(detected.isEmpty)
        }

        VStack(spacing: 10) {
            ForEach(detected) { agent in
                agentCard(agent)
            }
        }

        if !undetected.isEmpty {
            DisclosureGroup("Other Supported Agents (\(undetected.count) not detected on this Mac)", isExpanded: $viewModel.showUndetected) {
                VStack(spacing: 10) {
                    ForEach(undetected) { agent in
                        agentCard(agent)
                    }
                }
                .padding(.top, 8)
            }
            .font(.system(size: 12, weight: .semibold))
        }
    }

    @ViewBuilder
    private var outboundView: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Outbound MCP Servers (\(viewModel.outboundServers.count))")
                        .font(.headline)
                    Text("Tools discovered from external MCP servers are indexed into Always-On Auto Router and Routines (`~/.config/wingsuit/mcp.json`).")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Import from Claude / OpenCode") {
                    viewModel.importFromLocalAgents()
                }
                .buttonStyle(.borderedProminent)
            }

            if viewModel.outboundServers.isEmpty {
                ContentUnavailableView(
                    "No Outbound MCP Servers",
                    systemImage: "cable.connector",
                    description: Text("Import MCP servers from Claude Desktop or OpenCode, or add a server below.")
                )
                .frame(height: 160)
            } else {
                ForEach(viewModel.outboundServers) { server in
                    HStack(alignment: .center, spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 8) {
                                Text(server.name).font(.system(size: 13, weight: .semibold))
                                Text(server.transport.rawValue.uppercased())
                                    .font(.system(size: 9, weight: .bold))
                                    .foregroundStyle(.cyan)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color.cyan.opacity(0.16), in: Capsule())
                            }
                            if let cmd = server.command {
                                Text("\(cmd) \(server.args.joined(separator: " "))")
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            } else if let url = server.url {
                                Text(url)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }
                            if !server.discoveredTools.isEmpty {
                                Text("Tools: \(server.discoveredTools.joined(separator: ", "))")
                                    .font(.system(size: 10))
                                    .foregroundStyle(.green)
                            }
                        }
                        Spacer()
                        Button("Discover Tools") {
                            viewModel.refreshOutboundTools(serverId: server.id)
                        }
                        Button("Remove", role: .destructive) {
                            viewModel.removeOutboundServer(id: server.id)
                        }
                    }
                    .padding(10)
                    .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
                }
            }

            GroupBox("Add Outbound MCP Server") {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        TextField("Name (e.g. Linear or Filesystem)", text: $viewModel.newServerName)
                            .textFieldStyle(.roundedBorder)
                        Picker("Transport", selection: $viewModel.newServerTransport) {
                            Text("Stdio").tag(MCPTransportOption.stdio)
                            Text("HTTP").tag(MCPTransportOption.http)
                        }
                        .frame(width: 140)
                    }
                    if viewModel.newServerTransport == .stdio {
                        HStack(spacing: 8) {
                            TextField("Command (e.g. npx)", text: $viewModel.newServerCommand)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 140)
                            TextField("Arguments (comma separated)", text: $viewModel.newServerArgsCSV)
                                .textFieldStyle(.roundedBorder)
                        }
                    } else {
                        TextField("Streamable HTTP URL", text: $viewModel.newServerURL)
                            .textFieldStyle(.roundedBorder)
                    }
                    HStack {
                        Spacer()
                        Button("Add Server") {
                            viewModel.addOutboundServer()
                        }
                        .disabled(viewModel.newServerName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
                .padding(8)
            }
        }
    }

    @ViewBuilder
    private func agentCard(_ agent: MCPAgentDescriptor) -> some View {
        let transportBinding = Binding<MCPTransportOption>(
            get: { viewModel.selectedTransports[agent.id] ?? .stdio },
            set: { viewModel.selectedTransports[agent.id] = $0 }
        )

        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(agent.name)
                        .font(.system(size: 13, weight: .semibold))
                    statusPill(agent.status)
                    if agent.isDetected {
                        Text(agent.detectionReason)
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.secondary.opacity(0.14), in: Capsule())
                    }
                }
                Text(agent.configURL.path)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer()

            if agent.supportsHTTPTransport {
                Picker("", selection: transportBinding) {
                    Text("Stdio").tag(MCPTransportOption.stdio)
                    Text("HTTP").tag(MCPTransportOption.http)
                }
                .labelsHidden()
                .frame(width: 90)
            }

            Button("Reveal") {
                viewModel.revealConfig(url: agent.configURL)
            }

            if agent.status == .installed && (agent.installedTransport == (viewModel.selectedTransports[agent.id] ?? .stdio)) {
                Button("Uninstall", role: .destructive) {
                    viewModel.uninstall(agentId: agent.id)
                }
            } else if agent.status == .notInstalled {
                Button("Install") {
                    viewModel.install(agentId: agent.id)
                }
                .buttonStyle(.borderedProminent)
            } else {
                Button("Update") {
                    viewModel.install(agentId: agent.id)
                }
                .buttonStyle(.borderedProminent)
                Button("Uninstall", role: .destructive) {
                    viewModel.uninstall(agentId: agent.id)
                }
            }
        }
        .padding(12)
        .background(Color(NSColor.controlBackgroundColor).opacity(0.6), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.white.opacity(0.08), lineWidth: 1))
    }

    private func statusPill(_ status: MCPInstallStatus) -> some View {
        let color: Color
        switch status {
        case .installed: color = .green
        case .outdated: color = .orange
        case .notInstalled: color = .gray
        }
        return Text(status.displayName)
            .font(.system(size: 10, weight: .semibold, design: .rounded))
            .foregroundStyle(color)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(color.opacity(0.16), in: Capsule())
    }
}
