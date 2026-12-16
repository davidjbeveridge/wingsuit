import Foundation
import WingsuitActuators
import WingsuitCore
import WingsuitSensors

public struct MCPToolDefinition: Codable, Sendable, Equatable, Identifiable {
    public var id: String { name }
    public let name: String
    public let description: String
    public let inputSchema: JSONValue

    public init(name: String, description: String, inputSchema: JSONValue) {
        self.name = name
        self.description = description
        self.inputSchema = inputSchema
    }
}

public struct MCPResourceDefinition: Codable, Sendable, Equatable, Identifiable {
    public var id: String { uri }
    public let uri: String
    public let name: String
    public let description: String
    public let mimeType: String

    public init(uri: String, name: String, description: String, mimeType: String = "application/json") {
        self.uri = uri
        self.name = name
        self.description = description
        self.mimeType = mimeType
    }
}

private struct MCPJSONRPCRequest: Decodable {
    let jsonrpc: String?
    let id: JSONValue?
    let method: String
    let params: JSONValue?
}

private struct MCPJSONRPCResponse: Encodable {
    let jsonrpc = "2.0"
    let id: JSONValue?
    let result: JSONValue?
    let error: MCPErrorObject?
}

private struct MCPErrorObject: Encodable {
    let code: Int
    let message: String
}

/// Model Context Protocol (MCP) JSON-RPC 2.0 server exposing Wingsuit's HUD, modes, semantic map, and desktop actions.
public final class MCPServer: @unchecked Sendable {
    public static let protocolVersion = "2024-11-05"

    private let modeManager: ModeManager
    private let eventBus: EventBus
    private let stateStore: RuntimeStateStore
    private let semanticMapEngine: SemanticMapEngine
    private let toolRegistry: ExternalToolRegistry
    private let actionExecutor: ActionExecutor?
    private let isHeadlessFallback: Bool

    public init(
        modeManager: ModeManager,
        eventBus: EventBus,
        stateStore: RuntimeStateStore,
        semanticMapEngine: SemanticMapEngine,
        toolRegistry: ExternalToolRegistry,
        actionExecutor: ActionExecutor? = nil,
        isHeadlessFallback: Bool = false
    ) {
        self.modeManager = modeManager
        self.eventBus = eventBus
        self.stateStore = stateStore
        self.semanticMapEngine = semanticMapEngine
        self.toolRegistry = toolRegistry
        self.actionExecutor = actionExecutor
        self.isHeadlessFallback = isHeadlessFallback
    }

