import AppKit
import ApplicationServices
import Foundation
import os
import WingsuitCore

private struct CachedAppLayout: Codable, Sendable {
    let bundleId: String
    let updatedAt: Date
    let nodes: [SemanticNode]
}

/// Walks the frontmost macOS window's AXUIElement hierarchy, assigns deterministic `ax_N` IDs,
/// caches per-app layout signatures, and verifies target node bounds prior to UI execution.
public final class SemanticMapEngine: @unchecked Sendable {
    private let eventBus: EventBus
    private let cacheDirectory: URL
    private let lock = OSAllocatedUnfairLock<SemanticMap?>(initialState: nil)
    private let maxNodes = 400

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
        lock.withLock { $0 }
    }

    /// Captures a live AX semantic map of the frontmost application's focused window.
    public func captureFrontmostMap(config: AXTreeConfig = AXTreeConfig()) async -> SemanticMap? {
        guard config.enabled else { return nil }
        guard Self.isAccessibilityTrusted(prompt: false) else { return nil }

        let snapshot: SemanticMap? = await MainActor.run {
            self.extractFrontmostWindowMap(config: config)
        }

        if let snapshot {
            lock.withLock { $0 = snapshot }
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
        guard let freshMap = await captureFrontmostMap(config: config),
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
        try? FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        let sanitized = map.bundleId.replacingOccurrences(of: "/", with: "_")
        let url = cacheDirectory.appendingPathComponent("\(sanitized).json")
        let payload = CachedAppLayout(bundleId: map.bundleId, updatedAt: map.timestamp, nodes: map.nodes)
        if let data = try? JSONEncoder().encode(payload) {
            try? data.write(to: url, options: .atomic)
        }
    }

    @MainActor
    private func extractFrontmostWindowMap(config: AXTreeConfig) -> SemanticMap? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        let bundleId = app.bundleIdentifier ?? "unknown.bundle"
        let appName = app.localizedName ?? bundleId

        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        let windowElement: AXUIElement? = axElementAttribute(appElement, kAXFocusedWindowAttribute)
            ?? (axArrayAttribute(appElement, kAXWindowsAttribute)?.first)

        guard let window = windowElement else { return nil }
        let windowBounds = axRect(window) ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let windowTitle = axStringAttribute(window, kAXTitleAttribute)

        var nodes: [SemanticNode] = []
        var counter = 0
        walkElement(
            window,
            depth: 0,
            maxDepth: config.maxDepth,
            includeOffscreen: config.includeOffscreen,
            windowBounds: windowBounds,
            counter: &counter,
            into: &nodes
        )

        return SemanticMap(
            timestamp: Date(),
            bundleId: bundleId,
            appName: appName,
            windowTitle: windowTitle,
            windowBounds: SemanticRect(windowBounds),
            nodes: nodes
        )
    }

    @MainActor
    private func walkElement(
        _ element: AXUIElement,
        depth: Int,
        maxDepth: Int,
        includeOffscreen: Bool,
        windowBounds: CGRect,
        counter: inout Int,
        into nodes: inout [SemanticNode]
    ) {
        guard depth <= maxDepth, nodes.count < maxNodes else { return }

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

        guard depth < maxDepth, let children = axArrayAttribute(element, kAXChildrenAttribute) else { return }
        for child in children {
            if nodes.count >= maxNodes { break }
            walkElement(
                child,
                depth: depth + 1,
                maxDepth: maxDepth,
                includeOffscreen: includeOffscreen,
                windowBounds: windowBounds,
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
