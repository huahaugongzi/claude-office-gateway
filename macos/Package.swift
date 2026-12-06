// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "ClaudeOfficeGateway",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "ClaudeOfficeGateway", targets: ["ClaudeOfficeGateway"])
    ],
    targets: [
        .executableTarget(
            name: "ClaudeOfficeGateway",
            path: "Sources/ClaudeOfficeGateway"
        )
    ]
)
