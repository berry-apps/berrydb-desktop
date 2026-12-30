import BerryCore
import BerryDriverKit
import SwiftUI

/// The accounts of a server and what each can do, with a "New User…" sheet
/// and the actions for one account. The other way round it lists the tables,
/// and who can reach the chosen one. A third side reviews all accounts at once.
struct UserManagementView: View {
    let session: Session?
    let model: DatabaseUsersModel
    let driver: DriverID
    let grantOptions: [GrantOption]
    /// The tables to choose from, as the sidebar lists them.
    let tables: [TableRef]
    let onReload: () -> Void
    let onDrop: (AccountInfo) async -> String?
    /// Nil where the engine has no such change.
    let passwordChange: (AccountInfo, AccountListing) -> PasswordChangeModel?
    let accessChange: (AccountInfo, AccountListing) -> AccessChangeModel?
    let designPreview: (UserDesign) -> [String]
    let designRejection: (UserDesign) -> String?
    let onCreate: (UserDesign) async -> String?

 /// Close this tool tab.
    let onClose: () -> Void
    @State private var dropError: String?
    @State private var droppingUser: AccountName?
    @State private var creating: NewAccount?
    @State private var changingPassword: PasswordChangeModel?
    @State private var changingAccess: AccessChangeModel?
    @State private var openingDatabases: LoginDatabasesModel?
    @State private var droppingLogin: LoginDrop?
    @State private var reconnecting: UserReconnectModel?

    private struct NewAccount: Identifiable {
        let id = UUID()
        /// The databases to open to it, nil where accounts are no logins.
        let databases: LoginDatabasesModel?
    }

    private struct LoginDrop: Identifiable {
        let account: AccountInfo
        let databases: LoginDatabasesModel

        var id: AccountName { account.name }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            content
            if let dropError {
                Divider()
                Label(dropError, systemImage: "xmark.octagon.fill")
                    .font(.caption).foregroundStyle(.red)
                    .padding(8)
            }
            Divider()
            footer
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear(perform: onReload)
        .sheet(item: $creating) { account in
            UserDesignerSheet(
                session: session,
                driver: driver,
                grantOptions: grantOptions,
                preview: designPreview,
                rejection: designRejection,
                databases: account.databases,
                onApply: { design in
                    let error = await onCreate(design)
                    // After an error too: MySQL keeps a user whose GRANT
                    // was refused.
                    reloadAfterChange()
                    return error
                },
                onClose: {
                    creating = nil
                    if account.databases?.hasSent == true { reloadAfterChange() }
                }
            )
        }
        .sheet(item: $changingPassword) { change in
            PasswordChangeSheet(session: session, model: change) {
                changingPassword = nil
                if change.hasSent { reloadAfterChange() }
            }
        }
        .sheet(item: $changingAccess) { change in
            AccessChangeSheet(session: session, model: change) {
                changingAccess = nil
                if change.hasSent { reloadAfterChange() }
            }
        }
        .sheet(item: $openingDatabases) { databases in
            LoginDatabasesSheet(session: session, model: databases) {
                openingDatabases = nil
                if databases.hasSent { reloadAfterChange() }
            }
        }
        .sheet(item: $droppingLogin) { drop in
            LoginDropSheet(session: session, account: drop.account, model: drop.databases) {
                droppingLogin = nil
                if drop.databases.hasSent { reloadAfterChange() }
            }
        }
        .sheet(item: $reconnecting) { reconnection in
            UserReconnectSheet(session: session, model: reconnection) {
                reconnecting = nil
                if reconnection.hasSent { reloadAfterChange() }
            }
        }
    }

    private var header: some View {
        HStack {
            Image(systemName: "person.2").accessibilityHidden(true)
            Text(L("Users")).font(.headline)
            if model.isLoading, model.listing != nil { ProgressView().controlSize(.small) }
            Spacer()
            Button {
                creating = NewAccount(databases: model.logins(for: nil))
            } label: {
                Label(L("New User…"), systemImage: "plus")
            }
            // Which kind of account the server takes is known with its list.
            .disabled(hasLogins && model.listing == nil && model.loadError == nil)
            .startsWrite()
            ReloadButton {
                dropError = nil
                onReload()
                if model.subject == .review { model.review.reload() }
            }
        }
        .padding(10)
    }

