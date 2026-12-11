import Foundation
import XCTest
@testable import TrainingSession
@testable import TrainingStore

/// UI2-5 (D-V2-01): the `Typical effort` screen as a value, the Settings lines, and a change of the stored efforts
/// reaching every planned-load figure through the store (UIS-T2). Expected values are worked out by hand. Synthetic
/// sessions only.
final class PhoneTypicalEffortTests: XCTestCase {
    private let utc = PhoneClock(timeZone: TimeZone(identifier: "UTC")!)
    /// Monday 30 November 2026, 00:00:00 UTC, and its calendar day.
    private let mondayMs: Int64 = 1_795_996_800_000
    private let monday = TrainingDay(number: 20_787)
    private let hour: Int64 = 3_600_000
    private let day: Int64 = 86_400_000

    /// Every one changed from its default.
    private let own = TypicalEffort(gym: 8, easyRun: 2, longRun: 5, bjjClass: 5, bjjSparring: 9)

    // MARK: The screen

    func testTheScreenListsTheFiveEffortsGymThenRunningThenBJJ() {
        let screen = PhoneTypicalEffort.make(.defaults)
        XCTAssertEqual(screen.rows.map(\.name), ["Gym", "Easy run", "Long run", "BJJ class", "BJJ sparring"])
        XCTAssertEqual(screen.rows.map(\.effort), [Int64(6), 3, 4, 4, 7])
        XCTAssertEqual(screen.rows.map(\.defaultValue), [String?](repeating: nil, count: 5))
        XCTAssertFalse(screen.canReset)
        XCTAssertEqual(screen.summary, "Defaults")
        XCTAssertEqual(TypicalEffortText.title, "Typical effort")
        XCTAssertEqual(TypicalEffortText.reset, "Reset to defaults")
    }

    func testAChangedEffortShowsItsDefaultAndCanBeReset() {
        var one = TypicalEffort.defaults
        one.longRun = 5
        let screen = PhoneTypicalEffort.make(one)
        XCTAssertEqual(screen.rows.map(\.effort), [Int64(6), 3, 5, 4, 7])
        XCTAssertEqual(screen.rows.map(\.defaultValue), [nil, nil, "Default 4", nil, nil])
        XCTAssertTrue(screen.canReset)
        XCTAssertEqual(screen.summary, "Your own")

        let all = PhoneTypicalEffort.make(own)
        XCTAssertEqual(all.rows.map(\.effort), [Int64(8), 2, 5, 5, 9])
        XCTAssertEqual(all.rows.map(\.defaultValue), ["Default 6", "Default 3", "Default 4", "Default 4", "Default 7"])
    }

    /// Every tap goes to the store, which writes that session's effort only (UI2-5 fix round 2: nothing is decided on
    /// the screen).
    func testATapStoresTheNewValueOfThatSessionOnly() throws {
        let folder = try StoreFolder()
        let phone = try folder.open("phone", .phone)
        try phone.setTypicalEffort(.bjjSparring, 9)
        XCTAssertEqual(try phone.typicalEffort(), TypicalEffort(gym: 6, easyRun: 3, longRun: 4, bjjClass: 4, bjjSparring: 9))
        try phone.setTypicalEffort(.gym, 1)
        try phone.setTypicalEffort(.easyRun, 10)
        try phone.setTypicalEffort(.longRun, 2)
        try phone.setTypicalEffort(.bjjClass, 5)
        XCTAssertEqual(try phone.typicalEffort(), TypicalEffort(gym: 1, easyRun: 10, longRun: 2, bjjClass: 5, bjjSparring: 9))
        try phone.setTypicalEffort(.gym, 1)
        XCTAssertEqual(try phone.typicalEffort().gym, Int64(1), "a tap on the chosen value keeps it")
        XCTAssertThrowsError(try phone.setTypicalEffort(.gym, 0))
        XCTAssertThrowsError(try phone.setTypicalEffort(.gym, 11))
        XCTAssertEqual(try phone.typicalEffort().gym, Int64(1))
    }

    /// UI2-5 fix round 1 (finding 3): two taps on one drawing of the screen, before it is drawn again. Each stores only
    /// its own kind, merged in the store, so neither takes the other back.
    func testTwoTapsOnTheSameScreenBothStay() throws {
        let folder = try StoreFolder()
        let phone = try folder.open("phone", .phone)
        let screen = PhoneTypicalEffort.make(try phone.typicalEffort())
        XCTAssertEqual(screen.rows.map(\.effort), [Int64(6), 3, 4, 4, 7])
        try phone.setTypicalEffort(.gym, 8)
        try phone.setTypicalEffort(.easyRun, 2)
        XCTAssertEqual(try phone.typicalEffort(), TypicalEffort(gym: 8, easyRun: 2, longRun: 4, bjjClass: 4, bjjSparring: 7))
        XCTAssertEqual(PhoneTypicalEffort.make(try phone.typicalEffort()).summary, "Your own")
    }

