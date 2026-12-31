// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "arbiter-workflow",
    platforms: [.macOS(.v13)],
    products: [
        .library(name: "ArbiterWorkflow", targets: ["ArbiterWorkflow"]),
        .executable(name: "arbiter-workflow", targets: ["ArbiterWorkflowCLI"])
    ],
    targets: [
        .target(name: "ArbiterWorkflow"),
        .executableTarget(name: "ArbiterWorkflowCLI", dependencies: ["ArbiterWorkflow"]),
        .testTarget(name: "ArbiterWorkflowTests", dependencies: ["ArbiterWorkflow"])
    ]
)
