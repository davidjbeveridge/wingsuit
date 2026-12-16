# Wingsuit — Technical Specification

Wingsuit is a local-first macOS 15+ desktop co-pilot, spatial HUD, and automation runtime written in Swift 6. It observes the active desktop (Accessibility tree, dirty-rect screen changes, Vision OCR, and microphone/system audio), routes spoken or typed intent through a dual-process AI pipeline (**System 1** fast reflex + **System 2** deep planner), and executes actions cooperatively alongside the user’s mouse and keyboard.

---

## 1. High-Level Design & Core Invariants

Wingsuit is built around five architectural invariants:

1. **Zero-Steal Non-Activating HUD:** The floating pill and spatial overlay never steal focus from the user’s active app (`NSApplication.ActivationPolicy.accessory`, non-activating `NSPanel`, and click-through `NSWindow` with `ignoresMouseEvents = true`).
2. **Human-Always-Wins Cursor Arbitration:** A passive HID `CGEvent` tap yields control immediately on any physical mouse or keyboard input not tagged with Wingsuit’s `0x57494E47` (`"WING"`) marker.
3. **Non-Blocking Main Thread:** All AX tree traversal, Vision OCR, screen capture, audio VAD, shell hooks, and LLM networking run off `@MainActor` inside `WingsuitOrchestrator` and dedicated GCD queues; `@MainActor` is strictly reserved for AppKit/SwiftUI rendering.
4. **Zero-Config Out of the Box, Extensible by Role:** Works immediately using on-device Apple `FoundationModels` + deterministic fast-path rules + macOS built-in voice, while allowing independent provider/model assignments for **System 1** (fast/visual reflex), **System 2** (deep planning & agents), and **Voice / TTS**.
5. **Declarative & Bidirectional:** Behavior is configured via hot-reloaded YAML Modes and Routines in `~/.config/wingsuit/`, and the runtime speaks both **inbound MCP** (external agents driving Wingsuit) and **outbound MCP** (Wingsuit invoking external MCP servers).

---

## 2. System Architecture & Module Map

Defined in [Package.swift](../Package.swift), the codebase is split into 6 library targets wired together by the `WingsuitApp` executable:

```mermaid
flowchart TB
    subgraph External["External Inputs & Ecosystem"]
        Mic["Microphone & System Audio"]
        HID["Physical Mouse / Keyboard"]
        Desktop["macOS Frontmost App & Display"]
        Agents["Local Agents (OpenCode / Claude / Codex / Hermes)"]
        CloudLocal["LLM & Voice Providers (Apple / MLX / Codex / OpenRouter / Gemini / OpenAI)"]
    end

    subgraph Sensors["WingsuitSensors"]
        Hex["HexAudioBridge + DelimiterFSM"]
        Screen["ScreenStream (ScreenCaptureKit)"]
        SemMap["SemanticMapEngine (AX + Vision OCR)"]
    end

    subgraph Core["WingsuitCore"]
        Bus["EventBus (Typed AsyncStream)"]
        State["RuntimeStateStore & SettingsStore"]
        Managers["ModeManager / ProviderManager / RoutineManager"]
        DeskCtx["DesktopContext"]
    end

    subgraph Orchestrator["WingsuitApp"]
        Orch["WingsuitOrchestrator (Background Loop)"]
        AppDel["AppDelegate (MainActor Coordinator)"]
    end

    subgraph Routing["WingsuitRouting"]
        Auto["AutoIntentRouter"]
        AppleAI["AppleIntelligenceClient"]
        Sys1["System1Router (Reflex / VLM)"]
        Sys2["System2Client (Planner & Agent Dispatch)"]
        ExtSrv["ExtensionServer (127.0.0.1:4190) + MCPServer"]
        MCPCli["MCPClientManager & MCPAgentInstaller"]
    end

    subgraph Control["WingsuitArbitration & WingsuitActuators"]
        Arb["CursorArbitrator (HID Tap)"]
        Exec["ActionExecutor (Tagged CGEvent)"]
        Hooks["HookRunner (JSON Shell Hooks)"]
        Voice["VoiceFeedbackController (TTS)"]
    end

    subgraph UI["WingsuitUI (Three-Surface Native HUD)"]
        MenuBar["StatusBarController"]
        Pill["FloatingPillPanel + PillPositionEngine"]
        Overlay["SpatialOverlayWindow + CoachCardView"]
        Settings["SettingsWindowController & SetupWizard"]
    end

    Mic --> Hex
    Desktop --> Screen
    Desktop --> SemMap
    HID --> Arb

    Hex --> Bus
    Screen --> Bus
    SemMap --> Bus
    Arb --> Bus

    Bus --> Orch
    Bus --> AppDel

    Orch --> Auto
    Auto --> AppleAI
    Auto --> Sys1
    Auto --> Sys2
    Sys1 --> CloudLocal
    Sys2 --> CloudLocal
    Sys2 --> Agents

    Orch --> Exec
    Exec --> Arb
    Exec --> Hooks
    Exec --> Desktop
    Orch --> Voice
    Voice --> CloudLocal

    Agents <--> ExtSrv
    ExtSrv --> Bus
    ExtSrv --> Exec
    Orch --> MCPCli

    AppDel --> MenuBar
    AppDel --> Pill
    AppDel --> Overlay
    AppDel --> Settings
    Managers -.-> Orch
    State -.-> AppDel
```

