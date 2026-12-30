import BerryDataSourceKit
import BerryDriverKit
import BerryKeyValueKit
import BerryStore
import BerryTunnel
import SwiftUI

/// The form of a connection and the question that can lead to it. Kept out of
/// `WorkspaceView.body` so the compiler type-checks them on their own.
struct ConnectionForms: ViewModifier {
    let viewModel: WorkspaceViewModel
    /// The window this is on, as `WorkspaceViewModel.sshPlace`.
    let place: String?
    @Binding var target: ConnectionSheetTarget?
    @State private var opened = OpenedForm()

    private var isHere: Bool { viewModel.sshPlace == place }

    func body(content: Content) -> some View {
        content
            .onChange(of: viewModel.protectionToEdit) { _, profile in
                guard let profile, isHere else { return }
                viewModel.protectionToEdit = nil
                target = .edit(profile, .advanced)
            }
            .onChange(of: viewModel.protectionToConfirm) { _, profile in
                guard let profile, isHere else { return }
                viewModel.protectionToConfirm = nil
                list(first: profile.id)
            }
            .sheet(item: $target, onDismiss: { opened.kept = nil }) { target in sheet(target) }
            .modifier(ConnectionQuestionAlert(
                viewModel: viewModel, place: place, onConfirm: { list(after: $0, first: $0.profile.id) }, onCheck: { target = .edit($0, .general) }))
            .modifier(ServerQuestionAlert(viewModel: viewModel, place: place) { target = .edit($0, .sshTunnel) })
    }

    private func list(after question: ConnectionQuestion? = nil, first: UUID?) {
        if let unconfirmed = viewModel.unconfirmedConnections(after: question, first: first) {
            target = .confirm(unconfirmed)
        } else {
            // Another window was faster.
            target = nil
            if let question { viewModel.connect(after: question, withoutSecrets: false) }
        }
    }

    @ViewBuilder
    private func sheet(_ target: ConnectionSheetTarget) -> some View {
        if case .confirm(let unconfirmed) = target {
            ConfirmConnectionsSheet(viewModel: viewModel, unconfirmed: unconfirmed)
        } else {
            form(target)
        }
    }

    /// Bound to an item so that each profile gets a fresh sheet with its own
    /// fields.
    private func form(_ target: ConnectionSheetTarget) -> some View {
        let review = opened.review(for: target.id) {
            var made = viewModel.review(of: target)
            if made.hasUnconfirmed { made.confirm = { list(first: target.profile?.id) } }
            return made
        }
        // One `DriverID` covers the three driver families, so their lists can
        // be joined.
        let drivers: [DriverID] = DriverRegistry.registered + DataSourceRegistry.registered + KeyValueRegistry.registered
        let profile = review.profile ?? target.profile
        return ConnectionSheet(
            profile: profile,
            availableDrivers: drivers.sorted { $0.rawValue < $1.rawValue },
            onTest: { config, typed in await viewModel.testConnection(config, typed: typed) },
            onSave: { await viewModel.saveEdited(profile: $0, secrets: $1, opened: profile) },
            tab: target.tab,
            takesHostApart: target.takesHostApart,
            review: review
        )
    }

    /// What the open form was told. It reads the store and checks a seal, so
    /// it is made once and not whenever the window is drawn again.
    @MainActor
    private final class OpenedForm {
        var kept: (id: String, review: ConnectionReview)?

        func review(for id: String, _ make: () -> ConnectionReview) -> ConnectionReview {
            if let kept, kept.id == id { return kept.review }
            let made = make()
            kept = (id, made)
            return made
        }
    }
}

extension WorkspaceViewModel {
    func review(of target: ConnectionSheetTarget) -> ConnectionReview {
        var review = review(of: target.profile)
        // The connection was read again, and the tunnel is not saved yet.
        if case .edit(_, .sshTunnel) = target { review.profile = review.profile?.withTunnel }
        return review
    }
}

/// The question about the server of the database.
private struct ServerQuestionAlert: ViewModifier {
    let viewModel: WorkspaceViewModel
    /// The window this is on, as `WorkspaceViewModel.sshPlace`.
    let place: String?
    let editTunnel: (ConnectionProfile) -> Void

    private var isHere: Bool { viewModel.sshPlace == place }

    func body(content: Content) -> some View {
        content.sheet(item: Binding(
            get: { isHere ? viewModel.serverQuestion : nil },
            set: { if $0 == nil { viewModel.dismissServerQuestion() } }
        ), onDismiss: {
            // The editor opens after this sheet is gone.
            if let profile = viewModel.takeTunnelToEdit() { editTunnel(profile) }
        }) { question in
            ServerQuestionSheet(question: question, connection: viewModel.askedConnectionName) {
                viewModel.answer(question, with: $0)
            }
        }
    }
}

/// Shows `quickActionError` over the window that
/// `WorkspaceViewModel.quickActionErrorPlace` names.
struct ActionErrorAlert: ViewModifier {
    let viewModel: WorkspaceViewModel
    let place: String?

    func body(content: Content) -> some View {
        let shown = viewModel.quickActionError
        // Read with each error, since nothing is told when the window closes.
        let isHere = viewModel.quickActionErrorPlace == place
        content.alert(
            L("Couldn't complete the action"),
            isPresented: Binding(
                get: { isHere && viewModel.quickActionError != nil },
                set: { if !$0 { viewModel.quickActionError = nil } }
            )
        ) {
            Button(L("OK"), role: .cancel) {}
        } message: {
            Text(shown ?? "")
        }
    }
}

/// What the form says of a connection that is not confirmed, and the ways out
/// besides saving it.
struct ConnectionReviewNotice: View {
    @Binding var review: ConnectionReview
    /// Whether to save the form as it is now deletes the stored texts of the
    /// routines. It is said here because each tab can change the protection.
    let deletesTexts: Bool
    @State private var problem: String?

