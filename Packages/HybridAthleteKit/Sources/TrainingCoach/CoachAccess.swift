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
///
/// F5-04c: the app makes one, and so must every other user. Two over the same files are not supported: each keeps its
/// own conversations' grants, so neither sees the second consent ended and given again by the other.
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

    /// F5-04c: the second consent's own file, beside the first one's.
    static let summariesName = "summaries.json"
    /// What a second consent that could not be removed is replaced by: none.
    static let noSummaries = Data("{}".utf8)

    private let lock = NSLock()
    private let file: DurableFile
    /// F5-04c: the second consent. It counts only while this file is there, whole, without a draft beside it: a
    /// write of it that did not end leaves it in doubt, and then it is off. Turning it off removes the file, so that
    /// nothing has to be written for that.
    ///
    /// Two limits are accepted. Where the folder takes no change at all, neither a removal nor a draft, the file stays;
    /// this process is off and shows that turning off was not kept, but a later launch reads the file. And power lost
    /// after a removal or a replacement and before the folder went to the drive can bring the file back. Either way
    /// the switch shows what is on permanent storage, so a consent that came back is on the screen, never silent.
    private let summariesFile: DurableFile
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
    /// F5-04c: the second consent was ended here, and it is not yet known to be gone from permanent storage.
    private var isStopPending = false
    /// F5-04c: the folder went to the drive since this launch.
    private var isFolderFlushed = false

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
        summariesFile = file.beside(Self.summariesName)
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
        // F5-04c: a turn-off of an earlier launch can have removed the second consent's name without the folder on
        // permanent storage. So once a launch, in a build that offers it, the folder goes to the drive again.
        if offersSummaries, !isFolderFlushed { isFolderFlushed = (try? file.flushFolder()) != nil }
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
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try file.replace(with: try encoder.encode(record))
    }

    // MARK: The second consent on permanent storage (F5-04c)

    /// The stored second consent, or nil: none, one in doubt, or one that cannot be read.
    private func storedSummaries() -> CoachSummariesConsent? {
        guard !summariesFile.hasDraft, let data = try? summariesFile.read() else { return nil }
        return try? JSONDecoder().decode(CoachSummariesConsent.self, from: data)
    }

    /// Something of it may be on permanent storage: a file, a draft, or one that cannot be read.
    private var maySaySummaries: Bool {
        guard !summariesFile.hasDraft else { return true }
        switch Result(catching: { () throws -> Data? in try summariesFile.read() }) {
        case .success(let data): return data != nil
        case .failure: return true
        }
    }

    /// The second consent ends here, for every conversation that began with it, and on permanent storage. Until that is
    /// known to be kept, the switch says so, and every later end tries all of it again.
    private func endSummaries() throws {
        areSummariesOff = true
        summaryGeneration += 1
        guard isStopPending || maySaySummaries else { return }
        isStopPending = true
        try summariesFile.remove(orReplaceWith: Self.noSummaries, flushingWith: file)
        isStopPending = false
    }

    /// The key is confirmed gone, so the second consent ends. A key that cannot be read is no absence.
    private func endSummariesWithoutKey() {
        try? endSummaries()
    }

    // MARK: The owner's taps

    public func state(for provider: CoachProviderInfo) -> CoachAccessState {
        locked { () -> CoachAccessState in
            do {
                let record = try read()
                let hasKey = try vault.load() != nil
                if !hasKey { endSummariesWithoutKey() }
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
                        summaries = isStopPending ? .notStopped : .off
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
            // F5-04c: the first consent given again, also for the same provider, leaves the second one off.
            try endSummaries()
            record.consent = CoachConsent(provider)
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
        guard try vault.load() == nil else { return }
        try endSummaries()
    }

    /// F5-04c: the second consent counts while this build offers it, the coach is on with the first consent of this
    /// text for this provider and a key, and the second one is stored, of this text for this provider.
    private func summariesAreOn(_ record: Record, _ provider: CoachProviderInfo, hasKey: Bool) -> Bool {
        offersSummaries && !isOff && !areSummariesOff && hasKey && record.consent == CoachConsent(provider)
            && storedSummaries() == CoachSummariesConsent(provider)
    }

    /// F5-04c: the switch on, for this provider and the text as it is now. Only once the coach is on for it, with a key.
    public func allowSummaries(_ provider: CoachProviderInfo) throws {
        try locked { () -> Void in
            let record = try read()
            guard offersSummaries, !isOff, record.consent == CoachConsent(provider) else {
                throw CoachStop(failure: .notAllowed)
            }
            guard try vault.load() != nil else {
                // Confirmed gone: what is stored of the second consent goes before this throws.
                endSummariesWithoutKey()
                throw CoachStop(failure: .notAllowed)
            }
            do {
                try summariesFile.replace(with: try JSONEncoder().encode(CoachSummariesConsent(provider)))
            } catch {
                // Off, and not left on permanent storage either.
                try? endSummaries()
                throw error
            }
            areSummariesOff = false
            isStopPending = false
        }
    }

    /// F5-04c: the switch off. No message with summaries begins after this has returned, also if it throws: then the
    /// switch shows that it was not kept, and turning it off again tries all of it again. Once it has returned, no
    /// conversation that began before it reads them either.
    public func stopSummaries() throws {
        try locked { () -> Void in try endSummaries() }
    }

    /// F5-04c: a conversation that begins now: its turn, and the grant of the second consent or nil, read together. Nil
    /// also when anything cannot be read.
    func opening(for provider: CoachProviderInfo) -> (turn: Int, grant: CoachSummaryGrant?) {
        locked { () -> (turn: Int, grant: CoachSummaryGrant?) in
            guard let record = try? read(), holds(record, provider) else { return (turn: turns, grant: nil) }
            return (turn: turns, grant: CoachSummaryGrant(generation: summaryGeneration, provider: provider))
        }
    }

    /// F5-04c: `read` runs with the lock, only while `grant` still holds: nothing ended the second consent since it
    /// was given. So `stopSummaries` waits for it, and once that has returned no conversation before it reads them.
    /// Nil when it does not hold.
    func whileHolding<T>(_ grant: CoachSummaryGrant?, _ read: () throws -> T) throws -> T? {
        lock.lock()
        defer { lock.unlock() }
        guard let grant, grant.generation == summaryGeneration, let record = try? self.read(),
              holds(record, grant.provider)
        else { return nil }
        // The lock is held until the read has ended.
        return try read()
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
            endSummariesWithoutKey()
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
            // Each is tried, whatever becomes of the others.
            let key = Result { () throws -> Void in try vault.remove() }
            // F5-04c: the second consent ends with the first.
            let summaries = Result { () throws -> Void in try endSummaries() }
            var record = try read()
            if record.consent != nil {
                record.consent = nil
                try write(record)
            }
            try key.get()
            try summaries.get()
        }
    }

    // MARK: A message

    /// For a conversation that begins now. F5-04c: one that may have the summaries uses `opening`.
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
                    endSummariesWithoutKey()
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
