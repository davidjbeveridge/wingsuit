import AppKit
import ApplicationServices
@preconcurrency import Dispatch
import Foundation
import os
import WingsuitCore

private struct CachedAppLayout: Codable, Sendable {
    let bundleId: String
    let updatedAt: Date
    let nodes: [SemanticNode]
}

private struct FrontmostAppInfo: Sendable {
    let pid: pid_t
    let bundleId: String
    let appName: String
}

/// Walks the frontmost macOS window's AXUIElement hierarchy off the main thread on a dedicated utility queue
/// with a 250ms AX IPC timeout, 180ms traversal budget, single-flight coalescing, and per-app layout caching.
public final class SemanticMapEngine: @unchecked Sendable {
    private struct State: Sendable {
        var latestMap: SemanticMap?
        var lastExternalApp: FrontmostAppInfo?
        var isCapturing: Bool = false
        var lastCaptureStartedAt: Date?
    }

    private let eventBus: EventBus
    private let cacheDirectory: URL
    private let lock = OSAllocatedUnfairLock(initialState: State())
    private let axQueue = DispatchQueue(label: "com.wingsuit.ax-walker", qos: .utility)
    private let maxNodes = 400
    private let axMessagingTimeoutSec: Float = 0.25
    private let walkDeadlineSeconds: TimeInterval = 0.18
    private let minBackgroundRefreshInterval: TimeInterval = 0.75

    public init(
        eventBus: EventBus,
        cacheDirectory: URL = WingsuitConfig.semanticCacheDirectory
    ) {
        self.eventBus = eventBus
        self.cacheDirectory = cacheDirectory
    }

