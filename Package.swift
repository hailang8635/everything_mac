// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "everything_mac",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "emac", targets: ["emac"]), .executable(name: "everything_mac", targets: ["everything_mac"])],
    targets: [
        .systemLibrary(name: "CSQLite"),
        .target(name: "CDirectoryScan"),
        .target(name: "FileSearchCore", dependencies: ["CSQLite", "CDirectoryScan"],
                resources: [.copy("Resources/index-config.json")]),
        .executableTarget(name: "emac", dependencies: ["FileSearchCore"]),
        .executableTarget(name: "everything_mac", dependencies: ["FileSearchCore"]),
        .testTarget(name: "FileSearchCoreTests", dependencies: ["FileSearchCore"]),
    ]
)
