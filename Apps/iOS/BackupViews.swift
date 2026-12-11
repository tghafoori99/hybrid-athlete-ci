import SwiftUI
import TrainingSession
import TrainingStore
import UIKit

/// F3-05: `YOUR DATA` in Settings. Also there when the store did not open: a restore is then the way back. UI2-5, design v2
/// S11: one card, `Back up now` in green (a tap that writes), the recovery code and the restore side by side, then the
/// stores a restore kept, what happened, and the footer.
struct BackupSection: View {
    @ObservedObject var model: BackupModel
    let clock: PhoneClock

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.space8) {
            Caption(text: PhoneBackup.header)
                .padding(.leading, Theme.space4)
            VStack(alignment: .leading, spacing: Theme.space12) {
                // UI2-5 fix round 1: when a file was last saved from this phone, or that none was.
                Text(PhoneLastBackup.line(model.lastSavedAtMs, nowMs: WallClock.nowMs(), clock: clock))
                    .font(Theme.row)
                    .foregroundStyle(model.lastSavedAtMs == nil ? Theme.quiet : Theme.yours)
                Button { model.backUp() } label: {
                    WriteButtonLabel(title: PhoneBackup.backUp, isEnabled: model.canBackUp)
                }
                .buttonStyle(.plain)
                .disabled(!model.canBackUp)
                // Side by side when both fit, one under the other at large text sizes.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: Theme.space8) { codeButton; restoreButton }
                    VStack(spacing: Theme.space8) { codeButton; restoreButton }
                }
                ForEach(model.kept) { kept in
                    Button { model.putBack(kept) } label: {
                        SecondaryButtonLabel(title: PhoneRestorePreview.putBack(kept, nowMs: WallClock.nowMs(), clock: clock))
                    }
                    .buttonStyle(.plain)
                    .disabled(model.isWorking)
                    .opacity(model.isWorking ? 0.5 : 1)
                }
                if model.isWorking { ProgressView() }
                if let notice = model.notice {
                    Label(notice, systemImage: "checkmark.circle.fill")
                        .font(Theme.supporting)
                        .foregroundStyle(Theme.yours)
                }
                if let failure = model.failure {
                    Text(failure)
                        .font(Theme.supporting)
                        .foregroundStyle(Theme.failed)
                }
                Text(PhoneBackup.footer)
                    .font(Theme.footnote)
                    .foregroundStyle(Theme.quiet)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(Theme.cardPadding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous))
        }
        .onAppear { model.refresh() }
    }

    private var codeButton: some View {
        Button { model.showCode() } label: { SecondaryButtonLabel(title: PhoneBackup.showCode) }
            .buttonStyle(.plain)
    }

    private var restoreButton: some View {
        Button { model.restore() } label: { SecondaryButtonLabel(title: PhoneBackup.restore) }
            .buttonStyle(.plain)
            .disabled(model.isWorking)
            .opacity(model.isWorking ? 0.5 : 1)
    }
}

/// The full-width button of a tap that writes: green with black text (design v2, V3), Raised and grey while it
/// cannot act.
struct WriteButtonLabel: View {
    let title: String
    var isEnabled = true

    var body: some View {
        Text(title)
            .font(Theme.button)
            .foregroundStyle(isEnabled ? Theme.ground : Theme.offLabel)
            .frame(maxWidth: .infinity, minHeight: Theme.buttonHeight)
            .background(
                isEnabled ? Theme.saved : Theme.raised,
                in: RoundedRectangle(cornerRadius: Theme.buttonRadius, style: .continuous))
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
                // UI2-5: `I saved it` writes that the code is saved, so it is green; `Done` closes.
                Button {
                    if thenBackUp {
                        model.codeWasSaved()
                    } else {
                        model.sheet = nil
                    }
                } label: {
                    if thenBackUp {
                        WriteButtonLabel(title: PhoneBackup.codeSaved)
                    } else {
                        SecondaryButtonLabel(title: PhoneBackup.done)
                    }
                }
                .buttonStyle(.plain)
                .listRowInsets(EdgeInsets())
            }
            .listRowBackground(Color.clear)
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
