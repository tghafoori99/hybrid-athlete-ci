// swift-tools-version: 6.0
import PackageDescription
let package = Package(
    name: "HybridAthleteFoundation",
    products: [.library(name: "TrainingCore", targets: ["TrainingCore"]), .executable(name: "foundation-demo", targets: ["FoundationDemo"])],
    targets: [
        .systemLibrary(name: "CSQLite", pkgConfig: "sqlite3", providers: [.apt(["libsqlite3-dev"]), .brew(["sqlite3"])]),
        .target(name: "TrainingCore", dependencies: ["CSQLite"]),
        .executableTarget(name: "FoundationDemo", dependencies: ["TrainingCore"]),
        .testTarget(name: "TrainingCoreTests", dependencies: ["TrainingCore"])
    ]
)
