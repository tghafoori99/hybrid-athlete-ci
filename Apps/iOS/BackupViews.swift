import SwiftUI
import TrainingSession
import TrainingStore
import UIKit

/// F3-05: `YOUR DATA` in Settings. Also there when the store did not open: a restore is then the way back.
struct BackupSection: View {
    @ObservedObject var model: BackupModel
    let clock: PhoneClock

    var body: some View {
        Section {
            Button(PhoneBackup.backUp) { model.backUp() }
                .disabled(!model.canBackUp)
            Button(PhoneBackup.showCode) { model.showCode() }
            Button(PhoneBackup.restore) { model.restore() }
                .disabled(model.isWorking)
            ForEach(model.kept) { kept in
                Button(PhoneRestorePreview.putBack(kept, nowMs: WallClock.nowMs(), clock: clock)) { model.putBack(kept) }
                    .disabled(model.isWorking)
            }
            if model.isWorking { ProgressView() }
            if let notice = model.notice {
                Label(notice, systemImage: "checkmark.circle.fill").foregroundStyle(Theme.yours)
            }
            if let failure = model.failure {
                Text(failure).foregroundStyle(Theme.failed)
            }
        } header: {
            PlanHeader(text: PhoneBackup.header)
        } footer: {
            Text(PhoneBackup.footer)
                .font(Theme.footnote)
                .foregroundStyle(Theme.quiet)
        }
        .listRowBackground(Theme.surface)
        .onAppear { model.refresh() }
    }
}

/// The system's file pickers and the sheets, on the list as a whole and not on a row that can scroll away.
struct BackupSheets: ViewModifier {
    @ObservedObject var model: BackupModel
    let clock: PhoneClock

    func body(content: Content) -> some View {
        content
            .fileExporter(
                isPresented: $model.savesFile, document: model.document, contentTypes: [.data],
                defaultFilename: PhoneBackup.fileName(WallClock.nowMs(), clock: clock),
                onCompletion: { result in model.fileWasSaved(result) },
                onCancellation: { model.savingWasCancelled() })
            // On a view of its own: two pickers on one view are known to hide each other.
            .background {
                Color.clear.fileImporter(isPresented: $model.picksFile, allowedContentTypes: [.data]) { result in
                    model.fileWasPicked(result)
                }
            }
            .sheet(item: $model.sheet, onDismiss: { model.sheetWasClosed() }) { sheet in
                NavigationStack {
                    switch sheet {
                    case .code(let code, let thenBackUp):
                        RecoveryCodeView(model: model, code: code, thenBackUp: thenBackUp)
                    case .enterCode(let file):
                        EnterCodeView(model: model, file: file)
                    case .preview(let prepared):
                        RestorePreviewView(model: model, prepared: prepared, clock: clock)
                    }
                }
                .preferredColorScheme(.dark)
                .interactiveDismissDisabled(model.isWorking)
            }
    }
}

/// The system takes a picture of the app when it leaves the front. The code is not in it.
private struct HiddenWhileInactive: ViewModifier {
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        content
            .opacity(scenePhase == .active ? 1 : 0)
            .accessibilityHidden(scenePhase != .active)
    }
}

private struct RecoveryCodeView: View {
    @ObservedObject var model: BackupModel
    let code: RecoveryCode
    let thenBackUp: Bool
    @State private var copied = false