    /// UI2-5 fix round 2 (new 4): from a screen that shows Gym 6, a tap on 8 and then on 6 before it is drawn again.
    /// The second one is not the stored value any more, so it is written: Gym is 6 again.
    func testATapBackToWhatTheScreenShowsIsStored() throws {
        let folder = try StoreFolder()
        let phone = try folder.open("phone", .phone)
        let screen = PhoneTypicalEffort.make(try phone.typicalEffort())
        XCTAssertEqual(screen.rows.first?.effort, Int64(6))
        try phone.setTypicalEffort(.gym, 8)
        try phone.setTypicalEffort(.gym, 6)
        XCTAssertEqual(try phone.typicalEffort().gym, Int64(6))
        XCTAssertEqual(PhoneTypicalEffort.make(try phone.typicalEffort()).summary, "Defaults")
    }

    func testEachKindReadsAndWritesItsOwnEffort() {
        var efforts = TypicalEffort.defaults
        for (offset, kind) in PhoneTypicalEffort.kinds.enumerated() {
            efforts[kind] = Int64(offset + 1)
        }
        XCTAssertEqual(efforts, TypicalEffort(gym: 1, easyRun: 2, longRun: 3, bjjClass: 4, bjjSparring: 5))
        XCTAssertEqual(PhoneTypicalEffort.kinds.map { kind -> Int64 in efforts[kind] }, [Int64(1), 2, 3, 4, 5])
    }

    // MARK: Settings

    func testTheRunsRowSaysHowManyRunsAreToCheck() {
        XCTAssertNil(PhoneSettingsText.toCheck(nil))
        XCTAssertEqual(PhoneSettingsText.toCheck("1"), "1 to check")
        XCTAssertEqual(PhoneSettingsText.toCheck("12"), "12 to check")
    }

    // MARK: UIS-T2, a changed effort reaches every planned-load figure

    /// BJJ on Tuesday (60 min class, 30 min sparring), an easy run of 30 min on Thursday and a long run of 60 min on
    /// Saturday, for four weeks from Monday 30 November. No gym, so no workout's minutes are needed.
    private func approveBlock(_ phone: AppDatabase) throws {
        let week: [Int: [BlockSession]] = [
            1: [BlockSession(.bjj(classMinutes: 60, sparringMinutes: 30))],
            3: [BlockSession(.run(isLong: false, minutes: 30))],
            5: [BlockSession(.run(isLong: true, minutes: 60))],
        ]
        let days = (0..<28).map { offset -> [BlockSession] in week[offset % 7] ?? [] }
        let plan = BlockPlan(
            name: "Block (synthetic)", startDay: monday, weekCount: 4, gymLimits: [Int64](repeating: 60, count: 7),
            efforts: Array(BlockRules.efforts.prefix(4)), days: days)
        let draft = BlockDraft(blockID: UUID(), versionID: UUID(), basedOn: 0, effectiveDay: monday, plan: plan)
        XCTAssertTrue(try phone.approveBlock(draft, timeZone: utc.calendar.timeZone, nowMs: mondayMs + 12 * hour))
    }

    /// Today's ring and card, and the week's planned load as Plan and Progress take it, from one read of the store.
    private func figures(_ phone: AppDatabase, at nowMs: Int64) throws -> (ring: PhoneWeekRing, today: [String], week: Int64) {
        let read = try phone.trainingBlocks(timeZone: utc.calendar.timeZone, nowMs: nowMs)
        let library = try phone.planLibrary()
        let today = PhoneTodayWeek.make(
            read, block: PhoneBlock.make(read, library: library, nowMs: nowMs, clock: utc), library: library,
            sessions: [], nowMs: nowMs, clock: utc)
        let week = try XCTUnwrap(PlannedLoad.plannedLoad(
            week: TrainingDay(nowMs, timeZone: utc.calendar.timeZone), block: read.block, moves: read.moves,
            efforts: read.efforts, gymMinutes: try XCTUnwrap(PlannedLoad.gymMinutes(library))))
        return (ring: try XCTUnwrap(today.ring), today: today.todayLoads.map(\.text), week: week.total)
    }

