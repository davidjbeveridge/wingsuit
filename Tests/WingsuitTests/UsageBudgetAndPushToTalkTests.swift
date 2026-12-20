import CoreGraphics
import Foundation
import Testing
@testable import WingsuitArbitration
@testable import WingsuitCore

@Suite("Usage Budgets & Push-to-Talk")
struct UsageBudgetAndPushToTalkTests {
    @Test("External providers default to no budget and allow unlimited requests unless enabled")
    func defaultNoBudgetAllowsCalls() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wingsuit-budget-default-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let pm = ProviderManager(
            fileURL: tmpDir.appendingPathComponent("providers.json"),
            secretStore: InMemorySecretStore()
        )
        let gemini = try #require(pm.profile(id: "google-gemini"))
        #expect(gemini.usageBudget == nil)
        #expect(pm.usageTracker.checkBudget(for: gemini) == .allowed)

        // Recording usage while no budget is set tracks metrics cleanly without blocking
        pm.usageTracker.recordTokenUsage(provider: gemini, modelId: "gemini-2.5-pro", inputTokens: 100_000, outputTokens: 20_000)
        #expect(pm.usageTracker.checkBudget(for: gemini) == .allowed)
        let snap = pm.usageTracker.snapshot(for: gemini.id)
        #expect(snap.todayTokens == 120_000)
        #expect(snap.todayUSD > 0.0)
    }

    @Test("UsageBudgetTracker enforces daily USD, monthly USD, Live session duration, persists, and resets")
    func enforcesBudgetsAndPersists() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wingsuit-budget-cap-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let ledgerURL = tmpDir.appendingPathComponent("usage.json")
        let tracker = UsageBudgetTracker(fileURL: ledgerURL)

        let budgetedGemini = ProviderProfile(
            id: "google-gemini",
            name: "Google Gemini",
            kind: .googleGemini,
            baseURL: "https://generativelanguage.googleapis.com/v1beta/openai",
            defaultModel: "gemini-2.5-pro",
            authMethod: .apiKey,
            usageBudget: ProviderUsageBudget(
                enabled: true,
                dailyLimitUSD: 1.00,
                monthlyLimitUSD: 10.00,
                maxLiveSessionMinutes: 15,
                onExceeded: .fallbackToLocal
            )
        )

        #expect(tracker.checkBudget(for: budgetedGemini, currentSessionSeconds: 300) == .allowed)

        // Exceed Live session max duration (15 min = 900s)
        let sessionCheck = tracker.checkBudget(for: budgetedGemini, currentSessionSeconds: 905)
        if case .exceeded(let reason, let action, _, _) = sessionCheck {
            #expect(reason.contains("15 min"))
            #expect(action == .fallbackToLocal)
        } else {
            Issue.record("Expected session duration budget check to fail")
        }

        // Record spend exceeding $1.00 daily limit
        tracker.recordLiveStreaming(provider: budgetedGemini, modelId: "gemini-live-duplex-1", seconds: 2500)
        let reloaded = UsageBudgetTracker(fileURL: ledgerURL)
        let snap = reloaded.snapshot(for: budgetedGemini.id)
        #expect(snap.todayUSD > 1.00)

        let dailyCheck = reloaded.checkBudget(for: budgetedGemini)
        if case .exceeded(let reason, _, let todayUSD, _) = dailyCheck {
            #expect(reason.contains("daily budget reached"))
            #expect(todayUSD > 1.00)
        } else {
            Issue.record("Expected daily budget check to exceed")
        }

        // Reset restores allowed state
        reloaded.resetUsage(for: budgetedGemini.id)
        #expect(reloaded.checkBudget(for: budgetedGemini) == .allowed)
    }

    @Test("CursorArbitrator Push-to-Talk modifier matcher handles Right Option, Right Command, Fn, and Control+Option")
    func pushToTalkModifierEvaluation() {
        // Right Option keyCode = 61
        #expect(CursorArbitrator.isPushToTalkModifierActive(key: .rightOption, keyCode: 61, flags: [.maskAlternate], isCurrentlyPressed: false) == true)
        // Holding Right Option + pressing unrelated Shift keeps active
        #expect(CursorArbitrator.isPushToTalkModifierActive(key: .rightOption, keyCode: 56, flags: [.maskAlternate, .maskShift], isCurrentlyPressed: true) == true)
        // Left Option alone (keyCode 58) does not activate Right Option PTT
        #expect(CursorArbitrator.isPushToTalkModifierActive(key: .rightOption, keyCode: 58, flags: [.maskAlternate], isCurrentlyPressed: false) == false)
        // Releasing Right Option drops maskAlternate
        #expect(CursorArbitrator.isPushToTalkModifierActive(key: .rightOption, keyCode: 61, flags: [], isCurrentlyPressed: true) == false)

        // Right Command keyCode = 54
        #expect(CursorArbitrator.isPushToTalkModifierActive(key: .rightCommand, keyCode: 54, flags: [.maskCommand], isCurrentlyPressed: false) == true)
        #expect(CursorArbitrator.isPushToTalkModifierActive(key: .rightCommand, keyCode: 54, flags: [], isCurrentlyPressed: true) == false)

        // Fn / Globe
        #expect(CursorArbitrator.isPushToTalkModifierActive(key: .fnGlobe, keyCode: 63, flags: [.maskSecondaryFn], isCurrentlyPressed: false) == true)
        #expect(CursorArbitrator.isPushToTalkModifierActive(key: .fnGlobe, keyCode: 63, flags: [], isCurrentlyPressed: true) == false)

        // Control + Option
        #expect(CursorArbitrator.isPushToTalkModifierActive(key: .controlOption, keyCode: 59, flags: [.maskControl], isCurrentlyPressed: false) == false)
        #expect(CursorArbitrator.isPushToTalkModifierActive(key: .controlOption, keyCode: 58, flags: [.maskControl, .maskAlternate], isCurrentlyPressed: false) == true)
    }

    @Test("WingsuitSettings decodes legacy JSON safely with always-on default and rightOption PTT key")
    func settingsPushToTalkDefaults() throws {
        let legacy = #"{"operating_mode":"live_duplex"}"#
        let decoded = try JSONDecoder().decode(WingsuitSettings.self, from: Data(legacy.utf8))
        #expect(decoded.operatingMode == .liveDuplex)
        #expect(decoded.voiceActivationMode == .alwaysOn)
        #expect(decoded.pushToTalkKey == .rightOption)
        #expect(decoded.liveDuplexIdleSleepSec == 45)
    }
}
