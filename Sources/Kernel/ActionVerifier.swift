import Foundation

/// Layer 5: Closed-loop verification, duplicate-action blocking, and hard circuit breakers.
public final class CircuitBreakerState: @unchecked Sendable {
    public let maxLocalRetries: Int
    public let maxReplans: Int
    public let maxElapsedSeconds: TimeInterval

    public private(set) var replanCount: Int = 0
    public private(set) var localRetryCount: Int = 0
    public private(set) var lastUnverifiedSignature: String?
    public private(set) var seenStateHashes: [String] = []
    public let startedAt: Date

    public init(
        maxLocalRetries: Int = 2,
        maxReplans: Int = 4,
        maxElapsedSeconds: TimeInterval = 20.0,
        startedAt: Date = Date()
    ) {
        self.maxLocalRetries = maxLocalRetries
        self.maxReplans = maxReplans
        self.maxElapsedSeconds = maxElapsedSeconds
        self.startedAt = startedAt
    }

    public static func attemptSignature(for batch: [ActionCommand], world: WorldState) -> String {
        let win = world.windowTitle ?? world.frontmostApp?.bundleId ?? "desktop"
        let parts = batch.map { cmd -> String in
            if let nid = cmd.nodeId {
                return "\(cmd.tool)@\(nid)"
            }
            if let pt = cmd.normalizedPoint {
                // Quantize to ~1% buckets so micro-jitter still catches duplicate blind clicks.
                return "\(cmd.tool)@\(pt.x / 10),\(pt.y / 10)"
            }
            let argDesc = cmd.arguments.sorted(by: { $0.key < $1.key }).map { "\($0.key)=\($0.value)" }.joined(separator: ",")
            return "\(cmd.tool)[\(argDesc)]"
        }
        return "\(win)::" + parts.joined(separator: ";")
    }

    public func checkBeforeExecuting(batch: [ActionCommand], world: WorldState, now: Date = Date()) -> String? {
        if now.timeIntervalSince(startedAt) > maxElapsedSeconds {
            return "Circuit breaker: exceeded \(Int(maxElapsedSeconds))s goal budget."
        }
        let sig = Self.attemptSignature(for: batch, world: world)
        if let blockedSig = lastUnverifiedSignature, blockedSig == sig {
            return "Blocked duplicate action '\(sig)' after previous attempt produced no visible change."
        }
        return nil
    }

    public func recordOutcome(batch: [ActionCommand], beforeWorld: WorldState, afterWorld: WorldState, verdict: VerificationVerdict) {
        let sig = Self.attemptSignature(for: batch, world: beforeWorld)
        switch verdict {
        case .noVisibleChange:
            lastUnverifiedSignature = sig
            replanCount += 1
        case .targetMoved:
            localRetryCount += 1
        case .diverged:
            lastUnverifiedSignature = nil
            replanCount += 1
        case .verified:
            lastUnverifiedSignature = nil
            localRetryCount = 0
        default:
            break
        }
        if !afterWorld.stateHash.isEmpty {
            seenStateHashes.append(afterWorld.stateHash)
        }
    }

    public func tripReasonIfExhausted() -> String? {
        if localRetryCount > maxLocalRetries {
            return "Circuit breaker: target shifted more than \(maxLocalRetries) times."
        }
        if replanCount > maxReplans {
            return "Circuit breaker: exceeded \(maxReplans) replans without completing goal."
        }
        if seenStateHashes.count >= 4 {
            let tail = Array(seenStateHashes.suffix(4))
            if tail[0] == tail[2] && tail[1] == tail[3] && tail[0] != tail[1] {
                return "Circuit breaker: detected oscillating UI state loop."
            }
        }
        return nil
    }
}

