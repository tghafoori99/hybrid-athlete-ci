import Foundation
import XCTest
@testable import TrainingSession
@testable import TrainingStore

/// F4-03: the Log BJJ sheet, History with BJJ and the session screen, as values.
final class PhoneBJJTests: XCTestCase {
    private let utc = PhoneClock(timeZone: TimeZone(identifier: "UTC")!)
    /// Wednesday 2 December 2026, 12:02:00 UTC.
    private let noon: Int64 = 1_796_212_920_000
    private let minute: Int64 = 60_000
    private let day: Int64 = 86_400_000

    /// A draft as the owner fills it in: 45 + 30 minutes, effort 7.
    private func filled(nowMs: Int64? = nil) -> BJJDraft {
        var draft = BJJDraft(nowMs: nowMs ?? noon)
        draft.classText = "45"
        draft.sparringText = "30"
        draft.tapEffort(7)
        return draft
    }

    // MARK: J1. Nothing before Save, one session per sheet

    func testNothingIsStoredUntilSaveAndADoubleTapStoresOneSession() throws {
        let folder = try StoreFolder()
        let phone = try folder.open("phone", .phone)
        let draft = filled(nowMs: noon + 12_345)
        XCTAssertEqual(try phone.bjjSessions(), [])
        // The second tap comes later, also in a later minute.
        for laterMs in [Int64(12_345), 12_700, 90_000] {
            XCTAssertEqual(draft.save(to: phone, nowMs: noon + laterMs), .saved)
        }
        let sessions = try phone.bjjSessions()
        XCTAssertEqual(sessions.map(\.sessionID), [draft.sessionID])
        XCTAssertEqual(sessions.first?.earlier, [])
        XCTAssertEqual(sessions.first?.entry, BJJEntry(
            startedAtMs: noon - 75 * minute, style: .noGi, classMinutes: 45, sparringMinutes: 30, effort: 7))
        XCTAssertNotEqual(BJJDraft(nowMs: noon).sessionID, BJJDraft(nowMs: noon).sessionID)
    }

    func testTheStartFollowsTheMinutesUntilItIsChosen() {
        var draft = BJJDraft(nowMs: noon + 5_000)
        XCTAssertEqual(draft.startedAtMs, noon, "whole minutes, as the picker shows them")
        XCTAssertEqual(draft.totalText, "–")
        draft.classText = "60"
        XCTAssertEqual(draft.startedAtMs, noon - 60 * minute)
        draft.sparringText = "15"
        XCTAssertEqual(draft.startedAtMs, noon - 75 * minute)
        XCTAssertEqual(draft.totalText, "75 min")
        // The picker handing back what it shows is no choice.
        let shown = draft.startDate
        draft.startDate = shown
        draft.sparringText = "20"
        XCTAssertEqual(draft.startedAtMs, noon - 80 * minute)
        draft.startDate = Date(timeIntervalSince1970: Double(noon - day) / 1000)
        draft.sparringText = ""
        XCTAssertEqual(draft.startedAtMs, noon - day, "a chosen start stays")
        XCTAssertEqual(draft.totalText, "60 min")
    }

    // MARK: J2. What was not given stays missing

    func testAnswersLeftEmptyAreNotStoredAndAreDashes() throws {
        let folder = try StoreFolder()
        let phone = try folder.open("phone", .phone)
        var draft = BJJDraft(nowMs: noon)
        XCTAssertEqual(draft.style, .noGi)
        XCTAssertNil(draft.effort)
        XCTAssertNil(draft.soreness)
        draft.classText = "60"
        draft.tapEffort(6)
        draft.tapEffort(6)
        XCTAssertNil(draft.effort, "a second tap clears it")
        XCTAssertEqual(draft.save(to: phone, nowMs: noon), .saved)
        let session = try XCTUnwrap(try phone.bjjSessions().first)
        XCTAssertNil(session.entry.effort)
        XCTAssertNil(session.entry.soreness)
        XCTAssertNil(session.entry.notes)
        let detail = PhoneBJJDetail.make(session, clock: utc)
        XCTAssertEqual(detail.main.map(\.value), ["60 min", "–", "–"])
        XCTAssertEqual(detail.soreness, "–")
        XCTAssertNil(detail.notes)
        let row = PhoneBJJRow.make(session, clock: utc)
        XCTAssertEqual(row.subtitle, "Wed 2 Dec · 60 min · effort –")
        XCTAssertEqual(row.accessibilityText, "No-Gi BJJ, Wed 2 Dec · 60 min, no effort given")
    }

