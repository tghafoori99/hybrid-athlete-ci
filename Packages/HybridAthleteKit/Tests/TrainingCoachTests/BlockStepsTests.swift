import Foundation
import XCTest
@testable import TrainingCoach
@testable import TrainingStore

/// C5: no change that comes through breaks a rule. The rules are written out here a second time, over the plans alone.
final class BlockStepsTests: XCTestCase {
    private func place(_ day: Int) -> BlockSessionPlace { BlockSessionPlace(day: CoachAthlete.monday.adding(day), index: 0) }

    private func problem(_ facts: BlockFacts, _ steps: [BlockStep], version: Int64 = 1) -> BlockStepProblem? {
        do {
            _ = try facts.draft(steps, of: facts.block.id, version: version)
            return nil
        } catch {
            return error as? BlockStepProblem
        }
    }

    /// What the coach's own block says, without runs.
    private func firstProblem(_ athlete: CoachAthlete, _ steps: [BlockStep]) throws -> BlockStepProblem? {
        let read = try athlete.read()
        do {
            try XCTUnwrap(read.block).check(steps, library: read.library, today: read.today)
            return nil
        } catch let problem as BlockStepProblem {
            return problem
        }
    }

    /// Every step for the session of a day, also those that make no sense.
    private func steps(_ athlete: CoachAthlete, _ day: Int) -> [BlockStep] {
        let place = self.place(day)
        var steps = (-1...7).map { weekday -> BlockStep in .move(place, toWeekday: weekday) }
        steps.append(.takeOut(place))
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
            let running = [before, after].map { plan -> [[BlockSession]] in
                plan.days[days].map { sessions -> [BlockSession] in
                    sessions.filter { session -> Bool in session.activity.sport == .running }
                }
            }
            if running[1] != running[0] { found.append("another run") }
            if after.days[days].joined().count > before.days[days].joined().count { found.append("more sessions") }
            if after.days[days].allSatisfy({ sessions -> Bool in !sessions.isEmpty }) { found.append("no free day") }
        }
        return found
    }

    private let setups = [
        CoachSetup(), CoachSetup(trainsToday: true), CoachSetup(runDays: [3, 9]),
        CoachSetup(marks: [11: .cannotTrain, 14: .gymTime(30), 18: .gymTime(30)]),
        CoachSetup(marks: [12: .cannotTrain, 15: .cannotTrain]),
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
            for (one, other) in [(12, 14), (14, 15), (12, 19)] {
                for first in steps(athlete, one) {
                    tried += steps(athlete, other).map { second -> [BlockStep] in [first, second] }
                }
            }
            for steps in tried {
                guard let draft = try? facts.draft(steps, of: athlete.blockID, version: 1) else { continue }
                accepted += 1
                XCTAssertEqual(broken(athlete, draft, plan, trained: trained), [], "\(steps)")
            }
            XCTAssertGreaterThan(accepted, 30, "the rules above were tried")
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
            // The only session of that day is a run.
            (.takeOut(place(10)), .notPossible),
            (.move(place(10), toWeekday: 2), .notPossible),
            (.useWorkout(place(12), athlete.quickID), nil),
            (.useWorkout(place(12), athlete.longID), .hardLimit),
            (.useWorkout(place(12), athlete.armsID), .unsuitableWorkout),
            (.useWorkout(place(12), athlete.shortID), .notPossible),
            (.useWorkout(place(12), UUID()), .notPossible),
            (.useWorkout(place(12), emptyID), .notPossible),
            (.useWorkout(place(10), athlete.quickID), .notPossible),
        ]
        for (step, reason) in expected {
            XCTAssertEqual(problem(facts, [step]), reason, "\(step)")
            XCTAssertEqual(try firstProblem(athlete, [step]), reason, "\(step)")
        }
        XCTAssertEqual(problem(facts, []), .notPossible)
        XCTAssertEqual(problem(facts, [.takeOut(place(12)), .move(place(12), toWeekday: 2)]), .notPossible)
        for version: Int64 in [0, 2] { XCTAssertEqual(problem(facts, [.takeOut(place(12))], version: version), .oldVersion) }
        XCTAssertNil(problem(facts, [.move(place(12), toWeekday: 3)]), "two sessions a day are allowed")
        XCTAssertThrowsError(try facts.draft([.takeOut(place(12))], of: UUID(), version: 1)) { error -> Void in
            XCTAssertEqual(error as? BlockStepProblem, .oldVersion, "another block")
        }

        // Two equal sessions that change places are no change.
        var plan = facts.block.plan
        plan.days[19] = plan.days[14]
        let equal = BlockDraft(
            blockID: athlete.blockID, versionID: UUID(), basedOn: 1, effectiveDay: CoachAthlete.monday.adding(9), plan: plan)
        try athlete.phone.approveBlock(equal, timeZone: CoachAthlete.utc, nowMs: athlete.nowMs)
        let swap: [BlockStep] = [.move(place(14), toWeekday: 5), .move(place(19), toWeekday: 0)]
        XCTAssertEqual(problem(try athlete.facts(), swap, version: 2), .notPossible)
    }

    /// A workout that lost its exercises after it was planned takes no time, and cannot be done.
    func testASessionWithAnEmptiedWorkoutCanOnlyGo() throws {
        let athlete = try CoachAthlete()
        XCTAssertNil(problem(try athlete.facts(), [.move(place(12), toWeekday: 4)]))
        try athlete.phone.saveWorkout(WorkoutDetails(id: athlete.shortID, name: "Short"), nowMs: 30)
        let facts = try athlete.facts()
        let expected: [(BlockStep, BlockStepProblem?)] = [
            (.move(place(12), toWeekday: 4), .notPossible),
            (.takeOut(place(12)), nil),
            (.useWorkout(place(12), athlete.quickID), nil),
        ]
        for (step, reason) in expected {
            XCTAssertEqual(problem(facts, [step]), reason, "\(step)")
            XCTAssertEqual(try firstProblem(athlete, [step]), reason, "\(step)")
        }
    }

    /// On a day without training a session can only leave.
    func testEveryStepOnADayWithoutTraining() throws {
        let athlete = try CoachAthlete(CoachSetup(marks: [12: .cannotTrain, 15: .cannotTrain]))
        let facts = try athlete.facts()
        let expected: [(BlockStep, BlockStepProblem?)] = [
            (.takeOut(place(12)), nil),
            (.move(place(12), toWeekday: 4), nil),
            (.useWorkout(place(12), athlete.quickID), .markedDay),
            (.takeOut(place(15)), nil),
            (.move(place(15), toWeekday: 4), .bjjNeverMoves),
            (.move(place(14), toWeekday: 1), .markedDay),
        ]
        for (step, reason) in expected {
            XCTAssertEqual(problem(facts, [step]), reason, "\(step)")
            XCTAssertEqual(try firstProblem(athlete, [step]), reason, "\(step)")
        }
    }

    /// What a provider can be told about a change is the same whatever is run or planned to be.
    func testTheFirstCheckKnowsNoRuns() throws {
        func problems(_ setup: CoachSetup) throws -> [BlockStepProblem?] {
            let athlete = try CoachAthlete(setup)
            return try [9, 10, 12, 14, 15].flatMap { day -> [BlockStepProblem?] in
                try steps(athlete, day).map { step -> BlockStepProblem? in try firstProblem(athlete, [step]) }
            }
        }
        let usual = try problems(CoachSetup())
        for setup in [
            CoachSetup(runDays: []), CoachSetup(runDays: [3, 9]), CoachSetup(plannedRun: 90), CoachSetup(plannedRun: nil),
            CoachSetup(hasBrokenRun: true),
        ] {
            XCTAssertEqual(try problems(setup), usual)
        }
        // The second one does: a class and a run leave no room on that day.
        let toThursday = [BlockStep.move(place(12), toWeekday: 3)]
        for (minutes, reason) in [(0, nil), (10, nil), (40, .hardLimit)] as [(Int64, BlockStepProblem?)] {
            let athlete = try CoachAthlete(CoachSetup(draftedFrom: minutes))
            XCTAssertNil(try firstProblem(athlete, toThursday))
            XCTAssertEqual(problem(try athlete.facts(), toThursday), reason, "from \(minutes) minutes a week")
        }
    }

    /// Without its runs a block can look empty. Whether it is, only the second check knows.
    func testABlockOfRunsIsNotEmpty() throws {
        let all = [12, 14, 15, 19, 21, 22, 26].map { day -> BlockStep in .takeOut(place(day)) }
        for (minutes, reason) in [(23, nil), (nil, .touchesTraining)] as [(Int64?, BlockStepProblem?)] {
            let athlete = try CoachAthlete(CoachSetup(plannedRun: minutes))
            XCTAssertNil(try firstProblem(athlete, all))
            XCTAssertEqual(problem(try athlete.facts(), all), reason)
        }
    }

    /// A missed session that an approved suggestion planned again counts once (F5-05), and stays one.
    func testASessionThatStandsForAMissedOneStays() throws {
        func madeUp() throws -> CoachAthlete {
            let athlete = try CoachAthlete(CoachSetup(hasRecords: false))
            let nowMs = athlete.nowMs
            let suggestion = try XCTUnwrap(BlockSuggestions.next(try athlete.facts()))
            XCTAssertEqual(suggestion.rule, .missedSession)
            XCTAssertEqual(suggestion.movedTo, CoachAthlete.monday.adding(9), "the missed one of Monday goes to today")
            try athlete.phone.approveSuggestion(suggestion, now: { (ms: nowMs, timeZone: CoachAthlete.utc) })
            return athlete
        }
        /// Core gym sessions of the first two weeks, as the review counts them.
        func planned(_ athlete: CoachAthlete) throws -> Int? {
            try athlete.read(today: 14).review?.sports.first { item -> Bool in item.sport == .gym }?.corePlanned
        }
        let athlete = try madeUp()
        XCTAssertEqual(try planned(athlete), 2)
        let facts = try athlete.facts()
        let steps: [BlockStep] = [
            .move(place(9), toWeekday: 4), .useWorkout(place(9), athlete.quickID), .takeOut(place(9)),
        ]
        for step in steps {
            XCTAssertEqual(problem(facts, [step], version: 2), .makeUpSession, "\(step)")
            XCTAssertNil(try firstProblem(athlete, [step]), "that it stands for another is no fact")
        }
        let draft = try facts.draft([.move(place(12), toWeekday: 4)], of: athlete.blockID, version: 2)
        try athlete.phone.approveBlock(draft, timeZone: CoachAthlete.utc, nowMs: athlete.nowMs)
        XCTAssertEqual(try planned(athlete), 2, "another session can move")

        // Why: moved by hand, the missed one and the new one are two.
        let other = try madeUp()
        var plan = try other.facts().block.plan
        plan.days[11] = plan.days[9]
        plan.days[9] = []
        let moved = BlockDraft(
            blockID: other.blockID, versionID: UUID(), basedOn: 2, effectiveDay: CoachAthlete.monday.adding(9), plan: plan)
        try other.phone.approveBlock(moved, timeZone: CoachAthlete.utc, nowMs: other.nowMs)
        XCTAssertEqual(try planned(other), 3)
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
            let steps: [BlockStep] = [.move(place(12), toWeekday: 4), .useWorkout(place(19), athlete.quickID)]
            let draft = try athlete.facts().draft(steps, of: athlete.blockID, version: 1)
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
        XCTAssertEqual(problem(facts, [.move(place(19), toWeekday: 1)], version: 2), .touchesTraining)
        XCTAssertNil(problem(facts, [.move(place(19), toWeekday: 2)], version: 2), "the day after them")
    }

    /// Runs that Health has not given back yet could be on any day.
    func testNothingChangesWhileRunsAreAwaited() throws {
        let athlete = try CoachAthlete(CoachSetup(runDays: []))
        XCTAssertNil(problem(try athlete.facts(), [.takeOut(place(12))]))
        try athlete.phone.recordHealthRunsConnected(nowMs: athlete.nowMs)
        XCTAssertEqual(problem(try athlete.facts(), [.takeOut(place(12))]), .touchesTraining)
    }
}
