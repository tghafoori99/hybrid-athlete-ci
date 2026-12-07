import SwiftUI
import TrainingSession
import TrainingStore

/// F5-05: the block reviews' state. The owner's answers are read whenever the block's state is
/// (`BlockModel.reload`); what was trained, only for the review on screen. Every figure is worked out from that
/// read by the package. Only a tap stores anything.
@MainActor
final class ReviewModel: ObservableObject {
    static let shared = ReviewModel()

    /// Nil when the store could not be read: then no row is shown.
    @Published private(set) var answers: BlockReviewAnswers?
    /// The review on screen. Nil when it could not be read.
    @Published private(set) var shown: BlockReviewRead?
    @Published private(set) var shownID: UUID?

    private init() {
        reload()
    }

    func reload() {
        let store = ProbeModel.shared.store
        let next = try? store?.blockReviewAnswers()
        if next != answers { answers = next }
        let read = shownID.flatMap { blockID in try? store?.blockReview(blockID) }
        if read != shown { shown = read }
    }

    func reviews(_ model: PhoneModel) -> PhoneReviews? {
        answers.map { answers in PhoneReviews.make(answers, nowMs: model.nowMs, clock: model.clock) }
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
