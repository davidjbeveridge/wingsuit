import CoreGraphics
import CoreMedia
import Foundation
import ImageIO
import os
@preconcurrency import ScreenCaptureKit
import UniformTypeIdentifiers
import WingsuitCore

public enum ScreenStreamError: Error, LocalizedError, Sendable {
    case noDisplayAvailable
    case permissionDenied
    case pngEncodingFailed

    public var errorDescription: String? {
        switch self {
        case .noDisplayAvailable:
            return "No active display found for ScreenCaptureKit."
        case .permissionDenied:
            return "Screen Recording permission is not granted."
        case .pngEncodingFailed:
            return "Failed to encode captured CGImage to PNG."
        }
    }
}

private final class DirtyRectStreamOutput: NSObject, SCStreamOutput, @unchecked Sendable {
    private let eventBus: EventBus
    private let displayBounds: SemanticRect

    init(eventBus: EventBus, displayBounds: SemanticRect) {
        self.eventBus = eventBus
        self.displayBounds = displayBounds
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen else { return }
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let first = attachments.first,
              let dirtyRectsRaw = first[.dirtyRects] as? [Any] else {
            return
        }

        let rects: [SemanticRect] = dirtyRectsRaw.compactMap { entry in
            if let dict = entry as? NSDictionary, let cgRect = CGRect(dictionaryRepresentation: dict) {
                return SemanticRect(cgRect)
            }
            if let value = entry as? NSValue {
                return SemanticRect(value.rectValue)
            }
            return nil
        }.filter { $0.width > 1 && $0.height > 1 }

        if !rects.isEmpty {
            eventBus.publish(.dirtyRectsDetected(rects: rects, displayBounds: displayBounds))
        }
    }
}

/// Manages ScreenCaptureKit dirty-rect delta monitoring (`SCStream`) and on-demand PNG snapshot capture.
public final class ScreenStream: @unchecked Sendable {
    private struct State: @unchecked Sendable {
        var stream: SCStream?
        var output: DirtyRectStreamOutput?
    }

    private struct StreamBox: @unchecked Sendable {
        let stream: SCStream?
    }

    private let eventBus: EventBus
    private let lock = OSAllocatedUnfairLock(initialState: State())
    private let captureQueue = DispatchQueue(label: "com.wingsuit.screenstream", qos: .utility)

    public init(eventBus: EventBus) {
        self.eventBus = eventBus
    }

    deinit {
        stopDirtyRectStream()
    }

    public static func hasScreenCapturePermission() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    @discardableResult
    public static func requestScreenCapturePermission() -> Bool {
        CGRequestScreenCaptureAccess()
    }

    public func startDirtyRectStream(fpsCap: Int = 15) async throws {
        guard Self.hasScreenCapturePermission() else {
            throw ScreenStreamError.permissionDenied
        }

        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first else {
            throw ScreenStreamError.noDisplayAvailable
        }

        let selfBundleId = Bundle.main.bundleIdentifier ?? WingsuitConfig.bundleIdentifier
        let excludedApps = content.applications.filter { $0.bundleIdentifier == selfBundleId }
        let filter = SCContentFilter(display: display, excludingApplications: excludedApps, exceptingWindows: [])

        let config = SCStreamConfiguration()
        config.width = display.width
        config.height = display.height
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(1, fpsCap)))
        config.showsCursor = false
        config.capturesAudio = false

        let stream = SCStream(filter: filter, configuration: config, delegate: nil)
        let output = DirtyRectStreamOutput(
            eventBus: eventBus,
            displayBounds: SemanticRect(display.frame)
        )
        try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: captureQueue)
        try await stream.startCapture()
        WingsuitLog.sensors.info("Started ScreenCaptureKit dirty-rect stream (fpsCap=\(fpsCap))")

        let previous = lock.withLock { state -> StreamBox in
            let old = state.stream
            state.stream = stream
            state.output = output
            return StreamBox(stream: old)
        }
        if let prev = previous.stream {
            try? await prev.stopCapture()
        }
    }

    public func stopDirtyRectStream() {
        let existing = lock.withLock { state -> StreamBox in
            let s = state.stream
            state.stream = nil
            state.output = nil
            return StreamBox(stream: s)
        }
        if let stream = existing.stream {
            Task.detached(priority: .utility) {
                try? await stream.stopCapture()
                WingsuitLog.sensors.info("Stopped ScreenCaptureKit dirty-rect stream")
            }
        }
    }

    public func capturePNGSnapshot(cropRect: CGRect? = nil) async throws -> Data {
        guard Self.hasScreenCapturePermission() else {
            throw ScreenStreamError.permissionDenied
        }

        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first else {
            throw ScreenStreamError.noDisplayAvailable
        }

        let selfBundleId = Bundle.main.bundleIdentifier ?? WingsuitConfig.bundleIdentifier
        let excludedApps = content.applications.filter { $0.bundleIdentifier == selfBundleId }
        let filter = SCContentFilter(display: display, excludingApplications: excludedApps, exceptingWindows: [])

        let config = SCStreamConfiguration()
        if let cropRect, !cropRect.isEmpty {
            config.sourceRect = cropRect
            config.width = max(1, Int(cropRect.width))
            config.height = max(1, Int(cropRect.height))
        } else {
            config.width = display.width
            config.height = display.height
        }
        config.showsCursor = true

        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        return try encodePNG(image)
    }

    private func encodePNG(_ image: CGImage) throws -> Data {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            throw ScreenStreamError.pngEncodingFailed
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw ScreenStreamError.pngEncodingFailed
        }
        return data as Data
    }
}