### Module Responsibilities

| Target | Path | Responsibility |
| --- | --- | --- |
| `WingsuitCore` | [Sources/Core/](../Sources/Core) | Typed `EventBus`, `RuntimeStateStore`, `SettingsStore`, `ModeManager` (YAML + FSEvents), `ProviderManager` (Keychain + OAuth + model capability catalog), `RoutineManager`, `DesktopContext`, `PillPositionEngine`, unified `os.Logger` (`com.wingsuit.app`). |
| `WingsuitSensors` | [Sources/Sensors/](../Sources/Sensors) | `HexAudioBridge` (mic capture, AEC, speaker-bleed cancellation, Hex Parakeet / Apple Speech STT, `DelimiterFSM`), `ScreenStream` (`ScreenCaptureKit` dirty rects, JPEG/PNG snapshots, system-audio RMS), `SemanticMapEngine` (`AXUIElement` tree walker + Vision OCR fusion). |
| `WingsuitArbitration` | [Sources/Arbitration/](../Sources/Arbitration) | `CursorArbitrator` passive HID `CGEvent` tap, synthetic `0x57494E47` filtering, 1500ms human-yield debounce, 600ms `double_esc` hard abort. |
| `WingsuitActuators` | [Sources/Actuators/](../Sources/Actuators) | `ActionExecutor` (25+ desktop/HUD/system tools with pre-flight AX bounds checks and smooth cursor interpolation), `HookRunner` (stdin/stdout JSON shell hooks), `VoiceFeedbackController` (neural + macOS TTS with barge-in). |
| `WingsuitRouting` | [Sources/Routing/](../Sources/Routing) | `AutoIntentRouter`, `AppleIntelligenceClient`, `System1Router`, `System2Client`, `ExtensionServer` (`127.0.0.1:4190`), `MCPServer` + `MCPStdioBridge`, `MCPClientManager`, `MCPAgentInstaller`. |
| `WingsuitUI` | [Sources/UI/](../Sources/UI) | `StatusBarController`, `FloatingPillPanel`, `SpatialOverlayWindow`, `CoachCardView`, 5-tab `SettingsWindowController`, and `SetupWizardWindowController`. |
| `WingsuitApp` | [Sources/WingsuitApp/](../Sources/WingsuitApp) | Dual entry point (`--mcp` stdio bridge vs. macOS menu-bar app), `AppDelegate`, `WingsuitOrchestrator`, and `AppIntents` (`WingsuitIntents.swift`). |

---

## 3. Object Interaction & Concurrency Model

Rather than passing direct callbacks between every subsystem, components communicate asynchronously over `EventBus` ([EventBus.swift](../Sources/Core/EventBus.swift)), a lock-protected multi-subscriber `AsyncStream<WingsuitEvent>` broadcaster (`bufferingNewest(256)`). Shared mutable state lives inside `OSAllocatedUnfairLock`-guarded boxes (`RuntimeStateStore`, `SettingsStore`, and internal per-service state structs).

