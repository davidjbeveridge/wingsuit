import Foundation
import WingsuitCore

/// Layer 2: Unified menu of OS-native, scriptable, MCP, Agent, Routine, and GUI capabilities
/// ordered by execution leverage (prefer native OS/MCP/agent tools before GUI pixel clicking).
public final class CapabilityRegistry: @unchecked Sendable {
    private let routineManager: RoutineManager?
    private let providerManager: ProviderManager?
    private let toolRegistry: ExternalToolRegistry?

    public init(
        routineManager: RoutineManager? = nil,
        providerManager: ProviderManager? = nil,
        toolRegistry: ExternalToolRegistry? = nil
    ) {
        self.routineManager = routineManager
        self.providerManager = providerManager
        self.toolRegistry = toolRegistry
    }

    public func snapshot(profile: WorkspaceProfile) -> CapabilityCatalog {
        var descriptors: [CapabilityDescriptor] = []

        if profile.allowedCapabilities.contains(.osNative) {
            descriptors.append(contentsOf: [
                CapabilityDescriptor(
                    id: "calendar.join_next_meeting",
                    kind: .osNative,
                    title: "Join Next Calendar Meeting",
                    summary: "Looks up the next macOS Calendar event via EventKit and opens its Zoom/Meet/Teams join link directly (or opens Calendar).",
                    leverageRank: 1
                ),
                CapabilityDescriptor(
                    id: "calendar.next_event",
                    kind: .osNative,
                    title: "Inspect Next Calendar Appointment",
                    summary: "Reads the title, time, location, and join URL of the next appointment.",
                    leverageRank: 1
                ),
                CapabilityDescriptor(
                    id: "app.focus",
                    kind: .osNative,
                    title: "Focus Running Application",
                    summary: "Activates an application by name ({\"app\": \"Vivaldi\"}).",
                    leverageRank: 2
                ),
                CapabilityDescriptor(
                    id: "app.launch",
                    kind: .osNative,
                    title: "Launch Application",
                    summary: "Launches an app by name ({\"app\": \"Calendar\"}).",
                    leverageRank: 2
                ),
                CapabilityDescriptor(
                    id: "app.quit",
                    kind: .osNative,
                    title: "Quit Application",
                    summary: "Terminates an app cleanly ({\"app\": \"System Settings\"}).",
                    leverageRank: 2
                ),
                CapabilityDescriptor(
                    id: "system.open_url",
                    kind: .osNative,
                    title: "Open URL / Link",
                    summary: "Opens any https:// or deep-link URL via NSWorkspace ({\"url\": \"...\"}).",
                    leverageRank: 2
                ),
                CapabilityDescriptor(
                    id: "system.window_tile",
                    kind: .osNative,
                    title: "Tile Active Window",
                    summary: "Arranges active window left, right, fullscreen, or center.",
                    leverageRank: 2
                ),
                CapabilityDescriptor(
                    id: "delegate_to_system2",
                    kind: .osNative,
                    title: "Delegate Complex Task to System 2",
                    summary: "Escalates multi-step reasoning, long-horizon coding, or synthesis to the System 2 deep planner.",
                    leverageRank: 4
                )
            ])
        }

        if profile.allowedCapabilities.contains(.appBridge) {
            descriptors.append(
                CapabilityDescriptor(
                    id: "menu.click",
                    kind: .appBridge,
                    title: "Invoke App Menu Item",
                    summary: "Triggers a native menu bar item by path or title without moving the cursor.",
                    leverageRank: 3
                )
            )
        }

        let routines = profile.allowedCapabilities.contains(.routine) ? (routineManager?.allRoutines() ?? []) : []
        for r in routines where r.enabled {
            descriptors.append(
                CapabilityDescriptor(
                    id: "routine.\(r.id)",
                    kind: .routine,
                    title: r.name,
                    summary: "Slash \(r.slashCommand) · triggers: \(r.voiceTriggers.joined(separator: ", "))",
                    leverageRank: 4
                )
            )
        }

        let external = profile.allowedCapabilities.contains(.mcpTool) ? (toolRegistry?.allTools() ?? []) : []
        for t in external {
            descriptors.append(
                CapabilityDescriptor(
                    id: t.name,
                    kind: .mcpTool,
                    title: t.name,
                    summary: t.description.isEmpty ? "External/MCP tool" : t.description,
                    leverageRank: 4
                )
            )
        }

        let agents = profile.allowedCapabilities.contains(.localAgent)
            ? (providerManager?.profiles(in: .localCodingAgents) ?? [])
            : []
        for a in agents {
            descriptors.append(
                CapabilityDescriptor(
                    id: a.id,
                    kind: .localAgent,
                    title: a.name,
                    summary: "Local coding agent CLI/HTTP target",
                    leverageRank: 5
                )
            )
        }

        if profile.allowedCapabilities.contains(.guiControl) && profile.allowsGUIActuation {
            descriptors.append(contentsOf: [
                CapabilityDescriptor(id: "ui.click", kind: .guiControl, title: "Click UI Control", summary: "Clicks control by nodeId or 0..1000 normalized point (uses native AXPress first).", leverageRank: 6),
                CapabilityDescriptor(id: "ui.double_click", kind: .guiControl, title: "Double-Click UI Control", summary: "Double-clicks nodeId or normalized point.", leverageRank: 6),
                CapabilityDescriptor(id: "ui.right_click", kind: .guiControl, title: "Context-Click UI Control", summary: "Right-clicks nodeId or normalized point.", leverageRank: 6),
                CapabilityDescriptor(id: "ui.type_text", kind: .guiControl, title: "Type Text", summary: "Types text into focused field ({\"text\": \"...\"}).", leverageRank: 6),
                CapabilityDescriptor(id: "ui.key_chord", kind: .guiControl, title: "Press Key Chord", summary: "Sends keyboard shortcut ({\"keys\": [\"cmd\", \"t\"]}).", leverageRank: 6),
                CapabilityDescriptor(id: "ui.scroll", kind: .guiControl, title: "Scroll Viewport", summary: "Scrolls up/down ({\"delta_y\": -6}).", leverageRank: 6),
                CapabilityDescriptor(id: "hud.highlight_node", kind: .guiControl, title: "Highlight UI Element", summary: "Draws spatial ring without clicking.", leverageRank: 6)
            ])
        }

        return CapabilityCatalog(
            descriptors: descriptors,
            routines: routines,
            localAgents: agents,
            externalTools: external
        )
    }
}
