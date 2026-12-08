import Foundation
import XCTest
@testable import TrainingCoach
@testable import TrainingStore

/// C5: no change that comes through breaks a rule. The rules are written out here a second time, over the plans alone.
final class BlockStepsTests: XCTestCase {
    private func place(_ day: Int) -> BlockSessionPlace { BlockSessionPlace(day: CoachAthlete.monday.adding(day), index: 0) }

    private func problem(_ facts: BlockFacts, _ steps: [BlockStep], version: Int64 = 1) -> BlockStepProblem? {
        do {
            _ = try facts.draft(steps, version: version)
            return nil
        } catch {
            return error as? BlockStepProblem
        }
    }

    /// Every step for the session of a day, also those that make no sense.
    private func steps(_ athlete: CoachAthlete, _ day: Int) -> [BlockStep] {
        let place = self.place(day)
        var steps = (-1...7).map { weekday -> BlockStep in .move(place, toWeekday: weekday) }
        steps.append(.takeOut(place))
        steps += [0, 9, 10, 15, 23, 24, 90].map { minutes -> BlockStep in .shortenRun(place, minutes: minutes) }
        steps += [athlete.shortID, athlete.longID, athlete.quickID, athlete.armsID, UUID()].map { id -> BlockStep in
            .useWorkout(place, id)
        }
        return steps
    }

    /// What is wrong with a draft, in words. `trained`: the days with any training.
    private func broken(_ athlete: CoachAthlete, _ draft: BlockDraft, _ before: BlockPlan, trained: Set<Int>) -> [String] {
        let after = draft.plan
        let today = athlete.setup.today
        var found: [String] = []
        if draft.basedOn != 1 || draft.blockID != athlete.blockID { found.append("another block or version") }
        if !draft.newWorkouts.isEmpty { found.append("a new workout") }
        if after.efforts != before.efforts { found.append("reps in reserve") }
        if after.gymLimits != before.gymLimits || after.name != before.name || after.goal != before.goal {
            found.append("more than sessions")
        }
        let seconds = [athlete.shortID: 2_175, athlete.longID: 3_570, athlete.quickID: 1_710, athlete.armsID: 1_005]
        for day in before.days.indices where after.days[day] != before.days[day] {
            if day < today { found.append("a past day") }
            if trained.contains(day) { found.append("a day with training") }
            if after.days[day].count > 2 { found.append("more than two sessions") }
            let classes = [before, after].map { plan -> Int in
                plan.days[day].filter { session -> Bool in session.activity.sport == .bjj }.count
            }
            if classes[1] > classes[0] { found.append("BJJ was moved") }
            let gym = after.days[day].compactMap { session -> UUID? in session.workoutID }
            let time = gym.reduce(0) { sum, id -> Int in sum + (seconds[id] ?? 99_999) }
            if time > 45 * 60 { found.append("too long for the gym time") }
            switch athlete.setup.marks[day] {
            case .cannotTrain?:
                if after.days[day].count >= max(1, before.days[day].count) { found.append("a marked day") }
            case .gymTime(let minutes)?:
                let planned = before.days[day].compactMap { session -> UUID? in session.workoutID }
                if gym != planned, Int64(time) > minutes * 60 { found.append("too long for that day") }
            case nil: break
            }
            if gym.contains(athlete.armsID) { found.append("an unsuitable workout") }
        }
        for week in 0..<4 {
            let days = (7 * week)..<(7 * week + 7)
            let running = [before, after].map { plan -> Int64 in
                plan.days[days].joined().reduce(0) { sum, session -> Int64 in sum + session.runMinutes }
            }
            if running[1] > running[0] { found.append("more running") }
            if after.days[days].joined().count > before.days[days].joined().count { found.append("more sessions") }
            if after.days[days].allSatisfy({ sessions -> Bool in !sessions.isEmpty }) { found.append("no free day") }
        }
        return found
    }

