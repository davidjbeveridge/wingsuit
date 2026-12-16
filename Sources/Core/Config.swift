import CoreGraphics
import Foundation
import os

public enum WingsuitConfig {
    public static let bundleIdentifier = "com.wingsuit.app"
    public static let syntheticEventTag: Int64 = 0x57494E47 // "WING"
    public static let doubleEscWindowMs: Int = 600
    public static let extensionServerHost = "127.0.0.1"
    public static let extensionServerPort: UInt16 = 4190
    public static let defaultSystem1BaseURL = "http://127.0.0.1:8000/v1"
    public static let defaultSystem2BaseURL = "http://127.0.0.1:4096"
    public static let preflightBoundsTolerancePt: Double = 12.0

    public static var configRootDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/wingsuit", isDirectory: true)
    }

    public static var modesDirectory: URL {
        configRootDirectory.appendingPathComponent("modes", isDirectory: true)
    }

    public static var routinesDirectory: URL {
        configRootDirectory.appendingPathComponent("routines", isDirectory: true)
    }

    public static var hooksDirectory: URL {
        configRootDirectory.appendingPathComponent("hooks", isDirectory: true)
    }

    public static var mcpConfigFileURL: URL {
        configRootDirectory.appendingPathComponent("mcp.json", isDirectory: false)
    }

    public static var modelsDirectory: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport.appendingPathComponent("Wingsuit/models", isDirectory: true)
    }

    public static var transcriptFileURL: URL {
        configRootDirectory.appendingPathComponent("hex-transcript.jsonl", isDirectory: false)
    }

    public static var semanticCacheDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".cache/wingsuit/semantic-maps", isDirectory: true)
    }

    public static var tracesDirectory: URL {
        configRootDirectory.appendingPathComponent("traces", isDirectory: true)
    }

    public static func expandTilde(_ path: String) -> String {
        (path as NSString).expandingTildeInPath
    }
}

public struct RGBAValue: Sendable, Equatable, Codable {
    public let red: Double
    public let green: Double
    public let blue: Double
    public let alpha: Double

    public init(red: Double, green: Double, blue: Double, alpha: Double = 1.0) {
        self.red = red
        self.green = green
        self.blue = blue
        self.alpha = alpha
    }

    /// Parses `#RRGGBB`, `#RRGGBBAA`, or `rgba(r, g, b, a)`.
    public static func parse(_ raw: String) -> RGBAValue? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("#") {
            let hex = String(trimmed.dropFirst())
            guard hex.count == 6 || hex.count == 8, let value = UInt64(hex, radix: 16) else {
                return nil
            }
            if hex.count == 6 {
                let r = Double((value >> 16) & 0xFF) / 255.0
                let g = Double((value >> 8) & 0xFF) / 255.0
                let b = Double(value & 0xFF) / 255.0
                return RGBAValue(red: r, green: g, blue: b, alpha: 1.0)
            } else {
                let r = Double((value >> 24) & 0xFF) / 255.0
                let g = Double((value >> 16) & 0xFF) / 255.0
                let b = Double((value >> 8) & 0xFF) / 255.0
                let a = Double(value & 0xFF) / 255.0
                return RGBAValue(red: r, green: g, blue: b, alpha: a)
            }
        }
        if trimmed.lowercased().hasPrefix("rgba("), trimmed.hasSuffix(")") {
            let inner = trimmed.dropFirst(5).dropLast()
            let parts = inner.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == 4,
                  let r = Double(parts[0]),
                  let g = Double(parts[1]),
                  let b = Double(parts[2]),
                  let a = Double(parts[3]) else {
                return nil
            }
            return RGBAValue(red: r / 255.0, green: g / 255.0, blue: b / 255.0, alpha: a)
        }
        return nil
    }
}

public struct DesignTokens: Codable, Sendable, Equatable {
    public struct Colors: Codable, Sendable, Equatable {
        public struct Surface: Codable, Sendable, Equatable {
            public let pillBackground: String
            public let cardBackground: String
            public let borderHairline: String
            public let inputFill: String
        }

