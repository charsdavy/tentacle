// swift-tools-version: 6.0
import Foundation
import PackageDescription

let tailscaleKitRelativePath = ".tailscale-kit/TailscaleKit.xcframework"
let tailscaleKitURL = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()
    .appendingPathComponent(tailscaleKitRelativePath)

var connectAPIDependencies: [Target.Dependency] = ["TentacleKit"]
var packageTargets: [Target] = [
    .target(name: "TentacleKit", resources: [.process("Resources")]),
]

if FileManager.default.fileExists(atPath: tailscaleKitURL.path) {
    let infoData = try Data(contentsOf: tailscaleKitURL.appendingPathComponent("Info.plist"))
    let info = try PropertyListSerialization.propertyList(from: infoData, format: nil) as? [String: Any]
    let libraries = info?["AvailableLibraries"] as? [[String: Any]] ?? []
    let supportedPlatforms = Set(libraries.compactMap { $0["SupportedPlatform"] as? String })
    var platforms: [Platform] = []
    if supportedPlatforms.contains("ios") { platforms.append(.iOS) }
    if supportedPlatforms.contains("macos") { platforms.append(.macOS) }
    if !platforms.isEmpty {
        connectAPIDependencies.append(.target(name: "TailscaleKit", condition: .when(platforms: platforms)))
    }
    packageTargets.append(.binaryTarget(name: "TailscaleKit", path: tailscaleKitRelativePath))
}

packageTargets.append(contentsOf: [
    .target(name: "ConnectAPI", dependencies: connectAPIDependencies),
    .target(name: "TerminalAPI", dependencies: ["TentacleKit", "ConnectAPI"]),
    .target(name: "MultiPlatformKit", dependencies: ["TentacleKit", "ConnectAPI", "TerminalAPI"]),
    .target(name: "TerminalUI", dependencies: ["TentacleKit", "MultiPlatformKit", .product(name: "SwiftTerm", package: "SwiftTerm")], resources: [.process("Resources")]),
    .testTarget(
        name: "MultiPlatformKitTests",
        dependencies: ["MultiPlatformKit", "ConnectAPI", "TerminalAPI", "TerminalUI", "TentacleKit", .product(name: "SwiftTerm", package: "SwiftTerm")],
        resources: [.copy("Fixtures")]
    ),
])

let package = Package(
    name: "TentacleModules",
    defaultLocalization: "en",
    platforms: [.iOS(.v17), .macOS(.v15)],
    products: [
        .library(name: "TentacleKit", targets: ["TentacleKit"]),
        .library(name: "ConnectAPI", targets: ["ConnectAPI"]),
        .library(name: "TerminalUI", targets: ["TerminalUI"]),
        .library(name: "MultiPlatformKit", targets: ["MultiPlatformKit"]),
    ],
    dependencies: [.package(path: "../../Vendor/SwiftTerm")],
    targets: packageTargets
)