public enum ActionVerifier {
    /// Verifies an executed action batch by inspecting OS state diffs + pixel-patch diffs (with a 120ms settle recheck).
    public static func verify(
        batch: [ActionCommand],
        expectation: PostCondition?,
        outcome: ActionPipelineOutcome,
        beforeWorld: WorldState,
        screenDriver: KernelScreenDriver,
        settleDelayMs: Int = 120
    ) async -> (verdict: VerificationVerdict, afterWorld: WorldState) {
        switch outcome {
        case .requiresConfirmation(let reason):
            return (.requiresConfirmation(detail: reason), beforeWorld)
        case .yieldedToHuman:
            return (.yieldedToHuman, beforeWorld)
        case .blocked(let reason):
            return (.blocked(reason: reason), beforeWorld)
        case .targetMoved(let reason):
            let refreshed = await screenDriver.captureWorldState(includeFrame: true)
            return (.targetMoved(detail: reason), refreshed)
        case .failed(let reason):
            let refreshed = await screenDriver.captureWorldState(includeFrame: true)
            return (.diverged(detail: reason), refreshed)
        case .executed(_, let summary):
            let hasMutating = batch.contains(where: \.mutatesState)
            if !hasMutating || expectation?.expectScreenChange == false {
                return (.verified(summary: summary), beforeWorld)
            }

            var afterWorld = await screenDriver.captureWorldState(includeFrame: true)
            if isVerifiedChange(batch: batch, expectation: expectation, before: beforeWorld, after: afterWorld) {
                return (.verified(summary: summary), afterWorld)
            }

            // Recheck once after brief UI animation settle window (Opensky guard pattern).
            if settleDelayMs > 0 {
                try? await Task.sleep(for: .milliseconds(settleDelayMs))
                afterWorld = await screenDriver.captureWorldState(includeFrame: true)
                if isVerifiedChange(batch: batch, expectation: expectation, before: beforeWorld, after: afterWorld) {
                    return (.verified(summary: summary), afterWorld)
                }
            }

            if let expectedApp = expectation?.expectedAppName?.lowercased(),
               let currentApp = afterWorld.frontmostApp?.name.lowercased(),
               !currentApp.contains(expectedApp) {
                return (.diverged(detail: "Expected '\(expectedApp)' in focus, saw '\(currentApp)'."), afterWorld)
            }

            return (.noVisibleChange(detail: "No visible change detected after '\(batch.map(\.tool).joined(separator: ", "))'. Do not repeat the exact same click."), afterWorld)
        }
    }

    private static func isVerifiedChange(
        batch: [ActionCommand],
        expectation: PostCondition?,
        before: WorldState,
        after: WorldState
    ) -> Bool {
        if let expectedApp = expectation?.expectedAppName?.lowercased() {
            let currentApp = after.frontmostApp?.name.lowercased() ?? ""
            if currentApp.contains(expectedApp) { return true }
        }
        if let expectedWin = expectation?.expectedWindowTitleSubstring?.lowercased() {
            let currentWin = after.windowTitle?.lowercased() ?? ""
            if currentWin.contains(expectedWin) { return true }
        }

        if before.frontmostApp?.bundleId != after.frontmostApp?.bundleId {
            return true
        }
        if before.windowTitle != after.windowTitle {
            return true
        }
        if !before.stateHash.isEmpty && !after.stateHash.isEmpty && before.stateHash != after.stateHash {
            return true
        }

        if let f1 = before.latestFrameJPEG, let f2 = after.latestFrameJPEG {
            if let clickCmd = batch.first(where: { $0.tool.contains("click") }) {
                let pt = clickCmd.normalizedPoint ?? clickCmd.nodeId.flatMap { before.node(id: $0)?.normalizedRect.center }
                if let pt, let patchDiff = PixelPatchMatcher.patchDifference(before: f1, after: f2, at: pt), patchDiff > 0.035 {
                    return true
                }
            }
            if let globalDiff = PixelPatchMatcher.frameDifference(before: f1, after: f2), globalDiff > 0.012 {
                return true
            }
        }

        return false
    }
}
