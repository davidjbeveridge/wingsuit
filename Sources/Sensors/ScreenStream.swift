import CoreAudio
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
    private let onSystemAudioLevel: (@Sendable (Float) -> Void)?
    private let audioThrottle = OSAllocatedUnfairLock<Date>(initialState: .distantPast)

    init(
        eventBus: EventBus,
        displayBounds: SemanticRect,
        onSystemAudioLevel: (@Sendable (Float) -> Void)?
    ) {
        self.eventBus = eventBus
        self.displayBounds = displayBounds
        self.onSystemAudioLevel = onSystemAudioLevel
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        if type == .audio {
            guard CMSampleBufferDataIsReady(sampleBuffer),
                  CMSampleBufferGetNumSamples(sampleBuffer) > 0,
                  let rms = Self.computeAudioRMS(from: sampleBuffer) else {
                return
            }
            let now = Date()
            let shouldEmit = audioThrottle.withLock { last -> Bool in
                guard now.timeIntervalSince(last) >= 0.03 else { return false }
                last = now
                return true
            }
            if shouldEmit {
                onSystemAudioLevel?(rms)
            }
            return
        }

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

    private static func computeAudioRMS(from sampleBuffer: CMSampleBuffer) -> Float? {
        guard let fmt = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(fmt) else {
            return nil
        }
        let asbd = asbdPtr.pointee
        var neededSize = 0
        CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: &neededSize,
            bufferListOut: nil,
            bufferListSize: 0,
            blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: 0,
            blockBufferOut: nil
        )
        guard neededSize > 0 else { return nil }

        let rawPtr = UnsafeMutableRawPointer.allocate(
            byteCount: neededSize,
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { rawPtr.deallocate() }
        let ablPtr = rawPtr.assumingMemoryBound(to: AudioBufferList.self)
        var blockBuffer: CMBlockBuffer?
        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: ablPtr,
            bufferListSize: neededSize,
            blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: &blockBuffer
        )
        guard status == noErr else { return nil }

        let buffers = UnsafeMutableAudioBufferListPointer(ablPtr)
        let isFloat32 = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0 && asbd.mBitsPerChannel == 32
        let isInt16 = (asbd.mFormatFlags & kAudioFormatFlagIsSignedInteger) != 0 && asbd.mBitsPerChannel == 16
        guard isFloat32 || isInt16 else { return nil }

        var sumSquares: Float = 0
        var totalSamples = 0
        for buffer in buffers {
            guard let mData = buffer.mData else { continue }
            if isFloat32 {
                let count = min(Int(buffer.mDataByteSize) / MemoryLayout<Float32>.size, 2048)
                let ptr = mData.assumingMemoryBound(to: Float32.self)
                for i in 0..<count {
                    let s = ptr[i]
                    sumSquares += s * s
                }
                totalSamples += count
            } else if isInt16 {
                let count = min(Int(buffer.mDataByteSize) / MemoryLayout<Int16>.size, 2048)
                let ptr = mData.assumingMemoryBound(to: Int16.self)
                for i in 0..<count {
                    let s = Float(ptr[i]) / Float(Int16.max)
                    sumSquares += s * s
                }
                totalSamples += count
            }
        }
        guard totalSamples > 0 else { return nil }
        let rms = sqrt(sumSquares / Float(totalSamples))
        return min(1.0, max(0.0, rms * 10.0))
    }
}

/// Manages ScreenCaptureKit dirty-rect & system audio monitoring (`SCStream`) and on-demand PNG snapshot capture.
public final class ScreenStream: @unchecked Sendable {
    private struct State: @unchecked Sendable {
        var stream: SCStream?
        var output: DirtyRectStreamOutput?
        var onSystemAudioLevel: (@Sendable (Float) -> Void)?
    }

    private struct StreamBox: @unchecked Sendable {
        let stream: SCStream?
    }

    private let eventBus: EventBus
    private let lock = OSAllocatedUnfairLock(initialState: State())
    private let captureQueue = DispatchQueue(label: "com.wingsuit.screenstream", qos: .utility)
    private let audioQueue = DispatchQueue(label: "com.wingsuit.screenstream.audio", qos: .userInitiated)

