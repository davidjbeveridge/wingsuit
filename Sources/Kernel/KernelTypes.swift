import CoreGraphics
import Foundation
import WingsuitCore

// MARK: - Normalized 0..1000 Coordinate Space

public struct NormalizedPoint: Codable, Sendable, Equatable, Hashable {
    public let x: Int
    public let y: Int

    public init(x: Int, y: Int) {
        self.x = max(0, min(1000, x))
        self.y = max(0, min(1000, y))
    }
}

public struct NormalizedRect: Codable, Sendable, Equatable, Hashable {
    public let x: Int
    public let y: Int
    public let width: Int
    public let height: Int

    public init(x: Int, y: Int, width: Int, height: Int) {
        self.x = max(0, min(1000, x))
        self.y = max(0, min(1000, y))
        self.width = max(0, min(1000 - self.x, width))
        self.height = max(0, min(1000 - self.y, height))
    }

    public var center: NormalizedPoint {
        NormalizedPoint(x: x + width / 2, y: y + height / 2)
    }

    public func contains(_ point: NormalizedPoint, tolerance: Int = 15) -> Bool {
        point.x >= (x - tolerance) &&
        point.x <= (x + width + tolerance) &&
        point.y >= (y - tolerance) &&
        point.y <= (y + height + tolerance)
    }
}

public enum CoordinateSpaceMapper {
    public static func toNormalized(point: CGPoint, in referenceBounds: SemanticRect) -> NormalizedPoint {
        let w = max(1.0, referenceBounds.width)
        let h = max(1.0, referenceBounds.height)
        let nx = Int((((point.x - referenceBounds.x) * 1000.0) / w).rounded())
        let ny = Int((((point.y - referenceBounds.y) * 1000.0) / h).rounded())
        return NormalizedPoint(x: nx, y: ny)
    }

    public static func toNormalized(rect: SemanticRect, in referenceBounds: SemanticRect) -> NormalizedRect {
        let w = max(1.0, referenceBounds.width)
        let h = max(1.0, referenceBounds.height)
        let nx = Int((((rect.x - referenceBounds.x) * 1000.0) / w).rounded())
        let ny = Int((((rect.y - referenceBounds.y) * 1000.0) / h).rounded())
        let nw = Int(((rect.width * 1000.0) / w).rounded())
        let nh = Int(((rect.height * 1000.0) / h).rounded())
        return NormalizedRect(x: nx, y: ny, width: max(1, nw), height: max(1, nh))
    }

    public static func toScreenPoint(_ point: NormalizedPoint, in referenceBounds: SemanticRect) -> CGPoint {
        let w = max(1.0, referenceBounds.width)
        let h = max(1.0, referenceBounds.height)
        let sx = referenceBounds.x + (Double(point.x) * w / 1000.0)
        let sy = referenceBounds.y + (Double(point.y) * h / 1000.0)
        return CGPoint(x: sx, y: sy)
    }

    public static func toScreenRect(_ rect: NormalizedRect, in referenceBounds: SemanticRect) -> SemanticRect {
        let w = max(1.0, referenceBounds.width)
        let h = max(1.0, referenceBounds.height)
        return SemanticRect(
            x: referenceBounds.x + (Double(rect.x) * w / 1000.0),
            y: referenceBounds.y + (Double(rect.y) * h / 1000.0),
            width: Double(max(1, rect.width)) * w / 1000.0,
            height: Double(max(1, rect.height)) * h / 1000.0
        )
    }

    /// Maps normalized `0..1000` coordinates to physical pixels inside a captured frame (handling Retina 2x automatically).
    public static func toPixelPoint(_ point: NormalizedPoint, pixelWidth: Int, pixelHeight: Int) -> CGPoint {
        let pw = Double(max(1, pixelWidth - 1))
        let ph = Double(max(1, pixelHeight - 1))
        let px = (Double(point.x) * pw / 1000.0).rounded()
        let py = (Double(point.y) * ph / 1000.0).rounded()
        return CGPoint(x: max(0, min(pw, px)), y: max(0, min(ph, py)))
    }
}

// MARK: - Layer 1: Input

public enum InputSource: String, Codable, Sendable, Equatable {
    case voicePartial = "voice_partial"
    case voiceFinal = "voice_final"
    case inlineText = "inline_text"
    case slashCommand = "slash_command"
    case appIntent = "app_intent"
}

