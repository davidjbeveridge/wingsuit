import Foundation
import Testing
@testable import WingsuitCore
@testable import WingsuitEngines
@testable import WingsuitKernel
@testable import WingsuitRouting

@Suite("Mode, Audio I/O & Model Role Assignment")
struct ModelRoleArchitectureTests {
    @Test("OperatingModeChoice defines 2 genuine architectures with independent AudioIOMode slots")
    func operatingModeSlots() {
        #expect(OperatingModeChoice.allCases == [.liveDuplex, .hybrid])
        #expect(OperatingModeChoice.liveDuplex.defaultAudioIO == .liveAudio)
        #expect(OperatingModeChoice.hybrid.defaultAudioIO == .sttTTS)

        #expect(OperatingModeChoice.liveDuplex.cognitiveModelSlots == [.liveDuplex, .reasoner])
        #expect(OperatingModeChoice.liveDuplex.requiredModelSlots(audioIO: .liveAudio) == [.liveDuplex, .reasoner])
        #expect(OperatingModeChoice.liveDuplex.requiredModelSlots(audioIO: .sttTTS) == [.liveDuplex, .reasoner])

        let coercedInit = WingsuitSettings(operatingMode: .liveDuplex, audioIOMode: .sttTTS)
        #expect(coercedInit.audioIOMode == .liveAudio)

        let coercedJSON = #"{"operating_mode":"live_duplex","audio_io_mode":"stt_tts"}"#
        let decodedCoerced = (try? JSONDecoder().decode(WingsuitSettings.self, from: Data(coercedJSON.utf8)))
        #expect(decodedCoerced?.audioIOMode == .liveAudio)

        #expect(OperatingModeChoice.hybrid.cognitiveModelSlots == [.fastDecision, .visualSpatial, .reasoner])
        #expect(OperatingModeChoice.hybrid.requiredModelSlots(audioIO: .sttTTS) == [.fastDecision, .visualSpatial, .reasoner, .voiceOutput])
        #expect(OperatingModeChoice.hybrid.requiredModelSlots(audioIO: .liveAudio) == [.liveDuplex, .fastDecision, .visualSpatial, .reasoner])
        #expect(OperatingModeChoice.hybrid.usesTurnBasedAudio(audioIO: .sttTTS) == true)
        #expect(OperatingModeChoice.hybrid.usesTurnBasedAudio(audioIO: .liveAudio) == false)
    }

