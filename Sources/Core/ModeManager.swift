@preconcurrency import Dispatch
import Foundation
import os
import Yams

public enum TriggerType: String, Codable, Sendable, Equatable {
    case hybridVadOrDelimiter = "hybrid_vad_or_delimiter"
    case explicitDelimiters = "explicit_delimiters"
    case continuousWithWakeOrHotkey = "continuous_with_wake_or_hotkey"
}

public struct DelimiterConfig: Codable, Sendable, Equatable {
    public let start: String?
    public let end: String?
    public let abort: String?
    public let annotationStart: String?
    public let annotationEnd: String?
    public let commandStart: String?
    public let commandEnd: String?

    enum CodingKeys: String, CodingKey {
        case start
        case end
        case abort
        case annotationStart = "annotation_start"
        case annotationEnd = "annotation_end"
        case commandStart = "command_start"
        case commandEnd = "command_end"
    }

    public init(
        start: String? = nil,
        end: String? = nil,
        abort: String? = nil,
        annotationStart: String? = nil,
        annotationEnd: String? = nil,
        commandStart: String? = nil,
        commandEnd: String? = nil
    ) {
        self.start = start
        self.end = end
        self.abort = abort
        self.annotationStart = annotationStart
        self.annotationEnd = annotationEnd
        self.commandStart = commandStart
        self.commandEnd = commandEnd
    }

    public var effectiveCommandStart: String { commandStart ?? start ?? "command" }
    public var effectiveCommandEnd: String { commandEnd ?? end ?? "end command" }
    public var effectiveAnnotationStart: String { annotationStart ?? "annotation" }
    public var effectiveAnnotationEnd: String { annotationEnd ?? "end annotation" }
    public var effectiveAbort: String { abort ?? "stop now" }
}

public struct SpeculativeExecutionConfig: Codable, Sendable, Equatable {
    public let enabled: Bool
    public let partialDebounceMs: Int
    public let allowedSpeculativeTools: [String]

    enum CodingKeys: String, CodingKey {
        case enabled
        case partialDebounceMs = "partial_debounce_ms"
        case allowedSpeculativeTools = "allowed_speculative_tools"
    }

    public init(
        enabled: Bool = false,
        partialDebounceMs: Int = 250,
        allowedSpeculativeTools: [String] = []
    ) {
        self.enabled = enabled
        self.partialDebounceMs = partialDebounceMs
        self.allowedSpeculativeTools = allowedSpeculativeTools
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        self.partialDebounceMs = try c.decodeIfPresent(Int.self, forKey: .partialDebounceMs) ?? 250
        self.allowedSpeculativeTools = try c.decodeIfPresent([String].self, forKey: .allowedSpeculativeTools) ?? []
    }
}

public struct TriggerConfig: Codable, Sendable, Equatable {
    public let type: TriggerType
    public let hotkey: String?
    public let toggleInputHotkey: String?
    public let abortHotkey: String?
    public let wakePhrases: [String]?
    public let delimiters: DelimiterConfig?
    public let speculativeExecution: SpeculativeExecutionConfig?

    enum CodingKeys: String, CodingKey {
        case type
        case hotkey
        case toggleInputHotkey = "toggle_input_hotkey"
        case abortHotkey = "abort_hotkey"
        case wakePhrases = "wake_phrases"
        case delimiters
        case speculativeExecution = "speculative_execution"
    }

    public init(
        type: TriggerType,
        hotkey: String? = nil,
        toggleInputHotkey: String? = nil,
        abortHotkey: String? = nil,
        wakePhrases: [String]? = nil,
        delimiters: DelimiterConfig? = nil,
        speculativeExecution: SpeculativeExecutionConfig? = nil
    ) {
        self.type = type
        self.hotkey = hotkey
        self.toggleInputHotkey = toggleInputHotkey
        self.abortHotkey = abortHotkey
        self.wakePhrases = wakePhrases
        self.delimiters = delimiters
        self.speculativeExecution = speculativeExecution
    }
}

public struct AudioSensorConfig: Codable, Sendable, Equatable {
    public let sources: [String]
    public let provider: String
    public let diarizeChannels: Bool?

    enum CodingKeys: String, CodingKey {
        case sources
        case provider
        case diarizeChannels = "diarize_channels"
    }