        public struct Accent: Codable, Sendable, Equatable {
            public let pilotCyan: String
            public let pilotCyanGlow: String
            public let yieldAmber: String
            public let yieldAmberGlow: String
            public let coachViolet: String
            public let annotationEmerald: String
            public let abortCrimson: String
        }

        public struct Text: Codable, Sendable, Equatable {
            public let primary: String
            public let secondary: String
            public let muted: String
        }

        public let surface: Surface
        public let accent: Accent
        public let text: Text
    }

    public struct TypographySpec: Codable, Sendable, Equatable {
        public let family: String
        public let sizePt: Double
        public let weight: String
        public let tracking: Double?
        public let lineHeight: Double?
    }

    public struct Typography: Codable, Sendable, Equatable {
        public let pillInput: TypographySpec
        public let modeBadge: TypographySpec
        public let overlayNodeTag: TypographySpec
        public let coachCardTitle: TypographySpec
        public let coachCardBody: TypographySpec
    }

    public struct Geometry: Codable, Sendable, Equatable {
        public struct FloatingPill: Codable, Sendable, Equatable {
            public let widthDefaultPt: Double
            public let widthCompactPt: Double
            public let heightPt: Double
            public let cornerRadiusPt: Double
            public let topScreenOffsetPt: Double
            public let shadowRadiusPt: Double
            public let shadowOpacity: Double
        }

        public struct SpatialOverlay: Codable, Sendable, Equatable {
            public let ringStrokeWidthPt: Double
            public let ringCornerRadiusPt: Double
            public let pulseDurationMs: Int
            public let defaultTtlSeconds: Double
        }

        public struct CoachCardGeometry: Codable, Sendable, Equatable {
            public let widthPt: Double
            public let maxHeightPt: Double
            public let cornerRadiusPt: Double
            public let paddingPt: Double
            public let screenEdgeMarginPt: Double
        }

        public let floatingPill: FloatingPill
        public let spatialOverlay: SpatialOverlay
        public let coachCard: CoachCardGeometry
    }

    public struct StateIndicator: Codable, Sendable, Equatable {
        public let dotColor: String
        public let label: String
    }

    public struct StateIndicators: Codable, Sendable, Equatable {
        public let idle: StateIndicator
        public let listening: StateIndicator
        public let speculating: StateIndicator
        public let executing: StateIndicator
        public let humanYield: StateIndicator
        public let escalatedSys2: StateIndicator
    }

    public let name: String
    public let version: String
    public let colors: Colors
    public let typography: Typography
    public let geometry: Geometry
    public let stateIndicators: StateIndicators

    public static let `default` = DesignTokens(
        name: "Wingsuit Visual System (macOS Tahoe Glass)",
        version: "1.0.0",
        colors: Colors(
            surface: .init(
                pillBackground: "rgba(15, 23, 42, 0.78)",
                cardBackground: "rgba(11, 15, 23, 0.86)",
                borderHairline: "rgba(255, 255, 255, 0.14)",
                inputFill: "rgba(255, 255, 255, 0.07)"
            ),
            accent: .init(
                pilotCyan: "#06B6D4",
                pilotCyanGlow: "rgba(6, 182, 212, 0.35)",
                yieldAmber: "#F59E0B",
                yieldAmberGlow: "rgba(245, 158, 11, 0.35)",
                coachViolet: "#8B5CF6",
                annotationEmerald: "#10B981",
                abortCrimson: "#EF4444"
            ),
            text: .init(
                primary: "#F8FAFC",
                secondary: "#94A3B8",
                muted: "#64748B"
            )
        ),
        typography: Typography(
            pillInput: .init(family: "SF Pro Text", sizePt: 13, weight: "Regular", tracking: nil, lineHeight: nil),
            modeBadge: .init(family: "SF Pro Rounded", sizePt: 11, weight: "Semibold", tracking: 0.4, lineHeight: nil),
            overlayNodeTag: .init(family: "SF Mono", sizePt: 10, weight: "Medium", tracking: nil, lineHeight: nil),
            coachCardTitle: .init(family: "SF Pro Display", sizePt: 12, weight: "Semibold", tracking: nil, lineHeight: nil),
            coachCardBody: .init(family: "SF Pro Text", sizePt: 11, weight: "Regular", tracking: nil, lineHeight: 14)
        ),
        geometry: Geometry(
            floatingPill: .init(
                widthDefaultPt: 540,
                widthCompactPt: 340,
                heightPt: 42,
                cornerRadiusPt: 21,
                topScreenOffsetPt: 12,
                shadowRadiusPt: 24,
                shadowOpacity: 0.45
            ),
            spatialOverlay: .init(
                ringStrokeWidthPt: 2.0,
                ringCornerRadiusPt: 8,
                pulseDurationMs: 1200,
                defaultTtlSeconds: 4.0
            ),
            coachCard: .init(
                widthPt: 300,
                maxHeightPt: 132,
                cornerRadiusPt: 13,
                paddingPt: 10,
                screenEdgeMarginPt: 14
            )
        ),
        stateIndicators: StateIndicators(
            idle: .init(dotColor: "#64748B", label: "STANDBY"),
            listening: .init(dotColor: "#06B6D4", label: "LISTENING"),
            speculating: .init(dotColor: "#38BDF8", label: "TRACKING"),
            executing: .init(dotColor: "#10B981", label: "ACTING"),
            humanYield: .init(dotColor: "#F59E0B", label: "YIELDED (YOU)"),
            escalatedSys2: .init(dotColor: "#8B5CF6", label: "PLANNING")
        )
    )

