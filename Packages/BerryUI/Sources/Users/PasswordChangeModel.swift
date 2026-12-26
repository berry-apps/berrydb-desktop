import AppKit
import BerryCore
import BerryDriverKit
import Observation

enum PasswordChangeOutcome: Sendable, Equatable {
    case changed
    /// The confirmation was declined, or the connection is read-only, which
    /// the prompter has said.
    case declined
    case refused(String)
    /// No answer came, so nobody knows here.
    case unknown(String)
}

/// The sheet that gives one account of a server another password.
@MainActor
@Observable
final class PasswordChangeModel: Identifiable {
    /// What is said before a password is typed.
    struct Plan: Sendable {
        /// The statement or the command, the password masked.
        var preview: String
        /// What the server is sent, and what it may keep.
        var delivery: String
        /// Who can read the password on its way, nil when nobody can.
        var exposure: String?
        var apply: @Sendable (String) async -> PasswordChangeOutcome
    }

    /// A saved connection that signs in with the account.
    struct SavedConnection: Identifiable, Equatable {
        let id: UUID
        let name: String
    }

    enum Phase {
        case reading
        case ready(Plan)
        case failed(String)
        /// Done, with something left to say or a password left to copy.
        case changed(String)
    }

    /// Writes a password to a saved connection and returns whether it did.
    typealias SavePassword = @Sendable (String, UUID) -> Bool

    let accountText: String
    /// The open connection signs in with the account.
    let isOwn: Bool
    let savedConnections: [SavedConnection]
    /// The server picks the account by the address a client comes from, so a
    /// saved connection with its user name may use another one.
    let isMatchedByNameOnly: Bool
    /// Another window has this user name and keeps the old password, for the
    /// same reason.
    let leavesOpenWindows: Bool

    private(set) var phase = Phase.reading
    var password = ""
    var confirmation = ""
    private(set) var isRevealed = false
    /// The saved connections to give the new password: none until chosen.
    private(set) var chosen: Set<UUID> = []
    private(set) var isApplying = false
    private(set) var problem: String?
    /// The password was changed and there is nothing more to say.
    private(set) var isFinished = false
    /// The server has a new password for the account, or may have one.
    private(set) var hasSent = false

    /// A generated password that was not shown, copied or saved since.
    private var unseen: String?
    /// What the server took, or may have taken.
    private var sent: String?

    @ObservationIgnored private let read: @Sendable () async throws -> Plan
    @ObservationIgnored private let savePassword: SavePassword

    init(
        accountText: String, isOwn: Bool, savedConnections: [SavedConnection], isMatchedByNameOnly: Bool = false, leavesOpenWindows: Bool = false,
        savePassword: @escaping SavePassword, read: @escaping @Sendable () async throws -> Plan
    ) {
        self.accountText = accountText
        self.isOwn = isOwn
        self.savedConnections = savedConnections
        self.isMatchedByNameOnly = isMatchedByNameOnly
        self.leavesOpenWindows = leavesOpenWindows
        self.savePassword = savePassword
        self.read = read
    }

    func prepare() async {
        do {
            phase = .ready(try await read())
        } catch {
            phase = .failed(UserAccessText.message(for: error))
        }
    }

    var plan: Plan? {
        if case .ready(let plan) = phase { return plan }
        return nil
    }

    var doesNotMatch: Bool { !confirmation.isEmpty && password != confirmation }
    var canApply: Bool { plan != nil && !isApplying && !password.isEmpty && password == confirmation }

    func choose(_ connection: SavedConnection, _ isChosen: Bool) {
        if isChosen {
            chosen.insert(connection.id)
        } else {
            chosen.remove(connection.id)
        }
    }

    func generate() {
        password = PasswordGenerator.make()
        confirmation = password
        unseen = isRevealed ? nil : password
    }

    func reveal(_ isRevealed: Bool) {
        self.isRevealed = isRevealed
        if isRevealed { unseen = nil }
    }

