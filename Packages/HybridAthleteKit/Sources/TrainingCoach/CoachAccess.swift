import Foundation
import TrainingStore

// F5-04a: what has to be there before a message goes out: the owner's consent, a key and a monthly limit. All three are
// this phone's: they are in a file of their own and in the Keychain, not in the training store. So no backup of Hybrid
// has them and no restore changes them (T5).
//
// F5-04c: a second consent, for summaries of runs and workouts, sits under the first one. It counts only with the
// first one for the same provider and a key; turning the coach off, another provider and a removed key end it, and
// giving the first consent again leaves it off.

/// Who answers.
public struct CoachProviderInfo: Codable, Hashable, Sendable {
    /// Stays the same for one provider. Another one asks for consent and a key again.
    public let id: String
    /// Whom the consent names.
    public let name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

/// What the owner agreed to: this text, for this provider.
struct CoachConsent: Codable, Equatable, Sendable {
    let text: Int
    let provider: CoachProviderInfo

    /// With the text as it is now.
    init(_ provider: CoachProviderInfo) {
        text = CoachText.consentVersion
        self.provider = provider
    }
}

/// F5-04c: the second consent, for summaries of runs and workouts: this text, for this provider.
struct CoachSummariesConsent: Codable, Equatable, Sendable {
    let text: Int
    let provider: CoachProviderInfo

    /// With the text as it is now, unless another is given.
    init(_ provider: CoachProviderInfo, text: Int = CoachText.summariesVersion) {
        self.text = text
        self.provider = provider
    }
}

/// What the tab asks for next.
public enum CoachStep: String, Equatable, Sendable {
    case consent, key, limit
    /// A question can be asked.
    case ready
    /// The file or the Keychain cannot be read now.
    case notRead
}

/// F5-04c: the switch of the second consent.
public enum CoachSummariesState: String, Equatable, Sendable {
    /// Not offered in this build, or the coach is not ready: no switch, and the summaries are off.
    case hidden
    case off
    case on
    /// Off on this phone, but that could not be written down yet. Turning it off again tries once more.
    case notStopped
}

/// F5-04c: the second consent as it was when a conversation began. It holds only while nothing has ended the consent
/// since, also if it was turned on again.
struct CoachSummaryGrant: Equatable, Sendable {
    let generation: Int
    let provider: CoachProviderInfo
}

public struct CoachAccessState: Equatable, Sendable {
    public let step: CoachStep
    /// This month, with everything that may still cost something.
    public let spent: CoachMoney
    public let limit: CoachMoney?
    /// There is a consent or a key to take away, or it is not known.
    public let canTurnOff: Bool
    /// F5-04c.
    public var summaries: CoachSummariesState = .hidden
}

/// A message that was let through, and has begun.
struct CoachPass: Sendable {
    /// The month it counts in.
    let month: Int
    /// What was reserved for it.
    let most: CoachMoney
    let call: any CoachPaidCall
}

/// One for the app. Every call reads the file and, if it changes something, has written it when it returns.
public final class CoachAccess: @unchecked Sendable {
    struct Month: Codable, Equatable {
        /// Months since January of the year 0, in UTC.
        let number: Int
        /// Real costs, and the most that each message without a known cost can have cost. In millionths of a dollar.
        var spent: Int64
    }

    struct Record: Codable, Equatable {
        static let format = 1

        var format = Record.format
        var consent: CoachConsent?
        /// In millionths of a dollar.
        var limit: Int64?
        var months: [Month] = []
        /// F5-04c: the second consent. Only with the first one for the same provider, and a key, does it count.
        var summaries: CoachSummariesConsent?

        private enum CodingKeys: String, CodingKey {
            case format, consent, limit, months, summaries
        }

        /// From `month` on. Normally that is this month alone. After the clock was set back it is also what was spent
        /// in the months that are now to come: setting it back gives nothing back.
        func spent(from month: Int) -> CoachMoney {
            months.filter { item -> Bool in item.number >= month }.reduce(CoachMoney.zero) { sum, item -> CoachMoney in
                sum + CoachMoney(millionths: item.spent)
            }
        }

        /// `change` gets what was spent in that month so far.
        mutating func spend(in month: Int, _ change: (CoachMoney) -> CoachMoney) {
            if !months.contains(where: { item -> Bool in item.number == month }) {
                months.append(Month(number: month, spent: 0))
            }
            for index in months.indices where months[index].number == month {
                months[index].spent = change(CoachMoney(millionths: months[index].spent)).millionths
            }
        }
    }

