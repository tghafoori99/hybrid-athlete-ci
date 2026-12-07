import SwiftUI
import TrainingSession
import TrainingStore

/// F5-05: the block reviews' state. The blocks' days and names are read whenever the block's state is
/// (`BlockModel.reload`); plans, training and answers only for the review on screen, and the lines to try when the
/// set-up is opened. Every figure is worked out by the package. Only a tap stores anything.
@MainActor
final class ReviewModel: ObservableObject {
    static let shared = ReviewModel()

    /// Nil when the store could not be read: then no row is shown.
    @Published private(set) var blocks: ReviewBlocks?
    /// The review on screen. Nil when it could not be read.
    @Published private(set) var shown: BlockReviewRead?
    @Published private(set) var shownID: UUID?
    /// What was to be tried, for the set-up that is open.
    @Published private(set) var reminder: [PhoneTryNext] = []

    private init() {
        reload()
    }

    func reload() {
        let store = ProbeModel.shared.store
        let next = try? store?.reviewBlocks()
        if next != blocks { blocks = next }
        let read = shownID.flatMap { blockID in try? store?.blockReview(blockID) }
        if read != shown { shown = read }
    }

    func reviews(_ model: PhoneModel) -> PhoneReviews? {
        blocks.map { blocks in PhoneReviews.make(blocks, nowMs: model.nowMs, clock: model.clock) }
    }

    func readReminder(nowMs: Int64) {
        let answers = try? ProbeModel.shared.store?.blockReviewAnswers()
        let clock = PhoneModel.shared.clock
        reminder = answers.map { answers in PhoneTryNext.reminder(answers, nowMs: nowMs, clock: clock) } ?? []
    }

    func show(_ blockID: UUID) {
        shownID = blockID
        reload()
    }

    func hide(_ blockID: UUID) {
        guard shownID == blockID else { return }
        shownID = nil
        shown = nil
    }

    /// Each returns why nothing was stored, or nil.
    func answer(_ answer: ReviewAnswer, in blockID: UUID) -> String? {
        let problem = ReviewTap.answer(answer, in: blockID, on: ProbeModel.shared.store)
        reload()
        return problem
    }

    func add(_ draft: TryNextDraft, after blockID: UUID) -> String? {
        let problem = ReviewTap.add(draft, after: blockID, on: ProbeModel.shared.store)
        reload()
        return problem
    }
}
