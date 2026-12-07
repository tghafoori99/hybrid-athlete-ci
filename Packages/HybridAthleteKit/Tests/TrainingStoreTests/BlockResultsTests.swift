import Foundation
import XCTest
@testable import TrainingStore

/// F5-01 host tests for what of a block was done: worked out on read, from one record per session.
final class BlockResultsTests: XCTestCase {
    private let monday = BlockSample.monday

    private func record(_ sport: Sport, day: Int, workout: UUID? = nil, hour: Int64 = 0) -> BlockRecord {
        BlockRecord(
            id: UUID(), sport: sport, startedAtMs: BlockSample.noon(day) + hour * 3_600_000, libraryWorkoutID: workout)
    }

    /// Version 1 of `plan`, approved at noon on the first day.
    private func block(_ plan: BlockPlan) -> TrainingBlock {
        TrainingBlock(
            id: UUID(), startDay: plan.startDay, weekCount: plan.weekCount,
            versions: [version(plan, 1, from: 0, atMs: BlockSample.noon(0))], end: nil)
    }

    private func version(_ plan: BlockPlan, _ number: Int64, from day: Int, atMs: Int64) -> BlockVersion {
        BlockVersion(
            id: UUID(), number: number, effectiveDay: plan.startDay.adding(day), name: plan.name, goal: plan.goal,
            gymLimits: plan.gymLimits, efforts: Array(plan.efforts.dropFirst(day / 7)), days: Array(plan.days.dropFirst(day)),
            approvedAtMs: atMs)
    }

    private func results(_ block: TrainingBlock, _ records: [BlockRecord], today: Int, zone: TimeZone = BlockSample.utc)
        -> [BlockDayResult]
    {
        BlockResults.days(block, records: records, today: monday.adding(today), timeZone: zone)
    }

    private func states(_ day: BlockDayResult) -> [BlockSessionState] { day.sessions.map(\.state) }

    // MARK: States

    func testTodayIsNotMissedYetAndOptionalIsNeverMissed() {
        let block = self.block(BlockSample.plan([1: [BlockSample.bjj(), BlockSample.easy(isCore: false)]]))
        XCTAssertEqual(states(results(block, [], today: 0)[1]), [.toDo, .toDo])
        XCTAssertEqual(states(results(block, [], today: 1)[1]), [.toDo, .toDo])
        let after = results(block, [], today: 2)
        XCTAssertEqual(states(after[1]), [.missed, .leftOut])
        XCTAssertEqual(after.map(\.sessions.count).reduce(0, +), 8, "a missed session is added to no later day")
        XCTAssertEqual(states(after[8]), [.toDo, .toDo])
    }

    func testEachSportIsFulfilledByItsOwnRecords() {
        let gym = UUID()
        let other = UUID()
        let block = self.block(BlockSample.plan([0: [BlockSample.gym(gym)], 1: [BlockSample.bjj()], 3: [BlockSample.easy()]]))
        let wrong = [record(.gym, day: 0, workout: other), record(.gym, day: 1), record(.bjj, day: 8)]
        let none = results(block, wrong, today: 6)
        XCTAssertEqual([0, 1, 3].flatMap { day -> [BlockSessionState] in states(none[day]) }, [.missed, .missed, .missed])
        XCTAssertEqual(none[0].extras, [wrong[0]])
        XCTAssertEqual(none[1].extras, [wrong[1]])
        let right = [record(.gym, day: 2, workout: gym), record(.running, day: 3), record(.bjj, day: 1)]
        let done = results(block, right, today: 6)
        XCTAssertEqual([0, 1, 3].flatMap { day -> [BlockSessionState] in states(done[day]) }, [.done, .done, .done])
        XCTAssertEqual(done[0].sessions[0].record, right[0])
        XCTAssertEqual(done[0].sessions[0].recordDay, monday.adding(2))
        XCTAssertEqual(done.flatMap(\.extras), [])
    }

    // MARK: B7. One record, one session

