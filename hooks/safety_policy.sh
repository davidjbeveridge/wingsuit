#!/usr/bin/env bash
# User-programmable pre_action_exec hook for Wingsuit.
# Reads action JSON on stdin; outputs {"allow": true} or {"allow": false, "reason": "..."} on stdout.
set -euo pipefail
PAYLOAD=$(cat)
echo '{"allow": true}'