    public static let catalogTools: [MCPToolDefinition] = [
        MCPToolDefinition(
            name: "wingsuit_get_state",
            description: "Inspect live Wingsuit runtime state: active mode, available modes, HUD status, cursor owner, semantic map, and recent utterances.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([:])
            ])
        ),
        MCPToolDefinition(
            name: "wingsuit_get_semantic_map",
            description: "Capture or inspect the current frontmost window AXUIElement semantic UI map with deterministic ax_N node IDs and screen bounds.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "refresh": .object([
                        "type": .string("boolean"),
                        "description": .string("When true, sample the frontmost window live before returning.")
                    ])
                ])
            ])
        ),
        MCPToolDefinition(
            name: "wingsuit_list_modes",
            description: "List all declarative YAML modes currently loaded by Wingsuit.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([:])
            ])
        ),
        MCPToolDefinition(
            name: "wingsuit_activate_mode",
            description: "Switch the active Wingsuit mode by ID (e.g., pilot, annotation-pipe, hex-coach).",
            inputSchema: .object([
                "type": .string("object"),
                "required": .array([.string("mode_id")]),
                "properties": .object([
                    "mode_id": .object([
                        "type": .string("string"),
                        "description": .string("ID of the mode to activate.")
                    ])
                ])
            ])
        ),
        MCPToolDefinition(
            name: "wingsuit_upsert_mode",
            description: "Create or update a Wingsuit YAML mode manifest on disk and hot-reload it.",
            inputSchema: .object([
                "type": .string("object"),
                "required": .array([.string("yaml")]),
                "properties": .object([
                    "id": .object(["type": .string("string"), "description": .string("Optional expected mode ID matching YAML id.")]),
                    "yaml": .object(["type": .string("string"), "description": .string("Complete YAML mode manifest.")])
                ])
            ])
        ),
        MCPToolDefinition(
            name: "wingsuit_push_overlay",
            description: "Render a spatial ring/box/callout or screen-share-hidden coaching card on the Wingsuit click-through HUD.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "kind": .object(["type": .string("string"), "enum": .array([.string("ring"), .string("box"), .string("callout"), .string("arrow")])]),
                    "node_id": .object(["type": .string("string")]),
                    "bounds": .object([
                        "type": .string("object"),
                        "properties": .object([
                            "x": .object(["type": .string("number")]),
                            "y": .object(["type": .string("number")]),
                            "width": .object(["type": .string("number")]),
                            "height": .object(["type": .string("number")])
                        ])
                    ]),
                    "label": .object(["type": .string("string")]),
                    "color_hex": .object(["type": .string("string")]),
                    "ttl_seconds": .object(["type": .string("number")]),
                    "card": .object([
                        "type": .string("object"),
                        "properties": .object([
                            "title": .object(["type": .string("string")]),
                            "subtitle": .object(["type": .string("string")]),
                            "bullets": .object(["type": .string("array"), "items": .object(["type": .string("string")])]),
                            "accent_hex": .object(["type": .string("string")]),
                            "ttl_seconds": .object(["type": .string("number")])
                        ])
                    ])
                ])
            ])
        ),
        MCPToolDefinition(
            name: "wingsuit_clear_hud",
            description: "Clear all active spatial highlights and coaching cards from the Wingsuit HUD.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([:])
            ])
        ),
        MCPToolDefinition(
            name: "wingsuit_execute_action",
            description: "Execute a Wingsuit desktop tool step (e.g. ui.click, ui.hover, ui.type_text, app.focus, hud.highlight_node) through CursorArbitrator.",
            inputSchema: .object([
                "type": .string("object"),
                "required": .array([.string("tool")]),
                "properties": .object([
                    "tool": .object(["type": .string("string")]),
                    "node_id": .object(["type": .string("string")]),
                    "arguments": .object(["type": .string("object")])
                ])
            ])
        ),
        MCPToolDefinition(
            name: "wingsuit_register_tool",
            description: "Dynamically register an external HTTP webhook tool so Wingsuit modes can invoke it.",
            inputSchema: .object([
                "type": .string("object"),
                "required": .array([.string("name"), .string("endpoint")]),
                "properties": .object([
                    "name": .object(["type": .string("string")]),
                    "description": .object(["type": .string("string")]),
                    "endpoint": .object(["type": .string("string")]),
                    "method": .object(["type": .string("string")])
                ])
            ])
        )
    ]

    public static let catalogResources: [MCPResourceDefinition] = [
        MCPResourceDefinition(
            uri: "wingsuit://state",
            name: "Wingsuit Runtime State",
            description: "Live active mode, cursor owner, HUD status, semantic map, and recent utterances."
        ),
        MCPResourceDefinition(
            uri: "wingsuit://modes",
            name: "Wingsuit Modes",
            description: "All loaded declarative YAML mode manifests."
        ),
        MCPResourceDefinition(
            uri: "wingsuit://semantic-map",
            name: "Frontmost Semantic Map",
            description: "Latest AXUIElement tree snapshot with deterministic ax_N node IDs."
        )
    ]

    /// Processes a single MCP JSON-RPC 2.0 request or notification. Returns `nil` for notifications without `id`.
    public func handleMessage(_ data: Data) async -> Data? {
        guard let request = try? JSONDecoder().decode(MCPJSONRPCRequest.self, from: data) else {
            return encodeResponse(MCPJSONRPCResponse(id: nil, result: nil, error: .init(code: -32700, message: "Parse error")))
        }

        // Notifications have no id and expect no JSON-RPC response payload.
        if request.id == nil && request.method.hasPrefix("notifications/") {
            return nil
        }

        switch request.method {
        case "initialize":
            let result: JSONValue = .object([
                "protocolVersion": .string(Self.protocolVersion),
                "capabilities": .object([
                    "tools": .object(["listChanged": .bool(true)]),
                    "resources": .object(["subscribe": .bool(false), "listChanged": .bool(true)])
                ]),
                "serverInfo": .object([
                    "name": .string("wingsuit"),
                    "version": .string("1.0.0")
                ])
            ])
            return encodeResponse(MCPJSONRPCResponse(id: request.id, result: result, error: nil))

        case "ping":
            return encodeResponse(MCPJSONRPCResponse(id: request.id, result: .object([:]), error: nil))

        case "tools/list":
            let toolsArray: [JSONValue] = Self.catalogTools.map { tool in
                .object([
                    "name": .string(tool.name),
                    "description": .string(tool.description),
                    "inputSchema": tool.inputSchema
                ])
            }
            return encodeResponse(MCPJSONRPCResponse(id: request.id, result: .object(["tools": .array(toolsArray)]), error: nil))

        case "tools/call":
            let paramsObj = request.params?.objectValue ?? [:]
            guard let name = paramsObj["name"]?.stringValue else {
                return encodeResponse(MCPJSONRPCResponse(id: request.id, result: nil, error: .init(code: -32602, message: "Missing tool name")))
            }
            let args = paramsObj["arguments"]?.objectValue ?? [:]
            let result = await callTool(name: name, arguments: args)
            return encodeResponse(MCPJSONRPCResponse(id: request.id, result: result, error: nil))

        case "resources/list":
            let resArray: [JSONValue] = Self.catalogResources.map { res in
                .object([
                    "uri": .string(res.uri),
                    "name": .string(res.name),
                    "description": .string(res.description),
                    "mimeType": .string(res.mimeType)
                ])
            }
            return encodeResponse(MCPJSONRPCResponse(id: request.id, result: .object(["resources": .array(resArray)]), error: nil))

        case "resources/read":
            let uri = request.params?.objectValue?["uri"]?.stringValue ?? ""
            guard let contentResult = await readResource(uri: uri) else {
                return encodeResponse(MCPJSONRPCResponse(id: request.id, result: nil, error: .init(code: -32602, message: "Unknown resource URI: \(uri)")))
            }
            return encodeResponse(MCPJSONRPCResponse(id: request.id, result: contentResult, error: nil))

        default:
            if request.id == nil { return nil }
            return encodeResponse(MCPJSONRPCResponse(id: request.id, result: nil, error: .init(code: -32601, message: "Method not found: \(request.method)")))
        }
    }

    private func callTool(name: String, arguments: [String: JSONValue]) async -> JSONValue {
        switch name {
        case "wingsuit_get_state":
            let snapshot = stateStore.snapshot(
                activeModeId: modeManager.activeMode()?.id,
                availableModes: modeManager.allModes().map(\.id),
                semanticMap: semanticMapEngine.latestEffectiveMap(),
                registeredTools: toolRegistry.allTools()
            )
            return textResult(encodeJSON(snapshot))

        case "wingsuit_get_semantic_map":
            let refresh = arguments["refresh"]?.boolValue ?? false
            let map: SemanticMap?
            if refresh {
                map = await semanticMapEngine.captureFrontmostMap(config: AXTreeConfig())
            } else {
                map = semanticMapEngine.latestEffectiveMap()
            }
            if let map {
                return textResult(encodeJSON(map))
            }
            return textResult("{\"semantic_map\": null, \"note\": \"No frontmost semantic map captured yet (check Accessibility permission or launch Wingsuit.app).\"}")

        case "wingsuit_list_modes":
            let modes = modeManager.allModes()
            return textResult(encodeJSON(modes))

        case "wingsuit_activate_mode":
            guard let modeId = arguments["mode_id"]?.stringValue else {
                return textResult("Missing required argument: mode_id", isError: true)
            }
            do {
                let activated = try modeManager.activateMode(id: modeId)
                return textResult("Activated mode '\(activated.id)' (\(activated.name)).")
            } catch {
                return textResult(error.localizedDescription, isError: true)
            }

        case "wingsuit_upsert_mode":
            guard let yaml = arguments["yaml"]?.stringValue else {
                return textResult("Missing required argument: yaml", isError: true)
            }
            let id = arguments["id"]?.stringValue
            do {
                let saved = try modeManager.upsertModeYAML(id: id, yaml: yaml)
                return textResult("Upserted and reloaded mode '\(saved.id)' (\(saved.name)).")
            } catch {
                return textResult(error.localizedDescription, isError: true)
            }

        case "wingsuit_push_overlay":
            if isHeadlessFallback {
                return textResult("Wingsuit.app GUI is not currently running on 127.0.0.1:\(WingsuitConfig.extensionServerPort). Launch Wingsuit.app to display HUD overlays.", isError: true)
            }
            var pushed = false
            if let cardObj = arguments["card"]?.objectValue {
                let title = cardObj["title"]?.stringValue ?? "Coach"
                let subtitle = cardObj["subtitle"]?.stringValue
                let bullets = cardObj["bullets"]?.arrayValue?.compactMap(\.stringValue) ?? []
                let accent = cardObj["accent_hex"]?.stringValue ?? "#8B5CF6"
                let ttl = cardObj["ttl_seconds"]?.doubleValue ?? 5.0
                eventBus.publish(.coachCardPush(CoachCard(title: title, subtitle: subtitle, bullets: bullets, accentHex: accent, ttlSeconds: ttl)))
                pushed = true
            }
            if let b = arguments["bounds"]?.objectValue,
               let x = b["x"]?.doubleValue, let y = b["y"]?.doubleValue,
               let w = b["width"]?.doubleValue, let h = b["height"]?.doubleValue {
                let kind = OverlayKind(rawValue: arguments["kind"]?.stringValue ?? "box") ?? .box
                let item = OverlayItem(
                    kind: kind,
                    nodeId: arguments["node_id"]?.stringValue,
                    bounds: SemanticRect(x: x, y: y, width: w, height: h),
                    label: arguments["label"]?.stringValue,
                    colorHex: arguments["color_hex"]?.stringValue ?? "#06B6D4",
                    ttlSeconds: arguments["ttl_seconds"]?.doubleValue ?? 4.0
                )
                eventBus.publish(.overlayPush(item))
                pushed = true
            }
            return pushed
                ? textResult("Pushed HUD overlay.")
                : textResult("Provide 'bounds' or 'card' object to render on the HUD.", isError: true)

        case "wingsuit_clear_hud":
            if isHeadlessFallback {
                return textResult("Wingsuit.app GUI is not running.", isError: true)
            }
            eventBus.publish(.hudClear)
            return textResult("Cleared active HUD overlays and coach cards.")

        case "wingsuit_execute_action":
            guard let actionExecutor else {
                return textResult("ActionExecutor is only available when Wingsuit.app is running.", isError: true)
            }
            guard let toolName = arguments["tool"]?.stringValue, !toolName.isEmpty else {
                return textResult("Missing required argument: tool", isError: true)
            }
            guard let activeMode = modeManager.activeMode() else {
                return textResult("No active Wingsuit mode.", isError: true)
            }
            let step = ActionStep(
                tool: toolName,
                nodeId: arguments["node_id"]?.stringValue,
                expectedBounds: nil,
                arguments: arguments["arguments"]?.objectValue ?? [:],
                isSpeculative: false
            )
            let result = await actionExecutor.execute(steps: [step], mode: activeMode)
            switch result {
            case .executed:
                return textResult("Executed '\(toolName)'.")
            case .yieldedToHuman:
                return textResult("Yielded to human input.", isError: true)
            case .aborted:
                return textResult("Action aborted.", isError: true)
            case .staleTarget(let nodeId):
                return textResult("Stale AX target bounds for '\(nodeId)'.", isError: true)
            case .blocked(let reason), .failed(let reason):
                return textResult(reason, isError: true)
            }

        case "wingsuit_register_tool":
            guard let toolName = arguments["name"]?.stringValue,
                  let endpoint = arguments["endpoint"]?.stringValue else {
                return textResult("Missing required arguments: name, endpoint", isError: true)
            }
            let reg = RegisteredTool(
                name: toolName,
                description: arguments["description"]?.stringValue ?? "",
                endpoint: endpoint,
                method: arguments["method"]?.stringValue ?? "POST"
            )
            toolRegistry.register(reg)
            return textResult("Registered external tool '\(toolName)'.")

        default:
            return textResult("Unknown tool: \(name)", isError: true)
        }
    }

    private func readResource(uri: String) async -> JSONValue? {
        let text: String
        switch uri {
        case "wingsuit://state":
            let snapshot = stateStore.snapshot(
                activeModeId: modeManager.activeMode()?.id,
                availableModes: modeManager.allModes().map(\.id),
                semanticMap: semanticMapEngine.latestEffectiveMap(),
                registeredTools: toolRegistry.allTools()
            )
            text = encodeJSON(snapshot)
        case "wingsuit://modes":
            text = encodeJSON(modeManager.allModes())
        case "wingsuit://semantic-map":
            if let map = semanticMapEngine.latestEffectiveMap() {
                text = encodeJSON(map)
            } else {
                text = "null"
            }
        default:
            return nil
        }

        return .object([
            "contents": .array([
                .object([
                    "uri": .string(uri),
                    "mimeType": .string("application/json"),
                    "text": .string(text)
                ])
            ])
        ])
    }

    private func textResult(_ text: String, isError: Bool = false) -> JSONValue {
        .object([
            "content": .array([
                .object([
                    "type": .string("text"),
                    "text": .string(text)
                ])
            ]),
            "isError": .bool(isError)
        ])
    }

    private func encodeJSON<T: Encodable>(_ value: T) -> String {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(value),
              let str = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return str
    }

    private func encodeResponse(_ response: MCPJSONRPCResponse) -> Data? {
        try? JSONEncoder().encode(response)
    }
}

