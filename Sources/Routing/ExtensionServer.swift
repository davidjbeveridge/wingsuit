import Foundation
import Network
import os
import WingsuitArbitration
import WingsuitCore
import WingsuitSensors

private struct ActivateModeRequest: Decodable {
    let modeId: String

    enum CodingKeys: String, CodingKey {
        case modeId = "mode_id"
    }
}

private struct UpsertModeRequest: Decodable {
    let id: String?
    let yaml: String
}

private struct OverlayPushRequest: Decodable {
    let kind: OverlayKind?
    let nodeId: String?
    let bounds: SemanticRect?
    let label: String?
    let colorHex: String?
    let ttlSeconds: Double?
    let clear: Bool?
    let card: CoachCard?

    enum CodingKeys: String, CodingKey {
        case kind
        case nodeId = "node_id"
        case bounds
        case label
        case colorHex = "color_hex"
        case ttlSeconds = "ttl_seconds"
        case clear
        case card
    }
}

private struct JSONRPCRequest: Decodable {
    let jsonrpc: String?
    let id: JSONValue?
    let method: String
    let params: JSONValue?
}

private struct JSONRPCResponse: Encodable {
    let jsonrpc = "2.0"
    let id: JSONValue?
    let result: JSONValue?
    let error: JSONRPCErrorObject?
}

private struct JSONRPCErrorObject: Encodable {
    let code: Int
    let message: String
}

private struct HTTPRequest {
    let method: String
    let path: String
    let headers: [String: String]
    let body: Data
}

/// Local HTTP + JSON-RPC 2.0 control server bound to `127.0.0.1:4190`.
public final class ExtensionServer: @unchecked Sendable {
    private let port: UInt16
    private let modeManager: ModeManager
    private let eventBus: EventBus
    private let stateStore: RuntimeStateStore
    private let semanticMapEngine: SemanticMapEngine
    private let toolRegistry: ExternalToolRegistry
    private let mcpServer: MCPServer?

    private struct ListenerState: @unchecked Sendable {
        var listener: NWListener?
    }

    private struct ListenerBox: @unchecked Sendable {
        let listener: NWListener?
    }

    private let listenerQueue = DispatchQueue(label: "com.wingsuit.extension-server", qos: .utility)
    private let listenerLock = OSAllocatedUnfairLock<ListenerState>(initialState: ListenerState())

    public init(
        port: UInt16 = WingsuitConfig.extensionServerPort,
        modeManager: ModeManager,
        eventBus: EventBus,
        stateStore: RuntimeStateStore,
        semanticMapEngine: SemanticMapEngine,
        toolRegistry: ExternalToolRegistry,
        mcpServer: MCPServer? = nil
    ) {
        self.port = port
        self.modeManager = modeManager
        self.eventBus = eventBus
        self.stateStore = stateStore
        self.semanticMapEngine = semanticMapEngine
        self.toolRegistry = toolRegistry
        self.mcpServer = mcpServer
    }

    deinit {
        stop()
    }

    public func start() throws {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(
            host: NWEndpoint.Host(WingsuitConfig.extensionServerHost),
            port: NWEndpoint.Port(rawValue: port) ?? .any
        )

        let listener = try NWListener(using: params)
        listener.newConnectionHandler = { [weak self] connection in
            self?.handleConnection(connection)
        }
        listener.start(queue: listenerQueue)
        let previous = listenerLock.withLock { state -> ListenerBox in
            let old = state.listener
            state.listener = listener
            return ListenerBox(listener: old)
        }
        previous.listener?.cancel()
    }

    public func stop() {
        let box = listenerLock.withLock { state -> ListenerBox in
            let old = state.listener
            state.listener = nil
            return ListenerBox(listener: old)
        }
        box.listener?.cancel()
    }

    private func handleConnection(_ connection: NWConnection) {
        connection.start(queue: listenerQueue)
        receiveLoop(connection: connection, buffer: Data())
    }

