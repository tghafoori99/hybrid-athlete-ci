import Foundation
import TrainingSession
import TrainingStore

// F5-04a: F5-03's first requirement. The proposal is made again in the approval's own transaction, from the records as
// they are then, and stored only if it is the one on the screen (T6). It is an ordinary version of the block: no
// `BlockMove` and no answer to a suggestion. A session that stands for a missed one never moves here (`BlockSteps`), so
// the review goes on counting every commitment once.

extension CoachProposal: Identifiable {
    public var id: UUID { draft.versionID }

    /// The clock is read by the store.
    public func approve(
        on store: AppDatabase?,
        now: () -> (ms: Int64, timeZone: TimeZone) = { (ms: WallClock.nowMs(), timeZone: TimeZone.current) }
    ) -> BlockApproveOutcome {
        guard let store else { return .refused(BlockText.notSaved) }
        do {
            try store.approveBlock(draft, now: now, ifSame: { facts -> Bool in
                // Nil when the steps are no longer possible.
                (try? again(facts)) == self
            })
            return .approved
        } catch BlockProblem.factsChanged {
            return .refused(CoachText.changed)
        } catch {
            return .refused(BlockText.reason(error))
        }
    }
}
