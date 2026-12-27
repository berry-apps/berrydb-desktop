import AppKit
import BerryCore
import LocalAuthentication

/// Has macOS ask for the owner of the Mac: Touch ID, an Apple Watch or the
/// password of the account. The password also covers a Mac without Touch ID
/// and one with a closed lid
/// (https://developer.apple.com/documentation/localauthentication/lapolicy/deviceownerauthentication).
/// It needs no entitlement in the sandbox and no usage text: the key for Face
/// ID exists on iOS and iPadOS only
/// (https://developer.apple.com/documentation/bundleresources/information-property-list/nsfaceidusagedescription).
/// The app learns whether it succeeded and keeps nothing.
public struct SystemOwnerCheck: OwnerCheck {
    public init() {}

    public func confirms(_ question: OwnerQuestion) async -> Bool {
        let refusal = await Self.ask(reason: OwnerQuestionText.reason(for: question))
        guard let refusal else { return true }
        // Work that was cancelled has nobody waiting for the reason.
        if !Task.isCancelled { await Self.explain(refusal) }
        return false
    }

    public var isPossible: Bool {
        var error: NSError?
        guard !LAContext().canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else { return true }
        return OwnerRefusal(error) != .noPassword
    }

    /// The completion handler and `invalidate()` may be called on any thread.
    private struct Context: @unchecked Sendable {
        let value = LAContext()
    }

    /// Nil on success. A context of its own for each question, so that an
    /// earlier answer never counts for a later one. A cancelled task closes
    /// the dialog of the system.
    private static func ask(reason: String) async -> OwnerRefusal? {
        let context = Context()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<OwnerRefusal?, Never>) in
                context.value.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { isConfirmed, error in
                    let refusal: OwnerRefusal? = isConfirmed ? nil : OwnerRefusal(error)
                    continuation.resume(returning: refusal)
                }
            }
        } onCancel: {
            context.value.invalidate()
        }
    }

    @MainActor
    private static func explain(_ refusal: OwnerRefusal) {
        let alert = NSAlert()
        alert.messageText = L("Nothing was changed")
        alert.informativeText = OwnerQuestionText.explanation(of: refusal)
        alert.addButton(withTitle: L("OK"))
        alert.runModal()
    }
}

/// Why macOS did not confirm the owner of the Mac.
enum OwnerRefusal: Equatable, Sendable {
    case cancelled
    case notRecognized
    /// The system closed its dialog, as when the Mac is locked.
    case interrupted
    case noPassword
    /// In the words of the system.
    case unavailable(String)

    init(_ error: (any Error)?) {
        guard let error else {
            self = .interrupted
            return
        }
        switch (error as? LAError)?.code {
        case .userCancel?, .userFallback?: self = .cancelled
        case .authenticationFailed?: self = .notRecognized
        case .systemCancel?, .appCancel?, .invalidContext?: self = .interrupted
        case .passcodeNotSet?: self = .noPassword
        default: self = .unavailable(error.localizedDescription)
        }
    }
}

enum OwnerQuestionText {
    private static let longestName = 60

    /// Goes on from “BerryDB is trying to”, which macOS writes before it and
    /// ends with a period.
    static func reason(for question: OwnerQuestion) -> String {
        let words = question.connectionName.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
        let name = words.count > longestName ? String(words.prefix(longestName)) + "…" : words
        return switch question.action {
        case .changeData: L("change data on the connection “\(name)”")
        case .deleteData: L("delete data on the connection “\(name)”")
        case .changeStructure: L("change the structure of tables on the connection “\(name)”")
        case .dropObjects: L("drop objects on the connection “\(name)”")
        case .changeAccounts: L("change accounts or rights on the connection “\(name)”")
        case .runStatement: L("run a statement that can change data on the connection “\(name)”")
        case .severalStatements(let count): L("run \(count) statements that change something on the connection “\(name)”")
        case .runFile: L("run a file on the connection “\(name)”")
        case .importRows: L("import rows on the connection “\(name)”")
        case .cancelStatement: L("cancel a statement of another session on the connection “\(name)”")
        case .endSession: L("end another session on the connection “\(name)”")
        case .turnOff: L("write without Touch ID or a password on the connection “\(name)” from now on")
        case .useSaved(others: 0): L("use the saved passwords and settings of the connection “\(name)”")
        case .useSaved(let others): L("use the saved passwords and settings of the connection “\(name)” and \(others) more")
        }
    }

    static func explanation(of refusal: OwnerRefusal) -> String {
        switch refusal {
        case .cancelled: L("Touch ID or the password was cancelled. To go on, confirm the action again.")
        case .notRecognized: L("macOS did not accept the fingerprint or the password. To go on, confirm the action again.")
        case .interrupted: L("macOS closed its dialog before it was answered, for example because the Mac was locked. To go on, confirm the action again.")
        case .noPassword: L("This connection needs Touch ID or the password of the Mac, and this account has no password. Set one in System Settings.")
        case .unavailable(let reason): L("macOS could not ask for Touch ID or the password: \(reason)")
        }
    }
}
