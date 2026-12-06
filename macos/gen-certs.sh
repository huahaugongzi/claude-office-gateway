#!/usr/bin/env bash
# Generates a TLS certificate for the gateway on macOS.
# Uses the machine's mkcert CA when available (already trusted by browsers),
# otherwise falls back to a self-signed cert in ~/Library/Application Support/ClaudeOfficeGateway/certs.
set -euo pipefail

dest="${COG_INSTALL_DIR:-$HOME/Library/Application Support/ClaudeOfficeGateway}/certs"
mkdir -p "$dest"

if command -v mkcert >/dev/null 2>&1; then
  mkcert -install >/dev/null 2>&1 || true
  mkcert -cert-file "$dest/server.pem" -key-file "$dest/server-key.pem" 127.0.0.1 localhost ::1
  echo "mkcert certificate written to $dest"
else
  openssl req -x509 -newkey rsa:2048 -nodes -days 3650 \
    -keyout "$dest/server-key.pem" -out "$dest/server.pem" \
    -subj "/CN=127.0.0.1" \
    -addext "subjectAltName=DNS:localhost,IP:127.0.0.1,IP:::1"
  echo "self-signed certificate written to $dest"
fi