    private let setups = [
        CoachSetup(), CoachSetup(trainsToday: true), CoachSetup(runDays: [3, 9]),
        CoachSetup(marks: [11: .cannotTrain, 14: .gymTime(30), 18: .gymTime(30)]),
    ]

    func testEveryStepThatComesThroughKeepsTheRules() throws {
        for setup in setups {
            let athlete = try CoachAthlete(setup)
            let facts = try athlete.facts()
            let plan = facts.block.plan
            // The default days with training; a run or a class today; and the run of Thu 10 Dec that today's run was.
            var trained: Set<Int> = [0, 1, 3, 7, 8]
            if setup.trainsToday { trained.insert(9) }
            if setup.runDays.contains(9) { trained.formUnion([9, 10]) }
            let sessionDays = plan.days.indices.filter { day -> Bool in !plan.days[day].isEmpty }
            var accepted = 0
            var tried: [[BlockStep]] = sessionDays.flatMap { day -> [[BlockStep]] in
                steps(athlete, day).map { step -> [BlockStep] in [step] }
            }
            // Two at a time, over the sessions still to do this week and the next Monday.
            for (one, other) in [(10, 12), (12, 14), (10, 14)] {
                for first in steps(athlete, one) {
                    tried += steps(athlete, other).map { second -> [BlockStep] in [first, second] }
                }
            }
            for steps in tried {
                guard let draft = try? facts.draft(steps, version: 1) else { continue }
                accepted += 1
                XCTAssertEqual(broken(athlete, draft, plan, trained: trained), [], "\(steps)")
            }
            XCTAssertGreaterThan(accepted, 50, "the rules above were tried")
        }
    }

    func testWhyAStepIsRefused() throws {
        let athlete = try CoachAthlete(CoachSetup(marks: [11: .cannotTrain, 13: .gymTime(30)]))
        let emptyID = UUID()
        try athlete.phone.saveWorkout(WorkoutDetails(id: emptyID, name: "Not finished"), nowMs: 30)
        let facts = try athlete.facts()
        let expected: [(BlockStep, BlockStepProblem?)] = [
            (.takeOut(place(12)), nil),
            (.takeOut(place(15)), nil),
            (.takeOut(place(7)), .pastDay),
            (.takeOut(place(13)), .notPossible),
            (.takeOut(place(28)), .notPossible),
            (.takeOut(BlockSessionPlace(day: CoachAthlete.monday.adding(12), index: 1)), .notPossible),
            (.move(place(12), toWeekday: 2), nil),
            (.move(place(12), toWeekday: 1), .pastDay),
            (.move(place(12), toWeekday: 5), .notPossible),
            (.move(place(12), toWeekday: 7), .notPossible),
            (.move(place(12), toWeekday: 4), .markedDay),
            (.move(place(12), toWeekday: 6), .hardLimit),
            (.move(place(15), toWeekday: 4), .bjjNeverMoves),
            (.shortenRun(place(10), minutes: 10), nil),
            (.shortenRun(place(10), minutes: 9), .notPossible),
            (.shortenRun(place(10), minutes: 23), .notShorter),
            (.shortenRun(place(10), minutes: 200), .notShorter),
            (.shortenRun(place(12), minutes: 10), .notPossible),
            (.useWorkout(place(12), athlete.quickID), nil),
            (.useWorkout(place(12), athlete.longID), .hardLimit),
            (.useWorkout(place(12), athlete.armsID), .unsuitableWorkout),
            (.useWorkout(place(12), athlete.shortID), .notPossible),
            (.useWorkout(place(12), UUID()), .notPossible),
            (.useWorkout(place(12), emptyID), .notPossible),
            (.useWorkout(place(10), athlete.quickID), .notPossible),
        ]
        for (step, reason) in expected { XCTAssertEqual(problem(facts, [step]), reason, "\(step)") }
        XCTAssertEqual(problem(facts, []), .notPossible)
        XCTAssertEqual(problem(facts, [.takeOut(place(12)), .move(place(12), toWeekday: 2)]), .notPossible)
        for version: Int64 in [0, 2] { XCTAssertEqual(problem(facts, [.takeOut(place(12))], version: version), .oldVersion) }
        XCTAssertNil(problem(facts, [.move(place(12), toWeekday: 3)]), "two sessions a day are allowed")
        XCTAssertEqual(problem(facts, [.useWorkout(place(12), athlete.quickID), .shortenRun(place(10), minutes: 24)]), .notShorter)
    }