    public init(sources: [String] = ["mic"], provider: String = "hex_stream", diarizeChannels: Bool? = nil) {
        self.sources = sources
        self.provider = provider
        self.diarizeChannels = diarizeChannels
    }
}

public enum VisionMode: String, Codable, Sendable, Equatable {
    case dirtyRectStream = "dirty_rect_stream"
    case onDelimiterStart = "on_delimiter_start"
    case onDemand = "on_demand"
    case off
}

public struct AXTreeConfig: Codable, Sendable, Equatable {
    public let enabled: Bool
    public let maxDepth: Int
    public let includeOffscreen: Bool
    public let cacheAppSchemas: Bool

    enum CodingKeys: String, CodingKey {
        case enabled
        case maxDepth = "max_depth"
        case includeOffscreen = "include_offscreen"
        case cacheAppSchemas = "cache_app_schemas"
    }

    public init(
        enabled: Bool = true,
        maxDepth: Int = 12,
        includeOffscreen: Bool = false,
        cacheAppSchemas: Bool = true
    ) {
        self.enabled = enabled
        self.maxDepth = maxDepth
        self.includeOffscreen = includeOffscreen
        self.cacheAppSchemas = cacheAppSchemas
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        self.maxDepth = try c.decodeIfPresent(Int.self, forKey: .maxDepth) ?? 12
        self.includeOffscreen = try c.decodeIfPresent(Bool.self, forKey: .includeOffscreen) ?? false
        self.cacheAppSchemas = try c.decodeIfPresent(Bool.self, forKey: .cacheAppSchemas) ?? true
    }
}

public struct VisionSensorConfig: Codable, Sendable, Equatable {
    public let mode: VisionMode
    public let fpsCap: Int?
    public let captureFormat: String?
    public let axTree: AXTreeConfig?

    enum CodingKeys: String, CodingKey {
        case mode
        case fpsCap = "fps_cap"
        case captureFormat = "capture_format"
        case axTree = "ax_tree"
    }

    public init(
        mode: VisionMode = .onDemand,
        fpsCap: Int? = nil,
        captureFormat: String? = nil,
        axTree: AXTreeConfig? = nil
    ) {
        self.mode = mode
        self.fpsCap = fpsCap
        self.captureFormat = captureFormat
        self.axTree = axTree
    }
}

public struct SensorsConfig: Codable, Sendable, Equatable {
    public let audio: AudioSensorConfig?
    public let vision: VisionSensorConfig?

    public init(audio: AudioSensorConfig? = nil, vision: VisionSensorConfig? = nil) {
        self.audio = audio
        self.vision = vision
    }
}

public struct SharedCursorConfig: Codable, Sendable, Equatable {
    public let enabled: Bool
    public let yieldOnMouseMove: Bool
    public let yieldOnMouseClick: Bool
    public let yieldOnKeyDown: Bool
    public let resumeIdleDebounceMs: Int
    public let cursorSpeedPxPerSec: Double

    enum CodingKeys: String, CodingKey {
        case enabled
        case yieldOnMouseMove = "yield_on_mouse_move"
        case yieldOnMouseClick = "yield_on_mouse_click"
        case yieldOnKeyDown = "yield_on_key_down"
        case resumeIdleDebounceMs = "resume_idle_debounce_ms"
        case cursorSpeedPxPerSec = "cursor_speed_px_per_sec"
    }

    public init(
        enabled: Bool = false,
        yieldOnMouseMove: Bool = true,
        yieldOnMouseClick: Bool = true,
        yieldOnKeyDown: Bool = true,
        resumeIdleDebounceMs: Int = 1500,
        cursorSpeedPxPerSec: Double = 1800
    ) {
        self.enabled = enabled
        self.yieldOnMouseMove = yieldOnMouseMove
        self.yieldOnMouseClick = yieldOnMouseClick
        self.yieldOnKeyDown = yieldOnKeyDown
        self.resumeIdleDebounceMs = resumeIdleDebounceMs
        self.cursorSpeedPxPerSec = cursorSpeedPxPerSec
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        self.yieldOnMouseMove = try c.decodeIfPresent(Bool.self, forKey: .yieldOnMouseMove) ?? true
        self.yieldOnMouseClick = try c.decodeIfPresent(Bool.self, forKey: .yieldOnMouseClick) ?? true
        self.yieldOnKeyDown = try c.decodeIfPresent(Bool.self, forKey: .yieldOnKeyDown) ?? true
        self.resumeIdleDebounceMs = try c.decodeIfPresent(Int.self, forKey: .resumeIdleDebounceMs) ?? 1500
        self.cursorSpeedPxPerSec = try c.decodeIfPresent(Double.self, forKey: .cursorSpeedPxPerSec) ?? 1800
    }
}

