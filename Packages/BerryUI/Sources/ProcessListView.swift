import AppKit
import BerryCore
import BerryDriverKit
import SwiftUI

/// The server's sessions, those that need attention first, with the actions
/// that cancel a statement or end a session. The list and those statements
/// run on the session's monitor connection, and the app's own sessions
/// cannot be ended here.
///
/// The model belongs to the workspace, since this view is on screen only
/// while its tab is in front.
struct ProcessListView: View {
    @Bindable private var model: ProcessListModel
    @State private var showsHelp = false
    /// Beside another tab or the assistant the choice of sessions gets a line
    /// of its own.
    @State private var isNarrow = false
    /// Too low a pane for the chart above the list and the details below it.
    @State private var isLow = false
    /// Low enough that the details take their room from the list.
    @State private var isTight = false
    private let onClose: () -> Void

    init(model: ProcessListModel, onClose: @escaping () -> Void) {
        self.model = model
        self.onClose = onClose
    }

    var body: some View {
        VStack(spacing: 0) {
            if let plan = model.plan {
                SessionPlanView(plan: plan) { model.closePlan() }
            } else {
                sessions
            }
            Divider()
            footer
        }
        .onGeometryChange(for: Bool.self) { $0.size.height < 460 } action: { isLow = $0 }
        .onGeometryChange(for: Bool.self) { $0.size.height < 620 } action: { isTight = $0 }
        .background(WindowSightObserver { model.isAway = $0 })
        .onAppear { model.appear() }
        .onDisappear { model.disappear() }
    }

    @ViewBuilder
    private var sessions: some View {
        header
        Divider()
        // A low pane has room for one of the two bars that name the moment.
        if !model.history.moments.isEmpty, !isLow || model.past == nil {
            ActivityChart(model: model, isLow: isLow)
            Divider()
        }
        notices
        content.frame(maxWidth: .infinity, minHeight: 28, maxHeight: .infinity)
        if let entry = model.selected {
            Divider()
            SessionDetailView(model: model, entry: entry)
                .frame(maxHeight: detailHeight(of: entry))
                .layoutPriority(1)
        }
    }

    private func detailHeight(of entry: SessionEntry) -> CGFloat {
        if isTight { return 150 }
        // A bar of progress takes a line off the statement below it.
        return entry.session.progress == nil || model.ended != nil ? 210 : 250
    }

    // MARK: Header

