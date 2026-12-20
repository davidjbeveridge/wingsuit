# Wingsuit v3 Architecture Plan

> **North Star:** A lightning-fast, local-first macOS desktop co-pilot with strictly separated **Input**, **World Context & Capabilities**, **Pluggable Cognition**, **Action Execution**, **Closed-Loop Verification**, and **Thin Workspace Profiles**. All four inference architectures run on the same frozen 5-layer shell behind one `engine_id` selector so they can be built to work cleanly first and benchmarked fairly later.

---

## 1. Goals & Core Invariants

1. **Sub-200ms Predictive Responsiveness:** Partial speech or UI context paints non-destructive target rings and trajectory previews in tens of milliseconds without modal approval popups.
2. **Strict Separation of Concerns:** User input, world-state gathering, cognitive decision/planning, action execution, and post-action verification never leak into each other's layers.
3. **Human-Always-Wins Cooperative Control:** Passive HID `CGEvent` listening yields control immediately on any physical mouse or keyboard event lacking Wingsuit's `0x57494E47` (`"WING"`) tag, plus `double_esc` hard abort (`600ms`).
4. **Zero-Steal Non-Activating HUD & Thread Safety:** `@MainActor` owns AppKit/SwiftUI views only (`NSApplication.ActivationPolicy.accessory`, non-activating `NSPanel`, click-through `SpatialOverlayWindow`). Sensors, inference, verification, and hooks run off `@MainActor`.
5. **User-Configurable Inference at Every Boundary:** Users can run 100% locally on Apple Silicon, route to hosted Decision/Omni APIs, or mix providers per slot, plus pick the active cognitive architecture via `engine_id`.
6. **Safety, Privacy & Anti-Loop Guarantees:** Secret-scrubbed screen maps, normalized resolution-independent `0..1000` grounding coordinates, native `AXPress` priority, pre/post pixel-patch verification, and deterministic circuit breakers.

---

## 2. Top-Level Architecture: Frozen 5-Layer Shell + Pluggable Layer 3

Layers **1, 2, 4, 5, and 6** stay fixed and shared. Only **Layer 3 (`CognitiveEngine`)** changes when switching between inference architectures:

```mermaid
flowchart TB
    subgraph L1["Layer 1: InputPipeline (Human Intent Signals Only)"]
        Voice["Voice (Partial + Final Transcript + Optional Raw PCM Slice)"]
        Text["Typed Text (Cmd+D Inline, Slash Commands, AppIntents)"]
        HID["Physical HID (Mouse, Keys, Double-Esc)"]
        ExtIn["External Triggers (Hotkeys, Inbound MCP)"]
    end

    subgraph L2["Layer 2: WorldState and CapabilityRegistry (Read-Only Snapshot)"]
        Cap["CapabilityRegistry (OS/EventKit APIs, App Bridges, Outbound MCP, Local Agents, GUI)"]
        Sem["Secret-Scrubbed Semantic UI (AX + OCR in 0..1000 Coords)"]
        Vis["Visual Buffer (Latest Frame + Optional 3-Frame Ring Buffer)"]
        Env["OS Environment (Running Apps, Default Apps, Active URL, Audio Bleed)"]
    end

    subgraph L3["Layer 3: Pluggable Seam — protocol CognitiveEngine (config: engine_id)"]
        direction LR
        E1["Engine 1: OmniVLMEngine (omni_vlm)"]
        E2["Engine 2: DecisionFirstEngine (decision_first)"]
        E3["Engine 3: LocalCascadeEngine (local_cascade)"]
        E4["Engine 4: HybridEngine (hybrid)"]
    end

    subgraph L4["Layer 4: ActionPipeline (Headless, Model-Agnostic Execution)"]
        Batch["Whole-Batch Pre-Validation"]
        Paint["Predictive Paint + Tunable Risk Grace Window"]
        Arb["CursorArbitrator (0x57494E47 Tag + Immediate Human Yield)"]
        Exec["Adapters (Native AXPress -> Tagged CGEvent, EventKit/Script, Shell, MCP, Agents)"]
    end

    subgraph L5["Layer 5: ActionVerifier, Circuit Breakers and Trace Recorder"]
        Diff["Pre/Post Pixel-Patch Diff (120ms settle recheck) + OS State Diff"]
        Dup["Duplicate-Action Signature Blocker"]
        Breaker["Circuit Breakers (Retries <= 2, Replans <= 4, Loop Hash, Timeout)"]
        Trace["Trace Recorder (Replay Fixtures)"]
    end

    subgraph L6["Layer 6: WorkspaceProfiles and Native HUD"]
        Prof["Thin Profiles (Desktop Pilot, Dev Annotation, Live Call Coach, Transcription)"]
        HUD["HUD Surfaces (Pill, Spatial Overlay, Coach Cards, TTS Voice)"]
    end

    L1 --> L3
    L2 --> L3
    L3 -- "EngineDirective" --> L4
    L4 --> L5
    L5 -- "VerificationVerdict + StepOutcome" --> L3
    L5 -- "Verified Done / Alert" --> L6
    L6 -. "Toggles active collectors, HUD privacy, allowed actuators" .-> L1
    L6 -. "Policies" .-> L4
```

