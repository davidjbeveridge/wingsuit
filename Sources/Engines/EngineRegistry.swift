import Foundation
import WingsuitCore
import WingsuitKernel
import WingsuitRouting

/// Resolves user-selected `CognitiveEngineChoice` into the active `CognitiveEngine` implementation.
public final class EngineRegistry: @unchecked Sendable {
    private let omniEngine: OmniVLMEngine
    private let decisionEngine: DecisionFirstEngine
    private let localEngine: LocalCascadeEngine
    private let hybridEngine: HybridEngine

    public init(
        providerManager: ProviderManager? = nil,
        transport: ProviderCompletionTransport? = nil,
        appleIntelligence: AppleIntelligenceClient = AppleIntelligenceClient(),
        judgmentProvider: (any JudgmentProvider)? = nil,
        settingsStore: SettingsStore? = nil
    ) {
        let omni = OmniVLMEngine(
            providerManager: providerManager,
            transport: transport,
            appleIntelligence: appleIntelligence
        )
        let judge = judgmentProvider ?? TypeSafeJevJudgmentProvider(
            fallback: StructuredLLMJudgmentProvider(providerManager: providerManager, transport: transport)
        )
        self.omniEngine = omni
        self.decisionEngine = DecisionFirstEngine(judge: judge, plannerFallback: omni)
        self.localEngine = LocalCascadeEngine(
            providerManager: providerManager,
            transport: transport,
            appleIntelligence: appleIntelligence
        )
        self.hybridEngine = HybridEngine(
            judge: DeterministicJudgmentProvider(),
            providerManager: providerManager,
            transport: transport,
            appleIntelligence: appleIntelligence,
            settingsStore: settingsStore
        )
    }

    public func engine(for choice: CognitiveEngineChoice) -> any CognitiveEngine {
        switch choice {
        case .hybrid: return hybridEngine
        case .omniVLM: return omniEngine
        case .decisionFirst: return decisionEngine
        case .localCascade: return localEngine
        }
    }
}