    var body: some View {
        if let notice = review.notice {
            VStack(alignment: .leading, spacing: 6) {
                Label(notice, systemImage: "exclamationmark.shield")
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    if let confirm = review.confirm {
                        Button(review.usesSavedSecrets ? L("Use the Saved Settings…") : L("Use the Saved Passwords…"), action: confirm)
                    }
                    if let keep = review.keepStrictest {
                        Button(L("Keep the Strictest Settings")) { settle(keep) }
                    }
                }
                .controlSize(.small)
                if review.strictestDeletesTexts {
                    if review.keepStrictest != nil {
                        AnnotationCaption(L("“Keep the Strictest Settings” also deletes the stored text of functions, procedures and triggers."))
                    }
                    if deletesTexts { AnnotationCaption(ConnectionReview.savingDeletesTexts) }
                }
                if let problem {
                    Label(problem, systemImage: "exclamationmark.triangle")
                        .font(.callout)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.top, 8)
        }
    }

    /// The notice stays, with its ways out, until the settings are stored.
    private func settle(_ keep: @MainActor () throws -> Void) {
        do {
            try keep()
            problem = nil
            (review.notice, review.confirm, review.keepStrictest) = (nil, nil, nil)
            review.strictestDeletesTexts = false
        } catch {
            problem = error.localizedDescription
        }
    }
}

/// The connections that do not read as the app saved them.
struct UnconfirmedConnections: Identifiable {
    let id = UUID()
    let connections: [SealedConnection]
    /// Those that start unchecked because nobody asked about them: one answer
    /// for a long list is not to take a new address along unseen.
    var leftOut: Set<UUID> = []
    /// What stopped the connect that is to go on afterwards.
    var question: ConnectionQuestion?
}

/// Has the owner of the Mac confirm connections as they are stored, once for
/// all that stay checked.
struct ConfirmConnectionsSheet: View {
    let viewModel: WorkspaceViewModel
    private let question: ConnectionQuestion?
    @State private var hasLeftOut: Bool
    @State private var connections: [SealedConnection]
    @State private var leftOut: Set<UUID>
    @State private var isAsking = false
    /// Why the last answer did not confirm everything.
    @State private var problem: String?
    @Environment(\.dismiss) private var dismiss

    init(viewModel: WorkspaceViewModel, unconfirmed: UnconfirmedConnections) {
        self.viewModel = viewModel
        question = unconfirmed.question
        _hasLeftOut = State(initialValue: !unconfirmed.leftOut.isEmpty)
        _connections = State(initialValue: unconfirmed.connections)
        _leftOut = State(initialValue: unconfirmed.leftOut)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L("Use the Saved Passwords and Settings")).font(.title2).fontWeight(.semibold)
            Text(L("BerryDB cannot tell whether these connections are as you saved them. That is usual after you restored a backup, moved to a new Mac or used an earlier version of BerryDB."))
                .fixedSize(horizontal: false, vertical: true)
            Text(L("Check where each one goes, and uncheck what you do not recognize. Then confirm with Touch ID or the password of this Mac, once for all of them. No password has to be typed again."))
                .fixedSize(horizontal: false, vertical: true)
            if hasLeftOut {
                HStack {
                    Text(L("Connections that BerryDB did not ask about start unchecked."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button(L("Select All")) { leftOut = [] }
                        .controlSize(.small)
                        .disabled(leftOut.isEmpty)
                }
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(connections, id: \.stored.id) { connection in
                        UnconfirmedConnectionRow(connection: connection, isChosen: isChosen(connection.stored.id))
                    }
                }
                .padding(12)
            }
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
            if let problem {
                Label(problem, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if question == nil {
                Text(L("In a window that is connected, this counts from the next connect."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button(L("Cancel")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(L("Confirm…")) { Task { await confirm() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(isAsking || chosen.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 540, height: 560)
    }

    private var chosen: [SealedConnection] { connections.filter { !leftOut.contains($0.stored.id) } }

    private func isChosen(_ id: UUID) -> Binding<Bool> {
        Binding(
            get: { !leftOut.contains(id) },
            set: { isOn in leftOut = isOn ? leftOut.subtracting([id]) : leftOut.union([id]) }
        )
    }

    private func confirm() async {
        let shown = chosen
        problem = nil
        isAsking = true
        defer { isAsking = false }
        let answer: Set<UUID>?
        do {
            answer = try await viewModel.confirmConnections(shown)
        } catch {
            problem = error.localizedDescription
            return
        }
        guard let confirmed = answer else { return }
        if confirmed.count < shown.count, let rest = viewModel.unconfirmedConnections(first: question?.profile.id) {
            connections = rest.connections
            leftOut = Set(rest.connections.map(\.stored.id))
            hasLeftOut = true
            problem = L("A connection changed while macOS asked. Check the list again.")
            return
        }
        dismiss()
        if let question, confirmed.contains(question.profile.id) { viewModel.connect(after: question, withoutSecrets: false) }
    }
}

private struct UnconfirmedConnectionRow: View {
    let connection: SealedConnection
    @Binding var isChosen: Bool

    var body: some View {
        Toggle(isOn: $isChosen) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: SSHSecretNeeded.shown(connection.stored.name)).fontWeight(.medium)
                if connection.wasChanged {
                    Label(L("Changed since it was saved in BerryDB"), systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                Text(verbatim: connection.stored.shownAddress).font(.caption.monospaced())
                Text(verbatim: connection.stored.shownProtection).font(.caption).foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(.leading, 4)
        }
        .toggleStyle(.checkbox)
    }
}
