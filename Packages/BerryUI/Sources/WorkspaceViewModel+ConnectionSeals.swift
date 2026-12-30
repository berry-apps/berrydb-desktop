import BerryCore
import BerryCredentials
import BerryDriverKit
import BerryGraph
import BerryStore
import BerryTunnel
import Foundation
import SwiftUI

/// What stopped a connect before anything was sent, for the person to decide.
struct ConnectionQuestion: Equatable {
    enum Reason {
        /// The address changed since the app saved it.
        case changed
        /// The app never sealed it, as after a backup of an earlier version.
        case neverSealed
        /// The Keychain did not give the key to check with.
        case locked
    }

    let reason: Reason
    let profile: ConnectionProfile
    let target: DatabaseWorkspaceTarget?
    /// Whether the owner of the Mac can be asked, who then confirms the
    /// connection as it is stored.
    var canConfirm = false

    private var isFile: Bool { profile.opensFile }

    /// Short enough for an alert. The list that is confirmed shows it whole.
    private var address: String {
        let lines = profile.shownAddress.split(separator: "\n")
        var short: [String] = lines.prefix(12).map { line -> String in
            line.count > 200 ? "\(line.prefix(200))…" : String(line)
        }
        if lines.count > 12 { short.append("…") }
        return short.joined(separator: "\n")
    }

    var title: String { reason == .locked ? L("The Keychain Is Not Available") : L("Check This Connection") }

    var message: String {
        let parts: [String] = switch reason {
        case .changed:
            [L("“\(profile.name)” was changed since it was saved in BerryDB. No saved password was sent. It now goes to:"), address, next, stop]
        case .neverSealed:
            [L("BerryDB does not know “\(profile.name)” yet, for example because you restored a backup, moved to a new Mac or used an earlier version of BerryDB. No saved password was sent. It goes to:"), address, next, stop]
        case .locked:
            [L("BerryDB could not read its key, so it cannot tell whether “\(profile.name)” was changed. Restart the Mac and try again. You can also connect without the saved passwords, with the strictest protection, which works where the server asks for none. It goes to:"), address]
        }
        return parts.joined(separator: "\n\n")
    }

    private var stop: String { L("If you do not recognize it, choose Cancel. Nothing is sent then.") }

    private var next: String {
        switch (canConfirm, isFile) {
        case (true, false): L("If this is right, you can use the saved passwords again. Touch ID or the password of this Mac confirms it.")
        case (true, true): L("If this is right, confirm it with Touch ID or the password of this Mac.")
        case (false, false): L("If this is right, open the connection, type its password again if it has one, and save. To use the saved passwords instead, set a password for your Mac account in System Settings and connect again.")
        case (false, true): L("If this is right, open the connection and save it.")
        }
    }

    var confirmTitle: String { isFile ? L("Confirm…") : L("Use the Saved Passwords…") }
}

extension ConnectionProfile {
    /// Where the connection leads and as whom, one part to a line, with all
    /// that the seal of the address covers. A server comes before its user,
    /// whose name can hold any text.
    var shownAddress: String {
        var lines: [String] = []
        func add(_ name: String, _ value: String?) {
            if let value, !value.isEmpty { lines.append("\(name): \(value)") }
        }
        if opensFile {
            lines.append(shownFile(.file) ?? "")
        } else {
            lines.append(shownServer)
            add(L("File path"), shownFile(.file))
            add(L("Username"), username)
            for host in (mongoAdditionalHosts ?? "").split(separator: ",") { add("+", ServerAddressRule.withoutPassword(String(host))) }
            add("replicaSet", mongoReplicaSet)
            add("authSource", mongoAuthDatabase)
            add("authMechanism", mongoAuthMechanism)
            add("appName", mongoAppName)
            if elasticsearchAPIKeyEnabled { add("Elasticsearch", L("API Key")) }
            add("TLS", shownTLS)
        }
        add("CA", shownFile(.caCert))
        add("TLS certificate", shownFile(.clientCert))
        add("TLS key", shownFile(.clientKey))
        if sshEnabled {
            for host in sshJumpHosts {
                add("SSH", "\(ServerAddressRule.withoutPassword(host.host)):\(host.port) (\(host.username))")
                add("SSH key", shownFile(.jumpHostKey(host.id)))
                add("SSH key", host.agentKey)
                add("SSH certificate", shownFile(.jumpHostCertificate(host.id)))
            }
            let user = sshUsername.map { " (\($0))" } ?? ""
            let server = sshHost.map(ServerAddressRule.withoutPassword) ?? sshConfigHost ?? ""
            let serverPort = sshPort.map { ":\($0)" } ?? ""
            add("SSH", "\(server)\(serverPort)\(user)")
            if sshHost != nil { add("SSH config", sshConfigHost) }
            add("SSH password", sshPasswordServer)
            add("SSH key", shownFile(.sshKey))
            add("SSH key", sshAgentKey)
            add("SSH certificate", shownFile(.sshCertificate))
        }
        return lines.map(SSHSecretNeeded.shown).joined(separator: "\n")
    }

