import SwiftUI
import UniformTypeIdentifiers

/// Settings > Backup (#372): Back up makes a file of the devices' keys and the settings, locked with a
/// passphrase, and Restore from a backup puts one back. The file and its crypto are in Backup.swift.
/// The passphrase and the key are derived off the main thread, and the passphrase is forgotten when
/// a sheet closes.
enum BackupHelp {
    static var text: String { String(localized: "The file has the key every device connects with. Anyone with the file and its passphrase can pose as this Tether to your devices, so keep it private. Tether can't recover a lost passphrase.", bundle: Copy.bundle) }
    /// Why Back up is off, and why a backup tapped in Files can't be opened (#383).
    static var keysUnreadable: String { String(localized: "Not while Tether can't read its keys.", bundle: Copy.bundle) }
    static var restoreKeysUnreadable: String { String(localized: "Tether can't restore while it can't read its saved keys.", bundle: Copy.bundle) }
}

extension UTType {
    /// A backup file, as Info.plist declares it (#383).
    static let tetherBackup = UTType(exportedAs: Backup.typeIdentifier, conformingTo: .data)
}

/// The Back up sheet: the passphrase twice, then the file to save or share.
struct BackupSheet: View {
    @ObservedObject var model: Model
    @Environment(\.dismiss) private var dismiss
    @State private var passphrase = ""
    @State private var again = ""
    @State private var working = false
    @State private var problem: String?
    @State private var made: (url: URL, devices: Int)?

    var body: some View {
        NavigationStack {
            List {
                PaperTitle(String(localized: "Back up", bundle: Copy.bundle))
                if let made { ready(made.url, devices: made.devices) } else { form }
            }
            .listStyle(.grouped)
            .listSectionSpacing(.compact)
            .paperList()
            .tint(Theme.ink)
            .paperNavigationBar(String(localized: "Back up", bundle: Copy.bundle))
            .toolbar { BackupToolbar { dismiss() } }
        }
        .onDisappear {
            passphrase = ""
            again = ""
            BackupExport.remove()
        }
    }

    private var rule: Backup.PassphraseProblem? { Backup.passphraseProblem(passphrase, again: again) }

    @ViewBuilder private var form: some View {
        Section {
            // Fixed while the file is made: it's locked with what was typed when Back up was tapped.
            PassphraseField(title: String(localized: "Passphrase", bundle: Copy.bundle), text: $passphrase, id: "backup.passphrase")
                .disabled(working)
            PassphraseField(title: String(localized: "Again", bundle: Copy.bundle), text: $again, id: "backup.again")
                .disabled(working)
            if rule == .different {
                Text(Backup.mismatch)
                    .font(.subheadline)
                    .foregroundStyle(Theme.ink)
                    .accessibilityIdentifier("backup.mismatch")
            }
            Text("At least \(Backup.minimumPassphrase) characters. Tether can't recover it if it's lost.")
                .font(.footnote)
                .foregroundStyle(Theme.secondary)
                .accessibilityIdentifier("backup.rule")
        }
        .paperRow()
        Section {
            if let problem {
                Text(problem)
                    .font(.subheadline)
                    .foregroundStyle(Theme.ink)
                    .accessibilityIdentifier("backup.problem")
            }
            Button(action: make) {
                if working { ProgressView().tint(Theme.paper) } else { Text("Make the backup") }
            }
            .buttonStyle(InkCapsuleButtonStyle(dimmed: rule != nil))
            .disabled(rule != nil || working)
            .accessibilityIdentifier("backup.create")
        }
        .paperRow()
    }

    private func ready(_ url: URL, devices: Int) -> some View {
        Section {
            Label("Backup ready", systemImage: "checkmark")
                .font(.headline)
                .foregroundStyle(Theme.ink)
                .accessibilityIdentifier("backup.ready")
            Text(url.lastPathComponent)
                .foregroundStyle(Theme.ink)
                .accessibilityIdentifier("backup.file")
            Text(Backup.contents(devices: devices))
                .foregroundStyle(Theme.secondary)
                .accessibilityIdentifier("backup.contents")
            ShareLink(item: BackupFile(url: url), preview: SharePreview(url.lastPathComponent)) { Text("Save or share the file") }
                .buttonStyle(InkCapsuleButtonStyle())
                .accessibilityIdentifier("backup.share")
            Text("Keep it private. Anyone with the file and the passphrase can pose as Tether.")
                .font(.footnote)
                .foregroundStyle(Theme.secondary)
                .accessibilityIdentifier("backup.private")
        }
        .paperRow()
    }

