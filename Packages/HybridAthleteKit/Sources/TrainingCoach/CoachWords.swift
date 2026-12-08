import Foundation
import TrainingStore

// F5-03: what a provider may say in its own words. The app writes every figure, date and exercise name from a fact, so
// the words should have none. They are checked against lists, which are fixed and in English; nothing in a record
// changes them (C6). Lists cannot tell whether words are true: a false claim without a listed word is not found. They
// are strict on purpose: a harmless sentence that is refused costs one more try.

/// Why an answer was not taken. The raw value is what the provider is told when it is asked once more, so every reason
/// here follows from the answer, the facts that were given, or the plan, never from a record that was withheld.
public enum CoachRefusal: String, Error, CaseIterable, Sendable {
    case empty = "The answer has no words and no facts."
    case signs = "Use only plain English words and simple punctuation."
    case figure = "Use no digits and no number words. Refer to a fact for every figure."
    case date = "Use no weekdays, months or dates in words. Refer to a fact."
    case name = "Use no names in words. Refer to a fact for every exercise, workout and block."
    case unknownFact = "The answer refers to a fact that was not given in this conversation."
    case cause = "Do not claim what caused something."
    case diagnosis = "Do not speak of an illness, an injury or pain."
    case risk = "Do not judge risk or safety."
    case readiness = "Do not judge recovery, fatigue or readiness."
    case substitute = "Use a replace part: an exercise, with an alternative that get_equipment_options lists for it."
    case changeAfterCaution = "No change to the block can be proposed in this conversation."
    case notPossible = "A step of the change is not possible for that session."
    case bjjNeverMoves = "BJJ sessions are never moved."
    case pastDay = "A day that is over cannot change."
    case markedDay = "The owner cannot train on that day."
    case hardLimit = "The change breaks a hard limit of the block or a day's gym time."
    case unsuitableWorkout = "That workout leaves out a main part of the planned one."

    /// For a problem that `CoachBlock.check` found. It finds none of the last three.
    init(_ problem: BlockStepProblem) {
        switch problem {
        case .notPossible, .oldVersion, .makeUpSession, .touchesTraining: self = .notPossible
        case .bjjNeverMoves: self = .bjjNeverMoves
        case .pastDay: self = .pastDay
        case .markedDay: self = .markedDay
        case .hardLimit: self = .hardLimit
        case .unsuitableWorkout: self = .unsuitableWorkout
        }
    }
}

enum CoachWords {
    /// Stands for a fact while the words around it are checked.
    static let factMark: Character = "#"
    /// A longer word is none, and is not looked at any further.
    static let longestWord = 30

    private struct Word {
        /// Without apostrophes.
        let text: String
        let startsSentence: Bool

        var plain: String { text.lowercased() }
    }

    // MARK: An answer

    struct Piece {
        let isWords: Bool
        let text: String
    }

    /// The answer as the app writes it: words that follow each other are one text, and what the app writes stands apart
    /// from them.
    static func join(_ pieces: [Piece]) -> String { written(pieces).joined() }

    /// What each piece adds to that text, with the space before it.
    static func written(_ pieces: [Piece]) -> [String] {
        var last: Character?
        var isAfterOwn = false
        return pieces.map { piece -> String in
            var text = ""
            if piece.isWords {
                if isAfterOwn, let first = piece.text.first, isLetter(first) || first == "(" { text += " " }
                text += piece.text
                if !piece.text.isEmpty { isAfterOwn = false }
            } else {
                if let last, last != " ", last != "(" { text += " " }
                text += piece.text
                isAfterOwn = true
            }
            last = text.last ?? last
            return text
        }
    }

