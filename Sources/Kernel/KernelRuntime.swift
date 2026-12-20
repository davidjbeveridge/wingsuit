import Foundation
import os
import WingsuitCore

/// Top-level coordinator binding Layers 1 -> 2 -> 3 (`CognitiveEngine`) -> 4 (`ActionPipeline`) -> 5 (`ActionVerifier`).
public final class KernelRuntime: @unchecked Sendable {
    private let screenDriver: KernelScreenDriver
    private let inputDriver: KernelInputDriver
    private let hudSink: KernelHUDSink
    private let capabilityRegistry: CapabilityRegistry
    private let actionPipeline: ActionPipeline
    private let traceRecorder: TraceRecorder
    private let transcriptExporter: TranscriptExporter

    private struct PendingConfirmation: Sendable {
        let batch: [ActionCommand]
        let expectation: PostCondition?
        let world: WorldState
        let profile: WorkspaceProfile
        let mode: ModeManifest
        let createdAt: Date
    }

    private struct State: Sendable {
        var engine: (any CognitiveEngine)?
        var profile: WorkspaceProfile = WorkspaceProfile.preset(for: .desktopPilot)
        var predictivePaintGraceMs: Int = 300
        var verifySettleDelayMs: Int = 120
        var pendingConfirmation: PendingConfirmation?
    }

    private let lock = OSAllocatedUnfairLock<State>(initialState: State())

    public init(
        engine: any CognitiveEngine,
        profile: WorkspaceProfile = WorkspaceProfile.preset(for: .desktopPilot),
        screenDriver: KernelScreenDriver,
        inputDriver: KernelInputDriver,
        hudSink: KernelHUDSink,
        capabilityRegistry: CapabilityRegistry = CapabilityRegistry(),
        traceRecorder: TraceRecorder = TraceRecorder(),
        transcriptExporter: TranscriptExporter = TranscriptExporter(),
        predictivePaintGraceMs: Int = 300,
        verifySettleDelayMs: Int = 120
    ) {
        self.screenDriver = screenDriver
        self.inputDriver = inputDriver
        self.hudSink = hudSink
        self.capabilityRegistry = capabilityRegistry
        self.actionPipeline = ActionPipeline(
            screenDriver: screenDriver,
            inputDriver: inputDriver,
            hudSink: hudSink
        )
        self.traceRecorder = traceRecorder
        self.transcriptExporter = transcriptExporter
        self.lock.withLock { state in
            state.engine = engine
            state.profile = profile
            state.predictivePaintGraceMs = predictivePaintGraceMs
            state.verifySettleDelayMs = verifySettleDelayMs
        }
    }

    public func configure(
        engine: any CognitiveEngine,
        profile: WorkspaceProfile,
        predictivePaintGraceMs: Int,
        traceRecordingEnabled: Bool
    ) {
        traceRecorder.setEnabled(traceRecordingEnabled)
        lock.withLock { state in
            state.engine = engine
            state.profile = profile
            state.predictivePaintGraceMs = predictivePaintGraceMs
        }
    }

    public func currentEngineId() -> String {
        lock.withLock { $0.engine?.id ?? "none" }
    }

    public func currentProfile() -> WorkspaceProfile {
        lock.withLock { $0.profile }
    }

    /// Phase A: Speculative non-destructive hint on partial speech.
    public func handlePartial(packet: InputPacket) async {
        let engine = lock.withLock { $0.engine }
        guard let engine else { return }
        let world = await screenDriver.captureWorldState(includeFrame: false)
        if let hint = await engine.speculate(partial: packet, world: world) {
            hudSink.paintPreview(hint, world: world)
        } else {
            hudSink.clearPreview()
        }
    }

