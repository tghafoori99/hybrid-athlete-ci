import Foundation
import GRDB
import XCTest
@testable import TrainingSession
@testable import TrainingStore

/// F5-01: the set-up, the editor, the card, the week view and today's rows, as values.
final class PhoneBlockTests: XCTestCase {
    private let zone = TimeZone(identifier: "UTC")!
    private var clock: PhoneClock { PhoneClock(timeZone: zone) }
    /// Monday 30 November 2026.
    private let monday = TrainingDay(number: 20_787)

    /// Noon, `day` days after that Monday.
    private func noon(_ day: Int) -> Int64 { 1_795_996_800_000 + Int64(day) * 86_400_000 + 43_200_000 }

    private func read(_ phone: AppDatabase, day: Int) throws -> BlockStoreRead {
        try phone.trainingBlocks(timeZone: zone, nowMs: noon(day))
    }

    /// Every stored block, ended ones included.
    private func blocks(_ phone: AppDatabase) throws -> [TrainingBlock] {
        try phone.dbQueue.read { db -> [TrainingBlock] in try BlockRecords.blocks(db) }
    }

    private func openSetup(_ phone: AppDatabase, day: Int = 0, runs: PhoneRuns? = nil) throws -> PhoneBlockSetup {
        PhoneBlockSetup(try read(phone, day: day), runs: runs, nowMs: noon(day), timeZone: zone)
    }

    /// Gym on Monday and Thursday, optional on Wednesday; BJJ on Tuesday; runs on Wednesday and Saturday.
    private func review(_ phone: AppDatabase) throws -> BlockEditor {
        guard case .review(let editor) = try filledSetup(phone).draft(try phone.planLibrary()) else {
            throw StoreError.invalid("no draft")
        }
        return editor
    }

    private func filledSetup(_ phone: AppDatabase) throws -> PhoneBlockSetup {
        var form = try openSetup(phone)
        form.setup.name = "Winter"
        form.setup.goal = "Feel good"
        form.setup.gymDays = [0, 2, 3]
        form.setup.bjjDays = [1]
        form.setup.runDays = [2, 5]
        form.setup.weeklyRunMinutes = 60
        return form
    }

    private func edit(_ phone: AppDatabase, day: Int) throws -> BlockEditor {
        let block = try XCTUnwrap(try blocks(phone).last)
        return try XCTUnwrap(BlockEditor(editing: block, library: try phone.planLibrary(), nowMs: noon(day), timeZone: zone))
    }

    private func screen(_ phone: AppDatabase, day: Int) throws -> PhoneBlock? {
        PhoneBlock.make(try read(phone, day: day), library: try phone.planLibrary(), nowMs: noon(day), clock: clock)
    }

    private func approve(_ editor: BlockEditor, _ phone: AppDatabase, day: Int = 0) -> BlockApproveOutcome {
        editor.approve(to: phone, timeZone: zone, nowMs: noon(day))
    }

    // MARK: Set-up

    func testTheSetUpStartsWithoutAnythingAboutTheOwner() throws {
        let folder = try StoreFolder()
        let phone = try folder.open("phone", .phone)
        var form = try openSetup(phone, day: 1)
        XCTAssertEqual(form.startChoices.first, monday.adding(7))
        XCTAssertEqual(form.startChoices.count, 8)
        XCTAssertEqual(form.setup.startDay, monday.adding(7))
        XCTAssertTrue(form.setup.gymDays.isEmpty && form.setup.runDays.isEmpty && form.setup.bjjDays.isEmpty)
        XCTAssertNil(form.setup.weeklyRunMinutes)
        XCTAssertEqual(form.runMinutesText, PhoneText.dash)
        XCTAssertEqual(form.draft(try phone.planLibrary()), .refused("Add a session."))
        form.setup.runDays = [1]
        XCTAssertEqual(form.draft(try phone.planLibrary()), .refused("Set your running per week."))
        form.stepRunMinutes(1)
        XCTAssertEqual(form.setup.weeklyRunMinutes, 10)
        form.stepRunMinutes(-1)
        XCTAssertEqual(form.setup.weeklyRunMinutes, 10, "never less than the least")
        form.stepRunMinutes(50)
        XCTAssertEqual(form.setup.weeklyRunMinutes, 90)
    }