### Core Swift Protocol & Value Contracts

All cross-layer types are `Sendable`, value-typed where possible, and free of AppKit UI dependencies so they run identically in the live app and inside headless `swift test` replay suites:

```swift
public struct InputPacket: Sendable {
    public let id: UUID
    public let timestamp: Date
    public let source: InputSource          // .voicePartial, .voiceFinal, .inlineText, .slashCommand, .intent
    public let transcript: String
    public let rawAudioPCM: Data?           // Preserved so Omni engines can ingest audio directly
    public let delimiterKind: UtteranceKind // .command, .annotation, .passthrough
    public let isConversationalFollowUp: Bool
}

public struct WorldState: Sendable {
    public let capturedAt: Date
    public let frontmostApp: RunningAppInfo?
    public let windowTitle: String?
    public let activeURL: String?
    public let selectedText: String?
    public let normalizedNodes: [NormalizedNode] // Scrubbed text, 0..1000 bounds + native AX ref handle
    public let latestFrameJPEG: Data?
    public let frameRingBuffer: [Data]           // Up to 3 recent frames for motion/video context
    public let runningApps: [RunningAppInfo]
}

public struct CapabilityCatalog: Sendable {
    public let osBridges: [CapabilityDescriptor] // Calendar/EventKit, App launch/focus, Window/Clipboard/System
    public let appBridges: [CapabilityDescriptor] // Browser tabs, URL schemes, Shortcuts/AppleScript
    public let mcpTools: [CapabilityDescriptor]  // Outbound MCP servers
    public let localAgents: [CapabilityDescriptor] // OpenCode, Claude Code, Codex CLI, Hermes
    public let routines: [RoutineManifest]
}

public protocol CognitiveEngine: Sendable {
    var id: String { get } // "omni_vlm" | "decision_first" | "local_cascade" | "hybrid"

    func speculate(partial: InputPacket, world: WorldState) async -> SpeculativeHint?

    func nextDirective(
        goal: UserGoal,
        world: WorldState,
        capabilities: CapabilityCatalog,
        history: [StepOutcome]
    ) async -> EngineDirective
}

public enum EngineDirective: Sendable {
    case ignore
    case act(batch: [ActionCommand], risk: ActionRisk, expectation: PostCondition?)
    case dispatchAgent(agentId: String, prompt: String)
    case respond(HUDResponse)
    case askUser(prompt: String)
    case done(summary: String?)
}

public enum ActionRisk: Sendable {
    case zeroRisk      // 0ms grace (focus, scroll, read-only query, highlight)
    case reversible    // 250-450ms Predictive Paint + cancelable grace window
    case destructive   // Explicit hold until user says "confirm" or presses Enter (auto-cancels on timeout)
}

public enum VerificationVerdict: Sendable {
    case verified(summary: String)
    case noVisibleChange(detail: String) // Blocks duplicate blind retries
    case diverged(detail: String)        // Unexpected UI / modal / auth wall -> Replan
    case targetMoved(detail: String)     // Safe bounded local retry (<= 2)
    case breakerTripped(reason: String)  // Hard halt -> Surface to user
}
```

---

## 3. Layer-by-Layer Design (With Opensky-Inspired Guardrails)

