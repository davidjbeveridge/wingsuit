import Foundation
import WingsuitCore
#if canImport(FoundationModels)
import FoundationModels
#endif

public struct IntentClassificationOutput: Codable, Sendable, Equatable {
    public let lane: String
    public let targetAgentId: String?
    public let modeId: String?
    public let routineId: String?
    public let answer: String?

    enum CodingKeys: String, CodingKey {
        case lane
        case targetAgentId = "target_agent_id"
        case modeId = "mode_id"
        case routineId = "routine_id"
        case answer
    }
}

/// Zero-config in-process wrapper around Apple `FoundationModels.SystemLanguageModel`
/// used strictly for intent classification, natural talk-back summarization, and coaching cards.
public final class AppleIntelligenceClient: @unchecked Sendable {
    public init() {}

    public var isAvailable: Bool {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            return SystemLanguageModel.default.availability == .available
        }
        #endif
        return false
    }

    public func prewarm() async {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            guard SystemLanguageModel.default.availability == .available else { return }
            let session = LanguageModelSession(
                model: SystemLanguageModel(useCase: .general, guardrails: .permissiveContentTransformations),
                instructions: "Classify desktop copilot user utterances into lanes: ui_pilot, agent_dispatch, routine, mode_handoff, hud_answer."
            )
            session.prewarm()
            WingsuitLog.routing.info("Apple FoundationModels session prewarmed")
        }
        #endif
    }

    public func classifyIntent(
        utterance: String,
        activeApp: String,
        openApps: [String] = [],
        availableAgents: [String],
        routineSummaries: [String],
        modeIds: [String]
    ) async -> IntentClassificationOutput? {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            guard SystemLanguageModel.default.availability == .available else { return nil }
            let model = SystemLanguageModel(useCase: .general, guardrails: .permissiveContentTransformations)
            let session = LanguageModelSession(
                model: model,
                instructions: """
                You classify desktop copilot utterances into one JSON object ONLY:
                {"lane":"ui_pilot|agent_dispatch|routine|mode_handoff|hud_answer|ignore","target_agent_id":null,"mode_id":null,"routine_id":null,"answer":null}
                - Use "ui_pilot" for clicking, typing, scrolling, focusing or launching/switching apps, or highlighting UI elements.
                - Use "agent_dispatch" for coding tasks, code reviews, explanations, or prompts addressed to an agent (\(availableAgents.joined(separator: ", "))).
                - Use "mode_handoff" when switching to modes (\(modeIds.joined(separator: ", "))).
                - Use "hud_answer" ONLY for direct questions clearly addressed to the assistant.
                - Use "ignore" for ambient/background chatter or incomplete speech fragments not directed at the computer.
                """
            )
            let openAppsLine = openApps.isEmpty ? "unknown" : openApps.joined(separator: ", ")
            let prompt = "Frontmost App: \(activeApp)\nOpen Apps: \(openAppsLine)\nRoutines: \(routineSummaries.joined(separator: "; "))\nUtterance: \(utterance)"
            do {
                let response = try await session.respond(to: prompt)
                let cleaned = stripFence(response.content)
                if let data = cleaned.data(using: .utf8),
                   let parsed = try? JSONDecoder().decode(IntentClassificationOutput.self, from: data) {
                    return parsed
                }
            } catch {
                WingsuitLog.routing.debug("Apple FoundationModels classifyIntent fallback: \(error.localizedDescription, privacy: .public)")
            }
        }
        #endif
        return nil
    }

    public func generateCardResponse(prompt: String, title: String = "Apple Intelligence") async -> CoachCard? {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            guard SystemLanguageModel.default.availability == .available else { return nil }
            let model = SystemLanguageModel(useCase: .general, guardrails: .permissiveContentTransformations)
            let session = LanguageModelSession(
                model: model,
                instructions: "Reply in 1-2 short, direct sentences (under 24 words total) for a compact macOS notification banner. No markdown headers or long lists."
            )
            do {
                let response = try await session.respond(to: prompt)
                let bullets = response.content
                    .split(whereSeparator: \.isNewline)
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "-•* ")) }
                    .filter { !$0.isEmpty }
                return CoachCard(
                    title: title,
                    bullets: bullets.isEmpty ? [response.content] : Array(bullets.prefix(2)),
                    accentHex: "#06B6D4",
                    ttlSeconds: 5.0
                )
            } catch {
                WingsuitLog.routing.error("Apple FoundationModels error: \(error.localizedDescription, privacy: .public)")
            }
        }
        #endif
        return nil
    }

    public func summarizeForSpeech(_ actionSummary: String) async -> String {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            guard SystemLanguageModel.default.availability == .available else { return actionSummary }
            let session = LanguageModelSession(
                model: SystemLanguageModel(useCase: .general, guardrails: .permissiveContentTransformations),
                instructions: "Convert the desktop action result into one natural spoken sentence under 14 words."
            )
            if let resp = try? await session.respond(to: actionSummary) {
                let text = resp.content.trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty { return text }
            }
        }
        #endif
        return actionSummary
    }

    private func stripFence(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("```") {
            let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
            if lines.count >= 3 {
                text = lines.dropFirst().dropLast().joined(separator: "\n")
            }
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
