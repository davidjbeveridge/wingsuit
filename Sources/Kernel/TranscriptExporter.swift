import Foundation
import WingsuitCore

/// Persistent local exporters for Meeting Transcription Markdown logs and Dev Annotation bundles.
public final class TranscriptExporter: @unchecked Sendable {
    public let transcriptsDirectory: URL
    public let annotationsDirectory: URL
    private let queue = DispatchQueue(label: "com.wingsuit.transcript-exporter")

    public init(
        transcriptsDirectory: URL = WingsuitConfig.configRootDirectory.appendingPathComponent("transcripts", isDirectory: true),
        annotationsDirectory: URL = WingsuitConfig.configRootDirectory.appendingPathComponent("annotations", isDirectory: true)
    ) {
        self.transcriptsDirectory = transcriptsDirectory
        self.annotationsDirectory = annotationsDirectory
    }

    @discardableResult
    public func appendMeetingLine(
        _ text: String,
        speaker: String,
        appName: String? = nil,
        timestamp: Date = Date()
    ) throws -> URL {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let dateFormatter = DateFormatter()
        dateFormatter.locale = Locale(identifier: "en_US_POSIX")
        dateFormatter.dateFormat = "yyyy-MM-dd"
        let daySlug = dateFormatter.string(from: timestamp)

        let timeFormatter = DateFormatter()
        timeFormatter.locale = Locale(identifier: "en_US_POSIX")
        timeFormatter.dateFormat = "HH:mm:ss"
        let timeStr = timeFormatter.string(from: timestamp)

        let fileURL = transcriptsDirectory.appendingPathComponent("\(daySlug)-transcript.md", isDirectory: false)

        return try queue.sync {
            try FileManager.default.createDirectory(at: transcriptsDirectory, withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: fileURL.path) {
                let header = "# Wingsuit Meeting Transcript — \(daySlug)\n\n"
                try header.write(to: fileURL, atomically: true, encoding: .utf8)
            }
            let contextTag = appName.map { " (\($0))" } ?? ""
            let line = "- **[\(timeStr)] \(speaker)\(contextTag):** \(trimmed)\n"
            let handle = try FileHandle(forWritingTo: fileURL)
            defer { try? handle.close() }
            try handle.seekToEnd()
            if let data = line.data(using: .utf8) {
                try handle.write(contentsOf: data)
            }
            return fileURL
        }
    }

    @discardableResult
    public func saveDevAnnotationBundle(
        note: String,
        world: WorldState,
        timestamp: Date = Date()
    ) throws -> URL {
        let stampFormatter = DateFormatter()
        stampFormatter.locale = Locale(identifier: "en_US_POSIX")
        stampFormatter.dateFormat = "yyyyMMdd-HHmmss-SSS"
        let stamp = stampFormatter.string(from: timestamp)
        let bundleDir = annotationsDirectory.appendingPathComponent("annotation-\(stamp)", isDirectory: true)

        return try queue.sync {
            try FileManager.default.createDirectory(at: bundleDir, withIntermediateDirectories: true)

            if let jpeg = world.latestFrameJPEG, !jpeg.isEmpty {
                let imgURL = bundleDir.appendingPathComponent("screenshot.jpg", isDirectory: false)
                try jpeg.write(to: imgURL, options: .atomic)
            }

            let axNodes: [[String: Any]] = world.normalizedNodes.prefix(40).map { node in
                [
                    "id": node.id,
                    "role": node.role,
                    "name": node.name,
                    "rect": [
                        "x": node.normalizedRect.x,
                        "y": node.normalizedRect.y,
                        "width": node.normalizedRect.width,
                        "height": node.normalizedRect.height
                    ]
                ]
            }
            let metadata: [String: Any] = [
                "captured_at": ISO8601DateFormatter().string(from: timestamp),
                "note": note,
                "frontmost_app": world.frontmostApp?.name ?? "",
                "frontmost_bundle_id": world.frontmostApp?.bundleId ?? "",
                "window_title": world.windowTitle ?? "",
                "active_url": world.activeURL ?? "",
                "selected_text": world.selectedText ?? "",
                "has_screenshot": world.latestFrameJPEG != nil && !(world.latestFrameJPEG?.isEmpty ?? true),
                "ax_nodes": axNodes
            ]
            let jsonData = try JSONSerialization.data(withJSONObject: metadata, options: [.prettyPrinted, .sortedKeys])
            try jsonData.write(to: bundleDir.appendingPathComponent("annotation.json", isDirectory: false), options: .atomic)

            let md = """
            # Dev Annotation — \(stamp)

            - **App:** \(world.frontmostApp?.name ?? "Unknown") (\(world.frontmostApp?.bundleId ?? ""))
            - **Window:** \(world.windowTitle ?? "None")
            - **URL:** \(world.activeURL ?? "None")

            ## Note
            \(note)

            ## Selected Text
            \(world.selectedText ?? "_None_")
            """
            try md.write(to: bundleDir.appendingPathComponent("annotation.md", isDirectory: false), atomically: true, encoding: .utf8)
            return bundleDir
        }
    }
}
