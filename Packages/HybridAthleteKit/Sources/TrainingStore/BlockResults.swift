import Foundation

// F5-01: what of a block was done. Worked out from the stored versions and records on every read, never
// stored: an edited or deleted record changes the result on the next read (B7).
//
// The rules:
// 1. A gym session is done by a finished workout of the same library workout, a run by any run that counts,
//    BJJ by a logged session, in the same week from Monday to Sunday.
// 2. One record fulfils at most one session. The pair with the fewest days between them goes first, then
//    core before optional, then the earlier session, then the earlier record.
// 3. A change to the block never changes the result of the days before it (B6). At each approval after the
//    first, rule 2 is settled with the records that had started by then. The sessions before the change keep
//    what they have; one that had nothing can still be fulfilled, but only by a record that started later.
//    A record that was extra stays extra. One that fulfilled a session the change replaces is free again: it
//    can fulfil a session of the change, and otherwise it is extra.
// 4. What is left over is extra work, never a fault. A session that was missed stays on its day.
// 5. F4-05: if Apple links a run to the plan of one of the sessions it can fulfil by the rules above, that session
//    goes before the nearest day. The link makes no run fit a session: any other link is ignored. An approval or
//    an end is settled with the links stored before it.

public enum BlockSessionState: Equatable, Sendable {
    case done
    /// Today or later.
    case toDo
    /// A core session of a day that is over.
    case missed
    /// An optional session of a day that is over: no miss.
    case leftOut
}

public struct BlockSessionResult: Equatable, Sendable {
    public let session: BlockSession
    public let state: BlockSessionState
    /// What fulfilled it.
    public let record: BlockRecord?
    /// The day of `record`, which can be another day of the week.
    public let recordDay: TrainingDay?
    /// F4-05: its plan in the Workout app. Only for a run.
    public let planID: UUID?
}

public struct BlockDayResult: Equatable, Sendable {
    public let day: TrainingDay
    /// In the order of the day.
    public let sessions: [BlockSessionResult]
    /// Training of this day that no session asked for.
    public let extras: [BlockRecord]
}

public enum BlockResults {
    private struct Slot {
        let day: TrainingDay
        let session: BlockSession
        /// F4-05. Only for a run.
        let planID: UUID?
        /// The index of the record that fulfils it.
        var record: Int?
        /// Only a record that started after this can still fulfil it (rule 3).
        var afterMs = Int64.min
    }

    private struct Pair {
        let days: Int
        let isOptional: Int
        let slot: Int
        let record: Int
        /// 0 when Apple links the record to the slot, otherwise 1 (rule 5).
        let link: Int

        static func precedes(_ one: Pair, _ other: Pair) -> Bool {
            (one.link, one.days, one.isOptional, one.slot, one.record)
                < (other.link, other.days, other.isOptional, other.slot, other.record)
        }
    }

