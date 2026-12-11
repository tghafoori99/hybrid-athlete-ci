import Foundation
import TrainingStore

// F5-04a: what has to be there before a message goes out: the owner's consent, a key and a monthly limit. All three are
// this phone's: they are in a file of their own and in the Keychain, not in the training store. So no backup of Hybrid
// has them and no restore changes them (T5).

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

/// What the tab asks for next.
public enum CoachStep: String, Equatable, Sendable {
    case consent, key, limit
    /// A question can be asked.
    case ready
    /// The file or the Keychain cannot be read now.
    case notRead
}

public struct CoachAccessState: Equatable, Sendable {
    public let step: CoachStep
    /// This month, with everything that may still cost something.
    public let spent: CoachMoney
    public let limit: CoachMoney?
    /// There is a consent or a key to take away, or it is not known.
    public let canTurnOff: Bool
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
    /// One more each time the coach is turned off. A conversation keeps the one it began with.
    private var turns = 0
    /// Turned off, whatever is still in the file and the Keychain. Only an `Allow` that was kept ends it.
    private var isOff = false

    /// `support`: the app's folder that has the store's folder in it.
    public convenience init(
        support: URL, vault: any CoachKeyVault, nowMs: @escaping @Sendable () -> Int64 = { WallClock.nowMs() }
    ) {
        self.init(file: DurableFile(Self.url(in: support)), vault: vault, nowMs: nowMs)
    }

    init(file: DurableFile, vault: any CoachKeyVault, nowMs: @escaping @Sendable () -> Int64) {
        self.file = file
        self.vault = vault
        self.nowMs = nowMs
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

    // MARK: The owner's taps

    public func state(for provider: CoachProviderInfo) -> CoachAccessState {
        locked { () -> CoachAccessState in
            do {
                let record = try read()
                let hasKey = try vault.load() != nil
                let step: CoachStep
                if isOff || record.consent != CoachConsent(provider) {
                    step = .consent
                } else if !hasKey {
                    step = .key
                } else {
                    step = record.limit == nil ? .limit : .ready
                }
                return CoachAccessState(
                    step: step, spent: record.spent(from: Self.month(nowMs())),
                    limit: record.limit.map { amount -> CoachMoney in CoachMoney(millionths: amount) },
                    canTurnOff: record.consent != nil || hasKey)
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
            try write(record)
            isOff = false
        }
    }

    /// Only for the provider that has the consent.
    public func save(_ key: CoachKey, for provider: CoachProviderInfo) throws {
        try locked { () -> Void in
            guard !isOff, try read().consent == CoachConsent(provider) else { throw CoachStop(failure: .notAllowed) }
            try vault.save(key)
        }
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
            // Each is tried, whatever becomes of the other.
            let key = Result { () throws -> Void in try vault.remove() }
            var record = try read()
            if record.consent != nil {
                record.consent = nil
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
    /// between. `most` is asked last, because it looks at the message.
    func pass(
        _ turn: Int, for provider: CoachProviderInfo, most: () -> CoachMoney, start: (CoachKey) -> any CoachPaidCall
    ) throws -> CoachPass {
        try locked { () -> CoachPass in
            guard turn == turns else { throw CoachStop(failure: .cancelled) }
            guard !isOff else { throw CoachStop(failure: .notAllowed) }
            do {
                var record = try read()
                guard record.consent == CoachConsent(provider) else { throw CoachStop(failure: .notAllowed) }
                guard let key = try vault.load() else { throw CoachStop(failure: .notAllowed) }
                guard let limit = record.limit else { throw CoachStop(failure: .notAllowed) }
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