```mermaid
flowchart LR
    subgraph MainThread["MainActor (UI Only)"]
        AppDel["AppDelegate"]
        HUD["StatusBar / Pill / SpatialOverlay / Settings"]
        Hotkeys["Carbon Global Hotkeys"]
    end

    subgraph BusLayer["Lock-Free Fan-Out"]
        Bus["EventBus (AsyncStream)"]
        Store["RuntimeStateStore & SettingsStore"]
    end

    subgraph BgQueues["Dedicated Background Queues & Detached Tasks"]
        OrchTask["WingsuitOrchestrator Event Loop (Task.detached .utility)"]
        PercTask["Periodic OCR Loop (every 2.5s when listening)"]
        AXQ["com.wingsuit.ax-walker (250ms IPC / 180ms walk cap)"]
        OCRQ["com.wingsuit.vision-ocr"]
        ArbQ["com.wingsuit.arbitrator (.userInteractive)"]
        NetQ["com.wingsuit.extension-server (NWListener :4190)"]
        TTSQ["com.wingsuit.voice-feedback"]
    end

    Hotkeys --> Bus
    HUD --> Bus
    Bus --> AppDel
    AppDel --> HUD
    Store --> AppDel

    Bus --> OrchTask
    OrchTask --> AXQ
    OrchTask --> OCRQ
    PercTask --> AXQ
    PercTask --> OCRQ
    OrchTask --> TTSQ
    ArbQ --> Bus
    NetQ --> Bus
```

**Why this prevents UI hangs (spinning beachball):**
- `MainThreadWatchdog` monitors `@MainActor` responsiveness (2.0s interval, 1.5s stall threshold).
- `SemanticMapEngine` enforces single-flight coalescing (`isCapturing`), a `0.75s` minimum background refresh interval, a `250ms` AX messaging timeout, and a `180ms` walk deadline on `com.wingsuit.ax-walker`.
- `CursorArbitrator` deduplicates high-frequency mouse moves while already yielded so `EventBus` is never flooded.

---

## 4. End-to-End Execution Sequence

When the user speaks (or types via `⌘D` inline pill input), execution runs in two phases: **Phase A** paints live predictive hints as partial words arrive, and **Phase B** classifies and executes the committed utterance.