    func testRunningComesFromTheImportedRuns() throws {
        let folder = try StoreFolder()
        let phone = try folder.open("phone", .phone)
        try phone.recordHealthRunsConnected(nowMs: noon(0))
        let runs = [-28, -20, -10, -2].map { day -> HealthRunSample in
            HealthRunSample(
                healthUUID: UUID(), activity: .running, sourceName: "Source", sourceBundle: "com.example.runner", device: nil,
                startedAtMs: noon(day), endedAtMs: noon(day) + 3_000_000, durationSeconds: 3_000, distanceMeters: nil,
                averageHeartRate: nil, activeEnergyKilocalories: nil, isIndoor: nil)
        }
        try phone.commitHealthRuns(HealthRunPage(added: runs, deleted: [], anchor: Data([1])), nowMs: noon(0))
        var form = try openSetup(phone, runs: PhoneRuns(try phone.healthRunsRead()))
        XCTAssertEqual(form.recentRunMinutes, 50)
        XCTAssertEqual(form.setup.weeklyRunMinutes, 50)
        XCTAssertEqual(form.runMinutesSource, "From your last 4 weeks.")
        form.stepRunMinutes(1)
        XCTAssertEqual(form.runMinutesSource, "Your last 4 weeks: 50.")
    }

    func testGoingBackToTheSetUpKeepsTheEditsAndANewDraftAsksFirst() throws {
        let folder = try StoreFolder()
        let phone = try folder.open("phone", .phone)
        let library = try phone.planLibrary()
        var form = try filledSetup(phone)
        guard case .review(var editor) = form.makeDraft(library) else { return XCTFail("no draft") }
        XCTAssertNil(editor.setEffort(BlockEffort(1, 2), week: 1))
        form.keep(editor)
        XCTAssertEqual(form.makeDraft(library), .review(editor), "the same draft, with the edit")
        // Another answer needs a new draft.
        form.setup.weekCount = 4
        XCTAssertEqual(form.makeDraft(library), .asks)
        XCTAssertEqual(form.makeDraft(library), .asks, "asking changes nothing")
        form.setup.weekCount = 6
        XCTAssertEqual(form.makeDraft(library), .review(editor), "the old answer again")
        form.setup.weekCount = 4
        guard case .review(let short) = form.makeDraft(library, replacing: true) else { return XCTFail("no draft") }
        XCTAssertEqual(short.weeks.count, 4)
        XCTAssertEqual(short.plan.efforts[0], BlockEffort(3, 3))
        // Without an edit there is nothing to ask.
        form.setup.weekCount = 5
        guard case .review(var next) = form.makeDraft(library) else { return XCTFail("no draft") }
        XCTAssertEqual(next.weeks.count, 5)
        // The library changed: the same answers give another draft.
        next.name = "Mine"
        form.keep(next)
        try phone.saveExercise(ExerciseDetails(id: "new", name: "New"), nowMs: noon(0))
        XCTAssertEqual(form.makeDraft(try phone.planLibrary()), .asks)
    }

