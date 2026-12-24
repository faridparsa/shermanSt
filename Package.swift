// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ShermanSt",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "ShermanSt", targets: ["ShermanStApp"]),
        .executable(name: "ShermanStCoreChecks", targets: ["ShermanStCoreChecks"]),
        .executable(name: "ShermanStMCPServer", targets: ["ShermanStMCPServer"]),
        .executable(name: "ShermanStGuestAgent", targets: ["ShermanStGuestAgent"]),
        .executable(name: "shermanst-cli", targets: ["ShermanStCLI"])
    ],
    targets: [
        .target(
            name: "ShermanStCore",
            path: "Sources/ShermanStCore"
        ),
        .executableTarget(
            name: "ShermanStApp",
            dependencies: ["ShermanStCore"],
            path: "Sources/ShermanStApp",
            linkerSettings: [
                .linkedFramework("DiskArbitration"),
                .linkedFramework("Virtualization"),
                .linkedLibrary("bsm")
            ]
        ),
        .executableTarget(
            name: "ShermanStCoreChecks",
            dependencies: ["ShermanStCore"],
            path: "Tests/ShermanStCoreChecks"
        ),
        .executableTarget(
            name: "ShermanStMCPServer",
            dependencies: ["ShermanStCore"],
            path: "Sources/ShermanStMCPServer"
        ),
        .executableTarget(
            name: "ShermanStGuestAgent",
            dependencies: ["ShermanStCore"],
            path: "Sources/ShermanStGuestAgent"
        ),
        .executableTarget(
            name: "ShermanStCLI",
            dependencies: ["ShermanStCore"],
            path: "Sources/ShermanStCLI"
        )
    ]
)