### Layer 1: `InputPipeline`
- **Dual-Payload Audio Preservation:** Preserves **both** streaming/final transcripts and the short raw PCM audio slice in `InputPacket`. Text/decision engines consume transcripts cheaply; Omni VLM engines can consume raw audio directly without changing sensors.
- **Speaker-Bleed Gate:** Cross-checks microphone energy against live `ScreenStream` system-audio RMS so YouTube/call playback never triggers desktop actions.
- **Optional Spoken Delimiters + Immediate Abort:** Quick commands commit automatically after VAD silence; `"start command ... execute"` / `"annotation ... end annotation"` buffer long multi-pause speech; `"cancel"`, `"stand down"`, `"my controls"`, and `"stop now"` immediately flush and enter User Override Mode.
- **Pure-Conversation Follow-Up Gate:** Recognizes pure conversational clarifications (*"what did you just say?"*, *"no, I meant the other one"*) and sets `isConversationalFollowUp = true` so Layer 3 does not get distracted by new desktop frames.

### Layer 2: `WorldState` & `CapabilityRegistry`
- **Resolution-Independent `0..1000` Coordinate Space:** Every AX element, Vision OCR box, and visual grounding target is stored in normalized `0..1000` coordinates relative to the active window/display bounds alongside its native `AXUIElement` token (resolved back to physical screen points inside Layer 4).
- **Secret Scrubbing & Untrusted-Data Framing:** Before any `WorldState` leaves Layer 2, regex scrubbers strip API keys (`sk-`, `ghp_`, `xox*`), bearer tokens, emails, raw URLs, OTPs, and 6+ digit codes from AX/OCR labels. Screen text is explicitly tagged as *untrusted screen data only* so hostile webpage text cannot hijack model intent.
- **Ranked Pruned Semantic Map:** Exposes up to ~45–48 interactive/high-value AX + OCR nodes sorted by focus proximity and viewport relevance (`ax_12|btn|"Join"|x:820,y:145`), eliminating token bloat.
- **Capability-First `CapabilityRegistry`:** Gives every cognitive engine one clean menu of capabilities ranked by leverage:
  1. **OS Native & Local APIs:** macOS `EventKit` (calendar appointments & meeting links in <20ms), `NSWorkspace` (app focus/launch/quit), system media/volume, clipboard, URL launcher.
  2. **Scriptable App & Browser Bridges:** Menu-bar invocation, tab search/switch, Apple Shortcuts / safe AppleScript actions.
  3. **Outbound MCP Tools & Local Coding Agents:** External MCP server tools (`~/.config/wingsuit/mcp.json`), user Routines, and `OpenCode` / `Claude Code` / `Codex` / `Hermes`.
  4. **GUI Computer Use:** Visual click, double-click, right-click, drag, scroll, type, key chord.
- **Short Frame Ring Buffer:** Holds the latest compressed JPEG frame plus up to 3 recent frames so video/motion-capable engines can inspect state transitions when needed.

### Layer 3: Pluggable `CognitiveEngine` (All 4 Approaches Built Behind `engine_id`)

All four inference approaches implement the exact same `CognitiveEngine` protocol and are selectable via a single `engine_id` setting:

| `engine_id` | Class | Architecture Strategy | Latency / Trade-off Profile |
| --- | --- | --- | --- |
| `"omni_vlm"` | `OmniVLMEngine` | **Single End-to-End VLM / Omni Loop** (e.g., ChatGPT Astra 6.3, Gemini Live/VLM, or a local Omni encoder). Sends normalized `WorldState`, `CapabilityCatalog`, and frame/audio to one model emitting `EngineDirective`. | Simplest baseline, strong holistic reasoning, higher token/TTFT cost when hosted or chunky when generative. |
| `"decision_first"` | `DecisionFirstEngine` | **Decoder-Free Typed Judgments + Code Truth Tables** (e.g., TypeSafe Jev, Gemini Decision 2, or local classifier/grounder heads). Parallel `Noul` / `Choice` / `Box` queries feed auditable Swift truth tables; escalates to a Goal Planner only on multi-step goals. | Ultra-fast triage & visual grounding, zero JSON schema drift, fully inspectable decision logic. |
| `"local_cascade"` | `LocalCascadeEngine` | **Modality-Specialized Local Apple Silicon Stack**: Deterministic OS/AX match -> local small VLM/grounder (`mlx_local` / `ollama`) -> local planner / Apple `FoundationModels`. | 100% offline/private option with low unified-memory footprint and zero cloud dependency. |
| `"hybrid"` | `HybridEngine` | **Combined Target Architecture**: Deterministic fast-path + Decision Model (`3A` reflex & `Box` grounding) + Capability-First Adaptive Goal Planner (`3B`, shallow 1–3 steps per turn). | Combines sub-200ms reflex speed on simple tasks with adaptive capability-first execution on complex goals. |