    /// Phase B: Closed-loop execution with verification and circuit breakers.
    @discardableResult
    public func handleCommitted(
        packet: InputPacket,
        mode: ModeManifest,
        conversationHistory: [UtteranceRecord] = []
    ) async -> String {
        hudSink.clearPreview()
        inputDriver.clearHumanYieldForExplicitCommand()

        let snapshotConfig = lock.withLock { ($0.engine, $0.profile, $0.predictivePaintGraceMs, $0.verifySettleDelayMs) }
        guard let engine = snapshotConfig.0 else {
            return "No CognitiveEngine configured."
        }
        let profile = snapshotConfig.1
        let graceMs = snapshotConfig.2
        let settleDelayMs = snapshotConfig.3

        // Pending destructive-action confirmation resume / cancel flow (20s TTL).
        let normalizedTranscript = packet.transcript
            .lowercased()
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
        let pending = lock.withLock { state -> PendingConfirmation? in
            guard let item = state.pendingConfirmation else { return nil }
            if Date().timeIntervalSince(item.createdAt) > 20.0 {
                state.pendingConfirmation = nil
                return nil
            }
            return item
        }
        if let pending {
            let confirmWords: Set<String> = ["confirm", "yes", "proceed", "approve", "do it", "go ahead", "execute"]
            let cancelWords: Set<String> = ["cancel", "no", "stop", "abort", "never mind", "dont", "don't"]
            if confirmWords.contains(normalizedTranscript) {
                lock.withLock { $0.pendingConfirmation = nil }
                hudSink.updateStatus(.executing)
                let outcome = await actionPipeline.execute(
                    batch: pending.batch,
                    risk: .reversible,
                    profile: pending.profile,
                    world: pending.world,
                    mode: pending.mode,
                    graceMs: 0
                )
                let (verdict, afterWorld) = await ActionVerifier.verify(
                    batch: pending.batch,
                    expectation: pending.expectation,
                    outcome: outcome,
                    beforeWorld: pending.world,
                    screenDriver: screenDriver,
                    settleDelayMs: settleDelayMs
                )
                let msg: String
                if case .verified(let summary) = verdict {
                    msg = summary
                    hudSink.pushCard(CoachCard(title: "Confirmed & Executed", bullets: [summary], accentHex: "#10B981", ttlSeconds: 3.5))
                    await hudSink.speak(summary)
                } else {
                    msg = "\(verdict)"
                    hudSink.pushCard(CoachCard(title: "Confirmation Result", bullets: [msg], accentHex: "#F59E0B", ttlSeconds: 4.0))
                }
                hudSink.updateStatus(.idle)
                let confirmGoal = UserGoal(packet: packet, startedAt: Date(), activeModeId: profile.id.rawValue, conversationHistory: conversationHistory)
                traceRecorder.record(engineId: engine.id, profileId: profile.id.rawValue, goal: confirmGoal, world: afterWorld, history: [], finalOutcome: msg)
                return msg
            } else if cancelWords.contains(normalizedTranscript) {
                lock.withLock { $0.pendingConfirmation = nil }
                hudSink.pushCard(CoachCard(title: "Cancelled", bullets: ["Aborted held destructive action."], accentHex: "#64748B", ttlSeconds: 3.0))
                hudSink.updateStatus(.idle)
                await hudSink.speak("Cancelled.")
                return "Cancelled pending action."
            } else {
                lock.withLock { $0.pendingConfirmation = nil }
            }
        }

        // Dedicated profile sinks for Meeting Transcription and Dev Annotation.
        if profile.id == .meetingTranscription {
            let speaker = packet.channel == .systemAudio ? "Remote" : "Mic"
            let world = await screenDriver.captureWorldState(includeFrame: false)
            if let fileURL = try? transcriptExporter.appendMeetingLine(
                packet.transcript,
                speaker: speaker,
                appName: world.frontmostApp?.name
            ) {
                hudSink.updateStatus(.idle)
                let summary = "Recorded \(speaker) line to \(fileURL.lastPathComponent)."
                let goal = UserGoal(packet: packet, startedAt: Date(), activeModeId: profile.id.rawValue, conversationHistory: conversationHistory)
                traceRecorder.record(engineId: engine.id, profileId: profile.id.rawValue, goal: goal, world: world, history: [], finalOutcome: summary)
                return summary
            }
        }

        if profile.id == .devAnnotation {
            let world = await screenDriver.captureWorldState(includeFrame: true)
            if let bundleURL = try? transcriptExporter.saveDevAnnotationBundle(note: packet.transcript, world: world) {
                let lower = normalizedTranscript
                var agentSummary: String?
                for agent in ["opencode", "claude", "codex", "hermes"] where lower.contains(agent) {
                    let card = await inputDriver.dispatchAgent(
                        agentId: agent,
                        prompt: "Dev Annotation (\(bundleURL.path)):\n\(packet.transcript)"
                    )
                    hudSink.pushCard(CoachCard(
                        title: card.title,
                        bullets: card.bullets,
                        accentHex: profile.accentHex,
                        ttlSeconds: card.ttlSeconds
                    ))
                    agentSummary = card.spokenSummary ?? card.bullets.first
                    break
                }
                if agentSummary == nil {
                    hudSink.pushCard(CoachCard(
                        title: "Annotation Saved",
                        bullets: [bundleURL.lastPathComponent, packet.transcript],
                        accentHex: profile.accentHex,
                        ttlSeconds: 4.5
                    ))
                }
                hudSink.updateStatus(.idle)
                let finalMsg = agentSummary ?? "Saved annotation \(bundleURL.lastPathComponent)."
                let goal = UserGoal(packet: packet, startedAt: Date(), activeModeId: profile.id.rawValue, conversationHistory: conversationHistory)
                traceRecorder.record(engineId: engine.id, profileId: profile.id.rawValue, goal: goal, world: world, history: [], finalOutcome: finalMsg)
                return finalMsg
            }
        }

        let goal = UserGoal(
            packet: packet,
            startedAt: Date(),
            activeModeId: profile.id.rawValue,
            conversationHistory: conversationHistory
        )

        let includeFrame = !packet.isConversationalFollowUp
        var currentWorld = await screenDriver.captureWorldState(includeFrame: includeFrame)
        let capabilities = capabilityRegistry.snapshot(profile: profile)

        let breaker = CircuitBreakerState()
        var history: [StepOutcome] = []
        var finalSummary = "Completed."

        while true {
            if let tripReason = breaker.tripReasonIfExhausted() {
                hudSink.pushCard(CoachCard(
                    title: "Paused Safely",
                    bullets: [tripReason],
                    accentHex: "#F59E0B",
                    ttlSeconds: 4.5
                ))
                hudSink.updateStatus(.idle)
                finalSummary = tripReason
                break
            }

            let directive = await engine.nextDirective(
                goal: goal,
                world: currentWorld,
                capabilities: capabilities,
                history: history
            )

            switch directive {
            case .ignore:
                hudSink.updateStatus(.idle)
                finalSummary = "Ignored ambient input."
                traceRecorder.record(engineId: engine.id, profileId: profile.id.rawValue, goal: goal, world: currentWorld, history: history, finalOutcome: finalSummary)
                return finalSummary

            case .done(let summary):
                hudSink.updateStatus(.idle)
                finalSummary = summary ?? "Done."
                if let summary, !summary.isEmpty {
                    await hudSink.speak(summary)
                }
                traceRecorder.record(engineId: engine.id, profileId: profile.id.rawValue, goal: goal, world: currentWorld, history: history, finalOutcome: finalSummary)
                return finalSummary

            case .respond(let response):
                hudSink.pushCard(CoachCard(
                    title: response.title,
                    bullets: response.bullets,
                    accentHex: response.accentHex,
                    ttlSeconds: response.ttlSeconds
                ))
                hudSink.updateStatus(.idle)
                let speech = response.spokenSummary ?? response.bullets.first ?? response.title
                if !speech.isEmpty {
                    await hudSink.speak(speech)
                }
                finalSummary = speech
                traceRecorder.record(engineId: engine.id, profileId: profile.id.rawValue, goal: goal, world: currentWorld, history: history, finalOutcome: finalSummary)
                return finalSummary

            case .askUser(let prompt):
                hudSink.pushCard(CoachCard(
                    title: "Needs Clarification",
                    bullets: [prompt],
                    accentHex: "#F59E0B",
                    ttlSeconds: 5.5
                ))
                hudSink.updateStatus(.idle)
                await hudSink.speak(prompt)
                finalSummary = prompt
                traceRecorder.record(engineId: engine.id, profileId: profile.id.rawValue, goal: goal, world: currentWorld, history: history, finalOutcome: finalSummary)
                return finalSummary

            case .dispatchAgent(let agentId, let prompt):
                hudSink.updateStatus(.escalatedSys2)
                let card = await inputDriver.dispatchAgent(agentId: agentId, prompt: prompt)
                hudSink.pushCard(CoachCard(
                    title: card.title,
                    bullets: card.bullets,
                    accentHex: profile.accentHex,
                    ttlSeconds: card.ttlSeconds
                ))
                hudSink.updateStatus(.idle)
                let speech = card.spokenSummary ?? card.bullets.first ?? "Dispatched."
                await hudSink.speak(speech)
                finalSummary = speech
                traceRecorder.record(engineId: engine.id, profileId: profile.id.rawValue, goal: goal, world: currentWorld, history: history, finalOutcome: finalSummary)
                return finalSummary

            case .act(let batch, let risk, let expectation):
                if let preCheckError = breaker.checkBeforeExecuting(batch: batch, world: currentWorld) {
                    let blockedVerdict = VerificationVerdict.breakerTripped(reason: preCheckError)
                    history.append(StepOutcome(stepIndex: history.count, commands: batch, verdict: blockedVerdict))
                    hudSink.pushCard(CoachCard(
                        title: "Action Halted",
                        bullets: [preCheckError],
                        accentHex: "#F59E0B",
                        ttlSeconds: 4.5
                    ))
                    hudSink.updateStatus(.idle)
                    finalSummary = preCheckError
                    traceRecorder.record(engineId: engine.id, profileId: profile.id.rawValue, goal: goal, world: currentWorld, history: history, finalOutcome: finalSummary)
                    return finalSummary
                }

                hudSink.updateStatus(.executing)
                let outcome = await actionPipeline.execute(
                    batch: batch,
                    risk: risk,
                    profile: profile,
                    world: currentWorld,
                    mode: mode,
                    graceMs: graceMs
                )

                let (verdict, nextWorld) = await ActionVerifier.verify(
                    batch: batch,
                    expectation: expectation,
                    outcome: outcome,
                    beforeWorld: currentWorld,
                    screenDriver: screenDriver,
                    settleDelayMs: settleDelayMs
                )

                breaker.recordOutcome(batch: batch, beforeWorld: currentWorld, afterWorld: nextWorld, verdict: verdict)
                history.append(StepOutcome(stepIndex: history.count, commands: batch, verdict: verdict))
                currentWorld = nextWorld

                if verdict.isTerminalStop {
                    if case .requiresConfirmation = verdict {
                        let confirmedWorld = currentWorld
                        lock.withLock {
                            $0.pendingConfirmation = PendingConfirmation(
                                batch: batch,
                                expectation: expectation,
                                world: confirmedWorld,
                                profile: profile,
                                mode: mode,
                                createdAt: Date()
                            )
                        }
                        hudSink.updateStatus(.idle)
                        finalSummary = "\(verdict)"
                        traceRecorder.record(engineId: engine.id, profileId: profile.id.rawValue, goal: goal, world: currentWorld, history: history, finalOutcome: finalSummary)
                        return finalSummary
                    }
                    hudSink.updateStatus(verdict == .yieldedToHuman ? .humanYield : .idle)
                    finalSummary = "\(verdict)"
                    if case .blocked(let reason) = verdict {
                        hudSink.pushCard(CoachCard(title: "Blocked", bullets: [reason], accentHex: "#F59E0B", ttlSeconds: 4.0))
                    }
                    traceRecorder.record(engineId: engine.id, profileId: profile.id.rawValue, goal: goal, world: currentWorld, history: history, finalOutcome: finalSummary)
                    return finalSummary
                }
            }
        }

        traceRecorder.record(engineId: engine.id, profileId: profile.id.rawValue, goal: goal, world: currentWorld, history: history, finalOutcome: finalSummary)
        return finalSummary
    }
}