    @ViewBuilder
    private var content: some View {
        if let loadError = model.loadError {
            ContentUnavailableView(L("Couldn't load users"), systemImage: "xmark.octagon", description: Text(verbatim: loadError))
                .frame(maxHeight: .infinity)
        } else if model.listing == nil {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            VStack(spacing: 0) {
                // Above all sides, so that it keeps the keyboard when another
                // one is chosen.
                subjectPicker
                if model.subject == .review {
                    AccessReviewView(model: model.review, canOpen: { model.canOpen($0) }, open: { model.open($0) }) { risk in
                        let account = model.actionable(risk), remedy = model.review.remedy(for: risk)
                        if account != nil || remedy != nil {
                            actionMenu(for: risk.account) {
                                AccessRemedyItems(remedy: remedy, readAt: model.review.summary?.review.readAt)
                                if let account {
                                    Divider()
                                    actions(for: account, ofFinding: true)
                                }
                            }
                        }
                    } actionItems: { risk in
                        if let account = model.actionable(risk) {
                            Divider()
                            actions(for: account, ofFinding: true)
                        }
                    }
                } else {
                    sides
                }
            }
        }
    }

    private var subjectPicker: some View {
        Picker(L("Show"), selection: Binding { model.subject } set: { model.show($0) }) {
            Text(L("By user")).tag(DatabaseUsersModel.Subject.accounts)
            Text(L("By table")).tag(DatabaseUsersModel.Subject.tables)
            if model.review.source != nil { Text(L("Review")).tag(DatabaseUsersModel.Subject.review) }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .controlSize(.small)
        .frame(maxWidth: 360, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10)
        .padding(.top, 8)
    }

    private var sides: some View {
        GeometryReader { area in
            // Side by side only where the names on both sides stay readable.
            if area.size.width >= 620 {
                HStack(spacing: 0) {
                    list.frame(width: min(360, area.size.width * 0.4))
                    Divider()
                    detail.frame(maxWidth: .infinity)
                }
            } else {
                VStack(spacing: 0) {
                    list.frame(height: area.size.height * 0.45)
                    Divider()
                    detail.frame(maxHeight: .infinity)
                }
            }
        }
    }

    private var list: some View {
        @Bindable var model = model
        return VStack(spacing: 0) {
            VStack(spacing: 6) {
                TextField(model.subject == .accounts ? L("Filter users") : L("Filter tables"), text: $model.filter)
                    .textFieldStyle(.roundedBorder)
                if let scope = model.listing?.scope, let incomplete = UserAccessText.incomplete(scope), model.selection == nil {
                    AccessNote(text: incomplete, symbol: "exclamationmark.triangle.fill", color: .orange)
                }
            }
            .controlSize(.small)
            .padding(8)
            switch model.subject {
            case .accounts: accountList
            case .tables: tableList
            case .review: EmptyView()
            }
        }
    }

    private var hasLogins: Bool { session?.dialect is any LoginMapping }

    private var accountList: some View {
        let shown = model.shownAccounts
        return List(selection: Binding { model.selection } set: { model.select($0) }) {
            ForEach(shown.server) { accountRow($0) }
            if let database = shown.database.first?.name.database {
                Section(L("Only in the database “\(database)”")) {
                    ForEach(shown.database) { accountRow($0) }
                }
            }
        }
        .listStyle(.inset)
        .overlay {
            if shown.server.isEmpty, shown.database.isEmpty {
                ContentUnavailableView(
                    L("No users"), systemImage: "person.2", description: Text(L("No user matches."))
                )
            }
        }
    }

    private func accountRow(_ account: AccountInfo) -> some View {
        HStack(spacing: 6) {
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: account.name.text).lineLimit(1).truncationMode(.middle)
                Text(verbatim: UserAccessText.summary(account)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 4)
            actionMenu(for: account.name) { actions(for: account) }
        }
        .tag(account.name)
        .contextMenu { actions(for: account) }
    }

