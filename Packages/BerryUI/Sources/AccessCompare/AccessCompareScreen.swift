import BerryCore
import BerryDriverKit
import BerryStore
import SwiftUI

extension WorkspaceViewModel {
    /// Starts at the open connection where its accounts can be reviewed.
    func makeAccessCompare() -> AccessCompareModel {
        let choice = PairChoice(
            source: schemaProfileID, profiles: { [weak self] in self?.profiles ?? [] },
            isOffered: { DriverRegistry.driverType(for: $0)?.dialect is any AccessReviewing }
        )
        return AccessCompareModel(choice: choice) { [weak self] sides in
            guard let self else { throw CancellationError() }
            // Not those of the window, which are of the connection it has open.
            let open = self.openReviewConnections
            return try await self.readPair(sides) { try await AccessRead.of($0, with: open()) }
        }
    }
}

extension WorkspaceScreen {
    static let accessCompareID = "access-compare"
}
