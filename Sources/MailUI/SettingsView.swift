import MailEngine
import MailPresentation
#if os(macOS)
import ServiceManagement
#endif
import SwiftUI
import UniformTypeIdentifiers

#if os(macOS)
public struct SettingsView: View {
    @Bindable var app: AppModel
    public init(app: AppModel) { self.app = app }

    public var body: some View {
        TabView(selection: $app.settingsPart) {
            Tab("General", systemImage: "gearshape", value: .general) { GeneralSettings(app: app) }
            Tab("Accounts", systemImage: "at", value: .accounts) { AccountsView(app: app) }
            Tab("Keys", systemImage: "key", value: .keys) { KeySettings(model: app.keys) }
        }
        .frame(width: 760, height: 560)
    }
}
#endif

#if os(macOS)
/// The system keeps this choice, and the user can also change it in the System Settings.
private struct LoginToggle: View {
    @State private var status = SMAppService.mainApp.status
    @State private var hasFailed = false
    @Environment(\.scenePhase) private var phase

    var body: some View {
        Toggle(isOn: .init(get: { status == .enabled }, set: change)) {
            Text("Open Bunkerli Mail when you log in")
            if hasFailed { Text("That didn't work. Try it under Login Items in System Settings.") }
            if status == .requiresApproval { Text("Allow it under Login Items in System Settings.") }
        }
        .onChange(of: phase) { status = SMAppService.mainApp.status }
    }

    private func change(_ isOn: Bool) {
        do {
            if isOn { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            hasFailed = false
        } catch { hasFailed = true }
        status = SMAppService.mainApp.status
        if status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
    }
}
#endif

struct GeneralSettings: View {
    @Bindable var app: AppModel

