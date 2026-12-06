#!/usr/bin/env bash
# Claude Office Gateway - powershell.exe shim for macOS (pwsh required).
# Usage: gw.sh status | set-port 15443 | restart ...
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
exec pwsh -NoProfile -File "$here/macos-cli.ps1" "$@"