    /// A stored value that is none of the known ones is shown as it is: the
    /// connection is refused with it. What is remembered of the server is not
    /// shown, because it is forgotten when the address is confirmed.
    private var shownTLS: String {
        guard recognition != nil else { return tlsMode }
        return tlsIsAskedFor == true ? L("Automatic (the address asks for encryption)") : L("Automatic")
    }

    /// The same connection through an SSH tunnel that is still to be set up.
    /// What is known of the server counts for the way without one.
    var withTunnel: ConnectionProfile {
        var copy = self
        copy.sshEnabled = true
        copy.forgetServer()
        return copy
    }

    /// The path of a file, and the one its bookmark opens where that is
    /// another. Reads the bookmark alone and not the disk.
    private func shownFile(_ field: ProfileFileField) -> String? {
        let path = self[keyPath: field.path]
        guard !field.staysInPlace, let bookmark = self[keyPath: field.bookmark] else { return path }
        let target = URL.resourceValues(forKeys: [.pathKey], fromBookmarkData: bookmark)?.path
        guard let target, target != path else { return path }
        return path.map { "\($0) → \(target)" } ?? target
    }

    /// The name and what protects the connection, in the words of its form.
    var shownProtection: String {
        let level: String = switch protection.confirmation {
        case .never: L("Never")
        case .destructive: L("Before destructive statements")
        case .everyWrite: L("Before every write")
        }
        let label = environment.map { "“\($0.title)”" } ?? L("None")
        var parts: [String] = ["\(L("Label")): \(label)", "\(L("Ask before writing")): \(level)"]
        if isReadOnly { parts.append(L("Read-only")) }
        if asksForOwner { parts.append(L("Touch ID or the password of this Mac")) }
        if sshAcceptsNewHostKeys { parts.append(L("Trust new servers without asking")) }
        if historyEnabled { parts.append(L("Log queries to history")) }
        if !keepsRoutineTexts { parts.append(L("Does not keep the text of functions, procedures and triggers")) }
        return SSHSecretNeeded.shown(parts.joined(separator: " · "))
    }

    /// The database server the way a URL names it.
    private var shownServer: String {
        let shownPort = port.map { ":\($0)" } ?? ""
        let shownDatabase = database.map { "/\($0)" } ?? ""
        return "\(driverID)://\(shownHost ?? "")\(shownPort)\(shownDatabase)"
    }
}

/// What the form is told of a saved connection when it opens. It keeps this
/// until it closes, because its fields keep what they were filled with.
struct ConnectionReview {
    /// The connection as it was read and checked, to fill the form with.
    var profile: ConnectionProfile?
    var notice: String?
    /// The form uses the stored secrets for a test and names them in its
    /// fields. Those of a changed connection stay out of it.
    var usesSavedSecrets = true
    /// Stores the strictest protection that the form shows. Nil where the
    /// protection is confirmed.
    var keepStrictest: (@MainActor () throws -> Void)?
    /// Leads from the form to the list of what can be confirmed.
    var confirm: (@MainActor () -> Void)?
    /// Why the connection cannot be saved with these secrets.
    var refusal: @MainActor (ConnectionProfile, ConnectionSecrets) -> String? = { _, _ in nil }

    /// Whether the owner of the Mac can confirm the connection as it is.
    var hasUnconfirmed = false

    /// The stored connection keeps the texts of its routines, and the
    /// strictest protection that stands in for its own does not.
    var strictestDeletesTexts = false

    static var savingDeletesTexts: String {
        L("Saving the connection deletes the stored text of its functions, procedures and triggers.")
    }

    /// Whether to save `edited` deletes the stored texts of the routines. What
    /// stands in for a protection that is not confirmed is stored only once
    /// some of it was changed, as `WorkspaceViewModel.save` decides.
    ///
    /// - Parameter opened: what the fields of the form were filled with.
    func deletesTexts(saving edited: ConnectionProfile, opened: ConnectionProfile?) -> Bool {
        guard let opened, !edited.keepsRoutineTexts else { return false }
        return opened.keepsRoutineTexts || (strictestDeletesTexts && !edited.hasProtection(of: opened))
    }