public struct ArbitrationConfig: Codable, Sendable, Equatable {
    public let sharedCursor: SharedCursorConfig?

    enum CodingKeys: String, CodingKey {
        case sharedCursor = "shared_cursor"
    }

    public init(sharedCursor: SharedCursorConfig? = nil) {
        self.sharedCursor = sharedCursor
    }
}

public struct HUDConfig: Codable, Sendable, Equatable {
    public let visibleInScreenshare: Bool
    public let pillStyle: String
    public let renderTargets: [String]

    enum CodingKeys: String, CodingKey {
        case visibleInScreenshare = "visible_in_screenshare"
        case pillStyle = "pill_style"
        case renderTargets = "render_targets"
    }

    public init(
        visibleInScreenshare: Bool = false,
        pillStyle: String = "expanded_hybrid",
        renderTargets: [String] = ["floating_pill"]
    ) {
        self.visibleInScreenshare = visibleInScreenshare
        self.pillStyle = pillStyle
        self.renderTargets = renderTargets
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.visibleInScreenshare = try c.decodeIfPresent(Bool.self, forKey: .visibleInScreenshare) ?? false
        self.pillStyle = try c.decodeIfPresent(String.self, forKey: .pillStyle) ?? "expanded_hybrid"
        self.renderTargets = try c.decodeIfPresent([String].self, forKey: .renderTargets) ?? ["floating_pill"]
    }
}

public struct System1Config: Codable, Sendable, Equatable {
    public let provider: String
    public let providerId: String?
    public let baseUrl: String?
    public let model: String?
    public let timeoutMs: Int?

    enum CodingKeys: String, CodingKey {
        case provider
        case providerId = "provider_id"
        case baseUrl = "base_url"
        case model
        case timeoutMs = "timeout_ms"
    }

    public init(
        provider: String,
        providerId: String? = nil,
        baseUrl: String? = nil,
        model: String? = nil,
        timeoutMs: Int? = nil
    ) {
        self.provider = provider
        self.providerId = providerId
        self.baseUrl = baseUrl
        self.model = model
        self.timeoutMs = timeoutMs
    }
}

public struct System2Config: Codable, Sendable, Equatable {
    public let provider: String
    public let providerId: String?
    public let endpoint: String
    public let escalationTriggers: [String]?

    enum CodingKeys: String, CodingKey {
        case provider
        case providerId = "provider_id"
        case endpoint
        case escalationTriggers = "escalation_triggers"
    }

    public init(
        provider: String,
        providerId: String? = nil,
        endpoint: String,
        escalationTriggers: [String]? = nil
    ) {
        self.provider = provider
        self.providerId = providerId
        self.endpoint = endpoint
        self.escalationTriggers = escalationTriggers
    }
}

public struct RoutingConfig: Codable, Sendable, Equatable {
    public let system1: System1Config?
    public let system2: System2Config?

    public init(system1: System1Config? = nil, system2: System2Config? = nil) {
        self.system1 = system1
        self.system2 = system2
    }
}

public struct ModeHooks: Codable, Sendable, Equatable {
    public let onModeEnter: String?
    public let onUtteranceCommit: String?
    public let preActionExec: String?
    public let postActionExec: String?

    enum CodingKeys: String, CodingKey {
        case onModeEnter = "on_mode_enter"
        case onUtteranceCommit = "on_utterance_commit"
        case preActionExec = "pre_action_exec"
        case postActionExec = "post_action_exec"
    }

    public init(
        onModeEnter: String? = nil,
        onUtteranceCommit: String? = nil,
        preActionExec: String? = nil,
        postActionExec: String? = nil
    ) {
        self.onModeEnter = onModeEnter
        self.onUtteranceCommit = onUtteranceCommit
        self.preActionExec = preActionExec
        self.postActionExec = postActionExec
    }
}