    // MARK: J3. Edit

    func testAnEditChangesTheScreensAndKeepsTheEarlierValues() throws {
        let folder = try StoreFolder()
        let phone = try folder.open("phone", .phone)
        var draft = filled()
        draft.soreness = .light
        draft.notes = "half guard"
        XCTAssertEqual(draft.save(to: phone, nowMs: noon), .saved)
        let first = try XCTUnwrap(try phone.bjjSessions().first)
        let untouched = BJJDraft(editing: first)
        XCTAssertTrue(untouched.isEdit)
        XCTAssertEqual(untouched.save(to: phone, nowMs: noon + day), .saved)
        XCTAssertEqual(try phone.bjjSessions(), [first], "an edit without a change adds no version")

        var edit = untouched
        edit.style = .gi
        edit.classText = "60"
        edit.sparringText = ""
        edit.tapEffort(5)
        edit.soreness = nil
        edit.notes = ""
        for _ in 1...2 { XCTAssertEqual(edit.save(to: phone, nowMs: noon + day), .saved) }
        let session = try XCTUnwrap(try phone.bjjSessions().first)
        XCTAssertEqual(session.current.revision, 2, "a double tap adds one version")
        XCTAssertEqual(session.entry.startedAtMs, noon - 75 * minute, "the start stays")
        let detail = PhoneBJJDetail.make(session, clock: utc)
        XCTAssertEqual(detail.title, "Gi BJJ")
        XCTAssertEqual(detail.chip, "Wed 2 Dec · 10:47")
        XCTAssertEqual(detail.main.map(\.value), ["60 min", "5", "300 AU"])
        XCTAssertEqual(detail.parts.map(\.value), ["60 min", "0 min"])
        XCTAssertNil(detail.notes)
        XCTAssertEqual(detail.earlier, [PhoneLine(
            title: "Saved Wed 2 Dec, 12:02",
            detail: "Wed 2 Dec, 10:47 · No-Gi · class 45 · sparring 30 · effort 7 · soreness light · half guard")])
    }

    func testAStaleEditSaysTheSessionChangedAndKeepsWhatWasTyped() throws {
        let folder = try StoreFolder()
        let phone = try folder.open("phone", .phone)
        XCTAssertEqual(filled().save(to: phone, nowMs: noon), .saved)
        let first = try XCTUnwrap(try phone.bjjSessions().first)
        var stale = BJJDraft(editing: first)
        stale.notes = "typed meanwhile"
        var newer = BJJDraft(editing: first)
        newer.tapEffort(5)
        XCTAssertEqual(newer.save(to: phone, nowMs: noon), .saved)
        let before = try phone.bjjSessions()
        for _ in 1...2 {
            XCTAssertEqual(stale.save(to: phone, nowMs: noon), .refused("The session changed. Open it again."))
        }
        XCTAssertEqual(stale.notes, "typed meanwhile")
        XCTAssertEqual(try phone.bjjSessions(), before)

        // Opened again, it can be saved; and once deleted, an open edit is refused in the same words.
        var again = BJJDraft(editing: try XCTUnwrap(before.first))
        again.notes = stale.notes
        XCTAssertEqual(again.save(to: phone, nowMs: noon), .saved)
        let last = try XCTUnwrap(try phone.bjjSessions().first)
        var late = BJJDraft(editing: last)
        late.tapEffort(1)
        XCTAssertEqual(BJJDeletion(last).confirm(on: phone, nowMs: noon), .deleted)
        XCTAssertEqual(late.save(to: phone, nowMs: noon), .refused("The session changed. Open it again."))
        XCTAssertEqual(try phone.bjjSessions(), [])
    }

