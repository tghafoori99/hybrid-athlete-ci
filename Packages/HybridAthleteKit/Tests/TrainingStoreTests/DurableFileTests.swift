import Foundation
import XCTest
@testable import TrainingStore

/// F5-04a: the coach's small file outside the store.
final class DurableFileTests: XCTestCase {
    private var support: URL!
    private let old = Data("old".utf8)
    private let new = Data("new".utf8)

    override func setUpWithError() throws {
        support = FileManager.default.temporaryDirectory.appendingPathComponent("hybrid-file-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: support)
    }

    private var url: URL { support.appendingPathComponent("Own").appendingPathComponent("a.json") }

    func testItIsReplacedAsAWhole() throws {
        let file = DurableFile(url)
        XCTAssertNil(try file.read())
        try file.replace(with: old)
        XCTAssertEqual(try file.read(), old)
        try file.replace(with: new)
        XCTAssertEqual(try DurableFile(url).read(), new)
        let names = try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)
        XCTAssertEqual(names, ["a.json"])
        #if canImport(Darwin)
        let values = try url.deletingLastPathComponent().resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(values.isExcludedFromBackup, true)
        #endif
    }

    /// The file itself, the name in its folder, and the folder's own name. If one of them fails, it throws.
    func testItIsOnPermanentStorageOrThrows() throws {
        let system = SystemCalls()
        let file = DurableFile(url, calls: system.calls)
        for failing in 0..<3 {
            try DurableFile(url).replace(with: old)
            // 5 is the system's error for a drive that fails.
            system.set { _, number -> Int32 in number == failing ? 5 : 0 }
            XCTAssertThrowsError(try file.replace(with: new), "\(failing)")
            let left = try file.read()
            if failing == 0 {
                XCTAssertEqual(left, old, "it takes the place of the old one only when all of it is there")
            } else {
                XCTAssertEqual(left, new)
            }
        }
    }

    /// Something is there that cannot be read. That is not the same as nothing.
    func testWhatCannotBeReadIsNotMissing() throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        XCTAssertThrowsError(try DurableFile(url).read())
        // A file is where its folder should be. `FileManager` only says that it does not find it.
        try FileManager.default.removeItem(at: url.deletingLastPathComponent())
        XCTAssertNil(try DurableFile(url).read())
        try old.write(to: support.appendingPathComponent("Own"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertThrowsError(try DurableFile(url).read())
    }
}