    public static func isAccessibilityTrusted(prompt: Bool = false) -> Bool {
        let options = ["AXTrustedCheckOptionPrompt": prompt] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    public func latestMap() -> SemanticMap? {
        lock.withLock { $0.latestMap }
    }

    /// Captures a live AX semantic map of the frontmost application's focused window without blocking `@MainActor`.
    public func captureFrontmostMap(
        config: AXTreeConfig = AXTreeConfig(),
        throttleBackground: Bool = false
    ) async -> SemanticMap? {
        guard config.enabled else { return nil }
        guard Self.isAccessibilityTrusted(prompt: false) else { return nil }

        let now = Date()
        let shouldProceed = lock.withLock { state -> Bool in
            if state.isCapturing {
                return false
            }
            if throttleBackground,
               let last = state.lastCaptureStartedAt,
               now.timeIntervalSince(last) < minBackgroundRefreshInterval {
                return false
            }
            state.isCapturing = true
            state.lastCaptureStartedAt = now
            return true
        }

        guard shouldProceed else {
            return latestMap()
        }

        defer {
            lock.withLock { $0.isCapturing = false }
        }

        let frontApp: FrontmostAppInfo? = await MainActor.run {
            guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
            return FrontmostAppInfo(
                pid: app.processIdentifier,
                bundleId: app.bundleIdentifier ?? "unknown.bundle",
                appName: app.localizedName ?? app.bundleIdentifier ?? "Unknown"
            )
        }

        let ownPID = ProcessInfo.processInfo.processIdentifier
        let targetApp: FrontmostAppInfo?
        if let frontApp, frontApp.pid != ownPID {
            lock.withLock { $0.lastExternalApp = frontApp }
            targetApp = frontApp
        } else {
            // When Wingsuit pill/panel temporarily holds focus, continue targeting the last external app.
            targetApp = lock.withLock { $0.lastExternalApp }
        }

        guard let targetApp else { return latestMap() }

        let snapshot: SemanticMap? = await withCheckedContinuation { continuation in
            axQueue.async { [weak self] in
                guard let self else {
                    continuation.resume(returning: nil)
                    return
                }
                let result = self.extractWindowMap(appInfo: targetApp, config: config)
                continuation.resume(returning: result)
            }
        }

        if let snapshot {
            lock.withLock { $0.latestMap = snapshot }
            eventBus.publish(.semanticMapUpdated(snapshot))
            if config.cacheAppSchemas {
                persistCache(for: snapshot)
            }
        }
        return snapshot
    }

    /// Pre-flight bounds check before executing a node-targeted action step (`±tolerancePt`).
    public func verifyNode(
        id: String,
        expectedBounds: SemanticRect?,
        tolerancePt: Double = WingsuitConfig.preflightBoundsTolerancePt
    ) async -> SemanticNode? {
        let config = AXTreeConfig(enabled: true, maxDepth: 12, includeOffscreen: false, cacheAppSchemas: false)
        guard let freshMap = await captureFrontmostMap(config: config, throttleBackground: false),
              let node = freshMap.node(id: id) else {
            return nil
        }
        if let expectedBounds, !node.bounds.matches(expectedBounds, tolerancePt: tolerancePt) {
            return nil
        }
        return node
    }

    public func loadCachedLayout(bundleId: String) -> SemanticMap? {
        let url = cacheDirectory.appendingPathComponent("\(bundleId).json")
        guard let data = try? Data(contentsOf: url),
              let cached = try? JSONDecoder().decode(CachedAppLayout.self, from: data) else {
            return nil
        }
        return SemanticMap(
            timestamp: cached.updatedAt,
            bundleId: cached.bundleId,
            appName: cached.bundleId,
            windowTitle: nil,
            windowBounds: SemanticRect(x: 0, y: 0, width: 1, height: 1),
            nodes: cached.nodes
        )
    }

    private func persistCache(for map: SemanticMap) {
        guard !map.bundleId.isEmpty else { return }
        let cacheDir = self.cacheDirectory
        axQueue.async {
            try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
            let sanitized = map.bundleId.replacingOccurrences(of: "/", with: "_")
            let url = cacheDir.appendingPathComponent("\(sanitized).json")
            let payload = CachedAppLayout(bundleId: map.bundleId, updatedAt: map.timestamp, nodes: map.nodes)
            if let data = try? JSONEncoder().encode(payload) {
                try? data.write(to: url, options: .atomic)
            }
        }
    }

    private func extractWindowMap(appInfo: FrontmostAppInfo, config: AXTreeConfig) -> SemanticMap? {
        let start = Date()
        let appElement = AXUIElementCreateApplication(appInfo.pid)
        AXUIElementSetMessagingTimeout(appElement, axMessagingTimeoutSec)

        let windowElement: AXUIElement? = axElementAttribute(appElement, kAXFocusedWindowAttribute)
            ?? (axArrayAttribute(appElement, kAXWindowsAttribute)?.first)

        guard let window = windowElement else { return nil }
        AXUIElementSetMessagingTimeout(window, axMessagingTimeoutSec)

        let windowBounds = axRect(window) ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let windowTitle = axStringAttribute(window, kAXTitleAttribute)

        var nodes: [SemanticNode] = []
        var counter = 0
        let deadline = start.addingTimeInterval(walkDeadlineSeconds)

        walkElement(
            window,
            depth: 0,
            maxDepth: config.maxDepth,
            includeOffscreen: config.includeOffscreen,
            windowBounds: windowBounds,
            deadline: deadline,
            counter: &counter,
            into: &nodes
        )

        let elapsedMs = Int(Date().timeIntervalSince(start) * 1000.0)
        if elapsedMs > 120 {
            WingsuitLog.sensors.info("AX walk slow (\(elapsedMs)ms, \(nodes.count) nodes) for \(appInfo.bundleId, privacy: .public)")
        }

        return SemanticMap(
            timestamp: Date(),
            bundleId: appInfo.bundleId,
            appName: appInfo.appName,
            windowTitle: windowTitle,
            windowBounds: SemanticRect(windowBounds),
            nodes: nodes
        )
    }

    private func walkElement(
        _ element: AXUIElement,
        depth: Int,
        maxDepth: Int,
        includeOffscreen: Bool,
        windowBounds: CGRect,
        deadline: Date,
        counter: inout Int,
        into nodes: inout [SemanticNode]
    ) {
        guard depth <= maxDepth, nodes.count < maxNodes, Date() < deadline else { return }

        let role = axStringAttribute(element, kAXRoleAttribute) ?? "AXUnknown"
        let subrole = axStringAttribute(element, kAXSubroleAttribute)
        let title = axStringAttribute(element, kAXTitleAttribute)
        let label = axStringAttribute(element, kAXDescriptionAttribute)
        let value = axValueString(element)
        let identifier = axStringAttribute(element, kAXIdentifierAttribute)
        let enabled = axBoolAttribute(element, kAXEnabledAttribute) ?? true
        let focused = axBoolAttribute(element, kAXFocusedAttribute) ?? false
        let frame = axRect(element) ?? .zero

        let isVisible = frame.width > 1 && frame.height > 1 && (includeOffscreen || windowBounds.intersects(frame))
        let hasSemanticIdentity = !(title?.isEmpty ?? true) || !(label?.isEmpty ?? true) || !(identifier?.isEmpty ?? true) || role == "AXButton" || role == "AXTextField" || role == "AXTextArea" || role == "AXCheckBox" || role == "AXPopUpButton" || role == "AXLink" || role == "AXMenuItem"

        if isVisible && (depth == 0 || hasSemanticIdentity) {
            counter += 1
            let normX = windowBounds.width > 0 ? (frame.origin.x - windowBounds.origin.x) / windowBounds.width : 0
            let normY = windowBounds.height > 0 ? (frame.origin.y - windowBounds.origin.y) / windowBounds.height : 0
            let normW = windowBounds.width > 0 ? frame.size.width / windowBounds.width : 0
            let normH = windowBounds.height > 0 ? frame.size.height / windowBounds.height : 0

            nodes.append(
                SemanticNode(
                    id: "ax_\(counter)",
                    role: role,
                    subrole: subrole,
                    title: title,
                    label: label,
                    value: value,
                    identifier: identifier,
                    enabled: enabled,
                    focused: focused,
                    bounds: SemanticRect(frame),
                    normalizedBounds: SemanticRect(x: normX, y: normY, width: normW, height: normH)
                )
            )
        }

        guard depth < maxDepth, Date() < deadline, let children = axArrayAttribute(element, kAXChildrenAttribute) else { return }
        for child in children {
            if nodes.count >= maxNodes || Date() >= deadline { break }
            walkElement(
                child,
                depth: depth + 1,
                maxDepth: maxDepth,
                includeOffscreen: includeOffscreen,
                windowBounds: windowBounds,
                deadline: deadline,
                counter: &counter,
                into: &nodes
            )
        }
    }

    private func axAttribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, name as CFString, &value)
        guard err == .success else { return nil }
        return value
    }

    private func axElementAttribute(_ element: AXUIElement, _ name: String) -> AXUIElement? {
        guard let ref = axAttribute(element, name),
              CFGetTypeID(ref) == AXUIElementGetTypeID() else { return nil }
        return unsafeDowncast(ref, to: AXUIElement.self)
    }

    private func axArrayAttribute(_ element: AXUIElement, _ name: String) -> [AXUIElement]? {
        guard let ref = axAttribute(element, name),
              let rawArray = ref as? [Any] else { return nil }
        return rawArray.compactMap { item -> AXUIElement? in
            let cf = item as CFTypeRef
            guard CFGetTypeID(cf) == AXUIElementGetTypeID() else { return nil }
            return unsafeDowncast(cf, to: AXUIElement.self)
        }
    }

    private func axStringAttribute(_ element: AXUIElement, _ name: String) -> String? {
        axAttribute(element, name) as? String
    }

    private func axValueString(_ element: AXUIElement) -> String? {
        guard let ref = axAttribute(element, kAXValueAttribute) else { return nil }
        if let str = ref as? String { return str }
        if let num = ref as? NSNumber { return num.stringValue }
        return nil
    }

    private func axBoolAttribute(_ element: AXUIElement, _ name: String) -> Bool? {
        (axAttribute(element, name) as? NSNumber)?.boolValue
    }

    private func axRect(_ element: AXUIElement) -> CGRect? {
        guard let posRef = axAttribute(element, kAXPositionAttribute),
              let sizeRef = axAttribute(element, kAXSizeAttribute),
              CFGetTypeID(posRef) == AXValueGetTypeID(),
              CFGetTypeID(sizeRef) == AXValueGetTypeID() else {
            return nil
        }
        var point = CGPoint.zero
        var size = CGSize.zero
        let posVal = unsafeDowncast(posRef, to: AXValue.self)
        let sizeVal = unsafeDowncast(sizeRef, to: AXValue.self)
        guard AXValueGetValue(posVal, .cgPoint, &point),
              AXValueGetValue(sizeVal, .cgSize, &size) else {
            return nil
        }
        return CGRect(origin: point, size: size)
    }
}