    @Test("ProviderManager filters candidates by capability and respects localOnly guard")
    func capabilityFilteredRoleCandidates() throws {
        let tmpFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("pm-roles-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tmpFile) }

        let store = InMemorySecretStore()
        let pm = ProviderManager(fileURL: tmpFile, secretStore: store)

        // Initially Gemini & OpenAI have no credentials -> hidden when includeUnconfigured == false
        let unconfiguredDuplex = pm.candidates(for: .liveDuplex, includeUnconfigured: false)
        #expect(!unconfiguredDuplex.contains(where: { $0.providerId == "google-gemini" }))

        // Local providers appear in fastDecision; cloud providers are excluded when localOnly == true
        let localFast = pm.candidates(for: .fastDecision, includeUnconfigured: true, localOnly: true)
        #expect(localFast.contains(where: { $0.providerId == "apple-intelligence" }))
        #expect(localFast.contains(where: { $0.providerId == "wingsuit-local-mlx" }))
        #expect(!localFast.contains(where: { $0.providerId == "google-gemini" }))

        // Configure Google Gemini key -> candidates filter strictly by slot capability
        try pm.setAPIKey("AIzaTestKey123", for: "google-gemini")

        let duplexCandidates = pm.candidates(for: .liveDuplex, includeUnconfigured: false)
        #expect(duplexCandidates.contains(where: { $0.providerId == "google-gemini" && $0.modelId == "gemini-live-duplex-1" }))
        #expect(!duplexCandidates.contains(where: { $0.modelId == "gemini-2.5-pro" }))
        #expect(!duplexCandidates.contains(where: { $0.modelId == "gemini-2.5-flash-preview-tts" }))

        let visualCandidates = pm.candidates(for: .visualSpatial, includeUnconfigured: false)
        #expect(visualCandidates.contains(where: { $0.providerId == "google-gemini" && $0.modelId == "gemini-2.5-flash" }))
        #expect(!visualCandidates.contains(where: { $0.modelId == "gemini-2.5-flash-preview-tts" }))

        let localOnlyVisual = pm.candidates(for: .visualSpatial, includeUnconfigured: false, localOnly: true)
        #expect(!localOnlyVisual.contains(where: { $0.providerId == "google-gemini" }))

        let reasonerCandidates = pm.candidates(for: .reasoner, includeUnconfigured: false)
        #expect(reasonerCandidates.contains(where: { $0.modelId == "gemini-2.5-pro" }))
        #expect(!reasonerCandidates.contains(where: { $0.modelId == "gemini-2.5-flash-preview-tts" }))

        let voiceCandidates = pm.candidates(for: .voiceOutput, includeUnconfigured: false)
        #expect(voiceCandidates.contains(where: { $0.modelId == "gemini-2.5-flash-preview-tts" }))
        #expect(!voiceCandidates.contains(where: { $0.modelId == "gemini-2.5-pro" }))
    }

    @Test("HybridStackPreset recipes and resolvedAssignments preserve skipped optional slots")
    func presetsAndCustomRoles() throws {
        let tmpFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("pm-presets-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tmpFile) }

        let store = InMemorySecretStore()
        let pm = ProviderManager(fileURL: tmpFile, secretStore: store)
        try pm.setAPIKey("AIzaPresetTest", for: "google-gemini")

        var settings = WingsuitSettings()

        // All-Local sets localOnlyGuard = true and picks only local providers
        pm.applyPreset(.allLocal, to: &settings)
        #expect(settings.operatingMode == .hybrid)
        #expect(settings.localOnlyGuard == true)
        #expect(settings.audioIOMode == .sttTTS)
        #expect(settings.roleAssignments.hasCustomizedRoles == true)
        if let fast = settings.roleAssignments.fastDecisionModel,
           let prof = pm.profile(id: fast.providerId) {
            #expect(pm.isLocalProfile(prof))
        }

        // Direct Vision explicitly skips Fast Decision, and resolvedAssignments must NOT overwrite nil
        pm.applyPreset(.directVision, to: &settings)
        #expect(settings.localOnlyGuard == false)
        #expect(settings.roleAssignments.fastDecisionModel == nil)
        #expect(settings.roleAssignments.visualSpatialModel != nil)
        let afterResolve = pm.resolvedAssignments(from: settings.roleAssignments, localOnly: settings.localOnlyGuard)
        #expect(afterResolve.fastDecisionModel == nil)

        // Live Audio + Hybrid configures independent Live Audio front-end
        pm.applyPreset(.liveAudioHybrid, to: &settings)
        #expect(settings.operatingMode == .hybrid)
        #expect(settings.audioIOMode == .liveAudio)
        #expect(settings.roleAssignments.duplexModel != nil)

        // Local Fast + Cloud Reasoner mixes local reflex + cloud planner
        pm.applyPreset(.localFastCloudReasoner, to: &settings)
        #expect(settings.localOnlyGuard == false)
        #expect(settings.audioIOMode == .sttTTS)
        #expect(settings.roleAssignments.reasonerModel?.providerId == "google-gemini")
    }

    @Test("ProviderManager applyRoleAssignments and WingsuitSettings migrate legacy modes cleanly")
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
            visualSpatialModel: ModelSelectionRef(providerId: "google-gemini", modelId: "gemini-2.5-flash"),
            reasonerModel: ModelSelectionRef(providerId: "google-gemini", modelId: "gemini-2.5-pro"),
            ttsModel: ModelSelectionRef(providerId: "google-gemini", modelId: "gemini-2.5-flash-preview-tts"),
            hasCustomizedRoles: true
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

        // Legacy omni_vlm -> .hybrid with customizedRoles (skipping fastDecisionModel) + vision_planner_model migrated
        let legacyOmniJSON = """
        {"cognitive_engine":"omni_vlm","workspace_profile":"dev_annotation","role_assignments":{"vision_planner_model":{"provider_id":"google-gemini","model_id":"gemini-2.5-flash"}}}
        """
        let decodedOmni = try JSONDecoder().decode(WingsuitSettings.self, from: Data(legacyOmniJSON.utf8))
        #expect(decodedOmni.operatingMode == .hybrid)
        #expect(decodedOmni.audioIOMode == .sttTTS)
        #expect(decodedOmni.roleAssignments.hasCustomizedRoles == true)
        #expect(decodedOmni.roleAssignments.fastDecisionModel == nil)
        #expect(decodedOmni.roleAssignments.visualSpatialModel?.modelId == "gemini-2.5-flash")

        // Legacy local_cascade -> .hybrid + localOnlyGuard = true
        let legacyLocalJSON = #"{"operating_mode":"local_cascade"}"#
        let decodedLocal = try JSONDecoder().decode(WingsuitSettings.self, from: Data(legacyLocalJSON.utf8))
        #expect(decodedLocal.operatingMode == .hybrid)
        #expect(decodedLocal.localOnlyGuard == true)

        // Legacy decision_first -> .hybrid
        let legacyDecisionJSON = #"{"operating_mode":"decision_first"}"#
        let decodedDecision = try JSONDecoder().decode(WingsuitSettings.self, from: Data(legacyDecisionJSON.utf8))
        #expect(decodedDecision.operatingMode == .hybrid)
        #expect(decodedDecision.localOnlyGuard == false)
    }

    @Test("HybridEngine honors localOnlyGuard and exposes Hybrid Live Audio delegate tool")
    func hybridEngineLocalGuardAndFrontEndTool() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("hybrid-guard-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let settingsURL = tmpDir.appendingPathComponent("settings.json")
        let settingsStore = SettingsStore(fileURL: settingsURL)
        settingsStore.update { s in
            s.operatingMode = .hybrid
            s.localOnlyGuard = true
            s.roleAssignments.hasCustomizedRoles = true
            s.roleAssignments.fastDecisionModel = nil
        }

        let pm = ProviderManager(fileURL: tmpDir.appendingPathComponent("providers.json"), secretStore: InMemorySecretStore())
        try pm.setAPIKey("AIzaShouldNotBeCalled", for: "google-gemini")
        let cloudCalled = ManagedAtomicFlag()
        let transport = ProviderCompletionTransport(providerManager: pm) { _, prof in
            if let prof, !pm.isLocalProfile(prof) {
                cloudCalled.setTrue()
            }
            return #"{"kind":"ask_user","prompt":"Handled locally"}"#
        }

        let engine = HybridEngine(
            providerManager: pm,
            transport: transport,
            settingsStore: settingsStore
        )
        let goal = UserGoal(
            packet: InputPacket(source: .inlineText, channel: .mic, transcript: "Switch to Safari", delimiterKind: .command),
            activeModeId: "auto"
        )
        let world = WorldState(
            frontmostApp: RunningAppInfo(name: "Finder", bundleId: "com.apple.finder"),
            runningApps: [RunningAppInfo(name: "Safari", bundleId: "com.apple.Safari")]
        )
        let directive = await engine.nextDirective(
            goal: goal,
            world: world,
            capabilities: CapabilityCatalog(),
            history: []
        )
        #expect(!cloudCalled.value)
        if case .act(let batch, _, _) = directive {
            #expect(batch.first?.tool == "app.focus")
        } else {
            Issue.record("Expected deterministic local app.focus action")
        }

        let hybridTools = LiveDuplexOrchestrator.hybridFrontEndToolDeclarations()
        let decls = hybridTools.first?["function_declarations"] as? [[String: Any]] ?? []
        #expect(decls.contains(where: { ($0["name"] as? String) == "run_wingsuit_command" }))
    }
}

private final class ManagedAtomicFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    var value: Bool { lock.withLock { flag } }
    func setTrue() { lock.withLock { flag = true } }
}