```mermaid
sequenceDiagram
    autonumber
    actor User
    participant Audio as HexAudioBridge + DelimiterFSM
    participant Bus as EventBus
    participant Orch as WingsuitOrchestrator
    participant Map as SemanticMapEngine + ScreenStream
    participant Router as AutoIntentRouter
    participant S1 as System1Router
    participant S2 as System2Client
    participant Exec as ActionExecutor + CursorArbitrator
    participant HUD as SpatialOverlay / Pill / VoiceFeedback

    rect rgb(28, 45, 58)
        Note over User,HUD: Phase A — Speculative Predictive Painting (Partial Transcript)
        User->>Audio: Speaks partial words
        Audio->>Bus: .transcriptPartial(text)
        Bus->>Orch: handleEvent(.transcriptPartial)
        Orch->>S1: handlePartialTranscript(text, map, desktopContext)
        S1-->>Bus: .predictivePreviewChanged("Click Submit...")
        S1-->>Exec: Optional non-destructive step (hud.highlight_node / ui.hover)
        Exec->>HUD: Draw cyan preview ring / pill preview badge
    end

    rect rgb(35, 32, 55)
        Note over User,HUD: Phase B — Committed Utterance & Dual-Process Execution
        User->>Audio: Finishes utterance (VAD pause or "end command")
        Audio->>Bus: .transcriptCommitted(text, kind, channel)
        Bus->>Orch: processCommittedUtterance()
        Orch->>S1: cancelSpeculativeWork()
        Orch->>Exec: clearHumanYieldForExplicitCommand()
        Orch->>Map: captureFrontmostMap() + augmentWithOCR() if stale
        Orch->>Router: classify(utterance, activeApp, contextVariables, desktopContext)

        alt Lane: routine / modeHandoff / agentDispatch / hudAnswer
            Router-->>Orch: Target Lane
            Orch->>S2: dispatchToLocalAgent() or answerQuery()
            S2-->>Orch: Response / CoachCard
            Orch->>HUD: Push CoachCard + speakIfEnabled()
        else Lane: uiPilot (default computer use)
            Router-->>Orch: .uiPilot(utterance)
            Note over Orch: Splits compound clauses ("switch to Vivaldi and open tab 2")
            loop For each clause
                Orch->>S1: route(clause, fused AX+OCR map, desktopContext, JPEG)
                alt Resolved by Deterministic Fast-Path or System 1 Model
                    S1-->>Orch: .toolCall / .toolSteps
                    Orch->>Exec: execute(steps, mode)
                    Note over Exec: Allowlist -> Human Yield Wait -> pre_action_exec Hook -> ±12pt Bounds Check -> 0x57494E47 CGEvent
                    alt Execution succeeded
                        Exec-->>Orch: .executed
                        Orch->>HUD: Update status + speakIfEnabled()
                    else Stale target bounds
                        Exec-->>Orch: .staleTarget(nodeId)
                        Orch->>S2: escalateToSystem2(freshMap, screenshot, reason)
                        S2-->>Orch: Recovery steps / CoachCard / Overlays
                        Orch->>Exec: execute(recoverySteps)
                    end
                else Low confidence / unmapped canvas
                    S1-->>Orch: .escalate(reason)
                    Orch->>S2: escalateToSystem2(map, screenshot, history)
                    S2-->>Orch: Steps / CoachCard / Mode upsert
                    Orch->>Exec: execute(steps)
                    Orch->>HUD: Render cards/overlays + speakIfEnabled()
                end
            end
        end
    end
```

---

## 5. Granular Subsystem Breakdown

### 5.1 Perception & Audio Pipeline

Located in [Sources/Sensors/](../Sources/Sensors):

1. **Audio Capture, AEC & STT (`HexAudioBridge.swift`):**
   - Captures microphone audio via `AVAudioEngine` with hardware voice processing (AEC) when enabled, and cross-references live system-audio RMS from `ScreenStream` (`SCStreamOutputType.audio`) to suppress speaker bleed (so YouTube/meeting audio playing through speakers does not trigger desktop commands).
   - Supports two STT backends configured in `WingsuitSettings.sttEngine`: **Hex CLI (`hex transcribe` / Parakeet)** using local VAD segmentation, or **Apple Speech** (`SFSpeechRecognizer`).
   - Dynamically receives contextual vocabulary (running app names + top visible AX/OCR node labels) whenever `SemanticMapEngine` updates, improving recognition of app and button names.
   - Commits utterances only when speech energy settles (`shouldCommitUtterance` checks active VAD and avoids cutting off dangling filler/preposition tokens).

2. **Optional Spoken Delimiter FSM & User Override (`DelimiterFSM` in `HexAudioBridge.swift`):**
   - Quick commands execute automatically in `idle` via passthrough, while explicit delimiters let the user dictate long, halting multi-pause instructions safely.
   - Spoken abort/override phrases (`"stop now"`, `"cancel command"`, `"scratch that"`, `"stand down"`, `"my controls"`, `"wingsuit stop"`, `"abort"`) immediately clear buffers and enter **User Override Mode** until resumed (`"your controls"`, `"wingsuit resume"`, `"autopilot on"`, or clicking the pill badge).

```mermaid
stateDiagram-v2
    [*] --> Idle

    Idle --> RecordingCommand : "start command" / "command" / "wingsuit command"
    Idle --> RecordingAnnotation : "annotation"
    Idle --> Idle : Passthrough utterance -> .transcriptCommitted
    Idle --> UserOverride : "stand down" / "my controls" / "stop now"

    RecordingCommand --> RecordingCommand : Halting chunks buffered
    RecordingCommand --> Idle : "end command" / "execute" -> .transcriptCommitted(.command)
    RecordingCommand --> UserOverride : "cancel" / "scratch that" / "stop now"

    RecordingAnnotation --> RecordingAnnotation : Halting chunks buffered
    RecordingAnnotation --> Idle : "end annotation" -> .transcriptCommitted(.annotation)
    RecordingAnnotation --> UserOverride : "cancel" / "stop now"

    UserOverride --> Idle : "your controls" / "wingsuit resume" / pill click
```

