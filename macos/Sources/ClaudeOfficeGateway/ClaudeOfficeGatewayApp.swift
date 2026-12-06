import AppKit
import SwiftUI

/// Same shape as config.json written by scripts/setup-windows.ps1 and macos/install.sh.
struct GatewayConfig: Codable {
    struct Model: Codable {
        var id: String
        var display_name: String
    }

    var ListenPort: Int
    var UpstreamScheme: String
    var UpstreamHost: String
    var UpstreamPort: Int
    var Models: [Model]
    var CORSAllowOrigin: String
}

/// Filesystem + launchd operations for the macOS menu-bar app.
/// nginx.conf rendering is shared with Windows: `macos-cli.ps1 render`.
enum Gateway {
    static var installDir: URL {
        if let override = ProcessInfo.processInfo.environment["COG_INSTALL_DIR"] {
            return URL(fileURLWithPath: override)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/ClaudeOfficeGateway")
    }

    static var configURL: URL { installDir.appendingPathComponent("config.json") }
    static let label = "io.github.claude-office-gateway"

    static func loadConfig() throws -> GatewayConfig {
        let data = try Data(contentsOf: configURL)
        return try JSONDecoder().decode(GatewayConfig.self, from: data)
    }

    static func saveConfig(_ config: GatewayConfig) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(config).write(to: configURL, options: .atomic)
    }

    /// Runs a CLI stage; throws with its stderr when it exits non-zero.
    static func run(_ executable: String, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let stderr = Pipe()
        process.standardError = stderr
        try process.run()
        process.waitUntilExit()
        if process.terminationStatus != 0 {
            let text = String(data: stderr.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            throw NSError(domain: "ClaudeOfficeGateway", code: Int(process.terminationStatus),
                          userInfo: [NSLocalizedDescriptionKey: text.isEmpty ? "\(executable) failed" : text])
        }
    }

    static func renderConfig() throws {
        try run("/usr/bin/env", ["pwsh", "-NoProfile", "-File",
                                 installDir.appendingPathComponent("scripts/macos-cli.ps1").path, "render"])
    }

    static func restartAgent() throws {
        try run("/bin/launchctl", ["kickstart", "-k", "gui/\(getuid())/\(label)"])
    }

    static func health(check port: Int) async -> Bool {
        var request = URLRequest(url: URL(string: "https://127.0.0.1:\(port)/healthz")!)
        request.timeoutInterval = 2
        let session = URLSession(configuration: .ephemeral,
                                 delegate: InsecureDelegate(), delegateQueue: nil)
        do {
            let (_, response) = try await session.data(for: request)
            return (response as? HTTPURLResponse)?.statusCode == 200
        } catch {
            return false
        }
    }
}

final class InsecureDelegate: NSObject, URLSessionDelegate {
    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard let trust = challenge.protectionSpace.serverTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }
}

@MainActor
final class GatewayModel: ObservableObject {
    @Published var config: GatewayConfig?
    @Published var healthy = false
    @Published var error: String?

    var listenPort: Int { config?.ListenPort ?? 0 }
    var upstreamPort: Int { config?.UpstreamPort ?? 0 }
    var officeURL: String { "https://127.0.0.1:\(listenPort)" }

    func refresh() async {
        do {
            config = try Gateway.loadConfig()
            healthy = await Gateway.health(check: listenPort)
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// Applies a new port: write config, re-render nginx.conf, restart launchd agent.
    func apply(listen: Int?, upstream: Int?) {
        do {
            guard var config = config else { return }
            if let listen { config.ListenPort = listen }
            if let upstream { config.UpstreamPort = upstream }
            try Gateway.saveConfig(config)
            try Gateway.renderConfig()
            try Gateway.restartAgent()
            self.config = config
            Task { await refresh() }
        } catch {
            self.error = error.localizedDescription
        }
    }
}

struct PortEditor: View {
    let title: String
    let prompt: String
    @Binding var value: String
    let onCommit: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline)
            Text(prompt).font(.caption).foregroundStyle(.secondary)
            TextField("Port", text: $value)
                .textFieldStyle(.roundedBorder)
                .frame(width: 160)
            HStack {
                Spacer()
                Button("Apply", action: onCommit).keyboardShortcut(.defaultAction)
            }
        }
        .padding()
    }
}

struct ContentView: View {
    @ObservedObject var model: GatewayModel
    @Environment(\.dismiss) private var dismiss
    @State private var newPort = ""
    @State private var newUpstream = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Circle()
                    .fill(model.healthy ? Color.green : Color.red)
                    .frame(width: 10, height: 10)
                Text(model.healthy ? "Running on \(model.officeURL)" : "Not responding on \(model.officeURL)")
                    .font(.headline)
            }

            Divider()

            PortEditor(title: "HTTPS listening port",
                       prompt: "Claude for Word/PPT connects to https://127.0.0.1:<port>. Update the add-in URL after changing it.",
                       value: $newPort) {
                guard let port = Int(newPort), (1...65535).contains(port), port != model.upstreamPort else {
                    model.error = "Enter a port between 1 and 65535, different from the upstream port."
                    return
                }
                model.apply(listen: port, upstream: nil)
            }

            PortEditor(title: "Upstream (proxy) port",
                       prompt: "The local proxy the gateway forwards to (for example cc-switch).",
                       value: $newUpstream) {
                guard let port = Int(newUpstream), (1...65535).contains(port), port != model.listenPort else {
                    model.error = "Enter a port between 1 and 65535, different from the listening port."
                    return
                }
                model.apply(listen: nil, upstream: port)
            }

            if let error = model.error {
                Text(error).font(.caption).foregroundStyle(.red)
            }

            Divider()

            HStack {
                Button("Copy Office URL") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(model.officeURL, forType: .string)
                }
                Button("Open logs") {
                    NSWorkspace.shared.open(Gateway.installDir.appendingPathComponent("logs"))
                }
                Spacer()
                Button("Restart") {
                    do { try Gateway.restartAgent(); Task { await model.refresh() } }
                    catch { model.error = error.localizedDescription }
                }
                Button("Quit") { NSApplication.shared.terminate(nil) }
            }
        }
        .padding(16)
        .frame(width: 440)
        .onAppear {
            Task {
                await model.refresh()
                newPort = model.listenPort > 0 ? String(model.listenPort) : ""
                newUpstream = model.upstreamPort > 0 ? String(model.upstreamPort) : ""
            }
        }
    }
}

@main
struct ClaudeOfficeGatewayApp: App {
    @StateObject private var model = GatewayModel()
    @State private var windowOpen = false

    var body: some Scene {
        MenuBarExtra {
            ContentView(model: model)
        } label: {
            Image(systemName: model.healthy ? "circle.fill" : "circle")
                .symbolRenderingMode(.palette)
                .foregroundStyle(model.healthy ? .green : .red)
        }
        .menuBarExtraStyle(.window)
    }
}
