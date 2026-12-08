import Foundation
import XCTest
@testable import TrainingCoach
@testable import TrainingSession
@testable import TrainingStore

/// C8: a tool says what Progress, the training block and the review show. The screens are read through their own reads.
final class CoachToolsTests: XCTestCase {
    private let clock = PhoneClock(timeZone: CoachAthlete.utc)
    private let setups = [
        CoachSetup(), CoachSetup(runDays: []), CoachSetup(runDays: [3, 4, 9]), CoachSetup(isCorrected: true),
        CoachSetup(hasRecords: false), CoachSetup(trainsToday: true), CoachSetup(goal: nil, today: 15),
        CoachSetup(hasPlan: false),
    ]

    private func facts(_ call: CoachCall, _ read: CoachRead, given: [CoachFact] = []) -> [CoachFact] {
        let known = Dictionary(uniqueKeysWithValues: given.map { fact -> (String, CoachFact) in (fact.id, fact) })
        let result = CoachTools.run(call, number: given.isEmpty ? 1 : 2, read: read, given: known)
        XCTAssertTrue(result.isValid)
        return result.facts
    }

    /// The text of the one fact like this; a dash when there is none or it is not known, as on the screens.
    private func text(_ facts: [CoachFact], _ kind: CoachFactKind, _ sport: Sport?, from first: String, about: String? = nil)
        -> String
    {
        let found = facts.filter { fact -> Bool in
            guard fact.kind == kind, fact.sport == sport, fact.subject == about else { return false }
            return fact.period.map { period -> String in BlockText.date(period.first) } == first
        }
        XCTAssertLessThanOrEqual(found.count, 1, "\(kind) \(first)")
        guard let value = found.first?.value, value != .notKnown else { return PhoneText.dash }
        return value.text
    }

    // MARK: Progress

    private func progress(_ athlete: CoachAthlete) throws -> PhoneProgress {
        try XCTUnwrap(PhoneProgress.make(
            try athlete.phone.phoneStoreRead(), runs: PhoneRuns(try athlete.phone.healthRunsRead()),
            bjj: try athlete.phone.bjjSessions(), efforts: try athlete.phone.sessionEfforts(), nowMs: athlete.nowMs,
            clock: clock))
    }

    func testTheSummaryIsWhatProgressShows() throws {
        for setup in setups {
            let athlete = try CoachAthlete(setup)
            let screen = try progress(athlete)
            let all = facts(.getTrainingSummary(weeks: 8), try athlete.read())
            XCTAssertEqual(screen.week.weeks.count, 8)
            for week in screen.week.weeks {
                XCTAssertEqual(text(all, .load, nil, from: week.label), week.load)
                for sport in week.sports {
                    let sessions = text(all, .sessions, sport.sport, from: week.label).split(separator: " ").first ?? ""
                    XCTAssertEqual(String(sessions), sport.sessions, "\(week.label) \(sport.name)")
                    XCTAssertEqual(text(all, .minutes, sport.sport, from: week.label), sport.minutes)
                    XCTAssertEqual(text(all, .load, sport.sport, from: week.label), sport.load)
                }
            }
            let names = all.filter { fact -> Bool in fact.kind == .exercise }.map { fact -> String in fact.value.text }
            XCTAssertEqual(names, screen.lifts.map { lift -> String in lift.title })
        }
    }

    /// Worked out by hand (`CoachSetup`).
    func testTheSummaryByHand() throws {
        let all = facts(.getTrainingSummary(weeks: 2), try CoachAthlete().read())
        func line(_ sport: Sport?, _ first: String) -> [String] {
            [CoachFactKind.sessions, .minutes, .rated, .load].map { kind -> String in text(all, kind, sport, from: first) }
        }
        XCTAssertEqual(line(nil, "30 Nov"), ["3 sessions", "173 min", "3 sessions", "972 AU"])
        XCTAssertEqual(line(nil, "7 Dec"), ["2 sessions", "100 min", "1 session", "280 AU"])
        XCTAssertEqual(line(.gym, "30 Nov"), ["1 session", "50 min", "1 session", "300 AU"])
        XCTAssertEqual(line(.running, "30 Nov"), ["1 session", "33 min", "1 session", "132 AU"])
        XCTAssertEqual(line(.bjj, "7 Dec"), ["1 session", "60 min", "0 sessions", PhoneText.dash])
        // No run this week is no time and no load, and no 0 in their place.
        XCTAssertEqual(line(.running, "7 Dec"), ["0 sessions", PhoneText.dash, PhoneText.dash, PhoneText.dash])
        let load = all.first { fact -> Bool in fact.kind == .load && fact.sport == nil }
        XCTAssertEqual(load?.sources.count, 3, "the three sessions of the first week")
        let others = facts(.getTrainingSummary(weeks: 1), try CoachAthlete(CoachSetup(runDays: [])).read())
        XCTAssertEqual(others.first { fact -> Bool in fact.sport == .running }?.value, .notKnown, "runs are not connected")
    }

