#!/usr/bin/env bash
# Enriches utterance commit JSON with frontmost app bundle ID and active browser URL (Arc/Chrome) if applicable.
set -euo pipefail
PAYLOAD=$(cat)
FRONT_APP=$(osascript -e 'tell application "System Events" to get bundle identifier of first application process whose frontmost is true' 2>/dev/null || echo "")
ACTIVE_URL=""
if [[ "$FRONT_APP" == "company.thebrowser.Browser" ]]; then
  ACTIVE_URL=$(osascript -e 'tell application "Arc" to get URL of active tab of front window' 2>/dev/null || echo "")
elif [[ "$FRONT_APP" == "com.google.Chrome" ]]; then
  ACTIVE_URL=$(osascript -e 'tell application "Google Chrome" to get URL of active tab of front window' 2>/dev/null || echo "")
fi
python3 -c '
import sys, json
data = json.loads(sys.argv[1])
data.setdefault("context", {})["frontmost_bundle_id"] = sys.argv[2]
if sys.argv[3]:
    data["context"]["active_url"] = sys.argv[3]
print(json.dumps(data))
' "$PAYLOAD" "$FRONT_APP" "$ACTIVE_URL"