    public static func load() -> DesignTokens {
        let candidates: [URL?] = [
            Bundle.main.url(forResource: "design-tokens", withExtension: "json"),
            Bundle.main.resourceURL?.appendingPathComponent("design-tokens.json"),
            URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                .appendingPathComponent("Resources/design-tokens.json")
        ]
        for candidate in candidates.compactMap({ $0 }) {
            if let data = try? Data(contentsOf: candidate),
               let decoded = try? JSONDecoder().decode(DesignTokens.self, from: data) {
                return decoded
            }
        }
        return .default
    }

    public func indicator(for status: HUDStatus) -> StateIndicator {
        switch status {
        case .idle: return stateIndicators.idle
        case .listening: return stateIndicators.listening
        case .speculating: return stateIndicators.speculating
        case .executing: return stateIndicators.executing
        case .humanYield: return stateIndicators.humanYield
        case .escalatedSys2: return stateIndicators.escalatedSys2
        }
    }
}

public enum HUDStatus: String, Codable, Sendable, Equatable {
    case idle
    case listening
    case speculating
    case executing
    case humanYield
    case escalatedSys2
}

public enum ControlOwner: String, Codable, Sendable, Equatable {
    case idle
    case agent
    case human
}

public enum AudioChannel: String, Codable, Sendable, Equatable {
    case mic
    case systemAudio = "system_audio"
}

public enum UtteranceKind: String, Codable, Sendable, Equatable {
    case command
    case annotation
    case chat
    case wakeup
}

public enum DelimiterPhase: String, Codable, Sendable, Equatable {
    case idle
    case recordingAnnotation
    case recordingCommand
}

public enum JSONValue: Sendable, Equatable, Codable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case array([JSONValue])
    case object([String: JSONValue])
    case null

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let b = try? container.decode(Bool.self) {
            self = .bool(b)
        } else if let n = try? container.decode(Double.self) {
            self = .number(n)
        } else if let s = try? container.decode(String.self) {
            self = .string(s)
        } else if let arr = try? container.decode([JSONValue].self) {
            self = .array(arr)
        } else if let obj = try? container.decode([String: JSONValue].self) {
            self = .object(obj)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported JSON value")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let s): try container.encode(s)
        case .number(let n): try container.encode(n)
        case .bool(let b): try container.encode(b)
        case .array(let a): try container.encode(a)
        case .object(let o): try container.encode(o)
        case .null: try container.encodeNil()
        }
    }

    public var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    public var doubleValue: Double? {
        if case .number(let n) = self { return n }
        return nil
    }

    public var intValue: Int? {
        if case .number(let n) = self { return Int(n) }
        return nil
    }

    public var boolValue: Bool? {
        if case .bool(let b) = self { return b }
        return nil
    }

    public var arrayValue: [JSONValue]? {
        if case .array(let a) = self { return a }
        return nil
    }

    public var objectValue: [String: JSONValue]? {
        if case .object(let o) = self { return o }
        return nil
    }
}

