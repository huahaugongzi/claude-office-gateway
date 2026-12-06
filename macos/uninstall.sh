#!/usr/bin/env bash
# Removes the launchd agent (keeps config, certificates and logs).
set -euo pipefail
LABEL="io.github.claude-office-gateway"
plist="$HOME/Library/LaunchAgents/$LABEL.plist"
launchctl bootout "gui/$(id -u)/$LABEL" >/dev/null 2>&1 || true
rm -f "$plist"
echo "Removed $LABEL. Files under ~/Library/Application Support/ClaudeOfficeGateway were kept."
