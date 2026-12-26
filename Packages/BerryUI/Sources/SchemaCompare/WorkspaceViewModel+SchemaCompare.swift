import BerryCore
import BerryDriverKit
import BerryGraph
import BerryStore
import Foundation

extension WorkspaceViewModel {
    /// Starts at the open connection when its schema can be compared.
    func makeSchemaCompare() -> SchemaCompareModel {
        let open = profiles.first { $0.id == activeProfileID }
        let isComparable = open?.driver.flatMap { SchemaSnapshot.Engine(driver: $0) } != nil
        return SchemaCompareModel(
            source: isComparable ? open?.id : nil,
            profiles: { [weak self] in self?.profiles ?? [] },
            storedSchemas: { [weak self] id in
                guard let store = self?.store else { return [] }
                return await Task.detached {
                    let counts = (try? GraphReader(store: store).schemaCounts(profileID: id)) ?? []
                    return counts.compactMap { $0.database }
                }.value
            },
            read: { [weak self] source, target, report in
                guard let self else { throw CancellationError() }
                let one = try await self.reading(source, as: .source)
                let other = try await self.reading(target, as: .target)
                return try await SchemaSidesReader(manager: self.connectionManager).read(source: one, target: other, report: report)
            }
        )
    }

    /// What a side connects with. The saved profile is left as it is, also
    /// when a bookmark was renewed: the next connect does that.
    private func reading(_ side: SchemaCompareModel.Side, as place: SchemaComparison.Side) async throws -> SchemaSidesReader.Side {
        let profile = side.profile
        let secrets = await storedSecrets(of: profile)
        try Task.checkCancellation()
        switch ProfileFileAccess.open(profile) {
        case let .success(access):
            return SchemaSidesReader.Side(
                config: secrets.config(for: access.effective), profileID: profile.id,
                isProduction: profile.envColor == "production", schemas: side.schemas, tokens: access.tokens
            )
        case let .failure(needed):
            let reason = L("BerryDB needs permission to open \(needed.lastPath). Open this connection once and choose the file again.")
            throw SchemaSidesReader.SideFailure(side: place, error: SchemaSidesReader.Refusal(errorDescription: reason))
        }
    }
}
