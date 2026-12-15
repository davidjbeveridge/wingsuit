import AppKit
import ApplicationServices
@preconcurrency import Dispatch
import Foundation
import ImageIO
import os
import Vision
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
    let bundleURLPath: String?
}

/// Walks the frontmost macOS window's AXUIElement hierarchy off the main thread on a dedicated utility queue
/// with a 250ms AX IPC timeout, 180ms traversal budget, single-flight coalescing, Chromium/Electron AX enablement,
/// tab indexing, previous-app tracking, Vision OCR fallback, and per-app layout caching.
public final class SemanticMapEngine: @unchecked Sendable {
    private struct State: Sendable {
        var latestMap: SemanticMap?
        var latestVisualAugmentedMap: SemanticMap?
        var lastOCRAt: Date = .distantPast
        var lastExternalApp: FrontmostAppInfo?
        var previousExternalApp: RunningAppInfo?
        var enhancedAXPids: Set<pid_t> = []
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

    public func latestEffectiveMap() -> SemanticMap? {
        let now = Date()
        return lock.withLock { state in
            if let visual = state.latestVisualAugmentedMap,
               let base = state.latestMap,
               visual.bundleId == base.bundleId,
               now.timeIntervalSince(state.lastOCRAt) < 4.0,
               base.prunedForSystem1().count < 3 {
                return visual
            }
            return state.latestMap
        }
    }

    public func shouldRefreshBackgroundOCR(for map: SemanticMap) -> Bool {
        guard map.prunedForSystem1().count < 3 else { return false }
        let now = Date()
        return lock.withLock { state in
            now.timeIntervalSince(state.lastOCRAt) >= 1.5
        }
    }

