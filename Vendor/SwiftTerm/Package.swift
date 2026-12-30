// swift-tools-version: 6.2
import PackageDescription
let package = Package(
    name: "SwiftTerm",
    platforms: [.iOS(.v14), .macOS(.v11)],
    products: [.library(name: "SwiftTerm", targets: ["SwiftTerm"])],
    targets: [
        .target(name: "SwiftTerm", path: "Sources/SwiftTerm", exclude: ["Mac/README.md", "Apple/Metal/Shaders.metal"], plugins: [.plugin(name: "SwiftTermBuildInfoPlugin")]),
        .executableTarget(name: "SwiftTermBuildInfoGenerator", path: "Sources/SwiftTermBuildInfoGenerator"),
        .plugin(name: "SwiftTermBuildInfoPlugin", capability: .buildTool(), dependencies: ["SwiftTermBuildInfoGenerator"]),
        .testTarget(name: "SwiftTermScrollTests", dependencies: ["SwiftTerm"]),
        .testTarget(name: "SwiftTermIOSScrollTests", dependencies: ["SwiftTerm"], path: "Tests/SwiftTermIOSScrollTests"),
    ],
    swiftLanguageModes: [.v6]
)