    func savedSecret(_ kind: KeychainService.SecretKind, of id: UUID) -> String? {
        usesSavedSecrets ? KeychainService.readPassword(kind: kind, profileID: id) : nil
    }
}

extension ConnectionSecrets {
    /// The kinds of password that are not here. A key passphrase is not sent
    /// to a server, so it is not among them.
    var missingPasswords: [KeychainService.SecretKind] {
        let passwords: [(KeychainService.SecretKind, String?)] = [
            (.database, dbPassword), (.ssh, sshPassword), (.sshJumpHosts, sshJumpHosts),
            (.elasticsearchAPIKey, elasticsearchAPIKey),
        ]
        return passwords.filter { $0.1 == nil }.map { $0.0 }
    }
}

/// Every connect goes through `checked`, which reads the stored connection
/// again and works with what it read, and every save through a seal.
extension WorkspaceViewModel {
    struct CheckedConnection {
        let profile: ConnectionProfile
        var usesSavedSecrets = true
    }

    private func check(_ profile: ConnectionProfile) async -> ConnectionSeals.Check {
        guard let store, seals.isUsed else { return .passed(profile, unconfirmed: nil) }
        // A save that waits for a copy of its secrets can still be undone.
        if let writing = pendingSecretClones[profile.id] { await writing.value }
        let keeper = seals
        return await Task.detached { keeper.check(profile, in: store) }.value
    }

    /// The connection to open, nil when the person is asked about it first.
    func checked(_ profile: ConnectionProfile, target: DatabaseWorkspaceTarget?) async -> CheckedConnection? {
        switch await check(profile) {
        case .passed(let saved, let unconfirmed):
            if unconfirmed != nil { reloadProfiles() }
            // The saved passwords are used again. The person agreed to the
            // server while none was, by a way that nothing could check.
            if connectsWithoutSecrets?.id == saved.id { connectsWithoutSecrets = nil }
            if serverAnswers[saved.id]?.isWithoutSecrets == true { serverAnswers[saved.id] = nil }
            return CheckedConnection(profile: withServerAnswer(saved))
        case .locked:
            // What is remembered of the server cannot be checked either.
            var unchecked = profile
            unchecked.forgetServer()
            if let agreed = connectsWithoutSecrets, agreed.id == profile.id, agreed.shownAddress == unchecked.shownAddress {
                return CheckedConnection(profile: withServerAnswer(unchecked).withStrictProtection, usesSavedSecrets: false)
            }
            connectionQuestion = ConnectionQuestion(reason: .locked, profile: unchecked, target: target)
        case .changed(let saved):
            reloadProfiles()
            let reason: ConnectionQuestion.Reason = saved.wasChanged ? .changed : .neverSealed
            let canConfirm = OwnerAuthentication.isPossible
            connectionQuestion = ConnectionQuestion(
                reason: reason, profile: saved.profile, target: target, canConfirm: canConfirm)
        case .gone:
            // Deleted by the person while this ran, which needs no words.
            if wasStopped {
                forgetTypedSSHSecrets()
                return nil
            }
            disconnect()
            // Only the main window shows `errorMessage`.
            if isClosed { quickActionError = Self.connectionIsGone } else { errorMessage = Self.connectionIsGone }
        case .unreadable(let reason):
            // The open connection stays, and the window goes on with it.
            quickActionError = reason
        }
        // What was typed was for the server of the try before.
        forgetTypedSSHSecrets()
        return nil
    }

    /// What the person said about a server where it could not be stored. It
    /// counts for the same server while `before`, what was known when they
    /// were asked, is still all that is known.
    struct ServerAnswer {
        let asked: ConnectionProfile
        let before: ServerRecognition?
        let server: KnownServer
        /// Given for a connection without the saved passwords. It counts until
        /// the Keychain answers.
        let isWithoutSecrets: Bool
    }

    func keepServerAnswer(_ server: KnownServer, for asked: ConnectionProfile) {
        let earlier = serverAnswers[asked.id]
        let isFollowUp = earlier.map { asked.recognition == .known($0.server) } ?? false
        let before = isFollowUp ? earlier?.before : asked.recognition
        serverAnswers[asked.id] = ServerAnswer(
            asked: asked, before: before, server: server, isWithoutSecrets: connectsWithoutSecrets?.id == asked.id)
    }