public struct InputPacket: Sendable, Equatable, Identifiable {
    public let id: UUID
    public let timestamp: Date
    public let source: InputSource
    public let channel: AudioChannel
    public let transcript: String
    public let rawAudioPCM: Data?
    public let delimiterKind: UtteranceKind
    public let isConversationalFollowUp: Bool
    public let metadata: [String: JSONValue]

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        source: InputSource,
        channel: AudioChannel = .mic,
        transcript: String,
        rawAudioPCM: Data? = nil,
        delimiterKind: UtteranceKind = .command,
        isConversationalFollowUp: Bool = false,
        metadata: [String: JSONValue] = [:]
    ) {
        self.id = id
        self.timestamp = timestamp
        self.source = source
        self.channel = channel
        self.transcript = transcript
        self.rawAudioPCM = rawAudioPCM
        self.delimiterKind = delimiterKind
        self.isConversationalFollowUp = isConversationalFollowUp
        self.metadata = metadata
    }
}

public struct UserGoal: Sendable, Equatable {
    public let packet: InputPacket
    public let startedAt: Date
    public let activeModeId: String
    public let conversationHistory: [UtteranceRecord]

    public init(
        packet: InputPacket,
        startedAt: Date = Date(),
        activeModeId: String = "auto",
        conversationHistory: [UtteranceRecord] = []
    ) {
        self.packet = packet
        self.startedAt = startedAt
        self.activeModeId = activeModeId
        self.conversationHistory = conversationHistory
    }
}

// MARK: - Layer 2: World State & Capabilities

public struct NormalizedNode: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let role: String
    public let name: String
    public let normalizedRect: NormalizedRect
    public let screenBounds: SemanticRect
    public let isButton: Bool
    public let focused: Bool
    public let tabIndex: Int?
    public let isOCR: Bool

    public init(
        id: String,
        role: String,
        name: String,
        normalizedRect: NormalizedRect,
        screenBounds: SemanticRect,
        isButton: Bool,
        focused: Bool,
        tabIndex: Int? = nil,
        isOCR: Bool = false
    ) {
        self.id = id
        self.role = role
        self.name = name
        self.normalizedRect = normalizedRect
        self.screenBounds = screenBounds
        self.isButton = isButton
        self.focused = focused
        self.tabIndex = tabIndex
        self.isOCR = isOCR
    }
}

public struct WorldState: Sendable, Equatable {
    public let capturedAt: Date
    public let frontmostApp: RunningAppInfo?
    public let windowTitle: String?
    public let windowBounds: SemanticRect
    public let activeURL: String?
    public let selectedText: String?
    public let normalizedNodes: [NormalizedNode]
    public let menuItems: [MenuBarItemInfo]
    public let latestFrameJPEG: Data?
    public let frameRingBuffer: [Data]
    public let runningApps: [RunningAppInfo]
    public let defaultBrowserName: String?
    public let stateHash: String

    public init(
        capturedAt: Date = Date(),
        frontmostApp: RunningAppInfo? = nil,
        windowTitle: String? = nil,
        windowBounds: SemanticRect = SemanticRect(x: 0, y: 0, width: 1440, height: 900),
        activeURL: String? = nil,
        selectedText: String? = nil,
        normalizedNodes: [NormalizedNode] = [],
        menuItems: [MenuBarItemInfo] = [],
        latestFrameJPEG: Data? = nil,
        frameRingBuffer: [Data] = [],
        runningApps: [RunningAppInfo] = [],
        defaultBrowserName: String? = nil,
        stateHash: String = ""
    ) {
        self.capturedAt = capturedAt
        self.frontmostApp = frontmostApp
        self.windowTitle = windowTitle
        self.windowBounds = windowBounds
        self.activeURL = activeURL
        self.selectedText = selectedText
        self.normalizedNodes = normalizedNodes
        self.menuItems = menuItems
        self.latestFrameJPEG = latestFrameJPEG
        self.frameRingBuffer = frameRingBuffer
        self.runningApps = runningApps
        self.defaultBrowserName = defaultBrowserName
        self.stateHash = stateHash
    }

    public func node(id: String) -> NormalizedNode? {
        normalizedNodes.first { $0.id == id }
    }

    public func nearestButton(to point: NormalizedPoint, maxDistance: Int = 20) -> NormalizedNode? {
        normalizedNodes
            .filter { $0.isButton && !$0.isOCR }
            .first { $0.normalizedRect.contains(point, tolerance: maxDistance) }
    }
}

