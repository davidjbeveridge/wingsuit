#!/usr/bin/env bash
set -euo pipefail

# Wipes Wingsuit's user configuration so the First-Launch Setup Wizard
# triggers cleanly on next launch while preserving Developer ID TCC permissions.

CONFIG_DIR="$HOME/.config/wingsuit"
if [[ -d "$CONFIG_DIR" ]]; then
    rm -rf "$CONFIG_DIR"
    echo "Removed $CONFIG_DIR"
else
    echo "$CONFIG_DIR already absent"
fi

# Clear UserDefaults keys used by Wingsuit (pill geometry, etc.) without touching TCC.
defaults delete com.wingsuit.app 2>/dev/null || true
echo "Reset com.wingsuit.app user defaults (TCC grants untouched)."