    var body: some View {
        List {
            Section {
                Text(code.text)
                    .font(.system(.title3, design: .monospaced))
                    .foregroundStyle(Theme.yours)
                    .privacySensitive()
                    .modifier(HiddenWhileInactive())
                Button(copied ? PhoneBackup.copied : PhoneBackup.copy) {
                    model.copy(code)
                    copied = true
                }
            } footer: {
                Text(PhoneBackup.codeWarning + " " + PhoneBackup.codeAdvice)
                    .font(Theme.footnote)
                    .foregroundStyle(Theme.quiet)
            }
            .listRowBackground(Theme.surface)
            Section {
                Button(thenBackUp ? PhoneBackup.codeSaved : PhoneBackup.done) {
                    if thenBackUp {
                        model.codeWasSaved()
                    } else {
                        model.sheet = nil
                    }
                }
            }
            .listRowBackground(Theme.surface)
        }
        .scrollContentBackground(.hidden)
        .background(Theme.ground)
        .navigationTitle(PhoneBackup.codeTitle)
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct EnterCodeView: View {
    @ObservedObject var model: BackupModel
    let file: Data
    @State private var entry = RecoveryCodeEntry()

    var body: some View {
        List {
            Section {
                TextField(RecoveryCodeEntry.prompt, text: $entry.text, axis: .vertical)
                    .font(.system(.title3, design: .monospaced))
                    .textInputAutocapitalization(.characters)
                    .autocorrectionDisabled()
                    .keyboardType(.asciiCapable)
                    .privacySensitive()
                    .modifier(HiddenWhileInactive())
                if let problem = entry.hint ?? model.failure {
                    Text(problem).foregroundStyle(Theme.failed)
                }
                if model.isWorking { ProgressView() }
            }
            .listRowBackground(Theme.surface)
            Section {
                Button(RecoveryCodeEntry.button) {
                    if let code = entry.code { model.open(file, with: code) }
                }
                .disabled(entry.code == nil || model.isWorking)
                Button(PhoneRestorePreview.cancel, role: .cancel) { model.cancel() }
            }
            .listRowBackground(Theme.surface)
        }
        .scrollContentBackground(.hidden)
        .background(Theme.ground)
        .navigationTitle(RecoveryCodeEntry.title)
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct RestorePreviewView: View {
    @ObservedObject var model: BackupModel
    let prepared: PreparedRestore
    let clock: PhoneClock

    var body: some View {
        let preview = PhoneRestorePreview.make(prepared, nowMs: WallClock.nowMs(), clock: clock)
        List {
            Section {
                Grid(alignment: .leading, horizontalSpacing: Theme.space12, verticalSpacing: Theme.space12) {
                    GridRow {
                        Text("")
                        Text(PhoneRestorePreview.backupColumn)
                        Text(PhoneRestorePreview.phoneColumn)
                    }
                    .font(Theme.footnote)
                    .foregroundStyle(Theme.quiet)
                    ForEach(preview.lines, id: \.label) { line in
                        GridRow {
                            Text(line.label).foregroundStyle(Theme.quiet)
                            Text(line.backup).foregroundStyle(Theme.yours)
                            Text(line.phone).foregroundStyle(Theme.yours)
                        }
                    }
                }
            } footer: {
                Text(preview.detail)
                    .font(Theme.footnote)
                    .foregroundStyle(Theme.quiet)
            }
            .listRowBackground(Theme.surface)
            Section {
                Button(preview.button, role: .destructive) { model.confirm(prepared) }
                Button(PhoneRestorePreview.cancel, role: .cancel) { model.cancel() }
                if model.isWorking { ProgressView() }
            }
            .disabled(model.isWorking)
            .listRowBackground(Theme.surface)
        }
        .scrollContentBackground(.hidden)
        .background(Theme.ground)
        .navigationTitle(PhoneRestorePreview.title)
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// After a restore the running app still holds the old, closed store. It shows only this, and ends when
/// the owner leaves it, so the next time it opens it has the restored one.
struct RestoredCover: ViewModifier {
    @ObservedObject var model: BackupModel

    func body(content: Content) -> some View {
        if let result = model.restored {
            VStack(spacing: Theme.space12) {
                Image(systemName: result == .restored ? "checkmark.circle.fill" : "questionmark.circle.fill")
                    .font(.largeTitle)
                    .foregroundStyle(result == .restored ? Theme.suggested : Theme.caution)
                Text(PhoneRestored.title(result)).font(Theme.cardTitle).foregroundStyle(Theme.yours)
                Text(PhoneRestored.detail(result)).font(Theme.supporting).foregroundStyle(Theme.quiet)
                Button { model.close() } label: { SecondaryButtonLabel(title: PhoneRestored.button) }
                    .buttonStyle(.plain)
            }
            .padding(Theme.cardPadding)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Theme.ground)
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
                model.close()
            }
        } else {
            content
        }
    }
}