    @ViewBuilder
    private func actionMenu(for account: AccountName, @ViewBuilder _ items: () -> some View) -> some View {
        if droppingUser == account {
            ProgressView().controlSize(.mini)
        } else {
            Menu {
                items()
            } label: {
                Image(systemName: "ellipsis.circle").accessibilityLabel(L("Actions for \(account.text)"))
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
        }
    }

    /// - Parameter ofFinding: without what no role has, such as a password. In
    ///   the list of accounts the menu says why it cannot be changed.
    @ViewBuilder
    private func actions(for account: AccountInfo, ofFinding: Bool = false) -> some View {
        let isRole = ofFinding && account.kind == .role
        if !isRole, session?.dialect is any AccessChanging {
            let accessRefusal = UserAccessText.accessRefusal(account)
            Button(L("Change Access…")) { changeAccess(of: account) }
                .disabled(accessRefusal != nil)
                .startsWrite()
            if let accessRefusal { Text(verbatim: accessRefusal) }
        }
        if !isRole, session?.dialect is any PasswordChanging {
            let passwordRefusal = UserAccessText.passwordRefusal(account)
            Button(L("Change Password…")) {
                guard let listing = model.listing else { return }
                changingPassword = passwordChange(account, listing)
            }
            .disabled(passwordRefusal != nil)
            .startsWrite()
            if let passwordRefusal { Text(verbatim: passwordRefusal) }
        }
        let isLogin = hasLogins && LoginDatabasesModel.isLogin(account)
        if isLogin {
            Button(L("Choose Databases…")) { openingDatabases = model.logins(for: account.name) }
                .startsWrite()
        }
        if hasLogins, account.kind == .databaseUser(orphaned: true) {
            Button(L("Connect to a Login…")) { reconnecting = model.reconnection(of: account) }
                .startsWrite()
        }
        if !isRole, session?.dialect is any PasswordChanging { Divider() }
        let refusal = UserAccessText.dropRefusal(account, in: model.listing)
        Group {
            if isLogin {
                Button(L("Drop Login…"), role: .destructive) {
                    droppingLogin = model.logins(for: account.name).map { LoginDrop(account: account, databases: $0) }
                }
            } else {
                Button(account.kind == .role ? L("Drop Role") : L("Drop User"), role: .destructive) { drop(account) }
            }
        }
        .disabled(droppingUser != nil || refusal != nil)
        .startsWrite()
        // A line of a menu is always visible, where a tooltip is not.
        if let refusal { Text(verbatim: refusal) }
        ReadOnlyMenuNote()
    }

    private func changeAccess(of account: AccountInfo) {
        guard let listing = model.listing else { return }
        changingAccess = accessChange(account, listing)
    }

    private func drop(_ account: AccountInfo) {
        guard droppingUser == nil else { return }
        droppingUser = account.name
        Task {
            dropError = await onDrop(account)
            droppingUser = nil
            if dropError == nil { reloadAfterChange() }
        }
    }

    private func reloadAfterChange() {
        model.review.accountsWereChanged()
        onReload()
    }

    private var tableList: some View {
        let shown = tables.filter { model.filter.isEmpty || Self.name(of: $0).localizedStandardContains(model.filter) }
        return List(shown, id: \.self, selection: Binding { model.table } set: { model.select($0) }) { table in
            Text(verbatim: Self.name(of: table)).lineLimit(1).truncationMode(.middle)
        }
        .listStyle(.inset)
    }

    private static func name(of table: TableRef) -> String {
        [table.database, table.name].compactMap { $0 }.joined(separator: ".")
    }

    @ViewBuilder
    private var detail: some View {
        switch model.subject {
        case .accounts:
            reading(model.access, hint: L("Choose a user to see what it can do.")) { access in
                AccountAccessView(
                    access: access, readAt: model.readAt, open: { model.open($0) },
                    onChange: session?.dialect is any AccessChanging ? { changeAccess(of: access.account) } : nil,
                    databases: model.databases, onOpenDatabases: { openingDatabases = model.logins(for: access.account.name) }
                ) {
                    (session?.dialect as? any AccountReading).map(access.statements) ?? []
                }
                // The filter is for the objects of one account.
                .id(access.account.name)
            }
        case .tables:
            reading(model.tableAccess, hint: L("Choose a table to see who can reach it.")) { access in
                if let table = model.table, let scope = model.listing?.scope {
                    TableAccessView(
                        table: table, access: model.shown(access), scope: scope, readAt: model.readAt, open: { model.open($0) }
                    )
                    .id(table)
                }
            }
        case .review: EmptyView()
        }
    }

    @ViewBuilder
    private func reading<Value>(
        _ reading: DatabaseUsersModel.Reading<Value>, hint: String, @ViewBuilder _ content: (Value) -> some View
    ) -> some View {
        switch reading {
        case .none:
            Text(verbatim: hint).foregroundStyle(.secondary).multilineTextAlignment(.center).padding()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .running:
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed(let message):
            ContentUnavailableView(L("Access could not be read"), systemImage: "xmark.octagon", description: Text(verbatim: message))
                .frame(maxHeight: .infinity)
        case .read(let value):
            content(value)
        }
    }

    private var footer: some View {
        @Bindable var model = model
        let shown = model.shownAccounts
        return HStack {
            // They are of the list, and a review leaves none of them out. A
            // list that was not read has no number, which is not zero.
            if model.subject != .review, model.listing != nil {
                Text(L("\(shown.server.count + shown.database.count) users")).font(.caption).foregroundStyle(.secondary)
                Toggle(L("Show system accounts"), isOn: $model.showsSystemAccounts)
                    .toggleStyle(.checkbox).controlSize(.small)
                    .help(L("\(model.hiddenSystemCount) hidden"))
            }
            Spacer()
            Button(L("Close")) { onClose() }
                .keyboardShortcut(.cancelAction)
        }
        .padding(10)
    }
}