    func testADeleteIsForTheVersionOnScreenWhenItWasAsked() throws {
        let folder = try StoreFolder()
        let fault = Fault(on: false)
        let phone = try folder.failingBeforeCommit("phone", .phone, command: "deleteBJJSession", fault: fault)
        XCTAssertEqual(filled().save(to: phone, nowMs: noon), .saved)
        let first = try XCTUnwrap(try phone.bjjSessions().first)
        let question = BJJDeletion(first)
        var edit = BJJDraft(editing: first)
        edit.tapEffort(5)
        XCTAssertEqual(edit.save(to: phone, nowMs: noon), .saved)
        let changed = try phone.bjjSessions()
        XCTAssertEqual(question.confirm(on: phone, nowMs: noon), .refused("The session changed. Not deleted."))
        XCTAssertEqual(try phone.bjjSessions(), changed, "a stale delete changes nothing")

        let askedAgain = BJJDeletion(try XCTUnwrap(changed.first))
        fault.set(true)
        XCTAssertEqual(askedAgain.confirm(on: phone, nowMs: noon), .refused("Not deleted. Try again."))
        XCTAssertEqual(askedAgain.confirm(on: nil, nowMs: noon), .refused("Not deleted. Try again."))
        XCTAssertEqual(try phone.bjjSessions(), changed)
        fault.set(false)
        for _ in 1...2 { XCTAssertEqual(askedAgain.confirm(on: phone, nowMs: noon), .deleted) }
        XCTAssertEqual(try phone.bjjSessions(), [])
    }

    func testAFailedReadIsNotAMissingSession() throws {
        let folder = try StoreFolder()
        let phone = try folder.open("phone", .phone)
        let draft = filled()
        XCTAssertEqual(draft.save(to: phone, nowMs: noon), .saved)
        let sessions = try phone.bjjSessions()
        let session = try XCTUnwrap(sessions.first)
        XCTAssertEqual(PhoneBJJScreen.make(draft.sessionID, sessions: sessions), .session(session))
        XCTAssertEqual(PhoneBJJScreen.make(draft.sessionID, sessions: nil), .couldNotRead)
        XCTAssertEqual(PhoneBJJScreen.make(draft.sessionID, sessions: []), .notOnThisPhone)
    }

    // MARK: J4. Refused input

    func testInvalidInputIsRefusedWithAShortReasonAndStoresNothing() throws {
        let folder = try StoreFolder()
        let phone = try folder.open("phone", .phone)
        func refused(_ change: (inout BJJDraft) -> Void) -> BJJSaveOutcome {
            var draft = filled()
            change(&draft)
            return draft.save(to: phone, nowMs: noon)
        }
        let empty = refused { draft in
            draft.classText = ""
            draft.sparringText = " "
        }
        XCTAssertEqual(empty, .refused("Add minutes."))
        XCTAssertEqual(refused { draft in draft.classText = "-5" }, .refused("Minutes cannot be negative."))
        XCTAssertEqual(refused { draft in draft.classText = "271" }, .refused("At most 300 minutes."))
        XCTAssertEqual(refused { draft in draft.classText = "\(Int64.max)" }, .refused("At most 300 minutes."))
        XCTAssertEqual(refused { draft in draft.sparringText = "12.5" }, .refused("Use whole minutes."))
        XCTAssertEqual(refused { draft in draft.effort = 11 }, .refused("Effort is 1 to 10."))
        XCTAssertEqual(
            refused { draft in draft.startDate = Date(timeIntervalSince1970: Double(noon + minute) / 1000) },
            .refused("The start is in the future."))
        XCTAssertEqual(try phone.bjjSessions(), [])
        XCTAssertEqual(filled().save(to: nil, nowMs: noon), .refused("Not saved. Try again."))
    }