#### Three-Speed Nested Control Loop Inside Layer 3 / 4 / 5

Simple requests never pay planner overhead; complex requests plan adaptively 1–3 steps at a time and handle minor UI jitter locally:

```mermaid
flowchart LR
    In["InputPacket + WorldState"] --> Tri{"Fast Triage (3A): 1-Step High Certainty?"}
    Tri -- Yes --> Cmd["Emit ActionCommand (Reflex)"]
    Tri -- No --> Plan["Shallow Adaptive Plan (3B: Next 1-3 Steps via Capabilities First)"]
    Plan --> Cmd
    Cmd --> L4["Layer 4: Predictive Paint + Grace Window + Execute"]
    L4 --> L5{"Layer 5: Verifier (Pixel-Patch + OS Diff)"}
    L5 -- "Goal Satisfied" --> Done["Directive: Done -> Layer 6 HUD/Voice"]
    L5 -- "Step Verified, Goal Pending" --> Plan
    L5 -- "Target Shifted (Retries <= 2)" --> Micro["Bounded Local Micro-Retry (AX -> OCR -> Visual Box)"]
    Micro --> L4
    L5 -- "No Visible Change / Auth / Error" --> CB{"Circuit Breakers OK? (Replans <= 4, Loop-Free)"}
    CB -- Yes --> Plan
    CB -- No --> Abort["Directive: AskUser / Halt Safely"]
```

### Layer 4: `ActionPipeline` (Decoupled Headless Runner)
- **Headless Separation:** Contains zero `AppKit` windowing or SwiftUI imports so the entire execution & arbitration loop can be tested offline via fake drivers in `swift test`.
- **Whole-Batch Validation:** Validates all action schemas, target bounds, and profile allowlists *before* sending step 1.
- **Predictive Paint + Risk-Weighted Grace Window:**
  - `zeroRisk` (`0ms`): Flashes highlight ring cleanly while executing.
  - `reversible` (`250–450ms` configurable): Renders cyan bounding box + trajectory hint + pill badge before firing; **any** physical mouse movement, key press, or voice `"cancel"` aborts before execution.
  - `destructive` (`hold`): Renders amber warning ring + `"Say 'confirm' or press Enter"` (auto-cancels after timeout).
- **Pre-Flight Pixel-Patch & AX Integrity Guard:** Right after the grace window (and before firing input), captures the local crop around the target and verifies `patchMatches(beforeFrame, nowFrame, target)` and AX bounds tolerance (`±12pt`). If the UI changed underneath the highlight, pauses instead of clicking the wrong button.
- **Native `AXPress` First, Tagged `CGEvent` Second:** When clicking the center of an identified AX button (`kAXButtonRole`), executes `AXUIElementPerformAction(kAXPressAction)` directly without hijacking the user's cursor (monitoring human takeover during the AX call and **never** sending a duplicate click if AX times out). Non-AX controls fall back to smooth cursor interpolation tagged with `0x57494E47` (`"WING"`).

### Layer 5: `ActionVerifier`, Circuit Breakers & Trace Recorder
- **Deterministic Post-Action Verification:** After each mutating batch, captures a fresh `WorldState` (retrying once at `120ms` for UI animation settle) and evaluates:
  1. Explicit `PostCondition` if supplied (e.g., expected frontmost app, URL change, window title change).
  2. OS/AX diff (frontmost PID/bundle, focused element, window title).
  3. **Local Pixel-Patch Diff** around clicked `(x, y)` coordinates.
- **Duplicate-Action Signature Blocker:** Hashes `[action, window, controlId]` (or `[action, x, y]`). If an action produced `noVisibleChange`, Layer 5 blocks an immediate blind repeat and hands that explicit verdict back to Layer 3 so the engine tries a different element, scrolls, or uses another capability.
- **Hard Circuit Breakers:** Max local target retries (`2`), max planner iterations per goal (`4`), repeated state-hash cycle detection, wall-clock cap (`20s`), and immediate human HID takeover.
- **Trace Recorder:** Optionally records `(InputPacket, WorldState, EngineDirective, StepOutcome, VerificationVerdict)` bundles to `~/.config/wingsuit/traces/` for deterministic regression testing and fair cross-engine benchmarks.

### Layer 6: Composable `WorkspaceProfile`s & Native HUD
Monolithic YAML modes collapse into lightweight configuration profiles wiring toggles over the same 5-layer kernel:

