import Foundation
import os
import WingsuitCore

public struct OutboundMCPServerConfig: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var transport: MCPTransportOption
    public var command: String?
    public var args: [String]
    public var url: String?
    public var enabled: Bool
    public var discoveredTools: [String]

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case transport
        case command
        case args
        case url
        case enabled
        case discoveredTools = "discovered_tools"
    }

    public init(
        id: String,
        name: String,
        transport: MCPTransportOption = .stdio,
        command: String? = nil,
        args: [String] = [],
        url: String? = nil,
        enabled: Bool = true,
        discoveredTools: [String] = []
    ) {
        self.id = id
        self.name = name
        self.transport = transport
        self.command = command
        self.args = args
        self.url = url
        self.enabled = enabled
        self.discoveredTools = discoveredTools
    }
}

/// Outbound MCP Client managing `~/.config/wingsuit/mcp.json`, importing external servers from
/// Claude Desktop / OpenCode, discovering remote/stdio MCP tools, and registering them into `ExternalToolRegistry`.
public final class MCPClientManager: @unchecked Sendable {
    public let configURL: URL
    private let toolRegistry: ExternalToolRegistry
    private let urlSession: URLSession
    private let lock = OSAllocatedUnfairLock<[OutboundMCPServerConfig]>(initialState: [])

    public init(
        configURL: URL = WingsuitConfig.mcpConfigFileURL,
        toolRegistry: ExternalToolRegistry,
        urlSession: URLSession = .shared
    ) {
        self.configURL = configURL
        self.toolRegistry = toolRegistry
        self.urlSession = urlSession
        load()
    }

    public func load() {
        if let data = try? Data(contentsOf: configURL),
           let decoded = try? JSONDecoder().decode([OutboundMCPServerConfig].self, from: data) {
            lock.withLock { $0 = decoded }
            registerToolsFromCache(decoded)
        }
    }

    public func allServers() -> [OutboundMCPServerConfig] {
        lock.withLock { $0 }
    }

    public func upsertServer(_ server: OutboundMCPServerConfig) throws {
        lock.withLock { list in
            if let idx = list.firstIndex(where: { $0.id == server.id }) {
                list[idx] = server
            } else {
                list.append(server)
            }
        }
        try persist()
    }

    public func removeServer(id: String) throws {
        lock.withLock { list in
            list.removeAll { $0.id == id }
        }
        try persist()
    }

    /// Imports MCP servers configured in Claude Desktop or OpenCode (skipping `wingsuit` itself).
    @discardableResult
    public func importFromLocalAgents(homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) throws -> Int {
        var imported = 0
        let claudeURL = homeDirectory.appendingPathComponent("Library/Application Support/Claude/claude_desktop_config.json")
        if let data = try? Data(contentsOf: claudeURL),
           let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let servers = root["mcpServers"] as? [String: [String: Any]] {
            for (name, cfg) in servers where name != "wingsuit" {
                let cmd = cfg["command"] as? String
                let args = cfg["args"] as? [String] ?? []
                let url = cfg["url"] as? String
                let entry = OutboundMCPServerConfig(
                    id: "claude-\(name)",
                    name: name,
                    transport: url != nil ? .http : .stdio,
                    command: cmd,
                    args: args,
                    url: url,
                    enabled: true
                )
                try upsertServer(entry)
                imported += 1
            }
        }

        let openCodeURL = homeDirectory.appendingPathComponent(".config/opencode/opencode.json")
        if let data = try? Data(contentsOf: openCodeURL),
           let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let mcp = root["mcp"] as? [String: Any] {
            let servers = (mcp["servers"] as? [String: [String: Any]]) ?? (mcp as? [String: [String: Any]]) ?? [:]
            for (name, cfg) in servers where name != "wingsuit" {
                let url = cfg["url"] as? String
                let cmdArray = cfg["command"] as? [String] ?? []
                let cmd = cmdArray.first
                let args = cmdArray.count > 1 ? Array(cmdArray.dropFirst()) : []
                let entry = OutboundMCPServerConfig(
                    id: "opencode-\(name)",
                    name: name,
                    transport: url != nil ? .http : .stdio,
                    command: cmd,
                    args: args,
                    url: url,
                    enabled: true
                )
                try upsertServer(entry)
                imported += 1
            }
        }
        return imported
    }

    /// Probes an HTTP MCP server (`tools/list`) and registers discovered tools into `ExternalToolRegistry`.
    public func refreshTools(serverId: String) async throws -> [String] {
        guard var server = allServers().first(where: { $0.id == serverId }) else { return [] }
        guard server.transport == .http, let urlStr = server.url, let url = URL(string: urlStr) else {
            return server.discoveredTools
        }

        let payload: [String: Any] = ["jsonrpc": "2.0", "id": 1, "method": "tools/list"]
        let body = try JSONSerialization.data(withJSONObject: payload)
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 5.0
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = body

        let (data, resp) = try await urlSession.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let result = json["result"] as? [String: Any],
              let tools = result["tools"] as? [[String: Any]] else {
            return []
        }

        let names = tools.compactMap { $0["name"] as? String }
        server.discoveredTools = names
        try upsertServer(server)

        for tool in tools {
            guard let name = tool["name"] as? String else { continue }
            let desc = tool["description"] as? String ?? ""
            toolRegistry.register(RegisteredTool(
                name: "mcp.\(server.name).\(name)",
                description: desc,
                endpoint: urlStr,
                method: "POST"
            ))
        }
        return names
    }

    private func registerToolsFromCache(_ servers: [OutboundMCPServerConfig]) {
        for server in servers where server.enabled {
            guard let url = server.url else { continue }
            for toolName in server.discoveredTools {
                toolRegistry.register(RegisteredTool(
                    name: "mcp.\(server.name).\(toolName)",
                    description: "Outbound MCP tool from \(server.name)",
                    endpoint: url,
                    method: "POST"
                ))
            }
        }
    }

    private func persist() throws {
        let dir = configURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(allServers())
        try data.write(to: configURL, options: .atomic)
    }
}