    var body: some View {
        Form {
            Section {
                Toggle("Group messages by conversation", isOn: $app.groupsConversations)
            } footer: {
                Text("Shows a message and its answers as one row. Drafts and search results are always listed one by one.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Section {
                Picker("Notify about new mail", selection: $app.notificationDetail) {
                    Text("Sender and subject").tag(NotificationDetail.subject)
                    Text("Sender only").tag(NotificationDetail.sender)
                    Text("Never").tag(NotificationDetail.off)
                }
                #if os(macOS)
                Toggle("Show the number of unread conversations on the Dock icon", isOn: $app.showsUnreadCount)
                LoginToggle()
                #else
                Toggle("Show the number of unread conversations on the app icon", isOn: $app.showsUnreadCount)
                #endif
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    #if os(macOS)
                    Text("For mail in your inboxes, while Bunkerli Mail is running. Its window can be closed.")
                    if app.notificationDetail != .off, app.areNotificationsBlocked { Text("Notifications from Bunkerli Mail are turned off in System Settings.") }
                    #else
                    Text("For mail in your inboxes. iOS decides when Bunkerli Mail may look for new mail while you aren't using it, so this can be late.")
                    if app.areNotificationsBlocked {
                        Button("Turn On in Settings…") { if let url = URL(string: UIApplication.openNotificationSettingsURLString) { Device.open(url) } }
                    }
                    #endif
                }
                .font(.callout).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

/// Opens the settings where the user's keys are.
struct KeySettingsButton: View {
    let title: String
    @Environment(AppModel.self) private var app: AppModel?
    #if os(macOS)
    @Environment(\.openSettings) private var openSettings
    #else
    @Environment(\.openKeySettings) private var openSettings
    #endif

    var body: some View {
        Button(title) {
            app?.settingsPart = .keys
            openSettings()
        }
    }
}

struct KeySettings: View {
    let model: KeysModel
    @State private var isChoosingFile = false
    @State private var password = ""
    @State private var removing: KeySummary?
    @State private var isMakingKey = false
    @State private var backingUp: KeySummary?

    var body: some View {
        Form {
            Section {
                if model.keys.isEmpty {
                    Text("No keys yet").foregroundStyle(.secondary)
                } else {
                    ForEach(model.keys) { key in KeyRow(key: key, model: model, backUp: { backingUp = key }, remove: { removing = key }) }
                }
            } header: {
                Text("Keys")
            } footer: {
                VStack(alignment: .leading, spacing: 8) {
                    if let problem = model.problem { Text(problem.text) }
                    Text("With a key of your own, Bunkerli Mail encrypts mail to everyone whose key it can find, and lets them encrypt their answers. It looks for keys at their mail provider and in the mail they send you. You can also add keys from files: OpenPGP keys and certificates (.p12, .cer). Keys stay in the Keychain on \(Device.name).")
                        .foregroundStyle(.secondary)
                    HStack {
                        Button("Create Key…") { isMakingKey = true }
                        Button("Add Key…") { isChoosingFile = true }.disabled(model.isImporting)
                    }
                }
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .formStyle(.grouped)
        .task { model.start() }
        .fileImporter(isPresented: $isChoosingFile, allowedContentTypes: [.data]) { result in
            if case .success(let url) = result { Task { await model.importFile(at: url) } }
        }
        .fileExporter(
            isPresented: .init(get: { model.export != nil }, set: { if !$0 { model.finishExport(succeeded: true) } }),
            document: model.export.map(KeyFile.init), contentType: KeyFile.type, defaultFilename: model.export?.name
        ) { result in
            if case .failure = result { model.finishExport(succeeded: false) }
        }
        .sheet(isPresented: $isMakingKey) { InSheet { MakeKeyView(model: model) } }
        .sheet(item: $backingUp) { key in InSheet { BackUpKeyView(model: model, key: key) } }
        .alert("Enter the password for this key", isPresented: .init(get: { model.needsPassword && !model.isImporting }, set: { _ in })) {
            SecureField("Password", text: $password)
            Button("Add Key") {
                let entered = password
                password = ""
                Task { await model.unlock(with: entered) }
            }
            Button("Cancel", role: .cancel) {
                password = ""
                model.cancelImport()
            }
        } message: {
            Text(model.passwordWasWrong ? "That password didn't work. Try again." : "Bunkerli Mail keeps it in the Keychain, so you won't be asked again.")
        }
        .confirmationDialog(
            "Remove this key?", isPresented: .init(get: { removing != nil }, set: { if !$0 { removing = nil } }), presenting: removing
        ) { key in
            Button("Remove Key", role: .destructive) { Task { await model.remove(key) } }
            Button("Cancel", role: .cancel) {}
        } message: { key in
            Text(!key.kind.isOwn
                ? "Bunkerli Mail won't use it any more to encrypt to \(key.name) or check their signatures."
                : "You won't be able to read mail encrypted to \(key.name) here. Make sure you have a copy of the key, because Bunkerli Mail can't bring it back.")
        }
    }
}

private struct KeyRow: View {
    let key: KeySummary
    let model: KeysModel
    let backUp: () -> Void
    let remove: () -> Void

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(key.name).lineLimit(1)
                Text(key.kind.text).font(.callout).foregroundStyle(.secondary)
            }
            .help("Fingerprint: \(key.fingerprint)")
            Spacer()
            Menu("Key Actions", systemImage: "ellipsis.circle") {
                if key.kind == .openPGPSecret || key.kind == .openPGPPublic {
                    Button("Save Public Key…") { Task { await model.export(key) } }
                }
                if key.kind == .openPGPSecret { Button("Save Backup…", action: backUp) }
                Divider()
                Button("Remove…", role: .destructive, action: remove)
            }
            .labelStyle(.iconOnly).menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        }
    }
}

struct MakeKeyView: View {
    let model: KeysModel
    @State private var name: String
    @State private var email: String
    @State private var isWorking = false
    @Environment(\.dismiss) private var dismiss

    init(model: KeysModel) {
        self.model = model
        _name = State(initialValue: model.suggestedIdentity?.name ?? "")
        _email = State(initialValue: model.suggestedIdentity?.email ?? "")
    }

    var body: some View {
        Form {
            Section {
                FormField("Name", text: $name)
                FormField("Email address", text: $email, content: .email)
            } header: {
                Text("Create a key")
            } footer: {
                Text("People will use this key to encrypt their mail to you, and you can read that mail only where the key is. So save a backup afterwards, and add it to any other mail app you use.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .formStyle(.grouped)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                Button("Create") {
                    isWorking = true
                    Task {
                        _ = await model.makeKey(name: name, email: email)
                        dismiss()
                    }
                }
                .disabled(isWorking || !email.contains("@"))
            }
        }
        .sheetSize(width: 420, height: 260)
    }
}

struct BackUpKeyView: View {
    let model: KeysModel
    let key: KeySummary
    @State private var password = ""
    @State private var repeated = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Form {
            Section {
                FormField("Password", text: $password, content: .password)
                FormField("Repeat", text: $repeated, content: .password)
            } header: {
                Text("Back up the key of \(key.name)")
            } footer: {
                Text("This password protects the backup file. You need it to add the key somewhere else. Nobody can recover it.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .formStyle(.grouped)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                Button("Save…") {
                    let chosen = password
                    dismiss()
                    Task { await model.export(key, password: chosen) }
                }
                .disabled(password.count < 8 || password != repeated)
                .help("Use at least 8 characters")
            }
        }
        .sheetSize(width: 420, height: 240)
    }
}

private struct KeyFile: FileDocument {
    static let type = UTType(filenameExtension: "asc") ?? .data
    static let readableContentTypes = [type]
    let data: Data

    init(_ export: KeysModel.Export) { data = export.data }
    init(configuration: ReadConfiguration) throws { throw CocoaError(.featureUnsupported) }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: data) }
}

extension StoredKey.Kind {
    fileprivate var isOwn: Bool { self == .openPGPSecret || self == .smimeIdentity }

    fileprivate var text: String {
        switch self {
        case .openPGPSecret: "Your key · OpenPGP"
        case .openPGPPublic: "Someone else's key · OpenPGP"
        case .smimeIdentity: "Your certificate · S/MIME"
        case .smimeCertificate: "Someone else's certificate · S/MIME"
        }
    }
}

extension KeysModel.Problem {
    fileprivate var text: String {
        switch self {
        case .unreadable: "Bunkerli Mail couldn't find a key in that file."
        case .notSaved: "The key couldn't be saved in the Keychain."
        case .notRemoved: "The key couldn't be removed from the Keychain."
        case .notMade: "The key couldn't be created. Check the email address."
        case .notExported: "The key couldn't be saved to a file."
        }
    }
}
