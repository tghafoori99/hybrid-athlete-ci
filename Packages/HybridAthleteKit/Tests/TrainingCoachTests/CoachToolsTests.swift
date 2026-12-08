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
                for sport in week.sports where sport.sport != .running {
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
        func line(_ sport: Sport, _ first: String) -> [String] {
            [CoachFactKind.sessions, .minutes, .rated, .load].map { kind -> String in text(all, kind, sport, from: first) }
        }
        XCTAssertEqual(line(.gym, "30 Nov"), ["1 session", "50 min", "1 session", "300 AU"])
        XCTAssertEqual(line(.bjj, "30 Nov"), ["1 session", "90 min", "1 session", "540 AU"])
        XCTAssertEqual(line(.bjj, "7 Dec"), ["1 session", "60 min", "0 sessions", PhoneText.dash])
        let load = all.first { fact -> Bool in fact.kind == .load && fact.sport == .gym }
        XCTAssertEqual(load?.sources.count, 1, "the workout of the first week")
        // No session is no time and no load, and no 0 in their place.
        let before = facts(.getTrainingSummary(weeks: 3), try CoachAthlete().read())
        let values = [CoachFactKind.sessions, .minutes, .rated, .load].map { kind -> String in
            text(before, kind, .gym, from: "23 Nov")
        }
        XCTAssertEqual(values, ["0 sessions", PhoneText.dash, PhoneText.dash, PhoneText.dash])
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

    // MARK: Names

    /// Two exercises with one name: Progress's titles, and each its own history.
    func testTheSameNameOnOtherEquipment() throws {
        let athlete = try CoachAthlete(CoachSetup(squat: "Press"))
        let read = try athlete.read()
        let titles = try progress(athlete).lifts.map { lift -> String in lift.title }
        XCTAssertEqual(Set(titles).count, 2)
        for tool in [CoachCall.getTrainingSummary(weeks: 2), .getTrainingBlock] {
            let named = facts(tool, read).filter { fact -> Bool in
                fact.kind == .exercise && fact.value.text.hasPrefix("Press")
            }
            XCTAssertEqual(Set(named.map { fact -> String in fact.value.text }), Set(titles))
            for fact in named {
                let all = facts(.getExerciseHistory(exercise: fact.id), read, given: [fact])
                XCTAssertEqual(all.first?.value, fact.value)
                let sets = all.filter { item -> Bool in item.kind == .bestSet }.map { item -> String in item.value.text }
                let isSquat = fact.value.text.hasSuffix(PhoneWords.equipmentName("barbell"))
                XCTAssertEqual(sets, isSquat ? ["60 kg × 5", "60 kg × 6"] : ["28 kg each × 8", "30 kg each × 8"])
            }
        }
    }

    private func nameFact(_ text: String, _ lift: LiftID) -> CoachFact {
        var sheet = CoachSheet(call: 1)
        return sheet.add(.exercise, .text(text), [.logged, .words], link: .lift(lift))
    }

    /// The library's exercise is on dumbbells. Its sets and its alternatives are not those of one on a barbell.
    func testAnExerciseOnOtherEquipmentIsAnother() throws {
        let read = try CoachAthlete().read()
        let press = try XCTUnwrap(read.library.exercise("press")).details
        let own = nameFact("Press", LiftID(press))
        let other = nameFact("Press", LiftID(
            exerciseKey: "press", equipmentKey: "barbell", loadConvention: .barTotal, implementCount: 1))
        XCTAssertEqual(facts(.getExerciseHistory(exercise: own.id), read, given: [own]).count, 6)
        XCTAssertEqual(facts(.getExerciseHistory(exercise: other.id), read, given: [other]).last?.value, .notKnown)
        XCTAssertEqual(facts(.getEquipmentOptions(exercise: own.id), read, given: [own]).count, 4)
        let options = facts(.getEquipmentOptions(exercise: other.id), read, given: [other])
        XCTAssertEqual(options.map { fact -> CoachValue in fact.value }, [.text("Press"), .notKnown])
    }

    /// The key of an exercise can be a record's ID. Without a name it is not used as one.
    func testAnExerciseWithoutANameGetsNoKey() throws {
        let key = "0c8f2a5e-key"
        let workoutID = UUID()
        let startMs = CoachAthlete.noon(8)
        var summaries: [ExerciseSummary] = []
        var performed: [PhoneExerciseRead] = []
        for number: Int64 in [1, 2] {
            let id = UUID()
            let set = SummarySet(
                attemptID: UUID(), occurrenceID: UUID(), ordinal: 1, number: 1, isExtra: false, revision: 1,
                weightGrams: 40_000, reps: 5, rir: nil)
            summaries.append(ExerciseSummary(
                performedExerciseID: id, exerciseKey: "\(key)-\(number)", loadConvention: .barTotal, implementCount: 1,
                plannedSetCount: 1, sets: [set], loggedPlannedSetCount: 1, extraSets: [], warmups: [], totalReps: 5,
                volumeGramReps: nil, isComplete: true, methodID: "", dataRevision: 1, progression: ""))
            performed.append(PhoneExerciseRead(
                performedExerciseID: id, exerciseKey: "\(key)-\(number)", equipmentKey: "\(key)-equipment",
                loadConvention: .barTotal, implementCount: 1, slots: [], lastWorkingSetAtMs: startMs))
        }
        let workout = PhoneWorkoutRead(
            workoutID: workoutID, planName: nil, startedAtMs: startMs, finishedAtMs: startMs + 60 * CoachAthlete.minuteMs,
            summary: WorkoutSummary(
                workoutID: workoutID, status: .finished, dataRevision: 1, exercises: summaries, totalReps: 10,
                volumeGramReps: nil, isComplete: true),
            exercises: performed, lastUpdatedAtMs: nil, missingCount: 0, deferredCount: 0, refusedCount: 0)
        let stored = try CoachAthlete().read()
        let read = CoachRead(
            nowMs: stored.nowMs, today: stored.today, timeZone: stored.timeZone, token: stored.token,
            library: stored.library, alternatives: stored.alternatives, block: stored.block, review: stored.review,
            workouts: [workout] + stored.workouts, efforts: stored.efforts, bjj: stored.bjj)
        let all = facts(.getTrainingSummary(weeks: 2), read)
        let named = try XCTUnwrap(all.first { fact -> Bool in fact.kind == .exercise })
        XCTAssertEqual(named.value, .text("Unnamed exercise"))
        let history = facts(.getExerciseHistory(exercise: named.id), read, given: [named])
        XCTAssertEqual(history.last { fact -> Bool in fact.kind == .bestSet }?.value.text, "40 kg × 5")
        let options = facts(.getEquipmentOptions(exercise: named.id), read, given: [named])
        for fact in all + history + options { XCTAssertFalse(fact.shown.contains(key), fact.shown) }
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
                for row in day.sessions where row.sport != .running {
                    let kind = "\(row.sport == .gym ? "gym" : "BJJ") session"
                    let need = row.isOptional ? "optional" : "core"
                    shown.append("\(day.date) \(need) \(kind) \(states[row.state] ?? "")")
                }
                shown += day.extras.filter { row -> Bool in row.sport != .running }
                    .map { row -> String in "\(day.date) \(row.sport.rawValue) extra" }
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
                for sport in screen.sports where sport.sport != .running {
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
                XCTAssertFalse(all.contains { fact -> Bool in fact.sport == .running })
            }
        }
    }

    func testTheReviewByHand() throws {
        let all = facts(.getBlockReview, try CoachAthlete(CoachSetup(today: 14)).read())
        let shown = all.map { fact -> String in fact.shown }
        let expected = [
            "2 of 2 (Gym, core sessions done, 30 Nov – 13 Dec)", "2 of 2 (BJJ, core sessions done, 30 Nov – 13 Dec)",
            "28 kg each × 8 (Press, Gym, first best set, 30 Nov – 13 Dec)",
            "30 kg each × 8 (Press, Gym, last best set, 30 Nov – 13 Dec)", "up (Squat, Gym, change, 30 Nov – 13 Dec)",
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
            XCTAssertEqual(all.last?.value, .fits(fits, minutes: minutes))
            XCTAssertEqual(all.last?.shown, "\(fits ? "yes, in" : "no, not in") \(minutes) min (Short, Gym, fits)")
        }
        for minutes: Int64 in [0, -5, 301, Int64.max] {
            let call = CoachCall.checkSessionFits(workout: short.id, minutes: minutes)
            XCTAssertFalse(CoachTools.run(call, number: 2, read: read, given: [short.id: short]).isValid)
        }
    }

    /// A fact says its subject, its measure and its period, so it cannot pass for the answer to another question.
    func testAFactSaysWhatItIs() throws {
        let read = try CoachAthlete().read()
        let press = try XCTUnwrap(facts(.getTrainingSummary(weeks: 2), read).first { fact -> Bool in fact.value == .text("Press") })
        let shown = (facts(.getTrainingBlock, read) + facts(.getExerciseHistory(exercise: press.id), read, given: [press]))
            .map { fact -> String in fact.shown }
        for line in [
            "Wed 9 Dec (today)", "Feel good (Block, goal, 30 Nov – 27 Dec)", "current (block version, 30 Nov – 27 Dec)",
            "core gym session (Short, Gym, session, Mon 14 Dec)", "done (Short, Gym, session state, Mon 7 Dec)",
            "90 min (BJJ, planned time, Tue 15 Dec)", "2 workouts (Press, Gym, workouts, 30 Nov – 7 Dec)",
        ] {
            XCTAssertTrue(shown.contains(line), line)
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