    func testAnOwnWorkoutThatIsTooLongIsNamed() throws {
        let folder = try StoreFolder()
        let phone = try folder.open("phone", .phone)
        let areas: [(String, BodyArea)] = [("legs", .legs), ("back", .back), ("chest", .chest)]
        for (id, area) in areas { try phone.saveExercise(ExerciseDetails(id: id, name: id, bodyArea: area), nowMs: 5) }
        let lines = areas.map { item -> WorkoutLine in
            WorkoutLine(exerciseID: item.0, workingSets: 8, repTargetLow: 8, repTargetHigh: 12, restSeconds: 120)
        }
        let own = WorkoutDetails(name: "Full body", lines: lines)
        try phone.saveWorkout(own, nowMs: 6)
        let editor = try review(phone)
        XCTAssertEqual(editor.tooLong, ["Full body is too long for Mon, Wed, Thu."])
        XCTAssertEqual(editor.newWorkouts.map(\.name), ["Gym A", "Gym B", "Gym C"])
        XCTAssertTrue(editor.workoutChoices.contains { choice -> Bool in choice.id == own.id }, "it can still be picked")
        XCTAssertEqual(approve(editor, phone), .approved)
        XCTAssertEqual(try phone.planLibrary().workouts.first?.details, own, "never cut or copied")
        XCTAssertEqual(try phone.planLibrary().workouts.count, 4)
    }

    // MARK: B1. Only Approve stores

    func testNothingIsStoredBeforeApproveAndASecondTapIsTheSameApproval() throws {
        let folder = try StoreFolder()
        let phone = try folder.open("phone", .phone)
        var editor = try review(phone)
        XCTAssertTrue(editor.isNew)
        XCTAssertNil(editor.setEffort(BlockEffort(1, 2), week: 1))
        XCTAssertEqual(try blocks(phone), [])
        XCTAssertEqual(try phone.planLibrary().workouts, [])
        XCTAssertEqual(editor.newWorkouts.map(\.name), ["Gym A", "Gym B", "Gym C"])
        XCTAssertEqual(editor.newWorkouts.first?.detail, "About 59 min")
        XCTAssertEqual(editor.newWorkouts.first?.exercises[1].title, "Chest-supported row")
        XCTAssertTrue(editor.canApprove)
        XCTAssertEqual(approve(editor, phone), .approved)
        XCTAssertEqual(approve(editor, phone), .approved)
        XCTAssertEqual(try blocks(phone).map(\.versions.count), [1])
        XCTAssertEqual(try phone.planLibrary().workouts.count, 3)
        XCTAssertEqual(editor.approve(to: nil), .refused(BlockText.notSaved))
    }

    func testAFailedApprovalSaysSoAndStoresNothing() throws {
        let folder = try StoreFolder()
        let fault = Fault(on: true)
        let phone = try folder.failingBeforeCommit("phone", .phone, command: "approveBlock", fault: fault)
        let editor = try review(phone)
        XCTAssertEqual(approve(editor, phone), .refused(BlockText.notSaved))
        XCTAssertEqual(try blocks(phone), [])
        XCTAssertEqual(try phone.planLibrary().workouts, [])
        fault.set(false)
        XCTAssertEqual(approve(editor, phone), .approved)
    }

    // MARK: Edits

    func testAnEditThatBreaksALimitChangesNothingAndSaysWhy() throws {
        let folder = try StoreFolder()
        let phone = try folder.open("phone", .phone)
        var editor = try review(phone)
        let before = editor
        let bjj = BlockSession(.bjj(classMinutes: 60, sparringMinutes: 0))
        // Wednesday has a run and the optional gym session.
        XCTAssertEqual(editor.add(bjj, on: monday.adding(2), later: false), "Two sessions a day at most: Wed 2 Dec.")
        XCTAssertEqual(
            editor.add(BlockSession(.run(isLong: true, minutes: 10)), on: monday.adding(4), later: false),
            "No long run right after another: Sat 5 Dec.")
        XCTAssertEqual(
            editor.add(BlockSession(.run(isLong: false, minutes: 35)), on: monday, later: false),
            "Week 1 has 95 min of running. The most is 90.")
        XCTAssertEqual(editor.setGymLimit(45, weekday: 0), "Gym takes about 59 min, the limit is 45: Mon 30 Nov.")
        XCTAssertEqual(editor, before)
        XCTAssertNil(editor.add(bjj, on: monday.adding(4), later: false))
        XCTAssertEqual(editor.add(bjj, on: monday.adding(6), later: false), "Week 1 needs a free day.")
    }