public struct ModeManifest: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
    public let description: String
    public let icon: String
    public let accentColor: String
    public let trigger: TriggerConfig
    public let sensors: SensorsConfig
    public let arbitration: ArbitrationConfig
    public let hud: HUDConfig
    public let routing: RoutingConfig
    public let tools: [String]
    public let hooks: ModeHooks?

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case description
        case icon
        case accentColor = "accent_color"
        case trigger
        case sensors
        case arbitration
        case hud
        case routing
        case tools
        case hooks
    }

    public init(
        id: String,
        name: String,
        description: String,
        icon: String = "paperplane.fill",
        accentColor: String = "#06B6D4",
        trigger: TriggerConfig,
        sensors: SensorsConfig = SensorsConfig(),
        arbitration: ArbitrationConfig = ArbitrationConfig(),
        hud: HUDConfig = HUDConfig(),
        routing: RoutingConfig = RoutingConfig(),
        tools: [String] = [],
        hooks: ModeHooks? = nil
    ) {
        self.id = id
        self.name = name
        self.description = description
        self.icon = icon
        self.accentColor = accentColor
        self.trigger = trigger
        self.sensors = sensors
        self.arbitration = arbitration
        self.hud = hud
        self.routing = routing
        self.tools = tools
        self.hooks = hooks
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.name = try c.decode(String.self, forKey: .name)
        self.description = try c.decodeIfPresent(String.self, forKey: .description) ?? ""
        self.icon = try c.decodeIfPresent(String.self, forKey: .icon) ?? "paperplane.fill"
        self.accentColor = try c.decodeIfPresent(String.self, forKey: .accentColor) ?? "#06B6D4"
        self.trigger = try c.decode(TriggerConfig.self, forKey: .trigger)
        self.sensors = try c.decodeIfPresent(SensorsConfig.self, forKey: .sensors) ?? SensorsConfig()
        self.arbitration = try c.decodeIfPresent(ArbitrationConfig.self, forKey: .arbitration) ?? ArbitrationConfig()
        self.hud = try c.decodeIfPresent(HUDConfig.self, forKey: .hud) ?? HUDConfig()
        self.routing = try c.decodeIfPresent(RoutingConfig.self, forKey: .routing) ?? RoutingConfig()
        self.tools = try c.decodeIfPresent([String].self, forKey: .tools) ?? []
        self.hooks = try c.decodeIfPresent(ModeHooks.self, forKey: .hooks)
    }
}

public enum ModeManagerError: Error, LocalizedError, Sendable {
    case invalidModeId(String)
    case modeNotFound(String)
    case yamlDecodeFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidModeId(let id):
            return "Invalid mode id '\(id)'. Must match ^[a-zA-Z0-9_-]+$."
        case .modeNotFound(let id):
            return "Mode '\(id)' not found."
        case .yamlDecodeFailed(let reason):
            return "YAML decode failed: \(reason)"
        }
    }
}

/// Loads, watches (`DispatchSource`), activates, and upserts declarative YAML Mode manifests.
public final class ModeManager: @unchecked Sendable {
    private struct State: @unchecked Sendable {
        var modes: [String: ModeManifest] = [:]
        var activeModeId: String?
        var fileDescriptor: Int32 = -1
        var directorySource: DispatchSourceFileSystemObject?
        var debounceWorkItem: DispatchWorkItem?
    }

    public let modesDirectory: URL
    private let eventBus: EventBus
    private let lock = OSAllocatedUnfairLock(initialState: State())
    private let watchQueue = DispatchQueue(label: "com.wingsuit.modes.watch", qos: .utility)

    public init(modesDirectory: URL = WingsuitConfig.modesDirectory, eventBus: EventBus) {
        self.modesDirectory = modesDirectory
        self.eventBus = eventBus
    }

    deinit {
        stopWatching()
    }

    public static func validateModeId(_ id: String) -> Bool {
        guard !id.isEmpty, id.count <= 64 else { return false }
        return id.range(of: "^[a-zA-Z0-9_-]+$", options: .regularExpression) != nil
    }

