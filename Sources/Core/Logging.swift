@preconcurrency import Dispatch
import Foundation
import os
import OSLog

/// Native macOS Unified Logging (`os.Logger`) categories under subsystem `com.wingsuit.app`.
public enum WingsuitLog {
    public static let subsystem = "com.wingsuit.app"
    public static let logStreamCommand = "log stream --predicate 'subsystem == \"com.wingsuit.app\"' --info --debug"

    public static let app = Logger(subsystem: subsystem, category: "app")
    public static let ui = Logger(subsystem: subsystem, category: "ui")
    public static let sensors = Logger(subsystem: subsystem, category: "sensors")
    public static let arbitration = Logger(subsystem: subsystem, category: "arbitration")
    public static let actuators = Logger(subsystem: subsystem, category: "actuators")
    public static let routing = Logger(subsystem: subsystem, category: "routing")
    public static let watchdog = Logger(subsystem: subsystem, category: "watchdog")
}

public enum LogSeverity: String, Codable, Sendable, CaseIterable, Identifiable {
    case debug
    case info
    case notice
    case error
    case fault

    public var id: String { rawValue }

    public var rank: Int {
        switch self {
        case .debug: return 0
        case .info: return 1
        case .notice: return 2
        case .error: return 3
        case .fault: return 4
        }
    }
}

public struct LogEntry: Sendable, Identifiable, Equatable {
    public let id: String
    public let timestamp: Date
    public let category: String
    public let level: LogSeverity
    public let message: String

    public init(
        id: String = UUID().uuidString,
        timestamp: Date,
        category: String,
        level: LogSeverity,
        message: String
    ) {
        self.id = id
        self.timestamp = timestamp
        self.category = category
        self.level = level
        self.message = message
    }
}

/// Queries recent Unified Logging entries for the running Wingsuit process and exports diagnostic logs.
public enum WingsuitDiagnostics {
    public static var logsDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/Wingsuit", isDirectory: true)
    }

    public static func fetchRecentEntries(sinceSeconds: TimeInterval = 3600, maxCount: Int = 500) -> [LogEntry] {
        do {
            let store = try OSLogStore(scope: .currentProcessIdentifier)
            let startDate = Date().addingTimeInterval(-sinceSeconds)
            let position = store.position(date: startDate)
            let predicate = NSPredicate(format: "subsystem == %@", WingsuitLog.subsystem)
            let rawEntries = try store.getEntries(at: position, matching: predicate)

            var results: [LogEntry] = []
            for item in rawEntries {
                guard let entry = item as? OSLogEntryLog else { continue }
                let severity: LogSeverity
                switch entry.level {
                case .debug: severity = .debug
                case .info: severity = .info
                case .notice: severity = .notice
                case .error: severity = .error
                case .fault: severity = .fault
                default: severity = .info
                }
                results.append(LogEntry(
                    id: "\(entry.date.timeIntervalSince1970)-\(results.count)",
                    timestamp: entry.date,
                    category: entry.category,
                    level: severity,
                    message: entry.composedMessage
                ))
            }
            if results.count > maxCount {
                return Array(results.suffix(maxCount))
            }
            return results
        } catch {
            return [
                LogEntry(
                    timestamp: Date(),
                    category: "app",
                    level: .error,
                    message: "Unable to read OSLogStore: \(error.localizedDescription)"
                )
            ]
        }
    }

    public static func exportLogsToFile(sinceSeconds: TimeInterval = 3600) throws -> URL {
        try FileManager.default.createDirectory(at: logsDirectory, withIntermediateDirectories: true)
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let stamp = formatter.string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let outURL = logsDirectory.appendingPathComponent("wingsuit-diagnostics-\(stamp).log")

        let entries = fetchRecentEntries(sinceSeconds: sinceSeconds, maxCount: 2000)
        var lines: [String] = [
            "Wingsuit Diagnostic Log Export",
            "Generated: \(formatter.string(from: Date()))",
            "Subsystem: \(WingsuitLog.subsystem)",
            "CLI Stream: \(WingsuitLog.logStreamCommand)",
            String(repeating: "=", count: 72)
        ]

        for entry in entries {
            lines.append("[\(formatter.string(from: entry.timestamp))] [\(entry.level.rawValue.uppercased())] [\(entry.category)] \(entry.message)")
        }

        let body = lines.joined(separator: "\n") + "\n"
        try body.write(to: outURL, atomically: true, encoding: .utf8)
        return outURL
    }
}

/// Non-blocking background watchdog that pings the main queue and logs `.fault` events if the main thread stalls.
public final class MainThreadWatchdog: @unchecked Sendable {
    private struct State: @unchecked Sendable {
        var timer: DispatchSourceTimer?
        var pendingPingAt: Date?
    }

    private let intervalSeconds: TimeInterval
    private let stallThresholdSeconds: TimeInterval
    private let queue = DispatchQueue(label: "com.wingsuit.watchdog", qos: .utility)
    private let lock = OSAllocatedUnfairLock(initialState: State())

    public init(intervalSeconds: TimeInterval = 2.0, stallThresholdSeconds: TimeInterval = 1.5) {
        self.intervalSeconds = intervalSeconds
        self.stallThresholdSeconds = stallThresholdSeconds
    }

    deinit {
        stop()
    }

    public func start() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + intervalSeconds, repeating: intervalSeconds)
        timer.setEventHandler { [weak self] in
            self?.tick()
        }

        let previous = lock.withLock { state -> TimerBox in
            let old = state.timer
            state.timer = timer
            state.pendingPingAt = nil
            return TimerBox(timer: old)
        }
        previous.timer?.cancel()
        timer.resume()
        WingsuitLog.watchdog.info("MainThreadWatchdog started (interval=\(self.intervalSeconds, privacy: .public)s, threshold=\(self.stallThresholdSeconds, privacy: .public)s)")
    }

    public func stop() {
        let prev = lock.withLock { state -> TimerBox in
            let old = state.timer
            state.timer = nil
            state.pendingPingAt = nil
            return TimerBox(timer: old)
        }
        prev.timer?.cancel()
    }

    private struct TimerBox: @unchecked Sendable {
        let timer: DispatchSourceTimer?
    }

    private func tick() {
        let now = Date()
        let stalledDuration = lock.withLock { state -> TimeInterval? in
            if let pending = state.pendingPingAt {
                return now.timeIntervalSince(pending)
            }
            state.pendingPingAt = now
            return nil
        }

        if let stalledDuration {
            if stalledDuration >= stallThresholdSeconds {
                WingsuitLog.watchdog.fault("Main thread unresponsive for \(stalledDuration, format: .fixed(precision: 2), privacy: .public)s")
            }
            return
        }

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let elapsed = self.lock.withLock { state -> TimeInterval? in
                guard let sentAt = state.pendingPingAt else { return nil }
                state.pendingPingAt = nil
                return Date().timeIntervalSince(sentAt)
            }
            if let elapsed, elapsed >= self.stallThresholdSeconds {
                WingsuitLog.watchdog.error("Main thread dispatch latency spike: \(elapsed, format: .fixed(precision: 2), privacy: .public)s")
            }
        }
    }
}
