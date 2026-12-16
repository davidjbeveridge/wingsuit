import Foundation
import os
import WingsuitCore

public struct TraceRecord: Codable, Sendable {
    public let id: String
    public let timestamp: Date
    public let engineId: String
    public let profileId: String
    public let transcript: String
    public let frontmostApp: String?
    public let windowTitle: String?
    public let stepCount: Int
    public let finalOutcome: String
    public let durationMs: Int
}

/// Optional offline trace recorder saving scrubbed execution summaries to `~/.config/wingsuit/traces/`.
public final class TraceRecorder: @unchecked Sendable {
    private let directory: URL
    private let lock = OSAllocatedUnfairLock<Bool>(initialState: false)

    public init(directory: URL = WingsuitConfig.tracesDirectory, enabled: Bool = false) {
        self.directory = directory
        self.lock.withLock { $0 = enabled }
    }

    public func setEnabled(_ enabled: Bool) {
        lock.withLock { $0 = enabled }
    }

    public func record(
        engineId: String,
        profileId: String,
        goal: UserGoal,
        world: WorldState,
        history: [StepOutcome],
        finalOutcome: String
    ) {
        let enabled = lock.withLock { $0 }
        guard enabled else { return }

        let elapsed = Int(Date().timeIntervalSince(goal.startedAt) * 1000.0)
        let entry = TraceRecord(
            id: UUID().uuidString,
            timestamp: Date(),
            engineId: engineId,
            profileId: profileId,
            transcript: SecretScrubber.scrub(goal.packet.transcript, maxLength: 240),
            frontmostApp: world.frontmostApp?.name,
            windowTitle: world.windowTitle,
            stepCount: history.count,
            finalOutcome: finalOutcome,
            durationMs: max(0, elapsed)
        )

        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(entry)
            let fileURL = directory.appendingPathComponent("\(entry.id).json")
            try data.write(to: fileURL, options: .atomic)
        } catch {
            WingsuitLog.routing.debug("TraceRecorder skipped write: \(error.localizedDescription, privacy: .public)")
        }
    }
}
