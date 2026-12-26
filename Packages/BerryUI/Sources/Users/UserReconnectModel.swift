import BerryCore
import BerryDriverKit
import Foundation
import Observation

/// Gives a database user whose login is gone another login.
@MainActor
@Observable
final class UserReconnectModel: Identifiable {
    let user: AccountName
    /// The logins with a password: the server connects a user only to a login
    /// of its own kind
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/alter-user-transact-sql).
    let logins: [AccountName]
    var choice: AccountName?
    /// The user the chosen login has in the database already. A login has one
    /// there at most.
    private(set) var present: DatabaseUsersModel.Reading<DatabaseUser?> = .none
    private(set) var isApplying = false
    private(set) var report: [AccessChangeText.Line] = []
    private(set) var hasSent = false

    @ObservationIgnored private let source: LoginDatabasesSource

    init(user: AccountName, accounts: [AccountInfo], source: LoginDatabasesSource) {
        self.user = user
        self.source = source
        logins = accounts.filter { $0.kind == .password && $0.name.database == nil && !$0.isSystem }.map(\.name)
        choice = logins.first { $0.name.caseInsensitiveCompare(user.name) == .orderedSame }
    }

    /// Asks whether the chosen login is free.
    func check() async {
        report = []
        guard let choice, let database = user.database else {
            present = .none
            return
        }
        present = .running
        let answer: DatabaseUsersModel.Reading<DatabaseUser?>
        do {
            answer = .read(try await source.content(database, choice).user)
        } catch {
            answer = .failed(UserAccessText.message(for: error))
        }
        guard !Task.isCancelled, self.choice == choice else { return }
        present = answer
    }

    var plan: LoginPlan? {
        guard let choice else { return nil }
        return LoginPlan.reconnecting(user, to: choice, dialect: source.dialect)
    }

    var canApply: Bool {
        guard !isApplying, plan != nil else { return false }
        return switch present {
        // The server decides where the question was not answered.
        case .read(nil), .failed: true
        case .read, .none, .running: false
        }
    }

    /// Returns whether the user has the login now.
    func apply() async -> Bool {
        guard canApply, let plan else { return false }
        isApplying = true
        defer { isApplying = false }
        report = []
        do {
            guard let outcome = try await source.send(plan) else { return false }
            hasSent = true
            report = LoginText.changed(outcome)
            return outcome.isComplete
        } catch {
            hasSent = true
            report = [AccessChangeText.Line(writeFailureMessage(error), .stop)]
            return false
        }
    }
}