    public func previousExternalAppInfo() -> RunningAppInfo? {
        lock.withLock { $0.previousExternalApp }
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

        let (frontApp, hasVisibleOwnNormalWindow): (FrontmostAppInfo?, Bool) = await MainActor.run {
            let ownNormalVisible = NSApp?.windows.contains { window in
                window.isVisible && window.styleMask.contains(.titled) && window.level == .normal
            } ?? false
            guard let app = NSWorkspace.shared.frontmostApplication else {
                return (nil, ownNormalVisible)
            }
            let info = FrontmostAppInfo(
                pid: app.processIdentifier,
                bundleId: app.bundleIdentifier ?? "unknown.bundle",
                appName: app.localizedName ?? app.bundleIdentifier ?? "Unknown",
                bundleURLPath: app.bundleURL?.path
            )
            return (info, ownNormalVisible)
        }

        let ownPID = ProcessInfo.processInfo.processIdentifier
        let targetApp: FrontmostAppInfo?
        if let frontApp, frontApp.pid != ownPID {
            lock.withLock { state in
                if let old = state.lastExternalApp, old.pid != frontApp.pid {
                    state.previousExternalApp = RunningAppInfo(
                        name: old.appName,
                        bundleId: old.bundleId,
                        bundleURLPath: old.bundleURLPath,
                        pid: old.pid
                    )
                }
                state.lastExternalApp = frontApp
            }
            targetApp = frontApp
        } else if let frontApp, frontApp.pid == ownPID && hasVisibleOwnNormalWindow {
            // Allow targeting Wingsuit's own Setup/Settings standard titled windows.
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
        guard let freshMap = await captureFrontmostMap(config: config, throttleBackground: false) else {
            return nil
        }
        if let node = freshMap.node(id: id) {
            if let expectedBounds, !node.bounds.matches(expectedBounds, tolerancePt: tolerancePt) {
                return nil
            }
            return node
        }
        if let expectedBounds {
            return freshMap.nodes.first { node in
                node.enabled && node.bounds.matches(expectedBounds, tolerancePt: max(tolerancePt, 24.0))
            }
        }
        return nil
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

    /// Region-prioritized Vision OCR fallback when an app (e.g. Chromium canvas, Vivaldi tabs, Electron) exposes < 3 interactive AX nodes.
    public func augmentWithOCRIfSparse(
        map: SemanticMap,
        pngData: Data,
        imageBounds: SemanticRect? = nil
    ) async -> SemanticMap {
        guard map.prunedForSystem1().count < 3 else { return map }

        let existing = map
        let refBounds = imageBounds ?? map.windowBounds
        let win = map.windowBounds

        let combined: SemanticMap = await withCheckedContinuation { continuation in
            axQueue.async {
                guard let source = CGImageSourceCreateWithData(pngData as CFData, nil),
                      let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                    continuation.resume(returning: existing)
                    return
                }

                let request = VNRecognizeTextRequest()
                request.recognitionLevel = .fast
                request.usesLanguageCorrection = false

                let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
                do {
                    try handler.perform([request])
                } catch {
                    WingsuitLog.sensors.debug("Vision OCR fallback failed: \(error.localizedDescription, privacy: .public)")
                    continuation.resume(returning: existing)
                    return
                }

                guard let observations = request.results, !observations.isEmpty else {
                    continuation.resume(returning: existing)
                    return
                }

                struct RegionCandidate {
                    let priority: Int
                    let text: String
                    let rect: SemanticRect
                    let normRect: SemanticRect
                }

                var candidates: [RegionCandidate] = []
                for obs in observations {
                    guard let top = obs.topCandidates(1).first else { continue }
                    let text = top.string.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard text.count >= 2 && text.count <= 80 else { continue }
                    let box = obs.boundingBox
                    // Vision origin is bottom-left normalized; Quartz origin is top-left.
                    let rect = SemanticRect(
                        x: refBounds.x + box.origin.x * refBounds.width,
                        y: refBounds.y + (1.0 - box.origin.y - box.size.height) * refBounds.height,
                        width: max(12, box.size.width * refBounds.width),
                        height: max(12, box.size.height * refBounds.height)
                    )
                    let normRect = SemanticRect(
                        x: box.origin.x,
                        y: 1.0 - box.origin.y - box.size.height,
                        width: box.size.width,
                        height: box.size.height
                    )

                    let priority: Int
                    if (rect.y - win.y) < 140 {
                        priority = 0 // topChrome: horizontal tab strip + address bar + bookmarks
                    } else if (rect.x - win.x) < 280 {
                        priority = 1 // leftBar: vertical tab sidebar
                    } else if ((win.x + win.width) - (rect.x + rect.width)) < 280 {
                        priority = 2 // rightBar: right-side tab sidebar
                    } else {
                        priority = 3 // body
                    }

                    candidates.append(RegionCandidate(priority: priority, text: text, rect: rect, normRect: normRect))
                }

                candidates.sort { lhs, rhs in
                    if lhs.priority != rhs.priority { return lhs.priority < rhs.priority }
                    if abs(lhs.rect.y - rhs.rect.y) > 8 { return lhs.rect.y < rhs.rect.y }
                    return lhs.rect.x < rhs.rect.x
                }

                var ocrNodes: [SemanticNode] = []
                for (index, item) in candidates.prefix(80).enumerated() {
                    let isChrome = item.priority < 3
                    ocrNodes.append(SemanticNode(
                        id: "ocr_\(index + 1)",
                        role: "AXButton",
                        subrole: isChrome ? "ocr_chrome" : "ocr_text",
                        title: item.text,
                        enabled: true,
                        focused: false,
                        bounds: item.rect,
                        normalizedBounds: item.normRect
                    ))
                }

                let result = SemanticMap(
                    timestamp: existing.timestamp,
                    bundleId: existing.bundleId,
                    appName: existing.appName,
                    windowTitle: existing.windowTitle,
                    windowBounds: existing.windowBounds,
                    nodes: existing.nodes + ocrNodes
                )
                continuation.resume(returning: result)
            }
        }

        if combined.nodes.count > existing.nodes.count {
            let now = Date()
            lock.withLock { state in
                state.latestVisualAugmentedMap = combined
                state.lastOCRAt = now
            }
        }
        return combined
    }

    /// Builds a synthetic OCR-backed SemanticMap from a raw display PNG when AX returned nil.
    public func buildOCRMapFromScreenshot(
        pngData: Data,
        appName: String = "Screen",
        bundleId: String = "screen.ocr",
        windowTitle: String? = nil,
        imageBounds: SemanticRect
    ) async -> SemanticMap {
        let seedMap = SemanticMap(
            timestamp: Date(),
            bundleId: bundleId,
            appName: appName,
            windowTitle: windowTitle,
            windowBounds: imageBounds,
            nodes: []
        )
        return await augmentWithOCRIfSparse(map: seedMap, pngData: pngData, imageBounds: imageBounds)
    }

    private func extractWindowMap(appInfo: FrontmostAppInfo, config: AXTreeConfig) -> SemanticMap? {
        let start = Date()
        let appElement = AXUIElementCreateApplication(appInfo.pid)
        AXUIElementSetMessagingTimeout(appElement, axMessagingTimeoutSec)

        let needsEnhancedAX = lock.withLock { state -> Bool in
            if state.enhancedAXPids.contains(appInfo.pid) {
                return false
            }
            state.enhancedAXPids.insert(appInfo.pid)
            return true
        }
        if needsEnhancedAX {
            AXUIElementSetAttributeValue(appElement, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
            AXUIElementSetAttributeValue(appElement, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        }

        let ownPID = ProcessInfo.processInfo.processIdentifier
        let windowElement: AXUIElement?
        if appInfo.pid == ownPID {
            let ownWindows = axArrayAttribute(appElement, kAXWindowsAttribute) ?? []
            windowElement = ownWindows.first(where: {
                axStringAttribute($0, kAXSubroleAttribute) == "AXStandardWindow"
            }) ?? axElementAttribute(appElement, kAXFocusedWindowAttribute)
        } else {
            windowElement = axElementAttribute(appElement, kAXFocusedWindowAttribute)
                ?? (axArrayAttribute(appElement, kAXWindowsAttribute)?.first)
        }

        guard let window = windowElement else { return nil }
        AXUIElementSetMessagingTimeout(window, axMessagingTimeoutSec)

        let windowBounds = axRect(window) ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let windowTitle = axStringAttribute(window, kAXTitleAttribute)

        var nodes: [SemanticNode] = []
        var counter = 0
        var tabCounter = 0
        let deadline = start.addingTimeInterval(walkDeadlineSeconds)

        walkElement(
            window,
            depth: 0,
            maxDepth: config.maxDepth,
            includeOffscreen: config.includeOffscreen,
            windowBounds: windowBounds,
            deadline: deadline,
            inTabGroup: false,
            tabCounter: &tabCounter,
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
        inTabGroup: Bool,
        tabCounter: inout Int,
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

        let isTabItem = inTabGroup && (role == "AXRadioButton" || role == "AXTab")
        var assignedTabIndex: Int?
        if isTabItem {
            tabCounter += 1
            assignedTabIndex = tabCounter
        }

        let isVisible = frame.width > 1 && frame.height > 1 && (includeOffscreen || windowBounds.intersects(frame))
        let hasSemanticIdentity = !(title?.isEmpty ?? true)
            || !(label?.isEmpty ?? true)
            || !(identifier?.isEmpty ?? true)
            || role == "AXButton"
            || role == "AXRadioButton"
            || role == "AXTab"
            || role == "AXTextField"
            || role == "AXTextArea"
            || role == "AXCheckBox"
            || role == "AXPopUpButton"
            || role == "AXLink"
            || role == "AXMenuItem"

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
                    tabIndex: assignedTabIndex,
                    bounds: SemanticRect(frame),
                    normalizedBounds: SemanticRect(x: normX, y: normY, width: normW, height: normH)
                )
            )
        }

        guard depth < maxDepth, Date() < deadline, let children = axArrayAttribute(element, kAXChildrenAttribute) else { return }

        if role == "AXTabGroup" {
            var localTabCounter = 0
            for child in children {
                if nodes.count >= maxNodes || Date() >= deadline { break }
                walkElement(
                    child,
                    depth: depth + 1,
                    maxDepth: maxDepth,
                    includeOffscreen: includeOffscreen,
                    windowBounds: windowBounds,
                    deadline: deadline,
                    inTabGroup: true,
                    tabCounter: &localTabCounter,
                    counter: &counter,
                    into: &nodes
                )
            }
        } else {
            for child in children {
                if nodes.count >= maxNodes || Date() >= deadline { break }
                walkElement(
                    child,
                    depth: depth + 1,
                    maxDepth: maxDepth,
                    includeOffscreen: includeOffscreen,
                    windowBounds: windowBounds,
                    deadline: deadline,
                    inTabGroup: inTabGroup,
                    tabCounter: &tabCounter,
                    counter: &counter,
                    into: &nodes
                )
            }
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
    /// Filters to interactive/visible AX nodes ranked by focus proximity + tabs + window center and capped at `maxNodes` (default 45).
    /// Excludes raw `AXWindow` and giant container `AXGroup` nodes so System 1 never blindly clicks a whole window.
    func prunedForSystem1(maxNodes: Int = 45) -> [SemanticNode] {
        let interactiveRoles: Set<String> = [
            "AXButton", "AXTextField", "AXTextArea", "AXCheckBox",
            "AXMenuItem", "AXTab", "AXRadioButton", "AXLink",
            "AXPopUpButton", "AXSlider", "AXComboBox", "AXSearchField"
        ]
        let winCenter = windowBounds.center
        let windowArea = max(1.0, windowBounds.width * windowBounds.height)

        let candidates = nodes.filter { node in
            guard node.enabled else { return false }
            if node.role == "AXWindow" { return false }
            let nodeArea = node.bounds.width * node.bounds.height
            if node.role == "AXGroup" && nodeArea > windowArea * 0.70 { return false }
            let isInteractive = interactiveRoles.contains(node.role) || node.tabIndex != nil
            let hasName = !node.displayName.isEmpty && node.displayName != node.role
            return isInteractive || (node.focused && hasName)
        }

        let sorted = candidates.sorted { lhs, rhs in
            if lhs.focused != rhs.focused { return lhs.focused }
            let lhsHasTab = lhs.tabIndex != nil || lhs.subrole == "ocr_chrome"
            let rhsHasTab = rhs.tabIndex != nil || rhs.subrole == "ocr_chrome"
            if lhsHasTab != rhsHasTab { return lhsHasTab }
            if let lt = lhs.tabIndex, let rt = rhs.tabIndex, lt != rt {
                return lt < rt
            }
            let lhsInteractive = interactiveRoles.contains(lhs.role) && lhs.subrole != "ocr_text"
            let rhsInteractive = interactiveRoles.contains(rhs.role) && rhs.subrole != "ocr_text"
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
            if let tabIdx = node.tabIndex {
                shortRole = "tab#\(tabIdx)"
            } else if node.subrole == "ocr_chrome" {
                shortRole = "ui_tab"
            } else if node.subrole == "ocr_text" {
                shortRole = "ocr"
            } else {
                switch node.role {
                case "AXButton": shortRole = "btn"
                case "AXTextField", "AXTextArea", "AXSearchField": shortRole = "input"
                case "AXCheckBox": shortRole = "chk"
                case "AXMenuItem": shortRole = "menu"
                case "AXLink": shortRole = "link"
                case "AXPopUpButton", "AXComboBox": shortRole = "pop"
                case "AXTab", "AXRadioButton": shortRole = "tab"
                default: shortRole = node.role.replacingOccurrences(of: "AX", with: "").lowercased()
                }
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
