import Foundation
import WingsuitCore

public enum MCPTransportOption: String, Codable, Sendable, CaseIterable, Identifiable {
    case stdio
    case http

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .stdio: return "Stdio (--mcp)"
        case .http: return "Streamable HTTP"
        }
    }
}

public enum MCPAgentConfigFormat: String, Codable, Sendable {
    case jsonMcpServers
    case jsonClaudeCode
    case jsonOpenCode
    case tomlCodex
    case yamlHermes
}

public enum MCPInstallStatus: String, Sendable, Equatable {
    case notInstalled
    case installed
    case outdated

    public var displayName: String {
        switch self {
        case .notInstalled: return "Not Installed"
        case .installed: return "Installed"
        case .outdated: return "Needs Update"
        }
    }
}

public struct MCPAgentDescriptor: Sendable, Identifiable, Equatable {
    public let id: String
    public let name: String
    public let configURL: URL
    public let format: MCPAgentConfigFormat
    public let supportsHTTPTransport: Bool
    public let isDetected: Bool
    public let detectionReason: String
    public let status: MCPInstallStatus
    public let installedTransport: MCPTransportOption?

    public init(
        id: String,
        name: String,
        configURL: URL,
        format: MCPAgentConfigFormat,
        supportsHTTPTransport: Bool,
        isDetected: Bool,
        detectionReason: String,
        status: MCPInstallStatus,
        installedTransport: MCPTransportOption?
    ) {
        self.id = id
        self.name = name
        self.configURL = configURL
        self.format = format
        self.supportsHTTPTransport = supportsHTTPTransport
        self.isDetected = isDetected
        self.detectionReason = detectionReason
        self.status = status
        self.installedTransport = installedTransport
    }
}

public enum MCPInstallerError: Error, LocalizedError, Sendable {
    case unknownAgent(String)
    case invalidExistingConfig(String)

    public var errorDescription: String? {
        switch self {
        case .unknownAgent(let id): return "Unknown agent id '\(id)'."
        case .invalidExistingConfig(let msg): return "Could not parse existing config file: \(msg)"
        }
    }
}

/// Detects locally installed AI agents (Claude Desktop, Claude Code, Codex, OpenCode, Gemini CLI, Hermes, Cursor, Windsurf, Antigravity)
/// and installs/uninstalls Wingsuit's MCP server entry without disturbing existing agent settings or comments.
public final class MCPAgentInstaller: @unchecked Sendable {
    public let homeDirectory: URL
    public let applicationsDirectory: URL
    public let executablePath: String
    public let httpEndpointURL: String
    private let binaryExistsCheck: @Sendable (String) -> Bool

    public init(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        applicationsDirectory: URL = URL(fileURLWithPath: "/Applications", isDirectory: true),
        executablePath: String? = nil,
        httpEndpointURL: String = "http://\(WingsuitConfig.extensionServerHost):\(WingsuitConfig.extensionServerPort)/mcp",
        binaryExistsCheck: (@Sendable (String) -> Bool)? = nil
    ) {
        self.homeDirectory = homeDirectory
        self.applicationsDirectory = applicationsDirectory
        self.executablePath = executablePath ?? Self.defaultExecutablePath()
        self.httpEndpointURL = httpEndpointURL
        self.binaryExistsCheck = binaryExistsCheck ?? Self.defaultBinaryExists
    }

    public static func defaultExecutablePath() -> String {
        let installedAppBinary = "/Applications/Wingsuit.app/Contents/MacOS/WingsuitApp"
        if FileManager.default.isExecutableFile(atPath: installedAppBinary) {
            return installedAppBinary
        }
        if let bundleExec = Bundle.main.executablePath, FileManager.default.isExecutableFile(atPath: bundleExec) {
            return bundleExec
        }
        return installedAppBinary
    }

