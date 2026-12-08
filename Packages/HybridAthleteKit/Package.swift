// swift-tools-version: 6.1
import PackageDescription

// Shared native code for the iPhone and Apple Watch apps. One package with logical targets:
// TrainingStore (durable storage), TrainingSession (screen state and decisions) and TrainingSync
// (delivery between the paired devices, independent of WatchConnectivity so it can be tested on
// a host). TrainingCoach (F5-03) is no product, so no app can link it. The F0 reference at the
// repository root stays separate and keeps its own direct-SQLite adapter as a contract baseline.
let package = Package(
    name: "HybridAthleteKit",
    platforms: [.iOS(.v18), .watchOS(.v11), .macOS(.v14)],
    products: [
        .library(name: "TrainingStore", targets: ["TrainingStore"]),
        .library(name: "TrainingSync", targets: ["TrainingSync"]),
        .library(name: "TrainingSession", targets: ["TrainingSession"]),
    ],
    dependencies: [
        // Qualified 1 Dec 2026: MIT, iOS 13+ / watchOS 7+, Swift 6.1+, tag v7.12.1 at commit
        // ba709ef3c4976c5bde0eea7e997d6a7e31ac1c8d. Exact pin; change it only with a decision record.
        .package(url: "https://github.com/groue/GRDB.swift.git", exact: "7.12.1"),
    ],
    targets: [
        .target(
            name: "TrainingStore",
            dependencies: [.product(name: "GRDB", package: "GRDB.swift")]),
        .target(
            name: "TrainingSync",
            dependencies: ["TrainingStore"]),
        // F2 brief A: what the watch and phone screens show and do, as plain Swift. No SwiftUI,
        // WatchKit, WatchConnectivity or UserNotifications here; the apps render and forward.
        .target(
            name: "TrainingSession",
            dependencies: ["TrainingStore"]),
        // F5-03: the coach's tools, gate and checks, without any provider or network. Not a product: neither app may
        // link it before F5-04.
        .target(
            name: "TrainingCoach",
            dependencies: ["TrainingSession", "TrainingStore"]),
        .testTarget(
            name: "TrainingStoreTests",
            dependencies: ["TrainingStore", "TrainingSync", .product(name: "GRDB", package: "GRDB.swift")]),
        .testTarget(
            name: "TrainingSyncTests",
            dependencies: ["TrainingSync", "TrainingStore"]),
        .testTarget(
            name: "TrainingSessionTests",
            dependencies: [
                "TrainingSession", "TrainingSync", "TrainingStore", .product(name: "GRDB", package: "GRDB.swift"),
            ]),
        .testTarget(
            name: "TrainingCoachTests",
            dependencies: [
                "TrainingCoach", "TrainingSession", "TrainingStore", .product(name: "GRDB", package: "GRDB.swift"),
            ]),
    ]
)