    /// Sealed off the main thread, then opened again with the same passphrase and checked to be the
    /// same, before the file is offered.
    private func make() {
        guard rule == nil, let document = model.backupDocument() else {
            problem = Backup.Failure.couldNotMake.text
            return
        }
        let typed = passphrase
        let job = BackupExport.start()
        working = true
        problem = nil
        Task {
            let sealed = await Task.detached { () -> Result<Data, Backup.Failure> in
                do {
                    let file = try Backup.seal(document, passphrase: typed)
                    return Backup.readsBack(file, as: document, passphrase: typed) ? .success(file) : .failure(.couldNotMake)
                } catch {
                    return .failure(error as? Backup.Failure ?? .couldNotMake)
                }
            }.value
            guard BackupExport.job == job else { return } // the sheet closed, or another Back up started
            working = false
            let file: Data
            switch sealed {
            case .success(let made): file = made
            case .failure(let failure):
                problem = failure.text
                return
            }
            guard let url = try? BackupExport.write(file, named: Backup.fileName(made: document.made, calendar: .current), job: job) else {
                problem = Backup.Failure.couldNotMake.text
                return
            }
            passphrase = ""
            again = ""
            model.backupMade(devices: document.devices.count)
            made = (url, document.devices.count)
        }
    }
}

/// The backup as the share sheet takes it: a copy of the file, like `LogFile`, so the sheet's own
/// copy stays when the Back up sheet closes and deletes ours. Of its own type, so the copy opens Tether.
struct BackupFile: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .tetherBackup) { SentTransferredFile($0.url, allowAccessingOriginalFile: false) }
    }
}

/// The Restore sheet: the passphrase, then what's in the backup, the settings it changes and what
/// stops connecting, then the confirmation.
struct RestoreSheet: View {
    @ObservedObject var model: Model
    let file: RestoreFile
    @Environment(\.dismiss) private var dismiss
    @State private var passphrase = ""
    @State private var working = false
    @State private var problem: String?
    @State private var opened: TetherBackup?
    @State private var confirming = false
    /// What the confirmation names, as it was when Restore was tapped: the restore goes ahead only
    /// while it's still so (#388).
    @State private var warned: [TetherBackup.CutOff] = []
    /// Add a device's code worked when Restore was tapped, so the confirmation says it stops.
    @State private var codeWorked = false

    var body: some View {
        NavigationStack {
            List {
                PaperTitle(String(localized: "Restore", bundle: Copy.bundle))
                if !file.name.isEmpty {
                    Text(file.name)
                        .foregroundStyle(Theme.secondary)
                        .accessibilityIdentifier("restore.file")
                        .paperRow()
                }
                switch file.contents {
                case let .failure(failure): line(failure.text, id: "restore.problem").paperRow()
                case let .success(data):
                    if let opened {
                        preview(opened)
                    } else if !model.keysReadable {
                        // Settings' Restore is off then, but a file tapped in Files gets here (#383).
                        line(BackupHelp.restoreKeysUnreadable, id: "restore.problem").paperRow()
                    } else {
                        form(data)
                    }
                }
            }
            .listStyle(.grouped)
            .listSectionSpacing(.compact)
            .paperList()
            .tint(Theme.ink)
            .paperNavigationBar(String(localized: "Restore", bundle: Copy.bundle))
            .toolbar { BackupToolbar { dismiss() } }
        }
        .onDisappear { passphrase = "" }
    }

    private func line(_ text: String, id: String) -> some View {
        Text(text)
            .font(.subheadline)
            .foregroundStyle(Theme.ink)
            .accessibilityIdentifier(id)
    }

    @ViewBuilder private func form(_ data: Data) -> some View {
        Section {
            PassphraseField(title: String(localized: "Passphrase", bundle: Copy.bundle), text: $passphrase, id: "restore.passphrase")
            if let problem { line(problem, id: "restore.problem") }
            Button { open(data) } label: {
                if working { ProgressView().tint(Theme.paper) } else { Text("Open") }
            }
            .buttonStyle(InkCapsuleButtonStyle(dimmed: passphrase.isEmpty))
            .disabled(passphrase.isEmpty || working)
            .accessibilityIdentifier("restore.open")
        }
        .paperRow()
    }

    private func open(_ data: Data) {
        let typed = passphrase
        working = true
        problem = nil
        Task {
            let result = await Task.detached { Result { try Backup.open(data, passphrase: typed) } }.value
            working = false
            switch result {
            case let .success(backup):
                passphrase = ""
                opened = backup
            case let .failure(error):
                problem = (error as? Backup.Failure ?? .unreadable).text
            }
        }
    }