    func testAHistoryIsWhatProgressShows() throws {
        for setup in setups where setup.hasPlan {
            let athlete = try CoachAthlete(setup)
            let screen = try progress(athlete)
            let read = try athlete.read()
            let named = facts(.getTrainingSummary(weeks: 12), read).filter { fact -> Bool in fact.kind == .exercise }
            XCTAssertEqual(named.count, setup.hasRecords ? 2 : 0)
            for (name, lift) in zip(named, screen.lifts) {
                let all = facts(.getExerciseHistory(exercise: name.id), read, given: [name])
                XCTAssertEqual(all.first?.value.text, lift.title)
                let sets = all.filter { fact -> Bool in fact.kind == .bestSet }
                XCTAssertEqual(sets.map { fact -> String in fact.value.text }, lift.points.map { point -> String in point.best })
                XCTAssertEqual(
                    sets.map { fact -> String? in fact.period?.text }, lift.points.map { point -> String? in point.day })
                let estimates = all.filter { fact -> Bool in fact.kind == .estimate }
                XCTAssertEqual(
                    estimates.map { fact -> String in "est. 1RM \(fact.value.text)" },
                    lift.points.compactMap { point -> String? in point.estimate })
            }
        }
    }

    func testAnExerciseWithoutHistoryIsNotKnown() throws {
        let read = try CoachAthlete(CoachSetup(hasRecords: false)).read()
        let press = try XCTUnwrap(facts(.getTrainingBlock, read).first { fact -> Bool in fact.value == .text("Press") })
        let all = facts(.getExerciseHistory(exercise: press.id), read, given: [press])
        XCTAssertEqual(all.map { fact -> CoachValue in fact.value }, [.text("Press"), .notKnown])
    }

    // MARK: The training block

    func testTheBlockIsWhatThePlanShows() throws {
        for setup in setups {
            let athlete = try CoachAthlete(setup)
            let read = try athlete.read()
            let all = facts(.getTrainingBlock, read)
            let library = try athlete.phone.planLibrary()
            let stored = try athlete.phone.trainingBlocks(timeZone: CoachAthlete.utc, nowMs: athlete.nowMs)
            guard let screen = PhoneBlock.make(stored, library: library, nowMs: athlete.nowMs, clock: clock) else {
                XCTAssertFalse(setup.hasPlan)
                XCTAssertEqual(all.map { fact -> CoachValue in fact.value }, [.day(read.today), .notKnown])
                continue
            }
            func values(_ kind: CoachFactKind) -> [String] {
                all.filter { fact -> Bool in fact.kind == kind }.map { fact -> String in fact.value.text }
            }
            XCTAssertEqual(values(.blockName), [screen.name])
            XCTAssertEqual(values(.goal), [screen.goal ?? "not known"])
            let weeks = screen.weeks[(screen.currentWeek - 1)...screen.currentWeek]
            XCTAssertEqual(values(.repsInReserve), weeks.map { week -> String in week.effort })

            var shown: [String] = []
            var found: [String] = []
            for day in weeks.flatMap({ week -> [PhoneBlockDay] in week.days }) {
                let states: [PhoneBlockState: String] = [
                    .done: "done", .toDo: "to do", .missed: "missed", .leftOut: "optional, not done", .extra: "extra",
                ]
                for row in day.sessions {
                    let kind = row.sport == .running ? row.title.lowercased() : "\(row.sport == .gym ? "gym" : "BJJ") session"
                    let need = row.isOptional ? "optional" : "core"
                    shown.append("\(day.date) \(need) \(kind) \(states[row.state] ?? "")")
                }
                shown += day.extras.map { row -> String in "\(day.date) \(row.sport.rawValue) extra" }
            }
            for fact in all {
                guard let period = fact.period else { continue }
                let day = BlockText.date(period.first)
                switch fact.kind {
                case .session: found.append("\(day) \(fact.value.text)")
                case .sessionState: found[found.count - 1] += " \(fact.value.text)"
                case .extra: found.append("\(day) \(fact.sport?.rawValue ?? "") extra")
                default: break
                }
            }
            XCTAssertEqual(found, shown)

            for workout in library.workouts {
                let name = workout.details.name
                let minutes = all.first { fact -> Bool in fact.kind == .workoutMinutes && fact.subject == name }
                let row = weeks.flatMap { week -> [PhoneBlockDay] in week.days }
                    .flatMap { day -> [PhoneBlockRow] in day.sessions }.first { row -> Bool in row.title == name }
                XCTAssertNotNil(minutes)
                if let row { XCTAssertEqual("About \(minutes?.value.text ?? "")", row.detail) }
            }
        }
    }