public extension SemanticMap {
    /// Filters to interactive/visible AX nodes ranked by focus proximity + window center and capped at `maxNodes` (default 45).
    func prunedForSystem1(maxNodes: Int = 45) -> [SemanticNode] {
        let interactiveRoles: Set<String> = [
            "AXButton", "AXTextField", "AXTextArea", "AXCheckBox",
            "AXMenuItem", "AXTab", "AXRadioButton", "AXLink",
            "AXPopUpButton", "AXSlider", "AXComboBox", "AXSearchField"
        ]
        let winCenter = windowBounds.center

        let candidates = nodes.filter { node in
            guard node.enabled else { return false }
            let isInteractive = interactiveRoles.contains(node.role)
            let hasName = !node.displayName.isEmpty && node.displayName != node.role
            return isInteractive || (node.focused && hasName)
        }

        let sorted = candidates.sorted { lhs, rhs in
            if lhs.focused != rhs.focused { return lhs.focused }
            let lhsInteractive = interactiveRoles.contains(lhs.role)
            let rhsInteractive = interactiveRoles.contains(rhs.role)
            if lhsInteractive != rhsInteractive { return lhsInteractive }
            let dL = hypot(lhs.bounds.center.x - winCenter.x, lhs.bounds.center.y - winCenter.y)
            let dR = hypot(rhs.bounds.center.x - winCenter.x, rhs.bounds.center.y - winCenter.y)
            return dL < dR
        }

        return Array(sorted.prefix(maxNodes))
    }