public struct SemanticRect: Codable, Sendable, Equatable {
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public init(_ rect: CGRect) {
        self.x = rect.origin.x
        self.y = rect.origin.y
        self.width = rect.size.width
        self.height = rect.size.height
    }

    public var cgRect: CGRect {
        CGRect(x: x, y: y, width: width, height: height)
    }

    public var center: CGPoint {
        CGPoint(x: x + width / 2.0, y: y + height / 2.0)
    }

    public func matches(_ other: SemanticRect, tolerancePt: Double) -> Bool {
        abs(x - other.x) <= tolerancePt &&
            abs(y - other.y) <= tolerancePt &&
            abs(width - other.width) <= tolerancePt &&
            abs(height - other.height) <= tolerancePt
    }
}

public struct SemanticPoint: Codable, Sendable, Equatable {
    public let x: Double
    public let y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }

    public init(_ point: CGPoint) {
        self.x = point.x
        self.y = point.y
    }

    public var cgPoint: CGPoint {
        CGPoint(x: x, y: y)
    }
}

public struct SemanticNode: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let role: String
    public let subrole: String?
    public let title: String?
    public let label: String?
    public let value: String?
    public let identifier: String?
    public let enabled: Bool
    public let focused: Bool
    public let tabIndex: Int?
    public let bounds: SemanticRect
    public let normalizedBounds: SemanticRect

    public init(
        id: String,
        role: String,
        subrole: String? = nil,
        title: String? = nil,
        label: String? = nil,
        value: String? = nil,
        identifier: String? = nil,
        enabled: Bool = true,
        focused: Bool = false,
        tabIndex: Int? = nil,
        bounds: SemanticRect,
        normalizedBounds: SemanticRect
    ) {
        self.id = id
        self.role = role
        self.subrole = subrole
        self.title = title
        self.label = label
        self.value = value
        self.identifier = identifier
        self.enabled = enabled
        self.focused = focused
        self.tabIndex = tabIndex
        self.bounds = bounds
        self.normalizedBounds = normalizedBounds
    }

    public var displayName: String {
        for candidate in [title, label, value, identifier] {
            if let text = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                return text
            }
        }
        return role
    }
}

public struct MenuBarItemInfo: Codable, Sendable, Equatable {
    public let title: String
    public let path: String
    public let shortcut: String?

    public init(title: String, path: String, shortcut: String? = nil) {
        self.title = title
        self.path = path
        self.shortcut = shortcut
    }
}

public struct SemanticMap: Codable, Sendable, Equatable {
    public let timestamp: Date
    public let bundleId: String
    public let appName: String
    public let windowTitle: String?
    public let windowBounds: SemanticRect
    public let nodes: [SemanticNode]
    public let menuItems: [MenuBarItemInfo]

    public init(
        timestamp: Date = Date(),
        bundleId: String,
        appName: String,
        windowTitle: String? = nil,
        windowBounds: SemanticRect,
        nodes: [SemanticNode],
        menuItems: [MenuBarItemInfo] = []
    ) {
        self.timestamp = timestamp
        self.bundleId = bundleId
        self.appName = appName
        self.windowTitle = windowTitle
        self.windowBounds = windowBounds
        self.nodes = nodes
        self.menuItems = menuItems
    }

    enum CodingKeys: String, CodingKey {
        case timestamp
        case bundleId
        case appName
        case windowTitle
        case windowBounds
        case nodes
        case menuItems
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.timestamp = try c.decodeIfPresent(Date.self, forKey: .timestamp) ?? Date()
        self.bundleId = try c.decode(String.self, forKey: .bundleId)
        self.appName = try c.decode(String.self, forKey: .appName)
        self.windowTitle = try c.decodeIfPresent(String.self, forKey: .windowTitle)
        self.windowBounds = try c.decode(SemanticRect.self, forKey: .windowBounds)
        self.nodes = try c.decodeIfPresent([SemanticNode].self, forKey: .nodes) ?? []
        self.menuItems = try c.decodeIfPresent([MenuBarItemInfo].self, forKey: .menuItems) ?? []
    }

    public func node(id: String) -> SemanticNode? {
        nodes.first { $0.id == id }
    }
}

