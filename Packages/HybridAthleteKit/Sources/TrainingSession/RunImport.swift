import Foundation
import TrainingStore

// F4-01: reading runs from Health. When to ask, how far to read, what an empty answer means and what
// to do when Health refuses the anchor are decided here and host-tested with a fake; the iPhone's
// adapter only talks to HealthKit.

/// Why Health gave no answer.
public enum HealthRunSourceError: Error, Equatable, Sendable {
    /// Health does not take this anchor: read everything again (R7).
    case anchorRejected
    /// There is no Health on this device.
    case unavailable
    /// Any other failure, as a short text without health values, such as "com.apple.healthkit 6".
    case failed(String)
}

/// Health, as the importer needs it. Read-only: there is no way to write through it (R6).
public protocol HealthRunSource: Sendable {
    /// Shows Health's question if it was not answered yet. Returning says nothing about the answer:
    /// Health does not reveal whether reading was allowed.
    func requestAccess() async throws
    /// Running workouts saved, and workouts deleted, after `anchor`, oldest first, at most `limit`;
    /// nil reads from the beginning.
    func changes(after anchor: Data?, limit: Int) async throws -> HealthRunPage
}

public enum RunImportOutcome: Equatable, Sendable {
    /// The owner has not connected runs: Health was not asked anything.
    case notConnected
    /// Another read is under way; it covers this one.
    case busy
    /// Read to the end.
    case done(added: Int, removed: Int)
    /// Stopped. Every page committed before the stop is kept, with its anchor.
    case failed(String)
}

/// Imports runs, one read at a time.
public actor RunImporter {
    private let store: AppDatabase
    private let source: any HealthRunSource
    private let pageLimit: Int
    private let nowMs: @Sendable () -> Int64
    private var isReading = false

    public init(
        store: AppDatabase, source: any HealthRunSource, pageLimit: Int = 200,
        nowMs: @escaping @Sendable () -> Int64 = { WallClock.nowMs() }
    ) {
        self.store = store
        self.source = source
        self.pageLimit = pageLimit
        self.nowMs = nowMs
    }

    /// `Connect runs`: the only place that asks for permission. Then reads.
    public func connect() async -> RunImportOutcome {
        guard !isReading else { return .busy }
        isReading = true
        defer { isReading = false }
        do {
            try await source.requestAccess()
            try store.recordHealthRunsConnected(nowMs: nowMs())
            return try await read(from: try store.healthRunImportStatus().anchor)
        } catch {
            return .failed(Self.reason(error))
        }
    }

    /// Reads what changed since the stored anchor. `everything` reads from the beginning instead: for
    /// runs or measures that Health shows only since more access was allowed.
    public func importRuns(everything: Bool = false) async -> RunImportOutcome {
        guard !isReading else { return .busy }
        isReading = true
        defer { isReading = false }
        do {
            let status = try store.healthRunImportStatus()
            guard status.connectedAtMs != nil else { return .notConnected }
            return try await read(from: everything ? nil : status.anchor)
        } catch {
            return .failed(Self.reason(error))
        }
    }

    /// Page by page until Health has nothing more. Each page is committed before the next is asked
    /// for, so a stop anywhere continues from the last committed page (R2). Nothing is removed for
    /// being absent from an answer (R3).
    private func read(from stored: Data?) async throws -> RunImportOutcome {
        var anchor = stored
        var added = 0
        var removed = 0
        var restarted = false
        while true {
            let page: HealthRunPage
            do {
                page = try await source.changes(after: anchor, limit: pageLimit)
            } catch HealthRunSourceError.anchorRejected where anchor != nil && !restarted {
                // Once per read, however it began and on whatever page. The stored runs and the owner's answers stay, and the runs read
                // again land on the same rows (R7).
                restarted = true
                anchor = nil
                continue
            }
            let commit = try store.commitHealthRuns(page, nowMs: nowMs())
            added += commit.added
            removed += commit.removed
            if page.isEmpty || page.anchor == anchor { break }
            anchor = page.anchor
        }
        try store.recordHealthRunImport(nowMs: nowMs())
        return .done(added: added, removed: removed)
    }

    /// Short, and without health values: an error's own description can quote what was being written.
    private static func reason(_ error: any Error) -> String {
        switch error {
        case HealthRunSourceError.unavailable: return "Health is not available here."
        case HealthRunSourceError.anchorRejected: return "Health refused the read."
        case HealthRunSourceError.failed(let text): return "Health: \(text)"
        default: return "The runs could not be saved."
        }
    }
}