    /// UI2-3: − and + on minutes no part can have leave them exactly as typed, and Save refuses them through the
    /// same check as before, with the same reason.
    func testMinusAndPlusOnMinutesNoPartCanHaveLeaveThemForSaveToRefuse() throws {
        let folder = try StoreFolder()
        let phone = try folder.open("phone", .phone)
        let cases: [(typed: String, reason: String)] = [
            ("\(Int64.max)", "At most 300 minutes."),
            ("600", "At most 300 minutes."),
            ("301", "At most 300 minutes."),
            ("forty", "Use whole minutes."),
            ("12.5", "Use whole minutes."),
            ("-5", "Minutes cannot be negative."),
        ]
        for (typed, reason) in cases {
            for part in [BJJPart.lesson, BJJPart.sparring] {
                for up in [false, true] {
                    var draft = filled()
                    if part == .lesson { draft.classText = typed } else { draft.sparringText = typed }
                    draft.step(part, up: up)
                    draft.step(part, up: up)
                    XCTAssertEqual(draft.text(part), typed, "\(typed), \(part), up \(up)")
                    XCTAssertNil(draft.totalMinutes, "\(typed), \(part), up \(up)")
                    XCTAssertEqual(draft.save(to: phone, nowMs: noon), .refused(reason), "\(typed), \(part), up \(up)")
                }
            }
        }
        // Each part may step on its own, yet class and sparring together still cannot pass 300.
        var draft = filled()
        draft.classText = "200"
        draft.sparringText = "100"
        draft.step(.sparring, up: true)
        XCTAssertEqual(draft.sparringText, "105")
        XCTAssertEqual(draft.classText, "200")
        XCTAssertNil(draft.totalMinutes, "200 + 105 = 305")
        XCTAssertEqual(draft.save(to: phone, nowMs: noon), .refused("At most 300 minutes."))
        draft.step(.lesson, up: false)
        XCTAssertEqual(draft.classText, "195")
        // 195 + 105 = 300.
        XCTAssertEqual(draft.totalMinutes, Int64(300))
        XCTAssertEqual(try phone.bjjSessions(), [])
    }

    // MARK: J6. A failed save never quotes the notes

    func testAFailedSaveSaysSoInFixedWordsAndCanBeTriedAgain() throws {
        let folder = try StoreFolder()
        let fault = Fault(on: true)
        let phone = try folder.failingBeforeCommit("phone", .phone, command: "logBJJSession", fault: fault)
        var draft = filled()
        draft.notes = "SYNTHETIC-NOTE-7431"
        XCTAssertEqual(draft.save(to: phone, nowMs: noon), .refused("Not saved. Try again."))
        XCTAssertEqual(try phone.bjjSessions(), [])
        fault.set(false)
        XCTAssertEqual(draft.save(to: phone, nowMs: noon), .saved)
        XCTAssertEqual(try phone.bjjSessions().count, 1)
    }

    // MARK: History, and J5

    /// The list is grouped by the time it is given: on Monday, Sunday's session is last week's.
    func testOnMondaySundaysSessionIsInLastWeek() throws {
        let folder = try StoreFolder()
        let phone = try folder.open("phone", .phone)
        // Sunday 6 December and Monday 7 December 2026, 12:02.
        let sunday = noon + 4 * day
        let monday = noon + 5 * day
        XCTAssertEqual(filled(nowMs: sunday).save(to: phone, nowMs: sunday), .saved)
        XCTAssertEqual(filled(nowMs: monday).save(to: phone, nowMs: monday), .saved)
        let read = try phone.phoneStoreRead()
        let sessions = try phone.bjjSessions()
        let history = PhoneHistoryItems.make(read, runs: nil, bjj: sessions, filter: .bjj, nowMs: monday, clock: utc)
        XCTAssertEqual(history.sections.map(\.title), ["This week", "Last week"])
        XCTAssertEqual(history.sections.map(\.items.count), [1, 1])
    }