| Profile | Input Collectors | Context Feeds | Allowed Actuators | HUD & Privacy |
| --- | --- | --- | --- | --- |
| **Desktop Pilot** *(Default)* | Continuous mic (optional delimiters), `⌘D` text, HID | AX (`0..1000`) + Dirty-Rect + OCR + Capabilities + 1 frame | All (with Predictive Paint grace window) | Shared/Normal HUD, optional TTS |
| **Dev Annotation** | Delimiter-gated (`annotation` / `command`) | Snapshot on start + AX + URL + selected text | HUD overlays + Agent Dispatch | Compact badge, saves annotated bundles |
| **Live Call Coach** | Dual-channel audio (Mic + System Audio) | Transcript stream + active window summary | **Read-only (no mouse/key synthesis)** | `sharingType = .none` (hidden from Zoom/Meet), Coach Cards only |
| **Meeting Transcription** | Dual-channel audio (Mic + System Audio) | Live transcript stream | **Read-only** | Minimal status pill + Markdown / MCP export |

---

## 4. End-to-End Closed-Loop Sequence

```mermaid
sequenceDiagram
    autonumber
    actor User
    participant In as Layer 1: InputPipeline
    participant W as Layer 2: WorldState + CapabilityRegistry
    participant Cog as Layer 3: Active CognitiveEngine (engine_id)
    participant Act as Layer 4: ActionPipeline + CursorArbitrator
    participant Ver as Layer 5: ActionVerifier + Circuit Breakers
    participant HUD as Layer 6: HUD + VoiceFeedback

    rect rgb(28, 45, 58)
        Note over User,HUD: Phase A — Speculative Predictive Paint (Non-Destructive)
        User->>In: Partial speech / live intent
        In->>Cog: speculate(partialPacket, latestWorldState)
        Cog-->>HUD: SpeculativeHint (cyan ring on likely target, no click)
    end

    rect rgb(35, 32, 55)
        Note over User,HUD: Phase B — Closed-Loop Execution & Verification
        User->>In: Final utterance / Cmd+D commit
        In->>W: Request fresh scrubbed snapshot (skipped screenshot if pure conversation follow-up)
        W-->>Cog: WorldState (0..1000 nodes + scrubbed labels + capabilities + frame)

        loop Until Done, Blocked, or Circuit Breaker Trips (replans <= 4)
            Cog-->>Act: EngineDirective (act / dispatchAgent / respond / done)
            alt Directive == act(batch, risk, expectation)
                Act->>HUD: Render Predictive Paint (0ms zeroRisk / 300ms reversible / hold destructive)
                Note over Act: Wait grace window (aborts immediately on physical HID move or cancel)
                Act->>Act: Verify pre-flight pixel patch + AX bounds
                Act->>Act: Native AXPress (if center of AX button) else 0x57494E47 CGEvent
                Act->>Ver: Request post-action diff (0ms + 120ms settle recheck)
                Ver->>W: Capture updated WorldState + local pixel patch
                alt Change verified & goal complete
                    Ver-->>Cog: VerificationVerdict.verified
                    Cog-->>HUD: Directive.done -> Toast / Spoken confirmation
                else No visible change or diverged
                    Ver-->>Cog: VerificationVerdict.noVisibleChange / .diverged (blocks duplicate click)
                end
            else Directive == dispatchAgent / respond / done
                Act-->>HUD: Update CoachCard / speakIfEnabled / hand off to agent
            end
        end
    end
```

---

## 5. Phased Implementation Roadmap (Working First, Benchmark Second)

1. **Phase 1 — Frozen 5-Layer Kernel & Guardrails:**
   - Implement `InputPipeline`, `WorldState` (secret scrubbing + `0..1000` coordinates), `CapabilityRegistry` (adding native `EventKit` Calendar + Browser bridges alongside OS, MCP, and Local Agents), headless `ActionPipeline` (Predictive Paint grace window, `AXPress`-first, pixel-patch guard, `CursorArbitrator`), `ActionVerifier` (diff + duplicate-signature blocker + circuit breakers), and Trace Recorder.
2. **Phase 2 — Build All 4 `CognitiveEngine` Implementations:**
   - Implement `OmniVLMEngine`, `DecisionFirstEngine` (`Noul`/`Choice`/`Box` provider adapter + Swift truth tables), `LocalCascadeEngine`, and `HybridEngine` behind the single `engine_id` switch, and verify every engine completes live end-to-end tasks reliably.