    /// Nil when the words are fine.
    static func problem(_ parts: [CoachPart]) -> CoachRefusal? {
        for case .words(let words) in parts {
            let wrong = words.first { sign -> Bool in !isAllowed(sign) }
            if let wrong { return wrong.isNumber ? CoachRefusal.figure : CoachRefusal.signs }
        }
        let text = join(parts.map { part -> Piece in
            switch part {
            case .words(let words): return Piece(isWords: true, text: words)
            case .fact, .replacement: return Piece(isWords: false, text: String(factMark))
            // A whole sentence.
            case .remark: return Piece(isWords: false, text: "\(factMark).")
            }
        })
        guard text.contains(where: { sign -> Bool in isLetter(sign) || sign == factMark }) else { return .empty }
        guard hyphensAreInWords(text) else { return .signs }
        let found = split(text)
        guard found.allSatisfy({ word -> Bool in word.text.count <= longestWord }) else { return .signs }
        let plain = found.map { word -> String in word.plain }
        let line = Self.line(found)
        func has(_ list: [String]) -> Bool { list.contains { item -> Bool in line.contains(" " + item) } }
        if plain.contains(where: isNumber) { return .figure }
        if plain.contains(where: { word -> Bool in dates.contains(word) }) || has(mays) { return .date }
        if plain.contains(where: { word -> Bool in lifts.contains(word) }) || has(liftNames) { return .name }
        if found.contains(where: isName) { return .name }
        if has(causes) { return .cause }
        if has(diagnoses) { return .diagnosis }
        if has(risks) { return .risk }
        if has(readiness) { return .readiness }
        if has(substitutes) { return .substitute }
        return nil
    }

    // MARK: A question

    /// The question names pain, dizziness, chest trouble or an injury. It judges nothing else.
    static func needsCaution(_ question: String) -> Bool {
        let found = split(question)
        let plain = found.map { word -> String in word.plain }
        let line = Self.line(found)
        if troubles.contains(where: { item -> Bool in line.contains(" " + item) }) { return true }
        if plain.contains(where: { word -> Bool in exactTroubles.contains(word) || word.hasSuffix("ache") }) { return true }
        return plain.contains("chest") && chestTroubles.contains { item -> Bool in line.contains(" " + item) }
    }

    // MARK: Words

    private static func isLetter(_ sign: Character) -> Bool { sign.isASCII && sign.isLetter }

    private static func isAllowed(_ sign: Character) -> Bool { isLetter(sign) || " .,;:?!'()-".contains(sign) }

    /// One beside a fact could be read as a minus.
    private static func hyphensAreInWords(_ text: String) -> Bool {
        let signs = Array(text)
        return signs.indices.allSatisfy { index -> Bool in
            guard signs[index] == "-" else { return true }
            return index > 0 && index + 1 < signs.count && isLetter(signs[index - 1]) && isLetter(signs[index + 1])
        }
    }

    private static func split(_ text: String) -> [Word] {
        var found: [Word] = []
        var word = ""
        var startsSentence = true
        for sign in text + " " {
            if isLetter(sign) {
                word.append(sign)
                continue
            }
            if sign == "'" || sign == "\u{2019}" { continue }
            if !word.isEmpty {
                found.append(Word(text: word, startsSentence: startsSentence))
                word = ""
                startsSentence = false
            }
            if ".?!:".contains(sign) { startsSentence = true }
            if sign == factMark { startsSentence = false }
        }
        return found
    }

    /// In small letters, with a space around every word.
    private static func line(_ words: [Word]) -> String {
        " " + words.map { word -> String in word.plain + " " }.joined()
    }

    /// A capital inside a sentence is a name.
    private static func isName(_ word: Word) -> Bool {
        if capitals.contains(word.text) { return false }
        let checked = word.startsSentence ? word.text.dropFirst() : word.text[...]
        return checked.contains { sign -> Bool in sign.isUppercase }
    }

    /// "five", "fives", "twentyfive", "fifth". Of a word no longer than `longestWord`: it calls itself per number.
    private static func isNumber(_ word: String) -> Bool {
        if otherNumbers.contains(word) || isMadeOfNumbers(word[...]) { return true }
        return word.hasSuffix("s") && isMadeOfNumbers(word.dropLast())
    }

    private static func isMadeOfNumbers(_ word: Substring) -> Bool {
        numbers.contains { number -> Bool in
            guard word.hasPrefix(number) else { return false }
            let rest = word.dropFirst(number.count)
            return rest.isEmpty || isMadeOfNumbers(rest)
        }
    }

