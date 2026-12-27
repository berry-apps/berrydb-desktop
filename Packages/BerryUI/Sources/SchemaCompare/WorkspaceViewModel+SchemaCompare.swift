import BerryCore
import BerryDriverKit
import BerryGraph
import BerryStore
import Foundation

extension WorkspaceViewModel {
    /// Starts at the open connection when its schema can be compared.
    func makeSchemaCompare() -> SchemaCompareModel {
        // It compares the connections' own databases.
        let open = profiles.first { $0.id == schemaProfileID }
        let isComparable = open?.driver.flatMap { SchemaSnapshot.Engine(driver: $0) } != nil
        let model = SchemaCompareModel(
            source: isComparable ? open?.id : nil,
            profiles: { [weak self] in self?.profiles ?? [] },
            storedSchemas: { [weak self] id in
                guard let store = self?.store else { return [] }
                return await Task.detached {
                    let counts = (try? GraphReader(store: store).schemaCounts(profileID: id)) ?? []
                    return counts.compactMap { $0.database }
                }.value
            },
            storage: SchemaCompareModel.Storage(
                load: { [weak self] in
                    guard let store = self?.store else { return [] }
                    return try await Task.detached { try store.savedSchemaComparisons() }.value
                },
                save: { [weak self] comparison in try self?.openStore().save(comparison) },
                delete: { [weak self] id in try self?.openStore().deleteSchemaComparison(id: id) }
            ),
            sources: makeSchemaSideSources(),
            read: { [weak self] source, target, report in
                guard let self else { throw CancellationError() }
                return try await self.readSchemas([.source: source, .target: target], report: report)
            }
        )
        model.makeScript = { [weak self] outcome in self?.makeSchemaScript(for: outcome) }
        return model
    }

    /// What the script is about is read again on a connection of its own. Nil
    /// for a target that is a file or a past state.
    private func makeSchemaScript(for outcome: SchemaCompareModel.Outcome) -> SchemaScriptModel? {
        let target = outcome.target
        guard let profile = outcome.writableTarget, let driver = profile.driver,
              let driverType = DriverRegistry.driverType(for: driver) else { return nil }
        let (snapshots, dialect) = (outcome.snapshots, driverType.dialect)
        let (one, other) = (outcome.name(.source), outcome.name(.target))
        let doubts = SchemaCompareText.doubts(of: outcome.comparison, one, other)
            + SchemaCompareText.unrecorded(in: outcome.comparison, one, other)
            + SchemaCompareText.limits(of: snapshots.target.engine).prefix(1)
        return SchemaScriptModel(
            names: .init(source: outcome.datedName(.source), target: outcome.fullName(.target)), driver: driver, dialect: dialect,
            version: snapshots.target.version, readAt: snapshots.target.readAt, doubts: doubts,
            make: {
                SchemaScriptBuilder(
                    comparison: outcome.comparison, source: snapshots.source, target: snapshots.target,
                    ignored: outcome.settings.ignored, driver: driver, dialect: dialect
                )
            },
            read: { [weak self] watched, tables in
                guard let self else { throw CancellationError() }
                let side = try await self.reading(target, as: .target)
                return try await SchemaSidesReader(manager: self.connectionManager).readAgain(side, watched: watched, tables: tables)
            },
            editor: { [weak self] in
                // Another database of the same server can be open in the window.
                guard let self, let session = self.session, self.activeProfileID == profile.id,
                      (session.config.database ?? "") == (profile.database ?? "") else { return nil }
                return { [weak self] text in self?.openServerStatement(text) }
            }
        )
    }

    private func openStore() throws -> BerryStore {
        guard let store else {
            throw SchemaSidesReader.Refusal(errorDescription: L("BerryDB could not open its own database, so nothing was saved."))
        }
        return store
    }

    /// What a side connects with. The saved profile is left as it is, also
    /// when a bookmark was renewed: the next connect does that.
    func reading(_ side: SchemaCompareModel.Side, as place: SchemaComparison.Side) async throws -> SchemaSidesReader.Side {
        // A past state and a file have nothing to connect to.
        guard let chosen = side.writable else { throw CancellationError() }
        let profile: ConnectionProfile
        do {
            profile = try await verified(chosen)
        } catch {
            throw SchemaSidesReader.SideFailure(side: place, error: error)
        }
        let secrets = await storedSecrets(of: profile)
        try Task.checkCancellation()
        switch ProfileFileAccess.open(profile) {
        case let .success(access):
            if let missing = SSHConfigAccess.missing(for: access.effective) {
                let refusal = SchemaSidesReader.Refusal(errorDescription: missing.message(for: profile))
                throw SchemaSidesReader.SideFailure(side: place, error: refusal)
            }
            return SchemaSidesReader.Side(
                config: secrets.config(for: access.effective), profileID: profile.id,
                isProduction: profile.isProduction, schemas: side.schemas, tokens: access.tokens
            )
        case let .failure(needed):
            let reason = L("BerryDB needs permission to open \(needed.lastPath). Open this connection once and choose the file again.")
            throw SchemaSidesReader.SideFailure(side: place, error: SchemaSidesReader.Refusal(errorDescription: reason))
        }
    }
}
