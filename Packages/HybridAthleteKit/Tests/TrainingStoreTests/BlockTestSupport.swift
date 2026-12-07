import Foundation
import GRDB
import XCTest
@testable import TrainingStore

/// Synthetic training blocks for the host tests of F5-01.
enum BlockSample {
    /// Monday 30 November 2026, 00:00 UTC, and its calendar day.
    static let mondayMs: Int64 = 1_795_996_800_000
    static let monday = TrainingDay(number: 20_787)
    static let dayMs: Int64 = 86_400_000
    static let utc = TimeZone(secondsFromGMT: 0)!

    /// Noon UTC, `day` days after the first Monday.
    static func noon(_ day: Int) -> Int64 { mondayMs + Int64(day) * dayMs + dayMs / 2 }

    static func easy(_ minutes: Int64 = 20, isCore: Bool = true) -> BlockSession {
        BlockSession(.run(isLong: false, minutes: minutes), isCore: isCore)
    }

    static func long(_ minutes: Int64 = 40) -> BlockSession { BlockSession(.run(isLong: true, minutes: minutes)) }

    static func bjj(isCore: Bool = true) -> BlockSession {
        BlockSession(.bjj(classMinutes: 60, sparringMinutes: 30), isCore: isCore)
    }

    static func gym(_ workoutID: UUID, isCore: Bool = true) -> BlockSession {
        BlockSession(.gym(workoutID: workoutID), isCore: isCore)
    }

    /// The same week `weeks` times: sessions by weekday, 0 for Monday.
    static func plan(_ week: [Int: [BlockSession]], weeks: Int = 4, start: TrainingDay = monday) -> BlockPlan {
        let days = (0..<(7 * weeks)).map { day -> [BlockSession] in week[day % 7] ?? [] }
        return BlockPlan(
            name: "Block", goal: "Feel good", startDay: start, weekCount: weeks, gymLimits: [Int64](repeating: 60, count: 7),
            efforts: Array(BlockRules.efforts.prefix(weeks)), days: days)
    }

    static func draft(_ plan: BlockPlan, blockID: UUID = UUID(), versionID: UUID = UUID()) -> BlockDraft {
        BlockDraft(blockID: blockID, versionID: versionID, basedOn: 0, effectiveDay: plan.startDay, plan: plan)
    }

    /// A change to the stored block from `day` days after its start.
    static func change(_ block: TrainingBlock, from day: Int, _ edit: (inout BlockPlan) -> Void) -> BlockDraft {
        var plan = block.plan
        edit(&plan)
        return BlockDraft(
            blockID: block.id, versionID: UUID(), basedOn: block.versions.last?.number ?? 0,
            effectiveDay: block.startDay.adding(day), plan: plan)
    }
}

extension AppDatabase {
    /// Approves as of noon UTC, `day` days after the first Monday.
    @discardableResult
    func approve(_ draft: BlockDraft, day: Int = 0) throws -> Bool {
        try approveBlock(draft, timeZone: BlockSample.utc, nowMs: BlockSample.noon(day))
    }

    /// Every stored block, ended ones included.
    func allBlocks() throws -> [TrainingBlock] {
        try dbQueue.read { db -> [TrainingBlock] in try BlockRecords.blocks(db) }
    }

    /// What the screens read at noon UTC, `day` days after the first Monday.
    func readBlocks(day: Int = 0) throws -> BlockStoreRead {
        try trainingBlocks(timeZone: BlockSample.utc, nowMs: BlockSample.noon(day))
    }

    func onlyBlock() throws -> TrainingBlock {
        let blocks = try allBlocks()
        XCTAssertEqual(blocks.count, 1)
        return try XCTUnwrap(blocks.first)
    }
}

/// The hard limit or date problem a command was refused with, or nil.
func blockProblem(_ command: () throws -> Void) -> BlockProblem? {
    do {
        try command()
        return nil
    } catch {
        return error as? BlockProblem
    }
}

/// F5-02, all as of noon UTC, `day` days after the first Monday.
extension AppDatabase {
    func facts(day: Int) throws -> BlockFacts {
        try XCTUnwrap(try blockFacts(timeZone: BlockSample.utc, nowMs: BlockSample.noon(day)), "no active block")
    }

    func suggestion(day: Int) throws -> BlockSuggestion? { BlockSuggestions.next(try facts(day: day)) }

    func mark(_ day: Int, _ mark: BlockDayMark?, on today: Int) throws {
        try markBlockDay(
            BlockSample.monday.adding(day), as: mark, timeZone: BlockSample.utc, nowMs: BlockSample.noon(today))
    }

    @discardableResult
    func approve(_ suggestion: BlockSuggestion, day: Int) throws -> Bool {
        try approveSuggestion(suggestion, now: { (ms: BlockSample.noon(day), timeZone: BlockSample.utc) })
    }

    func trainBJJ(atMs: Int64) throws {
        _ = try logBJJSession(
            UUID(), BJJEntry(startedAtMs: atMs, style: .gi, classMinutes: 60, sparringMinutes: 0), nowMs: atMs + 3_600_000)
    }

    @discardableResult
    func addRun(_ id: UUID = UUID(), atMs: Int64, minutes: Double?) throws -> UUID {
        let run = HealthRunSample(
            healthUUID: id, activity: .running, sourceName: "Source", sourceBundle: "com.example.one", device: nil,
            startedAtMs: atMs, endedAtMs: atMs + 3_600_000, durationSeconds: minutes.map { value -> Double in value * 60 },
            distanceMeters: nil, averageHeartRate: nil, activeEnergyKilocalories: nil, isIndoor: nil)
        try commitHealthRuns(HealthRunPage(added: [run], deleted: [], anchor: Data([1])), nowMs: atMs)
        return run.healthUUID
    }

    /// Runs are connected and were read to the end.
    func readRuns(day: Int) throws {
        try recordHealthRunsConnected(nowMs: BlockSample.noon(day))
        try recordHealthRunImport(nowMs: BlockSample.noon(day))
    }
}

extension WorkoutDetails {
    /// "Day 1", the owner's own, about 28 minutes.
    static func own(_ id: UUID = UUID(), sets: Int64 = 3) -> WorkoutDetails {
        var lines = [WorkoutLine(PlanSample.press), WorkoutLine(PlanSample.squat)]
        for index in lines.indices { lines[index].workingSets = sets }
        return WorkoutDetails(id: id, name: "Day 1", lines: lines)
    }
}

/// Which session a record fulfils.
struct HeldSession: Equatable {
    let day: TrainingDay
    let place: Int
    let session: BlockSession

    static func byRecord(_ results: [BlockDayResult]) -> [UUID: HeldSession] {
        var held: [UUID: HeldSession] = [:]
        for result in results {
            for (place, item) in result.sessions.enumerated() {
                if let record = item.record {
                    held[record.id] = HeldSession(day: result.day, place: place, session: item.session)
                }
            }
        }
        return held
    }
}