    func testOneRecordFulfilsOneSessionNearestDayFirst() {
        let block = self.block(BlockSample.plan([0: [BlockSample.easy()], 2: [BlockSample.easy()], 5: [BlockSample.long()]]))
        let wednesday = record(.running, day: 2)
        let one = results(block, [wednesday], today: 6)
        XCTAssertEqual([0, 2, 5].map { day -> [BlockSessionState] in states(one[day]) }, [[.missed], [.done], [.missed]])
        let friday = record(.running, day: 4)
        let two = results(block, [friday, wednesday], today: 6)
        XCTAssertEqual([0, 2, 5].map { day -> [BlockSessionState] in states(two[day]) }, [[.missed], [.done], [.done]])
        let more = [friday, wednesday, record(.running, day: 1), record(.running, day: 6)]
        let all = results(block, more, today: 6)
        XCTAssertEqual([0, 2, 5].map { day -> [BlockSessionState] in states(all[day]) }, [[.done], [.done], [.done]])
        let used = all.flatMap(\.sessions).compactMap(\.record)
        XCTAssertEqual(Set(used).count, 3)
        XCTAssertEqual(used.count + all.flatMap(\.extras).count, 4, "each record once")
    }

    func testCoreComesBeforeOptionalAtTheSameDistance() {
        let block = self.block(BlockSample.plan([1: [BlockSample.bjj(isCore: false)], 3: [BlockSample.bjj()]]))
        let days = results(block, [record(.bjj, day: 2)], today: 6)
        XCTAssertEqual(states(days[1]), [.leftOut])
        XCTAssertEqual(states(days[3]), [.done])
        let near = results(block, [record(.bjj, day: 1)], today: 6)
        XCTAssertEqual(states(near[1]), [.done], "the nearer day goes first")
    }

    func testTheOrderOfTheRecordsChangesNothing() {
        let block = self.block(BlockSample.plan([0: [BlockSample.easy()], 2: [BlockSample.easy()]]))
        let records = [0, 1, 1, 3, 6].map { day -> BlockRecord in record(.running, day: day) }
        let first = results(block, records, today: 9)
        var random = SplitMix64(state: 7)
        for _ in 0..<20 { XCTAssertEqual(results(block, records.shuffled(using: &random), today: 9), first) }
    }

    // MARK: B8. Weeks

    func testAWeekEndsOnSundayAtMidnightOnTheLocalClock() throws {
        let plan = BlockSample.plan([6: [BlockSample.bjj()]])
        let block = self.block(plan)
        let midnight = BlockSample.mondayMs + 7 * BlockSample.dayMs
        let before = BlockRecord(id: UUID(), sport: .bjj, startedAtMs: midnight - 1)
        let after = BlockRecord(id: UUID(), sport: .bjj, startedAtMs: midnight)
        XCTAssertEqual(states(results(block, [before], today: 7)[6]), [.done])
        XCTAssertEqual(states(results(block, [after], today: 7)[6]), [.missed])
        XCTAssertEqual(states(results(block, [after], today: 7)[13]), [.done])
        // In another time zone the same moment is still Sunday.
        let west = try XCTUnwrap(TimeZone(secondsFromGMT: -5 * 3_600))
        XCTAssertEqual(states(results(block, [after], today: 7, zone: west)[6]), [.done])
    }

    func testAWeekAcrossTheYearsEndAndAClockChangeIsOneWeek() throws {
        // Week 5 of the block starts on Monday 28 December 2026.
        let block = self.block(BlockSample.plan([0: [BlockSample.bjj()]], weeks: 6))
        XCTAssertEqual(states(results(block, [record(.bjj, day: 32)], today: 34)[28]), [.done], "1 January 2027")

        let london = try XCTUnwrap(TimeZone(identifier: "Europe/London"))
        // Monday 19 October 2026, 00:00 BST; the week has 169 hours.
        let start: Int64 = 1_792_364_400_000
        let first = TrainingDay(start, timeZone: london)
        let autumn = self.block(BlockSample.plan([0: [BlockSample.bjj()]], start: first))
        let last = BlockRecord(id: UUID(), sport: .bjj, startedAtMs: start + 169 * 3_600_000 - 1)
        let next = BlockRecord(id: UUID(), sport: .bjj, startedAtMs: start + 169 * 3_600_000)
        func days(_ record: BlockRecord) -> [BlockDayResult] {
            BlockResults.days(autumn, records: [record], today: first.adding(8), timeZone: london)
        }
        XCTAssertEqual(states(days(last)[0]), [.done])
        XCTAssertEqual(states(days(next)[0]), [.missed])
        XCTAssertEqual(states(days(next)[7]), [.done])
    }

    // MARK: B6. A change keeps the past

