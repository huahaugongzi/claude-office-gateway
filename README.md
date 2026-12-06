# Claude Office Gateway

A tiny local **HTTPS + CORS gateway** that lets Claude for Word / PowerPoint talk to a
locally running model proxy such as [cc-switch](https://github.com/farion1231/cc-switch),
while giving you one place to **change the port** — from a tray icon, a CLI, or
`config.json`.

```
Claude for Word / PPT  ──►  https://127.0.0.1:15744  ──►  nginx (this gateway)  ──►  http://127.0.0.1:15742  ──►  cc-switch / API
                               editable port              CORS • TLS • /v1/models              upstream port
```

Office add-ins run in a WebView that insists on HTTPS, strict CORS preflights and a
private-network access header. The gateway handles all of that and serves a local
`/v1/models` list so the model picker is not empty.

## Features

- **Editable listening port** — tray menu, CLI (`set-port 15443`) or `config.json`. No
  hand editing of nginx configs; the gateway re-renders, validates (`nginx -t`) and restarts.
- **Editable upstream** — point it at whatever port your proxy listens on.
- **TLS out of the box** — uses your mkcert CA when present, otherwise generates a
  self-signed cert for `127.0.0.1`/`localhost`; you can also bring your own PEM pair.
- **Correct CORS for the Anthropic SDK** — echoes the `x-stainless-*` request headers,
  answers preflights with 204, dedupes upstream CORS headers, allows only the configured
  Origin (and `null`), answers Private Network Access requests.
- **Local `/v1/models`** — configurable model list for the Word/PPT model dropdown.
- **Request log** — `logs/requests.log` with origin, upstream status and timings.
- **Runs as a Windows service** (NSSM) with a tray status icon, or as a plain macOS
  `launchd` agent.

## Repository layout

```
scripts/
  setup-windows.ps1              installer: copies files, fetches nginx, writes config, registers service
  RunElevated.ps1                re-runs setup elevated (UAC)
  claude-office-gateway.cmd      CLI wrapper
  start-tray.cmd                 starts the tray icon hidden (Startup shortcut)
  powershell/
    ClaudeOfficeGateway.ps1      core: config, nginx rendering, TLS, service control
    claude-office-gateway.ps1    CLI: status / set-port / set-upstream / set-cert / test / logs
    tray.ps1                     tray icon with "Change listening port..."
macos/
  gen-certs.sh                   self-signed cert for macOS
  install.sh / uninstall.sh      launchd agent install
  Sources/ClaudeOfficeGateway/   SwiftUI menu-bar app + shared logic (swift build / xcodebuild)
tests/
  Test-GatewayCore.ps1           unit tests for config/rendering/TLS (PowerShell 5.1 compatible)
  fixtures/                      expected nginx.conf and a test certificate
build/
  Windows: Start-Menu + Startup shortcuts, portable ZIP
  macOS:   .app bundle via swift build or xcodebuild
```

## Quick start (Windows)

Requires Windows 10/11 with PowerShell 5.1, and either Git for Windows (for `openssl`)
or a PEM certificate you supply. NSSM is needed for the service mode
(`winget install NSSM.NSSM` or `choco install nssm`).

```powershell
git clone https://github.com/<owner>/claude-office-gateway.git
cd claude-office-gateway
powershell -ExecutionPolicy Bypass -File scripts\RunElevated.ps1
```

Then in the Office add-in use `https://127.0.0.1:15744` (the default port), auth
`Bearer`, and your cc-switch token.

### Changing the port

Any of these works; each one validates the port, re-renders `logs/nginx.conf`, runs
`nginx -t`, and restarts the service:

```powershell
# tray icon → "Change listening port..." (also updates the Office URL copy item)
# or, from a shell:
& "$env:LOCALAPPDATA\Programs\ClaudeOfficeGateway\scripts\claude-office-gateway.cmd" set-port 15443
# → Gateway restarted on https://127.0.0.1:15443
```

Remember to update the URL in the Word/PPT add-in afterwards.

Other commands:

| Command | Purpose |
| --- | --- |
| `status` | ports, service state, health check |
| `set-port <port>` | change HTTPS listening port |
| `set-upstream <port>` | change upstream (cc-switch) port |
| `set-upstream-host <host>` | change upstream host |
| `sync-claude-code` | apply `~/.claude/settings.json` (base URL, token, model list) |
| `set-cert <cert.pem> <key.pem>` | use your own certificate |
| `regenerate-cert` | recreate the self-signed certificate |
| `start` / `stop` / `restart` | control the Windows service |
| `test` | `nginx -t`, health check and `/v1/models` |
| `logs [n]` | tail the request log |
| `uninstall` | remove service and tray autostart |

### Configuration file

`%LOCALAPPDATA%\Programs\ClaudeOfficeGateway\config.json` (a copy starts as
[`config.sample.json`](config.sample.json)):

```json
{
  "ServiceName": "claude-office-gateway",
  "ListenPort": 15443,
  "UpstreamScheme": "http",
  "UpstreamHost": "127.0.0.1",
  "UpstreamPort": 15742,
  "Models": [{ "id": "claude-opus-4-7", "display_name": "Claude Opus 4.7" }],
  "CORSAllowOrigin": "https://pivot.claude.ai",
  "CertFile": "",
  "KeyFile": "",
  "AutoGenerateCert": true
}
```

Editing it by hand is fine — run `claude-office-gateway restart` to apply.

## Following Claude Code's configuration

The gateway does not keep its own copy of the endpoint settings. `sync-claude-code`
reads the file Claude Code itself uses and applies it:

| Claude Code setting | Gateway effect |
| --- | --- |
| `env.ANTHROPIC_BASE_URL` | upstream scheme, host and port |
| `env.ANTHROPIC_AUTH_TOKEN` (or `ANTHROPIC_API_KEY`) | sent as `Authorization: Bearer …` **only when the caller sends no credential** |
| `env.ANTHROPIC_MODEL` / per-tier models / top-level `model` | fallback model |
| `modelPicker.options` | the fallback `/v1/models` list (ids and labels) |

So whatever you point Claude Code at — cc-switch, magpie, a company gateway —
the Office add-in follows it after `claude-office-gateway sync-claude-code`.

## Quick start (macOS)

```bash
cd macos
./gen-certs.sh                      # mkcert if available, else openssl
./install.sh --port 15443 --upstream 15742
```

This renders `~/Library/Application Support/ClaudeOfficeGateway/nginx.conf`, installs a
`launchd` agent (`io.github.claude-office-gateway`) and, if you built the menu-bar app,
starts it.

## Packaging

### Windows

- **Portable / end users:** [`build/windows/make-release.ps1`](build/windows/make-release.ps1)
  produces `dist/claude-office-gateway-<version>-windows-x64.zip` containing nginx
  (downloaded and checksum-verified at build time), the scripts and a `RunElevated.ps1`
  entry point.
- **Installer:** the same script can produce an Inno Setup installer when `ISCC.exe`
  is installed (`-Installer`). The installer adds a Start-menu entry and can register
  the service and tray autostart.
- The release ZIP is attached to GitHub Releases by `.github/workflows/release.yml`.

### macOS

- **Menu-bar app:** `macos/Sources/ClaudeOfficeGateway` is a SwiftUI `MenuBarExtra`
  app with the same features as the Windows tray (status, change port, change upstream,
  restart). Build with

  ```bash
  cd macos && swift build -c release            # .build/release/ClaudeOfficeGateway
  # or
  xcodebuild -project ClaudeOfficeGateway.xcodeproj -scheme ClaudeOfficeGateway
  ```

- `.github/workflows/release.yml` builds it on a `macos-latest` runner, wraps the binary
  into `Claude Office Gateway.app` and uploads a `.zip`. Signing/notarization require
  your own Apple credentials — the workflow builds unsigned by default.

## How it works (and the gotchas it solves)

1. **HTTPS is mandatory** — Office WebView refuses plain HTTP, so nginx terminates TLS
   on `127.0.0.1`.
2. **CORS preflight must echo headers** — the Anthropic SDK sends `x-stainless-*`; a
   missing header shows up as the generic "Unable to connect" error. The config maps
   `Access-Control-Request-Headers` back into `Access-Control-Allow-Headers`.
3. **No duplicate CORS headers** — upstream CORS headers are stripped so the browser
   only sees the gateway's.
4. **`/v1/models` is answered locally** — many proxies 404 it, leaving the model picker
   empty.
5. **`X-Api-Key` becomes `Authorization: Bearer …`** when no Authorization header is
   present, matching how the Office add-in authenticates.
6. **Browser markers are stripped upstream** — no `Origin`, `Referer`,
   `X-Forwarded-For` or `X-Forwarded-Proto`. Local proxies such as
   [magpie](https://magpie.run) answer 403 to any request carrying an `Origin`
   (they assume a web page is calling them directly) or a forwarding header (they
   assume it came from another machine). The Office WebView talks to this gateway,
   which enforces its own `CORSAllowOrigin` allow-list, so those headers have no
   business reaching the upstream.
7. **`/v1/models` prefers the upstream** and falls back to the configured list on
   404/405 — magpie's real model ids reach the Office picker (the id the picker
   sends must be one the upstream accepts), while cc-switch, which does not
   implement the endpoint, keeps working with the static list.

## Security notes

- The gateway listens on `127.0.0.1` only; it does not expose anything to the LAN by
  default.
- `CORSAllowOrigin` restricts which browser origins get CORS permission. Keep it at
  the Office origin; the pre-existing "reflect any origin" behaviour is deliberately
  not reproduced.
- Certificates live in `certs/` inside the install dir and are never committed here.

## Development

```powershell
powershell -ExecutionPolicy Bypass -File tests\Test-GatewayCore.ps1
```

The tests run on stock Windows PowerShell 5.1 and cover config merging/validation,
port checks, nginx rendering (including injection attempts) and TLS material.

## License

MIT — see [LICENSE](LICENSE).