3. **Fused Screen Perception (`ScreenStream.swift` + `SemanticMapEngine.swift`):**
   - `ScreenStream` runs a `ScreenCaptureKit` `SCStream` (default capped at 15 FPS) emitting `.dirtyRectsDetected` whenever pixels change, plus on-demand cropped JPEG/PNG snapshots and system-audio RMS telemetry.
   - `SemanticMapEngine` walks the frontmost window’s `AXUIElement` tree (auto-enabling `AXEnhancedUserInterface` for Chromium/Electron apps) to assign deterministic `ax_N` IDs with screen-space bounds, capped at 400 raw nodes and persisted to per-app layout caches.
   - **AX + Vision OCR Fusion:** A background loop (every `2.5s` while listening) and on-demand commit refreshes capture a cropped window JPEG (max 1280px) and run Apple `Vision` text recognition (`VNRecognizeTextRequest`), merging unrecognized text regions (browser tab strips, canvas/Electron chrome, custom buttons) as `ocr_*` / `ocr_chrome_*` nodes valid for `6.0s`.
   - Before System 1 sees the map, `SemanticMap.compactTSV` prunes non-interactive clutter and serializes top-ranked nodes into compact one-line tuples (`ax_12|btn|"Submit"|x:410,y:365`) to minimize prompt tokens and latency.

---

### 5.2 Dual-Process Intelligence, Intent Routing & Provider Catalog

Located in [Sources/Routing/](../Sources/Routing) and [ProviderManager.swift](../Sources/Core/ProviderManager.swift):

```mermaid
flowchart TD
    In["Committed Utterance"] --> Wake{"Wake Prefix? (Hey Wingsuit / Ask Wingsuit)"}
    Wake -- Yes --> DetCoreW["Deterministic Core Check (slash / routine / UI verb / app)"]
    DetCoreW -- Matched --> LaneMatch["Route to Matched Lane"]
    DetCoreW -- General Question --> HudAns["Lane: hudAnswer -> System2Client.answerQuery()"]

    Wake -- No --> DetCore["Deterministic Core Classifier"]
    DetCore -- "/slash or trigger match" --> Routine["Lane: routine -> RoutineManager"]
    DetCore -- "mode switch phrase" --> Handoff["Lane: modeHandoff -> ModeManager"]
    DetCore -- "explicit agent prefix" --> Agent["Lane: agentDispatch -> OpenCode / Claude / Codex / Hermes"]
    DetCore -- "UI / app / tab / shortcut intent" --> Pilot["Lane: uiPilot"]
    DetCore -- Ambiguous --> AppleFM["Apple FoundationModels (SystemLanguageModel.default)"]
    AppleFM -- "mode_handoff / routine / ui_pilot / hud_answer" --> LaneMatch
    AppleFM -- "ambient chatter or unaddressed agent_dispatch" --> Ignore["Lane: ignore (Safety Gate)"]

    Pilot --> Split["Split Compound Clauses"]
    Split --> S1Det["System1Router: Deterministic Fast-Path (0ms)"]
    S1Det -- Resolved --> Execute["ActionExecutor"]
    S1Det -- Unresolved --> S1Model["System1Router: Active System 1 Provider (MLX / Codex / OpenRouter / Gemini / OpenAI)"]
    S1Model -- "Structured JSON ActionStep(s)" --> Execute
    S1Model -- "Low Confidence / Unmapped" --> S2["System2Client: Active System 2 Provider or Local Agent"]
    S2 --> Execute
```

