#!/usr/bin/env bash
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
mkdir -p ~/.config/wingsuit/modes ~/.config/wingsuit/hooks
cp -n "$REPO_ROOT"/modes/*.yaml ~/.config/wingsuit/modes/ || true
cp -n "$REPO_ROOT"/hooks/*.sh ~/.config/wingsuit/hooks/ || true
chmod +x ~/.config/wingsuit/hooks/*.sh
echo "Installed Wingsuit default modes and hooks to ~/.config/wingsuit/"
