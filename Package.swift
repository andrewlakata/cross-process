// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "cross-process",
    platforms: [.macOS("27.0")],
    products: [
        .library(name: "RawDecode", targets: ["RawDecode"]),
        .library(name: "Sidecar", targets: ["Sidecar"]),
        .library(name: "ColorPipeline", targets: ["ColorPipeline"]),
        .library(name: "Lenses", targets: ["Lenses"]),
        .library(name: "Import", targets: ["Import"]),
        .executable(name: "render", targets: ["render"]),
        .executable(name: "CrossProcess", targets: ["CrossProcess"]),
    ],
    dependencies: [
        // Updates: checks appcast.xml on main and installs signed releases.
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.11.2"),
    ],
    targets: [
        // LibRaw, built from the submodule. LGPL 2.1 / CDDL.
        .target(
            name: "LibRaw",
            path: "ThirdParty/LibRaw",
            exclude: [
                "src/Makefile",
                "src/postprocessing/postprocessing_ph.cpp",
                "src/preprocessing/preprocessing_ph.cpp",
                "src/write/write_ph.cpp",
            ],
            sources: ["src"],
            publicHeadersPath: "libraw",
            cxxSettings: [
                .headerSearchPath("."),
                .define("USE_ZLIB"),
                .unsafeFlags(["-w", "-O3"]),
            ],
            linkerSettings: [.linkedLibrary("z")]
        ),
        // A small C API over LibRaw, so Swift never sees LibRaw's C++ headers.
        .target(
            name: "CLibRaw",
            dependencies: ["LibRaw"],
            path: "Sources/CLibRaw"
        ),
        .target(
            name: "RawDecode",
            dependencies: ["CLibRaw"]
        ),
        .target(
            name: "ColorPipeline",
            dependencies: ["RawDecode", "Lenses"]
        ),
        // Lens corrections: from the raw itself (Nikon) and from Lensfun's
        // database (Data/, CC BY-SA 3.0), which build_app.sh copies into the app.
        .target(name: "Lenses", exclude: ["Data"]),
        .target(name: "Sidecar"),
        // Copying from cards into the dated library folders.
        .target(name: "Import"),
        .executableTarget(
            name: "render",
            dependencies: ["RawDecode", "ColorPipeline", "Lenses"]
        ),
        // The app. build_app.sh puts Sparkle.framework in its Contents/Frameworks.
        .executableTarget(
            name: "CrossProcess",
            dependencies: ["RawDecode", "ColorPipeline", "Import", "Sidecar", "Lenses",
                           .product(name: "Sparkle", package: "Sparkle")],
            linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])]
        ),
        .testTarget(name: "ImportTests", dependencies: ["Import"]),
        .testTarget(name: "RawDecodeTests", dependencies: ["RawDecode"]),
        .testTarget(name: "SidecarTests", dependencies: ["Sidecar"]),
        .testTarget(name: "LensesTests", dependencies: ["Lenses"]),
        .testTarget(name: "ColorPipelineTests", dependencies: ["ColorPipeline", "RawDecode", "Lenses"]),
    ],
    cxxLanguageStandard: .cxx17
)