    private let lock = NSLock()
    private let file: DurableFile
    private let vault: any CoachKeyVault
    private let nowMs: @Sendable () -> Int64
    /// F5-04c: this build offers the second consent. Without it there is no switch, and the summaries are off whatever
    /// the file says.
    let offersSummaries: Bool
    /// One more each time the coach is turned off. A conversation keeps the one it began with.
    private var turns = 0
    /// Turned off, whatever is still in the file and the Keychain. Only an `Allow` that was kept ends it.
    private var isOff = false
    /// F5-04c: the same for the second consent. Only turning it on again, and kept, ends it.
    private var areSummariesOff = false
    /// F5-04c: one more each time the second consent ends. A conversation keeps the grant it began with.
    private var summaryGeneration = 0

    /// `support`: the app's folder that has the store's folder in it.
    public convenience init(
        support: URL, vault: any CoachKeyVault, nowMs: @escaping @Sendable () -> Int64 = { WallClock.nowMs() },
        offersSummaries: Bool = false
    ) {
        self.init(file: DurableFile(Self.url(in: support)), vault: vault, nowMs: nowMs, offersSummaries: offersSummaries)
    }

    init(
        file: DurableFile, vault: any CoachKeyVault, nowMs: @escaping @Sendable () -> Int64,
        offersSummaries: Bool = false
    ) {
        self.file = file
        self.vault = vault
        self.nowMs = nowMs
        self.offersSummaries = offersSummaries
    }

    /// Beside the store's folder, never in it.
    static func url(in support: URL) -> URL {
        support.appendingPathComponent("HybridCoach", isDirectory: true).appendingPathComponent("coach.json")
    }

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    /// The calendar month in UTC.
    static func month(_ ms: Int64) -> Int {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? calendar.timeZone
        let parts = calendar.dateComponents([.year, .month], from: Date(timeIntervalSince1970: Double(ms) / 1_000))
        return (parts.year ?? 0) * 12 + (parts.month ?? 1) - 1
    }

    /// Without a file there was no consent yet. One that makes no sense gives nothing back: there is no consent, and this
    /// month counts as spent. That is written down at once, so that it does not count for a later month instead. If it
    /// cannot be, the next read tries again.
    private func read() throws -> Record {
        // F5-04c: a write that did not end leaves the second consent in doubt. Then it is off until it is turned on
        // again, and the next write that is kept says so too.
        if file.hasDraft, !areSummariesOff { endSummaries() }
        guard let data = try file.read() else { return Record() }
        guard let record = try? JSONDecoder().decode(Record.self, from: data), record.format == Record.format,
              record.months.allSatisfy({ item -> Bool in item.spent >= 0 })
        else {
            let spent = Record(months: [Month(number: Self.month(nowMs()), spent: CoachMoney.most)])
            try? write(spent)
            return spent
        }
        return record
    }