    func testAnEditCanAlsoCountForLaterWeeks() throws {
        let folder = try StoreFolder()
        let phone = try folder.open("phone", .phone)
        var editor = try review(phone)
        let saturday = monday.adding(5)
        let long = editor.plan.days.indices.filter { day -> Bool in day % 7 == 5 }.map { day -> Int64 in
            editor.plan.days[day][0].runMinutes
        }
        // From week 2: the long run moves to Sunday and becomes optional. Minutes stay each week's own.
        XCTAssertNil(editor.move(0, from: saturday.adding(7), to: 6, later: true))
        XCTAssertEqual(editor.sessions(on: saturday).count, 1, "week 1 stays")
        let sunday = monday.adding(13)
        var session = try XCTUnwrap(editor.sessions(on: sunday).first)
        session.isCore = false
        XCTAssertNil(editor.replace(0, on: sunday, with: session, later: true))
        for week in 1..<6 {
            XCTAssertEqual(editor.sessions(on: saturday.adding(7 * week)), [])
            XCTAssertEqual(
                editor.sessions(on: monday.adding(7 * week + 6)),
                [BlockSession(.run(isLong: true, minutes: long[week]), isCore: false)])
        }
        // Other minutes are for this week only.
        XCTAssertNil(editor.replace(
            0, on: sunday, with: BlockSession(.run(isLong: true, minutes: long[1] - 5), isCore: false), later: true))
        XCTAssertEqual(editor.sessions(on: sunday).map(\.runMinutes), [long[1] - 5])
        XCTAssertEqual(editor.sessions(on: sunday.adding(7)).map(\.runMinutes), [long[2]])
        // BJJ goes in week 3 only, then everywhere from week 4.
        XCTAssertNil(editor.remove(0, on: monday.adding(15), later: false))
        XCTAssertEqual(editor.sessions(on: monday.adding(22)).count, 1)
        XCTAssertNil(editor.remove(0, on: monday.adding(22), later: true))
        XCTAssertEqual([1, 8, 15, 22, 29, 36].map { day -> Int in editor.sessions(on: monday.adding(day)).count }, [1, 1, 0, 0, 0, 0])
        // Wednesday: run, gym; the other way round, also in week 4 where there is no gym.
        let wednesday = monday.adding(2)
        XCTAssertNil(editor.swapOrder(on: wednesday, later: true))
        XCTAssertEqual(editor.sessions(on: wednesday).map(\.activity.sport), [.gym, .running])
        XCTAssertEqual(editor.sessions(on: wednesday.adding(7)).map(\.activity.sport), [.gym, .running])
        XCTAssertEqual(editor.sessions(on: wednesday.adding(21)).map(\.activity.sport), [.running])
        XCTAssertTrue(editor.canApprove)
    }

    func testAChangeCountsFromItsDayAndEarlierDaysCannotBeEdited() throws {
        let folder = try StoreFolder()
        let phone = try folder.open("phone", .phone)
        XCTAssertEqual(approve(try review(phone), phone), .approved)
        var editor = try edit(phone, day: 9)
        XCTAssertFalse(editor.isNew)
        XCTAssertFalse(editor.canApprove, "nothing changed")
        XCTAssertEqual(editor.firstWeek, 2)
        XCTAssertEqual(editor.effectiveDayChoices.first, monday.adding(9))
        XCTAssertEqual(editor.effectiveDayChoices.last, monday.adding(41))
        XCTAssertFalse(editor.canEdit(monday.adding(8)))
        XCTAssertEqual(editor.remove(0, on: monday.adding(8), later: true), "Choose a day from today.")
        XCTAssertEqual(editor.move(0, from: monday.adding(10), to: 1, later: false), "Choose a day from today.")
        // A change to Thursday is taken back when the change only counts from Monday.
        let thursday = editor.sessions(on: monday.adding(10))
        XCTAssertNil(editor.remove(0, on: monday.adding(10), later: true))
        XCTAssertFalse(editor.losesEdits(countingFrom: monday.adding(10)))
        XCTAssertTrue(editor.losesEdits(countingFrom: monday.adding(14)), "the screen asks first")
        XCTAssertNil(editor.setEffectiveDay(monday.adding(14)))
        XCTAssertFalse(editor.losesEdits(countingFrom: monday.adding(17)))
        XCTAssertEqual(editor.sessions(on: monday.adding(10)), thursday)
        XCTAssertEqual(editor.sessions(on: monday.adding(17)), [])
        XCTAssertEqual(editor.setEffectiveDay(monday.adding(8)), "Choose a day from today.")
        XCTAssertTrue(editor.canApprove)

        let other = try edit(phone, day: 9)
        XCTAssertEqual(approve(editor, phone, day: 9), .approved)
        var late = other
        late.name = "Other"
        XCTAssertEqual(approve(late, phone, day: 9), .refused(BlockText.changed))
        XCTAssertEqual(try screen(phone, day: 9)?.name, "Winter")
    }

