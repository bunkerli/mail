import MailEngine
import MailPresentation
import SwiftUI

#if os(macOS)
/// The first screen, which is also in Settings: accounts on the left, the chosen one on the right.
struct AccountsView: View {
    let app: AppModel
    var isFirstScreen = false
    @State private var selection: AccountID?
    @State private var tab = Tab.account

    enum Tab: Hashable { case account, aliases, folders }

    private let newKind: StoredAccount.Kind?

    init(app: AppModel, isFirstScreen: Bool = false, selection: AccountID? = nil, tab: Tab = .account, newKind: StoredAccount.Kind? = nil) {
        self.newKind = newKind
        self.app = app
        self.isFirstScreen = isFirstScreen
        _selection = State(initialValue: selection ?? app.accounts.first?.id)
        _tab = State(initialValue: tab)
    }

    private var account: StoredAccount? { app.accounts.first { $0.id == selection } }

    var body: some View {
        HStack(spacing: 0) {
            AccountList(app: app, selection: $selection).frame(width: 220)
            Divider()
            VStack(spacing: 0) {
                Picker("Show", selection: $tab) {
                    Text("Account").tag(Tab.account)
                    Text("Aliases").tag(Tab.aliases)
                    Text("Folders").tag(Tab.folders)
                }
                .pickerStyle(.segmented).labelsHidden().frame(width: 320)
                .padding(.vertical, 12)
                Divider()
                Group {
                    switch (tab, account) {
                    case (.account, let account?): AccountDetails(app: app, account: account)
                    case (.account, nil): NewAccountForm(app: app, kind: newKind) { selection = $0 }
                    case (.aliases, let account?): AliasDetails(app: app, account: account)
                    case (.folders, let account?): FolderSettings(app: app, account: account)
                    case (.folders, nil):
                        ContentUnavailableView("No folders yet", systemImage: "folder", description: Text("Add the account first. Then you can choose which of its folders the sidebar shows."))
                    case (.aliases, nil):
                        ContentUnavailableView {
                            Label { Text("No aliases yet") } icon: { Image.incognito }
                        } description: {
                            Text("Add the account first. Bunkerli Mail then finds the aliases that its server knows.")
                        }
                    }
                }
                .id(selection)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                if isFirstScreen, !app.accounts.isEmpty {
                    Divider()
                    HStack {
                        Text(app.accounts.count == 1 ? "1 account is ready." : "\(app.accounts.count) accounts are ready.").foregroundStyle(.secondary)
                        Spacer()
                        Button("Open Mail") { app.finishSetup() }.buttonStyle(.borderedProminent)
                    }
                    .padding(12)
                }
            }
        }
        .frame(minWidth: 720, minHeight: 500)
        .onChange(of: selection) { app.clearProblem() }
    }
}

