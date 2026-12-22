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
    /// finishes when it was approved on production, where its name was
    /// typed. Off production nothing was asked for it, so it covers only
    /// operations that need no confirmation or a soft deletion one, as it
    /// does for SQL statements.
    public func covers(
        _ operation: ClassifiedOperation, sessionID: UUID, policy currentPolicy: ProtectionPolicy
    ) -> Bool {
        guard sessionID == self.sessionID, currentPolicy.environment == policy.environment else { return false }
        if allowance.isStream, !policy.isProduction,
           let ask = ProtectionGate.ask(for: operation, policy: currentPolicy),
           ask.isTyped || !ask.reason.isSoftDataDeletion {
            return false
        }
        return allowance.consume(operation.display)
    }
}
