import Foundation
import WingsuitCore
import WingsuitKernel
import WingsuitRouting

/// Engine 4 ("hybrid" — Composable Stack):
/// Layer 3A Fast Decision (`DecisionFirstEngine` with sub-200ms truth tables & `Box` grounding)
/// -> Optional Visual / Spatial Grounder (`OmniVLMEngine` on `visualSpatialModel`)
/// -> Layer 3B Deep Reasoner (`OmniVLMEngine` on `reasonerModel` / `LocalCascadeEngine`) for multi-step goals & recovery.
public final class HybridEngine: CognitiveEngine, @unchecked Sendable {
    public let id = CognitiveEngineChoice.hybrid.rawValue

    private let reflexEngine: DecisionFirstEngine
    private let plannerEngine: OmniVLMEngine
    private let localFallback: LocalCascadeEngine
    private let settingsStore: SettingsStore?
    private let providerManager: ProviderManager?
    private let hasCloudPlanner: @Sendable () -> Bool

    public init(
        judge: any JudgmentProvider = DeterministicJudgmentProvider(),
        providerManager: ProviderManager? = nil,
        transport: ProviderCompletionTransport? = nil,
        appleIntelligence: AppleIntelligenceClient = AppleIntelligenceClient(),
        settingsStore: SettingsStore? = nil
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
        self.settingsStore = settingsStore
        self.providerManager = providerManager
        self.hasCloudPlanner = {
            if let s2 = providerManager?.defaultProfile(for: .system2), s2.wireProtocol != .appleFoundationModels {
                return true
            }
            return false
        }
    }

    public func speculate(partial: InputPacket, world: WorldState) async -> SpeculativeHint? {
        if let settings = settingsStore?.current(),
           settings.roleAssignments.hasCustomizedRoles && settings.roleAssignments.fastDecisionModel == nil {
            return await plannerEngine.speculate(partial: partial, world: world)
        }
        return await reflexEngine.speculate(partial: partial, world: world)
    }

    public func nextDirective(
        goal: UserGoal,
        world: WorldState,
        capabilities: CapabilityCatalog,
        history: [StepOutcome]
    ) async -> EngineDirective {
        let settings = settingsStore?.current()

        // Local-Only Guard: strictly keep all inference on-device / local MLX / Ollama
        if settings?.localOnlyGuard == true {
            return await localFallback.nextDirective(goal: goal, world: world, capabilities: capabilities, history: history)
        }

        let assignments = settings?.roleAssignments
        let shouldRunFast = !(assignments?.hasCustomizedRoles == true && assignments?.fastDecisionModel == nil)
        let reasonerRef = assignments?.reasonerModel
        let visualRef = assignments?.visualSpatialModel

        // Recover from noVisibleChange / diverged or continue multi-step goal using Deep Reasoner
        if let last = history.last {
            switch last.verdict {
            case .verified(let summary):
                if history.count == 1 && !goal.packet.transcript.lowercased().contains(" and ") {
                    return .done(summary: summary)
                }
                return await runPlannerOrLocal(
                    preferredSelection: reasonerRef ?? visualRef,
                    goal: goal,
                    world: world,
                    capabilities: capabilities,
                    history: history
                )
            case .noVisibleChange, .diverged:
                return await runPlannerOrLocal(
                    preferredSelection: reasonerRef ?? visualRef,
                    goal: goal,
                    world: world,
                    capabilities: capabilities,
                    history: history
                )
            default:
                break
            }
        }

        // Stage 1: Fast Decision / Router (optional — skippable in Model Roles)
        if shouldRunFast {
            let fast = await reflexEngine.nextDirective(goal: goal, world: world, capabilities: capabilities, history: history)
            switch fast {
            case .askUser:
                break
            default:
                return fast
            }
        }

        // Stage 2: Visual / Spatial Grounder (optional — for UI/screen actions before escalating to deep Reasoner)
        if !goal.packet.isConversationalFollowUp,
           history.isEmpty,
           let visualRef,
           canRoute(selection: visualRef) {
            let visualResult = await plannerEngine.nextDirective(
                goal: goal,
                world: world,
                capabilities: capabilities,
                history: history,
                preferredSelection: visualRef
            )
            switch visualResult {
            case .askUser:
                break
            default:
                return visualResult
            }
        }

        // Stage 3: Deep Reasoner / Planner fallback
        return await runPlannerOrLocal(
            preferredSelection: reasonerRef,
            goal: goal,
            world: world,
            capabilities: capabilities,
            history: history
        )
    }

    private func canRoute(selection: ModelSelectionRef) -> Bool {
        guard let resolved = providerManager?.profileAndModel(for: selection) else { return false }
        return resolved.profile.wireProtocol != .appleFoundationModels
    }

    private func runPlannerOrLocal(
        preferredSelection: ModelSelectionRef?,
        goal: UserGoal,
        world: WorldState,
        capabilities: CapabilityCatalog,
        history: [StepOutcome]
    ) async -> EngineDirective {
        if let preferredSelection, canRoute(selection: preferredSelection) {
            return await plannerEngine.nextDirective(
                goal: goal,
                world: world,
                capabilities: capabilities,
                history: history,
                preferredSelection: preferredSelection
            )
        }
        if hasCloudPlanner() {
            return await plannerEngine.nextDirective(
                goal: goal,
                world: world,
                capabilities: capabilities,
                history: history,
                preferredSelection: nil
            )
        }
        return await localFallback.nextDirective(
            goal: goal,
            world: world,
            capabilities: capabilities,
            history: history
        )
    }
}
