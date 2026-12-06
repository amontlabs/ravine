// swift-tools-version: 6.0
import Foundation
import PackageDescription

// The engine's client library is built by Zig into `app/.zig-out` (run
// `Scripts/build-engine-lib.sh`), apart from `engine/zig-out`, which the engine's own check
// builds for this Mac's version of macOS. Its path is found from this manifest's own place, so
// any checkout of the repository builds without a path of one machine. The archive is passed by
// its path, so the linker takes it and no other library of the same name.
let appDirectory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let engineArchive = appDirectory.appendingPathComponent(".zig-out/lib/libskerne_client.a").path

let package = Package(
    name: "Skerne",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "SkerneClient", targets: ["SkerneClient"]),
        .library(name: "SkerneAppCore", targets: ["SkerneAppCore"]),
        .library(name: "SkerneAppUI", targets: ["SkerneAppUI"]),
        .executable(name: "SkerneApp", targets: ["SkerneApp"]),
    ],
    targets: [
        // The C interface of the engine's client as a module: the header installed in
        // `app/.zig-out/include` with the archive, so the two are always of one build.
        .target(name: "CSkerneClient"),
        .target(
            name: "SkerneClient",
            dependencies: ["CSkerneClient"],
            linkerSettings: [.unsafeFlags([engineArchive])]
        ),
        // The store and the view models: everything the views read, and no view.
        .target(name: "SkerneAppCore", dependencies: ["SkerneClient"]),
        // The views, the scenes and the app's delegate: everything the app shows, apart from the
        // program, so tests can import them.
        .target(name: "SkerneAppUI", dependencies: ["SkerneClient", "SkerneAppCore"]),
        // The program alone: its `@main` type shows the scenes of `SkerneAppUI`.
        .executableTarget(name: "SkerneApp", dependencies: ["SkerneClient", "SkerneAppCore", "SkerneAppUI"]),
        // What test targets share: the gate that runs one suite at a time on `libskerne_client`.
        .target(name: "SkerneTestSupport", path: "Tests/SkerneTestSupport"),
        .testTarget(
            name: "SkerneClientTests",
            dependencies: ["SkerneClient", "SkerneTestSupport"],
            resources: [.copy("Fixtures")]
        ),
        .testTarget(name: "SkerneAppTests", dependencies: ["SkerneAppCore", "SkerneClient", "SkerneAppUI"]),
        // End to end: the store, the client and the library against real engine programs, which
        // `Scripts/build-engine-lib.sh` and `zig build e2e-engine` build into `app/.zig-out`.
        .testTarget(name: "SkerneE2ETests", dependencies: ["SkerneAppCore", "SkerneClient", "SkerneTestSupport"]),
    ],
    swiftLanguageModes: [.v6]
)
