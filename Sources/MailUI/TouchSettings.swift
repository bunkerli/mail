#if os(iOS)
import MailEngine
import MailPresentation
import SwiftUI

/// Where the settings open.
enum SettingsPage: String, Identifiable {
    case all, keys
    var id: Self { self }
}

struct TouchSettings: View {
    let app: AppModel
    @State private var path: [Page]
    @Environment(\.dismiss) private var dismiss

    enum Page: Hashable { case general, keys, newAccount, account(AccountID) }

    init(app: AppModel, page: SettingsPage = .all) {
        self.app = app
        _path = State(initialValue: page == .keys ? [.keys] : [])
    }

    var body: some View {
        NavigationStack(path: $path) {
            Form {
                Section("Accounts") {
                    // There are only ever a few.
                    ForEach(app.accounts) { account in
                        NavigationLink(value: Page.account(account.id)) {
                            HStack(spacing: 10) {
                                AccountIcon(letter: account.style.name.first, color: account.color.color)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(account.style.name).lineLimit(1)
                                    Text(account.email).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                                }
                            }
                        }
                    }
                    .onMove { from, to in
                        guard let index = from.first else { return }
                        app.moveAccount(app.accounts[index].id, to: to > index ? to - 1 : to)
                    }
                    NavigationLink(value: Page.newAccount) { Label("Add Account", systemImage: "plus") }
                }
                Section {
                    NavigationLink(value: Page.general) { Label("General", systemImage: "gearshape") }
                    NavigationLink(value: Page.keys) { Label("Keys", systemImage: "key") }
                }
            }
            .navigationTitle("Settings").navigationBarTitleDisplayMode(.inline)
            .toolbar { done }
            .navigationDestination(for: Page.self) { page in
                destination(page).navigationBarTitleDisplayMode(.inline).toolbar { done }
            }
        }
        .environment(app)
        .environment(\.openKeySettings, OpenKeySettings { path = [.keys] })
        // The first screen takes over once there's no account left.
        .onChange(of: app.accounts.isEmpty) { if app.accounts.isEmpty { dismiss() } }
        .onChange(of: path) { app.clearProblem() }
    }

    private var done: some View { Button("Done", systemImage: "checkmark") { dismiss() } }

    @ViewBuilder private func destination(_ page: Page) -> some View {
        switch page {
        case .general: GeneralSettings(app: app).navigationTitle("General")
        case .keys: KeySettings(model: app.keys).navigationTitle("Keys")
        case .newAccount: NewAccountForm(app: app) { path = [.account($0)] }.navigationTitle("Add Account")
        case .account(let id):
            if let account = app.accounts.first(where: { $0.id == id }) { TouchAccountPage(app: app, account: account) } else {
                Color.clear.onAppear { path = [] }
            }
        }
    }
}

private struct TouchAccountPage: View {
    let app: AppModel
    let account: StoredAccount
    @State private var part = Part.account
    private enum Part { case account, aliases, folders }

    var body: some View {
        Group {
            switch part {
            case .account: AccountDetails(app: app, account: account)
            case .aliases: AliasDetails(app: app, account: account)
            case .folders: FolderSettings(app: app, account: account)
            }
        }
        .safeAreaBar(edge: .top, spacing: 0) {
            Picker("Show", selection: $part) {
                Text("Account").tag(Part.account)
                Text("Aliases").tag(Part.aliases)
                Text("Folders").tag(Part.folders)
            }
            .pickerStyle(.segmented).padding(.horizontal, 16).padding(.vertical, 8)
        }
        .navigationTitle(account.style.name)
    }
}
#endif
