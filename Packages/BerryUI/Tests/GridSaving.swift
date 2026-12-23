import BerryCore
import Testing

@testable import BerryUI

/// Saves staged edits the way a user does: opens the review and commits it.
@MainActor
extension TableTabState {
    func save(on session: Session, sourceLocation: SourceLocation = #_sourceLocation) async {
        openReview(session: session)
        await staging.commitReview(sourceLocation: sourceLocation)
    }
}

@MainActor
extension ResultEditState {
    func save(on session: Session, sourceLocation: SourceLocation = #_sourceLocation) async {
        openReview(session: session, rowLimit: QueryService.defaultAutoLimit)
        await staging.commitReview(sourceLocation: sourceLocation)
    }
}

@MainActor
extension GridEditStaging {
    /// Types the name when the review asks for one.
    func commitReview(sourceLocation: SourceLocation = #_sourceLocation) async {
        guard let review else {
            Issue.record("no review opened", sourceLocation: sourceLocation)
            return
        }
        review.typedName = review.expectedName ?? ""
        await review.commit()?.value
    }
}
