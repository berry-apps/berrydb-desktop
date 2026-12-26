import BerryDriverKit
import Foundation

extension WriteAuthorization {
    /// Whether `operation`, about to run on `sessionID` under
    /// `currentPolicy`, belongs to the approved request. This is how a write
    /// that is not SQL text, such as one to a document or key-value store,
    /// spends its approval: operations are matched on what the confirmation
    /// showed for them, and each use is consumed, so an operation runs as
    /// many times as it appeared in the request.
    public func covers(
        _ operation: ClassifiedOperation, sessionID: UUID, policy currentPolicy: ProtectionPolicy
    ) -> Bool {
        covers(operation.display, operations: [operation], sessionID: sessionID, policy: currentPolicy)
    }
}