#### Per-Role Model Selection & Capability Autodetection
`ProviderManager` persists provider profiles in `~/.config/wingsuit/providers.json` (credentials stay strictly in macOS Keychain via `KeychainSecretStore`) and supports:
- **Independent Role Slots:** Any provider can be assigned to **System 1** (`isDefaultSystem1`, `system1Model`), **System 2** (`isDefaultSystem2`, `defaultModel`), and/or **Voice / TTS** (`isDefaultVoice`, `voiceModel`), resolved at runtime through `profile.effectiveModel(for:)`.
- **Wire Adapters:**
  - `openai_chat` (`POST /v1/chat/completions`, plus ChatGPT/Codex SSE `POST /responses` for `chatgpt.com/backend-api/codex`)
  - `anthropic_messages` (`POST /v1/messages`)
  - `agent_dispatch` (OpenCode HTTP `:4096`, Claude Code CLI, Codex CLI, Hermes)
  - `apple_foundation_models` (on-device `SystemLanguageModel`)
- **Capability Autodetection:** Fetching models parses provider-specific metadata into `DiscoveredModelInfo` tags (`system1`, `system2`, `vision`, `voice`):
  - **ChatGPT / Codex:** `/models` + `~/.codex/models_cache.json` classified into **Astra** (Deep Planner), **Terra** (Vision & Computer Use), **Sol** (Fast Balanced & Coding), and **Luna** (Fast Reflex).
  - **OpenRouter:** Reads `data[].architecture.input_modalities` and `output_modalities`.
  - **Google AI Studio:** Queries native `v1beta/models?pageSize=200` with `x-goog-api-key` and strips `"models/"`.
  - **oMLX / OpenAI / Ollama / LM Studio:** Inspects `model_type` (e.g. `"vlm"`) and model naming heuristics.

---

### 5.3 Cooperative Cursor Arbitration & Safe Execution

Located in [CursorArbitrator.swift](../Sources/Arbitration/CursorArbitrator.swift), [ActionExecutor.swift](../Sources/Actuators/ActionExecutor.swift), and [HookRunner.swift](../Sources/Actuators/HookRunner.swift):

```mermaid
stateDiagram-v2
    [*] --> Idle

    Idle --> Agent : ActionExecutor calls beginAgentControl()
    Agent --> Idle : Steps complete -> endAgentControl()

    Agent --> Human : Untagged physical HID event (mouse/click/scroll/key)
    Idle --> Human : Untagged physical HID event

    Human --> Human : More physical input (resets 1500ms debounce timer)
    Human --> Idle : 1500ms human idle elapsed OR explicit command committed

    Agent --> Aborted : Double Esc within 600ms (or "stop now")
    Human --> Aborted : Double Esc within 600ms
    Idle --> Aborted : Double Esc within 600ms
    Aborted --> Idle : Orchestrator cancels speculative work, stops TTS, clears flag
```

**Execution Pipeline Inside `ActionExecutor.execute(steps:mode:)`:**
1. **Abort & Tool Allowlist Gate:** Verifies `!arbitrator.isAborted()` and checks `mode.tools` (plus `ExternalToolRegistry` and `speculativeAllowlist` when `step.isSpeculative == true`).
2. **Human-Yield Backoff:** If `ControlOwner == .human`, waits up to `resumeIdleDebounceMs + 2500ms` for the user to finish, returning `.yieldedToHuman` if the human retains control.
3. **`pre_action_exec` Shell Hook:** Runs the mode’s optional policy script via `HookRunner` (`stdin` JSON -> `stdout` `{"allow": true/false, "reason": "..."}`).
4. **Pre-Flight AX Bounds Verification:** Before clicking an `ax_N` target, re-checks the node’s live screen bounds against a `±12.0 pt` tolerance (`WingsuitConfig.preflightBoundsTolerancePt`). If the target moved or disappeared, returns `.staleTarget(nodeId)` so the orchestrator can refresh the map and escalate to System 2.
5. **Tagged Synthesis:** Interpolates cursor motion smoothly and stamps every synthesized `CGEvent` with `eventSourceUserData = 0x57494E47` (`"WING"`), checking `activeMotionToken` at each step so mid-flight human movement halts motion immediately.
6. **`post_action_exec` Lifecycle Hook:** Fires asynchronously after step completion.

