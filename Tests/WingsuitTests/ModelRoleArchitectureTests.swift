import Foundation
import Testing
@testable import WingsuitCore

@Suite("Mode & Model Role Assignment")
struct ModelRoleArchitectureTests {
    @Test("OperatingModeChoice defines exact required model slots and audio behavior")
    func operatingModeSlots() {
        #expect(OperatingModeChoice.liveDuplex.requiredModelSlots == [.liveDuplex, .reasoner])
        #expect(OperatingModeChoice.liveDuplex.usesTurnBasedAudio == false)
        #expect(OperatingModeChoice.liveDuplex.backingCognitiveEngine == .hybrid)

        #expect(OperatingModeChoice.hybrid.requiredModelSlots == [.fastDecision, .reasoner, .voiceOutput])
        #expect(OperatingModeChoice.hybrid.usesTurnBasedAudio == true)

        #expect(OperatingModeChoice.omniVLM.requiredModelSlots == [.visionPlanner, .voiceOutput])
        #expect(OperatingModeChoice.omniVLM.backingCognitiveEngine == .omniVLM)

        #expect(OperatingModeChoice.decisionFirst.requiredModelSlots == [.fastDecision, .reasoner, .voiceOutput])
        #expect(OperatingModeChoice.localCascade.requiredModelSlots == [.localModel, .voiceOutput])
    }

    @Test("ProviderManager filters candidates strictly by capability and configuration state")
    func capabilityFilteredRoleCandidates() throws {
        let tmpFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("pm-roles-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tmpFile) }

        let store = InMemorySecretStore()
        let pm = ProviderManager(fileURL: tmpFile, secretStore: store)

        // Initially Gemini & OpenAI have no credentials -> hidden when includeUnconfigured == false
        let unconfiguredDuplex = pm.candidates(for: .liveDuplex, includeUnconfigured: false)
        #expect(!unconfiguredDuplex.contains(where: { $0.providerId == "google-gemini" }))

        // Local Apple Intelligence & MLX appear in localModel slot; cloud providers never do
        let localModels = pm.candidates(for: .localModel, includeUnconfigured: true)
        #expect(localModels.contains(where: { $0.providerId == "apple-intelligence" }))
        #expect(localModels.contains(where: { $0.providerId == "wingsuit-local-mlx" }))
        #expect(!localModels.contains(where: { $0.providerId == "google-gemini" }))

        // Configure Google Gemini key -> duplex, reasoner, and voice candidates filter strictly by capability
        try pm.setAPIKey("AIzaTestKey123", for: "google-gemini")

        let duplexCandidates = pm.candidates(for: .liveDuplex, includeUnconfigured: false)
        #expect(duplexCandidates.contains(where: { $0.providerId == "google-gemini" && $0.modelId == "gemini-live-duplex-1" }))
        #expect(!duplexCandidates.contains(where: { $0.modelId == "gemini-2.5-pro" }))
        #expect(!duplexCandidates.contains(where: { $0.modelId == "gemini-2.5-flash-preview-tts" }))

        let reasonerCandidates = pm.candidates(for: .reasoner, includeUnconfigured: false)
        #expect(reasonerCandidates.contains(where: { $0.modelId == "gemini-2.5-pro" }))
        #expect(!reasonerCandidates.contains(where: { $0.modelId == "gemini-2.5-flash-preview-tts" }))

        let voiceCandidates = pm.candidates(for: .voiceOutput, includeUnconfigured: false)
        #expect(voiceCandidates.contains(where: { $0.modelId == "gemini-2.5-flash-preview-tts" }))
        #expect(!voiceCandidates.contains(where: { $0.modelId == "gemini-2.5-pro" }))
    }

    @Test("ProviderManager applyRoleAssignments syncs runtime defaults and WingsuitSettings decodes legacy JSON")
    func applyRoleAssignmentsAndBackwardDecode() throws {
        let tmpFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("pm-sync-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tmpFile) }

        let store = InMemorySecretStore()
        let pm = ProviderManager(fileURL: tmpFile, secretStore: store)
        try pm.setAPIKey("AIzaTestKey456", for: "google-gemini")

        let assignments = RoleModelAssignments(
            duplexModel: ModelSelectionRef(providerId: "google-gemini", modelId: "gemini-live-duplex-1"),
            fastDecisionModel: ModelSelectionRef(providerId: "google-gemini", modelId: "gemini-2.5-flash"),
            reasonerModel: ModelSelectionRef(providerId: "google-gemini", modelId: "gemini-2.5-pro"),
            ttsModel: ModelSelectionRef(providerId: "google-gemini", modelId: "gemini-2.5-flash-preview-tts")
        )
        pm.applyRoleAssignments(assignments, for: .hybrid)

        let s1 = pm.defaultProfile(for: .system1)
        let s2 = pm.defaultProfile(for: .system2)
        let voice = pm.defaultProfile(for: .voice)
        #expect(s1?.id == "google-gemini")
        #expect(s1?.effectiveModel(for: .system1) == "gemini-2.5-flash")
        #expect(s2?.id == "google-gemini")
        #expect(s2?.effectiveModel(for: .system2) == "gemini-2.5-pro")
        #expect(voice?.id == "google-gemini")
        #expect(voice?.effectiveModel(for: .voice) == "gemini-2.5-flash-preview-tts")

        // Legacy settings JSON without operating_mode or role_assignments decodes cleanly
        let legacyJSON = #"{"cognitive_engine":"omni_vlm","workspace_profile":"dev_annotation"}"#
        let decoded = try JSONDecoder().decode(WingsuitSettings.self, from: Data(legacyJSON.utf8))
        #expect(decoded.operatingMode == .omniVLM)
        #expect(decoded.cognitiveEngine == .omniVLM)
        #expect(decoded.roleAssignments == RoleModelAssignments())
    }
}