    private struct AgentSpec {
        let id: String
        let name: String
        let relativeConfigPath: String
        let format: MCPAgentConfigFormat
        let supportsHTTP: Bool
        let appBundleNames: [String]
        let cliBinaryNames: [String]
        let markerRelativePaths: [String]
    }

    private var specs: [AgentSpec] {
        [
            AgentSpec(
                id: "claude-desktop",
                name: "Claude Desktop",
                relativeConfigPath: "Library/Application Support/Claude/claude_desktop_config.json",
                format: .jsonMcpServers,
                supportsHTTP: false,
                appBundleNames: ["Claude.app"],
                cliBinaryNames: [],
                markerRelativePaths: ["Library/Application Support/Claude"]
            ),
            AgentSpec(
                id: "claude-code",
                name: "Claude Code",
                relativeConfigPath: ".claude.json",
                format: .jsonClaudeCode,
                supportsHTTP: true,
                appBundleNames: [],
                cliBinaryNames: ["claude"],
                markerRelativePaths: [".claude.json", ".claude"]
            ),
            AgentSpec(
                id: "codex",
                name: "OpenAI Codex",
                relativeConfigPath: ".codex/config.toml",
                format: .tomlCodex,
                supportsHTTP: true,
                appBundleNames: ["Codex.app"],
                cliBinaryNames: ["codex"],
                markerRelativePaths: [".codex"]
            ),
            AgentSpec(
                id: "opencode",
                name: "OpenCode",
                relativeConfigPath: ".config/opencode/opencode.json",
                format: .jsonOpenCode,
                supportsHTTP: true,
                appBundleNames: [],
                cliBinaryNames: ["opencode"],
                markerRelativePaths: [".config/opencode"]
            ),
            AgentSpec(
                id: "gemini-cli",
                name: "Gemini CLI",
                relativeConfigPath: ".gemini/settings.json",
                format: .jsonMcpServers,
                supportsHTTP: false,
                appBundleNames: [],
                cliBinaryNames: ["gemini"],
                markerRelativePaths: [".gemini/settings.json"]
            ),
            AgentSpec(
                id: "hermes",
                name: "Hermes Agent",
                relativeConfigPath: ".hermes/config.yaml",
                format: .yamlHermes,
                supportsHTTP: false,
                appBundleNames: [],
                cliBinaryNames: ["hermes"],
                markerRelativePaths: [".hermes"]
            ),
            AgentSpec(
                id: "cursor",
                name: "Cursor",
                relativeConfigPath: ".cursor/mcp.json",
                format: .jsonMcpServers,
                supportsHTTP: false,
                appBundleNames: ["Cursor.app"],
                cliBinaryNames: ["cursor"],
                markerRelativePaths: [".cursor"]
            ),
            AgentSpec(
                id: "windsurf",
                name: "Windsurf",
                relativeConfigPath: ".codeium/windsurf/mcp_config.json",
                format: .jsonMcpServers,
                supportsHTTP: false,
                appBundleNames: ["Windsurf.app"],
                cliBinaryNames: [],
                markerRelativePaths: [".codeium/windsurf"]
            ),
            AgentSpec(
                id: "antigravity",
                name: "Antigravity",
                relativeConfigPath: ".gemini/antigravity/mcp_config.json",
                format: .jsonMcpServers,
                supportsHTTP: false,
                appBundleNames: ["Antigravity.app"],
                cliBinaryNames: ["agy"],
                markerRelativePaths: [".gemini/antigravity"]
            )
        ]
    }

    public func inspectAgents() -> [MCPAgentDescriptor] {
        specs.map { inspect(spec: $0) }
    }