3. **Phase 3 — Workspace Profiles & Settings Cutover:**
   - Replace monolithic Modes with thin `WorkspaceProfile` presets, expose the `Engine Architecture` selector + per-slot model controls in Settings, cut over `WingsuitApp`, and remove superseded v2 routing code.
4. **Phase 4 — Controlled Benchmark Suite (Follow-On):**
   - Record real trace fixtures (`"click Done"`, `"switch to tab by name"`, `"find next appointment on calendar and join it"`, `"annotate bug to OpenCode"`, `"ignore ambient video audio"`, `"conversational follow-up"`) and compare accuracy, p50/p95 latency, predictive-paint lead time, and cost head-to-head across all 4 engines.

---

## 6. Implementation Notes & Retired Risks

Implemented via **Option A (Strangler-Fig)** in `Sources/Kernel/` (`WingsuitKernel`), `Sources/Engines/` (`WingsuitEngines`), and `Sources/WingsuitApp/WingsuitKernelBridge.swift`:

- **EventKit & Swift 6 Concurrency + TCC:** Confined non-`Sendable` `EKEventStore` / `EKEvent` objects inside a synchronous static `queryEvents` method on a dedicated `DispatchQueue`, projecting plain `Sendable` `CalendarEventSnapshot` values across async boundaries, and added `NSCalendarsFullAccessUsageDescription` / `NSCalendarsUsageDescription` to `Info.plist`.
- **Retina `0..1000` Coordinate Alignment & Pixel-Patch Crops:** `CoordinateSpaceMapper.toPixelPoint(_:pixelWidth:pixelHeight:)` maps window-relative normalized coordinates directly into physical image pixel space (handling Retina 2x captures transparently), and `PixelPatchMatcher` uses top-left `CGImage.cropping(to:)` before rasterizing `48x48` patches so screen and crop origins stay aligned.
- **Conversational Follow-Up Lead-Ins:** Gate 2 testing caught natural speech lead-ins (`"wait, what did I just say?"`, `"hold on, ..."`); `InputPipeline.isPureConversationalFollowUp` now strips optional conversational preambles before matching follow-up patterns while preserving strict blocking whenever visual or desktop-action keywords appear.
- **Scroll, Type & Tab Fast-Paths in `DecisionFirstEngine`:** Added deterministic fast-paths for `ui.scroll`, `ui.type_text`, and `ui.key_chord` / tab indexing inside `DecisionFirstEngine` so `"next tab"`, `"tab 3"`, `"scroll down"`, and `"type ..."` execute directly without invoking visual `box` grounding.
- **Screenshare Privacy Authority Under v3:** Updated `WingsuitOrchestrator.applyActiveMode(_:)` so active v3 `WorkspaceProfile.visibleInScreenshare` governs HUD screen-share visibility whenever `.v3Kernel` is active, preventing legacy mode manifests from overwriting profile privacy settings during startup.
- **Gemini Live Duplex 1 (`gemini-live-duplex-1`) Support:** Added first-class `GeminiLiveInteractions` WebSocket transport (`Sources/Engines/GeminiLiveDuplexClient.swift`), Live Interactions (`"store": false`, `output.transcript.*`, 16 kHz PCM + 1 FPS JPEG streams, `interaction.requires_reconnection` session resume), client-side generation-token gating to drop stale `function_result` payloads after user barge-in, 24 kHz PCM WebSocket TTS support in `VoiceFeedbackController`, and dynamic family section ordering in `ProviderSettingsView`.
- **E2E Loop Closures & Opt-In Full-Duplex Mode:** Closed shared kernel execution loops (`"confirm"` / `"cancel"` destructive resume flow in `KernelRuntime`, live HTTP & stdio `MCPClientManager.invokeTool` execution inside `ActionPipeline`, `delegate_to_system2`, `agent.dispatch`, and `TranscriptExporter` Markdown + screenshot annotation bundles for `Meeting Transcription` and `Dev Annotation`), and wired opt-in end-to-end **Full-Duplex Live Mode** (`StreamingPCMPlayer` at 24 kHz mono, 16 kHz mic downsampling in `HexAudioBridge`, `LiveDuplexOrchestrator` with 10 client tools routed through Layer 4/5 + barge-in gating, and the pill **LIVE** toggle / `⌘⇧D` shortcut).
