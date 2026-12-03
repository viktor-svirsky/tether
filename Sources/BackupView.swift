import SwiftUI
import UniformTypeIdentifiers

/// Settings > Backup (#372): Back up makes a file of the devices' keys and the settings, locked with a
/// passphrase, and Restore from a backup puts one back. The file and its crypto are in Backup.swift.
/// The passphrase and the key are derived off the main thread, and the passphrase is forgotten when
/// a sheet closes.
enum BackupHelp {
    static let text = "The file has the key every device connects with. Anyone with the file and its passphrase can pose as this Tether to your devices, so keep it private. Tether can't recover a lost passphrase."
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
                PaperTitle("Back up")
                if let made { ready(made.url, devices: made.devices) } else { form }
            }
            .listStyle(.grouped)
            .listSectionSpacing(.compact)
            .paperList()
            .tint(Theme.ink)
            .paperNavigationBar("Back up")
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
            PassphraseField(title: "Passphrase", text: $passphrase, id: "backup.passphrase")
                .disabled(working)
            PassphraseField(title: "Again", text: $again, id: "backup.again")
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
            .buttonStyle(InkCapsuleButtonStyle())
            .disabled(rule != nil || working)
            .opacity(rule != nil ? 0.4 : 1)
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
/// copy stays when the Back up sheet closes and deletes ours.
struct BackupFile: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .data) { SentTransferredFile($0.url, allowAccessingOriginalFile: false) }
    }
}

/// A backup file picked in Files, read in full or refused, before the Restore sheet opens. No name
/// when the picker itself failed.
struct RestoreFile: Identifiable {
    let id = UUID()
    let name: String
    let contents: Result<Data, Backup.Failure>

    /// A file from the picker is lent to Tether only while it reads it.
    static func read(_ url: URL) -> RestoreFile {
        let lent = url.startAccessingSecurityScopedResource()
        defer { if lent { url.stopAccessingSecurityScopedResource() } }
        do {
            return RestoreFile(name: url.lastPathComponent, contents: .success(try Backup.read(url)))
        } catch {
            return RestoreFile(name: url.lastPathComponent, contents: .failure(error as? Backup.Failure ?? .couldNotRead))
        }
    }
}

/// The Restore sheet: the passphrase, then what's in the backup and what stops connecting, then
/// the confirmation.
struct RestoreSheet: View {
    @ObservedObject var model: Model
    let file: RestoreFile
    @Environment(\.dismiss) private var dismiss
    @State private var passphrase = ""
    @State private var working = false
    @State private var problem: String?
    @State private var opened: TetherBackup?
    @State private var confirming = false

    var body: some View {
        NavigationStack {
            List {
                PaperTitle("Restore")
                if !file.name.isEmpty {
                    Text(file.name)
                        .foregroundStyle(Theme.secondary)
                        .accessibilityIdentifier("restore.file")
                        .paperRow()
                }
                switch file.contents {
                case let .failure(failure): line(failure.text, id: "restore.problem").paperRow()
                case let .success(data):
                    if let opened { preview(opened) } else { form(data) }
                }
            }
            .listStyle(.grouped)
            .listSectionSpacing(.compact)
            .paperList()
            .tint(Theme.ink)
            .paperNavigationBar("Restore")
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
            PassphraseField(title: "Passphrase", text: $passphrase, id: "restore.passphrase")
            if let problem { line(problem, id: "restore.problem") }
            Button { open(data) } label: {
                if working { ProgressView().tint(Theme.paper) } else { Text("Open") }
            }
            .buttonStyle(InkCapsuleButtonStyle())
            .disabled(passphrase.isEmpty || working)
            .opacity(passphrase.isEmpty ? 0.4 : 1)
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
        let missing = backup.missing(from: currentSetup)
        // As restore saves them: names cleaned up. Open checked it restores, so nothing's lost to try?.
        let restored = try? backup.setup()
        Section {
            Text("Made on \(backup.made.formatted(date: .abbreviated, time: .omitted)) by Tether \(backup.app)")
                .foregroundStyle(Theme.ink)
                .accessibilityIdentifier("restore.made")
        }
        .paperRow()
        Section {
            ForEach(restored?.peers ?? []) { device in
                row(device.name, value: [device.paused.map { _ in "Paused" }, device.limit.map { "Limit \(Format.bytes($0))" }]
                    .compactMap { $0 }.joined(separator: ", "))
                    .accessibilityIdentifier("restore.device.\(device.name)")
            }
            if let proxy = restored?.proxy {
                row(ProxyStatus.name, value: proxy.on ? "On" : "Off").accessibilityIdentifier("restore.proxy")
            }
            if backup.settings != nil { row("Settings", value: "").accessibilityIdentifier("restore.settings") }
        } header: {
            PaperHeader(title: "In the backup")
        }
        .paperRow()
        if !missing.isEmpty {
            Section {
                ForEach(missing) {
                    DashLabel($0.name, note: "Stops connecting after the restore.")
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("restore.missing.\($0.name)")
                }
            } header: {
                PaperHeader(title: "Not in the backup")
            }
            .paperRow()
        }
        Section {
            if let problem { line(problem, id: "restore.problem") }
            Button("Restore") { confirming = true }
                .buttonStyle(InkCapsuleButtonStyle())
                .accessibilityIdentifier("restore.restore")
                .confirmationDialog("Replace this iPhone's devices?", isPresented: $confirming, titleVisibility: .visible) {
                    Button("Restore", role: .destructive) {
                        if model.restore(backup) { dismiss() } else { problem = Backup.Failure.couldNotSave.text }
                    }
                } message: {
                    Text(Backup.confirmation(missing: missing.map(\.name)))
                }
        }
        .paperRow()
    }

    /// The devices on this iPhone now, as the main screen lists them.
    private var currentSetup: WireGuardSetup {
        var setup = WireGuardSetup.new()
        setup.peers = model.wireGuardPeers
        return setup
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
            SecureField(title, text: $text)
                .foregroundStyle(Theme.ink)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .accessibilityIdentifier(id)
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