    func testAChangedEffortChangesThePlannedLoadOnTheNextRead() throws {
        let folder = try StoreFolder()
        let phone = try folder.open("phone", .phone)
        try approveBlock(phone)
        let tuesday = mondayMs + day + 12 * hour

        // The defaults: BJJ 60 × 4 + 30 × 7, running 30 × 3 + 60 × 4.
        let bjj: Int64 = 60 * 4 + 30 * 7
        let running: Int64 = 30 * 3 + 60 * 4
        let before = try figures(phone, at: tuesday)
        XCTAssertEqual(bjj, 450)
        XCTAssertEqual(before.week, bjj + running)
        XCTAssertEqual(before.ring.planned, "of 780")
        XCTAssertEqual(before.ring.planByToday, "450", "Tuesday's BJJ counts by today")
        XCTAssertEqual(before.today, ["about +450"])
        XCTAssertEqual(before.ring.footer, RingText.typicalEfforts)

        // The owner's own: BJJ 60 × 5 + 30 × 9, running 30 × 2 + 60 × 5.
        try phone.setTypicalEffort(own, nowMs: tuesday)
        let ownBJJ: Int64 = 60 * 5 + 30 * 9
        let ownRunning: Int64 = 30 * 2 + 60 * 5
        let after = try figures(phone, at: tuesday)
        XCTAssertEqual(ownBJJ, 570)
        XCTAssertEqual(ownRunning, 360)
        XCTAssertEqual(after.week, ownBJJ + ownRunning)
        XCTAssertEqual(after.ring.planned, "of 930")
        XCTAssertEqual(after.ring.planByToday, "570")
        XCTAssertEqual(after.today, ["about +570"])
        XCTAssertEqual(after.ring.footer, RingText.typicalEfforts, "the footer still says the plan uses typical efforts")

        // The lighter week, week 4, takes each one lower: BJJ 60 × 4 + 30 × 8, running 30 × 1 + 60 × 4.
        let lighter = try figures(phone, at: tuesday + 21 * day)
        let lighterBJJ: Int64 = 60 * 4 + 30 * 8
        let lighterRunning: Int64 = 30 * 1 + 60 * 4
        XCTAssertEqual(lighter.week, lighterBJJ + lighterRunning)

        // Back to the defaults.
        try phone.resetTypicalEffort()
        XCTAssertEqual(try figures(phone, at: tuesday).week, bjj + running)
    }
}

/// UI2-5 fix round 1 (finding 4): `Last backup` in Settings.
final class PhoneLastBackupTests: XCTestCase {
    private let clock = PhoneClock(timeZone: TimeZone(secondsFromGMT: 0)!)
    /// Monday 7 December 2026, 12:02 UTC.
    private let noon: Int64 = 1_796_644_920_000
    private let day: Int64 = 86_400_000

    /// Settings of their own, removed after the test.
    private func suite() throws -> UserDefaults {
        let name = "PhoneLastBackupTests.\(UUID().uuidString)"
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: name) }
        return try XCTUnwrap(UserDefaults(suiteName: name))
    }

    func testTheLineSaysWhenOrThatThereIsNone() {
        XCTAssertEqual(PhoneLastBackup.line(nil, nowMs: noon, clock: clock), "No backup yet")
        XCTAssertEqual(PhoneLastBackup.line(noon, nowMs: noon, clock: clock), "Last backup Mon 7 Dec, 12:02")
        XCTAssertEqual(
            PhoneLastBackup.line(noon, nowMs: noon + 40 * day, clock: clock), "Last backup Mon 7 Dec 2026, 12:02",
            "with the year when it is another one")
    }

    func testOnlyASavedFileMovesTheDate() throws {
        let defaults = try suite()
        XCTAssertNil(PhoneLastBackup.read(defaults))
        PhoneLastBackup.exportEnded(isSaved: false, nowMs: noon, in: defaults)
        XCTAssertNil(PhoneLastBackup.read(defaults), "a cancel or a failure before the first")
        PhoneLastBackup.exportEnded(isSaved: true, nowMs: noon, in: defaults)
        XCTAssertEqual(PhoneLastBackup.read(defaults), noon)
        PhoneLastBackup.exportEnded(isSaved: false, nowMs: noon + day, in: defaults)
        XCTAssertEqual(PhoneLastBackup.read(defaults), noon, "the earlier date stays")
        PhoneLastBackup.exportEnded(isSaved: true, nowMs: noon + day, in: defaults)
        XCTAssertEqual(PhoneLastBackup.read(defaults), noon + day)
    }
}