    func copy(to pasteboard: NSPasteboard = .general) {
        PasswordClipboard.copy(password, to: pasteboard)
        unseen = nil
    }

    /// The server has the password in the field, or may have it, and nobody
    /// has seen it: once it is gone from here, nobody can sign in with it.
    var holdsTheOnlyCopy: Bool { unseen != nil && password == unseen && password == sent }

    /// Sends the change once. After an unknown outcome it is up to the person
    /// to look and to send it again.
    func apply() async {
        guard let plan, canApply else { return }
        isApplying = true
        defer { isApplying = false }
        problem = nil
        let password = self.password
        switch await plan.apply(password) {
        case .declined: break
        case .refused(let reason): problem = reason
        case .unknown(let reason):
            hasSent = true
            sent = password
            problem = L("The connection failed before the server answered, so the password may or may not have been changed. To find out, sign in with the new password. Nothing was saved, and nothing is sent again by itself.") + " " + reason
        case .changed:
            hasSent = true
            sent = password
            let failed = await save(password)
            if failed.count < chosen.count { unseen = nil }
            var left: [String] = []
            if !failed.isEmpty {
                left.append(L("The password was changed, but it could not be stored in the Keychain for \(failed.joined(separator: ", ")). Enter it in the settings of the connection."))
            }
            if holdsTheOnlyCopy {
                left.append(L("The account has the generated password now. Copy it before you close this sheet: it is kept nowhere else."))
            } else {
                clear()
            }
            if left.isEmpty {
                isFinished = true
            } else {
                phase = .changed(left.joined(separator: " "))
            }
        }
    }

    /// The names of the chosen connections that could not take it. The
    /// Keychain can wait for an answer of the person, so it is not asked on
    /// the main actor.
    private func save(_ password: String) async -> [String] {
        let savePassword = self.savePassword
        var failed: [String] = []
        for connection in savedConnections where chosen.contains(connection.id) {
            let id = connection.id
            let isSaved = await Task.detached { savePassword(password, id) }.value
            if !isSaved { failed.append(connection.name) }
        }
        return failed
    }

    /// Nothing typed stays behind the sheet.
    func clear() {
        password = ""
        confirmation = ""
        isRevealed = false
        unseen = nil
        sent = nil
    }
}

/// Passwords for an account of a server.
enum PasswordGenerator {
    /// Letters and digits that are not taken for one another, and signs that
    /// need no quoting in a shell, in a connection string or in SQL. One of
    /// each group is always there: the password policies of SQL Server and
    /// MySQL count them.
    static let groups: [[Character]] = [
        "ABCDEFGHJKLMNPQRSTUVWXYZ", "abcdefghijkmnopqrstuvwxyz", "23456789", "-_.~",
    ].map { Array($0) }

    static func make(length: Int = 24) -> String {
        var random = SystemRandomNumberGenerator()
        return make(length: length, using: &random)
    }

    static func make(length: Int, using random: inout some RandomNumberGenerator) -> String {
        let all: [Character] = groups.flatMap { $0 }
        var characters: [Character] = []
        for group in groups { characters.append(group[Int.random(in: 0..<group.count, using: &random)]) }
        while characters.count < length { characters.append(all[Int.random(in: 0..<all.count, using: &random)]) }
        characters.shuffle(using: &random)
        return String(characters)
    }
}

/// A copied password. Clipboard managers that keep to the convention of
/// http://nspasteboard.org do not store what has the mark, and the text is
/// not offered to the person's other devices.
enum PasswordClipboard {
    static let concealed = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")

    static func copy(_ password: String, to pasteboard: NSPasteboard = .general) {
        pasteboard.prepareForNewContents(with: .currentHostOnly)
        let item = NSPasteboardItem()
        item.setString(password, forType: .string)
        item.setString("", forType: concealed)
        pasteboard.writeObjects([item])
    }
}