public enum CapabilityKind: String, Codable, Sendable, CaseIterable {
    case osNative = "os_native"
    case appBridge = "app_bridge"
    case mcpTool = "mcp_tool"
    case localAgent = "local_agent"
    case routine = "routine"
    case guiControl = "gui_control"
}

public struct CapabilityDescriptor: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let kind: CapabilityKind
    public let title: String
    public let summary: String
    public let leverageRank: Int

    public init(id: String, kind: CapabilityKind, title: String, summary: String, leverageRank: Int) {
        self.id = id
        self.kind = kind
        self.title = title
        self.summary = summary
        self.leverageRank = leverageRank
    }
}

public struct CapabilityCatalog: Sendable, Equatable {
    public let descriptors: [CapabilityDescriptor]
    public let routines: [RoutineManifest]
    public let localAgents: [ProviderProfile]
    public let externalTools: [RegisteredTool]

    public init(
        descriptors: [CapabilityDescriptor] = [],
        routines: [RoutineManifest] = [],
        localAgents: [ProviderProfile] = [],
        externalTools: [RegisteredTool] = []
    ) {
        self.descriptors = descriptors
        self.routines = routines
        self.localAgents = localAgents
        self.externalTools = externalTools
    }

    public func promptSummary() -> String {
        let grouped = descriptors.sorted { $0.leverageRank < $1.leverageRank }.prefix(30).map {
            "[\($0.kind.rawValue)] \($0.id): \($0.summary)"
        }
        return grouped.joined(separator: "\n")
    }
}

// MARK: - Layer 3, 4, 5 Directives, Outcomes & Engine Seam

public enum ActionRisk: String, Codable, Sendable, Equatable {
    case zeroRisk = "zero_risk"
    case reversible = "reversible"
    case destructive = "destructive"
}

public struct ActionCommand: Codable, Sendable, Equatable {
    public let tool: String
    public let nodeId: String?
    public let normalizedPoint: NormalizedPoint?
    public let arguments: [String: JSONValue]

    public init(
        tool: String,
        nodeId: String? = nil,
        normalizedPoint: NormalizedPoint? = nil,
        arguments: [String: JSONValue] = [:]
    ) {
        self.tool = tool
        self.nodeId = nodeId
        self.normalizedPoint = normalizedPoint
        self.arguments = arguments
    }

    public var mutatesState: Bool {
        let readOnly: Set<String> = [
            "hud.highlight_node", "hud.draw_callout", "hud.render_card",
            "hud.clear", "ui.hover", "calendar.next_event", "clipboard.read"
        ]
        return !readOnly.contains(tool)
    }
}

public struct PostCondition: Codable, Sendable, Equatable {
    public let expectedAppName: String?
    public let expectedWindowTitleSubstring: String?
    public let expectScreenChange: Bool

    public init(
        expectedAppName: String? = nil,
        expectedWindowTitleSubstring: String? = nil,
        expectScreenChange: Bool = true
    ) {
        self.expectedAppName = expectedAppName
        self.expectedWindowTitleSubstring = expectedWindowTitleSubstring
        self.expectScreenChange = expectScreenChange
    }
}

public struct SpeculativeHint: Sendable, Equatable {
    public let previewText: String
    public let nodeId: String?
    public let normalizedRect: NormalizedRect?
    public let colorHex: String

    public init(
        previewText: String,
        nodeId: String? = nil,
        normalizedRect: NormalizedRect? = nil,
        colorHex: String = "#06B6D4"
    ) {
        self.previewText = previewText
        self.nodeId = nodeId
        self.normalizedRect = normalizedRect
        self.colorHex = colorHex
    }
}

public struct HUDResponse: Sendable, Equatable {
    public let title: String
    public let bullets: [String]
    public let spokenSummary: String?
    public let accentHex: String
    public let ttlSeconds: Double

    public init(
        title: String,
        bullets: [String],
        spokenSummary: String? = nil,
        accentHex: String = "#8B5CF6",
        ttlSeconds: Double = 4.5
    ) {
        self.title = title
        self.bullets = bullets
        self.spokenSummary = spokenSummary
        self.accentHex = accentHex
        self.ttlSeconds = ttlSeconds
    }
}