    private func receiveLoop(connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else {
                connection.cancel()
                return
            }
            var accumulated = buffer
            if let data {
                accumulated.append(data)
            }

            if let parsed = self.parseHTTPRequest(from: accumulated) {
                if parsed.method == "POST", parsed.path == "/mcp", let mcpServer = self.mcpServer {
                    Task {
                        if let replyData = await mcpServer.handleMessage(parsed.body) {
                            self.sendHTTPResponse(connection: connection, status: 200, body: replyData)
                        } else {
                            self.sendHTTPResponse(connection: connection, status: 202, body: Data())
                        }
                    }
                    return
                }
                let (status, responseData) = self.route(request: parsed)
                self.sendHTTPResponse(connection: connection, status: status, body: responseData)
                return
            }

            if isComplete || error != nil {
                connection.cancel()
                return
            }

            self.receiveLoop(connection: connection, buffer: accumulated)
        }
    }

    private func parseHTTPRequest(from data: Data) -> HTTPRequest? {
        let separator = Data("\r\n\r\n".utf8)
        guard let headerRange = data.range(of: separator) else { return nil }
        guard let headerString = String(data: data[..<headerRange.lowerBound], encoding: .utf8) else { return nil }

        let lines = headerString.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return nil }
        let parts = requestLine.split(separator: " ", maxSplits: 2).map(String.init)
        guard parts.count >= 2 else { return nil }

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[key] = value
            }
        }

        let contentLength = Int(headers["content-length"] ?? "0") ?? 0
        let bodyStart = headerRange.upperBound
        let availableBodyBytes = data.count - bodyStart
        guard availableBodyBytes >= contentLength else {
            return nil
        }

        let body = data.subdata(in: bodyStart..<(bodyStart + contentLength))
        let rawPath = parts[1].split(separator: "?").first.map(String.init) ?? parts[1]
        return HTTPRequest(method: parts[0].uppercased(), path: rawPath, headers: headers, body: body)
    }

    private func route(request: HTTPRequest) -> (Int, Data) {
        switch (request.method, request.path) {
        case ("GET", "/v1/state"):
            return handleGetState()
        case ("POST", "/v1/mode/activate"):
            return handleActivateMode(body: request.body)
        case ("POST", "/v1/modes/upsert"):
            return handleUpsertMode(body: request.body)
        case ("POST", "/v1/hud/overlay"):
            return handleOverlayPush(body: request.body)
        case ("POST", "/v1/tools/register"):
            return handleRegisterTool(body: request.body)
        case ("POST", "/"), ("POST", "/rpc"):
            return handleJSONRPC(body: request.body)
        default:
            return jsonError(404, message: "Not found: \(request.method) \(request.path)")
        }
    }

    private func handleGetState() -> (Int, Data) {
        let active = modeManager.activeMode()
        let snapshot = stateStore.snapshot(
            activeModeId: active?.id,
            availableModes: modeManager.allModes().map(\.id),
            semanticMap: semanticMapEngine.latestEffectiveMap(),
            registeredTools: toolRegistry.allTools()
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(snapshot) else {
            return jsonError(500, message: "Failed to encode state")
        }
        return (200, data)
    }

    private func handleActivateMode(body: Data) -> (Int, Data) {
        guard let req = try? JSONDecoder().decode(ActivateModeRequest.self, from: body) else {
            return jsonError(400, message: "Expected JSON {\"mode_id\": \"...\"}")
        }
        do {
            let mode = try modeManager.activateMode(id: req.modeId)
            return jsonSuccess(["ok": .bool(true), "active_mode": .string(mode.id)])
        } catch {
            return jsonError(404, message: error.localizedDescription)
        }
    }

    private func handleUpsertMode(body: Data) -> (Int, Data) {
        guard let req = try? JSONDecoder().decode(UpsertModeRequest.self, from: body) else {
            return jsonError(400, message: "Expected JSON {\"id\": \"...\", \"yaml\": \"...\"}")
        }
        do {
            let mode = try modeManager.upsertModeYAML(id: req.id, yaml: req.yaml)
            return jsonSuccess(["ok": .bool(true), "id": .string(mode.id)])
        } catch {
            return jsonError(400, message: error.localizedDescription)
        }
    }

    private func handleOverlayPush(body: Data) -> (Int, Data) {
        guard let req = try? JSONDecoder().decode(OverlayPushRequest.self, from: body) else {
            return jsonError(400, message: "Invalid overlay payload")
        }
        if req.clear == true {
            eventBus.publish(.hudClear)
        }
        if let card = req.card {
            eventBus.publish(.coachCardPush(card))
        }
        if let bounds = req.bounds {
            let item = OverlayItem(
                kind: req.kind ?? .box,
                nodeId: req.nodeId,
                bounds: bounds,
                label: req.label,
                colorHex: req.colorHex ?? "#06B6D4",
                ttlSeconds: req.ttlSeconds ?? 4.0
            )
            eventBus.publish(.overlayPush(item))
        }
        return jsonSuccess(["ok": .bool(true)])
    }

    private func handleRegisterTool(body: Data) -> (Int, Data) {
        guard let tool = try? JSONDecoder().decode(RegisteredTool.self, from: body), !tool.name.isEmpty else {
            return jsonError(400, message: "Expected RegisteredTool JSON")
        }
        toolRegistry.register(tool)
        return jsonSuccess(["ok": .bool(true), "tool": .string(tool.name)])
    }

    private func handleJSONRPC(body: Data) -> (Int, Data) {
        guard let rpc = try? JSONDecoder().decode(JSONRPCRequest.self, from: body) else {
            return encodeRPC(JSONRPCResponse(id: nil, result: nil, error: .init(code: -32700, message: "Parse error")), status: 400)
        }

        let paramsData = (try? JSONEncoder().encode(rpc.params ?? .object([:]))) ?? Data("{}".utf8)
        let (status, payload): (Int, Data)

        switch rpc.method {
        case "mode.activate":
            (status, payload) = handleActivateMode(body: paramsData)
        case "modes.upsert":
            (status, payload) = handleUpsertMode(body: paramsData)
        case "hud.overlay":
            (status, payload) = handleOverlayPush(body: paramsData)
        case "tools.register":
            (status, payload) = handleRegisterTool(body: paramsData)
        case "state.get":
            (status, payload) = handleGetState()
        default:
            return encodeRPC(JSONRPCResponse(id: rpc.id, result: nil, error: .init(code: -32601, message: "Method not found: \(rpc.method)")), status: 404)
        }

        if (200...299).contains(status),
           let decoded = try? JSONDecoder().decode(JSONValue.self, from: payload) {
            return encodeRPC(JSONRPCResponse(id: rpc.id, result: decoded, error: nil), status: 200)
        }
        let errText = String(data: payload, encoding: .utf8) ?? "Internal error"
        return encodeRPC(JSONRPCResponse(id: rpc.id, result: nil, error: .init(code: -32000, message: errText)), status: status)
    }

    private func encodeRPC(_ response: JSONRPCResponse, status: Int) -> (Int, Data) {
        let data = (try? JSONEncoder().encode(response)) ?? Data()
        return (status, data)
    }

    private func jsonSuccess(_ object: [String: JSONValue]) -> (Int, Data) {
        let data = (try? JSONEncoder().encode(object)) ?? Data("{\"ok\":true}".utf8)
        return (200, data)
    }

    private func jsonError(_ status: Int, message: String) -> (Int, Data) {
        let payload: [String: JSONValue] = ["ok": .bool(false), "error": .string(message)]
        let data = (try? JSONEncoder().encode(payload)) ?? Data("{\"ok\":false}".utf8)
        return (status, data)
    }

    private func sendHTTPResponse(connection: NWConnection, status: Int, body: Data) {
        let reason: String
        switch status {
        case 200: reason = "OK"
        case 202: reason = "Accepted"
        case 400: reason = "Bad Request"
        case 404: reason = "Not Found"
        default: reason = "Internal Server Error"
        }

        let header = "HTTP/1.1 \(status) \(reason)\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        var responseData = Data(header.utf8)
        responseData.append(body)

        connection.send(content: responseData, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }
}