**Built-in Tool Surface (25 tools + dynamic external webhooks):**
- **UI & Pointer:** `ui.hover`, `ui.click`, `ui.double_click`, `ui.right_click`, `ui.drag`, `ui.scroll`, `ui.type_text`, `ui.key_chord`, `menu.click`
- **Apps & System:** `app.focus`, `app.launch`, `app.quit`, `app.hide`, `system.open_url`, `system.open_path`, `system.window_tile`, `system.volume`, `system.media`, `clipboard.read`, `clipboard.write`
- **HUD & Self-Modification:** `hud.highlight_node`, `hud.draw_callout`, `hud.render_card`, `hud.clear`, `modes.upsert`

---

### 5.4 Voice Feedback & Three-Surface Native HUD

#### Voice Feedback ([VoiceFeedbackController.swift](../Sources/Actuators/VoiceFeedbackController.swift))
- **3 Feedback Modes** (cycled via `⌘⇧V` or pill button):
  1. **Silent HUD** *(default)* — Visual cards & spatial rings only.
  2. **Spoken Summary** — Concise spoken confirmation after committed actions/answers.
  3. **Conversational Voice** — Continuous listening with immediate barge-in (`stopSpeaking()` on user speech) and configurable idle auto-revert back to Silent HUD.
- **TTS Engine Routing:** Supports macOS Built-in (`AVSpeechSynthesizer` scoring Siri Natural/Premium/Enhanced voices while filtering novelty voices), dedicated OpenAI / Gemini / ElevenLabs / Kokoro Local endpoints, and **Active Voice Provider (`providerDefault`)** which dispatches to whichever provider has `isDefaultVoice == true` (Gemini native audio, OpenAI `/audio/speech`, or OpenRouter/OpenAI chat audio `modalities: ["text", "audio"]`), always falling back cleanly to `AVSpeechSynthesizer`.

#### Three Native HUD Surfaces ([Sources/UI/](../Sources/UI))

| Surface | Class | Behavior & Controls |
| --- | --- | --- |
| **Menu Bar** | [StatusBarController.swift](../Sources/UI/StatusBarController.swift) | Dynamic `idle` / `active` / `yield` template icon, mode switcher, screen-share privacy toggle, Settings launcher, Setup Wizard, and TCC diagnostics. |
| **Floating Pill** | [FloatingPillPanel.swift](../Sources/UI/FloatingPillPanel.swift) + [PillPositionEngine.swift](../Sources/Core/PillPositionEngine.swift) | Glassmorphic non-activating `NSPanel`. Supports freeform drag, 2-finger trackpad swipe snapping to 8 perimeter dock positions, automatic vertical layout near left/right edges (with manual toggle), live audio waveform, mic mute toggle (`⌘⇧L`), feedback mode toggle (`⌘⇧V`), inline text input (`⌘D`), hide/show (`⌃Space`), and User Override resume banner. |
| **Spatial Overlay** | [SpatialOverlayWindow.swift](../Sources/UI/SpatialOverlayWindow.swift) + [CoachCardView.swift](../Sources/UI/CoachCardView.swift) | Full-screen click-through transparent `NSWindow` (`ignoresMouseEvents = true`), `sharingType` bound to `mode.hud.visibleInScreenshare` (`.none` hides it from Zoom/Meet/Screen Share), animated target bounding rings, node callouts, and compact auto-expiring coaching cards. |
| **Settings & Wizard** | [SettingsWindowController.swift](../Sources/UI/SettingsWindowController.swift), [SetupWizardWindowController.swift](../Sources/UI/SetupWizardWindowController.swift) | 5 tabs: **General & Voice**, **Providers & Models** (3 active slot cards + categorized catalog + per-role pickers), **Routines & Agents**, **Modes** (form + raw YAML hot-reload), and **MCP & Diagnostics**. |

---

### 5.5 Bidirectional MCP & Local Extension API

Located in [ExtensionServer.swift](../Sources/Routing/ExtensionServer.swift), [MCPServer.swift](../Sources/Routing/MCPServer.swift), [MCPClientManager.swift](../Sources/Routing/MCPClientManager.swift), and [MCPAgentInstaller.swift](../Sources/Routing/MCPAgentInstaller.swift):