    /// Which problem is found never depends on how long a run is, or whether there was one.
    func testAProblemOfThePlanComesFirst() throws {
        for setup in setups.prefix(3) + [CoachSetup(runDays: []), CoachSetup(plannedRun: 90)] {
            let athlete = try CoachAthlete(setup)
            let facts = try athlete.facts()
            let both: [BlockStep] = [.shortenRun(place(10), minutes: 30), .useWorkout(place(12), athlete.longID)]
            XCTAssertEqual(problem(facts, both), .hardLimit)
            let reasons = steps(athlete, 10).map { step -> BlockStepProblem? in problem(facts, [step]) }
            let fromPlan = reasons.map { reason -> Bool in reason?.isFromPlanAlone ?? false }
            XCTAssertEqual(fromPlan, [
                true, true, true, false, true, false, false, false, true, false, true, true, false, false, false, false, false,
                true, true, true, true, true,
            ], "\(reasons)")
        }
    }

    /// F5-01 takes such a draft, and every record still has its session.
    func testAChangeCanBeApprovedAndKeepsEveryRecord() throws {
        for setup in [CoachSetup(), CoachSetup(trainsToday: true), CoachSetup(runDays: [3, 4])] {
            let athlete = try CoachAthlete(setup)
            func held(_ facts: BlockFacts) -> [String] {
                facts.results.flatMap { result -> [String] in
                    result.sessions.enumerated().compactMap { index, item -> String? in
                        item.record.map { record -> String in "\(result.day.number) \(index) \(record.id)" }
                    }
                }
            }
            let before = held(try athlete.facts())
            let draft = try athlete.facts().draft(
                [.move(place(12), toWeekday: 4), .shortenRun(place(10), minutes: 12)], version: 1)
            XCTAssertTrue(try athlete.phone.approveBlock(draft, timeZone: CoachAthlete.utc, nowMs: athlete.nowMs))
            let after = try athlete.facts()
            XCTAssertEqual(held(after), before)
            XCTAssertEqual(after.block.plan, draft.plan)
            XCTAssertEqual(problem(after, [.takeOut(place(11))]), .oldVersion, "made from the version before")
        }
    }

    /// A session from outside the 7 days of `Take it easier` was not made easier.
    func testNoSessionMovesIntoEasierDays() throws {
        let athlete = try CoachAthlete()
        let nowMs = athlete.nowMs
        let easier = try XCTUnwrap(BlockSuggestions.easier(try athlete.facts()))
        try athlete.phone.approveSuggestion(easier, now: { (ms: nowMs, timeZone: CoachAthlete.utc) })
        let facts = try athlete.facts()
        XCTAssertEqual(problem(facts, [.move(place(17), toWeekday: 1)], version: 2), .touchesTraining)
        XCTAssertNil(problem(facts, [.move(place(17), toWeekday: 2)], version: 2), "the day after them")
    }

    /// Runs that Health has not given back yet could be on any day.
    func testNothingChangesWhileRunsAreAwaited() throws {
        let athlete = try CoachAthlete(CoachSetup(runDays: []))
        XCTAssertNil(problem(try athlete.facts(), [.takeOut(place(12))]))
        try athlete.phone.recordHealthRunsConnected(nowMs: athlete.nowMs)
        XCTAssertEqual(problem(try athlete.facts(), [.takeOut(place(12))]), .touchesTraining)
    }
}