private struct AccountList: View {
    let app: AppModel
    @Binding var selection: AccountID?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Accounts").font(.headline).padding(.horizontal, 10).padding(.vertical, 8)
            // There are only ever a few accounts. Dragging one onto another puts it in that place.
            ForEach(Array(app.accounts.enumerated()), id: \.element.id) { index, account in
                row(isSelected: selection == account.id) { selection = account.id } label: {
                    AccountIcon(letter: account.style.name.first, color: account.color.color)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(account.style.name).lineLimit(1)
                        Text(account.email).font(.caption).lineLimit(1).opacity(0.7)
                    }
                }
                .draggable(account.id.rawValue)
                .dropDestination(for: String.self) { ids, _ in
                    guard let id = ids.first.map(AccountID.init(rawValue:)), id != account.id else { return false }
                    app.moveAccount(id, to: index)
                    return true
                }
                .contextMenu {
                    Button("Move Up") { app.moveAccount(account.id, to: index - 1) }.disabled(index == 0)
                    Button("Move Down") { app.moveAccount(account.id, to: index + 1) }.disabled(index == app.accounts.count - 1)
                }
                .help("Drag to change the order")
            }
            row(isSelected: selection == nil) { selection = nil } label: {
                Image(systemName: "plus").frame(width: 26, height: 26)
                    .background(.quaternary, in: .rect(cornerRadius: 7))
                Text("Add Account")
            }
            Spacer()
        }
        .padding(8)
        .frame(maxHeight: .infinity)
        .background(.background.secondary)
    }

    private func row(isSelected: Bool, select: @escaping () -> Void, @ViewBuilder label: () -> some View) -> some View {
        Button(action: select) {
            HStack(spacing: 9) {
                label()
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8).padding(.vertical, 6)
            .contentShape(.rect)
            .background(isSelected ? AnyShapeStyle(.selection.opacity(0.35)) : AnyShapeStyle(.clear), in: .rect(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
#endif

struct AccountIcon: View {
    let letter: Character?
    let color: Color

    var body: some View {
        Text(letter.map { $0.uppercased() } ?? "?")
            .font(.callout.weight(.semibold)).foregroundStyle(.white)
            .frame(width: 26, height: 26)
            .background(color.gradient, in: .rect(cornerRadius: 7))
            .accessibilityHidden(true)
    }
}

private struct ColorChoice: View {
    @Binding var color: AccountColor

    var body: some View {
        LabeledContent("Color") {
            HStack(spacing: 8) {
                ForEach(AccountColor.allCases, id: \.self) { choice in
                    Button { color = choice } label: {
                        Circle().fill(choice.color).frame(width: 18, height: 18)
                            .overlay { if choice == color { Image(systemName: "checkmark").font(.system(size: 9, weight: .bold)).foregroundStyle(.white) } }
                    }
                    .buttonStyle(.plain).help(choice.name).accessibilityLabel(choice.name)
                    .accessibilityAddTraits(choice == color ? .isSelected : [])
                }
            }
        }
    }
}

// MARK: - Account

struct NewAccountForm: View {
    let app: AppModel
    let onAdded: (AccountID) -> Void
    /// `nil` until the user picks one. Then the address decides.
    @State private var chosenKind: StoredAccount.Kind?
    @State private var email = ""
    @State private var password = ""
    @State private var server = ""
    @State private var user = ""
    @State private var name = ""
    @State private var color: AccountColor?

    init(app: AppModel, kind: StoredAccount.Kind? = nil, onAdded: @escaping (AccountID) -> Void) {
        self.app = app
        self.onAdded = onAdded
        _chosenKind = State(initialValue: kind)
    }

    private var kind: StoredAccount.Kind {
        chosenKind ?? (["gmail.com", "googlemail.com"].contains(domain?.lowercased()) ? .gmail : .jmap)
    }
    private var domain: String? { email.split(separator: "@").dropFirst().last.map(String.init) }
    private var confirmHost: String? { if case .confirmHost(let host) = app.problem { host } else { nil } }

    var body: some View {
        Form {
            Section {
                Picker("Type", selection: .init(get: { kind }, set: { chosenKind = $0 })) {
                    Text("JMAP").tag(StoredAccount.Kind.jmap)
                    Text("Gmail").tag(StoredAccount.Kind.gmail)
                }
                .pickerStyle(.segmented)
                FormField("Email address", text: $email, prompt: Text(verbatim: kind == .gmail ? "you@gmail.com" : "you@example.com"), content: .email).textContentType(.username)
                FormField(kind == .gmail ? "App password" : "Password", text: $password, prompt: Text(kind == .gmail ? "16 letters" : "Required"), content: .password)
                    .textContentType(.password)
            } header: {
                Text("Add an account").font(.title2.weight(.semibold))
            } footer: {
                if kind == .gmail { AppPasswordHint() }
            }
            if kind == .jmap { Section {
                FormField("Server", text: $server, prompt: Text(domain ?? "Found from your address"), content: .address)
                FormField("Username", text: $user, prompt: Text(email.isEmpty ? "Same as your address" : email), content: .email)
            } footer: {
                Text("Most servers are found by themselves. Otherwise enter a domain, or the address of the JMAP session.")
                    .font(.callout).foregroundStyle(.secondary)
            } }
            Section {
                FormField("Name", text: $name, prompt: Text(domain ?? "Work"))
                ColorChoice(color: .init(get: { color ?? app.suggestedColor }, set: { color = $0 }))
            } footer: {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Messages from this account get a label with this name and color.").foregroundStyle(.secondary)
                    if let problem = app.problem { Text(problem.text) }
                    #if os(macOS)
                    HStack {
                        Spacer()
                        if app.isSigningIn { ProgressView().controlSize(.small) }
                        addButton
                    }
                    #endif
                }
                .font(.callout)
            }
            #if os(iOS)
            Section {
                HStack {
                    addButton
                    Spacer()
                    if app.isSigningIn { ProgressView() }
                }
            }
            #endif
        }
        .formStyle(.grouped)
    }

    private var addButton: some View {
        Button(confirmHost.map { "Continue with \($0)" } ?? "Add Account", action: add)
            .keyboardShortcut(.defaultAction)
            .disabled(email.isEmpty || password.isEmpty || app.isSigningIn)
    }

    private func add() {
        Task {
            let id = await app.add(
                kind, email: email, password: password, server: server, user: user, name: name, color: color, confirmedHost: confirmHost)
            if let id { onAdded(id) }
        }
    }
}

private struct AppPasswordHint: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Google doesn't accept your normal password here. Make an app password for Bunkerli Mail, which needs 2-Step Verification to be on.").foregroundStyle(.secondary)
            Link("Make an app password…", destination: URL(string: "https://myaccount.google.com/apppasswords")!)
        }
        .font(.callout).fixedSize(horizontal: false, vertical: true)
    }
}