    private func withServerAnswer(_ profile: ConnectionProfile) -> ConnectionProfile {
        guard let answer = serverAnswers[profile.id], profile.recognition != nil, profile.recognition == answer.before,
              profile.hasServer(of: answer.asked)
        else { return profile }
        var answered = profile
        answered.remember(answer.server)
        return answered
    }

    func savedSecrets(for checked: CheckedConnection) async -> StoredProfileSecrets {
        checked.usesSavedSecrets ? await storedSecrets(of: checked.profile) : StoredProfileSecrets()
    }

    /// The same check for work without a question of its own.
    func verified(_ profile: ConnectionProfile) async throws -> ConnectionProfile {
        guard let store, seals.isUsed else { return profile }
        let keeper = seals
        return try await Task.detached { try keeper.verified(profile, in: store) }.value
    }

    /// Connects after a question about the Keychain.
    func connect(after question: ConnectionQuestion, withoutSecrets: Bool) {
        connectionQuestion = nil
        connectsWithoutSecrets = withoutSecrets ? question.profile : nil
        Task { await connect(profile: question.profile, target: question.target) }
    }

    /// Reads the key, which seals the connections at the first start, and
    /// shows them as they count from then on.
    func loadSeals() async {
        guard let store, seals.isUsed else { return }
        let keeper = seals
        _ = await Task.detached { keeper.state(for: store) }.value
        reloadProfiles()
    }

    /// Moves the secrets of earlier versions, once in a run of the app. An
    /// empty store is left for later: its connections may yet be imported.
    static func moveSavedSecrets(of store: BerryStore) {
        guard !hasMovedSecrets else { return }
        hasMovedSecrets = true
        Task.detached(priority: .utility) {
            guard let ids = try? store.allProfiles().map(\.id), !ids.isEmpty else { return }
            KeychainService.moveFromLoginKeychain(profileIDs: ids)
        }
    }

    // MARK: Confirming what is stored

    /// The connections that do not read as the app saved them: `first`, then
    /// the changed ones, then those it never sealed. Nil when there is none.
    func unconfirmedConnections(after question: ConnectionQuestion? = nil, first: UUID? = nil) -> UnconfirmedConnections? {
        guard let store else { return nil }
        do {
            let saved = try store.sealedConnections(key: try seals.key(for: store))
            let all = saved.filter { !$0.isConfirmed }
            guard !all.isEmpty else { return nil }
            let (front, others) = (all.filter { $0.stored.id == first }, all.filter { $0.stored.id != first })
            let (changed, unknown) = (others.filter(\.wasChanged), others.filter { !$0.wasChanged })
            // Where no seal fits at all, the store is a restored one or from
            // another Mac, and that says nothing about a single row. Beside
            // rows that fit, one without a seal is as open as a changed one.
            let isKeyKnown = saved.contains { $0.isAddressSealed || $0.isProtectionSealed }
            let leftOut: Set<UUID> = isKeyKnown ? Set(others.map(\.stored.id)) : []
            return UnconfirmedConnections(connections: front + changed + unknown, leftOut: leftOut, question: question)
        } catch {
            quickActionError = error.localizedDescription
            return nil
        }
    }

    /// Has the owner of the Mac confirm `shown`, once for all of them, and
    /// seals what still reads that way. Nil when macOS did not confirm.
    func confirmConnections(_ shown: [SealedConnection]) async throws -> Set<UUID>? {
        guard let store, let first = shown.first else { return nil }
        let question = OwnerQuestion(connectionName: first.stored.name, action: .useSaved(others: shown.count - 1))
        guard await OwnerAuthentication.confirms(question) else { return nil }
        guard let key = try seals.key(for: store) else { return nil }
        let confirmed = try store.confirm(shown, key: key)
        reloadProfilesEverywhere()
        return confirmed
    }

    private func keepStrictProtection(of shown: SealedConnection) throws {
        var isKept = false
        if let store, let key = try seals.key(for: store) { isKept = try store.keepStrictProtection(of: shown, key: key) }
        reloadProfilesEverywhere()
        guard !isKept else { return }
        throw ConnectionSeals.Refusal(errorDescription: L("This connection changed while its settings were open. Close them and open them again."))
    }

    // MARK: The form

