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

    /// Invokes a discovered outbound MCP tool named `mcp.<serverName>.<toolName>` over HTTP or stdio.
    public func invokeTool(fullName: String, arguments: [String: JSONValue]) async -> (ok: Bool, output: String) {
        let stripped = fullName.hasPrefix("mcp.") ? String(fullName.dropFirst(4)) : fullName
        let servers = allServers().filter(\.enabled)

        var matchedServer: OutboundMCPServerConfig?
        var toolName: String?
        // Longest server name match first so server names containing dots resolve cleanly.
        for candidate in servers.sorted(by: { $0.name.count > $1.name.count }) {
            let prefix = "\(candidate.name)."
            if stripped.hasPrefix(prefix) {
                matchedServer = candidate
                toolName = String(stripped.dropFirst(prefix.count))
                break
            }
        }

        guard let server = matchedServer, let tool = toolName, !tool.isEmpty else {
            return (false, "No enabled MCP server matches tool '\(fullName)'.")
        }

        switch server.transport {
        case .http:
            return await invokeHTTPTool(server: server, toolName: tool, arguments: arguments)
        case .stdio:
            return await invokeStdioTool(server: server, toolName: tool, arguments: arguments)
        }
    }

    private func invokeHTTPTool(
        server: OutboundMCPServerConfig,
        toolName: String,
        arguments: [String: JSONValue]
    ) async -> (ok: Bool, output: String) {
        guard let urlStr = server.url, let url = URL(string: urlStr) else {
            return (false, "MCP server '\(server.name)' has no valid HTTP URL.")
        }
        let encodedArgs = (try? JSONEncoder().encode(arguments)).flatMap { try? JSONSerialization.jsonObject(with: $0) } ?? [String: Any]()
        let payload: [String: Any] = [
            "jsonrpc": "2.0",
            "id": Int.random(in: 100...999999),
            "method": "tools/call",
            "params": [
                "name": toolName,
                "arguments": encodedArgs
            ]
        ]
        do {
            let body = try JSONSerialization.data(withJSONObject: payload)
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.timeoutInterval = 10.0
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = body
            let (data, resp) = try await urlSession.data(for: req)
            guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                let status = (resp as? HTTPURLResponse)?.statusCode ?? -1
                return (false, "MCP HTTP \(status) calling '\(server.name).\(toolName)'.")
            }
            return parseJSONRPCToolResponse(data: data, label: "\(server.name).\(toolName)")
        } catch {
            return (false, "MCP HTTP error calling '\(server.name).\(toolName)': \(error.localizedDescription)")
        }
    }

    private func invokeStdioTool(
        server: OutboundMCPServerConfig,
        toolName: String,
        arguments: [String: JSONValue]
    ) async -> (ok: Bool, output: String) {
        guard let command = server.command, !command.isEmpty else {
            return (false, "MCP stdio server '\(server.name)' has no command configured.")
        }
        let args = server.args
        let argsData = (try? JSONEncoder().encode(arguments)) ?? Data("{}".utf8)
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                let process = Process()
                if command.contains("/") {
                    process.executableURL = URL(fileURLWithPath: command)
                    process.arguments = args
                } else {
                    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
                    process.arguments = [command] + args
                }
                let stdinPipe = Pipe()
                let stdoutPipe = Pipe()
                let stderrPipe = Pipe()
                process.standardInput = stdinPipe
                process.standardOutput = stdoutPipe
                process.standardError = stderrPipe

                do {
                    try process.run()
                } catch {
                    continuation.resume(returning: (false, "Failed to launch MCP stdio server '\(server.name)': \(error.localizedDescription)"))
                    return
                }

                let initReq: [String: Any] = [
                    "jsonrpc": "2.0",
                    "id": 1,
                    "method": "initialize",
                    "params": [
                        "protocolVersion": "2024-11-05",
                        "capabilities": [String: Any](),
                        "clientInfo": ["name": "Wingsuit", "version": "3.0"]
                    ]
                ]
                let callId = 2
                let jsonArgs = (try? JSONSerialization.jsonObject(with: argsData)) ?? [String: Any]()
                let callReq: [String: Any] = [
                    "jsonrpc": "2.0",
                    "id": callId,
                    "method": "tools/call",
                    "params": [
                        "name": toolName,
                        "arguments": jsonArgs
                    ]
                ]

                func writeLine(_ obj: [String: Any]) {
                    guard let data = try? JSONSerialization.data(withJSONObject: obj) else { return }
                    var framed = data
                    framed.append(0x0A)
                    try? stdinPipe.fileHandleForWriting.write(contentsOf: framed)
                }

                let timeoutItem = DispatchWorkItem { [weak process] in
                    if let process, process.isRunning {
                        process.terminate()
                    }
                }
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 10.0, execute: timeoutItem)

                writeLine(initReq)
                writeLine(["jsonrpc": "2.0", "method": "notifications/initialized"])
                writeLine(callReq)
                try? stdinPipe.fileHandleForWriting.close()

                let deadline = Date().addingTimeInterval(10.0)
                let outHandle = stdoutPipe.fileHandleForReading
                var buffer = Data()
                var matchedLineData: Data?

                while Date() < deadline {
                    let chunk = outHandle.availableData
                    if !chunk.isEmpty {
                        buffer.append(chunk)
                        while let nl = buffer.firstIndex(of: 0x0A) {
                            let lineData = buffer[..<nl]
                            buffer = Data(buffer[buffer.index(after: nl)...])
                            if let json = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                               let idVal = json["id"] as? Int, idVal == callId {
                                matchedLineData = Data(lineData)
                                break
                            }
                        }
                        if matchedLineData != nil { break }
                    } else if !process.isRunning {
                        break
                    } else {
                        Thread.sleep(forTimeInterval: 0.02)
                    }
                }

                timeoutItem.cancel()
                if process.isRunning {
                    process.terminate()
                }

                if let matchedLineData {
                    continuation.resume(returning: parseJSONRPCToolResponse(data: matchedLineData, label: "\(server.name).\(toolName)"))
                } else {
                    let errStr = String(data: stderrPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let msg = errStr.isEmpty ? "MCP stdio server '\(server.name)' timed out or returned no response for '\(toolName)'." : errStr
                    continuation.resume(returning: (false, msg))
                }
            }
        }
    }

    private func parseJSONRPCToolResponse(data: Data, label: String) -> (ok: Bool, output: String) {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            let raw = String(data: data, encoding: .utf8) ?? ""
            return (false, "Invalid JSON-RPC response from '\(label)': \(raw)")
        }
        if let err = json["error"] as? [String: Any] {
            let msg = err["message"] as? String ?? "Unknown MCP error"
            return (false, "MCP error from '\(label)': \(msg)")
        }
        if let result = json["result"] as? [String: Any] {
            let isError = (result["isError"] as? Bool) ?? false
            if let content = result["content"] as? [[String: Any]] {
                let textParts = content.compactMap { $0["text"] as? String }
                if !textParts.isEmpty {
                    return (!isError, textParts.joined(separator: "\n"))
                }
            }
            if let encoded = try? JSONSerialization.data(withJSONObject: result),
               let str = String(data: encoded, encoding: .utf8) {
                return (!isError, str)
            }
        }
        return (true, "MCP tool '\(label)' executed.")
    }

    private func registerToolsFromCache(_ servers: [OutboundMCPServerConfig]) {
        for server in servers where server.enabled {
            let endpoint = server.url ?? server.command ?? ""
            for toolName in server.discoveredTools {
                toolRegistry.register(RegisteredTool(
                    name: "mcp.\(server.name).\(toolName)",
                    description: "Outbound MCP tool from \(server.name)",
                    endpoint: endpoint,
                    method: server.transport == .http ? "POST" : "STDIO"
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
