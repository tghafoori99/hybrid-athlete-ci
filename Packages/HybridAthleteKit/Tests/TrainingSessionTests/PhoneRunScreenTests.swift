import Foundation
import XCTest
@testable import TrainingSession
@testable import TrainingStore

/// UI2-3: the run screen of design v2 (S06): the hero, the four tiles, In totals and the Later tile (UIH-T3), over the
/// run as built. Synthetic runs only.
final class PhoneRunScreenTests: XCTestCase {
    private let utc = PhoneClock(timeZone: TimeZone(identifier: "UTC")!)
    private let minute: Int64 = 60_000
    private let day: Int64 = 86_400_000
    /// Wednesday 2 December 2026, 12:02:00 UTC.
    private let noon: Int64 = 1_796_212_920_000
    /// Monday 30 November 2026, 07:02:00 UTC.
    private let mondayRun: Int64 = 1_796_022_120_000

    private func sample(
        from app: String? = nil, at startedAtMs: Int64, seconds: Double? = 1_661, distance: Double? = 5_012.4,
        heartRate: Double? = 151.6, energy: Double? = 402.2, indoor: Bool? = nil
    ) -> HealthRunSample {
        HealthRunSample(
            healthUUID: UUID(), activity: .running, sourceName: app ?? "Apple Watch",
            sourceBundle: app.map { name -> String in "com.example.\(name)" } ?? "com.apple.health.SYNTHETIC", device: nil,
            startedAtMs: startedAtMs, endedAtMs: startedAtMs + 29 * minute, durationSeconds: seconds,
            distanceMeters: distance, averageHeartRate: heartRate, activeEnergyKilocalories: energy, isIndoor: indoor)
    }

    private func phoneRuns(_ phone: AppDatabase, _ samples: [HealthRunSample]) throws -> PhoneRuns {
        try phone.recordHealthRunsConnected(nowMs: noon)
        try phone.commitHealthRuns(HealthRunPage(added: samples, deleted: [], anchor: Data([1])), nowMs: noon)
        try phone.recordHealthRunImport(nowMs: noon)
        return PhoneRuns(try phone.healthRunsRead())
    }

    func testTheHeroHoldsTheDistanceAndTheTilesTheRest() throws {
        let folder = try StoreFolder()
        let phone = try folder.open("phone", .phone)
        let full = sample(at: mondayRun)
        let bare = sample(at: mondayRun - day, seconds: 3_723, distance: nil, heartRate: nil, energy: nil, indoor: true)
        let runs = try phoneRuns(phone, [full, bare])
        let screen = try XCTUnwrap(PhoneRunScreen.make(full.healthUUID, runs: runs, clock: utc))
        XCTAssertEqual(screen.kind, "Run")
        XCTAssertEqual(screen.distance, "5.01")
        XCTAssertEqual(screen.unit, "km")
        XCTAssertEqual(screen.times, "Mon 30 Nov · 07:02 – 07:31")
        XCTAssertEqual(screen.heroAccessibilityText, "Run, 5.01 km, Mon 30 Nov · 07:02 – 07:31")
        XCTAssertEqual(screen.tiles.map(\.label), ["Time", "Avg pace", "Avg heart rate", "Energy"])
        XCTAssertEqual(screen.tiles.map(\.value), ["27:41", "5:31 /km", "152 bpm", "402 kcal"])
        XCTAssertEqual(screen.totals, "Counted")
        XCTAssertEqual(screen.detail, PhoneRunDetail.make(full.healthUUID, runs: runs, clock: utc))

        let indoor = try XCTUnwrap(PhoneRunScreen.make(bare.healthUUID, runs: runs, clock: utc))
        XCTAssertEqual(indoor.kind, "Indoor run")
        XCTAssertEqual(indoor.distance, "–")
        XCTAssertNil(indoor.unit)
        XCTAssertEqual(indoor.heroAccessibilityText, "Indoor run, distance not received, Sun 29 Nov · 07:02 – 07:31")
        XCTAssertEqual(indoor.tiles.map(\.value), ["1:02:03", "–", "–", "–"])
        XCTAssertNil(PhoneRunScreen.make(UUID(), runs: runs, clock: utc))
        XCTAssertEqual(RunText.kilometres(10_000), "10.00")
        XCTAssertEqual(RunText.kilometres(5_096), "5.10")
        XCTAssertEqual(RunText.distance(5_096), "5.10 km")
    }

    func testInTotalsSaysWhetherTheRunCounts() throws {
        let folder = try StoreFolder()
        let phone = try folder.open("phone", .phone)
        let watch = sample(at: mondayRun)
        let copy = sample(from: "Runner", at: mondayRun + minute)
        var runs = try phoneRuns(phone, [watch, copy])
        try phone.settleRunPair(RunPair(watch.healthUUID, copy.healthUUID), as: .same, nowMs: noon)
        runs = PhoneRuns(try phone.healthRunsRead())
        let totals = try [watch, copy].map { run -> String in
            try XCTUnwrap(PhoneRunScreen.make(run.healthUUID, runs: runs, clock: utc)).totals
        }
        XCTAssertEqual(totals.sorted(), ["Counted", "Not counted"])
        for run in [watch, copy] {
            let screen = try XCTUnwrap(PhoneRunScreen.make(run.healthUUID, runs: runs, clock: utc))
            XCTAssertEqual(screen.totals == "Counted", screen.detail.isCounted)
        }
    }

    /// UIH-T3: the Later tile never shows a number: its title has no digit, and its only line names the item.
    func testTheLaterTileNeverShowsANumber() throws {
        let folder = try StoreFolder()
        let phone = try folder.open("phone", .phone)
        let full = sample(at: mondayRun)
        let bare = sample(at: mondayRun - day, seconds: 3_723, distance: nil, heartRate: nil, energy: nil)
        let runs = try phoneRuns(phone, [full, bare])
        for run in [full, bare] {
            let later = try XCTUnwrap(PhoneRunScreen.make(run.healthUUID, runs: runs, clock: utc)).later
            XCTAssertEqual(later, PhoneLater.runSplits)
        }
        let later = PhoneLater.runSplits
        XCTAssertEqual(later.title, "Splits and heart-rate zones")
        XCTAssertEqual(later.item, "F6-01")
        XCTAssertEqual(later.line, "Later (F6-01)")
        XCTAssertNil(later.title.rangeOfCharacter(from: .decimalDigits), "no figure in the title")
        // The only digits on the tile are the item's ID.
        XCTAssertNil(later.line.replacingOccurrences(of: later.item, with: "").rangeOfCharacter(from: .decimalDigits))
        // Fix round 1: the app's LaterTile shows `PhoneLater(title:item:).line`, this same text.
        XCTAssertEqual(PhoneLater(title: later.title, item: later.item), later)
        XCTAssertEqual(PhoneLater(title: later.title, item: later.item).line, "Later (F6-01)")
    }
}