    func review(of profile: ConnectionProfile?) -> ConnectionReview {
        var review = ConnectionReview()
        guard let store, seals.isUsed else { return review }
        review.refusal = { [weak self] in self?.refusal(toSave: $0, $1) }
        guard let profile else { return review }
        review.profile = profile
        /// The address is not known to be the saved one, and neither is what
        /// was remembered of its server.
        func withhold(_ notice: String?) {
            review.profile?.forgetServer()
            review.usesSavedSecrets = false
            review.refusal = { [weak self] in self?.refusal(toSave: $0, $1, wasUnconfirmed: true) }
            review.notice = notice
        }
        switch seals.check(profile, in: store, retrying: false) {
        case .passed(let saved, let unconfirmed):
            review.profile = saved
            guard let unconfirmed else { break }
            review.notice = Self.strictNotice(for: unconfirmed)
            review.hasUnconfirmed = OwnerAuthentication.isPossible
            review.keepStrictest = { [weak self] in try self?.keepStrictProtection(of: unconfirmed) }
            review.strictestDeletesTexts = Self.losesTexts(unconfirmed)
        case .changed(let saved):
            review.profile = saved.profile
            review.hasUnconfirmed = OwnerAuthentication.isPossible
            review.strictestDeletesTexts = Self.losesTexts(saved)
            let address = L("The address of this connection is not confirmed, so its saved passwords are not used. Check every tab, type its passwords again and save.")
            withhold(saved.isProtectionSealed ? address : address + " " + Self.strictNotice(for: saved))
        case .locked:
            withhold(ConnectionSeals.Refusal.locked.errorDescription)
        case .unreadable(let reason):
            withhold(reason)
        case .gone: break
        }
        return review
    }

    /// The option is there for every kind of database and means something for
    /// those with routines.
    private static func losesTexts(_ saved: SealedConnection) -> Bool {
        guard let driver = saved.stored.driver, SchemaSnapshot.Engine(driver: driver) != nil else { return false }
        return saved.stored.keepsRoutineTexts && !saved.profile.keepsRoutineTexts
    }

    private static func strictNotice(for unconfirmed: SealedConnection) -> String {
        L("BerryDB cannot tell whether the name and the protection of this connection are as you saved them, so the strictest settings apply. The stored ones are kept until you change the protection here: \(unconfirmed.stored.shownProtection).")
    }

    /// Why `profile` cannot be saved: the seal cannot be made, or the address
    /// was changed by something else and a password saved for the earlier one
    /// was not typed again. An address put back as it was needs none. A form
    /// that opened with an unconfirmed address still holds it when the stored
    /// one is right again, which `wasUnconfirmed` says.
    func refusal(
        toSave profile: ConnectionProfile, _ secrets: ConnectionSecrets, wasUnconfirmed: Bool = false
    ) -> String? {
        guard let store, seals.isUsed else { return nil }
        do {
            guard let saved = try store.sealedConnection(id: profile.id, key: try seals.key(for: store)),
                  wasUnconfirmed || !saved.isAddressSealed, !saved.wasSealed(at: profile) else { return nil }
        } catch {
            return error.localizedDescription
        }
        let missing = untypedPasswords(of: profile, secrets)
        guard !missing.isEmpty else { return nil }
        return L("Type these again before you save, because the address of this connection is not confirmed: \(missing.joined(separator: ", ")).")
    }

    /// The saved passwords that `profile` would send and that are not in
    /// `typed`. A key passphrase is never sent, so it is not among them.
    private func untypedPasswords(of profile: ConnectionProfile, _ typed: ConnectionSecrets) -> [String] {
        func isSaved(_ kind: KeychainService.SecretKind) -> Bool { secretReader(kind, profile.id) != nil }
        var missing: [String] = []
        if profile.driver == .elasticsearch, profile.elasticsearchAPIKeyEnabled {
            if typed.elasticsearchAPIKey == nil, isSaved(.elasticsearchAPIKey) { missing.append(L("API Key")) }
        } else if !profile.opensFile, typed.dbPassword == nil, isSaved(.database) {
            missing.append(L("Password"))
        }
        guard profile.sshEnabled, !profile.sshAsksForSecrets else { return missing }
        let signsInWithPassword = profile.sshKeyPath == nil && profile.sshAgentKey == nil
        if signsInWithPassword, typed.sshPassword == nil, isSaved(.ssh) { missing.append(L("SSH password")) }
        let saved = SSHJumpHostSecret.decode(secretReader(.sshJumpHosts, profile.id))
        let typedHosts = SSHJumpHostSecret.decode(typed.sshJumpHosts)
        for host in profile.sshJumpHosts where host.keyPath == nil && host.agentKey == nil {
            guard saved[host.id]?.password != nil, typedHosts[host.id]?.password == nil else { continue }
            missing.append(L("Password of \(SSHJumpHostDraft.address(of: host))"))
        }
        return missing
    }