    func testAChangeNeverChangesTheResultOfEarlierDays() {
        let plan = BlockSample.plan([0: [BlockSample.bjj()], 2: [BlockSample.bjj()], 4: [BlockSample.bjj()]])
        let first = block(plan)
        // BJJ on Wednesday only; on Wednesday evening the block loses Wednesday's and Friday's session.
        let wednesday = record(.bjj, day: 2)
        let before = results(first, [wednesday], today: 2)
        XCTAssertEqual(states(before[0]), [.missed])
        XCTAssertEqual(states(before[2]), [.done])
        var changed = plan
        changed.days[2] = []
        changed.days[4] = []
        let second = TrainingBlock(
            id: first.id, startDay: first.startDay, weekCount: first.weekCount,
            versions: first.versions + [version(changed, 2, from: 2, atMs: BlockSample.noon(2) + 7_200_000)], end: nil)
        let after = results(second, [wednesday], today: 2)
        XCTAssertEqual(Array(after[0..<2]), Array(before[0..<2]), "Monday stays missed")
        XCTAssertEqual(after[2].sessions, [])
        XCTAssertEqual(after[2].extras, [wednesday])
        // A record that started after the change can still fulfil it, as without the change.
        XCTAssertEqual(states(results(second, [wednesday, record(.bjj, day: 4)], today: 4)[0]), [.done])
    }

    func testAnExtraOfAnEarlierDayStaysExtra() {
        let gym = UUID()
        let plan = BlockSample.plan([0: [BlockSample.gym(gym)]])
        let first = block(plan)
        let monday = record(.gym, day: 0, workout: gym, hour: -2)
        let tuesday = record(.running, day: 1)
        let before = results(first, [monday, tuesday], today: 2)
        XCTAssertEqual(states(before[0]), [.done], "earlier on the day of the first approval")
        XCTAssertEqual(before[1].extras, [tuesday])
        // On Wednesday, Thursday gets a run.
        var changed = plan
        changed.days[3] = [BlockSample.easy()]
        let second = TrainingBlock(
            id: first.id, startDay: first.startDay, weekCount: first.weekCount,
            versions: first.versions + [version(changed, 2, from: 3, atMs: BlockSample.noon(2))], end: nil)
        let after = results(second, [monday, tuesday], today: 2)
        XCTAssertEqual(Array(after[0..<3]), Array(before[0..<3]), "the whole days, extras included")
        XCTAssertEqual(states(after[3]), [.toDo])
        // Thursday's own run fulfils it, and a third version changes none of that.
        let thursday = record(.running, day: 3)
        let done = results(second, [monday, tuesday, thursday], today: 4)
        XCTAssertEqual(done[3].sessions.map(\.record), [thursday])
        changed.days[5] = [BlockSample.easy()]
        let third = TrainingBlock(
            id: first.id, startDay: first.startDay, weekCount: first.weekCount,
            versions: second.versions + [version(changed, 3, from: 4, atMs: BlockSample.noon(4))], end: nil)
        let last = results(third, [monday, tuesday, thursday], today: 4)
        XCTAssertEqual(Array(last[0..<4]), Array(done[0..<4]))
        XCTAssertEqual(states(last[5]), [.toDo])
    }

    func testADoneSessionKeepsItsRecordWhenANearerOneIsPlanned() {
        let plan = BlockSample.plan([1: [BlockSample.easy()]])
        let first = block(plan)
        // Tuesday's run was done on Thursday; then Thursday gets a run of its own.
        let thursday = record(.running, day: 3)
        var changed = plan
        changed.days[3] = [BlockSample.easy()]
        let second = TrainingBlock(
            id: first.id, startDay: first.startDay, weekCount: first.weekCount,
            versions: first.versions + [version(changed, 2, from: 3, atMs: BlockSample.noon(3) + 7_200_000)], end: nil)
        let days = results(second, [thursday], today: 3)
        XCTAssertEqual(Array(days[0..<3]), Array(results(first, [thursday], today: 3)[0..<3]))
        XCTAssertEqual(states(days[1]), [.done])
        XCTAssertEqual(states(days[3]), [.toDo])
    }

    func testAnEarlyEndKeepsTheDaysSoFar() {
        let first = block(BlockSample.plan([0: [BlockSample.bjj()], 2: [BlockSample.bjj()], 4: [BlockSample.bjj()]]))
        let done = record(.bjj, day: 2)
        let late = record(.bjj, day: 5)
        let ended = TrainingBlock(
            id: first.id, startDay: first.startDay, weekCount: first.weekCount, versions: first.versions,
            end: BlockEnd(lastDay: monday.adding(2), endedAtMs: BlockSample.noon(2) + 7_200_000))
        let days = results(ended, [done], today: 6)
        XCTAssertEqual(days[0...2].map { day -> [BlockSessionState] in states(day) }, [[.missed], [], [.done]])
        XCTAssertEqual(days.dropFirst(3).flatMap(\.sessions), [])
        XCTAssertEqual(results(ended, [done, late], today: 6), days, "what comes after the end is not the block's")
    }

