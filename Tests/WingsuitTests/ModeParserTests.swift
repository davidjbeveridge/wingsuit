import Foundation
import Testing
@testable import WingsuitCore

@Suite("ModeParser")
struct ModeParserTests {
    private func repoRootURL() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    @Test("Loads and validates default YAML modes")
    func loadRepoDefaultModes() throws {
        let modesDir = repoRootURL().appendingPathComponent("modes", isDirectory: true)
        let bus = EventBus()
        let manager = ModeManager(modesDirectory: modesDir, eventBus: bus)

        let loaded = try manager.loadModes()
        #expect(loaded.map(\.id) == ["annotation-pipe", "auto", "continuous-voice", "hex-coach", "pilot"])

        let autoMode = try #require(manager.mode(id: "auto"))
        #expect(autoMode.trigger.type == .hybridVadOrDelimiter)
        #expect(autoMode.hud.visibleInScreenshare == false)

        let continuousVoice = try #require(manager.mode(id: "continuous-voice"))
        #expect(continuousVoice.trigger.type == .continuousWithWakeOrHotkey)

        let pilot = try #require(manager.mode(id: "pilot"))
        #expect(pilot.trigger.type == .hybridVadOrDelimiter)
        #expect(pilot.trigger.speculativeExecution?.partialDebounceMs == 250)
        #expect(pilot.arbitration.sharedCursor?.resumeIdleDebounceMs == 1500)
        #expect(pilot.hud.visibleInScreenshare == false)
        #expect(pilot.routing.system1?.baseUrl == "http://127.0.0.1:8000/v1")

        let pipe = try #require(manager.mode(id: "annotation-pipe"))
        #expect(pipe.trigger.type == .explicitDelimiters)
        #expect(pipe.hud.visibleInScreenshare == true)
        #expect(pipe.routing.system1?.provider == "deterministic_delimiter_fsm")

        let coach = try #require(manager.mode(id: "hex-coach"))
        #expect(coach.trigger.type == .continuousWithWakeOrHotkey)
        #expect(coach.sensors.audio?.diarizeChannels == true)
        #expect(coach.hud.visibleInScreenshare == false)
    }

    @Test("Upserts new YAML mode and activates it")
    func upsertModeYAMLCreatesAndReloadsMode() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wingsuit-modes-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let bus = EventBus()
        let manager = ModeManager(modesDirectory: tempDir, eventBus: bus)

        let customYAML = """
        id: qa-helper
        name: "QA Helper"
        description: "Self-authored test mode"
        icon: "ladybug.fill"
        accent_color: "#06B6D4"
        trigger:
          type: explicit_delimiters
          delimiters:
            command_start: "verify"
            command_end: "end verify"
        hud:
          visible_in_screenshare: false
          pill_style: "compact_status"
          render_targets: ["floating_pill", "spatial_overlay"]
        tools:
          - "hud.highlight_node"
          - "modes.upsert"
        """

        let upserted = try manager.upsertModeYAML(id: "qa-helper", yaml: customYAML)
        #expect(upserted.id == "qa-helper")
        #expect(upserted.trigger.delimiters?.effectiveCommandStart == "verify")
        #expect(FileManager.default.fileExists(atPath: tempDir.appendingPathComponent("qa-helper.yaml").path))

        let activated = try manager.activateMode(id: "qa-helper")
        #expect(activated.name == "QA Helper")

        #expect(throws: Error.self) {
            try manager.upsertModeYAML(id: "../escape", yaml: customYAML)
        }
    }
}
