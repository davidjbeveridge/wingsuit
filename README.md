# Wingsuit

Local-first, mode-driven macOS (`macOS 15.0+`, Apple Silicon) user-space daemon and three-surface HUD for continuous desktop perception, speculative voice-and-text execution, cooperative shared-cursor arbitration, and click-through spatial overlays.

## Quick Start

```bash
# Install default YAML modes and lifecycle shell hooks into ~/.config/wingsuit/
./scripts/install_config.sh

# Run unit tests
swift test

# Build, iconutil-package, and ad-hoc codesign dist/Wingsuit.app
./scripts/build_app.sh
```

## Architecture

- **Core (`Sources/Core`)**: Declarative YAML `ModeManager` (`Yams` + `DispatchSource` hot-reload), typed `EventBus`, and `WingsuitConfig` / `DesignTokens`.
- **Sensors (`Sources/Sensors`)**: `SemanticMapEngine` (`AXUIElement` walker + per-app layout cache), `ScreenStream` (`ScreenCaptureKit` dirty-rect monitor + PNG snapshot), and `HexAudioBridge` (Hex local streaming API + JSONL tail + spoken `DelimiterFSM`).
- **Arbitration (`Sources/Arbitration`)**: `CursorArbitrator` passive `CGEvent.tapCreate` HID listener yielding immediately to untagged human input, with `1500ms` idle resume debounce and `double_esc` hard abort.
- **Actuators (`Sources/Actuators`)**: `ActionExecutor` (smooth `0x57494E47`-tagged `CGEvent` synthesis + pre-flight AX bounds verification) and `HookRunner` (`stdin`/`stdout` JSON shell hooks).
- **Routing (`Sources/Routing`)**: `System1Router` (OpenAI-compatible MLX client + `250ms` speculative partial-transcript gate), `System2Client` (OpenCode / Hermes HTTP webhook/session client), and `ExtensionServer` (`NWListener` HTTP + JSON-RPC 2.0 on `127.0.0.1:4190`).
- **UI (`Sources/UI`)**: `StatusBarController` (`NSStatusItem`), `FloatingPillPanel` (non-activating glassmorphic `NSPanel`, `⌃Space`, `⌘D`), `SpatialOverlayWindow` (click-through transparent `NSWindow` with `sharingType` privacy control), and `CoachCardView`.
