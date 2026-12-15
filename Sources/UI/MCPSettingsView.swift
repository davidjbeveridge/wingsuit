import AppKit
import SwiftUI
import WingsuitCore
import WingsuitRouting

@MainActor
public final class MCPSettingsViewModel: ObservableObject {
    @Published public var agents: [MCPAgentDescriptor] = []
    @Published public var selectedTransports: [String: MCPTransportOption] = [:]
    @Published public var bannerMessage: String?
    @Published public var bannerIsError: Bool = false
    @Published public var showCatalog: Bool = false
    @Published public var showUndetected: Bool = false

    public let installer: MCPAgentInstaller

    public init(installer: MCPAgentInstaller) {
        self.installer = installer
        refresh()
    }

    public func refresh() {
        let inspected = installer.inspectAgents()
        agents = inspected
        for agent in inspected {
            if selectedTransports[agent.id] == nil {
                selectedTransports[agent.id] = agent.installedTransport ?? .stdio
            }
        }
    }

    public func install(agentId: String) {
        let transport = selectedTransports[agentId] ?? .stdio
        do {
            let updated = try installer.install(agentId: agentId, transport: transport)
            bannerIsError = false
            bannerMessage = "Installed Wingsuit MCP in \(updated.name) (\(updated.configURL.path))."
            refresh()
        } catch {
            bannerIsError = true
            bannerMessage = error.localizedDescription
        }
    }

    public func uninstall(agentId: String) {
        do {
            let updated = try installer.uninstall(agentId: agentId)
            bannerIsError = false
            bannerMessage = "Removed Wingsuit MCP from \(updated.name)."
            refresh()
        } catch {
            bannerIsError = true
            bannerMessage = error.localizedDescription
        }
    }

    public func installAllDetected() {
        do {
            _ = try installer.installAllDetected(transport: .stdio)
            bannerIsError = false
            bannerMessage = "Installed Wingsuit MCP for all locally detected agents."
            refresh()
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
            VStack(alignment: .leading, spacing: 16) {
                if let msg = viewModel.bannerMessage {
                    HStack(spacing: 8) {
                        Image(systemName: viewModel.bannerIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                            .foregroundStyle(viewModel.bannerIsError ? .red : .green)
                        Text(msg).font(.system(size: 12))
                        Spacer()
                    }
                    .padding(10)
                    .background((viewModel.bannerIsError ? Color.red : Color.green).opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                }

                // Live MCP Server Banner
                GroupBox("Wingsuit MCP Server Endpoints") {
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

                // Detected Local Agents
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
            .padding(18)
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