    @discardableResult
    public func loadModes() throws -> [ModeManifest] {
        try FileManager.default.createDirectory(at: modesDirectory, withIntermediateDirectories: true)
        let contents = try FileManager.default.contentsOfDirectory(
            at: modesDirectory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )

        let yamlFiles = contents.filter {
            let ext = $0.pathExtension.lowercased()
            return ext == "yaml" || ext == "yml"
        }.sorted { $0.lastPathComponent < $1.lastPathComponent }

        let decoder = YAMLDecoder()
        var loaded: [String: ModeManifest] = [:]
        for fileURL in yamlFiles {
            let yamlText = try String(contentsOf: fileURL, encoding: .utf8)
            let manifest = try decoder.decode(ModeManifest.self, from: yamlText)
            guard Self.validateModeId(manifest.id) else {
                throw ModeManagerError.invalidModeId(manifest.id)
            }
            loaded[manifest.id] = manifest
        }

        let loadedSnapshot = loaded
        let (sortedModes, activeChangedTo) = lock.withLock { state -> ([ModeManifest], ModeManifest?) in
            state.modes = loadedSnapshot
            let sorted = loadedSnapshot.values.sorted { $0.id < $1.id }
            var changedMode: ModeManifest?

            if let currentId = state.activeModeId, let updated = loadedSnapshot[currentId] {
                changedMode = updated
            } else if let autoMode = loadedSnapshot["auto"] {
                state.activeModeId = autoMode.id
                changedMode = autoMode
            } else if let pilot = loadedSnapshot["pilot"] {
                state.activeModeId = pilot.id
                changedMode = pilot
            } else if let first = sorted.first {
                state.activeModeId = first.id
                changedMode = first
            } else {
                state.activeModeId = nil
            }
            return (sorted, changedMode)
        }

        eventBus.publish(.modesReloaded(sortedModes))
        if let activeChangedTo {
            eventBus.publish(.modeChanged(activeChangedTo))
            eventBus.publish(.screenshareVisibilityChanged(activeChangedTo.hud.visibleInScreenshare))
        }
        return sortedModes
    }

    public func allModes() -> [ModeManifest] {
        lock.withLock { $0.modes.values.sorted { $0.id < $1.id } }
    }

    public func mode(id: String) -> ModeManifest? {
        lock.withLock { $0.modes[id] }
    }

    public func activeMode() -> ModeManifest? {
        lock.withLock { state in
            guard let id = state.activeModeId else { return nil }
            return state.modes[id]
        }
    }

    @discardableResult
    public func activateMode(id: String) throws -> ModeManifest {
        let mode = try lock.withLock { state -> ModeManifest in
            guard let found = state.modes[id] else {
                throw ModeManagerError.modeNotFound(id)
            }
            state.activeModeId = found.id
            return found
        }
        eventBus.publish(.modeChanged(mode))
        eventBus.publish(.screenshareVisibilityChanged(mode.hud.visibleInScreenshare))
        return mode
    }

    @discardableResult
    public func upsertMode(_ manifest: ModeManifest) throws -> ModeManifest {
        guard Self.validateModeId(manifest.id) else {
            throw ModeManagerError.invalidModeId(manifest.id)
        }
        let encoder = YAMLEncoder()
        let yaml = try encoder.encode(manifest)
        return try writeAndReload(manifest: manifest, yaml: yaml)
    }

    @discardableResult
    public func upsertModeYAML(id: String? = nil, yaml: String) throws -> ModeManifest {
        let decoded = try validateYAML(yaml)
        let effectiveId = id ?? decoded.id
        guard Self.validateModeId(effectiveId), effectiveId == decoded.id else {
            throw ModeManagerError.invalidModeId(effectiveId)
        }
        return try writeAndReload(manifest: decoded, yaml: yaml)
    }

    public func validateYAML(_ yaml: String) throws -> ModeManifest {
        let decoder = YAMLDecoder()
        let decoded: ModeManifest
        do {
            decoded = try decoder.decode(ModeManifest.self, from: yaml)
        } catch {
            throw ModeManagerError.yamlDecodeFailed(error.localizedDescription)
        }
        guard Self.validateModeId(decoded.id) else {
            throw ModeManagerError.invalidModeId(decoded.id)
        }
        return decoded
    }

    public func rawYAML(for id: String) throws -> String {
        guard Self.validateModeId(id) else {
            throw ModeManagerError.invalidModeId(id)
        }
        let targetURL = modesDirectory.appendingPathComponent("\(id).yaml")
        if let raw = try? String(contentsOf: targetURL, encoding: .utf8) {
            return raw
        }
        let ymlURL = modesDirectory.appendingPathComponent("\(id).yml")
        if let raw = try? String(contentsOf: ymlURL, encoding: .utf8) {
            return raw
        }
        guard let existing = mode(id: id) else {
            throw ModeManagerError.modeNotFound(id)
        }
        return try YAMLEncoder().encode(existing)
    }

