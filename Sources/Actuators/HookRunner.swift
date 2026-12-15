import Foundation
import WingsuitCore

public struct HookDecision: Codable, Sendable, Equatable {
    public let allow: Bool
    public let reason: String?

    public init(allow: Bool, reason: String? = nil) {
        self.allow = allow
        self.reason = reason
    }
}

public enum HookError: Error, LocalizedError, Sendable {
    case scriptNotFound(String)
    case timedOut(String)
    case nonZeroExit(Int32, String)

    public var errorDescription: String? {
        switch self {
        case .scriptNotFound(let path):
            return "Hook script not found: \(path)"
        case .timedOut(let path):
            return "Hook script timed out: \(path)"
        case .nonZeroExit(let code, let stderr):
            return "Hook exited with \(code): \(stderr)"
        }
    }
}

/// Runs lifecycle shell hooks (`stdin` JSON -> `stdout` JSON) with timeout protection.
public final class HookRunner: Sendable {
    private let timeoutSeconds: TimeInterval

    public init(timeoutSeconds: TimeInterval = 5.0) {
        self.timeoutSeconds = timeoutSeconds
    }

    public func evaluatePolicy(scriptPath: String?, payload: [String: JSONValue]) async -> HookDecision {
        guard let scriptPath, !scriptPath.isEmpty else {
            return HookDecision(allow: true)
        }

        let expanded = WingsuitConfig.expandTilde(scriptPath)
        guard FileManager.default.isExecutableFile(atPath: expanded) else {
            return HookDecision(allow: true)
        }

        do {
            let inputData = try JSONEncoder().encode(payload)
            let stdoutData = try await runScript(at: expanded, stdinData: inputData)
            if let decision = try? JSONDecoder().decode(HookDecision.self, from: stdoutData) {
                return decision
            }
            return HookDecision(allow: false, reason: "Hook returned invalid policy JSON.")
        } catch {
            return HookDecision(allow: false, reason: error.localizedDescription)
        }
    }

    public func transformPayload(scriptPath: String?, payload: [String: JSONValue]) async -> [String: JSONValue] {
        guard let scriptPath, !scriptPath.isEmpty else {
            return payload
        }
        let expanded = WingsuitConfig.expandTilde(scriptPath)
        guard FileManager.default.isExecutableFile(atPath: expanded) else {
            return payload
        }

        do {
            let inputData = try JSONEncoder().encode(payload)
            let stdoutData = try await runScript(at: expanded, stdinData: inputData)
            if let updated = try? JSONDecoder().decode([String: JSONValue].self, from: stdoutData) {
                return updated
            }
        } catch {
            // Fall back to original payload if enrichment hook fails.
        }
        return payload
    }

    public func notifyLifecycle(scriptPath: String?, payload: [String: JSONValue]) async {
        guard let scriptPath, !scriptPath.isEmpty else { return }
        let expanded = WingsuitConfig.expandTilde(scriptPath)
        guard FileManager.default.isExecutableFile(atPath: expanded) else { return }
        if let inputData = try? JSONEncoder().encode(payload) {
            _ = try? await runScript(at: expanded, stdinData: inputData)
        }
    }

    private func runScript(at path: String, stdinData: Data) async throws -> Data {
        guard FileManager.default.fileExists(atPath: path) else {
            throw HookError.scriptNotFound(path)
        }

        return try await withCheckedThrowingContinuation { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = ["bash", path]

            let stdinPipe = Pipe()
            let stdoutPipe = Pipe()
            let stderrPipe = Pipe()
            process.standardInput = stdinPipe
            process.standardOutput = stdoutPipe
            process.standardError = stderrPipe

            let timeout = timeoutSeconds
            let queue = DispatchQueue(label: "com.wingsuit.hook.\(UUID().uuidString)", qos: .utility)

            queue.async {
                do {
                    try process.run()
                } catch {
                    continuation.resume(throwing: error)
                    return
                }

                stdinPipe.fileHandleForWriting.write(stdinData)
                try? stdinPipe.fileHandleForWriting.close()

                let timer = DispatchSource.makeTimerSource(queue: queue)
                var didTimeout = false
                timer.schedule(deadline: .now() + timeout)
                timer.setEventHandler {
                    if process.isRunning {
                        didTimeout = true
                        process.terminate()
                    }
                }
                timer.resume()

                process.waitUntilExit()
                timer.cancel()

                if didTimeout {
                    continuation.resume(throwing: HookError.timedOut(path))
                    return
                }

                let stdoutData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                let stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()

                if process.terminationStatus != 0 {
                    let errStr = String(data: stderrData, encoding: .utf8) ?? ""
                    continuation.resume(throwing: HookError.nonZeroExit(process.terminationStatus, errStr))
                    return
                }
                continuation.resume(returning: stdoutData)
            }
        }
    }
}