    private var header: some View {
        // One layout or the other around the same views: the search field
        // keeps the keyboard while the width changes.
        let lines = isNarrow
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: BerryTheme.Space.xs))
            : AnyLayout(HStackLayout(spacing: BerryTheme.Space.sm))
        return lines {
            HStack(spacing: BerryTheme.Space.sm) {
                ViewThatFits(in: .horizontal) {
                    scopes.pickerStyle(.segmented).fixedSize()
                    scopes.pickerStyle(.menu).fixedSize()
                }
                if isNarrow { actions }
            }
            .layoutPriority(1)
            HStack(spacing: BerryTheme.Space.sm) {
                if model.options.scope != .blocking { filters }
                if !isNarrow { actions }
            }
        }
        .padding(10)
        // The width of the pane, not that of what does not fit it.
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: Bool.self) { $0.size.width < 480 } action: { isNarrow = $0 }
    }

    @ViewBuilder
    private var actions: some View {
        Spacer(minLength: 0)
        if model.state == .loading { ProgressView().controlSize(.small) }
        ReloadButton { model.reloadOnRequest() }
            .fixedSize()
            .disabled(model.state == .loading)
        Button {
            showsHelp = true
        } label: {
            Image(systemName: "questionmark.circle").accessibilityLabel(L("About this list"))
        }
        .buttonStyle(.borderless)
        .help(L("About this list"))
        .popover(isPresented: $showsHelp, arrowEdge: .bottom) {
            Text(L("BerryDB's own sessions are marked and cannot be ended here. Behind a connection pooler in transaction mode a session's process ID can change between statements, so one of BerryDB's own sessions may appear unmarked. Ending any session asks for confirmation first."))
                .font(.callout)
                .frame(width: 320, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .padding(12)
        }
    }

    private var scopes: some View {
        Picker(L("Show"), selection: $model.options.scope) {
            ForEach(SessionScope.allCases, id: \.self) { scope in
                let blocked = model.blocking.blockedCount
                Text(scope == .blocking && blocked > 0 ? "\(scope.title) (\(blocked))" : scope.title)
            }
        }
        .labelsHidden()
    }

    /// The tree is short and cut short by nothing: a hidden row would leave
    /// those below it without their cause.
    @ViewBuilder
    private var filters: some View {
        HStack(spacing: 4) {
            Image(systemName: "magnifyingglass").accessibilityHidden(true).foregroundStyle(.secondary)
            TextField(L("Search sessions"), text: $model.options.search).textFieldStyle(.plain)
        }
        .padding(.horizontal, 6)
        .frame(minWidth: 60, idealWidth: 200, maxWidth: 260, minHeight: BerryTheme.Metric.control)
        .background(BerryTheme.bento, in: RoundedRectangle(cornerRadius: BerryTheme.Radius.control))
        Menu {
            Picker(L("Group by"), selection: $model.options.grouping) {
                Text(L("No Groups")).tag(SessionGrouping?.none)
                ForEach(SessionGrouping.allCases, id: \.self) { Text($0.title).tag(SessionGrouping?.some($0)) }
            }
            .pickerStyle(.inline)
            Divider()
            Toggle(L("Hide BerryDB's Own Sessions"), isOn: $model.options.hidesOwn)
        } label: {
            Text(model.options.grouping.map { L("By \($0.title)") } ?? L("Group"))
        }
        .fixedSize()
    }

    // MARK: Notices

    @ViewBuilder
    private var notices: some View {
        if let past = model.past {
            notice(
                L("This is the list of \(ProcessListText.time(past.moment.readAt)). Nothing can be done with it."),
                symbol: "clock.arrow.circlepath", color: .accentColor
            ) {
                Button(L("Back to Now")) { model.showNow() }
            }
        } else if case .failed(let message) = model.state, model.hasStopped, let listing = model.listing {
            notice(
                L("Refreshing stopped after \(model.failures) failed reads. This list is from \(ProcessListText.time(listing.readAt)), so nothing can be done with it: \(message)"),
                symbol: "wifi.exclamationmark", color: .red
            ) {
                Button(L("Resume")) { model.reloadOnRequest() }
            }
        } else if case .failed(let message) = model.state, let listing = model.listing {
            notice(
                L("This list is from \(ProcessListText.time(listing.readAt)). It could not be read again, so nothing can be done with it: \(message)"),
                symbol: "wifi.exclamationmark", color: .red
            ) {
                Button(L("Try Again")) { model.reloadOnRequest() }
            }
        }
        if model.blocking.blockedCount > 0, model.options.scope != .blocking {
            notice(ProcessListText.blocked(model.blocking), symbol: "lock.trianglebadge.exclamationmark.fill", color: .orange) {
                Button(L("Show Who Blocks Whom")) { model.options.scope = .blocking }
            }
        }
        if model.options.scope == .blocking {
            if let waits = model.listing?.lockWaits { lockWaitNotices(waits) }
            let notes = ProcessListText.notes(on: model.blocking, waits: model.listing?.lockWaits) { model.entriesByID[$0] != nil }
            ForEach(notes, id: \.self) { notice($0, symbol: "info.circle", color: .secondary) {} }
        }
        if let error = model.actionError {
            notice(error, symbol: "xmark.octagon.fill", color: .red) {}
        }
        if let privilege = model.listing?.access.missingViewPrivilege {
            notice(
                L("Your login lacks \(privilege), so the server leaves out sessions of others or what they do."),
                symbol: "eye.slash", color: .secondary
            ) { grantButton(privilege) }
        }
        if let failure = model.listing?.access.listFailure {
            notice(
                L("The server did not answer the full list, so open transactions and waits for a row are not known: \(failure)"),
                symbol: "exclamationmark.triangle", color: .orange
            ) {}
        }
    }

    @ViewBuilder
    private func lockWaitNotices(_ waits: LockWaits) -> some View {
        if let privilege = waits.missingPrivilege {
            notice(
                L("Your login lacks \(privilege), so the server does not say who blocks whom."), symbol: "eye.slash", color: .secondary
            ) { grantButton(privilege) }
        } else if !waits.isRead {
            notice(L("The server did not say who blocks whom. Reload to ask again."), symbol: "clock.badge.exclamationmark", color: .orange) {}
        } else if waits.omitsTableLocks {
            notice(
                L("This server does not report who holds a table that others wait to change or to read, so such a wait is listed without its cause."),
                symbol: "info.circle", color: .secondary
            ) {}
        }
    }

    @ViewBuilder
    private func grantButton(_ privilege: String) -> some View {
        if let grant = model.grantStatement(for: privilege) {
            CopyTextButton(title: L("Copy Statement for the Administrator"), text: grant)
        }
    }

    private func notice<Actions: View>(
        _ text: String, symbol: String, color: Color, @ViewBuilder actions: () -> Actions
    ) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: BerryTheme.Space.sm) {
                Image(systemName: symbol).accessibilityHidden(true).foregroundStyle(color)
                Text(text).font(.callout).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                actions().controlSize(.small)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            Divider()
        }
        .accessibilityElement(children: .contain)
    }

    // MARK: List

    @ViewBuilder
    private var content: some View {
        if let past = model.past, past.reading == nil {
            ContentUnavailableView(
                L("Only the numbers of this moment are left"), systemImage: "clock.arrow.circlepath",
                description: Text(L("The oldest lists are let go when they take too much memory."))
            )
        } else if model.listing == nil {
            if case .failed(let message) = model.state {
                ContentUnavailableView {
                    Label(L("Could not load the server's sessions"), systemImage: "exclamationmark.triangle")
                } description: {
                    Text(message)
                } actions: {
                    Button(L("Try Again")) { model.reloadOnRequest() }
                }
            } else {
                ProgressView(L("Loading…"))
            }
        } else if model.options.scope == .blocking, model.blocking.blockedCount == 0 {
            let waiting = model.sessions.filter(\.waitsForLock).count
            nothing(ProcessListText.nobodyBlocked(access: access, waiting: waiting, cleared: model.past == nil ? model.clearedAt : nil))
        } else if model.options.scope == .blocking {
            outline(.blocking(model.blocking, model.entriesByID)).id(SessionScope.blocking)
        } else if !model.arrangement.groups.isEmpty {
            outline(.list(model.arrangement))
        } else if !model.options.search.trimmingCharacters(in: .whitespaces).isEmpty {
            ContentUnavailableView(
                L("No session matches"), systemImage: "magnifyingglass",
                description: Text(L("Look for a user, an application, a database, a client or a part of the statement."))
            )
        } else if model.sessions.isEmpty || model.options.scope == .all {
            nothing(ProcessListText.noOtherSessions(access: access))
        } else {
            nothing(ProcessListText.nothingNeedsAttention(access: access))
        }
    }

    private var access: ActivityAccess { model.listing?.access ?? ActivityAccess() }

    private func nothing(_ note: ProcessListText.Note) -> some View {
        ContentUnavailableView(note.title, systemImage: note.symbol, description: Text(note.description))
    }

    private func outline(_ content: SessionOutlineView.Content) -> some View {
        SessionOutlineView(
            content: content, progress: model.past == nil ? model.progress : [:], ended: model.ended?.session.key,
            order: model.options.order, selection: model.selection,
            onSelect: { model.selection = $0 }, onSort: { model.options.order = $0 }, menu: menu
        )
        .opacity(model.isStale ? 0.6 : 1)
    }

    private func menu(for entry: SessionEntry) -> [SessionOutlineView.MenuItem] {
        let session = entry.session
        let actions: [SessionAction] = model.activity?.cancel == nil ? [.endSession] : [.cancelStatement, .endSession]
        var items = actions.map { action in
            SessionOutlineView.MenuItem(title: ProcessListText.title(of: action), isEnabled: model.canSend(action, to: session)) {
                model.selection = session.key
                Task { await model.send(action, to: session) }
            }
        }
        if model.showsPlans {
            items.insert(SessionOutlineView.MenuItem(title: L("Show Plan"), isEnabled: model.canShowPlan(of: session)) {
                model.selection = session.key
                model.showPlan(of: session)
            }, at: 0)
        }
        items.append(SessionOutlineView.MenuItem(title: L("Copy Statement"), isEnabled: !entry.statement.isEmpty) {
            GridCopy.write(entry.statement, formulaProtected: false)
        })
        return items
    }

    // MARK: Footer

    private var footer: some View {
        HStack(spacing: BerryTheme.Space.sm) {
            if model.plan == nil, let listing = model.listing {
                let isBlocking = model.options.scope == .blocking
                Text(isBlocking ? ProcessListText.blocked(model.blocking) : ProcessListText.summary(of: model.arrangement))
                    .lineLimit(1).truncationMode(.tail)
                if !isBlocking, model.arrangement.hidden.count > 0 {
                    Button(L("Show All")) { model.showAll() }.buttonStyle(.link)
                }
                Spacer()
                Text(L("Read at \(ProcessListText.time(listing.readAt))"))
            } else {
                Spacer()
            }
            // Escape presses this button from the search field as well. 53
            // is its key code.
            Button(L("Close")) {
                let event = NSApp.currentEvent
                if model.closes(onEscape: event?.type == .keyDown && event?.keyCode == 53) { onClose() }
            }
            .keyboardShortcut(.cancelAction)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(10)
    }
}

struct CopyTextButton: View {
    let title: String
    let text: String

    var body: some View {
        Button(title, systemImage: "doc.on.doc") { GridCopy.write(text, formulaProtected: false) }
            .help(text)
    }
}

