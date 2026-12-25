import BerryDriverKit
import Foundation

extension WriteAuthorization {
    /// Whether `operation`, about to run on `sessionID` under
    /// `currentPolicy`, belongs to the approved request. This is how a write
    /// that is not SQL text, such as one to a document or key-value store,
    /// spends its approval: operations are matched on what the confirmation
    /// showed for them, and each use is consumed, so an operation runs as
    /// many times as it appeared in the request.
    ///
    /// A request approved as a script covers every operation until it
    /// finishes where scripts are asked about as a whole. Elsewhere nothing
    /// was asked for it, so it covers only operations that need no
    /// confirmation or a soft deletion one, as it does for SQL statements.
    public func covers(
        _ operation: ClassifiedOperation, sessionID: UUID, policy currentPolicy: ProtectionPolicy
    ) -> Bool {
        guard sessionID == self.sessionID, currentPolicy.isMet(by: policy) else { return false }
        // The mode may have been turned on after the approval.
        if currentPolicy.protection.isReadOnly, ReadOnlyMode.refusal(of: [operation]) != nil { return false }
        if allowance.isStream, !policy.asksBeforeScripts,
           let ask = ProtectionGate.ask(for: operation, policy: currentPolicy),
           ask.isTyped || !ask.reason.isSoftDataDeletion {
            return false
        }
        return allowance.consume(operation.display)
    }
}
