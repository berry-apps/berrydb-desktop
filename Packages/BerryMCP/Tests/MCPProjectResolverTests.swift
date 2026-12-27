import BerryCredentials
import BerryDriverKit
import BerryStore
import CryptoKit
import Foundation
import Testing

@testable import BerryMCP

@Suite("MCP project resolver")
struct MCPProjectResolverTests {

    @Test func liveAccessCarriesTheVerifiedRedactions() async throws {
        let id = UUID()
        let project = MCPProject(name: "P", isEnabled: true, profiles: [
            MCPProfileAccess(profileID: id, liveRead: true, redactedColumns: ["Email"]),
        ])
        let resolver = MCPProjectResolver(
            loadProject: { MCPVerifiedProject(project: project, liveReadProfileIDs: [id]) },
            profile: { _ in MCPConnectionProfile(id: id, driverID: .sqlite, config: .sqlite(path: ":memory:")) }
        )
        #expect(try await resolver.resolve(profileID: id, access: .liveRead).redactedColumns == ["email"])
    }

    /// A DynamoDB profile over an SSH tunnel is refused from the stored
    /// profile alone, so its secrets are never read.
    @Test func aDynamoDBProfileOverAnSSHTunnelIsRefusedBeforeItsSecretsAreRead() async throws {
        let profile = ConnectionProfile(
            driverID: "dynamodb", name: "Tunnelled", host: "127.0.0.1", port: 8000, username: "key",
            database: "us-east-1", sshEnabled: true, sshHost: "bastion.example"
        )
        let reads = ResolverCredentialReads()
        let credentials = MCPCredentialResolver { _ in
            await reads.record()
            return ConnectionSecrets()
        }
        await #expect(throws: MCPProjectResolutionError.tunnelUnsupported(profile.id)) {
            _ = try await MCPProjectResolver.connection(to: profile, credentialResolver: credentials)
        }
        #expect(await reads.count == 0)
    }

    @Test func aDynamoDBProfileIsAdmitted() async throws {
        let profile = ConnectionProfile(
            driverID: "dynamodb", name: "Local", host: "127.0.0.1", port: 8000, username: "key",
            database: "us-east-1"
        )
        let credentials = MCPCredentialResolver { _ in ConnectionSecrets() }
        let connection = try await MCPProjectResolver.connection(to: profile, credentialResolver: credentials)
        #expect(connection.driverID == .dynamodb)
    }

    @Test func aProductionProfileIsMarked() async throws {
        let profile = ConnectionProfile(driverID: "sqlite", name: "Prod", envColor: "production", filePath: "/tmp/x.db")
        let credentials = MCPCredentialResolver { _ in ConnectionSecrets() }
        let connection = try await MCPProjectResolver.connection(to: profile, credentialResolver: credentials)
        #expect(connection.isProduction)
    }

    /// The address changes in the store right after the check. The live read
    /// uses the one that was checked, and the next request, whose check sees
    /// the new one, is refused without reading a secret.
    @Test func aLiveReadUsesTheConnectionThatWasChecked() async throws {
        let store = try BerryStore(path: ":memory:")
        let saved = ConnectionProfile(driverID: "postgres", name: "Shop", host: "db.example", port: 5432)
        try store.save(saved)
        let project = MCPProject(
            name: "P", isEnabled: true, profiles: [MCPProfileAccess(profileID: saved.id, liveRead: true)])
        let key = SymmetricKey(size: .bits256)
        try store.saveMCPProject(project, sealingKey: key, previousKey: nil)
        var moved = saved
        moved.host = "elsewhere.example"
        let changed = moved
        let reads = ResolverCredentialReads()
        let resolver = MCPProjectResolver(
            loadProject: {
                let verified = try store.verifiedMCPProject(id: project.id, key: key)
                try store.save(changed)
                return verified
            },
            credentialResolver: MCPCredentialResolver { _ in
                await reads.record()
                return ConnectionSecrets(dbPassword: "s3cret")
            }
        )
        let connection = try await resolver.resolve(profileID: saved.id, access: .liveRead)
        #expect(connection.config.host == "db.example")
        #expect(connection.config.password == "s3cret")
        #expect(await reads.count == 1)

        await #expect(throws: MCPProjectResolutionError.liveReadNotEnabled(saved.id)) {
            try await resolver.resolve(profileID: saved.id, access: .liveRead)
        }
        #expect(await reads.count == 1)
    }

    /// The limits follow the stricter of the sealed label and the current
    /// one: a label removed from the profile since its row was sealed does
    /// not lift the connection out of the production limits.
    @Test func theSealedProductionLabelOutranksTheCurrentOne() async throws {
        let project = MCPProject(name: "P", isEnabled: true, profiles: [MCPProfileAccess(profileID: a, liveRead: true)])
        let resolver = MCPProjectResolver(
            loadProject: {
                MCPVerifiedProject(project: project, liveReadProfileIDs: [a], productionSealedProfileIDs: [a])
            },
            profile: { id in
                MCPConnectionProfile(id: id, driverID: .sqlite, config: .sqlite(path: ":memory:"), isProduction: false)
            }
        )
        #expect(try await resolver.resolve(profileID: a, access: .liveRead).isProduction == true)
    }

    /// Guard: a label the profile gained since its row was sealed counts at
    /// once, without the project being saved again.
    @Test func theCurrentProductionLabelOutranksTheSealedOne() async throws {
        let project = MCPProject(name: "P", isEnabled: true, profiles: [MCPProfileAccess(profileID: a, liveRead: true)])
        let resolver = MCPProjectResolver(
            loadProject: { MCPVerifiedProject(project: project, liveReadProfileIDs: [a], productionSealedProfileIDs: []) },
            profile: { id in
                MCPConnectionProfile(id: id, driverID: .sqlite, config: .sqlite(path: ":memory:"), isProduction: true)
            }
        )
        #expect(try await resolver.resolve(profileID: a, access: .liveRead).isProduction == true)
    }

    let a = UUID()
    let b = UUID()
    let outsider = UUID()

    func resolver(enabled: Bool = true, live: Set<UUID> = []) -> MCPProjectResolver {
        let project = MCPProject(name: "P", isEnabled: enabled, profiles: [
            MCPProfileAccess(profileID: a, liveRead: true),
            MCPProfileAccess(profileID: b),
        ])
        let verified = MCPVerifiedProject(project: project, liveReadProfileIDs: live)
        return MCPProjectResolver(
            loadProject: { verified },
            profile: { id in MCPConnectionProfile(id: id, driverID: .sqlite, config: .sqlite(path: ":memory:")) }
        )
    }

    @Test func metadataAccessForAnyAssignedProfile() async throws {
        #expect(try await resolver().resolve(profileID: b, access: .metadata).id == b)
    }

    @Test func liveAccessRequiresVerifiedLiveRead() async throws {
        await #expect(throws: MCPProjectResolutionError.liveReadNotEnabled(a)) {
            try await resolver(live: []).resolve(profileID: a, access: .liveRead)
        }
        #expect(try await resolver(live: [a]).resolve(profileID: a, access: .liveRead).id == a)
    }

    @Test func anExpiredLiveReadIsRefusedWithItsOwnReason() async throws {
        let project = MCPProject(name: "P", isEnabled: true, profiles: [MCPProfileAccess(profileID: a, liveRead: true)])
        let verified = MCPVerifiedProject(project: project, liveReadProfileIDs: [], expiredLiveReadProfileIDs: [a])
        let resolver = MCPProjectResolver(
            loadProject: { verified },
            profile: { id in MCPConnectionProfile(id: id, driverID: .sqlite, config: .sqlite(path: ":memory:")) }
        )
        await #expect(throws: MCPProjectResolutionError.liveReadExpired(a)) {
            try await resolver.resolve(profileID: a, access: .liveRead)
        }
        #expect(try await resolver.resolve(profileID: a, access: .metadata).id == a)
    }

    @Test func unassignedProfileLooksTheSameWhetherItExistsOrNot() async {
        await #expect(throws: MCPProjectResolutionError.unauthorizedProfile(outsider)) {
            try await resolver().resolve(profileID: outsider, access: .metadata)
        }
    }

    @Test func disabledProjectRefusesEverything() async {
        await #expect(throws: MCPProjectResolutionError.projectDisabled) {
            try await resolver(enabled: false, live: [a]).resolve(profileID: a, access: .metadata)
        }
    }

    @Test func projectIsReloadedPerCallSoRevocationIsImmediate() async throws {
        final class Flag: @unchecked Sendable {
            var live: Set<UUID>
            init(live: Set<UUID>) { self.live = live }
        }
        let flag = Flag(live: [a])
        let project = MCPProject(name: "P", isEnabled: true, profiles: [MCPProfileAccess(profileID: a, liveRead: true)])
        let resolver = MCPProjectResolver(
            loadProject: { MCPVerifiedProject(project: project, liveReadProfileIDs: flag.live) },
            profile: { id in MCPConnectionProfile(id: id, driverID: .sqlite, config: .sqlite(path: ":memory:")) }
        )
        _ = try await resolver.resolve(profileID: a, access: .liveRead)
        flag.live = []
        await #expect(throws: MCPProjectResolutionError.liveReadNotEnabled(a)) {
            try await resolver.resolve(profileID: a, access: .liveRead)
        }
    }
}

private actor ResolverCredentialReads {
    private(set) var count = 0
    func record() { count += 1 }
}