    func testHistoryMixesAndFiltersBJJAndLeavesWorkoutsAndRunsAsTheyWere() throws {
        let folder = try StoreFolder()
        let watch = try folder.open("watch", .watch)
        let phone = try folder.open("phone", .phone)
        let plan = try watch.seedSyntheticPlan(token: UUID(), plan: .gymA)
        let started = try watch.startWorkout(token: UUID(), plannedSessionID: plan.plannedSessionID, nowMs: noon - day)
        _ = try watch.finishWorkout(token: UUID(), workoutID: started.workoutID, nowMs: noon - day + 30 * minute)
        for operation in try watch.pendingOperations().map(\.operation) { _ = try phone.ingest(operation, nowMs: noon) }
        let run = HealthRunSample(
            healthUUID: UUID(), activity: .running, sourceName: "Runner", sourceBundle: "com.example.runner", device: nil,
            startedAtMs: noon - 2 * day, endedAtMs: noon - 2 * day + 30 * minute, durationSeconds: 1_661,
            distanceMeters: 5_012, averageHeartRate: nil, activeEnergyKilocalories: nil, isIndoor: nil)
        try phone.commitHealthRuns(HealthRunPage(added: [run], deleted: [], anchor: Data([1])), nowMs: noon)
        let read = try phone.phoneStoreRead()
        let runs = PhoneRuns(try phone.healthRunsRead())
        func make(_ filter: PhoneHistoryFilter, _ bjj: [BJJSession]?) -> PhoneHistoryItems {
            PhoneHistoryItems.make(read, runs: runs, bjj: bjj, filter: filter, nowMs: noon, clock: utc)
        }
        func ids(_ history: PhoneHistoryItems) -> [UUID] { history.sections.flatMap(\.items).map(\.id) }
        let without = PhoneHistoryFilter.allCases.map { filter -> PhoneHistoryItems in make(filter, []) }
        XCTAssertEqual(ids(without[0]), [started.workoutID, run.healthUUID])
        XCTAssertEqual(make(.bjj, []).emptyTitle, "No BJJ yet")
        XCTAssertTrue(make(.bjj, []).isEmpty)
        XCTAssertFalse(make(.bjj, []).offersConnect)

        // Today, between the workout and the run, and the week before.
        var drafts: [BJJDraft] = []
        for nowMs in [noon, noon - day - 60 * minute, noon - 8 * day] {
            let draft = filled(nowMs: nowMs)
            XCTAssertEqual(draft.save(to: phone, nowMs: noon), .saved)
            drafts.append(draft)
        }
        let sessions = try phone.bjjSessions()
        let bjjIDs = drafts.map(\.sessionID)
        let all = make(.all, sessions)
        XCTAssertEqual(all.sections.map(\.title), ["This week", "Last week"])
        XCTAssertEqual(ids(all), [bjjIDs[0], started.workoutID, bjjIDs[1], run.healthUUID, bjjIDs[2]])
        XCTAssertEqual(ids(make(.bjj, sessions)), bjjIDs)
        XCTAssertEqual(make(.strength, sessions), make(.strength, []))
        XCTAssertEqual(make(.runs, sessions), make(.runs, []))
        XCTAssertEqual(make(.all, nil), make(.all, []), "BJJ that cannot be read hides nothing else")
        guard case .bjj(let row)? = all.sections.first?.items.first else { return XCTFail("no BJJ row") }
        XCTAssertEqual(row.title, "No-Gi BJJ")
        XCTAssertEqual(row.subtitle, "Wed 2 Dec · 75 min · effort 7")

        // Deleted: out of the list at once, and every list is what it was before.
        for session in sessions { XCTAssertEqual(BJJDeletion(session).confirm(on: phone, nowMs: noon), .deleted) }
        XCTAssertEqual(try phone.phoneStoreRead(), read)
        XCTAssertEqual(PhoneRuns(try phone.healthRunsRead()), runs)
        let left = try phone.bjjSessions()
        XCTAssertEqual(PhoneHistoryFilter.allCases.map { filter -> PhoneHistoryItems in make(filter, left) }, without)
    }
}