    @ViewBuilder private func preview(_ backup: TetherBackup) -> some View {
        // As restore would save it. Open checked it restores, so nothing's lost to try?.
        let restoring = model.restoring(backup)
        let cutOff = restoring?.cutOff ?? []
        let changes = model.settingsChanges(by: backup)
        let restored = restoring?.setup
        Section {
            Text("Made on \(backup.made.formatted(date: .abbreviated, time: .omitted)) by Tether \(backup.app)")
                .foregroundStyle(Theme.ink)
                .accessibilityIdentifier("restore.made")
        }
        .paperRow()
        Section {
            ForEach(restored?.peers ?? []) { device in
                let facts = [device.paused.map { _ in String(localized: "Paused", bundle: Copy.bundle) }, device.limit.map { String(localized: "Limit \(Format.bytes($0))", bundle: Copy.bundle) }].compactMap { $0 }
                row(device.name, value: facts.count == 2 ? Copy.listed(facts[0], facts[1]) : facts.first ?? "")
                    .accessibilityIdentifier("restore.device.\(device.name)")
            }
            if let proxy = restored?.proxy {
                row(ProxyStatus.title, value: proxy.on ? String(localized: "On", bundle: Copy.bundle) : String(localized: "Off", bundle: Copy.bundle)).accessibilityIdentifier("restore.proxy")
            }
        } header: {
            PaperHeader(title: String(localized: "In the backup", bundle: Copy.bundle))
        }
        .paperRow()
        settings(changes.filter { !$0.notice }, title: String(localized: "Settings that change", bundle: Copy.bundle))
        settings(changes.filter(\.notice), title: Copy.notifyMeWhen)
        // Guests whose time is up are left out (#525), which isn't a device that stops connecting here.
        cutOffSection(cutOff.filter { $0.reason != .guestTimeOver }, title: String(localized: "Stop connecting", bundle: Copy.bundle))
        cutOffSection(cutOff.filter { $0.reason == .guestTimeOver }, title: String(localized: "Not restored", bundle: Copy.bundle))
        Section {
            if let problem { line(problem, id: "restore.problem") }
            Button("Restore") {
                warned = cutOff
                codeWorked = model.addCodeWorks
                problem = nil
                confirming = true
            }
            .buttonStyle(InkCapsuleButtonStyle())
            .accessibilityIdentifier("restore.restore")
            .alert("Replace this iPhone's devices?", isPresented: $confirming) {
                Button("Restore", role: .destructive) { restore(backup) }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(Backup.confirmation(cutOff: warned, codeWorks: codeWorked))
            }
        }
        .paperRow()
    }

    /// Devices, and the proxy, with why under each. None, no section.
    @ViewBuilder private func cutOffSection(_ devices: [TetherBackup.CutOff], title: String) -> some View {
        if !devices.isEmpty {
            Section {
                ForEach(devices, id: \.self) {
                    DashLabel($0.reason == .proxyOff ? ProxyStatus.title : $0.name, note: $0.reason.text)
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("restore.cutOff.\($0.name)")
                }
            } header: {
                PaperHeader(title: title)
            }
            .paperRow()
        }
    }

    /// The settings that change, "old → new" under each title, so a long value wraps. None, no section.
    @ViewBuilder private func settings(_ changes: [TetherBackup.Settings.Change], title: String) -> some View {
        if !changes.isEmpty {
            Section {
                ForEach(changes, id: \.id) {
                    DashLabel($0.title, note: $0.shown)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel($0.spoken)
                        .accessibilityIdentifier("restore.setting.\($0.id)")
                }
            } header: {
                PaperHeader(title: title)
            }
            .paperRow()
        }
    }

    /// A device claimed, removed or renamed since Restore was tapped changes what the confirmation
    /// should have named: nothing is restored, the list above shows the new one, and Restore is
    /// tapped again after a look at it, not by reflex in a dialog that came back.
    private func restore(_ backup: TetherBackup) {
        switch model.restore(backup, cutOff: warned) {
        case .restored: dismiss()
        case .devicesChanged: problem = Copy.restoreDevicesChanged
        case .notSaved: problem = Backup.Failure.couldNotSave.text
        }
    }

    private func row(_ title: String, value: String) -> some View {
        LabeledContent {
            Text(value).foregroundStyle(Theme.secondary)
        } label: {
            DashLabel(title)
        }
        .accessibilityElement(children: .combine)
    }
}

/// A passphrase, hidden as it's typed, with its title above.
private struct PassphraseField: View {
    let title: String
    @Binding var text: String
    let id: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.subheadline)
                .foregroundStyle(Theme.ink)
                .accessibilityHidden(true)
            // In Add a device's box, with its prompt in the secondary colour: bare, it read as the
            // title twice, the second one faint (#407).
            SecureField(title, text: $text, prompt: Text(title).foregroundStyle(Theme.secondary))
                .foregroundStyle(Theme.ink)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .accessibilityIdentifier(id)
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .background(Theme.box)
                // The box, for the tests: the field's own frame is only the text.
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("\(id)Box")
        }
    }
}

/// TETHER on the left and the system's close button, as in Settings.
private struct BackupToolbar: ToolbarContent {
    let close: () -> Void

    var body: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Text("Tether")
                .monoCaps()
                .fixedSize()
                .accessibilityHidden(true)
        }
        .sharedBackgroundVisibility(.hidden)
        ToolbarItem(placement: .topBarTrailing) {
            Button(role: .close, action: close)
                .accessibilityIdentifier("backup.close")
        }
    }
}
