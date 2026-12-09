// swift-tools-version: 6.1
import PackageDescription

// Shared native code for the iPhone and Apple Watch apps. One package with logical targets:
// TrainingStore (durable storage), TrainingSession (screen state and decisions) and TrainingSync
// (delivery between the paired devices, independent of WatchConnectivity so it can be tested on
// a host), TrainingCoach (F5-03, F5-04a) and CoachClaude (F5-04b), which only the iPhone app links. The F0 reference
// at the repository root stays separate and keeps its own direct-SQLite adapter as a contract baseline.
let package = Package(
    name: "HybridAthleteKit",
    platforms: [.iOS(.v18), .watchOS(.v11), .macOS(.v14)],
    products: [
        .library(name: "TrainingStore", targets: ["TrainingStore"]),
        .library(name: "TrainingSync", targets: ["TrainingSync"]),
        .library(name: "TrainingSession", targets: ["TrainingSession"]),
        .library(name: "TrainingCoach", targets: ["TrainingCoach"]),
        .library(name: "CoachClaude", targets: ["CoachClaude"]),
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
        // F5-03: the coach's tools, gate and checks. F5-04a: consent, limit and screen state. No provider and no network.
        // Only the iPhone app links it, never the watch app, and no other target may depend on it.
        .target(
            name: "TrainingCoach",
            dependencies: ["TrainingSession", "TrainingStore"]),
        // F5-04b: the coach's provider, Claude, over HTTPS. The only networking in the package. Only the iPhone app
        // links it, and no other target may depend on it.
        .target(
            name: "CoachClaude",
            dependencies: ["TrainingCoach"]),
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
        .testTarget(
            name: "CoachClaudeTests",
            dependencies: ["CoachClaude", "TrainingCoach", "TrainingStore"]),
    ]
)
