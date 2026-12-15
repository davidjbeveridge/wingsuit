#if canImport(AppIntents)
import AppIntents
import Foundation
import WingsuitCore

@available(macOS 15.0, *)
public struct SwitchWingsuitModeIntent: AppIntent {
    public static let title: LocalizedStringResource = "Switch Wingsuit Mode"
    public static let description = IntentDescription("Switches the active Wingsuit behavioral overlay mode (e.g., auto, pilot, hex-coach, continuous-voice).")
    public static let openAppWhenRun: Bool = false

    @Parameter(title: "Mode ID")
    public var modeId: String

    public init() {
        self.modeId = "auto"
    }

    public init(modeId: String) {
        self.modeId = modeId
    }

    public func perform() async throws -> some IntentResult & ReturnsValue<String> {
        let endpoint = URL(string: "http://\(WingsuitConfig.extensionServerHost):\(WingsuitConfig.extensionServerPort)/v1/mode/activate")!
        var req = URLRequest(url: endpoint)
        req.httpMethod = "POST"
        req.timeoutInterval = 3
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(["id": modeId])

        let (data, response) = try await URLSession.shared.data(for: req)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200...299).contains(code) else {
            let body = String(data: data, encoding: .utf8) ?? "HTTP \(code)"
            throw NSError(domain: "com.wingsuit.intents", code: code, userInfo: [NSLocalizedDescriptionKey: body])
        }
        return .result(value: "Activated Wingsuit mode '\(modeId)'.")
    }
}

@available(macOS 15.0, *)
public struct RunWingsuitRoutineIntent: AppIntent {
    public static let title: LocalizedStringResource = "Run Wingsuit Routine"
    public static let description = IntentDescription("Executes a configured Wingsuit reusable routine by slash command or phrase.")
    public static let openAppWhenRun: Bool = false

    @Parameter(title: "Slash Command or Utterance")
    public var command: String

    public init() {
        self.command = "/review-pr"
    }

    public init(command: String) {
        self.command = command
    }

    public func perform() async throws -> some IntentResult & ReturnsValue<String> {
        let routineManager = RoutineManager()
        guard let matched = routineManager.match(utterance: command) else {
            throw NSError(
                domain: "com.wingsuit.intents",
                code: 404,
                userInfo: [NSLocalizedDescriptionKey: "No Wingsuit routine matched '\(command)'."]
            )
        }
        let routine = matched.routine
        let targetMode = routine.modeHandoffId ?? "auto"
        let endpoint = URL(string: "http://\(WingsuitConfig.extensionServerHost):\(WingsuitConfig.extensionServerPort)/v1/hud/overlay")!
        var req = URLRequest(url: endpoint)
        req.httpMethod = "POST"
        req.timeoutInterval = 3
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let card: [String: Any] = [
            "cards": [[
                "title": "Routine: \(routine.name)",
                "body": "Triggered \(routine.slashCommand) (mode: \(targetMode))",
                "accent_hex": "#06B6D4",
                "ttl_ms": 3500
            ]]
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: card)
        _ = try? await URLSession.shared.data(for: req)
        return .result(value: "Dispatched routine '\(routine.name)' (\(routine.slashCommand)).")
    }
}

@available(macOS 15.0, *)
public struct WingsuitShortcuts: AppShortcutsProvider {
    public static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: SwitchWingsuitModeIntent(),
            phrases: [
                "Switch mode in \(.applicationName)",
                "Activate \(.applicationName) mode"
            ],
            shortTitle: "Switch Wingsuit Mode",
            systemImageName: "paperplane.fill"
        )
        AppShortcut(
            intent: RunWingsuitRoutineIntent(),
            phrases: [
                "Run routine in \(.applicationName)"
            ],
            shortTitle: "Run Wingsuit Routine",
            systemImageName: "bolt.fill"
        )
    }
}
#endif