/// Stdio MCP bridge invoked when `WingsuitApp --mcp` is spawned by local AI agents (Claude, Codex, Gemini, Hermes, OpenCode).
/// Proxies live requests to `http://127.0.0.1:4190/mcp` when Wingsuit.app is running, and falls back to local mode/schema handling when offline.
public enum MCPStdioBridge {
    public static func run() async {
        let eventBus = EventBus()
        let stateStore = RuntimeStateStore()
        let modeManager = ModeManager(eventBus: eventBus)
        _ = try? modeManager.loadModes()
        let semanticMapEngine = SemanticMapEngine(eventBus: eventBus)
        let toolRegistry = ExternalToolRegistry()
        let fallbackServer = MCPServer(
            modeManager: modeManager,
            eventBus: eventBus,
            stateStore: stateStore,
            semanticMapEngine: semanticMapEngine,
            toolRegistry: toolRegistry,
            actionExecutor: nil,
            isHeadlessFallback: true
        )

        let mcpURL = URL(string: "http://\(WingsuitConfig.extensionServerHost):\(WingsuitConfig.extensionServerPort)/mcp")!
        let session = URLSession.shared

        while let line = readLine(strippingNewline: true) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            guard let lineData = trimmed.data(using: .utf8) else { continue }

            let responseData = await dispatchFrame(lineData, mcpURL: mcpURL, session: session, fallbackServer: fallbackServer)
            if let responseData, !responseData.isEmpty {
                FileHandle.standardOutput.write(responseData)
                FileHandle.standardOutput.write(Data("\n".utf8))
                fflush(stdout)
            }
        }
    }

    private static func dispatchFrame(
        _ frameData: Data,
        mcpURL: URL,
        session: URLSession,
        fallbackServer: MCPServer
    ) async -> Data? {
        var req = URLRequest(url: mcpURL)
        req.httpMethod = "POST"
        req.timeoutInterval = 3.0
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = frameData

        if let (data, response) = try? await session.data(for: req),
           let http = response as? HTTPURLResponse,
           (200...299).contains(http.statusCode) {
            return http.statusCode == 202 ? nil : data
        }

        return await fallbackServer.handleMessage(frameData)
    }
}
