// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "GlucyScope",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "GlucyScope", targets: ["GlucyScope"])
    ],
    targets: [
        .executableTarget(
            name: "GlucyScope",
            path: "Sources/GlucyScope",
            swiftSettings: [
                .enableUpcomingFeature("BareSlashRegexLiterals")
            ]
        ),
        .testTarget(
            name: "GlucyScopeTests",
            dependencies: ["GlucyScope"],
            path: "Tests/GlucyScopeTests"
        )
    ]
)
