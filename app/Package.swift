// swift-tools-version: 6.0
import Foundation
import PackageDescription

// The engine's client library is built by Zig into `app/.zig-out` (run
// `Scripts/build-engine-lib.sh`), apart from `engine/zig-out`, which the engine's own check
// builds for this Mac's version of macOS. Its path is found from this manifest's own place, so
// any checkout of the repository builds without a path of one machine. The archive is passed by
// its path, so the linker takes it and no other library of the same name.
let appDirectory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let engineArchive = appDirectory.appendingPathComponent(".zig-out/lib/libravine_client.a").path

let package = Package(
    name: "Ravine",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "RavineClient", targets: ["RavineClient"]),
        .library(name: "RavineAppCore", targets: ["RavineAppCore"]),
        .library(name: "RavineAppUI", targets: ["RavineAppUI"]),
        .executable(name: "RavineApp", targets: ["RavineApp"]),
    ],
    targets: [
        // The C interface of the engine's client as a module: the header installed in
        // `app/.zig-out/include` with the archive, so the two are always of one build.
        .target(name: "CRavineClient"),
        .target(
            name: "RavineClient",
            dependencies: ["CRavineClient"],
            linkerSettings: [.unsafeFlags([engineArchive])]
        ),
        // The store and the view models: everything the views read, and no view.
        .target(name: "RavineAppCore", dependencies: ["RavineClient"]),
        // The views, the scenes and the app's delegate: everything the app shows, apart from the
        // program, so tests can import them.
        .target(
            name: "RavineAppUI",
            dependencies: ["RavineClient", "RavineAppCore"],
            // IBM Plex, under the SIL Open Font License that sits beside it.
            resources: [.copy("Resources")]
        ),
        // The program alone: its `@main` type shows the scenes of `RavineAppUI`.
        .executableTarget(name: "RavineApp", dependencies: ["RavineClient", "RavineAppCore", "RavineAppUI"]),
        // Legacy handle-based FFI client and transport wrappers: test-only (0 bytes shipped in `Ravine.app`).
        .target(
            name: "RavineLegacyFFI",
            dependencies: ["CRavineClient", "RavineClient"],
            path: "Tests/RavineLegacyFFI"
        ),
        // What test targets share: the gate that runs one suite at a time on `libravine_client`, and the
        // engine programs a test runs.
        .target(name: "RavineTestSupport", path: "Tests/RavineTestSupport"),
        .testTarget(
            name: "RavineClientTests",
            dependencies: ["RavineClient", "RavineLegacyFFI", "CRavineClient", "RavineTestSupport"],
            resources: [.copy("Fixtures")]
        ),
        .testTarget(
            name: "RavineAppTests",
            dependencies: ["RavineAppCore", "RavineClient", "RavineAppUI", "RavineTestSupport"],
            resources: [.copy("Fixtures")]
        ),
        // End to end: the presenter bridge, window state and engine library against real engine programs,
        // which `Scripts/build-engine-lib.sh` and `zig build e2e-engine` build into `app/.zig-out`.
        .testTarget(
            name: "RavineE2ETests",
            dependencies: ["RavineAppCore", "RavineClient", "RavineLegacyFFI", "RavineTestSupport"]
        ),
    ],
    swiftLanguageModes: [.v6]
)
