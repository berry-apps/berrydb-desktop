import BerryDriverKit
import Foundation
import NIOConcurrencyHelpers

/// What an SSH server wants to know or to say while it is signed in to, such
/// as a one-time code (RFC 4256) or a link to approve (RFC 4252, section 5.4).
/// All text is the server's own, cut to a length that can be shown and with
/// the characters written as escapes that would hide or reorder it.
public struct SSHServerQuestion: Sendable, Equatable, Identifiable {
    public struct Prompt: Sendable, Equatable {
        public let text: String
        /// Whether what is typed may be seen.
        public let echoes: Bool

        public init(text: String, echoes: Bool) {
            self.text = SSHServerQuestion.shown(text, limit: 2_000)
            self.echoes = echoes
        }
    }

    public enum Refusal: Sendable, Equatable {
        case key, password, answers
        /// The server has no such method and asks for the password itself.
        case passwordNotTaken
    }

    public enum Kind: Sendable, Equatable {
        /// What the server asks, or says while it asks (RFC 4256).
        case questions
        /// The password of the account, which the server takes by itself
        /// (RFC 4252, section 8). It has one prompt without a text.
        case password
        /// A message the server sent on its own (RFC 4252, section 5.4),
        /// which it does not say whether anybody has to act on.
        case message
    }

    /// More prompts than this at once are not shown.
    static let mostPrompts = 20
    static let longestBanner = 4_000

    public let id = UUID()
    public let kind: Kind
    /// "user@host:port"
    public let server: String
    public let name: String
    public let instruction: String
    /// The message the server sent before the question.
    public let banner: String
    /// Empty where there is something to read and nothing to answer.
    public let prompts: [Prompt]
    /// What the server refused since the question before, in order.
    public let refusals: [Refusal]

    public init(
        server: String, name: String = "", instruction: String = "", banner: String = "", prompts: [Prompt] = [],
        refusals: [Refusal] = [], kind: Kind = .questions
    ) {
        self.kind = kind
        self.server = SSHSecretNeeded.shown(server)
        self.name = Self.shown(name, limit: 200)
        self.instruction = Self.shown(instruction, limit: 4_000)
        self.banner = Self.shown(banner, limit: Self.longestBanner, keepsEnd: true)
        self.prompts = prompts
        self.refusals = refusals
    }

    /// `text` with its line breaks, and without the space around it. With
    /// `keepsEnd` the start is cut: what a server sent last, such as a link,
    /// follows a long legal text.
    static func shown(_ text: String, limit: Int, keepsEnd: Bool = false) -> String {
        let scalars = text.unicodeScalars
        // Counted in scalars: one character can hold any number of them.
        let part = keepsEnd ? scalars.suffix(limit) : scalars.prefix(limit)
        let cut = String(String.UnicodeScalarView(part))
        let lines = cut.replacingOccurrences(of: "\t", with: "    ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        let shown = lines.map { SSHSecretNeeded.shown(String($0)) }.joined(separator: "\n")
        guard scalars.count > limit else { return shown }
        return keepsEnd ? "…" + shown : shown + "…"
    }

    /// `text` on one line, for a message of the app.
    static func line(_ text: String, limit: Int = 400) -> String {
        shown(text, limit: limit).split(whereSeparator: \.isNewline).joined(separator: " ")
    }

    /// What a server said, on one line and in quotation marks that nothing in
    /// it closes, so that it does not read as the app's own words. nil where
    /// it said nothing.
    static func quoted(_ text: String) -> String? {
        let words = line(text)
        guard !words.isEmpty else { return nil }
        let inside: [Character] = words.map { "“”„‟".contains($0) ? "\"" : $0 }
        return "“\(String(inside))”"
    }
}

/// Puts a question to the person and returns one answer for each prompt.
/// Without prompts it shows the text and returns at once. It throws
/// `CancellationError` when the person gives up, and is cancelled when the
/// server no longer waits.
public typealias SSHServerAsker = @Sendable (SSHServerQuestion) async throws -> [String]

/// A sign-in that ended over what the server asked. It never holds an answer.
public struct SSHQuestionError: Error, LocalizedError, Sendable, Equatable {
    /// What the server had accepted before it asked.
    public enum Credential: Sendable, Equatable { case key, password }

    public enum Reason: Sendable, Equatable {
        case nobodyThere, closedByServer, refused
        /// Refused without an answer of the person, for example because an
        /// approval on a phone was declined or ran out.
        case notConfirmed(after: Credential?)
    }

    public let reason: Reason
    /// "user@host:port"
    let server: String

    public init(_ reason: Reason, server: String) {
        self.reason = reason
        self.server = server
    }

    private var message: String {
        let shown = SSHSecretNeeded.shown(server)
        return switch reason {
        case .nobodyThere:
            "SSH: \(shown) asks for something at sign-in that cannot be saved, such as a one-time code. To answer it, "
                + "open the connection in a window, or choose Reconnect there"
        case .closedByServer: "SSH: connection closed by the server \(shown) while it was being signed in to"
        case .refused: "SSH: \(shown) did not accept the answers to its questions"
        case .notConfirmed(after: .key?):
            "SSH: \(shown) accepted the private key, but the second step of the sign-in was not confirmed"
        case .notConfirmed(after: .password?):
            "SSH: \(shown) accepted the password, but the second step of the sign-in was not confirmed"
        case .notConfirmed(after: nil): "SSH: \(shown) refused the sign-in because it was not confirmed"
        }
    }

    public var errorDescription: String? { DriverError.connectionFailed(message).errorDescription }
}

/// Keeps work without a person from the servers that ask one something: it
/// neither waits for an answer nor starts a sign-in that must fail, which a
/// server may count. A server does not say beforehand that it will ask, so
/// the last sign-in is what tells. That is kept while the app runs, as in
/// `SSHAgentQuestions`. One object belongs to one route.
final class SSHQuestionsAsked: Sendable {
    private static let everyone = SSHPersonNeeded([])

    private struct Current {
        /// The server that has asked something in the sign-in under way.
        var server: String?
        var observers: [UUID: @Sendable (String) -> Void] = [:]
    }

    private let servers: SSHPersonNeeded
    private let current = NIOLockedValueBox(Current())

    init(servers: SSHPersonNeeded = SSHQuestionsAsked.everyone) { self.servers = servers }

    var server: String? { current.withLockedValue { $0.server } }

    /// Called before each sign-in through `route`, given as "user@host:port".
    /// Throws where nobody could answer what one of the servers will ask.
    func begin(_ route: [String], canAsk: Bool) throws {
        guard let asking = servers.first(of: route, isAttended: canAsk) else { return }
        throw SSHQuestionError(.nobodyThere, server: asking)
    }

    /// `isRemembered`: the server will ask at the next sign-in too.
    func note(_ server: String, isRemembered: Bool = true) {
        if isRemembered { _ = servers.withLockedValue { $0.insert(server) } }
        let observers = current.withLockedValue { current in
            current.server = server
            return Array(current.observers.values)
        }
        for observer in observers { observer(server) }
    }

    /// The sign-in has ended.
    func end() { current.withLockedValue { $0.server = nil } }

    /// Runs `observer` for each question, and now if one was asked already.
    func observe(_ id: UUID, _ observer: @escaping @Sendable (String) -> Void) {
        let server = current.withLockedValue { current in
            current.observers[id] = observer
            return current.server
        }
        if let server { observer(server) }
    }

    func removeObserver(_ id: UUID) { current.withLockedValue { $0.observers[id] = nil } }
}