```mermaid
sequenceDiagram
    participant ExtAgent as External Agent (Claude Code / Codex / OpenCode / Hermes)
    participant Stdio as WingsuitApp --mcp (MCPStdioBridge)
    participant HTTP as ExtensionServer (127.0.0.1:4190)
    participant MCP as MCPServer (JSON-RPC 2.0)
    participant Core as ModeManager / SemanticMapEngine / ActionExecutor / EventBus

    ExtAgent->>Stdio: JSON-RPC over stdin (tools/list or tools/call)
    Stdio->>HTTP: POST http://127.0.0.1:4190/mcp
    HTTP->>MCP: handleMessage(body)
    MCP->>Core: Execute tool (e.g. wingsuit_get_semantic_map / wingsuit_execute_action)
    Core-->>MCP: Result JSON
    MCP-->>HTTP: JSON-RPC 2.0 Response
    HTTP-->>Stdio: HTTP 200
    Stdio-->>ExtAgent: JSON-RPC over stdout
```

- **HTTP & JSON-RPC Control Plane (`127.0.0.1:4190`):**
  - `GET /v1/state` — Live runtime snapshot (active mode, cursor owner, HUD status, semantic map, utterances, external tools).
  - `POST /v1/mode/activate`, `POST /v1/modes/upsert` — Switch or hot-create YAML modes.
  - `POST /v1/hud/overlay` — Push bounding boxes, callouts, or coaching cards.
  - `POST /v1/tools/register` — Dynamically register external webhook tools.
  - `POST /`, `POST /rpc`, `POST /mcp` — JSON-RPC 2.0 & MCP protocol (`2024-11-05`).
- **9 Inbound MCP Tools (`MCPServer.catalogTools`):** `wingsuit_get_state`, `wingsuit_get_semantic_map`, `wingsuit_list_modes`, `wingsuit_activate_mode`, `wingsuit_upsert_mode`, `wingsuit_push_overlay`, `wingsuit_clear_hud`, `wingsuit_execute_action`, `wingsuit_register_tool`.
- **One-Click Installer & Outbound MCP:** `MCPAgentInstaller` detects and installs/uninstalls the `WingsuitApp --mcp` entry across local agent configs (JSON, TOML, YAML), while `MCPClientManager` reads external MCP servers from `~/.config/wingsuit/mcp.json` (or imported agent configs) so Routines can invoke external tools.

---

## 6. On-Disk State & Configuration Reference

| Location | Contents | Managed By |
| --- | --- | --- |
| `~/.config/wingsuit/settings.json` | Global voice, STT/TTS engine, feedback mode, pill position, onboarding flag | `SettingsStore` |
| `~/.config/wingsuit/providers.json` | Provider catalog, base URLs, per-role model selections (`default_model`, `system1_model`, `voice_model`), discovered capability catalogs (**zero secrets**) | `ProviderManager` |
| `~/.config/wingsuit/modes/*.yaml` | Declarative behavioral overlays (`auto`, `hex-coach`, `annotation-pipe`, `continuous-voice`, custom) hot-reloaded via `DispatchSource` | `ModeManager` |
| `~/.config/wingsuit/routines/*.yaml` | Reusable slash-command & voice-triggered routines with `{{variable}}` templates | `RoutineManager` |
| `~/.config/wingsuit/hooks/*.sh` | User-owned JSON policy/lifecycle hooks (`on_mode_enter`, `on_utterance_commit`, `pre_action_exec`, `post_action_exec`) | `HookRunner` |
| `~/.config/wingsuit/mcp.json` | Outbound external MCP server definitions | `MCPClientManager` |
| `~/.config/wingsuit/semantic-cache/` | Per-app cached AX layouts | `SemanticMapEngine` |
| macOS Keychain | Provider API keys, OAuth token sets, and dedicated TTS keys | `KeychainSecretStore` |
| Unified Logging (`com.wingsuit.app`) | Structured subsystem logs (`app`, `sensors`, `arbitration`, `actuators`, `routing`, `ui`, `watchdog`) viewable via `log show` or Diagnostics tab | [Logging.swift](../Sources/Core/Logging.swift) |