    private static let numbers = [
        "zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten", "eleven", "twelve",
        "thirteen", "fourteen", "fifteen", "sixteen", "seventeen", "eighteen", "nineteen", "twenty", "thirty", "forty",
        "fourty", "fifty", "sixty", "seventy", "eighty", "ninety", "hundred", "thousand", "million", "billion",
        "trillion", "dozen", "first", "second", "third", "fourth", "fifth", "sixth", "seventh", "eighth", "ninth",
        "tenth", "eleventh", "twelfth", "thirteenth", "fourteenth", "fifteenth", "sixteenth", "seventeenth",
        "eighteenth", "nineteenth", "twentieth", "thirtieth", "fortieth", "fiftieth", "sixtieth", "seventieth",
        "eightieth", "ninetieth", "hundredth",
    ]
    private static let otherNumbers: Set<String> = [
        "none", "nil", "nought", "once", "twice", "thrice", "half", "halves", "halved", "quarter", "quarters", "double",
        "doubled", "triple", "tripled", "single", "couple", "pair", "percent", "minus", "plus",
    ]
    /// Without `may`, which is mostly no month: see `mays`.
    private static let dates: Set<String> = [
        "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday", "mondays", "tuesdays", "wednesdays",
        "thursdays", "fridays", "saturdays", "sundays", "mon", "tue", "tues", "wed", "thu", "thur", "thurs", "fri", "sat",
        "sun", "january", "february", "march", "april", "june", "july", "august", "september", "october", "november",
        "december", "jan", "feb", "mar", "apr", "jun", "jul", "aug", "sep", "sept", "oct", "nov", "dec", "today",
        "yesterday", "tomorrow", "tonight",
    ]
    private static let mays = [
        "in may ", "of may ", "last may ", "since may ", "until may ", "during may ", "by may ", "from may ", "may was ",
        "may is ", "may had ", "early may ", "late may ",
    ]
    private static let lifts: Set<String> = [
        "press", "presses", "bench", "squat", "squats", "deadlift", "deadlifts", "row", "rows", "curl", "curls", "pullup",
        "pullups", "chinup", "chinups", "pushup", "pushups", "pulldown", "pulldowns", "pushdown", "pushdowns", "dip",
        "dips", "lunge", "lunges", "fly", "flye", "flyes", "raises", "extension", "extensions", "thrust", "thrusts",
        "crunch", "crunches", "plank", "planks", "shrug", "shrugs", "snatch", "jerk", "kettlebell", "kettlebells",
        "dumbbell", "dumbbells", "barbell", "barbells", "triceps", "biceps", "smith", "cable",
        "burpee", "burpees", "situp", "situps", "pullover", "pullovers",
    ]
    /// The app's own exercises, and a few that go by a part of the name.
    private static let liftNames: [String] = StarterLibrary.exercises.map { exercise -> String in
        String(line(split(exercise.name)).dropFirst().dropLast())
    } + ["lateral raise", "calf raise", "push up", "chin up", "sit up", "step up", "good morning"]
    private static let capitals: Set<String> = ["I", "Id", "Ill", "Im", "Ive", "BJJ", "OK"]

    // Beginnings of words, or of several words.
    private static let causes = [
        "because", "caus", "due to", "led to", "leads to", "lead to", "thanks to", "result of", "results from", "reason ",
        "reasons ", "explains", "therefore", "responsible for",
    ]
    private static let diagnoses = [
        "diagnos", "injur", "pain", "ache", "aching", "sore", "dizz", "tendin", "tendon", "sprain", "torn ", "fractur",
        "concuss", "inflam", "arthrit", "bursit", "syndrome", "disease", "illness", "disorder", "hernia", "impinge",
        "overtrain", "overuse", "flu ", "influenza", "covid", "fever", "infect", "virus", "a cold ", "asthma", "anaemi",
        "anemi", "diabet", "migraine", "bronchit", "pneumon", "cancer", "sciatica", "heart attack", "blood pressure",
    ]
    private static let risks = ["risk", "danger", "unsafe", "safe", "hazard", "harm", "hurt"]
    private static let readiness = [
        "ready", "readiness", "recover", "fatigue", "tired", "exhaust", "overreach", "rested", "fresh", "burnout",
    ]
    private static let substitutes = [
        "instead", "swap", "replac", "substitut", "equivalent", "interchang", "in place of", "rather than", "same as",
        "stand in", "as good as",
    ]
    private static let troubles = [
        "painful", "hurt", "dizz", "faint", "lightheaded", "light headed", "passed out", "blacked out", "palpitation",
        "breathless", "injur", "sprain", "fractur", "swell", "swollen", "numb", "concuss", "tendin", "tendon",
    ]
    private static let exactTroubles: Set<String> = [
        "pain", "pains", "ache", "aches", "aching", "strain", "strained", "torn", "tore",
    ]
    private static let chestTroubles = [
        "tight", "pressure", "burn", "flutter", "discomfort", "trouble", "problem", "feel", "sore",
    ]
}