    func testTheGymTimeOfAMarkedDay() throws {
        let read = try CoachAthlete(CoachSetup(marks: [10: .gymTime(30), 11: .cannotTrain, 12: .gymTime(60)])).read()
        let all = facts(.getTrainingBlock, read)
        let limits = all.filter { fact -> Bool in fact.kind == .gymLimit }.prefix(4).map { fact -> String in fact.shown }
        XCTAssertEqual(Array(limits), [
            "45 min (Gym, gym time limit, Wed 9 Dec)", "30 min (Gym, gym time limit, Thu 10 Dec)",
            "45 min (Gym, gym time limit, Fri 11 Dec)", "45 min (Gym, gym time limit, Sat 12 Dec)",
        ])
        let closed = all.filter { fact -> Bool in fact.kind == .cannotTrain }.map { fact -> String in fact.shown }
        XCTAssertEqual(closed, ["yes (cannot train, Fri 11 Dec)"])
    }

    // MARK: The review

    func testTheReviewIsWhatItsScreenShows() throws {
        for today in [9, 15, 28] {
            for days in [[], [3], [3, 4]] {
                let athlete = try CoachAthlete(CoachSetup(runDays: days, today: today))
                let all = facts(.getBlockReview, try athlete.read())
                let stored = try athlete.phone.blockReview(athlete.blockID)
                let screen = try XCTUnwrap(PhoneReview.make(stored, nowMs: athlete.nowMs, clock: clock))
                XCTAssertEqual(all.first?.value.text, screen.name)
                XCTAssertEqual(all.first?.period?.text, screen.dates)
                for sport in screen.sports {
                    XCTAssertEqual(text(all, .coreDone, sport.sport, from: "30 Nov"), sport.core)
                }
                for lift in screen.lifts.prefix(PhoneReview.shownLifts) {
                    let sets = [CoachFactKind.firstSet, .lastSet].map { kind -> String in
                        text(all, kind, .gym, from: "30 Nov", about: lift.title)
                    }
                    XCTAssertEqual(sets.joined(separator: " → "), lift.sets)
                    XCTAssertEqual(text(all, .liftChange, .gym, from: "30 Nov", about: lift.title), lift.changeText)
                }
                XCTAssertEqual(screen.lifts.count, today == 9 ? 0 : 2)
                let planned = all.filter { fact -> Bool in fact.kind == .plannedRunMinutes }
                XCTAssertEqual(planned.count, screen.running?.weeks.count ?? 0)
                for (fact, week) in zip(planned, screen.running?.weeks ?? []) {
                    XCTAssertEqual(fact.value, .minutes(week.planned))
                    let run = all.first { item -> Bool in item.kind == .runMinutes && item.period == fact.period }
                    XCTAssertEqual(run?.value, week.minutes.map { minutes -> CoachValue in .minutes(minutes) })
                }
                if screen.runsAreUnknown {
                    let run = all.first { fact -> Bool in fact.kind == .runMinutes }
                    XCTAssertEqual(run?.value, .notKnown, "never 0")
                }
            }
        }
    }