public struct ActionStep: Codable, Sendable, Equatable {
    public let tool: String
    public let nodeId: String?
    public let expectedBounds: SemanticRect?
    public let arguments: [String: JSONValue]
    public let isSpeculative: Bool

    enum CodingKeys: String, CodingKey {
        case tool
        case nodeId = "node_id"
        case expectedBounds = "expected_bounds"
        case arguments
        case isSpeculative = "is_speculative"
    }

    public init(
        tool: String,
        nodeId: String? = nil,
        expectedBounds: SemanticRect? = nil,
        arguments: [String: JSONValue] = [:],
        isSpeculative: Bool = false
    ) {
        self.tool = tool
        self.nodeId = nodeId
        self.expectedBounds = expectedBounds
        self.arguments = arguments
        self.isSpeculative = isSpeculative
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.tool = try c.decode(String.self, forKey: .tool)
        self.nodeId = try c.decodeIfPresent(String.self, forKey: .nodeId)
        self.expectedBounds = try c.decodeIfPresent(SemanticRect.self, forKey: .expectedBounds)
        self.arguments = try c.decodeIfPresent([String: JSONValue].self, forKey: .arguments) ?? [:]
        self.isSpeculative = try c.decodeIfPresent(Bool.self, forKey: .isSpeculative) ?? false
    }
}

public enum OverlayKind: String, Codable, Sendable, Equatable {
    case ring
    case box
    case callout
    case arrow
}

public struct OverlayItem: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let kind: OverlayKind
    public let nodeId: String?
    public let bounds: SemanticRect
    public let fromPoint: SemanticPoint?
    public let label: String?
    public let colorHex: String
    public let createdAt: Date
    public let ttlSeconds: Double

    public init(
        id: String = UUID().uuidString,
        kind: OverlayKind = .box,
        nodeId: String? = nil,
        bounds: SemanticRect,
        fromPoint: SemanticPoint? = nil,
        label: String? = nil,
        colorHex: String = "#06B6D4",
        createdAt: Date = Date(),
        ttlSeconds: Double = 4.0
    ) {
        self.id = id
        self.kind = kind
        self.nodeId = nodeId
        self.bounds = bounds
        self.fromPoint = fromPoint
        self.label = label
        self.colorHex = colorHex
        self.createdAt = createdAt
        self.ttlSeconds = ttlSeconds
    }
}

public struct CoachCard: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let title: String
    public let subtitle: String?
    public let bullets: [String]
    public let accentHex: String
    public let createdAt: Date
    public let ttlSeconds: Double

    public init(
        id: String = UUID().uuidString,
        title: String,
        subtitle: String? = nil,
        bullets: [String],
        accentHex: String = "#8B5CF6",
        createdAt: Date = Date(),
        ttlSeconds: Double = 4.5
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.bullets = bullets
        self.accentHex = accentHex
        self.createdAt = createdAt
        self.ttlSeconds = ttlSeconds
    }
}

public struct RegisteredTool: Codable, Sendable, Equatable, Identifiable {
    public var id: String { name }
    public let name: String
    public let description: String
    public let endpoint: String
    public let method: String
    public let parametersSchema: JSONValue?

    enum CodingKeys: String, CodingKey {
        case name
        case description
        case endpoint
        case method
        case parametersSchema = "parameters_schema"
    }

    public init(
        name: String,
        description: String = "",
        endpoint: String,
        method: String = "POST",
        parametersSchema: JSONValue? = nil
    ) {
        self.name = name
        self.description = description
        self.endpoint = endpoint
        self.method = method
        self.parametersSchema = parametersSchema
    }
}

public final class ExternalToolRegistry: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock<[String: RegisteredTool]>(initialState: [:])

    public init() {}

    public func register(_ tool: RegisteredTool) {
        lock.withLock { state in
            state[tool.name] = tool
        }
    }

    public func tool(named name: String) -> RegisteredTool? {
        lock.withLock { $0[name] }
    }

    public func allTools() -> [RegisteredTool] {
        lock.withLock { Array($0.values).sorted { $0.name < $1.name } }
    }
}