public enum EngineDirective: Sendable, Equatable {
    case ignore
    case act(batch: [ActionCommand], risk: ActionRisk, expectation: PostCondition?)
    case dispatchAgent(agentId: String, prompt: String)
    case respond(HUDResponse)
    case askUser(prompt: String)
    case done(summary: String?)
}

public enum VerificationVerdict: Sendable, Equatable {
    case verified(summary: String)
    case noVisibleChange(detail: String)
    case diverged(detail: String)
    case targetMoved(detail: String)
    case requiresConfirmation(detail: String)
    case yieldedToHuman
    case blocked(reason: String)
    case breakerTripped(reason: String)

    public var isTerminalStop: Bool {
        switch self {
        case .requiresConfirmation, .yieldedToHuman, .blocked, .breakerTripped:
            return true
        case .verified, .noVisibleChange, .diverged, .targetMoved:
            return false
        }
    }
}

public struct StepOutcome: Sendable, Equatable {
    public let stepIndex: Int
    public let commands: [ActionCommand]
    public let verdict: VerificationVerdict
    public let timestamp: Date

    public init(
        stepIndex: Int,
        commands: [ActionCommand],
        verdict: VerificationVerdict,
        timestamp: Date = Date()
    ) {
        self.stepIndex = stepIndex
        self.commands = commands
        self.verdict = verdict
        self.timestamp = timestamp
    }
}

public protocol CognitiveEngine: Sendable {
    var id: String { get }

    func speculate(partial: InputPacket, world: WorldState) async -> SpeculativeHint?

    func nextDirective(
        goal: UserGoal,
        world: WorldState,
        capabilities: CapabilityCatalog,
        history: [StepOutcome]
    ) async -> EngineDirective
}

// MARK: - Layer 6: Thin Composable Workspace Profiles

public struct WorkspaceProfile: Sendable, Equatable {
    public let id: WorkspaceProfileChoice
    public let name: String
    public let description: String
    public let allowsGUIActuation: Bool
    public let visibleInScreenshare: Bool
    public let requireDelimiters: Bool
    public let dualChannelAudio: Bool
    public let defaultFeedbackMode: FeedbackMode
    public let allowedCapabilities: Set<CapabilityKind>
    public let accentHex: String

    public static func preset(for choice: WorkspaceProfileChoice) -> WorkspaceProfile {
        switch choice {
        case .desktopPilot:
            return WorkspaceProfile(
                id: .desktopPilot,
                name: "Desktop Pilot",
                description: "Always-on multimodal control with Predictive Paint and capability-first execution.",
                allowsGUIActuation: true,
                visibleInScreenshare: true,
                requireDelimiters: false,
                dualChannelAudio: false,
                defaultFeedbackMode: .silentHUD,
                allowedCapabilities: Set(CapabilityKind.allCases),
                accentHex: "#06B6D4"
            )
        case .devAnnotation:
            return WorkspaceProfile(
                id: .devAnnotation,
                name: "Dev Annotation",
                description: "Delimiter-gated screen annotation bundles routed cleanly to local coding agents.",
                allowsGUIActuation: false,
                visibleInScreenshare: true,
                requireDelimiters: true,
                dualChannelAudio: false,
                defaultFeedbackMode: .spokenSummary,
                allowedCapabilities: [.localAgent, .mcpTool, .routine, .osNative],
                accentHex: "#10B981"
            )
        case .liveCallCoach:
            return WorkspaceProfile(
                id: .liveCallCoach,
                name: "Live Call Coach",
                description: "Read-only dual-channel call listener rendering screen-share-hidden coaching cards.",
                allowsGUIActuation: false,
                visibleInScreenshare: false,
                requireDelimiters: false,
                dualChannelAudio: true,
                defaultFeedbackMode: .silentHUD,
                allowedCapabilities: [.routine, .mcpTool],
                accentHex: "#8B5CF6"
            )
        case .meetingTranscription:
            return WorkspaceProfile(
                id: .meetingTranscription,
                name: "Meeting Transcription",
                description: "Read-only dual-channel transcript capture with local/MCP export.",
                allowsGUIActuation: false,
                visibleInScreenshare: false,
                requireDelimiters: false,
                dualChannelAudio: true,
                defaultFeedbackMode: .silentHUD,
                allowedCapabilities: [.mcpTool, .routine],
                accentHex: "#3B82F6"
            )
        }
    }
}
