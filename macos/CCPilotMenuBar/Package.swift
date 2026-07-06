// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "CCPilotMenuBar",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "ccpilot-menubar", targets: ["CCPilotMenuBar"]),
    ],
    targets: [
        .executableTarget(
            name: "CCPilotMenuBar",
            path: "Sources/CCPilotMenuBar"
        ),
    ]
)
