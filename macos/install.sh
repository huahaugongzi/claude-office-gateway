#!/usr/bin/env bash
# Claude Office Gateway - macOS installer
#
#   ./install.sh [--port 15443] [--upstream 15742] [--install-dir "/path"]
#
# Copies the scripts, creates a certificate, renders nginx.conf and registers a
# launchd LaunchAgent (kept running, started at login).
set -euo pipefail

PORT=15744
UPSTREAM=15742
INSTALL_DIR="${COG_INSTALL_DIR:-$HOME/Library/Application Support/ClaudeOfficeGateway}"
LABEL="io.github.claude-office-gateway"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --port) PORT="$2"; shift 2 ;;
    --upstream) UPSTREAM="$2"; shift 2 ;;
    --install-dir) INSTALL_DIR="$2"; shift 2 ;;
    -h|--help) sed -n '2,9p' "$0"; exit 0 ;;
    *) echo "unknown option: $1" >&2; exit 1 ;;
  esac
done

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo="$(dirname "$here")"

if ! [[ "$PORT" =~ ^[0-9]+$ ]] || (( PORT < 1 || PORT > 65535 )); then
  echo "invalid port: $PORT" >&2; exit 1
fi
if (( PORT == UPSTREAM )); then
  echo "listening port and upstream port must differ" >&2; exit 1
fi
if lsof -nP -iTCP:"$PORT" -sTCP:LISTEN >/dev/null 2>&1; then
  echo "port $PORT is already in use" >&2; exit 1
fi

echo "Installing to $INSTALL_DIR"
mkdir -p "$INSTALL_DIR"
cp -R "$repo/scripts" "$INSTALL_DIR/"
cp "$repo/config.sample.json" "$INSTALL_DIR/config.sample.json" 2>/dev/null || true

cat > "$INSTALL_DIR/config.json" <<EOF
{
  "ServiceName": "claude-office-gateway",
  "ListenPort": $PORT,
  "UpstreamScheme": "http",
  "UpstreamHost": "127.0.0.1",
  "UpstreamPort": $UPSTREAM,
  "Models": [
    { "id": "claude-opus-4-7", "display_name": "Claude Opus 4.7" },
    { "id": "claude-sonnet-4-6", "display_name": "Claude Sonnet 4.6" }
  ],
  "CORSAllowOrigin": "https://pivot.claude.ai",
  "CertFile": "",
  "KeyFile": "",
  "AutoGenerateCert": true
}
EOF

COG_INSTALL_DIR="$INSTALL_DIR" "$here/gen-certs.sh"

responses=()
while IFS= read -r line; do responses+=("$line"); done < <(COG_INSTALL_DIR="$INSTALL_DIR" pwsh -NoProfile -File "$here/macos-cli.ps1" render)
echo "rendered $INSTALL_DIR/logs/nginx.conf"

mkdir -p "$HOME/Library/LaunchAgents"
plist="$HOME/Library/LaunchAgents/$LABEL.plist"
cat > "$plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key>
  <array>
    <string>/opt/homebrew/bin/nginx</string>
    <string>-p</string><string>$INSTALL_DIR/</string>
    <string>-c</string><string>logs/nginx.conf</string>
  </array>
  <key>WorkingDirectory</key><string>$INSTALL_DIR</string>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>StandardOutPath</key><string>$INSTALL_DIR/logs/launchd.out.log</string>
  <key>StandardErrorPath</key><string>$INSTALL_DIR/logs/launchd.err.log</string>
</dict>
</plist>
EOF

launchctl bootout "gui/$(id -u)/$LABEL" >/dev/null 2>&1 || true
launchctl bootstrap "gui/$(id -u)" "$plist"

echo
echo "Gateway: https://127.0.0.1:$PORT"
echo "LaunchAgent: $plist"
echo "Change the port with: ./$(basename "$0" .sh)/../macos/gw.sh" 2>/dev/null || true
echo "  \"$(dirname "$here")/macos/gw.sh\" set-port <port>"
