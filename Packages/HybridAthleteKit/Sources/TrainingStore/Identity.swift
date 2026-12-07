import Foundation

/// Which device owns a database. F2 keeps the watch as the only writer of an active workout.
public enum DeviceRole: String, Codable, Sendable, CaseIterable {
    case watch, phone
}

public enum StoreError: Error, Equatable, Sendable {
    /// The database on disk was created for the other device role.
    case roleMismatch(expected: DeviceRole, found: String)
    /// A stored value could not be read back as its type.
    case corruptRecord(String)
    /// The input is not acceptable; nothing was written.
    case invalid(String)
    /// The input contradicts something already committed; nothing was written.
    case conflict(String)
    case storage(String)
}

/// Who a database is. Both values are app-generated UUIDs, never hardware identifiers.
///
/// `installationID` names this install of the app. `databaseEpoch` names this database file:
/// a wiped, replaced or restored database gets a new epoch, so a receipt issued for the old one
/// can be recognised and refused.
public struct InstallationIdentity: Codable, Equatable, Sendable {
    public let installationID: UUID
    public let databaseEpoch: UUID
    public let role: DeviceRole
    public let createdAtMs: Int64

    public init(installationID: UUID, databaseEpoch: UUID, role: DeviceRole, createdAtMs: Int64) {
        self.installationID = installationID
        self.databaseEpoch = databaseEpoch
        self.role = role
        self.createdAtMs = createdAtMs
    }
}

/// Wall-clock time for display and diagnostics only. It never orders operations.
public enum WallClock {
    public static func nowMs() -> Int64 {
        Int64((Date().timeIntervalSince1970 * 1000).rounded())
    }
}
