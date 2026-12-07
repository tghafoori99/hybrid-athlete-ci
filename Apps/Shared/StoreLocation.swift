import Foundation
import TrainingStore

enum StoreLocation {
    /// The path of the store in use, once at launch. What a stopped backup or restore left is dealt with
    /// first (F3-05).
    static func databasePath() throws -> String { try files().pathAtLaunch() }

    /// The store lives in Application Support, readable after the first unlock since boot so a
    /// queued transfer can be committed while the device is locked.
    static func files() throws -> StoreFiles {
        let support = try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let folder = support.appendingPathComponent("HybridStore", isDirectory: true)
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        return StoreFiles(folder: folder)
    }
}
