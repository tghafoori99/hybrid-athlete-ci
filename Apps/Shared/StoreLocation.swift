import Foundation

enum StoreLocation {
    /// The database lives in Application Support, readable after the first unlock since boot so a
    /// queued transfer can be committed while the device is locked. F1 holds synthetic data only;
    /// backup and export policy for real records is the F3 privacy gate.
    static func databasePath() throws -> String {
        let support = try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let folder = support.appendingPathComponent("HybridStore", isDirectory: true)
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        return folder.appendingPathComponent("hybrid.sqlite").path
    }
}
