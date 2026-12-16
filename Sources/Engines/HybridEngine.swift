import Foundation
import WingsuitCore
import WingsuitKernel
import WingsuitRouting

/// Engine 4 ("hybrid" — Default):
/// Layer 3A Fast Reflex (`DecisionFirstEngine` with sub-200ms truth tables & `Box` grounding)
/// paired with Layer 3B Adaptive Planner (`OmniVLMEngine` / `LocalCascadeEngine`) for multi-step goals & recovery.
public final class HybridEngine: CognitiveEngine, @unchecked Sendable {
    public let id = CognitiveEngineChoice.hybrid.rawValue

    private let reflexEngine: DecisionFirstEngine
    private let plannerEngine: OmniVLMEngine
    private let localFallback: LocalCascadeEngine
    private let hasCloudPlanner: @Sendable () -> Bool

    public init(
        judge: any JudgmentProvider = DeterministicJudgmentProvider(),
        providerManager: ProviderManager? = nil,
        transport: ProviderCompletionTransport? = nil,
        appleIntelligence: AppleIntelligenceClient = AppleIntelligenceClient()
    ) {
        let omni = OmniVLMEngine(
            providerManager: providerManager,
            transport: transport,
            appleIntelligence: appleIntelligence
        )
        self.plannerEngine = omni
        self.reflexEngine = DecisionFirstEngine(judge: judge, plannerFallback: omni)
        self.localFallback = LocalCascadeEngine(
            providerManager: providerManager,
            transport: transport,
            appleIntelligence: appleIntelligence
        )
        self.hasCloudPlanner = {
            if let s2 = providerManager?.defaultProfile(for: .system2), s2.wireProtocol != .appleFoundationModels {
                return true
            }
            return false
        }
    }

    public func speculate(partial: InputPacket, world: WorldState) async -> SpeculativeHint? {
        await reflexEngine.speculate(partial: partial, world: world)
    }

    public func nextDirective(
        goal: UserGoal,
        world: WorldState,
        capabilities: CapabilityCatalog,
        history: [StepOutcome]
    ) async -> EngineDirective {
        // Recover from noVisibleChange / diverged using the adaptive planner
        if let last = history.last {
            switch last.verdict {
            case .verified(let summary):
                if history.count == 1 && !goal.packet.transcript.lowercased().contains(" and ") {
                    return .done(summary: summary)
                }
                return await plannerEngine.nextDirective(goal: goal, world: world, capabilities: capabilities, history: history)
            case .noVisibleChange, .diverged:
                return hasCloudPlanner()
                    ? await plannerEngine.nextDirective(goal: goal, world: world, capabilities: capabilities, history: history)
                    : await localFallback.nextDirective(goal: goal, world: world, capabilities: capabilities, history: history)
            default:
                break
            }
        }

        // Fast 3A reflex path first
        let fast = await reflexEngine.nextDirective(goal: goal, world: world, capabilities: capabilities, history: history)
        switch fast {
        case .askUser:
            // Escalate unresolved/complex utterances to 3B adaptive planner
            if hasCloudPlanner() {
                return await plannerEngine.nextDirective(goal: goal, world: world, capabilities: capabilities, history: history)
            }
            return await localFallback.nextDirective(goal: goal, world: world, capabilities: capabilities, history: history)
        default:
            return fast
        }
    }
}