struct AccountDetails: View {
    let app: AppModel
    let account: StoredAccount
    @State private var password = ""
    @State private var unsent: Int?

    private var status: ConnectionStatus { app.session?.account(account.id)?.sidebar.status ?? .stopped }

    var body: some View {
        Form {
            Section {
                FormField("Name", text: binding(\.name), prompt: Text(StoredAccount.defaultName(for: account.email)))
                ColorChoice(color: binding(\.color))
            } header: {
                HStack {
                    Text(account.style.name).font(.title2.weight(.semibold)).lineLimit(1)
                    Spacer()
                    Label(status.text, systemImage: status.symbol).font(.callout).foregroundStyle(.secondary)
                }
            }
            Section {
                LabeledContent("Email address", value: account.email)
                LabeledContent("Username", value: account.user)
                LabeledContent("Server") {
                    Text(account.kind == .gmail ? "imap.gmail.com" : account.sessionURL.absoluteString).lineLimit(1).truncationMode(.middle)
                }
                HStack {
                    FormField(account.kind == .gmail ? "App password" : "Password", text: $password, prompt: Text("Saved in the Keychain"), content: .password)
                    if !password.isEmpty {
                        Button("Change") {
                            Task { if await app.changePassword(of: account.id, to: password) { password = "" } }
                        }
                        .disabled(app.isSigningIn)
                    }
                }
            } header: {
                Text(account.kind == .gmail ? "Gmail" : "JMAP")
            } footer: {
                VStack(alignment: .leading, spacing: 10) {
                    if let problem = app.problem { Text(problem.text).font(.callout) }
                    HStack {
                        Spacer()
                        Button("Remove Account…") { Task { unsent = await app.unsentCount(in: account.id) } }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .textSelection(.enabled)
        .confirmationDialog("Remove \(account.style.name)?", isPresented: .init(get: { unsent != nil }, set: { if !$0 { unsent = nil } }), presenting: unsent) { _ in
            Button("Remove Account", role: .destructive) { Task { await app.remove(account.id) } }
            Button("Cancel", role: .cancel) {}
        } message: { count in
            Text(count == 0
                ? "Your mail stays on the server. Only the copy on \(Device.name) is deleted."
                : "\(count == 1 ? "1 message hasn't" : "\(count) messages haven't") been sent or saved yet, and would be lost. Other mail stays on the server.")
        }
    }

    private func binding<T>(_ path: WritableKeyPath<StoredAccount, T>) -> Binding<T> {
        .init(get: { account[keyPath: path] }, set: { value in app.update(account.id) { $0[keyPath: path] = value } })
    }
}

// MARK: - Aliases

struct AliasDetails: View {
    let app: AppModel
    let account: StoredAccount
    @State private var text = ""
    @State private var isWrong = false

    private var listed: [MailIdentity] { Array((app.session?.account(account.id)?.serverAliases ?? []).prefix(100)) }

    var body: some View {
        Form {
            Section {
                if listed.isEmpty, account.aliases.added.isEmpty { Text("No aliases yet").foregroundStyle(.secondary) }
                ForEach(listed) { identity in
                    Toggle(isOn: isOn(identity.email)) { AliasRow(address: identity.email, detail: "From your server") }
                }
                ForEach(account.aliases.added, id: \.self) { address in
                    HStack {
                        AliasRow(address: address, detail: address.hasPrefix("*") ? "Every address at this domain" : "Added by you")
                        Spacer()
                        Button("Remove \(address)", systemImage: "minus.circle") { app.update(account.id) { $0.aliases.added.removeAll { $0 == address } } }
                            .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary)
                    }
                }
                HStack {
                    TextField("Add an alias", text: $text, prompt: Text(verbatim: "shop@example.com or *@example.com")).typing(.email).onSubmit(add)
                    Button("Add", action: add).disabled(text.isEmpty)
                }
            } header: {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Aliases of \(account.style.name)").font(.title2.weight(.semibold)).lineLimit(1)
                    Text("Main address: \(account.email)").font(.callout).foregroundStyle(.secondary).lineLimit(1)
                }
            } footer: {
                VStack(alignment: .leading, spacing: 8) {
                    if isWrong { Text(verbatim: "That isn't an email address. For a whole domain, write *@example.com.") }
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Image.incognito
                        Text("Mail that reaches you through an alias gets this icon. Your answers go out from the same alias.")
                    }
                    if !listed.isEmpty { Text("Turn off an address that's really another main address of yours.") }
                    Text("Mail passed on by SimpleLogin, addy.io, Firefox Relay, DuckDuckGo or Hide My Email shows who really sent it. If you use one of them with your own domain, add the domain here.")
                }
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .formStyle(.grouped)
    }

    private func isOn(_ address: String) -> Binding<Bool> {
        let address = address.lowercased()
        return .init(
            get: { !account.aliases.ignored.contains(address) },
            set: { isOn in app.update(account.id) { if isOn { $0.aliases.ignored.remove(address) } else { $0.aliases.ignored.insert(address) } } })
    }

    private func add() {
        guard let address = AliasSettings.address(from: text) else {
            isWrong = true
            return
        }
        isWrong = false
        text = ""
        app.update(account.id) { if !$0.aliases.added.contains(address), $0.aliases.added.count < 200 { $0.aliases.added.append(address) } }
    }
}

private struct AliasRow: View {
    let address: String
    let detail: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(address).lineLimit(1)
            Text(detail).font(.callout).foregroundStyle(.secondary)
        }
    }
}

extension AppModel.SignInProblem {
    fileprivate var text: String {
        switch self {
        case .wrongPassword: "The server didn't accept this username and password."
        case .notFound: "There's no JMAP mail server at this address. Check the server name."
        case .insecure: "This server's address isn't secure. Use one that starts with https."
        case .unreachable: "Can't reach the server. Check your connection and the server name."
        case .alreadyAdded: "You've already added this account."
        case .needsAppPassword: "Google didn't accept this address and password. It has to be an app password, not your normal one. A work or school account may not allow them."
        case .hidesAllMail: "Gmail hides \"All Mail\" from mail programs. In Gmail's settings, under Labels, turn on \"Show in IMAP\" for it."
        case .confirmHost(let host): "Mail for this address is handled by \(host). Your password will be sent there."
        }
    }
}