    func testABlockThatNoLongerFitsCanBeRepairedStepByStep() throws {
        let folder = try StoreFolder()
        let phone = try folder.open("phone", .phone)
        XCTAssertEqual(approve(try review(phone), phone), .approved)
        var longer = try phone.planLibrary().workouts[0].details
        longer.lines[0].workingSets = 8
        try phone.saveWorkout(longer, nowMs: noon(0))
        var editor = try edit(phone, day: 1)
        editor.name = "New name"
        XCTAssertFalse(editor.canApprove)
        XCTAssertTrue(editor.problem?.hasPrefix("Gym takes about") ?? false)
        XCTAssertNil(editor.setEffort(BlockEffort(2, 2), week: 2), "another edit is not held up")
        XCTAssertNil(editor.setGymLimit(75, weekday: 0))
        XCTAssertNil(editor.problem)
        XCTAssertTrue(editor.canApprove)
    }

    // MARK: The card, the week view and today

    func testTheCardAndTheWeekSayWhereTheBlockIs() throws {
        let folder = try StoreFolder()
        let phone = try folder.open("phone", .phone)
        XCTAssertNil(try screen(phone, day: 0))
        XCTAssertEqual(approve(try review(phone), phone), .approved)
        try phone.logBJJSession(UUID(), BJJEntry(
            startedAtMs: noon(2), style: .gi, classMinutes: 60, sparringMinutes: 0, effort: 5), nowMs: noon(3))
        try phone.logBJJSession(UUID(), BJJEntry(
            startedAtMs: noon(3) - 60_000, style: .gi, classMinutes: 60, sparringMinutes: 0, effort: 5), nowMs: noon(3))
        let block = try XCTUnwrap(try screen(phone, day: 3))
        XCTAssertEqual(block.name, "Winter")
        XCTAssertEqual(block.goal, "Feel good")
        XCTAssertEqual(block.line, "Week 1 of 6")
        XCTAssertEqual(block.cardAccessibilityText, "Winter, Week 1 of 6, 1 done, 2 missed, 2 to do")
        let week = block.cardWeek
        XCTAssertEqual(week.dates, "30 Nov – 6 Dec")
        XCTAssertEqual(week.effort, "3 reps in reserve")
        XCTAssertEqual(block.weeks[1].effort, "2–3 reps in reserve")
        XCTAssertEqual(week.days[0].accessibilityText, "Monday, Gym A, About 59 min, Missed")
        XCTAssertEqual(week.days[1].sessions[0].stateText, "Done Wed")
        XCTAssertEqual(week.days[2].sessions.map(\.state), [.missed, .leftOut])
        XCTAssertEqual(week.days[3].extras.map(\.accessibilityText), ["BJJ, Not in the plan, Extra"])
        XCTAssertTrue(week.days[3].isToday)
        XCTAssertEqual(week.days[4].accessibilityText, "Friday, free")
        XCTAssertEqual(block.today.map(\.title), ["Gym B"])
        XCTAssertEqual(try screen(phone, day: 41)?.line, "Week 6 of 6")
        XCTAssertNil(try screen(phone, day: 42), "over")
    }