    /// `typed` with what is stored for the jump hosts and was not typed: all
    /// of them share one item, and the form does not know the rest of it. The
    /// stored passwords are for the servers of the sealed address; passphrases
    /// belong to key files and stay.
    func completed(
        _ typed: ConnectionSecrets, for profile: ConnectionProfile, isSameServer: Bool
    ) -> ConnectionSecrets {
        if isSameServer, typed.sshJumpHosts == nil { return typed }
        var stored = SSHJumpHostSecret.decode(secretReader(.sshJumpHosts, profile.id))
        if !isSameServer {
            for id in Array(stored.keys) { stored[id]?.password = nil }
        }
        let merged = SSHJumpHostSecret.merged(
            stored: stored, typed: SSHJumpHostSecret.decode(typed.sshJumpHosts),
            keeping: Set(profile.sshJumpHosts.map(\.id))
        )
        var all = typed
        all.sshJumpHosts = merged.isEmpty ? nil : (try? SSHJumpHostSecret.encode(merged)) ?? typed.sshJumpHosts
        return all
    }

    /// Why the assistant is off although other settings are stored for the
    /// connection, nil where the stored ones count.
    func assistantSettingsProblem(profileID: UUID) -> String? {
        guard let store else { return nil }
        switch seals.state(for: store, retrying: false) {
        case .off:
            return nil
        case .locked:
            return L("BerryDB could not read its key in the Keychain, so the assistant is off and what you set here is not kept. Restart the Mac and try again.")
        case .on:
            guard let stored = try? store.aiSetting(profileID: profileID) else { return nil }
            guard stored != loadAISetting(profileID: profileID) else { return nil }
            return L("BerryDB cannot tell whether the assistant's settings of this connection are as you saved them, so it is off. What you set here replaces them.")
        }
    }

    /// The open connection works with the strictest protection because the
    /// saved one changed.
    var hasChangedProtection: Bool {
        guard openSession != nil, let activeProfileID else { return false }
        return changedProtections.contains(activeProfileID)
    }
}

/// Asks about a connection that was not opened. Kept out of
/// `WorkspaceView.body` like the questions about SSH.
struct ConnectionQuestionAlert: ViewModifier {
    let viewModel: WorkspaceViewModel
    /// The window this is on, as `WorkspaceViewModel.sshPlace`.
    let place: String?
    let onConfirm: (ConnectionQuestion) -> Void
    let onCheck: (ConnectionProfile) -> Void

    func body(content: Content) -> some View {
        let asked = viewModel.connectionQuestion
        let isHere = viewModel.sshPlace == place
        content.alert(
            asked?.title ?? "",
            isPresented: Binding(
                get: { isHere && viewModel.connectionQuestion != nil },
                set: { if !$0 { viewModel.connectionQuestion = nil } }
            ),
            presenting: asked
        ) { question in
            if question.reason == .locked {
                Button(L("Try Again")) { viewModel.connect(after: question, withoutSecrets: false) }
                Button(L("Connect Without Saved Passwords")) { viewModel.connect(after: question, withoutSecrets: true) }
            } else {
                if question.canConfirm { Button(question.confirmTitle) { onConfirm(question) } }
                Button(L("Check Connection…")) { onCheck(question.profile) }
            }
            Button(L("Cancel"), role: .cancel) {}
        } message: { question in
            Text(verbatim: question.message)
        }
    }
}

/// Shown while the strictest protection stands in for a changed one.
struct ChangedProtectionNotice: View {
    let viewModel: WorkspaceViewModel
    /// The window this is in, as `WorkspaceViewModel.sshPlace`.
    var place: String?

    var body: some View {
        if viewModel.hasChangedProtection {
            WindowNotice(text: L("BerryDB cannot tell whether the name and the protection of this connection are as you saved them, so the strictest settings apply.")) {
                Image(systemName: "lock.trianglebadge.exclamationmark").accessibilityHidden(true)
            } action: {
                if OwnerAuthentication.isPossible {
                    Button(L("Use the Saved Settings…")) {
                        viewModel.chosenSSHPlace = place
                        viewModel.protectionToConfirm = viewModel.openProfile
                    }
                }
                Button(L("Check Settings…")) {
                    viewModel.chosenSSHPlace = place
                    viewModel.protectionToEdit = viewModel.openProfile
                }
            }
        }
    }
}