    func testTheReviewByHand() throws {
        let all = facts(.getBlockReview, try CoachAthlete(CoachSetup(today: 14)).read())
        let shown = all.map { fact -> String in fact.shown }
        let expected = [
            "2 of 2 (Gym, core sessions done, 30 Nov – 13 Dec)", "1 of 2 (Running, core sessions done, 30 Nov – 13 Dec)",
            "28 kg each × 8 (Press, Gym, first best set, 30 Nov – 13 Dec)",
            "30 kg each × 8 (Press, Gym, last best set, 30 Nov – 13 Dec)", "up (Squat, Gym, change, 30 Nov – 13 Dec)",
            "33 min (Running, longest run, 30 Nov – 13 Dec)", "0 min (Running, running, 7 Dec – 13 Dec)",
        ]
        for line in expected { XCTAssertTrue(shown.contains(line), line) }
        let before = facts(.getBlockReview, try CoachAthlete(CoachSetup(hasRecords: false, today: 5)).read())
        XCTAssertEqual(before.map { fact -> CoachValue in fact.value }, [.notKnown], "no whole week is over")
    }

    // MARK: Exercises and time

    func testTheOptionsAreThoseOfTheWatch() throws {
        let athlete = try CoachAthlete()
        let gym = UUID()
        try athlete.phone.saveGym(id: gym, name: "Gym")
        try athlete.phone.setConfirmed(gymID: gym, exerciseID: "incline", atMs: 5)
        let read = try athlete.read()
        let press = try XCTUnwrap(facts(.getTrainingBlock, read).first { fact -> Bool in fact.value == .text("Press") })
        let all = facts(.getEquipmentOptions(exercise: press.id), read, given: [press])
        XCTAssertEqual(all.map { fact -> String in fact.shown }, [
            "Press", "1 exercise (Press, alternatives)", "Incline", "yes (Incline, checked at the gym)",
        ])
        guard case .phone(let state) = try PlanStateWire.decode(try XCTUnwrap(try athlete.phone.planState())) else {
            return XCTFail("not a phone's state")
        }
        XCTAssertEqual(
            state.plan.alternatives?.first { item -> Bool in item.exerciseID == "press" }?.options, read.alternatives["press"])
    }

    /// The limit is in seconds, as in the block: 2,175 s fit in 37 minutes and not in 36.
    func testAWorkoutFitsAsInTheBlock() throws {
        let read = try CoachAthlete().read()
        let short = try XCTUnwrap(facts(.getTrainingBlock, read).first { fact -> Bool in fact.value == .text("Short") })
        let cases: [(Int64, Bool)] = [(36, false), (37, true), (300, true)]
        for (minutes, fits) in cases {
            let all = facts(.checkSessionFits(workout: short.id, minutes: minutes), read, given: [short])
            XCTAssertEqual(all.last?.value, .yesNo(fits))
        }
        for minutes: Int64 in [0, -5, 301, Int64.max] {
            let call = CoachCall.checkSessionFits(workout: short.id, minutes: minutes)
            XCTAssertFalse(CoachTools.run(call, number: 2, read: read, given: [short.id: short]).isValid)
        }
    }

    func testEveryToolHasABound() throws {
        let athlete = try CoachAthlete()
        try athlete.phone.saveWorkout(WorkoutDetails(name: "Not finished"), nowMs: 30)
        for index in 0..<18 {
            let details = WorkoutDetails(name: "More \(index)", lines: [
                WorkoutLine(exerciseID: "press", repTargetLow: 5, repTargetHigh: 8, restSeconds: 90),
            ])
            try athlete.phone.saveWorkout(details, nowMs: 30)
        }
        let read = try athlete.read()
        let block = facts(.getTrainingBlock, read)
        let names = block.filter { fact -> Bool in fact.kind == .workout }.map { fact -> String in fact.value.text }
        XCTAssertEqual(names.count, 20)
        XCTAssertFalse(names.contains("Not finished"))
        XCTAssertEqual(names.first, "Short", "the used ones first")
        for weeks in [0, 13, -1] {
            let result = CoachTools.run(.getTrainingSummary(weeks: weeks), number: 1, read: read, given: [:])
            XCTAssertFalse(result.isValid)
            XCTAssertEqual(result.facts, [])
        }
        let ids = block.map { fact -> String in fact.id }
        XCTAssertEqual(Set(ids).count, ids.count)
    }
}