    private func write(_ record: Record) throws {
        var record = record
        // F5-04c: whatever is written while the second consent is off here writes it off.
        if areSummariesOff { record.summaries = nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try file.replace(with: try encoder.encode(record))
    }

    /// F5-04c: the second consent ends here and for every conversation that began with it.
    private func endSummaries() {
        areSummariesOff = true
        summaryGeneration += 1
    }

    /// F5-04c: the key is confirmed gone, so the second consent ends, also on permanent storage. If that cannot be
    /// written, it stays off on this phone all the same. A key that cannot be read is no absence: then nothing changes.
    private func endSummariesWithoutKey(_ record: Record) {
        guard record.summaries != nil else { return }
        endSummaries()
        try? write(record)
    }

    // MARK: The owner's taps

    public func state(for provider: CoachProviderInfo) -> CoachAccessState {
        locked { () -> CoachAccessState in
            do {
                let record = try read()
                let hasKey = try vault.load() != nil
                if !hasKey { endSummariesWithoutKey(record) }
                let step: CoachStep
                if isOff || record.consent != CoachConsent(provider) {
                    step = .consent
                } else if !hasKey {
                    step = .key
                } else {
                    step = record.limit == nil ? .limit : .ready
                }
                // F5-04c: the switch only where the coach is ready, in a build that offers it.
                var summaries = CoachSummariesState.hidden
                if offersSummaries, step == .ready {
                    if summariesAreOn(record, provider, hasKey: hasKey) {
                        summaries = .on
                    } else {
                        summaries = areSummariesOff && record.summaries != nil ? .notStopped : .off
                    }
                }
                return CoachAccessState(
                    step: step, spent: record.spent(from: Self.month(nowMs())),
                    limit: record.limit.map { amount -> CoachMoney in CoachMoney(millionths: amount) },
                    canTurnOff: record.consent != nil || hasKey, summaries: summaries)
            } catch {
                return CoachAccessState(step: isOff ? .consent : .notRead, spent: .zero, limit: nil, canTurnOff: true)
            }
        }
    }

    /// `Allow`, for this provider and the text as it is now.
    public func allow(_ provider: CoachProviderInfo) throws {
        try locked { () -> Void in
            var record = try read()
            // A key for another provider, one that an earlier installation left, or one that `Turn off` could not
            // remove.
            if isOff || record.consent?.provider.id != provider.id { try vault.remove() }
            record.consent = CoachConsent(provider)
            // F5-04c: the first consent given again, also for the same provider, leaves the second one off.
            record.summaries = nil
            summaryGeneration += 1
            try write(record)
            isOff = false
        }
    }

    /// Only for the provider that has the consent.
    public func save(_ key: CoachKey, for provider: CoachProviderInfo) throws {
        try locked { () -> Void in
            guard !isOff, try read().consent == CoachConsent(provider) else { throw CoachStop(failure: .notAllowed) }
            try forgetSummariesWithoutKey()
            try vault.save(key)
        }
    }

    /// F5-04c: a key where there was none. The second consent ended with the key that was removed.
    private func forgetSummariesWithoutKey() throws {
        var record = try read()
        guard record.summaries != nil, try vault.load() == nil else { return }
        endSummaries()
        record.summaries = nil
        try write(record)
    }

    /// F5-04c: the second consent counts while this build offers it, the coach is on with the first consent of this
    /// text for this provider and a key, and the second one is of this text for this provider.
    private func summariesAreOn(_ record: Record, _ provider: CoachProviderInfo, hasKey: Bool) -> Bool {
        offersSummaries && !isOff && !areSummariesOff && hasKey && record.consent == CoachConsent(provider)
            && record.summaries == CoachSummariesConsent(provider)
    }

    /// F5-04c: the switch on, for this provider and the text as it is now. Only once the coach is on for it, with a key.
    public func allowSummaries(_ provider: CoachProviderInfo) throws {
        try locked { () -> Void in
            var record = try read()
            guard offersSummaries, !isOff, record.consent == CoachConsent(provider), try vault.load() != nil else {
                throw CoachStop(failure: .notAllowed)
            }
            record.summaries = CoachSummariesConsent(provider)
            // Written as on, also when it was off here before.
            areSummariesOff = false
            do {
                try write(record)
            } catch {
                endSummaries()
                throw error
            }
        }
    }

    /// F5-04c: the switch off. No message with summaries begins after this has returned, also if it throws.
    public func stopSummaries() throws {
        try locked { () -> Void in
            endSummaries()
            var record = try read()
            guard record.summaries != nil else { return }
            record.summaries = nil
            try write(record)
        }
    }

    /// F5-04c: the grant of a conversation that begins now, or nil. Nil also when anything cannot be read.
    func summaryGrant(for provider: CoachProviderInfo) -> CoachSummaryGrant? {
        locked { () -> CoachSummaryGrant? in
            guard let record = try? read() else { return nil }
            return holds(record, provider) ? CoachSummaryGrant(generation: summaryGeneration, provider: provider) : nil
        }
    }

    /// F5-04c: the grant still holds: nothing ended the second consent since it was given.
    func holds(_ grant: CoachSummaryGrant?) -> Bool {
        locked { () -> Bool in
            guard let grant, grant.generation == summaryGeneration, let record = try? read() else { return false }
            return holds(record, grant.provider)
        }
    }

    /// With the lock. A key that is confirmed gone ends the second consent; one that cannot be read sends nothing.
    private func holds(_ record: Record, _ provider: CoachProviderInfo) -> Bool {
        let key: CoachKey?
        do {
            key = try vault.load()
        } catch {
            return false
        }
        guard key != nil else {
            endSummariesWithoutKey(record)
            return false
        }
        return summariesAreOn(record, provider, hasKey: true)
    }

    /// At most the largest one of `CoachMoney.limits`.
    public func setLimit(_ limit: CoachMoney) throws {
        guard let largest = CoachMoney.limits.max(), limit <= largest else { throw CoachStop(failure: .limitReached) }
        try locked { () -> Void in
            var record = try read()
            record.limit = limit.millionths
            try write(record)
        }
    }

    /// No message begins after this has returned, also if it throws: then the key or the consent may still be there, and
    /// the next `Allow` removes them. What was spent stays, and so does the limit.
    public func turnOff() throws {
        try locked { () -> Void in
            turns += 1
            isOff = true
            summaryGeneration += 1
            // Each is tried, whatever becomes of the other.
            let key = Result { () throws -> Void in try vault.remove() }
            var record = try read()
            // F5-04c: the second consent ends with the first.
            if record.consent != nil || record.summaries != nil {
                record.consent = nil
                record.summaries = nil
                try write(record)
            }
            try key.get()
        }
    }

    // MARK: A message

    /// For a conversation that begins now.
    var turn: Int { locked { () -> Int in turns } }

    /// Starts one message of a conversation, once the most it can cost is kept on permanent storage. Otherwise it throws
    /// a `CoachStop`, and nothing was started. All of it has the lock, so turning off comes before or after it, never in
    /// between. `most` is asked last, because it looks at the message. F5-04c: a message with anything of the summaries
    /// goes only while the grant its conversation began with still holds.
    func pass(
        _ turn: Int, for provider: CoachProviderInfo, sending message: CoachOutgoing? = nil,
        grant: CoachSummaryGrant? = nil, most: () -> CoachMoney, start: (CoachKey) -> any CoachPaidCall
    ) throws -> CoachPass {
        try locked { () -> CoachPass in
            guard turn == turns else { throw CoachStop(failure: .cancelled) }
            guard !isOff else { throw CoachStop(failure: .notAllowed) }
            do {
                var record = try read()
                guard record.consent == CoachConsent(provider) else { throw CoachStop(failure: .notAllowed) }
                guard let key = try vault.load() else {
                    // F5-04c: confirmed gone, so the second consent ends too.
                    endSummariesWithoutKey(record)
                    throw CoachStop(failure: .notAllowed)
                }
                guard let limit = record.limit else { throw CoachStop(failure: .notAllowed) }
                if message?.hasSummaries == true {
                    guard let grant, grant.generation == summaryGeneration, grant.provider == provider,
                          summariesAreOn(record, provider, hasKey: true)
                    else { throw CoachStop(failure: .cancelled) }
                }
                let month = Self.month(nowMs())
                let reserved = most()
                guard record.spent(from: month) + reserved <= CoachMoney(millionths: limit) else {
                    throw CoachStop(failure: .limitReached)
                }
                let before = record
                record.spend(in: month) { spent -> CoachMoney in spent + reserved }
                // If this fails, the new amount can be in the file all the same. Then too much is counted, never too
                // little.
                try write(record)
                // The question was stopped, and nothing is started for it: the reservation is taken back. If that cannot
                // be kept, it stays counted.
                guard !Task.isCancelled else {
                    try? write(before)
                    throw CoachStop(failure: .cancelled)
                }
                return CoachPass(month: month, most: reserved, call: start(key))
            } catch let stop as CoachStop {
                throw stop
            } catch {
                throw CoachStop(failure: .costNotKept)
            }
        }
    }

    /// The real cost takes the place of what was reserved. Once for a pass, also after the coach was turned off. If it
    /// cannot be kept, the reservation stays.
    func settle(_ pass: CoachPass, _ cost: CoachMoney) {
        locked { () -> Void in
            guard var record = try? read() else { return }
            record.spend(in: pass.month) { spent -> CoachMoney in
                CoachMoney(millionths: spent.millionths - pass.most.millionths + cost.millionths)
            }
            try? write(record)
        }
    }
}

extension CoachAccess.Record {
    /// As it would be made for it, except that a second consent that cannot be read is none (F5-04c): it is off, and
    /// the first one, the limit and the money stay.
    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        format = try container.decode(Int.self, forKey: .format)
        consent = try container.decodeIfPresent(CoachConsent.self, forKey: .consent)
        limit = try container.decodeIfPresent(Int64.self, forKey: .limit)
        months = try container.decode([CoachAccess.Month].self, forKey: .months)
        summaries = try? container.decodeIfPresent(CoachSummariesConsent.self, forKey: .summaries)
    }
}