    /// Compact single-line tuple representation (`ax_12|btn|"Submit"|x:410,y:365`) cutting prompt tokens by ~70%.
    func compactTSV(maxNodes: Int = 45) -> String {
        let pruned = prunedForSystem1(maxNodes: maxNodes)
        if pruned.isEmpty {
            return "App: \(appName) (\(bundleId))\nNodes: none"
        }
        let lines = pruned.map { node -> String in
            let shortRole: String
            switch node.role {
            case "AXButton": shortRole = "btn"
            case "AXTextField", "AXTextArea", "AXSearchField": shortRole = "input"
            case "AXCheckBox": shortRole = "chk"
            case "AXMenuItem": shortRole = "menu"
            case "AXLink": shortRole = "link"
            case "AXPopUpButton", "AXComboBox": shortRole = "pop"
            case "AXTab": shortRole = "tab"
            default: shortRole = node.role.replacingOccurrences(of: "AX", with: "").lowercased()
            }
            let safeName = node.displayName
                .replacingOccurrences(of: "\"", with: "'")
                .replacingOccurrences(of: "\n", with: " ")
                .prefix(48)
            let cx = Int(node.bounds.center.x)
            let cy = Int(node.bounds.center.y)
            let focusFlag = node.focused ? "|*" : ""
            return "\(node.id)|\(shortRole)|\"\(safeName)\"|x:\(cx),y:\(cy)\(focusFlag)"
        }.joined(separator: "\n")
        return "App: \(appName) (\(bundleId)) | Win: \(windowTitle ?? "")\n\(lines)"
    }
}