    /// Every day of the block, with each session's state as of `today` and the extra work. `records` may hold
    /// more than the block's weeks. A day after an early end has nothing.
    public static func days(
        _ block: TrainingBlock, records: [BlockRecord], today: TrainingDay, timeZone: TimeZone
    ) -> [BlockDayResult] {
        // Training after an early end is not the block's.
        let ordered = records.filter { record -> Bool in
            TrainingDay(record.startedAtMs, timeZone: timeZone) <= block.lastDay
        }.sorted { one, other -> Bool in
            if one.startedAtMs != other.startedAtMs { return one.startedAtMs < other.startedAtMs }
            return one.id.uuidString < other.id.uuidString
        }
        let recordDays = ordered.map { record -> TrainingDay in TrainingDay(record.startedAtMs, timeZone: timeZone) }

        var slots: [Slot] = []
        var extra = Set<Int>()
        /// The approvals so far.
        var changes = 0
        func change(from firstDay: TrainingDay, atMs: Int64, to days: [[BlockSession]], versionID: UUID?) {
            // Before the first approval there was no block, so nothing was extra.
            if !slots.isEmpty {
                match(&slots, ordered, recordDays, untilMs: atMs, changes: changes, except: extra)
                let used = Set(slots.compactMap { slot -> Int? in slot.record })
                for index in ordered.indices where ordered[index].startedAtMs <= atMs && !used.contains(index) {
                    extra.insert(index)
                }
            }
            changes += 1
            slots.removeAll { slot -> Bool in slot.day >= firstDay }
            for index in slots.indices { slots[index].afterMs = max(slots[index].afterMs, atMs) }
            for (offset, sessions) in days.enumerated() {
                let day = firstDay.adding(offset)
                for (place, session) in sessions.enumerated() {
                    var planID: UUID?
                    if let versionID, session.activity.sport == .running {
                        planID = PlannedRun.planID(versionID: versionID, day: day, place: place)
                    }
                    slots.append(Slot(day: day, session: session, planID: planID))
                }
            }
        }
        for version in block.versions {
            change(from: version.effectiveDay, atMs: version.approvedAtMs, to: version.days, versionID: version.id)
        }
        if let end = block.end { change(from: end.lastDay.adding(1), atMs: end.endedAtMs, to: [], versionID: nil) }
        match(&slots, ordered, recordDays, untilMs: .max, changes: .max, except: extra)

        let used = Set(slots.compactMap { slot -> Int? in slot.record })
        return (0..<(7 * block.weekCount)).map { offset -> BlockDayResult in
            let day = block.startDay.adding(offset)
            let sessions = slots.filter { slot -> Bool in slot.day == day }.map { slot -> BlockSessionResult in
                BlockSessionResult(
                    session: slot.session, state: state(slot, today: today),
                    record: slot.record.map { index -> BlockRecord in ordered[index] },
                    recordDay: slot.record.map { index -> TrainingDay in recordDays[index] }, planID: slot.planID)
            }
            let extras = ordered.indices.filter { index -> Bool in recordDays[index] == day && !used.contains(index) }
            return BlockDayResult(day: day, sessions: sessions, extras: extras.map { index -> BlockRecord in ordered[index] })
        }
    }

    private static func state(_ slot: Slot, today: TrainingDay) -> BlockSessionState {
        if slot.record != nil { return .done }
        if slot.day >= today { return .toDo }
        return slot.session.isCore ? .missed : .leftOut
    }

    /// Gives the open slots the records that are free and started by `untilMs` (rule 2), with the links stored
    /// after at most `changes` approvals (rule 5).
    private static func match(
        _ slots: inout [Slot], _ records: [BlockRecord], _ days: [TrainingDay], untilMs: Int64, changes: Int,
        except extra: Set<Int>
    ) {
        var used = extra.union(slots.compactMap { slot -> Int? in slot.record })
        var pairs: [Pair] = []
        for (place, slot) in slots.enumerated() where slot.record == nil {
            for (index, record) in records.enumerated() where !used.contains(index) {
                var isLinked = false
                if let link = record.plan, link.planID == slot.planID, link.changesBefore <= changes { isLinked = true }
                guard days[index].monday == slot.day.monday, record.startedAtMs <= untilMs,
                      record.startedAtMs > slot.afterMs, fulfils(record, slot.session)
                else { continue }
                pairs.append(Pair(
                    days: abs(days[index].days(since: slot.day)), isOptional: slot.session.isCore ? 0 : 1, slot: place,
                    record: index, link: isLinked ? 0 : 1))
            }
        }
        for pair in pairs.sorted(by: Pair.precedes) {
            guard slots[pair.slot].record == nil, !used.contains(pair.record) else { continue }
            slots[pair.slot].record = pair.record
            used.insert(pair.record)
        }
    }

    private static func fulfils(_ record: BlockRecord, _ session: BlockSession) -> Bool {
        guard record.sport == session.activity.sport else { return false }
        guard let workoutID = session.workoutID else { return true }
        return record.libraryWorkoutID == workoutID
    }
}