    func testAChangeShowsFromItsDayOn() throws {
        let folder = try StoreFolder()
        let phone = try folder.open("phone", .phone)
        XCTAssertEqual(approve(try review(phone), phone), .approved)
        var editor = try edit(phone, day: 0)
        editor.name = "Spring"
        editor.goal = "Run more"
        XCTAssertNil(editor.setEffort(BlockEffort(1, 2), week: 1))
        XCTAssertNil(editor.setEffectiveDay(monday.adding(3)))
        XCTAssertEqual(approve(editor, phone), .approved)

        for day in [0, 2] {
            let before = try XCTUnwrap(try screen(phone, day: day))
            XCTAssertEqual(before.name, "Winter")
            XCTAssertEqual(before.goal, "Feel good")
            XCTAssertEqual(before.line, "Week 1 of 6 · Changes Thu 3 Dec")
            XCTAssertEqual(before.weeks[0].effort, "3 reps in reserve, from Thu 3 Dec: 1–2")
            XCTAssertEqual(before.weeks[1].effort, "2–3 reps in reserve")
        }
        let after = try XCTUnwrap(try screen(phone, day: 3))
        XCTAssertEqual(after.name, "Spring")
        XCTAssertEqual(after.goal, "Run more")
        XCTAssertEqual(after.line, "Week 1 of 6")
        XCTAssertEqual(after.weeks[0].effort, "3 reps in reserve, from Thu 3 Dec: 1–2")
    }

    func testABlockThatHasNotBegunSaysWhenAndHasNothingToday() throws {
        let folder = try StoreFolder()
        let phone = try folder.open("phone", .phone)
        var form = try openSetup(phone)
        form.setup.startDay = monday.adding(14)
        form.setup.bjjDays = [0]
        guard case .review(let editor) = form.draft(try phone.planLibrary()) else { return XCTFail("no draft") }
        XCTAssertEqual(approve(editor, phone), .approved)
        let block = try XCTUnwrap(try screen(phone, day: 0))
        XCTAssertEqual(block.line, "Starts Mon 14 Dec")
        XCTAssertEqual(block.currentWeek, 1)
        XCTAssertEqual(block.today, [])
        // A change that counts from the first day shows at once.
        var change = try edit(phone, day: 0)
        XCTAssertEqual(change.firstDay, monday.adding(14))
        change.name = "Later"
        XCTAssertEqual(approve(change, phone), .approved)
        XCTAssertEqual(try screen(phone, day: 0)?.name, "Later")
        XCTAssertEqual(try screen(phone, day: 0)?.line, "Starts Mon 14 Dec")
    }

    /// B9.
    func testARenamedOrArchivedWorkoutShowsItsNameAndSaysArchived() throws {
        let folder = try StoreFolder()
        let phone = try folder.open("phone", .phone)
        XCTAssertEqual(approve(try review(phone), phone), .approved)
        var workout = try phone.planLibrary().workouts[0].details
        workout.name = "Push"
        try phone.saveWorkout(workout, nowMs: noon(0))
        let before = try XCTUnwrap(try screen(phone, day: 0)?.today.first)
        XCTAssertEqual(before.title, "Push")
        XCTAssertEqual(before.detail, "About 59 min")
        XCTAssertNotNil(before.plannedSessionID)
        try phone.setWorkoutArchived(workout.id, true, nowMs: noon(0))
        let after = try XCTUnwrap(try screen(phone, day: 0)?.today.first)
        XCTAssertEqual(after.title, "Push")
        XCTAssertEqual(after.detail, "About 59 min · Archived")
        XCTAssertNil(after.plannedSessionID, "an archived workout cannot be started")
        XCTAssertFalse(try edit(phone, day: 0).workoutChoices.contains { choice -> Bool in choice.id == workout.id })
    }

