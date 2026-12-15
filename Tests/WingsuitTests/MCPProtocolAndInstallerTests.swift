import Foundation
import Testing
@testable import WingsuitCore
@testable import WingsuitRouting
@testable import WingsuitSensors

@Suite("MCPProtocolAndInstaller")
struct MCPProtocolAndInstallerTests {
    @Test("MCPServer handles initialize, tools/list, tools/call, and resources/read")
    func mcpServerHandlesProtocolLifecycle() async throws {
        let tempModes = FileManager.default.temporaryDirectory
            .appendingPathComponent("wingsuit-mcp-modes-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempModes, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempModes) }

        let bus = EventBus()
        let store = RuntimeStateStore()
        let modeManager = ModeManager(modesDirectory: tempModes, eventBus: bus)
        let mapEngine = SemanticMapEngine(eventBus: bus)
        let registry = ExternalToolRegistry()
        let server = MCPServer(
            modeManager: modeManager,
            eventBus: bus,
            stateStore: store,
            semanticMapEngine: mapEngine,
            toolRegistry: registry
        )

        // 1. initialize
        let initReq = Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#.utf8)
        let initResp = try #require(await server.handleMessage(initReq))
        let initJSON = try #require(try JSONSerialization.jsonObject(with: initResp) as? [String: Any])
        let initResult = try #require(initJSON["result"] as? [String: Any])
        #expect(initResult["protocolVersion"] as? String == MCPServer.protocolVersion)

        // 2. notification returns nil
        let notif = Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8)
        #expect(await server.handleMessage(notif) == nil)

        // 3. tools/list
        let listReq = Data(#"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#.utf8)
        let listResp = try #require(await server.handleMessage(listReq))
        let listJSON = try #require(try JSONSerialization.jsonObject(with: listResp) as? [String: Any])
        let tools = try #require((listJSON["result"] as? [String: Any])?["tools"] as? [[String: Any]])
        #expect(tools.count == MCPServer.catalogTools.count)

        // 4. wingsuit_upsert_mode + wingsuit_activate_mode
        let sampleYAML = """
        id: mcp-mode
        name: "MCP Mode"
        description: "Created over MCP"
        trigger:
          type: explicit_delimiters
        tools:
          - "hud.highlight_node"
        """
        let upsertObj: [String: Any] = [
            "jsonrpc": "2.0",
            "id": 3,
            "method": "tools/call",
            "params": [
                "name": "wingsuit_upsert_mode",
                "arguments": ["id": "mcp-mode", "yaml": sampleYAML]
            ]
        ]
        let upsertData = try JSONSerialization.data(withJSONObject: upsertObj)
        let upsertResp = try #require(await server.handleMessage(upsertData))
        let upsertText = String(data: upsertResp, encoding: .utf8) ?? ""
        #expect(upsertText.contains("mcp-mode"))
        #expect(modeManager.mode(id: "mcp-mode")?.name == "MCP Mode")

        // 5. resources/read wingsuit://modes
        let readReq = Data(#"{"jsonrpc":"2.0","id":4,"method":"resources/read","params":{"uri":"wingsuit://modes"}}"#.utf8)
        let readResp = try #require(await server.handleMessage(readReq))
        let readText = String(data: readResp, encoding: .utf8) ?? ""
        #expect(readText.contains("mcp-mode"))
    }

    @Test("MCPAgentInstaller detects, installs, and uninstalls across JSON, TOML, and YAML configs")
    func installerPreservesExistingAgentConfigs() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wingsuit-installer-\(UUID().uuidString)", isDirectory: true)
        let apps = root.appendingPathComponent("Applications", isDirectory: true)
        let home = root.appendingPathComponent("Home", isDirectory: true)
        try FileManager.default.createDirectory(at: apps, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // Create marker files & existing configs for Claude Desktop, Claude Code, OpenCode, Codex, and Hermes
        try FileManager.default.createDirectory(at: apps.appendingPathComponent("Claude.app"), withIntermediateDirectories: true)

        let claudeDesktopURL = home.appendingPathComponent("Library/Application Support/Claude/claude_desktop_config.json")
        try FileManager.default.createDirectory(at: claudeDesktopURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try #"{"mcpServers":{"existing":{"command":"npx","args":["existing"]}}}"#.write(to: claudeDesktopURL, atomically: true, encoding: .utf8)

        let claudeCodeURL = home.appendingPathComponent(".claude.json")
        try #"{"theme":"dark","mcpServers":{"chrome-devtools":{"type":"stdio","command":"npx","args":["cd"]}}}"#.write(to: claudeCodeURL, atomically: true, encoding: .utf8)

        let openCodeURL = home.appendingPathComponent(".config/opencode/opencode.json")
        try FileManager.default.createDirectory(at: openCodeURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try #"{"mcp":{"servers":{"rea":{"type":"local","command":["npx","rea"]}}}}"#.write(to: openCodeURL, atomically: true, encoding: .utf8)

        let codexURL = home.appendingPathComponent(".codex/config.toml")
        try FileManager.default.createDirectory(at: codexURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let initialTOML = """
        # User Codex config
        model = "gpt-5"

        [mcp_servers.playwright]
        command = "npx"
        args = ["@playwright/mcp"]
        """
        try initialTOML.write(to: codexURL, atomically: true, encoding: .utf8)

        let hermesURL = home.appendingPathComponent(".hermes/config.yaml")
        try FileManager.default.createDirectory(at: hermesURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let initialHermes = """
        # Hermes config
        agent:
          model: claude
        mcp_servers:
          serper:
            command: python3
            args:
              - /tmp/serper.py
        terminal:
          backend: local
        """
        try initialHermes.write(to: hermesURL, atomically: true, encoding: .utf8)

        let installer = MCPAgentInstaller(
            homeDirectory: home,
            applicationsDirectory: apps,
            executablePath: "/Applications/Wingsuit.app/Contents/MacOS/WingsuitApp",
            binaryExistsCheck: { bin in bin == "codex" || bin == "hermes" || bin == "opencode" || bin == "claude" }
        )

        let before = installer.inspectAgents()
        let detectedIds = Set(before.filter(\.isDetected).map(\.id))
        #expect(detectedIds.contains("claude-desktop"))
        #expect(detectedIds.contains("claude-code"))
        #expect(detectedIds.contains("opencode"))
        #expect(detectedIds.contains("codex"))
        #expect(detectedIds.contains("hermes"))

        // Install into all detected agents
        let afterInstall = try installer.installAllDetected(transport: .stdio)
        for id in ["claude-desktop", "claude-code", "opencode", "codex", "hermes"] {
            let item = try #require(afterInstall.first(where: { $0.id == id }))
            #expect(item.status == .installed)
        }

        // Verify existing keys/comments were preserved
        let codexText = try String(contentsOf: codexURL, encoding: .utf8)
        #expect(codexText.contains("# User Codex config"))
        #expect(codexText.contains("[mcp_servers.playwright]"))
        #expect(codexText.contains("[mcp_servers.wingsuit]"))

        let hermesText = try String(contentsOf: hermesURL, encoding: .utf8)
        #expect(hermesText.contains("# Hermes config"))
        #expect(hermesText.contains("serper:"))
        #expect(hermesText.contains("wingsuit:"))
        #expect(hermesText.contains("terminal:"))

        let openCodeObj = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: openCodeURL)) as? [String: Any])
        let ocServers = try #require((openCodeObj["mcp"] as? [String: Any])?["servers"] as? [String: Any])
        #expect(ocServers["rea"] != nil)
        #expect(ocServers["wingsuit"] != nil)

        // Uninstall cleanly removes only wingsuit
        for id in ["claude-desktop", "claude-code", "opencode", "codex", "hermes"] {
            let removed = try installer.uninstall(agentId: id)
            #expect(removed.status == .notInstalled)
        }
        let codexAfterUninstall = try String(contentsOf: codexURL, encoding: .utf8)
        #expect(codexAfterUninstall.contains("[mcp_servers.playwright]"))
        #expect(!codexAfterUninstall.contains("[mcp_servers.wingsuit]"))

        let hermesAfterUninstall = try String(contentsOf: hermesURL, encoding: .utf8)
        #expect(hermesAfterUninstall.contains("serper:"))
        #expect(!hermesAfterUninstall.contains("wingsuit:"))
    }
}
