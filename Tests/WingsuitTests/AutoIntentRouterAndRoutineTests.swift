import Foundation
import Testing
@testable import WingsuitCore
@testable import WingsuitRouting
@testable import WingsuitSensors

@Suite("AutoIntentRouter, Routines & v2 Core")
struct AutoIntentRouterAndRoutineTests {
    @Test("RoutineManager seeds defaults, matches slash and voice triggers, and renders variables")
    func routineMatchingAndTemplates() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wingsuit-routines-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let manager = RoutineManager(routinesDirectory: tempDir)
        let routines = manager.allRoutines()
        #expect(routines.count >= 3)

        let matchedSlash = try #require(manager.match(utterance: "/review-pr focus on error handling"))
        #expect(matchedSlash.routine.id == "review-pr")
        #expect(matchedSlash.remainder == "focus on error handling")

        let matchedVoice = try #require(manager.match(utterance: "please fix build errors"))
        #expect(matchedVoice.routine.id == "fix-build")

        let rendered = RoutineManager.renderTemplate(
            "Check {{active_url}} in {{frontmost_app}}: {{utterance}}",
            variables: ["active_url": "https://github.com/org/repo/pull/1", "frontmost_app": "Arc", "utterance": "now"]
        )
        #expect(rendered == "Check https://github.com/org/repo/pull/1 in Arc: now")
    }

    @Test("AutoIntentRouter classifies UI Pilot, Agent Dispatch, Routine, and Mode Handoff lanes")
    func autoIntentClassification() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wingsuit-router-\(UUID().uuidString)", isDirectory: true)
        let modesDir = tempDir.appendingPathComponent("modes", isDirectory: true)
        let routinesDir = tempDir.appendingPathComponent("routines", isDirectory: true)
        try FileManager.default.createDirectory(at: modesDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: routinesDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let repoModes = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("modes", isDirectory: true)
        for file in (try? FileManager.default.contentsOfDirectory(at: repoModes, includingPropertiesForKeys: nil)) ?? [] {
            try? FileManager.default.copyItem(at: file, to: modesDir.appendingPathComponent(file.lastPathComponent))
        }

        let bus = EventBus()
        let modeManager = ModeManager(modesDirectory: modesDir, eventBus: bus)
        _ = try modeManager.loadModes()
        let routineManager = RoutineManager(routinesDirectory: routinesDir)
        let providerManager = ProviderManager(
            fileURL: tempDir.appendingPathComponent("providers.json"),
            secretStore: InMemorySecretStore()
        )
        let router = AutoIntentRouter(
            routineManager: routineManager,
            modeManager: modeManager,
            providerManager: providerManager,
            appleIntelligence: AppleIntelligenceClient()
        )

        let laneRoutine = await router.classify(utterance: "/review-pr", activeAppName: "Arc", contextVariables: ["active_url": "https://example.com"])
        if case .routine(let r, _) = laneRoutine {
            #expect(r.id == "review-pr")
        } else {
            Issue.record("Expected .routine lane for /review-pr")
        }

        let laneHandoff = await router.classify(utterance: "coach me on this call", activeAppName: "Zoom", contextVariables: [:])
        #expect(laneHandoff == .modeHandoff(modeId: "hex-coach"))

        let laneAgent = await router.classify(utterance: "ask claude explain the build error", activeAppName: "Terminal", contextVariables: [:])
        #expect(laneAgent == .agentDispatch(agentId: "agent-claude-code", prompt: "explain the build error"))

        let lanePilot = await router.classify(utterance: "click Submit", activeAppName: "Safari", contextVariables: [:])
        #expect(lanePilot == .uiPilot(utterance: "click Submit"))
    }

    @Test("SemanticMap prunes non-interactive nodes and produces compact TSV for System 1")
    func semanticMapPruningAndTSV() {
        var nodes: [SemanticNode] = []
        for i in 1...60 {
            let role = (i % 2 == 0) ? "AXButton" : "AXGroup"
            let bounds = SemanticRect(x: Double(i * 10), y: 100, width: 80, height: 28)
            nodes.append(
                SemanticNode(
                    id: "ax_\(i)",
                    role: role,
                    title: "Item \(i)",
                    focused: i == 40,
                    bounds: bounds,
                    normalizedBounds: bounds
                )
            )
        }
        let map = SemanticMap(
            bundleId: "com.apple.Safari",
            appName: "Safari",
            windowTitle: "Demo",
            windowBounds: SemanticRect(x: 0, y: 0, width: 1200, height: 800),
            nodes: nodes
        )

        let pruned = map.prunedForSystem1(maxNodes: 20)
        #expect(pruned.count == 20)
        #expect(pruned.allSatisfy { $0.role == "AXButton" })
        #expect(pruned.first?.id == "ax_40") // focused node prioritized first

        let tsv = map.compactTSV(maxNodes: 10)
        #expect(tsv.contains("ax_40|btn|\"Item 40\""))
    }

    @Test("SettingsStore saves and reloads Voice & Onboarding settings")
    func settingsStorePersistence() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wingsuit-settings-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let settingsURL = tempDir.appendingPathComponent("settings.json")
        let store = SettingsStore(fileURL: settingsURL)
        #expect(store.current().hasCompletedOnboarding == false)

        store.update { s in
            s.defaultFeedbackMode = .spokenSummary
            s.hasCompletedOnboarding = true
            s.conversationalIdleTimeoutSec = 45
        }

        let reloaded = SettingsStore(fileURL: settingsURL)
        #expect(reloaded.current().defaultFeedbackMode == .spokenSummary)
        #expect(reloaded.current().hasCompletedOnboarding == true)
        #expect(reloaded.current().conversationalIdleTimeoutSec == 45)
    }
}