    public init(eventBus: EventBus) {
        self.eventBus = eventBus
    }

    deinit {
        stopDirtyRectStream()
    }

    public func setOnSystemAudioLevel(_ handler: (@Sendable (Float) -> Void)?) {
        lock.withLock { $0.onSystemAudioLevel = handler }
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
        let hudWindows = content.windows.filter { window in
            guard window.owningApplication?.bundleIdentifier == selfBundleId else {
                return false
            }
            return window.windowLayer != 0 || (window.title ?? "").isEmpty
        }
        let filter = SCContentFilter(display: display, excludingWindows: hudWindows)

        let config = SCStreamConfiguration()
        config.width = display.width
        config.height = display.height
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(1, fpsCap)))
        config.showsCursor = false
        config.capturesAudio = true
        config.excludesCurrentProcessAudio = true

        let onAudio = lock.withLock { $0.onSystemAudioLevel }
        let stream = SCStream(filter: filter, configuration: config, delegate: nil)
        let output = DirtyRectStreamOutput(
            eventBus: eventBus,
            displayBounds: SemanticRect(display.frame),
            onSystemAudioLevel: onAudio
        )
        try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: captureQueue)
        try stream.addStreamOutput(output, type: .audio, sampleHandlerQueue: audioQueue)
        try await stream.startCapture()
        WingsuitLog.sensors.info("Started ScreenCaptureKit dirty-rect + system-audio stream (fpsCap=\(fpsCap))")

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
        let image = try await captureCGImage(cropRect: cropRect)
        return try encodeImage(image, type: .png, properties: nil)
    }

    public func captureJPEGSnapshot(
        cropRect: CGRect? = nil,
        maxDimension: Int = 1280,
        quality: CGFloat = 0.72
    ) async throws -> Data {
        let raw = try await captureCGImage(cropRect: cropRect)
        let scaled = downscaleCGImage(raw, maxDimension: maxDimension)
        let opts: NSDictionary = [kCGImageDestinationLossyCompressionQuality: quality]
        return try encodeImage(scaled, type: .jpeg, properties: opts)
    }

    private func captureCGImage(cropRect: CGRect? = nil) async throws -> CGImage {
        guard Self.hasScreenCapturePermission() else {
            throw ScreenStreamError.permissionDenied
        }

        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first else {
            throw ScreenStreamError.noDisplayAvailable
        }

        let selfBundleId = Bundle.main.bundleIdentifier ?? WingsuitConfig.bundleIdentifier
        let hudWindows = content.windows.filter { window in
            guard window.owningApplication?.bundleIdentifier == selfBundleId else {
                return false
            }
            return window.windowLayer != 0 || (window.title ?? "").isEmpty
        }
        let filter = SCContentFilter(display: display, excludingWindows: hudWindows)

        let config = SCStreamConfiguration()
        if let cropRect, !cropRect.isEmpty {
            let clipped = cropRect.intersection(display.frame)
            if !clipped.isNull && clipped.width >= 10 && clipped.height >= 10 {
                config.sourceRect = clipped
                config.width = max(1, Int(clipped.width))
                config.height = max(1, Int(clipped.height))
            } else {
                config.width = display.width
                config.height = display.height
            }
        } else {
            config.width = display.width
            config.height = display.height
        }
        config.showsCursor = true

        return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
    }

    private func downscaleCGImage(_ image: CGImage, maxDimension: Int) -> CGImage {
        let w = image.width
        let h = image.height
        let longest = max(w, h)
        guard maxDimension > 0, longest > maxDimension else { return image }
        let ratio = Double(maxDimension) / Double(longest)
        let newW = max(1, Int((Double(w) * ratio).rounded()))
        let newH = max(1, Int((Double(h) * ratio).rounded()))
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: newW,
            height: newH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else {
            return image
        }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: newW, height: newH))
        return ctx.makeImage() ?? image
    }

    private func encodeImage(_ image: CGImage, type: UTType, properties: NSDictionary?) throws -> Data {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else {
            throw ScreenStreamError.pngEncodingFailed
        }
        CGImageDestinationAddImage(destination, image, properties)
        guard CGImageDestinationFinalize(destination) else {
            throw ScreenStreamError.pngEncodingFailed
        }
        return data as Data
    }
}