public struct UtteranceRecord: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let timestamp: Date
    public let channel: AudioChannel
    public let text: String
    public let kind: UtteranceKind
    public let isFinal: Bool

    public init(
        id: String = UUID().uuidString,
        timestamp: Date = Date(),
        channel: AudioChannel = .mic,
        text: String,
        kind: UtteranceKind,
        isFinal: Bool = true
    ) {
        self.id = id
        self.timestamp = timestamp
        self.channel = channel
        self.text = text
        self.kind = kind
        self.isFinal = isFinal
    }
}

public struct WingsuitStateSnapshot: Codable, Sendable, Equatable {
    public let activeModeId: String?
    public let availableModes: [String]
    public let hudStatus: HUDStatus
    public let controlOwner: ControlOwner
    public let visibleInScreenshare: Bool
    public let isListening: Bool
    public let feedbackMode: FeedbackMode
    public let semanticMap: SemanticMap?
    public let recentUtterances: [UtteranceRecord]
    public let registeredTools: [RegisteredTool]

    public init(
        activeModeId: String?,
        availableModes: [String],
        hudStatus: HUDStatus,
        controlOwner: ControlOwner,
        visibleInScreenshare: Bool,
        isListening: Bool = true,
        feedbackMode: FeedbackMode = .silentHUD,
        semanticMap: SemanticMap?,
        recentUtterances: [UtteranceRecord],
        registeredTools: [RegisteredTool]
    ) {
        self.activeModeId = activeModeId
        self.availableModes = availableModes
        self.hudStatus = hudStatus
        self.controlOwner = controlOwner
        self.visibleInScreenshare = visibleInScreenshare
        self.isListening = isListening
        self.feedbackMode = feedbackMode
        self.semanticMap = semanticMap
        self.recentUtterances = recentUtterances
        self.registeredTools = registeredTools
    }
}

/// Thread-safe shared state store for ExtensionServer `GET /v1/state` inspection and recent utterance ring buffer.
public final class RuntimeStateStore: @unchecked Sendable {
    private struct State: Sendable {
        var hudStatus: HUDStatus = .idle
        var controlOwner: ControlOwner = .idle
        var visibleInScreenshare: Bool = false
        var isListening: Bool = true
        var feedbackMode: FeedbackMode = .silentHUD
        var recentUtterances: [UtteranceRecord] = []
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())
    private let maxUtterances: Int

    public init(maxUtterances: Int = 25) {
        self.maxUtterances = maxUtterances
    }

    public func updateHUDStatus(_ status: HUDStatus) {
        lock.withLock { $0.hudStatus = status }
    }

    public func updateControlOwner(_ owner: ControlOwner) {
        lock.withLock { $0.controlOwner = owner }
    }

    public func updateScreenshareVisibility(_ visible: Bool) {
        lock.withLock { $0.visibleInScreenshare = visible }
    }

    public func updateListening(_ listening: Bool) {
        lock.withLock { $0.isListening = listening }
    }

    public func updateFeedbackMode(_ mode: FeedbackMode) {
        lock.withLock { $0.feedbackMode = mode }
    }

    public func currentFeedbackMode() -> FeedbackMode {
        lock.withLock { $0.feedbackMode }
    }

    public func isListening() -> Bool {
        lock.withLock { $0.isListening }
    }

    public func appendUtterance(_ record: UtteranceRecord) {
        lock.withLock { state in
            state.recentUtterances.append(record)
            if state.recentUtterances.count > maxUtterances {
                state.recentUtterances.removeFirst(state.recentUtterances.count - maxUtterances)
            }
        }
    }

    public func snapshot(
        activeModeId: String?,
        availableModes: [String],
        semanticMap: SemanticMap?,
        registeredTools: [RegisteredTool]
    ) -> WingsuitStateSnapshot {
        lock.withLock { state in
            WingsuitStateSnapshot(
                activeModeId: activeModeId,
                availableModes: availableModes,
                hudStatus: state.hudStatus,
                controlOwner: state.controlOwner,
                visibleInScreenshare: state.visibleInScreenshare,
                isListening: state.isListening,
                feedbackMode: state.feedbackMode,
                semanticMap: semanticMap,
                recentUtterances: state.recentUtterances,
                registeredTools: registeredTools
            )
        }
    }
}
