import Foundation
import SwiftUI
import TrainingSession
import TrainingStore
import UIKit
import UniformTypeIdentifiers

/// F3-05: a backup or a restore as the owner goes through it. The work is in `StoreFiles`; this passes
/// files, the code and the owner's answers.
@MainActor
final class BackupModel: ObservableObject {
    static let shared = BackupModel()

    enum Sheet: Identifiable {
        /// `thenBackUp`: the owner has not yet said that the code is saved, and the backup waits for that.
        case code(RecoveryCode, thenBackUp: Bool)
        case enterCode(Data)
        case preview(PreparedRestore)

        var id: String {
            switch self {
            case .code: return "code"
            case .enterCode: return "enterCode"
            case .preview: return "preview"
            }
        }
    }

    @Published var sheet: Sheet?
    @Published var picksFile = false
    @Published var savesFile = false
    @Published private(set) var document: BackupDocument?
    @Published private(set) var isWorking = false
    @Published private(set) var notice: String?
    @Published private(set) var failure: String?
    @Published private(set) var kept: [KeptStore] = []
    /// The stores were switched, or may have been. This process holds the closed old one.
    @Published private(set) var restored: RestoreResult?
    /// UI2-5 fix round 1: when a backup file was last saved from this phone, from the app's own settings. Nil before
    /// the first.
    @Published private(set) var lastSavedAtMs: Int64? = PhoneLastBackup.read(.standard)

    private let vault = KeychainCodeVault()
    private let cipher = CryptoKitBackupCipher()
    /// The typed code that opened the file now in the preview.
    private var typedCode: RecoveryCode?
    private var requests = RestoreRequests()
    /// `I saved it`: the backup goes on once the sheet with the code is gone.
    private var backsUpNext = false

    private init() {
        refresh()
        // A plain copy that could not be removed while the phone was locked.
        _ = NotificationCenter.default.addObserver(
            forName: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil, queue: OperationQueue()
        ) { _ in
            try? StoreLocation.files().removePlainCopies()
        }
    }

    func refresh() {
        kept = (try? StoreLocation.files().keptStores()) ?? []
    }

    var canBackUp: Bool { ProbeModel.shared.store != nil && !isWorking }

    private func clear() {
        notice = nil
        failure = nil
    }

    // MARK: Backup

    func backUp() {
        clear()
        guard let store = ProbeModel.shared.store, !isWorking else { return }
        isWorking = true
        let vault = self.vault
        let cipher = self.cipher
        let app = ProbeModel.shared.snapshot.build
        Task { @MainActor in
            let result = await Task.detached(priority: .userInitiated) { () -> Result<BackupAnswer, BackupProblem> in
                Self.result {
                    try RecoveryCodes.backUp(vault, cipher) { code -> BackupFile in
                        try StoreLocation.files().makeBackup(of: store, code: code, cipher: cipher, app: app)
                    }
                }
            }.value
            isWorking = false
            switch result {
            case .success(.saveCodeFirst(let code)):
                sheet = .code(code, thenBackUp: true)
            case .success(.file(let file)):
                document = BackupDocument(data: file.data)
                savesFile = true
            case .failure(let problem):
                failure = PhoneBackup.backupProblem(problem)
            }
        }
    }

    func showCode() {
        clear()
        do {
            sheet = .code(try RecoveryCodes.forBackup(vault, cipher).code, thenBackUp: false)
        } catch {
            failure = "Could not read the code. Try again."
        }
    }

    /// `I saved it`.
    func codeWasSaved() {
        do {
            try RecoveryCodes.confirmSaved(in: vault)
            backsUpNext = true
        } catch {
            failure = PhoneBackup.backupProblem(.failed)
        }
        sheet = nil
    }

    func fileWasSaved(_ result: Result<URL, any Error>) {
        document = nil
        // Only a saved file moves `Last backup`; a failure keeps the earlier date, as a cancel does.
        var isSaved = false
        switch result {
        case .success:
            notice = PhoneBackup.saved
            isSaved = true
        case .failure: failure = PhoneBackup.backupProblem(.failed)
        }
        PhoneLastBackup.exportEnded(isSaved: isSaved, nowMs: WallClock.nowMs(), in: .standard)
        lastSavedAtMs = PhoneLastBackup.read(.standard)
    }

    func savingWasCancelled() { document = nil }

    /// On this phone only, not on the owner's other devices, and gone after two minutes.
    func copy(_ code: RecoveryCode) {
        UIPasteboard.general.setItems(
            [[UTType.utf8PlainText.identifier: code.text]],
            options: [
                .localOnly: true, .expirationDate: Date().addingTimeInterval(TimeInterval(PhoneBackup.copySeconds)),
            ])
    }

    // MARK: Restore

    func restore() {
        clear()
        picksFile = true
    }

