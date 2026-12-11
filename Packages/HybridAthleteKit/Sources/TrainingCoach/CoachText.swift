import Foundation
import TrainingSession
import TrainingStore

// F5-04a: the words of the Coach tab. Few of them.

public enum CoachText {
    // MARK: Consent

    /// One more with every change to what the consent says below. Then the owner is asked again.
    /// F5-04c: 2, since it names the second consent.
    public static let consentVersion = 2
    public static let sentTitle = "Sent"
    public static let sent = [
        "Your plan", "Your gym and BJJ logs", "Your question, goal and names exactly as typed, also about health",
    ]
    public static let neverTitle = "Never sent from your records"
    public static let never = [
        "Apple Health, runs and heart rate, unless you turn on Runs and workout summaries", "BJJ notes",
    ]
    /// F5-03, "Requirements for F5-04", 2.
    public static let hint =
        "Your plan can still hint that you run, for example by the day a change begins or by what counts as done."
    public static let allow = "Allow"

    public static func recipient(_ provider: CoachProviderInfo) -> String { "Goes to \(provider.name), an AI service" }

    // MARK: Runs and workout summaries (F5-04c)

    /// One more with every change to what this second consent says below. Then it is off until the owner turns it on
    /// again.
    public static let summariesVersion = 1
    public static let summariesTitle = "Runs and workout summaries"
    public static let summariesSentTitle = "Sent"
    public static let summariesNeverTitle = "Never sent"
    public static let summariesSent = [
        "Runs: day, distance, duration, pace, average heart rate",
        "Workouts: day, name, duration, average heart rate",
    ]
    public static let summariesNever = ["Routes", "Raw heart rate", "Sleep or HRV"]
    public static let summariesNote = "What is sent can't be taken back. Turn this off at any time."

    // MARK: Set-up

    public static let key = "Key"
    public static func keyMeaning(_ provider: CoachProviderInfo) -> String {
        "Kept on this phone. Only used to sign in to \(provider.name). Never shown again."
    }

    public static let newKey = "New key"
    public static let noKey = "That is not a key. Paste it again."
    public static let limit = "Monthly limit"
    public static let limitMeaning = "You can ask once there is a limit."
    public static let notKept = "Not saved. Try again."
    public static let notRead = "Could not read the set-up"
    public static let turnOff = "Turn off"
    public static let turnOffQuestion = "Turn off the coach?"
    public static let turnOffMeaning = "This also removes your key."
    public static let notTurnedOff = "Not fully turned off. Try again."

    /// "$0.04 of $5 this month".
    public static func budget(_ state: CoachAccessState) -> String {
        guard let limit = state.limit else { return limitMeaning }
        return state.spent < limit ? "\(state.spent.text) of \(limit.text) this month" : "Limit reached this month"
    }

    // MARK: Asking

    public static let prompt = "Ask about your training"
    public static let ask = "Ask"
    public static let stop = "Stop"
    public static let thinking = "Looking at your training"
    public static let examples = ["How was my week?", "What is planned this week?", "Am I getting stronger?"]

    // MARK: The answer

    public static let notice = "AI-made words can be wrong. Bold is from your records."
    public static let review = "Proposed change"
    public static let approve = "Approve"
    public static let approved = "Approved"
    /// Under `Approve`, with nothing stored.
    public static let changed = "Your plan or records changed. Ask again."

    static func problem(_ reason: CoachNoAnswer) -> String {
        switch reason {
        case .refused: return "The answer did not pass the checks. Ask it another way."
        case .changeDoesNotFit: return "The change does not fit your plan or training. Ask for another one."
        }
    }

    static func problem(_ failure: CoachFailure) -> String {
        switch failure {
        case .noProvider: return "There is no coach in this version."
        case .notAllowed: return "The coach is not set up, so nothing was sent."
        case .badQuestion: return "Ask a shorter question."
        case .busy: return "The last question is still ending. Try again in a moment."
        case .tooManyRounds, .tooManyCalls, .messageTooLarge: return "That was too much at once. Ask something smaller."
        case .timeout: return "No answer in time. Try again."
        case .refusedKey: return "Your key was refused. Enter a new one."
        case .rateLimited: return "Too many questions, or no credit left. Try again later."
        case .unavailable: return "The coach cannot be reached. Try again later."
        case .brokenMessage: return "The answer could not be read. Ask again."
        case .cancelled: return "Stopped."
        case .storeNotRead: return "Your records could not be read. Try again."
        case .limitReached: return "Your monthly limit stops this question. Raise it, or wait for next month."
        case .costNotKept: return "The set-up could not be read or saved. Try again."
        case .declined: return "The coach declined this question. Ask it another way."
        case .noAnswer: return "The coach could not answer. Try again later."
        }
    }
}