    @discardableResult
    public func duplicateMode(id: String, newId: String, newName: String) throws -> ModeManifest {
        guard Self.validateModeId(newId) else {
            throw ModeManagerError.invalidModeId(newId)
        }
        guard let source = mode(id: id) else {
            throw ModeManagerError.modeNotFound(id)
        }
        let copy = ModeManifest(
            id: newId,
            name: newName,
            description: source.description,
            icon: source.icon,
            accentColor: source.accentColor,
            trigger: source.trigger,
            sensors: source.sensors,
            arbitration: source.arbitration,
            hud: source.hud,
            routing: source.routing,
            tools: source.tools,
            hooks: source.hooks
        )
        return try upsertMode(copy)
    }

    public func deleteMode(id: String) throws {
        guard Self.validateModeId(id) else {
            throw ModeManagerError.invalidModeId(id)
        }
        let yamlURL = modesDirectory.appendingPathComponent("\(id).yaml")
        let ymlURL = modesDirectory.appendingPathComponent("\(id).yml")
        if FileManager.default.fileExists(atPath: yamlURL.path) {
            try FileManager.default.removeItem(at: yamlURL)
        }
        if FileManager.default.fileExists(atPath: ymlURL.path) {
            try FileManager.default.removeItem(at: ymlURL)
        }

        let (sortedModes, nextActive) = lock.withLock { state -> ([ModeManifest], ModeManifest?) in
            state.modes.removeValue(forKey: id)
            let sorted = state.modes.values.sorted { $0.id < $1.id }
            var changed: ModeManifest?
            if state.activeModeId == id {
                let fallback = state.modes["pilot"] ?? sorted.first
                state.activeModeId = fallback?.id
                changed = fallback
            }
            return (sorted, changed)
        }

        eventBus.publish(.modesReloaded(sortedModes))
        if let nextActive {
            eventBus.publish(.modeChanged(nextActive))
            eventBus.publish(.screenshareVisibilityChanged(nextActive.hud.visibleInScreenshare))
        }
    }

    private func writeAndReload(manifest: ModeManifest, yaml: String) throws -> ModeManifest {
        try FileManager.default.createDirectory(at: modesDirectory, withIntermediateDirectories: true)
        let targetURL = modesDirectory.appendingPathComponent("\(manifest.id).yaml")
        try yaml.write(to: targetURL, atomically: true, encoding: .utf8)

        let (sortedModes, isCurrentActive) = lock.withLock { state -> ([ModeManifest], Bool) in
            state.modes[manifest.id] = manifest
            if state.activeModeId == nil {
                state.activeModeId = manifest.id
            }
            let sorted = state.modes.values.sorted { $0.id < $1.id }
            return (sorted, state.activeModeId == manifest.id)
        }

        eventBus.publish(.modesReloaded(sortedModes))
        if isCurrentActive {
            eventBus.publish(.modeChanged(manifest))
            eventBus.publish(.screenshareVisibilityChanged(manifest.hud.visibleInScreenshare))
        }
        return manifest
    }

    public func startWatching() {
        try? FileManager.default.createDirectory(at: modesDirectory, withIntermediateDirectories: true)
        let fd = open(modesDirectory.path, O_EVTONLY)
        guard fd >= 0 else { return }

        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .rename, .delete, .extend, .attrib],
            queue: watchQueue
        )

        source.setEventHandler { [weak self] in
            self?.scheduleReload()
        }

        source.setCancelHandler {
            close(fd)
        }

        lock.withLock { state in
            state.directorySource?.cancel()
            state.fileDescriptor = fd
            state.directorySource = source
        }
        source.resume()
    }

    public func stopWatching() {
        let source = lock.withLock { state -> DispatchSourceFileSystemObject? in
            state.debounceWorkItem?.cancel()
            state.debounceWorkItem = nil
            let existing = state.directorySource
            state.directorySource = nil
            state.fileDescriptor = -1
            return existing
        }
        source?.cancel()
    }

    private func scheduleReload() {
        let workItem = DispatchWorkItem { [weak self] in
            _ = try? self?.loadModes()
        }
        lock.withLock { state in
            state.debounceWorkItem?.cancel()
            state.debounceWorkItem = workItem
        }
        watchQueue.asyncAfter(deadline: .now() + .milliseconds(100), execute: workItem)
    }
}