    func fileWasPicked(_ result: Result<URL, any Error>) {
        guard case .success(let url) = result, !isWorking else {
            failure = PhoneBackup.restoreProblem(.failed)
            return
        }
        isWorking = true
        Task { @MainActor in
            let result = await Task.detached(priority: .userInitiated) { () -> Result<Data, BackupProblem> in
                Self.result { try Self.read(url) }
            }.value
            isWorking = false
            let file: Data
            switch result {
            case .success(let data):
                file = data
            case .failure(let problem):
                failure = PhoneBackup.restoreProblem(problem)
                return
            }
            // A file of this phone opens with the code it has; any other asks for its code.
            if let own = try? vault.load() {
                prepare(file, own, isTyped: false)
            } else {
                sheet = .enterCode(file)
            }
        }
    }

    /// The sheet stays until the file is open, and after a wrong code for the next try.
    func open(_ file: Data, with code: RecoveryCode) { prepare(file, code, isTyped: true) }

    func putBack(_ kept: KeptStore) {
        clear()
        typedCode = nil
        let live = ProbeModel.shared.store
        prepare { try StoreLocation.files().prepareRestore(kept, replacing: live) } failed: { [weak self] problem in
            self?.failure = PhoneBackup.restoreProblem(problem)
        }
    }

    private func prepare(_ file: Data, _ code: RecoveryCode, isTyped: Bool) {
        clear()
        typedCode = isTyped ? code : nil
        let live = ProbeModel.shared.store
        let cipher = self.cipher
        prepare {
            try StoreLocation.files().prepareRestore(file, code: code, cipher: cipher, replacing: live)
        } failed: { [weak self] problem in
            if problem == .wrongCode, !isTyped {
                self?.sheet = .enterCode(file)
                return
            }
            self?.failure = PhoneBackup.restoreProblem(problem)
            if problem != .wrongCode { self?.sheet = nil }
        }
    }

    private func prepare(
        _ work: @escaping @Sendable () throws -> PreparedRestore, failed: @escaping @MainActor (BackupProblem) -> Void
    ) {
        guard !isWorking else { return }
        isWorking = true
        let id = requests.begin()
        Task { @MainActor in
            let result = await Task.detached(priority: .userInitiated) { () -> Result<PreparedRestore, BackupProblem> in
                Self.result(work)
            }.value
            isWorking = false
            switch requests.arrived(result, for: id) {
            case .success(let prepared)?: sheet = .preview(prepared)
            case .failure(let problem)?: failed(problem)
            case nil: break
            }
        }
    }

    /// `Cancel`, also while the file is still being prepared.
    func cancel() {
        requests.cancel()
        sheet = nil
    }

    /// `Replace what is here`.
    func confirm(_ prepared: PreparedRestore) {
        guard !isWorking, restored == nil, requests.confirm(prepared) else { return }
        isWorking = true
        let live = ProbeModel.shared.store
        Task { @MainActor in
            let result = await Task.detached(priority: .userInitiated) { () -> Result<RestoreResult, BackupProblem> in
                Self.result { try StoreLocation.files().install(prepared, closing: live) }
            }.value
            isWorking = false
            sheet = nil
            switch result {
            case .success(let result):
                if let typedCode { RecoveryCodes.keepAfterRestore(typedCode, in: vault) }
                restored = result
            case .failure(let problem):
                failure = PhoneBackup.restoreProblem(problem)
            }
        }
    }

    /// A sheet is gone. Without another one, a plain copy that waited for the owner's answer goes.
    func sheetWasClosed() {
        if backsUpNext {
            backsUpNext = false
            backUp()
            return
        }
        if sheet == nil, !isWorking { requests.cancel() }
    }

    /// The next launch opens the store that is in use then.
    func close() { exit(0) }

    // MARK: Off the main actor

    private nonisolated static func result<T>(_ work: () throws -> T) -> Result<T, BackupProblem> {
        do {
            return .success(try work())
        } catch {
            return .failure((error as? BackupProblem) ?? .failed)
        }
    }

    private nonisolated static func read(_ url: URL) throws -> Data {
        let isScoped = url.startAccessingSecurityScopedResource()
        defer { if isScoped { url.stopAccessingSecurityScopedResource() } }
        var read: Result<Data, BackupProblem> = .failure(.failed)
        // Coordinated, so a file that is only in iCloud is downloaded first.
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: nil) { place in
            read = result {
                guard let size = try place.resourceValues(forKeys: [.fileSizeKey]).fileSize else { throw BackupProblem.failed }
                // Before a file of any size is read into memory.
                guard size <= BackupFile.largest else { throw BackupProblem.tooLarge }
                return try Data(contentsOf: place)
            }
        }
        return try read.get()
    }
}

/// The encrypted file, handed to the system's exporter.
struct BackupDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.data] }

    let data: Data

    init(data: Data) { self.data = data }

    init(configuration: ReadConfiguration) throws {
        guard let contents = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        data = contents
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}