    public func install(agentId: String, transport: MCPTransportOption = .stdio) throws -> MCPAgentDescriptor {
        guard let spec = specs.first(where: { $0.id == agentId }) else {
            throw MCPInstallerError.unknownAgent(agentId)
        }
        let effectiveTransport: MCPTransportOption = (transport == .http && spec.supportsHTTP) ? .http : .stdio
        let configURL = homeDirectory.appendingPathComponent(spec.relativeConfigPath)
        try FileManager.default.createDirectory(at: configURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        createBackupIfNeeded(at: configURL)

        switch spec.format {
        case .jsonMcpServers:
            try installJSONMcpServers(at: configURL, includeTypeStdio: false, transport: effectiveTransport)
        case .jsonClaudeCode:
            try installJSONMcpServers(at: configURL, includeTypeStdio: true, transport: effectiveTransport)
        case .jsonOpenCode:
            try installOpenCodeJSON(at: configURL, transport: effectiveTransport)
        case .tomlCodex:
            try installCodexTOML(at: configURL, transport: effectiveTransport)
        case .yamlHermes:
            try installHermesYAML(at: configURL)
        }

        return inspect(spec: spec)
    }

    public func uninstall(agentId: String) throws -> MCPAgentDescriptor {
        guard let spec = specs.first(where: { $0.id == agentId }) else {
            throw MCPInstallerError.unknownAgent(agentId)
        }
        let configURL = homeDirectory.appendingPathComponent(spec.relativeConfigPath)
        guard FileManager.default.fileExists(atPath: configURL.path) else {
            return inspect(spec: spec)
        }
        createBackupIfNeeded(at: configURL)

        switch spec.format {
        case .jsonMcpServers, .jsonClaudeCode:
            try uninstallJSONMcpServers(at: configURL)
        case .jsonOpenCode:
            try uninstallOpenCodeJSON(at: configURL)
        case .tomlCodex:
            try uninstallCodexTOML(at: configURL)
        case .yamlHermes:
            try uninstallHermesYAML(at: configURL)
        }

        return inspect(spec: spec)
    }

    public func installAllDetected(transport: MCPTransportOption = .stdio) throws -> [MCPAgentDescriptor] {
        let detected = inspectAgents().filter(\.isDetected)
        for agent in detected {
            _ = try install(agentId: agent.id, transport: transport)
        }
        return inspectAgents()
    }

    public func snippetJSON() -> String {
        """
        {
          "mcpServers": {
            "wingsuit": {
              "command": "\(executablePath)",
              "args": ["--mcp"]
            }
          }
        }
        """
    }

    // MARK: - Inspection

    private func inspect(spec: AgentSpec) -> MCPAgentDescriptor {
        let fm = FileManager.default
        let configURL = homeDirectory.appendingPathComponent(spec.relativeConfigPath)

        var reasons: [String] = []
        for appName in spec.appBundleNames {
            if fm.fileExists(atPath: applicationsDirectory.appendingPathComponent(appName).path) {
                reasons.append(appName)
            }
        }
        for bin in spec.cliBinaryNames where binaryExistsCheck(bin) {
            reasons.append("CLI: \(bin)")
        }
        for marker in spec.markerRelativePaths {
            if fm.fileExists(atPath: homeDirectory.appendingPathComponent(marker).path) {
                reasons.append("~/\(marker)")
                break
            }
        }

        let isDetected = !reasons.isEmpty
        let (status, installedTransport) = checkInstallStatus(spec: spec, configURL: configURL)

        return MCPAgentDescriptor(
            id: spec.id,
            name: spec.name,
            configURL: configURL,
            format: spec.format,
            supportsHTTPTransport: spec.supportsHTTP,
            isDetected: isDetected,
            detectionReason: reasons.first ?? "Not detected",
            status: status,
            installedTransport: installedTransport
        )
    }

    private func checkInstallStatus(spec: AgentSpec, configURL: URL) -> (MCPInstallStatus, MCPTransportOption?) {
        guard FileManager.default.fileExists(atPath: configURL.path),
              let data = try? Data(contentsOf: configURL) else {
            return (.notInstalled, nil)
        }

        switch spec.format {
        case .jsonMcpServers, .jsonClaudeCode:
            guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let servers = root["mcpServers"] as? [String: Any],
                  let entry = servers["wingsuit"] as? [String: Any] else {
                return (.notInstalled, nil)
            }
            if let url = entry["url"] as? String {
                return (url == httpEndpointURL ? .installed : .outdated, .http)
            }
            let cmd = entry["command"] as? String
            let args = entry["args"] as? [String] ?? []
            let upToDate = (cmd == executablePath && args == ["--mcp"])
            return (upToDate ? .installed : .outdated, .stdio)

        case .jsonOpenCode:
            guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let mcp = root["mcp"] as? [String: Any] else {
                return (.notInstalled, nil)
            }
            let servers = (mcp["servers"] as? [String: Any]) ?? mcp
            guard let entry = servers["wingsuit"] as? [String: Any] else {
                return (.notInstalled, nil)
            }
            if let url = entry["url"] as? String {
                return (url == httpEndpointURL ? .installed : .outdated, .http)
            }
            let cmd = entry["command"] as? [String] ?? []
            let upToDate = (cmd == [executablePath, "--mcp"])
            return (upToDate ? .installed : .outdated, .stdio)

        case .tomlCodex:
            guard let text = String(data: data, encoding: .utf8) else { return (.notInstalled, nil) }
            guard let range = findTOMLSectionRange(in: text.components(separatedBy: "\n"), header: "[mcp_servers.wingsuit]") else {
                return (.notInstalled, nil)
            }
            let sectionText = text.components(separatedBy: "\n")[range].joined(separator: "\n")
            if sectionText.contains("url =") {
                return (sectionText.contains("\"\(httpEndpointURL)\"") ? .installed : .outdated, .http)
            }
            let upToDate = sectionText.contains("\"\(executablePath)\"") && sectionText.contains("\"--mcp\"")
            return (upToDate ? .installed : .outdated, .stdio)

        case .yamlHermes:
            guard let text = String(data: data, encoding: .utf8) else { return (.notInstalled, nil) }
            let lines = text.components(separatedBy: "\n")
            guard let range = findHermesWingsuitRange(in: lines) else {
                return (.notInstalled, nil)
            }
            let block = lines[range].joined(separator: "\n")
            let upToDate = block.contains(executablePath) && block.contains("--mcp")
            return (upToDate ? .installed : .outdated, .stdio)
        }
    }

    // MARK: - JSON Editors

    private func loadJSONDictionary(at url: URL) throws -> [String: Any] {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return [:]
        }
        let data = try Data(contentsOf: url)
        if data.isEmpty { return [:] }
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw MCPInstallerError.invalidExistingConfig(url.path)
        }
        return obj
    }

    private func writeJSONDictionary(_ dict: [String: Any], to url: URL) throws {
        let data = try JSONSerialization.data(withJSONObject: dict, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        var output = data
        output.append(Data("\n".utf8))
        try output.write(to: url, options: .atomic)
    }

    private func installJSONMcpServers(at url: URL, includeTypeStdio: Bool, transport: MCPTransportOption) throws {
        var root = try loadJSONDictionary(at: url)
        var servers = (root["mcpServers"] as? [String: Any]) ?? [:]
        if transport == .http {
            servers["wingsuit"] = [
                "type": "http",
                "url": httpEndpointURL
            ]
        } else {
            var entry: [String: Any] = [
                "command": executablePath,
                "args": ["--mcp"]
            ]
            if includeTypeStdio {
                entry["type"] = "stdio"
            }
            servers["wingsuit"] = entry
        }
        root["mcpServers"] = servers
        try writeJSONDictionary(root, to: url)
    }

    private func uninstallJSONMcpServers(at url: URL) throws {
        var root = try loadJSONDictionary(at: url)
        guard var servers = root["mcpServers"] as? [String: Any] else { return }
        servers.removeValue(forKey: "wingsuit")
        root["mcpServers"] = servers
        try writeJSONDictionary(root, to: url)
    }

    private func installOpenCodeJSON(at url: URL, transport: MCPTransportOption) throws {
        var root = try loadJSONDictionary(at: url)
        var mcp = (root["mcp"] as? [String: Any]) ?? [:]
        let entry: [String: Any]
        if transport == .http {
            entry = [
                "type": "remote",
                "url": httpEndpointURL
            ]
        } else {
            entry = [
                "type": "local",
                "command": [executablePath, "--mcp"]
            ]
        }

        if var servers = mcp["servers"] as? [String: Any] {
            servers["wingsuit"] = entry
            mcp["servers"] = servers
        } else {
            mcp["wingsuit"] = entry
        }
        root["mcp"] = mcp
        try writeJSONDictionary(root, to: url)
    }

    private func uninstallOpenCodeJSON(at url: URL) throws {
        var root = try loadJSONDictionary(at: url)
        guard var mcp = root["mcp"] as? [String: Any] else { return }
        if var servers = mcp["servers"] as? [String: Any] {
            servers.removeValue(forKey: "wingsuit")
            mcp["servers"] = servers
        } else {
            mcp.removeValue(forKey: "wingsuit")
        }
        root["mcp"] = mcp
        try writeJSONDictionary(root, to: url)
    }

    // MARK: - Codex TOML Surgical Editor

    private func installCodexTOML(at url: URL, transport: MCPTransportOption) throws {
        let existing = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        var lines = existing.isEmpty ? [] : existing.components(separatedBy: "\n")

        let sectionLines: [String]
        if transport == .http {
            sectionLines = [
                "[mcp_servers.wingsuit]",
                "url = \"\(escapeTOML(httpEndpointURL))\""
            ]
        } else {
            sectionLines = [
                "[mcp_servers.wingsuit]",
                "command = \"\(escapeTOML(executablePath))\"",
                "args = [\"--mcp\"]"
            ]
        }

        if let range = findTOMLSectionRange(in: lines, header: "[mcp_servers.wingsuit]", includeSubtables: true) {
            lines.replaceSubrange(range, with: sectionLines)
        } else {
            if !lines.isEmpty, !(lines.last?.trimmingCharacters(in: .whitespaces).isEmpty ?? true) {
                lines.append("")
            }
            lines.append(contentsOf: sectionLines)
        }

        let output = lines.joined(separator: "\n").trimmingCharacters(in: .newlines) + "\n"
        try output.write(to: url, atomically: true, encoding: .utf8)
    }

    private func uninstallCodexTOML(at url: URL) throws {
        guard let existing = try? String(contentsOf: url, encoding: .utf8) else { return }
        var lines = existing.components(separatedBy: "\n")
        if let range = findTOMLSectionRange(in: lines, header: "[mcp_servers.wingsuit]", includeSubtables: true) {
            lines.removeSubrange(range)
            let output = lines.joined(separator: "\n").trimmingCharacters(in: .newlines) + "\n"
            try output.write(to: url, atomically: true, encoding: .utf8)
        }
    }

    private func findTOMLSectionRange(
        in lines: [String],
        header: String,
        includeSubtables: Bool = false
    ) -> Range<Int>? {
        guard let start = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == header }) else {
            return nil
        }
        let prefix = header.dropLast() + "."
        var end = start + 1
        while end < lines.count {
            let trimmed = lines[end].trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") {
                if includeSubtables && trimmed.hasPrefix(prefix) {
                    end += 1
                    continue
                }
                break
            }
            end += 1
        }
        return start..<end
    }

    private func escapeTOML(_ value: String) -> String {
        value.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }

    // MARK: - Hermes YAML Surgical Editor

    private func installHermesYAML(at url: URL) throws {
        let existing = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        var lines = existing.isEmpty ? [] : existing.components(separatedBy: "\n")

        let entryLines = [
            "  wingsuit:",
            "    command: \"\(escapeTOML(executablePath))\"",
            "    args:",
            "      - \"--mcp\""
        ]

        if let existingRange = findHermesWingsuitRange(in: lines) {
            lines.replaceSubrange(existingRange, with: entryLines)
        } else if let mcpHeaderIndex = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "mcp_servers:" && !$0.hasPrefix(" ") }) {
            // Find end of top-level mcp_servers block
            var insertAt = mcpHeaderIndex + 1
            while insertAt < lines.count {
                let line = lines[insertAt]
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if !trimmed.isEmpty && !trimmed.hasPrefix("#") && !line.hasPrefix(" ") && !line.hasPrefix("\t") {
                    break
                }
                insertAt += 1
            }
            lines.insert(contentsOf: entryLines, at: insertAt)
        } else {
            if !lines.isEmpty, !(lines.last?.trimmingCharacters(in: .whitespaces).isEmpty ?? true) {
                lines.append("")
            }
            lines.append("mcp_servers:")
            lines.append(contentsOf: entryLines)
        }

        let output = lines.joined(separator: "\n").trimmingCharacters(in: .newlines) + "\n"
        try output.write(to: url, atomically: true, encoding: .utf8)
    }

    private func uninstallHermesYAML(at url: URL) throws {
        guard let existing = try? String(contentsOf: url, encoding: .utf8) else { return }
        var lines = existing.components(separatedBy: "\n")
        if let range = findHermesWingsuitRange(in: lines) {
            lines.removeSubrange(range)
            let output = lines.joined(separator: "\n").trimmingCharacters(in: .newlines) + "\n"
            try output.write(to: url, atomically: true, encoding: .utf8)
        }
    }

    private func findHermesWingsuitRange(in lines: [String]) -> Range<Int>? {
        guard let mcpHeader = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "mcp_servers:" && !$0.hasPrefix(" ") }) else {
            return nil
        }

        var idx = mcpHeader + 1
        while idx < lines.count {
            let line = lines[idx]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty && !trimmed.hasPrefix("#") && !line.hasPrefix(" ") && !line.hasPrefix("\t") {
                return nil
            }
            if line.hasPrefix("  wingsuit:") && (trimmed == "wingsuit:") {
                var end = idx + 1
                while end < lines.count {
                    let next = lines[end]
                    let nextTrimmed = next.trimmingCharacters(in: .whitespaces)
                    if nextTrimmed.isEmpty || nextTrimmed.hasPrefix("#") {
                        end += 1
                        continue
                    }
                    // Sibling key under mcp_servers: (2 spaces) or next top-level key (0 spaces)
                    let indent = next.prefix(while: { $0 == " " }).count
                    if indent <= 2 {
                        break
                    }
                    end += 1
                }
                return idx..<end
            }
            idx += 1
        }
        return nil
    }

    private func createBackupIfNeeded(at url: URL) {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        let backupURL = URL(fileURLWithPath: url.path + ".wingsuit.bak")
        if !FileManager.default.fileExists(atPath: backupURL.path) {
            try? FileManager.default.copyItem(at: url, to: backupURL)
        }
    }

    private static func defaultBinaryExists(_ name: String) -> Bool {
        let fm = FileManager.default
        let extraDirs = [
            "/opt/homebrew/bin",
            "/usr/local/bin",
            fm.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin").path,
            fm.homeDirectoryForCurrentUser.appendingPathComponent(".local/share/kibisis/launchers").path
        ]
        let pathEnv = ProcessInfo.processInfo.environment["PATH"] ?? ""
        let allDirs = pathEnv.split(separator: ":").map(String.init) + extraDirs
        for dir in allDirs where !dir.isEmpty {
            let candidate = URL(fileURLWithPath: dir).appendingPathComponent(name).path
            if fm.isExecutableFile(atPath: candidate) {
                return true
            }
        }
        return false
    }
}
