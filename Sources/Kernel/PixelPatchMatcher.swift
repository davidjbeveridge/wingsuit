import CoreGraphics
import Foundation
import ImageIO

/// Deterministic pre-flight and post-action pixel-patch comparator operating in normalized `0..1000` coordinates.
public enum PixelPatchMatcher {
    private static let patchSize = 48
    private static let thumbWidth = 64
    private static let thumbHeight = 36

    public static func decodeCGImage(from data: Data) -> CGImage? {
        guard !data.isEmpty,
              let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            return nil
        }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    /// Computes Mean Absolute Difference (`0.0...1.0`) for a `48x48` patch centered at `point` (`0..1000` coords).
    public static func patchDifference(
        before beforeData: Data,
        after afterData: Data,
        at point: NormalizedPoint
    ) -> Double? {
        guard let beforeImg = decodeCGImage(from: beforeData),
              let afterImg = decodeCGImage(from: afterData) else {
            return nil
        }
        guard let patchA = samplePatchPixels(image: beforeImg, at: point),
              let patchB = samplePatchPixels(image: afterImg, at: point),
              patchA.count == patchB.count,
              !patchA.isEmpty else {
            return nil
        }
        return meanAbsoluteDifference(patchA, patchB)
    }

    /// Computes normalized Mean Absolute Difference (`0.0...1.0`) across full frames downsampled to `64x36`.
    public static func frameDifference(before beforeData: Data, after afterData: Data) -> Double? {
        guard let beforeImg = decodeCGImage(from: beforeData),
              let afterImg = decodeCGImage(from: afterData) else {
            return nil
        }
        guard let a = rasterize(image: beforeImg, width: thumbWidth, height: thumbHeight),
              let b = rasterize(image: afterImg, width: thumbWidth, height: thumbHeight),
              a.count == b.count,
              !a.isEmpty else {
            return nil
        }
        return meanAbsoluteDifference(a, b)
    }

    /// Returns `true` when the local pixel patch around `point` still visually matches (`diff <= tolerance`).
    public static func patchesMatch(
        before beforeData: Data,
        after afterData: Data,
        at point: NormalizedPoint,
        tolerance: Double = 0.035
    ) -> Bool {
        guard let diff = patchDifference(before: beforeData, after: afterData, at: point) else {
            return true
        }
        return diff <= tolerance
    }

    private static func samplePatchPixels(image: CGImage, at point: NormalizedPoint) -> [UInt8]? {
        let w = image.width
        let h = image.height
        guard w > 0, h > 0 else { return nil }

        let center = CoordinateSpaceMapper.toPixelPoint(point, pixelWidth: w, pixelHeight: h)
        let cropW = min(patchSize, w)
        let cropH = min(patchSize, h)
        let originX = max(0, min(Double(w - cropW), (center.x - Double(cropW) / 2.0).rounded()))
        let originY = max(0, min(Double(h - cropH), (center.y - Double(cropH) / 2.0).rounded()))
        let cropRect = CGRect(x: originX, y: originY, width: Double(cropW), height: Double(cropH))

        guard let cropped = image.cropping(to: cropRect) else { return nil }
        return rasterize(image: cropped, width: patchSize, height: patchSize)
    }

    private static func rasterize(image: CGImage, width: Int, height: Int) -> [UInt8]? {
        let bytesPerRow = width * 4
        var buffer = [UInt8](repeating: 0, count: bytesPerRow * height)
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: &buffer,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: bytesPerRow,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return nil
        }
        ctx.interpolationQuality = .low
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return buffer
    }

    private static func meanAbsoluteDifference(_ a: [UInt8], _ b: [UInt8]) -> Double {
        var totalDiff: Int = 0
        let count = a.count
        var i = 0
        while i < count {
            // Compare RGB channels, skip alpha channel for stability.
            totalDiff += abs(Int(a[i]) - Int(b[i]))
            totalDiff += abs(Int(a[i + 1]) - Int(b[i + 1]))
            totalDiff += abs(Int(a[i + 2]) - Int(b[i + 2]))
            i += 4
        }
        let channels = max(1, (count / 4) * 3)
        return Double(totalDiff) / Double(channels * 255)
    }
}
