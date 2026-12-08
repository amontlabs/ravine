// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SiloStudio",
    platforms: [.macOS(.v15)],
    products: [
        .executable(name: "SiloStudio", targets: ["SiloStudio"]),
    ],
    targets: [
        .executableTarget(
            name: "SiloStudio",
            path: "Sources/SiloStudio"
        ),
    ]
)