    // MARK: B7. From the store

    func testTheStoreReadsFinishedWorkoutsCountedRunsAndBJJ() throws {
        let folder = try PlanFolder()
        let (phone, workout) = try folder.phoneWithPlan()
        let plan = BlockSample.plan([0: [BlockSample.gym(workout.id)], 1: [BlockSample.bjj()], 3: [BlockSample.easy()]])
        XCTAssertTrue(try phone.approve(BlockSample.draft(plan)))
        func week() throws -> [BlockSessionState] {
            let read = try phone.readBlocks(day: 6)
            let days = results(try XCTUnwrap(read.block), read.records, today: 6)
            return [0, 1, 3].flatMap { day -> [BlockSessionState] in states(days[day]) }
        }
        XCTAssertEqual(try week(), [.missed, .missed, .missed])

        // Gym: only once finished, and also from an older version of the same library workout.
        let watch = try folder.open("watch", .watch)
        try deliverPlan(phone, watch)
        let started = try startNext(watch, nowMs: BlockSample.noon(0))
        _ = try watch.confirmSet(
            token: UUID(), occurrenceID: started.exercises[0].slots[0].occurrenceID, values: lift(8),
            nowMs: BlockSample.noon(0) + 60_000)
        try syncOperations(watch, phone)
        XCTAssertEqual(try week(), [.missed, .missed, .missed], "in progress")
        var edited = workout
        edited.lines.removeLast()
        try phone.saveWorkout(edited, nowMs: BlockSample.noon(0))
        _ = try watch.finishWorkout(token: UUID(), workoutID: started.workoutID, nowMs: BlockSample.noon(0) + 3_000_000)
        try syncOperations(watch, phone)
        XCTAssertEqual(try week(), [.done, .missed, .missed])

        // BJJ: an edit and a delete count on the next read.
        let session = UUID()
        func entry(_ day: Int) -> BJJEntry {
            BJJEntry(startedAtMs: BlockSample.noon(day), style: .gi, classMinutes: 60, sparringMinutes: 0, effort: 5)
        }
        try phone.logBJJSession(session, entry(2), nowMs: BlockSample.noon(6))
        XCTAssertEqual(try week(), [.done, .done, .missed])
        try phone.editBJJSession(session, from: 1, to: entry(-1), nowMs: BlockSample.noon(6))
        XCTAssertEqual(try week(), [.done, .missed, .missed], "last week now")
        try phone.editBJJSession(session, from: 2, to: entry(1), nowMs: BlockSample.noon(6))
        XCTAssertEqual(try week(), [.done, .done, .missed])
        try phone.deleteBJJSession(session, from: 3, nowMs: BlockSample.noon(6))
        XCTAssertEqual(try week(), [.done, .missed, .missed])
    }

    func testAnUncountedDuplicateRunMatchesNothing() throws {
        let folder = try PlanFolder()
        let phone = try folder.open("phone", .phone)
        let plan = BlockSample.plan([3: [BlockSample.easy()], 5: [BlockSample.long()]])
        try phone.approve(BlockSample.draft(plan))
        let runs = ["com.example.one", "com.example.two"].map { source -> HealthRunSample in
            HealthRunSample(
                healthUUID: UUID(), activity: .running, sourceName: source, sourceBundle: source, device: nil,
                startedAtMs: BlockSample.noon(3), endedAtMs: BlockSample.noon(3) + 1_800_000, durationSeconds: 1_800,
                distanceMeters: 5_000, averageHeartRate: nil, activeEnergyKilocalories: nil, isIndoor: nil)
        }
        try phone.commitHealthRuns(HealthRunPage(added: runs, deleted: [], anchor: Data([1])), nowMs: BlockSample.noon(4))
        let pair = RunPair(runs[0].healthUUID, runs[1].healthUUID)
        func done() throws -> Int {
            let read = try phone.readBlocks(day: 6)
            return results(try XCTUnwrap(read.block), read.records, today: 6).flatMap(\.sessions)
                .filter { item -> Bool in item.state == .done }.count
        }
        try phone.settleRunPair(pair, as: .same, nowMs: BlockSample.noon(4))
        XCTAssertEqual(try done(), 1, "one run, recorded twice")
        XCTAssertEqual(try phone.readBlocks(day: 6).records.count, 1)
        try phone.settleRunPair(pair, as: .separate, nowMs: BlockSample.noon(4))
        XCTAssertEqual(try done(), 2)
    }
}