    func testTheNextUpCardFollowsTheBlockAndTryAgainKeepsItsWorkout() throws {
        let folder = try StoreFolder()
        let phone = try folder.open("phone", .phone)
        XCTAssertEqual(approve(try review(phone), phone), .approved)
        let plans = try phone.phoneStoreRead().plans
        XCTAssertEqual(plans.map(\.name), ["Gym A", "Gym B", "Gym C"])
        func today(_ next: PhoneNextUpCard?) -> PhoneToday {
            PhoneToday(linkLine: nil, banner: nil, main: .idle, nextUp: next, lastWorkout: nil)
        }
        let usual = today(PhoneNextUpCard.make(plans[0]))
        let thursday = try XCTUnwrap(try screen(phone, day: 3)).today
        XCTAssertEqual(thursday.first?.plannedSessionID, plans[1].plannedSessionID)
        XCTAssertEqual(usual.nextUpCard(plans, block: thursday, asked: nil)?.title, "Gym B")
        XCTAssertEqual(usual.nextUpCard(plans, block: [], asked: nil)?.title, "Gym A", "as without a block")
        XCTAssertNil(today(nil).nextUpCard(plans, block: thursday, asked: plans[2].workoutID))

        // Gym C is asked for and the watch does not answer.
        var ask = PhoneStartAsk()
        XCTAssertNil(ask.openWorkoutID)
        _ = try ask.begin(plannedSessionID: plans[2].plannedSessionID, store: phone, wallMs: noon(3), monotonicMs: 0)
        XCTAssertTrue(ask.checkAnswer(monotonicMs: 10_000))
        XCTAssertEqual(usual.nextUpCard(plans, block: thursday, asked: ask.openWorkoutID)?.title, "Gym C")

        // An edit makes another version of it: Try again asks for that one.
        var edited = try phone.planLibrary().workouts[2].details
        edited.lines.removeLast()
        try phone.saveWorkout(edited, nowMs: noon(3))
        XCTAssertFalse(try ask.settle(with: phone))
        XCTAssertEqual(ask.phase, .noAnswer)
        let newer = try phone.phoneStoreRead().plans
        XCTAssertNotEqual(newer[2].plannedSessionID, plans[2].plannedSessionID)
        let again = usual.nextUpCard(newer, block: thursday, asked: ask.openWorkoutID)
        XCTAssertEqual(again?.plannedSessionID, newer[2].plannedSessionID)

        // Archived: nothing to try again, never another workout in its place, and then the normal card.
        try phone.setWorkoutArchived(edited.id, true, nowMs: noon(3))
        let left = try phone.phoneStoreRead().plans
        XCTAssertEqual(left.map(\.name), ["Gym A", "Gym B"])
        XCTAssertNil(usual.nextUpCard(left, block: thursday, asked: ask.openWorkoutID))
        XCTAssertFalse(try ask.settle(with: phone))
        XCTAssertEqual(ask.phase, .ready)
        XCTAssertNil(ask.openWorkoutID)
        XCTAssertEqual(usual.nextUpCard(left, block: thursday, asked: ask.openWorkoutID)?.title, "Gym B")
    }

    func testEndingTakesTheBlockAwayAndStoresOneEnd() throws {
        let folder = try StoreFolder()
        let phone = try folder.open("phone", .phone)
        XCTAssertEqual(approve(try review(phone), phone), .approved)
        let blockID = try XCTUnwrap(try screen(phone, day: 3)).blockID
        for day in [3, 4] {
            XCTAssertEqual(BlockEndOutcome.end(blockID, on: phone, timeZone: zone, nowMs: noon(day)), .ended)
        }
        XCTAssertNil(try screen(phone, day: 3))
        XCTAssertEqual(try blocks(phone).first?.end?.lastDay, monday.adding(3))
        XCTAssertEqual(BlockEndOutcome.end(UUID(), on: phone, timeZone: zone, nowMs: noon(3)), .refused(BlockText.notSaved))
        XCTAssertEqual(try openSetup(phone, day: 3).startChoices.first, monday.adding(7))
    }
}
