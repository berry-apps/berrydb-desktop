import AppKit
import CryptoKit
import Foundation
import Synchronization
import Testing

@testable import BerryCredentials
@testable import BerryStore
@testable import BerryUI

/// The settings model is the only writer of MCP projects, so every save and
/// delete must follow the key-rotation order exactly: read the stored key,
/// build the value from the verified editing copy, store a new key, then
/// write rows sealed under it. These tests run against an in-memory store and
/// an in-memory key, never the user's store file or Keychain.
@MainActor
@Suite("MCP projects settings model")
struct MCPProjectsSettingsModelTests {
    /// In-memory stand-in for the Keychain item behind `MCPAccessKeyStore`.
    final class KeyBox: @unchecked Sendable {
        var data: Data?
        var readError: Error?
        var writeSucceeds = true
        var writeCount = 0

        var keyStore: MCPAccessKeyStore {
            MCPAccessKeyStore(
                read: {
                    if let error = self.readError {
                        throw error
                    }
                    return self.data
                },
                write: { data in
                    self.writeCount += 1
                    guard self.writeSucceeds else { return false }
                    self.data = data
                    return true
                }
            )
        }

        var key: SymmetricKey? { data.map { SymmetricKey(data: $0) } }
    }

    /// In-memory stand-in for the Keychain item behind `MCPAuditKeyStore`.
    final class AuditKeyBox: @unchecked Sendable {
        var data: Data?
        var readError: Error?
        var writeSucceeds = true
        var writeCount = 0

        var keyStore: MCPAuditKeyStore {
            MCPAuditKeyStore(
                read: {
                    if let error = self.readError {
                        throw error
                    }
                    return self.data
                },
                write: { data in
                    self.writeCount += 1
                    guard self.writeSucceeds else { return false }
                    self.data = data
                    return true
                }
            )
        }
    }

    private struct InjectedReadFailure: Error {}

    private func makeStore() throws -> (BerryStore, ConnectionProfile, ConnectionProfile) {
        let store = try BerryStore(path: ":memory:")
        let orders = ConnectionProfile(driverID: "postgres", name: "Orders")
        let events = ConnectionProfile(driverID: "dynamodb", name: "Events")
        try store.save(orders)
        try store.save(events)
        return (store, orders, events)
    }

    /// Without a `privilegeChecker`, the model's own default fails every
    /// check, so no test opens a real connection.
    private func makeModel(
        _ store: BerryStore, _ box: KeyBox, auditBox: AuditKeyBox = AuditKeyBox(), helperURL: URL? = nil,
        privilegeCheckLimit: Duration = .seconds(600),
        privilegeChecker: (@Sendable (ConnectionProfile) async throws -> [String])? = nil,
        now: @escaping @Sendable () -> Date = Date.init
    ) -> MCPProjectsSettingsModel {
        if let privilegeChecker {
            return MCPProjectsSettingsModel(
                store: store, keyStore: box.keyStore, auditKeyStore: auditBox.keyStore, helperURL: helperURL,
                privilegeCheckLimit: privilegeCheckLimit, privilegeChecker: privilegeChecker, now: now
            )
        }
        return MCPProjectsSettingsModel(
            store: store, keyStore: box.keyStore, auditKeyStore: auditBox.keyStore, helperURL: helperURL,
            privilegeCheckLimit: privilegeCheckLimit, now: now
        )
    }

    @Test func openingTheModelCreatesTheAuditKeyOnce() throws {
        let (store, _, _) = try makeStore()
        let audit = AuditKeyBox()
        let model = makeModel(store, KeyBox(), auditBox: audit)

        #expect(audit.data?.count == 32)
        #expect(audit.writeCount == 1)
        let created = audit.data

        model.reload()
        #expect(audit.writeCount == 1)
        #expect(audit.data == created)
    }

    /// The app starts and stops listening on this notification.
    @Test func savingAndDeletingAProjectIsAnnounced() throws {
        let (store, _, _) = try makeStore()
        let model = makeModel(store, KeyBox())
        let count = Mutex(0)
        let observer = NotificationCenter.default.addObserver(
            forName: MCPProjectsSettingsModel.projectsChanged, object: model, queue: nil
        ) { _ in count.withLock { $0 += 1 } }
        defer { NotificationCenter.default.removeObserver(observer) }

        var draft = model.draftForNewProject()
        draft.name = "Billing"
        #expect(model.save(draft))
        #expect(count.withLock { $0 } == 1)
        #expect(model.delete(id: draft.id))
        #expect(count.withLock { $0 } == 2)
    }

    @Test func aFailedAuditKeyWriteDoesNotFailThePane() throws {
        let (store, _, _) = try makeStore()
        let audit = AuditKeyBox()
        audit.writeSucceeds = false
        let model = makeModel(store, KeyBox(), auditBox: audit)

        #expect(model.errorMessage == nil)
        #expect(model.projects.isEmpty)
        var draft = model.draftForNewProject()
        draft.name = "Billing"
        #expect(model.save(draft))
        #expect(model.projects.map(\.id) == [draft.id])
    }

    @Test func anAuditKeyReadFailureDoesNotFailThePane() throws {
        let (store, _, _) = try makeStore()
        let audit = AuditKeyBox()
        audit.readError = InjectedReadFailure()
        let model = makeModel(store, KeyBox(), auditBox: audit)

        #expect(model.errorMessage == nil)
        #expect(audit.writeCount == 0)
    }

    @Test func newProjectIsSealedAndVerifies() throws {
        let (store, orders, _) = try makeStore()
        let box = KeyBox()
        let model = makeModel(store, box)

        var draft = model.draftForNewProject()
        draft.name = "Billing"
        draft.isEnabled = true
        draft.workspaceRoots = ["/work/billing"]
        draft.profileIDs = [orders.id]
        #expect(model.save(draft))

        let key = try #require(box.key)
        let verified = try #require(try store.verifiedMCPProject(id: draft.id, key: key))
        #expect(verified.projectTagValid)
        #expect(verified.project.name == "Billing")
        #expect(verified.project.isEnabled)
        #expect(verified.project.profiles == [MCPProfileAccess(profileID: orders.id)])
        #expect(model.projects.map(\.id) == [draft.id])
        #expect(model.errorMessage == nil)
    }

    @Test func savedRootsResolveSymbolicLinks() throws {
        let (store, _, _) = try makeStore()
        let model = makeModel(store, KeyBox())
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("berrydb-root-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let checkout = directory.appendingPathComponent("checkout", isDirectory: true)
        let alias = directory.appendingPathComponent("alias")
        try FileManager.default.createDirectory(at: checkout, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: checkout)

        var draft = model.draftForNewProject()
        draft.name = "Scratch"
        draft.workspaceRoots = [alias.path + "/"]
        #expect(model.save(draft))

        // The store applies its own `standardizedFileURL` on top, which turns
        // `/private/var/…` back into `/var/…`; the last component shows
        // whether the link itself was resolved.
        let stored = try #require(try store.mcpProject(id: draft.id)?.workspaceRoots.first)
        #expect(URL(fileURLWithPath: stored).lastPathComponent == "checkout")
        #expect(stored == URL(fileURLWithPath: MCPProjectsSettingsModel.canonicalRoot(checkout.path)).standardizedFileURL.path)
    }

    @Test func saveRotatesTheKey() throws {
        let (store, _, _) = try makeStore()
        let box = KeyBox()
        let initial = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        box.data = initial
        let model = makeModel(store, box)

        var draft = model.draftForNewProject()
        draft.name = "Billing"
        #expect(model.save(draft))
        let afterFirst = try #require(box.data)
        #expect(afterFirst != initial)
        #expect(afterFirst.count == 32)

        draft.name = "Billing API"
        #expect(model.save(draft))
        #expect(try #require(box.data) != afterFirst)
        let verified = try #require(try store.verifiedMCPProject(id: draft.id, key: box.key))
        #expect(verified.projectTagValid)
    }

    @Test func keyReadFailureAbortsSaveWithoutWriting() throws {
        let (store, orders, _) = try makeStore()
        let box = KeyBox()
        box.readError = InjectedReadFailure()
        let model = makeModel(store, box)

        var draft = model.draftForNewProject()
        draft.name = "Billing"
        draft.profileIDs = [orders.id]
        #expect(model.save(draft) == false)

        #expect(model.errorMessage != nil)
        #expect(try store.mcpProjects().isEmpty)
        #expect(box.writeCount == 0)
    }

    @Test func keyWriteFailureAbortsSaveWithoutWriting() throws {
        let (store, orders, _) = try makeStore()
        let box = KeyBox()
        box.writeSucceeds = false
        let model = makeModel(store, box)

        var draft = model.draftForNewProject()
        draft.name = "Billing"
        draft.profileIDs = [orders.id]
        #expect(model.save(draft) == false)

        #expect(model.errorMessage != nil)
        #expect(try store.mcpProjects().isEmpty)
    }

    /// The store refuses an access row for a missing profile only after the
    /// new key is stored, which would leave every other project sealed under
    /// a key that is gone. A connection deleted while its project's editor
    /// is open therefore has to leave the draft before the key is read.
    @Test func aConnectionDeletedWhileEditingIsDroppedAndOtherProjectsStillVerify() throws {
        let (store, orders, events) = try makeStore()
        let box = KeyBox()
        let model = makeModel(store, box)
        var ledger = model.draftForNewProject()
        ledger.name = "Ledger"
        ledger.isEnabled = true
        ledger.workspaceRoots = ["/work/ledger"]
        #expect(model.save(ledger))
        var billing = model.draftForNewProject()
        billing.name = "Billing"
        billing.isEnabled = true
        billing.profileIDs = [orders.id, events.id]
        #expect(model.save(billing))
        let stale = try #require(model.draft(for: billing.id))
        try store.deleteProfile(id: orders.id)

        #expect(model.save(stale))

        #expect(model.errorMessage == nil)
        let saved = try #require(try store.verifiedMCPProject(id: billing.id, key: box.key))
        #expect(saved.projectTagValid)
        #expect(saved.project.profiles.map(\.profileID) == [events.id])
        let other = try #require(try store.verifiedMCPProject(id: ledger.id, key: box.key))
        #expect(other.projectTagValid)
        #expect(model.unverifiedProjectIDs.isEmpty)
    }

    @Test func editPreservesVerifiedLiveReadAndDropsUnverified() throws {
        let (store, orders, events) = try makeStore()
        let reporting = ConnectionProfile(driverID: "mysql", name: "Reporting")
        try store.save(reporting)
        let box = KeyBox()
        let sealedKey = SymmetricKey(size: .bits256)
        box.data = sealedKey.withUnsafeBytes { Data($0) }
        let seeded = MCPProject(name: "Billing", isEnabled: true, workspaceRoots: ["/work/billing"], profiles: [
            MCPProfileAccess(profileID: orders.id, liveRead: true, redactedColumns: ["email"]),
            MCPProfileAccess(profileID: events.id, liveRead: false),
        ])
        try store.saveMCPProject(seeded, sealingKey: sealedKey, previousKey: nil)
        // A same-user process flips another row on directly in the file.
        try store.executeForTesting(
            "UPDATE mcp_project_profile SET liveRead = 1 WHERE profileID = ?",
            arguments: [events.id]
        )
        let model = makeModel(store, box)

        var draft = try #require(model.draft(for: seeded.id))
        draft.name = "Billing API"
        draft.profileIDs.append(reporting.id)
        #expect(model.save(draft))

        let verified = try #require(try store.verifiedMCPProject(id: seeded.id, key: box.key))
        #expect(verified.project.name == "Billing API")
        #expect(verified.liveReadProfileIDs == [orders.id])
        let saved = Dictionary(uniqueKeysWithValues: verified.project.profiles.map { ($0.profileID, $0) })
        #expect(saved[orders.id] == MCPProfileAccess(profileID: orders.id, liveRead: true, redactedColumns: ["email"]))
        #expect(saved[events.id]?.liveRead == false)
        #expect(saved[reporting.id] == MCPProfileAccess(profileID: reporting.id))
    }

    @Test func deleteRotatesAndRemoves() throws {
        let (store, orders, events) = try makeStore()
        let box = KeyBox()
        let model = makeModel(store, box)
        var billing = model.draftForNewProject()
        billing.name = "Billing"
        billing.profileIDs = [orders.id]
        var analytics = model.draftForNewProject()
        analytics.name = "Analytics"
        analytics.profileIDs = [events.id]
        #expect(model.save(billing))
        #expect(model.save(analytics))
        let beforeDelete = try #require(box.data)

        #expect(model.delete(id: billing.id))

        #expect(try store.mcpProject(id: billing.id) == nil)
        #expect(model.projects.map(\.id) == [analytics.id])
        #expect(try #require(box.data) != beforeDelete)
        let remaining = try #require(try store.verifiedMCPProject(id: analytics.id, key: box.key))
        #expect(remaining.projectTagValid)
    }

    @Test func keyReadFailureAbortsDeleteWithoutWriting() throws {
        let (store, _, _) = try makeStore()
        let box = KeyBox()
        let model = makeModel(store, box)
        var draft = model.draftForNewProject()
        draft.name = "Billing"
        #expect(model.save(draft))
        let writesBefore = box.writeCount
        box.readError = InjectedReadFailure()

        #expect(model.delete(id: draft.id) == false)

        #expect(model.errorMessage != nil)
        #expect(try store.mcpProject(id: draft.id) != nil)
        #expect(box.writeCount == writesBefore)
    }

    @Test func keyWriteFailureAbortsDeleteWithoutDeleting() throws {
        let (store, _, _) = try makeStore()
        let box = KeyBox()
        let model = makeModel(store, box)
        var draft = model.draftForNewProject()
        draft.name = "Billing"
        #expect(model.save(draft))
        let keyBefore = box.data
        box.writeSucceeds = false

        #expect(model.delete(id: draft.id) == false)

        #expect(model.errorMessage != nil)
        #expect(try store.mcpProject(id: draft.id) != nil)
        #expect(box.data == keyBefore)
    }

    @Test func draftOfAnUnverifiedProjectIsDisabledAndStaysDisabledWhenSaved() throws {
        let (store, orders, _) = try makeStore()
        let box = KeyBox()
        let model = makeModel(store, box)
        var draft = model.draftForNewProject()
        draft.name = "Billing"
        draft.isEnabled = true
        draft.workspaceRoots = ["/work/billing"]
        draft.profileIDs = [orders.id]
        #expect(model.save(draft))
        // Another process points the enabled project at a different folder
        // without the key; the row still claims to be enabled.
        try store.executeForTesting(
            #"UPDATE mcp_project SET workspaceRootsJSON = '["/work/elsewhere"]' WHERE id = ?"#,
            arguments: [draft.id]
        )
        #expect(try store.mcpProject(id: draft.id)?.isEnabled == true)

        var edited = try #require(model.draft(for: draft.id))
        #expect(edited.isEnabled == false)
        edited.name = "Billing API"
        #expect(model.save(edited))

        #expect(try store.mcpProject(id: draft.id)?.isEnabled == false)
        let verified = try #require(try store.verifiedMCPProject(id: draft.id, key: box.key))
        #expect(verified.projectTagValid)
        #expect(verified.project.isEnabled == false)
    }

    /// The editor tells the user of an unverified project that turning
    /// Enabled on and saving confirms it; this is what makes that true.
    @Test func anUnverifiedProjectTurnedOnAndSavedIsVerifiedAndEnabled() throws {
        let (store, _, _) = try makeStore()
        let box = KeyBox()
        let model = makeModel(store, box)
        var draft = model.draftForNewProject()
        draft.name = "Billing"
        draft.isEnabled = true
        draft.workspaceRoots = ["/work/billing"]
        #expect(model.save(draft))
        try store.executeForTesting(
            #"UPDATE mcp_project SET workspaceRootsJSON = '["/work/elsewhere"]' WHERE id = ?"#,
            arguments: [draft.id]
        )
        model.reload()
        #expect(model.unverifiedProjectIDs == [draft.id])

        var edited = try #require(model.draft(for: draft.id))
        #expect(edited.isEnabled == false)
        edited.isEnabled = true
        #expect(model.save(edited))

        let verified = try #require(try store.verifiedMCPProject(id: draft.id, key: box.key))
        #expect(verified.projectTagValid)
        #expect(verified.project.isEnabled)
        #expect(model.unverifiedProjectIDs.isEmpty)
    }

    @Test func projectsWhoseTagDoesNotVerifyAreMarkedUnverified() throws {
        let (store, _, _) = try makeStore()
        let model = makeModel(store, KeyBox())
        var billing = model.draftForNewProject()
        billing.name = "Billing"
        billing.workspaceRoots = ["/work/billing"]
        var analytics = model.draftForNewProject()
        analytics.name = "Analytics"
        #expect(model.save(billing))
        #expect(model.save(analytics))
        #expect(model.unverifiedProjectIDs.isEmpty)

        try store.executeForTesting(
            #"UPDATE mcp_project SET workspaceRootsJSON = '["/work/elsewhere"]' WHERE id = ?"#,
            arguments: [billing.id]
        )
        model.reload()

        #expect(model.unverifiedProjectIDs == [billing.id])
    }

    /// Seeds `profiles` as one enabled project sealed under a key that `box`
    /// then holds, the state a settings save leaves behind.
    private func seedSealedProject(
        _ store: BerryStore, _ box: KeyBox, name: String = "Billing", root: String = "/work/billing",
        profiles: [MCPProfileAccess]
    ) throws -> MCPProject {
        let previousKey = box.key
        let sealingKey = SymmetricKey(size: .bits256)
        let project = MCPProject(name: name, isEnabled: true, workspaceRoots: [root], profiles: profiles)
        try store.saveMCPProject(project, sealingKey: sealingKey, previousKey: previousKey)
        box.data = sealingKey.withUnsafeBytes { Data($0) }
        return project
    }

    /// A stored project shares nothing until a person ticks it, and no longer
    /// shares once another process edited the row.
    @Test func theTextsOfASchemaAreSharedOnlyOnceTicked() throws {
        let (store, orders, _) = try makeStore()
        let box = KeyBox()
        let seeded = try seedSealedProject(store, box, profiles: [MCPProfileAccess(profileID: orders.id)])
        let model = makeModel(store, box)
        var draft = try #require(model.draft(for: seeded.id))
        #expect(draft.access[orders.id]?.sharesTexts == false)
        draft.access[orders.id]?.sharesTexts = true
        #expect(model.save(draft))
        func shared() throws -> Set<UUID> {
            try #require(try store.verifiedMCPProject(id: seeded.id, key: box.keyStore.load())).sharedTextProfileIDs
        }
        #expect(try shared() == [orders.id])
        #expect(model.draft(for: seeded.id)?.access[orders.id]?.sharesTexts == true)

        try store.executeForTesting(#"UPDATE mcp_project_profile SET redactedColumnsJSON = '["x"]'"#)
        #expect(try shared().isEmpty)
        #expect(model.draft(for: seeded.id)?.access[orders.id]?.sharesTexts == false)
    }

    /// The end of the connections, where the sharing of texts is.
    @Test(.enabled(if: ViewSnapshot.folder != nil))
    func picturesOfTheSharingOfTexts() async throws {
        let (store, orders, _) = try makeStore()
        let reporting = ConnectionProfile(driverID: "sqlserver", name: "Reporting")
        try store.save(reporting)
        let box = KeyBox()
        let seeded = try seedSealedProject(store, box, profiles: [
            MCPProfileAccess(profileID: orders.id, sharesTexts: true),
            MCPProfileAccess(profileID: reporting.id, sharesTexts: true),
        ])
        // Another server than the one the settings were saved for.
        try store.executeForTesting("UPDATE connection_profile SET host = 'other' WHERE id = ?", arguments: [reporting.id])
        let model = makeModel(store, box)
        let draft = try #require(model.draft(for: seeded.id))
        func scrollView(in view: NSView) -> NSScrollView? {
            (view as? NSScrollView) ?? view.subviews.lazy.compactMap { scrollView(in: $0) }.first
        }
        for (name, offset) in [("top", CGFloat(0)), ("middle", 260), ("low", 520)] {
            try await ViewSnapshot.write("mcp-schema-texts-\(name)", size: CGSize(width: 540, height: 500), prepare: { root in
                let scroll = try #require(scrollView(in: root))
                scroll.contentView.scroll(to: CGPoint(x: 0, y: offset))
                scroll.reflectScrolledClipView(scroll.contentView)
            }, MCPProjectEditorSheet(model: model, draft: draft, isNew: false))
        }
    }

    @Test func onlyRelationalConnectionsHaveTextsToShare() {
        func hasTexts(_ driver: String) -> Bool {
            MCPProjectsSettingsModel.hasSchemaTexts(ConnectionProfile(driverID: driver, name: "x"))
        }
        #expect(["postgres", "mysql", "sqlite", "libsql", "sqlserver"].allSatisfy(hasTexts))
        #expect(!["dynamodb", "mongodb", "redis", "unheard"].contains(where: hasTexts))
    }

    /// Another process removes a redacted column from one row in the store
    /// file. The draft keeps the stored columns with that row's live reads
    /// off, so the model names that connection, and only that one, for the
    /// editor to mark.
    @Test func anAccessRowWhoseTagDoesNotVerifyIsMarkedUnverified() throws {
        let (store, orders, _) = try makeStore()
        let reporting = ConnectionProfile(driverID: "mysql", name: "Reporting")
        try store.save(reporting)
        let box = KeyBox()
        let seeded = try seedSealedProject(store, box, profiles: [
            MCPProfileAccess(profileID: orders.id, liveRead: true, redactedColumns: ["email", "ssn"]),
            MCPProfileAccess(profileID: reporting.id, liveRead: true, redactedColumns: ["phone"]),
        ])
        try store.executeForTesting(
            #"UPDATE mcp_project_profile SET redactedColumnsJSON = '["email"]' WHERE profileID = ?"#,
            arguments: [orders.id]
        )
        let model = makeModel(store, box)

        #expect(model.unverifiedProfileIDs == [seeded.id: [orders.id]])
        #expect(model.unverifiedProjectIDs.isEmpty)
        let draft = try #require(model.draft(for: seeded.id))
        #expect(draft.access[orders.id] == .init(liveRead: false, redactedColumns: ["email"]))
        #expect(draft.access[reporting.id] == .init(liveRead: true, redactedColumns: ["phone"]))
    }

    /// Redacted columns are sealed with live reads off too, and turning live
    /// reads on later starts from the stored columns, so an edited row is
    /// marked whatever its live-read switch says.
    @Test func anAccessRowWithLiveReadsOffIsMarkedWhenItsRedactionsWereEdited() throws {
        let (store, orders, _) = try makeStore()
        let reporting = ConnectionProfile(driverID: "mysql", name: "Reporting")
        try store.save(reporting)
        let box = KeyBox()
        let seeded = try seedSealedProject(store, box, profiles: [
            MCPProfileAccess(profileID: orders.id, liveRead: false, redactedColumns: ["ssn"]),
            MCPProfileAccess(profileID: reporting.id, liveRead: false),
        ])
        try store.executeForTesting(
            "UPDATE mcp_project_profile SET redactedColumnsJSON = '[]' WHERE profileID = ?",
            arguments: [orders.id]
        )
        let model = makeModel(store, box)

        #expect(model.unverifiedProfileIDs == [seeded.id: [orders.id]])
    }

    /// Without the key that sealed the rows, missing or replaced, no row can
    /// be verified: every assigned connection is marked, as every project is.
    @Test(arguments: [false, true])
    func everyAccessRowIsMarkedWithoutTheKeyThatSealedIt(keyReplaced: Bool) throws {
        let (store, orders, events) = try makeStore()
        let box = KeyBox()
        let seeded = try seedSealedProject(store, box, profiles: [
            MCPProfileAccess(profileID: orders.id, liveRead: true, redactedColumns: ["email"]),
            MCPProfileAccess(profileID: events.id),
        ])
        box.data = keyReplaced ? SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) } : nil
        let model = makeModel(store, box)

        #expect(model.unverifiedProjectIDs == [seeded.id])
        #expect(model.unverifiedProfileIDs == [seeded.id: [orders.id, events.id]])
    }

    /// Each row's tag binds the project ID itself, so a row that verifies
    /// keeps its redacted columns trustworthy when only the project row was
    /// edited; the project-level mark covers that case.
    @Test func aProjectRowEditedInTheStoreFileLeavesItsVerifiedAccessRowsUnmarked() throws {
        let (store, orders, _) = try makeStore()
        let box = KeyBox()
        let seeded = try seedSealedProject(store, box, profiles: [
            MCPProfileAccess(profileID: orders.id, liveRead: true, redactedColumns: ["email"]),
        ])
        try store.executeForTesting(
            #"UPDATE mcp_project SET workspaceRootsJSON = '["/work/elsewhere"]' WHERE id = ?"#,
            arguments: [seeded.id]
        )
        let model = makeModel(store, box)

        #expect(model.unverifiedProjectIDs == [seeded.id])
        #expect(model.unverifiedProfileIDs.isEmpty)
    }

    /// A save seals the draft's settings under the new key, which clears the
    /// mark of the saved project. The same save clears, rather than re-signs,
    /// the tag of another project's row that did not verify, so that row
    /// stays marked.
    @Test func savingClearsTheMarkOfTheSavedProjectOnly() throws {
        let (store, orders, _) = try makeStore()
        let box = KeyBox()
        let billing = try seedSealedProject(store, box, profiles: [
            MCPProfileAccess(profileID: orders.id, liveRead: true, redactedColumns: ["email", "ssn"]),
        ])
        let analytics = try seedSealedProject(
            store, box, name: "Analytics", root: "/work/analytics",
            profiles: [MCPProfileAccess(profileID: orders.id, redactedColumns: ["ssn"])]
        )
        try store.executeForTesting(
            #"UPDATE mcp_project_profile SET redactedColumnsJSON = '["email"]' WHERE profileID = ?"#,
            arguments: [orders.id]
        )
        let model = makeModel(store, box)
        #expect(model.unverifiedProfileIDs == [billing.id: [orders.id], analytics.id: [orders.id]])

        let draft = try #require(model.draft(for: billing.id))
        #expect(model.save(draft))

        #expect(model.errorMessage == nil)
        #expect(model.unverifiedProfileIDs == [analytics.id: [orders.id]])
    }

    /// A row that does not verify opens with live reads off, and a save
    /// seals its stored redacted columns all the same, so the editor shows
    /// them without waiting for live reads to be turned on.
    @Test func aMarkedConnectionShowsItsRedactionsWithLiveReadsOff() throws {
        let (store, orders, _) = try makeStore()
        let box = KeyBox()
        let seeded = try seedSealedProject(store, box, profiles: [
            MCPProfileAccess(profileID: orders.id, liveRead: true, redactedColumns: ["email", "ssn"]),
        ])
        try store.executeForTesting(
            #"UPDATE mcp_project_profile SET redactedColumnsJSON = '["email"]' WHERE profileID = ?"#,
            arguments: [orders.id]
        )
        let model = makeModel(store, box)

        let draft = try #require(model.draft(for: seeded.id))
        #expect(draft.access[orders.id]?.liveRead == false)
        #expect(model.showsRedactions(for: orders.id, in: draft))
    }

    @Test func aVerifiedConnectionHidesItsRedactionsWithLiveReadsOff() throws {
        let (store, orders, _) = try makeStore()
        let reporting = ConnectionProfile(driverID: "mysql", name: "Reporting")
        try store.save(reporting)
        let box = KeyBox()
        let seeded = try seedSealedProject(store, box, profiles: [
            MCPProfileAccess(profileID: orders.id, redactedColumns: ["ssn"]),
        ])
        let model = makeModel(store, box)

        var draft = try #require(model.draft(for: seeded.id))
        draft.profileIDs.append(reporting.id)
        #expect(!model.showsRedactions(for: orders.id, in: draft))
        #expect(!model.showsRedactions(for: reporting.id, in: draft))
    }

    @Test func redactionsAreShownWhileLiveReadsAreOn() throws {
        let (store, orders, _) = try makeStore()
        let reporting = ConnectionProfile(driverID: "mysql", name: "Reporting")
        try store.save(reporting)
        let box = KeyBox()
        let seeded = try seedSealedProject(store, box, profiles: [
            MCPProfileAccess(profileID: orders.id, liveRead: true),
            MCPProfileAccess(profileID: reporting.id, redactedColumns: ["ssn"]),
        ])
        let model = makeModel(store, box)
        #expect(model.unverifiedProfileIDs.isEmpty)

        var draft = try #require(model.draft(for: seeded.id))
        draft.access[reporting.id]?.liveRead = true
        #expect(model.showsRedactions(for: orders.id, in: draft))
        #expect(model.showsRedactions(for: reporting.id, in: draft))
    }

    /// A row marked in one project says nothing about the same connection's
    /// row in another project, which is sealed on its own.
    @Test func aConnectionMarkedInAnotherProjectHidesItsRedactionsWithLiveReadsOff() throws {
        let (store, orders, _) = try makeStore()
        let box = KeyBox()
        let billing = try seedSealedProject(store, box, profiles: [
            MCPProfileAccess(profileID: orders.id, liveRead: true, redactedColumns: ["email", "ssn"]),
        ])
        let analytics = try seedSealedProject(
            store, box, name: "Analytics", root: "/work/analytics",
            profiles: [MCPProfileAccess(profileID: orders.id, redactedColumns: ["ssn"])]
        )
        try store.executeForTesting(
            #"UPDATE mcp_project_profile SET redactedColumnsJSON = '["email"]' WHERE projectID = ? AND profileID = ?"#,
            arguments: [billing.id, orders.id]
        )
        let model = makeModel(store, box)
        #expect(model.unverifiedProfileIDs == [billing.id: [orders.id]])

        let draft = try #require(model.draft(for: analytics.id))
        #expect(!model.showsRedactions(for: orders.id, in: draft))
    }

    /// A row that verifies again by the time its editor opens, here restored
    /// in the store file, is no longer marked: a mark that outlived it would
    /// show a notice for settings that check out.
    @Test func aConnectionThatVerifiesAgainWhenItsDraftOpensIsNoLongerMarked() throws {
        let (store, orders, _) = try makeStore()
        let box = KeyBox()
        let seeded = try seedSealedProject(store, box, profiles: [
            MCPProfileAccess(profileID: orders.id, liveRead: true, redactedColumns: ["email", "ssn"]),
        ])
        try store.executeForTesting(
            #"UPDATE mcp_project_profile SET redactedColumnsJSON = '["email"]' WHERE profileID = ?"#,
            arguments: [orders.id]
        )
        let model = makeModel(store, box)
        #expect(model.unverifiedProfileIDs == [seeded.id: [orders.id]])
        try store.executeForTesting(
            #"UPDATE mcp_project_profile SET redactedColumnsJSON = '["email","ssn"]' WHERE profileID = ?"#,
            arguments: [orders.id]
        )

        let draft = try #require(model.draft(for: seeded.id))

        #expect(draft.access[orders.id]?.liveRead == true)
        #expect(model.unverifiedProfileIDs.isEmpty)
    }

    /// The marks come from the last reload, while a draft reads the store
    /// when it opens. A connection edited in the main window while Settings
    /// stays open, here moved to another host, no longer verifies its row:
    /// the draft opens it with live reads off, so the mark is read with the
    /// draft and the stored columns are shown before a save seals them.
    @Test func aConnectionEditedAfterTheLastReloadIsMarkedWhenItsDraftOpens() throws {
        let (store, orders, _) = try makeStore()
        let box = KeyBox()
        let seeded = try seedSealedProject(store, box, profiles: [
            MCPProfileAccess(profileID: orders.id, liveRead: true, redactedColumns: ["email"]),
        ])
        let model = makeModel(store, box)
        #expect(model.unverifiedProfileIDs.isEmpty)
        var moved = orders
        moved.host = "replica.example.test"
        try store.save(moved)

        let draft = try #require(model.draft(for: seeded.id))

        #expect(draft.access[orders.id] == .init(liveRead: false, redactedColumns: ["email"]))
        #expect(model.unverifiedProfileIDs == [seeded.id: [orders.id]])
        #expect(model.showsRedactions(for: orders.id, in: draft))
    }

    @Test func reloadClearsAStaleError() throws {
        let (store, _, _) = try makeStore()
        let box = KeyBox()
        box.readError = InjectedReadFailure()
        let model = makeModel(store, box)
        var draft = model.draftForNewProject()
        draft.name = "Billing"
        #expect(model.save(draft) == false)
        #expect(model.errorMessage != nil)

        model.reload()

        #expect(model.errorMessage == nil)
    }

    @Test func rootValidation() throws {
        let wholeDisk = L("A workspace root cannot be the whole disk.")
        #expect(MCPProjectsSettingsModel.validateRoot("/") == wholeDisk)
        #expect(MCPProjectsSettingsModel.validateRoot("/private/tmp/../..") == wholeDisk)
        #expect(MCPProjectsSettingsModel.validateRoot("//") == wholeDisk)
        #expect(MCPProjectsSettingsModel.validateRoot("work/billing") != nil)
        #expect(MCPProjectsSettingsModel.validateRoot("") != nil)
        #expect(MCPProjectsSettingsModel.validateRoot("~/work/billing") == L("A workspace root must be an absolute path."))
        #expect(MCPProjectsSettingsModel.validateRoot("/work/billing") == nil)
        #expect(MCPProjectsSettingsModel.validateRoot("/work/billing/api") == nil)

        let home = NSHomeDirectory()
        #expect(MCPProjectsSettingsModel.validateRoot(home) == nil)
        #expect(MCPProjectsSettingsModel.isHomeDirectory(home))
        #expect(MCPProjectsSettingsModel.isHomeDirectory(home + "/"))
        #expect(!MCPProjectsSettingsModel.isHomeDirectory(home + "/Projects"))
    }

    @Test func nestedRootsSaveButWholeDiskRootIsRefusedBeforeTheKeyIsTouched() throws {
        let (store, _, _) = try makeStore()
        let box = KeyBox()
        let model = makeModel(store, box)

        var outer = model.draftForNewProject()
        outer.name = "Monorepo"
        outer.workspaceRoots = ["/work/monorepo"]
        var inner = model.draftForNewProject()
        inner.name = "Monorepo API"
        inner.workspaceRoots = ["/work/monorepo/api"]
        #expect(model.save(outer))
        #expect(model.save(inner))
        #expect(try store.mcpProjects().count == 2)

        let writesBefore = box.writeCount
        var disk = model.draftForNewProject()
        disk.name = "Everything"
        disk.workspaceRoots = ["/work/other", "/private/tmp/../.."]
        #expect(model.save(disk) == false)
        #expect(model.errorMessage == L("A workspace root cannot be the whole disk."))
        #expect(try store.mcpProject(id: disk.id) == nil)
        #expect(box.writeCount == writesBefore)
    }

    /// Two projects with the same folder tie for every workspace inside it,
    /// and the helper then serves neither. The comparison follows symbolic
    /// links and drops a trailing slash, as the store and the helper do.
    @Test func aWorkspaceFolderAnotherProjectUsesIsRefusedBeforeTheKeyIsTouched() throws {
        let (store, _, _) = try makeStore()
        let box = KeyBox()
        let model = makeModel(store, box)
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("berrydb-root-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let checkout = directory.appendingPathComponent("checkout", isDirectory: true)
        let alias = directory.appendingPathComponent("alias")
        try FileManager.default.createDirectory(at: checkout, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: checkout)
        var billing = model.draftForNewProject()
        billing.name = "Billing"
        billing.workspaceRoots = ["/work/billing", checkout.path]
        #expect(model.save(billing))
        let keyBefore = try #require(box.data)
        let writesBefore = box.writeCount

        for root in ["/work/billing/", alias.path] {
            var staging = model.draftForNewProject()
            staging.name = "Staging \(root)"
            staging.workspaceRoots = ["/work/staging", root]
            #expect(model.save(staging) == false)
            #expect(model.errorMessage == L("Another project already uses the workspace folder \(root). Agents working there would get neither project."))
            #expect(try store.mcpProjects().map(\.id) == [billing.id])
            #expect(box.data == keyBefore)
            #expect(box.writeCount == writesBefore)
        }
    }

    @Test func snippetsAbsentWithoutBundledHelper() throws {
        let (store, _, _) = try makeStore()
        // The test runner's main bundle never contains the helper, so the
        // default lookup must find nothing.
        let model = MCPProjectsSettingsModel(
            store: store, keyStore: KeyBox().keyStore, auditKeyStore: AuditKeyBox().keyStore)
        #expect(model.configurationSnippets(project: UUID()).isEmpty)

        let bundle = FileManager.default.temporaryDirectory
            .appendingPathComponent("berrydb-helper-lookup-\(UUID().uuidString).app", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: bundle) }
        try FileManager.default.createDirectory(
            at: bundle.appendingPathComponent("Contents/Helpers", isDirectory: true),
            withIntermediateDirectories: true
        )
        #expect(MCPProjectsSettingsModel.bundledHelperURL(in: bundle) == nil)

        let helper = bundle.appendingPathComponent("Contents/Helpers/berrydb-mcp")
        try Data().write(to: helper)
        #expect(MCPProjectsSettingsModel.bundledHelperURL(in: bundle)?.path == helper.path)
    }

    @Test func snippetsQuoteTheHelperPath() throws {
        let (store, _, _) = try makeStore()
        let helper = URL(fileURLWithPath: "/Applications/Berry DB.app/Contents/Helpers/berrydb-mcp")
        let model = makeModel(store, KeyBox(), helperURL: helper)
        var draft = model.draftForNewProject()
        draft.id = UUID(uuidString: "6F9619FF-8B86-D011-B42D-00C04FC964FF")!
        draft.name = "Billing"
        #expect(model.save(draft))

        let snippets = model.configurationSnippets(project: draft.id)

        let quoted = "'/Applications/Berry DB.app/Contents/Helpers/berrydb-mcp'"
        let explicit = " --project 6f9619ff-8b86-d011-b42d-00c04fc964ff"
        #expect(Array(snippets.map(\.text).prefix(6)) == [
            "claude mcp add --scope user berrydb -- \(quoted)",
            "codex mcp add berrydb -- \(quoted)",
            "agy mcp add berrydb -- \(quoted)",
            "claude mcp add --scope user berrydb -- \(quoted)\(explicit)",
            "codex mcp add berrydb -- \(quoted)\(explicit)",
            "agy mcp add berrydb -- \(quoted)\(explicit)",
        ])
        #expect(Array(snippets.map(\.host).prefix(3)) == ["Claude Code", "Codex", "Antigravity"])
        // The pinned entries are installed at the same user scope, so their
        // label must not read as a narrower scope.
        #expect(Array(snippets.map(\.host)[3 ..< 6])
            == ["Claude Code", "Codex", "Antigravity"].map { L("\($0), always this project") })
        #expect(Array(snippets.map(\.caption).prefix(6)) == Array(repeating: nil, count: 6))
    }

    @Test func pinnedSnippetsOnlyForASavedProject() throws {
        let (store, _, _) = try makeStore()
        let helper = URL(fileURLWithPath: "/Applications/BerryDB.app/Contents/Helpers/berrydb-mcp")
        let model = makeModel(store, KeyBox(), helperURL: helper)
        var draft = model.draftForNewProject()
        draft.name = "Billing"

        #expect(!model.isSaved(draft.id))
        let unsaved = model.configurationSnippets(project: draft.id)
        #expect(unsaved.count == 3)
        #expect(!unsaved.contains { $0.text.contains("--project") })

        #expect(model.save(draft))
        #expect(model.isSaved(draft.id))
        let saved = model.configurationSnippets(project: draft.id)
        #expect(saved.count == 8)
        #expect(saved.filter { $0.text.hasSuffix("--project \(draft.id.uuidString.lowercased())") }.count == 3)
    }

    /// Inside POSIX single quotes every character is literal, including
    /// `"`, `\`, `$`, a backtick and the `!` that bash and zsh expand inside
    /// double quotes in an interactive shell; only `'` itself has to close
    /// the quotes, be escaped, and reopen them.
    @Test func snippetsQuoteTheHelperPathInSingleQuotes() throws {
        let (store, _, _) = try makeStore()
        let helper = URL(fileURLWithPath: #"/Users/a"b/$HOME/`x`/it's!!/back\slash/berrydb-mcp"#)
        let model = makeModel(store, KeyBox(), helperURL: helper)

        let first = try #require(model.configurationSnippets(project: UUID()).first)

        #expect(first.text == #"claude mcp add --scope user berrydb -- '/Users/a"b/$HOME/`x`/it'\''s!!/back\slash/berrydb-mcp'"#)
    }

    // MARK: Per-repository entries

    private static let claudeRepositoryCaption = L("Run it in the repository’s top folder. It writes .mcp.json there, which can be committed. Once you approve the entry in an interactive Claude Code session, Claude Code uses it in this repository instead of a user-level berrydb entry; until then, it uses the user-level entry.")
    private static let codexRepositoryCaption = L("Add it to .codex/config.toml in the repository. Codex reads that file only once the project is trusted, and there it takes precedence over the user-level berrydb entry.")

    /// The entries name the project by its saved name, so a committed file
    /// keeps working in every clone and for a teammate whose project has
    /// the same name.
    @Test func aSavedProjectGetsPerRepositoryEntriesThatNameIt() throws {
        let (store, _, _) = try makeStore()
        let helper = URL(fileURLWithPath: "/Applications/Berry DB.app/Contents/Helpers/berrydb-mcp")
        let model = makeModel(store, KeyBox(), helperURL: helper)
        let billing = try savedDraft(named: "  Billing API ", in: model)

        let entries = Array(model.configurationSnippets(project: billing.id).suffix(2))

        #expect(entries == [
            MCPProjectsSettingsModel.AgentSetupEntry(
                host: L("\("Claude Code"), this repository"),
                text: "claude mcp add --scope project berrydb -- '/Applications/Berry DB.app/Contents/Helpers/berrydb-mcp' --project 'Billing API'",
                caption: Self.claudeRepositoryCaption
            ),
            MCPProjectsSettingsModel.AgentSetupEntry(
                host: L("\("Codex"), this repository"),
                text: #"""
                [mcp_servers.berrydb]
                command = "/Applications/Berry DB.app/Contents/Helpers/berrydb-mcp"
                args = ["--project", "Billing API"]
                """#,
                caption: Self.codexRepositoryCaption
            ),
        ])
    }

    /// The name and the helper path are written as given, inside the
    /// quoting each format needs: POSIX single quotes for the command, TOML
    /// basic strings for the Codex file.
    @Test func perRepositoryEntriesQuoteTheNameForTheShellAndForTOML() throws {
        let (store, _, _) = try makeStore()
        let helper = URL(fileURLWithPath: #"/Users/a"b/it's!/back\slash/berrydb-mcp"#)
        let model = makeModel(store, KeyBox(), helperURL: helper)
        let draft = try savedDraft(named: "a\"b\\c $HOME `x` it's !! y\nz", in: model)

        let entries = model.configurationSnippets(project: draft.id).suffix(2).map(\.text)

        #expect(entries.first == #"claude mcp add --scope project berrydb -- '/Users/a"b/it'\''s!/back\slash/berrydb-mcp' --project 'a"b\c $HOME `x` it'\''s !! y"#
            + "\n" + #"z'"#)
        #expect(entries.last == #"""
            [mcp_servers.berrydb]
            command = "/Users/a\"b/it's!/back\\slash/berrydb-mcp"
            args = ["--project", "a\"b\\c $HOME `x` it's !! y\nz"]
            """#)
    }

    /// A quote followed by a combining mark is one `Character`, which does
    /// not equal `'`, while the shell reads the quote on its own and closes
    /// the quotes there (see `shellQuoted`). The quote is still written as
    /// `'\''`, so the rest of the name stays one literal argument, and a
    /// mark at the start of a name stays inside the quotes. Compared as
    /// UTF-8 bytes, since `String` equality treats canonically equivalent
    /// spellings as equal.
    @Test func shellQuotingFindsAQuoteBeforeACombiningMark() throws {
        let (store, _, _) = try makeStore()
        let helper = URL(fileURLWithPath: "/Applications/BerryDB.app/Contents/Helpers/berrydb-mcp")
        let model = makeModel(store, KeyBox(), helperURL: helper)
        let draft = try savedDraft(named: "x'\u{0301} y '", in: model)

        let command = try #require(model.configurationSnippets(project: draft.id).suffix(2).first?.text)

        #expect(Array(command.utf8) == Array(
            ("claude mcp add --scope project berrydb -- '/Applications/BerryDB.app/Contents/Helpers/berrydb-mcp'"
                + " --project 'x'\\''\u{0301} y '\\'''").utf8
        ))

        let leading = try savedDraft(named: "\u{0301}x", in: model)
        let leadingCommand = try #require(model.configurationSnippets(project: leading.id).suffix(2).first?.text)
        #expect(Array(leadingCommand.utf8) == Array(
            ("claude mcp add --scope project berrydb -- '/Applications/BerryDB.app/Contents/Helpers/berrydb-mcp'"
                + " --project '\u{0301}x'").utf8
        ))
    }

    /// TOML 1.0 basic strings escape `"` and `\` and every control
    /// character, with the short form where one exists
    /// (https://toml.io/en/v1.0.0#string).
    @Test func tomlQuotingEscapesQuotesBackslashesAndControlCharacters() {
        #expect(MCPProjectsSettingsModel.tomlQuoted("Billing API") == #""Billing API""#)
        #expect(MCPProjectsSettingsModel.tomlQuoted(#"a"b\c $x `y`"#) == #""a\"b\\c $x `y`""#)
        #expect(MCPProjectsSettingsModel.tomlQuoted("\u{08}\t\n\u{0C}\r") == #""\b\t\n\f\r""#)
        #expect(MCPProjectsSettingsModel.tomlQuoted("a\r\nb") == #""a\r\nb""#)
        #expect(MCPProjectsSettingsModel.tomlQuoted("\u{00}\u{1B}\u{1F}\u{7F}") == #""\u0000\u001B\u001F\u007F""#)
        #expect(MCPProjectsSettingsModel.tomlQuoted("Café ☕") == #""Café ☕""#)
    }

    @Test func checklistRowShowsDriverAndGroupSoSameNamedProfilesDiffer() {
        let local = ConnectionProfile(driverID: "postgres", name: "Berry DA Tool")
        let remote = ConnectionProfile(
            driverID: "postgres",
            name: "Berry DA Tool",
            groupName: "Production Remote Server",
            envColor: "production"
        )

        let localDetail = MCPProjectsSettingsModel.connectionRowDetail(for: local)
        let remoteDetail = MCPProjectsSettingsModel.connectionRowDetail(for: remote)

        #expect(localDetail.text == "postgres")
        #expect(remoteDetail.text == "postgres · Production Remote Server")
        #expect(localDetail != remoteDetail)
    }

    @Test func checklistRowOmitsABlankGroupName() {
        let blank = ConnectionProfile(driverID: "mysql", name: "Reporting", groupName: "  ")
        let padded = ConnectionProfile(driverID: "mysql", name: "Reporting", groupName: " Staging ")

        #expect(MCPProjectsSettingsModel.connectionRowDetail(for: blank).text == "mysql")
        #expect(MCPProjectsSettingsModel.connectionRowDetail(for: padded).text == "mysql · Staging")
    }

    @Test func checklistRowFlagsOnlyTheProductionLabel() {
        func isProduction(_ envColor: String?) -> Bool {
            let profile = ConnectionProfile(driverID: "postgres", name: "Orders", envColor: envColor)
            return MCPProjectsSettingsModel.connectionRowDetail(for: profile).isProduction
        }

        #expect(isProduction("production"))
        #expect(!isProduction(nil))
        #expect(!isProduction("staging"))
        #expect(!isProduction(""))
    }

    @Test func severalChosenFoldersAreAllAdded() {
        let result = MCPProjectsSettingsModel.addingRoots(
            ["/work/billing", "/work/billing-api", "/work/ledger"],
            to: ["/work/existing"]
        )

        #expect(result.roots == ["/work/existing", "/work/billing", "/work/billing-api", "/work/ledger"])
        #expect(result.rejections.isEmpty)
    }

    @Test func aRejectedFolderIsReportedWithoutDroppingTheAcceptedOnes() {
        let result = MCPProjectsSettingsModel.addingRoots(["/work/billing", "/", "/work/ledger"], to: [])

        #expect(result.roots == ["/work/billing", "/work/ledger"])
        #expect(result.rejections == ["/: " + L("A workspace root cannot be the whole disk.")])
    }

    @Test func everyRejectedFolderGetsItsOwnLine() {
        let result = MCPProjectsSettingsModel.addingRoots(["/", "relative/path"], to: ["/work/existing"])

        #expect(result.roots == ["/work/existing"])
        #expect(result.rejections == [
            "/: " + L("A workspace root cannot be the whole disk."),
            "relative/path: " + L("A workspace root must be an absolute path."),
        ])
    }

    @Test func foldersAlreadyInTheDraftOrRepeatedInTheSelectionAreAddedOnce() {
        let result = MCPProjectsSettingsModel.addingRoots(
            ["/work/billing", "/work/billing/", "/work/ledger", "/work/ledger"],
            to: ["/work/billing"]
        )

        #expect(result.roots == ["/work/billing", "/work/ledger"])
        #expect(result.rejections.isEmpty)
    }

    // MARK: Unique names

    private static let duplicateName = L("Another project already uses this name. Agent entries can select a project by its name.")

    @Test func aNameAnotherProjectUsesIsRefusedBeforeTheKeyIsTouched() throws {
        let (store, _, _) = try makeStore()
        let box = KeyBox()
        let model = makeModel(store, box)
        var billing = model.draftForNewProject()
        billing.name = "Billing"
        #expect(model.save(billing))
        let keyBefore = try #require(box.data)
        let writesBefore = box.writeCount

        var duplicate = model.draftForNewProject()
        duplicate.name = "  BILLING "
        #expect(model.save(duplicate) == false)

        #expect(model.errorMessage == Self.duplicateName)
        #expect(try store.mcpProjects().map(\.id) == [billing.id])
        #expect(box.data == keyBefore)
        #expect(box.writeCount == writesBefore)
    }

    @Test func renamingOntoAnotherProjectsNameIsRefusedButRecasingItsOwnIsNot() throws {
        let (store, _, _) = try makeStore()
        let model = makeModel(store, KeyBox())
        var billing = model.draftForNewProject()
        billing.name = "Billing"
        var analytics = model.draftForNewProject()
        analytics.name = "Analytics"
        #expect(model.save(billing))
        #expect(model.save(analytics))

        var renamed = try #require(model.draft(for: analytics.id))
        renamed.name = "billing"
        #expect(model.save(renamed) == false)
        #expect(model.errorMessage == Self.duplicateName)
        #expect(try store.mcpProject(id: analytics.id)?.name == "Analytics")

        var recased = try #require(model.draft(for: billing.id))
        recased.name = "BILLING"
        #expect(model.save(recased))
        #expect(try store.mcpProject(id: billing.id)?.name == "BILLING")
    }

    /// The helper reads a `--project` value shaped like a UUID as an ID, so
    /// an agent entry naming such a project could never select it, and
    /// could select another project whose ID that is.
    @Test func aNameShapedLikeAProjectIDIsRefusedBeforeTheKeyIsTouched() throws {
        let (store, _, _) = try makeStore()
        let box = KeyBox()
        let model = makeModel(store, box)
        var billing = model.draftForNewProject()
        billing.name = "Billing"
        #expect(model.save(billing))
        let keyBefore = try #require(box.data)
        let writesBefore = box.writeCount
        let message = L("A project name cannot have the form of a project ID.")

        var shapedLikeAnID = model.draftForNewProject()
        shapedLikeAnID.name = " 6f9619ff-8b86-d011-b42d-00c04fc964ff\n"
        #expect(model.save(shapedLikeAnID) == false)
        #expect(model.errorMessage == message)
        var renamed = try #require(model.draft(for: billing.id))
        renamed.name = "6F9619FF-8B86-D011-B42D-00C04FC964FF"
        #expect(model.save(renamed) == false)
        #expect(model.errorMessage == message)

        #expect(try store.mcpProjects().map(\.name) == ["Billing"])
        #expect(box.data == keyBefore)
        #expect(box.writeCount == writesBefore)

        var almost = model.draftForNewProject()
        almost.name = "6F9619FF-8B86-D011-B42D"
        #expect(model.save(almost))
    }

    @Test func aNameIsSavedTrimmed() throws {
        let (store, _, _) = try makeStore()
        let model = makeModel(store, KeyBox())
        var draft = model.draftForNewProject()
        draft.name = "  Billing \n"

        #expect(model.save(draft))

        #expect(try store.mcpProject(id: draft.id)?.name == "Billing")
    }

    /// An agent entry can name the project with `--project <name>`, so a
    /// rename that the name rule does not absorb leaves every such entry
    /// selecting nothing.
    @Test func renamingASavedProjectWarnsThatEntriesNamingTheOldNameStopSelectingIt() throws {
        let (store, _, _) = try makeStore()
        let model = makeModel(store, KeyBox())
        let billing = try savedDraft(named: "Billing", in: model)
        let notice = L("Agent entries that name “\("Billing")” stop selecting this project until they use the new name.")

        var renamed = billing
        renamed.name = "Billing API"
        #expect(model.renameNotice(for: renamed) == notice)
        var recased = billing
        recased.name = " BILLING "
        #expect(model.renameNotice(for: recased) == nil)
        #expect(model.renameNotice(for: billing) == nil)
        var cleared = billing
        cleared.name = "  "
        #expect(model.renameNotice(for: cleared) == nil)
        var unsaved = model.draftForNewProject()
        unsaved.name = "Ledger"
        #expect(model.renameNotice(for: unsaved) == nil)
    }

    // MARK: Live reads

    /// Stands in for the privilege check, which would otherwise open a
    /// connection to a real server.
    final class PrivilegeCheckStub: @unchecked Sendable {
        var result: Result<[String], Error>
        var callCount = 0
        var checkedProfiles: [ConnectionProfile] = []

        init(_ result: Result<[String], Error>) {
            self.result = result
        }

        var checker: @Sendable (ConnectionProfile) async throws -> [String] {
            { profile in
                self.callCount += 1
                self.checkedProfiles.append(profile)
                return try self.result.get()
            }
        }
    }

    /// Counts calls made from concurrently running checks.
    final class CallCounter: Sendable {
        private let calls = Mutex(0)

        var count: Int { calls.withLock { $0 } }

        /// The number of calls before this one.
        func next() -> Int {
            calls.withLock { count in
                defer { count += 1 }
                return count
            }
        }
    }

    /// A wait that ignores cancellation, as a driver call that never answers
    /// does, until `release()`.
    final class Hold: Sendable {
        private struct State {
            var released = false
            var waiting: CheckedContinuation<Void, Never>?
        }

        private let state = Mutex(State())

        func wait() async {
            await withCheckedContinuation { continuation in
                let released = state.withLock { state in
                    if !state.released { state.waiting = continuation }
                    return state.released
                }
                if released { continuation.resume() }
            }
        }

        func release() {
            let waiting = state.withLock { state in
                state.released = true
                defer { state.waiting = nil }
                return state.waiting
            }
            waiting?.resume()
        }
    }

    /// Polls `condition` for up to about two seconds; the expectations that
    /// follow report a condition that never came true.
    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0 ..< 2000 where !condition() {
            try await Task.sleep(for: .milliseconds(1))
        }
    }

    private struct InjectedCheckFailure: LocalizedError {
        var errorDescription: String? { "role lookup failed" }
    }

    private static let productionConsentMissing = { (name: String) in
        L("Live reads on \(name) need your confirmation that you reviewed its redacted columns and accept reads on this production database.")
    }

    private static let writableRoleNotAcknowledged = { (name: String) in
        L("Live reads on \(name) need your confirmation to use this connection anyway, since its privileges were not found read-only.")
    }

    private static let privilegeCheckNotFinished = { (name: String) in
        L("Live reads on \(name) need a finished privilege check. Save again once it is done.")
    }

    /// A new enabled project that assigns `profile` with live reads on.
    private func liveReadDraft(
        _ model: MCPProjectsSettingsModel, _ profile: ConnectionProfile, redacted: [String] = []
    ) -> MCPProjectsSettingsModel.Draft {
        var draft = model.draftForNewProject()
        draft.name = "Billing"
        draft.isEnabled = true
        draft.profileIDs = [profile.id]
        draft.access[profile.id] = .init(liveRead: true, redactedColumns: redacted)
        return draft
    }

    private func seedKey(_ box: KeyBox) {
        box.data = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
    }

    @Test func turningLiveReadsOnSealsThemWithTheRedactions() throws {
        let (store, _, _) = try makeStore()
        let local = ConnectionProfile(driverID: "sqlite", name: "Local", filePath: "/data/local.sqlite")
        try store.save(local)
        let box = KeyBox()
        let model = makeModel(store, box)

        let draft = liveReadDraft(model, local, redacted: ["Email"])
        #expect(model.save(draft))

        #expect(model.errorMessage == nil)
        let verified = try #require(try store.verifiedMCPProject(id: draft.id, key: box.key))
        #expect(verified.liveReadProfileIDs == [local.id])
        #expect(verified.project.profiles == [MCPProfileAccess(profileID: local.id, liveRead: true, redactedColumns: ["email"])])
        let reopened = try #require(model.draft(for: draft.id))
        #expect(reopened.access[local.id] == .init(liveRead: true, redactedColumns: ["email"]))
    }

    @Test func aProductionProfileNeedsTheConsentToTurnLiveReadsOn() throws {
        let (store, _, _) = try makeStore()
        let ledger = ConnectionProfile(
            driverID: "sqlite", name: "Ledger", envColor: "production", filePath: "/data/ledger.sqlite"
        )
        try store.save(ledger)
        let box = KeyBox()
        seedKey(box)
        let model = makeModel(store, box)
        let keyBefore = box.data

        var draft = liveReadDraft(model, ledger)
        for acknowledged: Set<MCPProjectsSettingsModel.Acknowledgment> in [
            [], [.writableRole(ledger.id)], [.production(UUID())],
        ] {
            draft.acknowledged = acknowledged
            #expect(model.save(draft) == false)
            #expect(model.errorMessage == Self.productionConsentMissing("Ledger"))
            #expect(try store.mcpProject(id: draft.id) == nil)
            #expect(box.writeCount == 0)
            #expect(box.data == keyBefore)
        }

        draft.acknowledged = [.production(ledger.id)]
        #expect(model.save(draft))
        let verified = try #require(try store.verifiedMCPProject(id: draft.id, key: box.key))
        #expect(verified.liveReadProfileIDs == [ledger.id])
    }

    nonisolated private static let consentNow = Date(timeIntervalSince1970: 1_800_000_000)

    private func productionLedger(_ store: BerryStore) throws -> ConnectionProfile {
        let ledger = ConnectionProfile(
            driverID: "sqlite", name: "Ledger", envColor: "production", filePath: "/data/ledger.sqlite"
        )
        try store.save(ledger)
        return ledger
    }

    @Test func turningLiveReadsOnAProductionProfileSealsTheDefaultExpiry() throws {
        let (store, _, _) = try makeStore()
        let ledger = try productionLedger(store)
        let box = KeyBox()
        let model = makeModel(store, box, now: { Self.consentNow })

        var draft = liveReadDraft(model, ledger)
        draft.acknowledged = [.production(ledger.id)]
        #expect(model.save(draft))

        let verified = try #require(try store.verifiedMCPProject(id: draft.id, key: box.key))
        let expected = Date(timeIntervalSince1970: 1_800_000_000 + 86_400)
        #expect(verified.project.profiles.first?.liveReadUntil == expected)
    }

    @Test func turningLiveReadsOnSealsThePickedDuration() throws {
        let (store, _, _) = try makeStore()
        let ledger = try productionLedger(store)
        let box = KeyBox()
        let model = makeModel(store, box, now: { Self.consentNow })

        var draft = liveReadDraft(model, ledger)
        draft.acknowledged = [.production(ledger.id)]
        let picked = Self.consentNow.addingTimeInterval(3_600)
        draft.access[ledger.id]?.liveReadUntil = picked
        #expect(model.save(draft))

        let verified = try #require(try store.verifiedMCPProject(id: draft.id, key: box.key))
        #expect(verified.project.profiles.first?.liveReadUntil == picked)
    }

    @Test func needsProductionConsentForATurnOnAndForARenewalOnly() throws {
        let (store, _, _) = try makeStore()
        let ledger = try productionLedger(store)
        let archive = ConnectionProfile(
            driverID: "sqlite", name: "Archive", envColor: "production", filePath: "/data/archive.sqlite"
        )
        try store.save(archive)
        let box = KeyBox()
        let stored = Self.consentNow.addingTimeInterval(3_600)
        let seeded = try seedSealedProject(store, box, profiles: [
            MCPProfileAccess(profileID: ledger.id, liveRead: true, liveReadUntil: stored),
            MCPProfileAccess(profileID: archive.id, liveRead: false),
        ])
        let model = makeModel(store, box, now: { Self.consentNow })

        var draft = try #require(model.draft(for: seeded.id))
        #expect(draft.storedLiveReadUntil == [ledger.id: stored])
        #expect(MCPProjectsSettingsModel.needsProductionConsent(archive.id, in: draft) == false)
        draft.access[archive.id]?.liveRead = true
        #expect(MCPProjectsSettingsModel.needsProductionConsent(archive.id, in: draft))

        #expect(MCPProjectsSettingsModel.needsProductionConsent(ledger.id, in: draft) == false)
        draft.access[ledger.id]?.liveReadUntil = Self.consentNow.addingTimeInterval(28_800)
        #expect(MCPProjectsSettingsModel.needsProductionConsent(ledger.id, in: draft))
        draft.access[ledger.id]?.liveReadUntil = stored
        #expect(MCPProjectsSettingsModel.needsProductionConsent(ledger.id, in: draft) == false)
    }

    @Test func anUnrepresentableExpiryIsRefusedBeforeTheKeyRotates() throws {
        let (store, _, _) = try makeStore()
        let ledger = try productionLedger(store)
        let box = KeyBox()
        let seeded = try seedSealedProject(store, box, profiles: [
            MCPProfileAccess(profileID: ledger.id, liveRead: true, liveReadUntil: Self.consentNow.addingTimeInterval(3_600)),
        ])
        let model = makeModel(store, box, now: { Self.consentNow })
        let keyBefore = box.data
        let projectBefore = try store.mcpProject(id: seeded.id)

        var draft = try #require(model.draft(for: seeded.id))
        draft.access[ledger.id]?.liveReadUntil = Date(timeIntervalSince1970: 1e300)
        draft.acknowledged = [.production(ledger.id)]
        #expect(model.save(draft) == false)

        #expect(model.errorMessage == L("Live reads on \("Ledger") have an expiry that cannot be stored."))
        #expect(box.writeCount == 0)
        #expect(box.data == keyBefore)
        #expect(try store.mcpProject(id: seeded.id) == projectBefore)
        let verified = try #require(try store.verifiedMCPProject(id: seeded.id, key: box.key, now: Self.consentNow))
        #expect(verified.liveReadProfileIDs == [ledger.id])
    }

    @Test func anUnlabeledProfileNeverCarriesAnExpiry() throws {
        let (store, _, _) = try makeStore()
        let local = ConnectionProfile(driverID: "sqlite", name: "Local", filePath: "/data/local.sqlite")
        try store.save(local)
        let box = KeyBox()
        let model = makeModel(store, box, now: { Self.consentNow })

        var draft = liveReadDraft(model, local)
        draft.access[local.id]?.liveReadUntil = Self.consentNow.addingTimeInterval(3_600)
        #expect(model.save(draft))

        let verified = try #require(try store.verifiedMCPProject(id: draft.id, key: box.key))
        #expect(verified.project.profiles.first?.liveReadUntil == nil)
    }

    @Test func renewingAProductionConsentNeedsTheAcknowledgment() throws {
        let (store, _, _) = try makeStore()
        let ledger = try productionLedger(store)
        let box = KeyBox()
        let stored = Self.consentNow.addingTimeInterval(3_600)
        let seeded = try seedSealedProject(store, box, profiles: [
            MCPProfileAccess(profileID: ledger.id, liveRead: true, liveReadUntil: stored),
        ])
        let model = makeModel(store, box, now: { Self.consentNow })

        var draft = try #require(model.draft(for: seeded.id))
        let renewed = Self.consentNow.addingTimeInterval(28_800)
        draft.access[ledger.id]?.liveReadUntil = renewed
        #expect(MCPProjectsSettingsModel.renewsProductionConsent(ledger.id, in: draft, editing: seeded))
        #expect(model.save(draft) == false)
        #expect(model.errorMessage == Self.productionConsentMissing("Ledger"))

        draft.acknowledged = [.production(ledger.id)]
        #expect(model.save(draft))
        let verified = try #require(try store.verifiedMCPProject(id: seeded.id, key: box.key))
        #expect(verified.project.profiles.first?.liveReadUntil == renewed)
    }

    @Test func theDraftShowsTheStoredExpiryAndSavingWithoutRenewingKeepsIt() throws {
        let (store, _, _) = try makeStore()
        let ledger = try productionLedger(store)
        for offset in [-7_200.0, 3_600.0] {
            let box = KeyBox()
            let stored = Self.consentNow.addingTimeInterval(offset)
            let seeded = try seedSealedProject(store, box, name: "P\(offset)", root: "/work/\(offset)", profiles: [
                MCPProfileAccess(profileID: ledger.id, liveRead: true, liveReadUntil: stored),
            ])
            let model = makeModel(store, box, now: { Self.consentNow })

            let draft = try #require(model.draft(for: seeded.id))
            #expect(draft.access[ledger.id]?.liveReadUntil == stored)
            #expect(model.save(draft))
            let verified = try #require(try store.verifiedMCPProject(id: seeded.id, key: box.key))
            #expect(verified.project.profiles.first?.liveReadUntil == stored)
            try store.deleteMCPProject(id: seeded.id, sealingKey: SymmetricKey(size: .bits256), previousKey: box.key)
        }
    }

    @Test func liveReadStatusReportsUntilAndExpired() throws {
        let (store, _, _) = try makeStore()
        let ledger = try productionLedger(store)
        let model = makeModel(store, KeyBox(), now: { Self.consentNow })
        var draft = model.draftForNewProject()
        draft.profileIDs = [ledger.id]

        #expect(model.liveReadStatus(for: ledger.id, in: draft) == .none)
        draft.access[ledger.id] = .init(liveRead: true)
        #expect(model.liveReadStatus(for: ledger.id, in: draft) == .none)
        draft.access[ledger.id]?.liveReadUntil = Self.consentNow
        #expect(model.liveReadStatus(for: ledger.id, in: draft) == .until(Self.consentNow))
        let past = Self.consentNow.addingTimeInterval(-1)
        draft.access[ledger.id]?.liveReadUntil = past
        #expect(model.liveReadStatus(for: ledger.id, in: draft) == .expired(past))
        draft.access[ledger.id]?.liveRead = false
        #expect(model.liveReadStatus(for: ledger.id, in: draft) == .none)
    }

    @Test func aDynamoDBConnectionCanTurnLiveReadsOnWithoutAPrivilegeCheck() throws {
        let (store, _, _) = try makeStore()
        let table = ConnectionProfile(driverID: "dynamodb", name: "Sessions")
        try store.save(table)
        let box = KeyBox()
        let model = makeModel(store, box)

        let draft = liveReadDraft(model, table, redacted: ["Email"])
        #expect(MCPProjectsSettingsModel.supportsLiveRead(table))
        #expect(MCPProjectsSettingsModel.needsPrivilegeCheck(table) == false)
        #expect(MCPProjectsSettingsModel.startsPrivilegeCheck(for: table, in: draft) == false)

        #expect(model.save(draft))
        #expect(model.errorMessage == nil)
        let verified = try #require(try store.verifiedMCPProject(id: draft.id, key: box.key))
        #expect(verified.liveReadProfileIDs == [table.id])
    }

    @Test func aProductionDynamoDBConnectionNeedsTheConsent() throws {
        let (store, _, _) = try makeStore()
        let table = ConnectionProfile(driverID: "dynamodb", name: "Sessions", envColor: "production")
        try store.save(table)
        let box = KeyBox()
        let model = makeModel(store, box)

        var draft = liveReadDraft(model, table)
        #expect(model.save(draft) == false)
        #expect(model.errorMessage == L("Live reads on \(table.name) need your confirmation that you reviewed its redacted attributes and accept reads on this production database."))
        #expect(try store.mcpProject(id: draft.id) == nil)

        draft.acknowledged = [.production(table.id)]
        #expect(model.save(draft))
        #expect(model.errorMessage == nil)
    }

    @Test func aDynamoDBConnectionOverSSHCannotTurnLiveReadsOn() throws {
        let (store, _, _) = try makeStore()
        let table = ConnectionProfile(
            driverID: "dynamodb", name: "Sessions", envColor: "production", sshEnabled: true
        )
        try store.save(table)
        let box = KeyBox()
        let model = makeModel(store, box)
        let refusal = L("Live reads are not available for \(table.name) through an SSH tunnel.")

        var draft = liveReadDraft(model, table)
        for acknowledged: Set<MCPProjectsSettingsModel.Acknowledgment> in [[], [.production(table.id)]] {
            draft.acknowledged = acknowledged
            #expect(model.save(draft) == false)
            #expect(model.errorMessage == refusal)
            #expect(try store.mcpProject(id: draft.id) == nil)
        }
    }

    @Test func aWritableRoleNeedsTheAcknowledgment() async throws {
        let (store, orders, _) = try makeStore()
        let box = KeyBox()
        let stub = PrivilegeCheckStub(.success(["table_write"]))
        let model = makeModel(store, box, privilegeChecker: stub.checker)

        await model.checkPrivileges(of: orders.id)
        #expect(model.privilegeStates[orders.id] == .writableRole(["table_write"]))

        var draft = liveReadDraft(model, orders)
        for acknowledged: Set<MCPProjectsSettingsModel.Acknowledgment> in [
            [], [.production(orders.id)], [.writableRole(UUID())],
        ] {
            draft.acknowledged = acknowledged
            #expect(model.save(draft) == false)
            #expect(model.errorMessage == Self.writableRoleNotAcknowledged("Orders"))
            #expect(try store.mcpProject(id: draft.id) == nil)
            #expect(box.writeCount == 0)
        }

        draft.acknowledged = [.writableRole(orders.id)]
        #expect(model.save(draft))
        let verified = try #require(try store.verifiedMCPProject(id: draft.id, key: box.key))
        #expect(verified.liveReadProfileIDs == [orders.id])
    }

    @Test func aReadOnlyRoleNeedsNoAcknowledgment() async throws {
        let (store, orders, _) = try makeStore()
        let box = KeyBox()
        let stub = PrivilegeCheckStub(.success([]))
        let model = makeModel(store, box, privilegeChecker: stub.checker)
        let draft = liveReadDraft(model, orders)

        #expect(model.save(draft) == false)
        #expect(model.errorMessage == Self.privilegeCheckNotFinished("Orders"))
        #expect(box.writeCount == 0)

        await model.checkPrivileges(of: orders.id)
        #expect(model.privilegeStates[orders.id] == .readOnlyRole)
        #expect(model.save(draft))
        #expect(stub.callCount == 1)
        let verified = try #require(try store.verifiedMCPProject(id: draft.id, key: box.key))
        #expect(verified.liveReadProfileIDs == [orders.id])
    }

    @Test func aFailedCheckCanBeAcknowledged() async throws {
        let (store, orders, _) = try makeStore()
        let box = KeyBox()
        let stub = PrivilegeCheckStub(.failure(InjectedCheckFailure()))
        let model = makeModel(store, box, privilegeChecker: stub.checker)

        await model.checkPrivileges(of: orders.id)
        #expect(model.privilegeStates[orders.id] == .failed("role lookup failed"))

        var draft = liveReadDraft(model, orders)
        #expect(model.save(draft) == false)
        #expect(model.errorMessage == Self.writableRoleNotAcknowledged("Orders"))
        #expect(box.writeCount == 0)

        draft.acknowledged = [.writableRole(orders.id)]
        #expect(model.save(draft))
        let verified = try #require(try store.verifiedMCPProject(id: draft.id, key: box.key))
        #expect(verified.liveReadProfileIDs == [orders.id])
    }

    @Test func aWritableRoleOnAProductionConnectionIsRefusedEvenWhenAcknowledged() async throws {
        let (store, _, _) = try makeStore()
        let ledger = ConnectionProfile(driverID: "postgres", name: "Ledger", envColor: "production")
        try store.save(ledger)
        let box = KeyBox()
        seedKey(box)
        let stub = PrivilegeCheckStub(.success(["table_write"]))
        let model = makeModel(store, box, privilegeChecker: stub.checker)

        await model.checkPrivileges(of: ledger.id)
        #expect(model.privilegeStates[ledger.id] == .writableRole(["table_write"]))

        let refusal = L("Live reads cannot be turned on for Ledger: its database user can write, and this connection is labelled production. Use a SELECT-only role or a read replica.")
        var draft = liveReadDraft(model, ledger)
        // Without any acknowledgment the save gets the refusal, not a request
        // for a consent that would then be refused.
        draft.acknowledged = []
        #expect(model.save(draft) == false)
        #expect(model.errorMessage == refusal)
        draft.acknowledged = [.production(ledger.id), .writableRole(ledger.id)]
        #expect(model.save(draft) == false)
        #expect(model.errorMessage == refusal)
        #expect(try store.mcpProject(id: draft.id) == nil)
        #expect(box.writeCount == 0)
    }

    @Test func aWritableRoleOnAProductionMySQLConnectionIsRefused() async throws {
        let (store, _, _) = try makeStore()
        let ledger = ConnectionProfile(driverID: "mysql", name: "Ledger", envColor: "production")
        try store.save(ledger)
        let box = KeyBox()
        seedKey(box)
        let stub = PrivilegeCheckStub(.success(["table_write"]))
        let model = makeModel(store, box, privilegeChecker: stub.checker)

        await model.checkPrivileges(of: ledger.id)
        #expect(model.privilegeStates[ledger.id] == .writableRole(["table_write"]))

        var draft = liveReadDraft(model, ledger)
        draft.acknowledged = [.production(ledger.id), .writableRole(ledger.id)]
        #expect(model.save(draft) == false)
        #expect(model.errorMessage == L("Live reads cannot be turned on for Ledger: its database user can write, and this connection is labelled production. Use a SELECT-only role or a read replica."))
        #expect(try store.mcpProject(id: draft.id) == nil)
        #expect(box.writeCount == 0)
    }

    /// Rows that stay on are not checked again: the refusal covers turning
    /// live reads on, so relabelling a connection production does not switch
    /// off a row that was already on.
    @Test func aProductionRowAlreadyOnWithAWritableRoleStaysOnUntilTurnedOff() throws {
        let (store, _, _) = try makeStore()
        var ledger = ConnectionProfile(driverID: "postgres", name: "Ledger")
        try store.save(ledger)
        let box = KeyBox()
        let seeded = try seedSealedProject(store, box, profiles: [
            MCPProfileAccess(profileID: ledger.id, liveRead: true),
        ])
        ledger.envColor = "production"
        try store.save(ledger)
        let model = makeModel(store, box)
        model.reload()

        let draft = try #require(model.draft(for: seeded.id))
        #expect(draft.access[ledger.id]?.liveRead == true)
        #expect(model.save(draft))
        let verified = try #require(try store.verifiedMCPProject(id: seeded.id, key: box.key))
        #expect(verified.liveReadProfileIDs == [ledger.id])
    }

    /// A check that could not run proves nothing about the role, so it keeps
    /// the acknowledgment path on a production connection too.
    @Test func aFailedCheckOnAProductionConnectionStillTakesTheAcknowledgment() async throws {
        let (store, _, _) = try makeStore()
        let ledger = ConnectionProfile(driverID: "postgres", name: "Ledger", envColor: "production")
        try store.save(ledger)
        let box = KeyBox()
        seedKey(box)
        let stub = PrivilegeCheckStub(.failure(InjectedCheckFailure()))
        let model = makeModel(store, box, privilegeChecker: stub.checker)

        await model.checkPrivileges(of: ledger.id)
        #expect(model.privilegeStates[ledger.id] == .failed("role lookup failed"))

        var draft = liveReadDraft(model, ledger)
        draft.acknowledged = [.production(ledger.id)]
        #expect(model.save(draft) == false)
        #expect(model.errorMessage == Self.writableRoleNotAcknowledged("Ledger"))

        draft.acknowledged = [.production(ledger.id), .writableRole(ledger.id)]
        #expect(model.save(draft))
        let verified = try #require(try store.verifiedMCPProject(id: draft.id, key: box.key))
        #expect(verified.liveReadProfileIDs == [ledger.id])
    }

    /// A check still running has not shown the role read-only, so a save
    /// started meanwhile is refused like one before any check.
    @Test func aRunningCheckIsShownAndBlocksTheSave() async throws {
        let (store, orders, _) = try makeStore()
        let box = KeyBox()
        let (release, releaser) = AsyncStream<Void>.makeStream()
        let model = makeModel(store, box, privilegeChecker: { _ in
            for await _ in release { break }
            return []
        })
        let draft = liveReadDraft(model, orders)

        let check = Task { await model.checkPrivileges(of: orders.id) }
        for _ in 0 ..< 100 where model.privilegeStates[orders.id] != .checking {
            await Task.yield()
        }
        #expect(model.privilegeStates[orders.id] == .checking)
        #expect(model.save(draft) == false)
        #expect(model.errorMessage == Self.privilegeCheckNotFinished("Orders"))
        #expect(box.writeCount == 0)

        releaser.yield()
        await check.value
        #expect(model.privilegeStates[orders.id] == .readOnlyRole)
        #expect(model.save(draft))
    }

    /// A result describes the account the check reached. Pointing the
    /// profile at another account afterwards leaves it unchecked for the save.
    @Test func aCheckNoLongerCountsOnceItsConnectionChanges() async throws {
        let (store, _, _) = try makeStore()
        var ledger = ConnectionProfile(driverID: "postgres", name: "Ledger", host: "db.example", username: "reader")
        try store.save(ledger)
        let box = KeyBox()
        let model = makeModel(store, box, privilegeChecker: PrivilegeCheckStub(.success([])).checker)
        await model.checkPrivileges(of: ledger.id)
        #expect(model.privilegeStates[ledger.id] == .readOnlyRole)

        ledger.username = "writer"
        try store.save(ledger)
        #expect(model.save(liveReadDraft(model, ledger)) == false)

        #expect(model.errorMessage == Self.privilegeCheckNotFinished("Ledger"))
        #expect(box.writeCount == 0)
    }

    /// Fields that only label a profile do not decide which account a
    /// check reached, so changing them keeps its result.
    @Test func aCheckStillCountsAfterItsConnectionIsRelabeled() async throws {
        let (store, _, _) = try makeStore()
        var ledger = ConnectionProfile(driverID: "postgres", name: "Ledger", host: "db.example", username: "reader")
        try store.save(ledger)
        let model = makeModel(store, KeyBox(), privilegeChecker: PrivilegeCheckStub(.success([])).checker)
        await model.checkPrivileges(of: ledger.id)

        ledger.name = "Ledger Reporting"
        ledger.groupName = "Finance"
        ledger.sortOrder = 7
        ledger.historyEnabled = false
        try store.save(ledger)

        #expect(model.save(liveReadDraft(model, ledger)))
        #expect(model.errorMessage == nil)
    }

    /// The pane's list of profiles can predate an edit made in the main
    /// window, so a check reads the profile as stored when it starts.
    @Test func aCheckRunsOnTheConnectionAsStoredNow() async throws {
        let (store, _, _) = try makeStore()
        var ledger = ConnectionProfile(driverID: "postgres", name: "Ledger", host: "db.example", username: "reader")
        try store.save(ledger)
        let stub = PrivilegeCheckStub(.success([]))
        let model = makeModel(store, KeyBox(), privilegeChecker: stub.checker)
        ledger.username = "writer"
        try store.save(ledger)

        await model.checkPrivileges(of: ledger.id)

        #expect(stub.checkedProfiles.map(\.username) == ["writer"])
        #expect(model.save(liveReadDraft(model, ledger)))
    }

    /// Only the latest check of a profile sets its state, so an older check
    /// that finishes last cannot replace the newer result.
    @Test func anOlderCheckFinishingLastDoesNotReplaceTheNewerResult() async throws {
        let (store, orders, _) = try makeStore()
        let older = AsyncStream<[String]>.makeStream()
        let newer = AsyncStream<[String]>.makeStream()
        let answers = [older.stream, newer.stream]
        let calls = CallCounter()
        let model = makeModel(store, KeyBox(), privilegeChecker: { _ in
            for await findings in answers[calls.next()] {
                return findings
            }
            throw CancellationError()
        })

        let first = Task { await model.checkPrivileges(of: orders.id) }
        try await waitUntil { calls.count == 1 }
        let second = Task { await model.checkPrivileges(of: orders.id) }
        try await waitUntil { calls.count == 2 }
        newer.continuation.yield([])
        await second.value
        #expect(model.privilegeStates[orders.id] == .readOnlyRole)
        older.continuation.yield(["table_write"])
        await first.value

        #expect(model.privilegeStates[orders.id] == .readOnlyRole)
        #expect(model.save(liveReadDraft(model, orders)))
    }

    /// A check that does not finish is reported as failed once its limit has
    /// passed, without waiting for it; its connection is closed when the
    /// check finally unwinds, and its late result sets nothing.
    @Test func aCheckThatDoesNotFinishFailsAtTheLimitAndClosesItsConnectionLater() async throws {
        let (store, orders, _) = try makeStore()
        let hold = Hold()
        let closes = CallCounter()
        let model = makeModel(store, KeyBox(), privilegeCheckLimit: .milliseconds(50), privilegeChecker: { _ in
            try await MCPProjectsSettingsModel.withOwnConnection(
                open: { "connection" },
                close: { _ in _ = closes.next() },
                { _ in
                    await hold.wait()
                    return []
                }
            )
        })
        // Releases the check if the limit is not applied, so that regression
        // fails the expectations below instead of hanging the suite. Long
        // enough not to fire before the first expectations even on a stalled
        // runner: with a 2-second release, a CI run that spent 18 seconds on
        // this test found the connection already closed.
        let safety = Task {
            try await Task.sleep(for: .seconds(240))
            hold.release()
        }
        defer { safety.cancel() }
        let timedOut = MCPProjectsSettingsModel.PrivilegeState.failed(L("The check did not finish in time."))

        await model.checkPrivileges(of: orders.id)

        #expect(model.privilegeStates[orders.id] == timedOut)
        #expect(closes.count == 0)
        hold.release()
        try await waitUntil { closes.count == 1 }
        #expect(closes.count == 1)
        #expect(model.privilegeStates[orders.id] == timedOut)
    }

    /// The connection a check opens is closed whether the check returns or
    /// throws, and a check cancelled while its connection opened does not
    /// run on it once it is open.
    @Test func theCheckConnectionIsClosedOnEveryPath() async throws {
        let closes = CallCounter()
        let findings = try await MCPProjectsSettingsModel.withOwnConnection(
            open: { "connection" }, close: { _ in _ = closes.next() }, { _ in ["table_write"] }
        )
        #expect(findings == ["table_write"])
        #expect(closes.count == 1)

        await #expect(throws: InjectedCheckFailure.self) {
            try await MCPProjectsSettingsModel.withOwnConnection(
                open: { "connection" }, close: { _ in _ = closes.next() }, { _ in throw InjectedCheckFailure() }
            )
        }
        #expect(closes.count == 2)

        let opening = Hold()
        let checks = CallCounter()
        let cancelled = Task {
            try await MCPProjectsSettingsModel.withOwnConnection(
                open: {
                    await opening.wait()
                    return "connection"
                },
                close: { _ in _ = closes.next() },
                { _ in
                    _ = checks.next()
                    return []
                }
            )
        }
        cancelled.cancel()
        opening.release()
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        #expect(checks.count == 0)
        #expect(closes.count == 3)
    }

    /// A result describes the profile as it was when checked, and the
    /// profile can change in the main window before the next editor opens.
    @Test func reloadForgetsPrivilegeChecks() async throws {
        let (store, orders, _) = try makeStore()
        let model = makeModel(store, KeyBox(), privilegeChecker: PrivilegeCheckStub(.success([])).checker)
        await model.checkPrivileges(of: orders.id)
        #expect(model.privilegeStates[orders.id] == .readOnlyRole)

        model.reload()

        #expect(model.privilegeStates.isEmpty)
    }

    /// The rules apply when a save turns live reads on. A profile whose
    /// verified row already has them on keeps them without a new check or
    /// consent, and its redactions can still change.
    @Test func liveReadsStayingOnAreNotRechecked() throws {
        let (store, orders, _) = try makeStore()
        let ledger = ConnectionProfile(driverID: "postgres", name: "Ledger", envColor: "production")
        try store.save(ledger)
        let box = KeyBox()
        let sealedKey = SymmetricKey(size: .bits256)
        box.data = sealedKey.withUnsafeBytes { Data($0) }
        let seeded = MCPProject(name: "Billing", isEnabled: true, workspaceRoots: ["/work/billing"], profiles: [
            MCPProfileAccess(profileID: orders.id, liveRead: true),
            MCPProfileAccess(profileID: ledger.id, liveRead: true, redactedColumns: ["email"]),
        ])
        try store.saveMCPProject(seeded, sealingKey: sealedKey, previousKey: nil)
        let stub = PrivilegeCheckStub(.success(["table_write"]))
        let model = makeModel(store, box, privilegeChecker: stub.checker, now: { Self.consentNow })

        var draft = try #require(model.draft(for: seeded.id))
        #expect(draft.access[orders.id] == .init(liveRead: true, redactedColumns: []))
        #expect(draft.access[ledger.id] == .init(liveRead: true, redactedColumns: ["email"]))
        draft.name = "Billing API"
        draft.access[ledger.id]?.redactedColumns = ["email", "SSN"]
        #expect(model.save(draft))

        #expect(model.errorMessage == nil)
        #expect(stub.callCount == 0)
        let verified = try #require(try store.verifiedMCPProject(id: seeded.id, key: box.key))
        #expect(verified.liveReadProfileIDs == [orders.id, ledger.id])
        let saved = Dictionary(uniqueKeysWithValues: verified.project.profiles.map { ($0.profileID, $0) })
        // A production row stored without an expiry receives the default one when
        // its project is saved; turning nothing on, it needs no new privilege check.
        #expect(saved[ledger.id] == MCPProfileAccess(
            profileID: ledger.id, liveRead: true, redactedColumns: ["email", "ssn"],
            liveReadUntil: Self.consentNow.addingTimeInterval(86_400)
        ))
    }

    /// Only a row that verifies counts as already on. A row another process
    /// flipped on in the store file opens off in the editor, and turning it
    /// on goes through the rules like any other.
    @Test func aLiveReadFlippedOnInTheStoreFileIsTurnedOnThroughTheRules() throws {
        let (store, orders, _) = try makeStore()
        let box = KeyBox()
        let sealedKey = SymmetricKey(size: .bits256)
        box.data = sealedKey.withUnsafeBytes { Data($0) }
        let seeded = MCPProject(name: "Billing", isEnabled: true, workspaceRoots: ["/work/billing"], profiles: [
            MCPProfileAccess(profileID: orders.id, liveRead: false),
        ])
        try store.saveMCPProject(seeded, sealingKey: sealedKey, previousKey: nil)
        try store.executeForTesting(
            "UPDATE mcp_project_profile SET liveRead = 1 WHERE profileID = ?",
            arguments: [orders.id]
        )
        let model = makeModel(store, box)

        var draft = try #require(model.draft(for: seeded.id))
        #expect(draft.access[orders.id]?.liveRead == false)
        draft.access[orders.id]?.liveRead = true
        #expect(model.save(draft) == false)

        #expect(model.errorMessage == Self.privilegeCheckNotFinished("Orders"))
        #expect(box.writeCount == 0)
        #expect(box.key == sealedKey)

        // The draft's record of what was on is for the editor only.
        draft.verifiedLiveReads = [orders.id]
        #expect(model.save(draft) == false)
        #expect(model.errorMessage == Self.privilegeCheckNotFinished("Orders"))
        #expect(box.writeCount == 0)
    }

    /// The editor asks for the production consent and a privilege check only
    /// for live reads a save would turn on, so the draft records which were
    /// already on, and verified, when the editor opened.
    @Test func theDraftMarksTheLiveReadsAlreadyOn() throws {
        let (store, orders, _) = try makeStore()
        let reporting = ConnectionProfile(driverID: "mysql", name: "Reporting")
        let local = ConnectionProfile(driverID: "sqlite", name: "Local", filePath: "/data/local.sqlite")
        try store.save(reporting)
        try store.save(local)
        let box = KeyBox()
        let sealedKey = SymmetricKey(size: .bits256)
        box.data = sealedKey.withUnsafeBytes { Data($0) }
        let seeded = MCPProject(name: "Billing", isEnabled: true, workspaceRoots: ["/work/billing"], profiles: [
            MCPProfileAccess(profileID: orders.id, liveRead: true),
            MCPProfileAccess(profileID: reporting.id),
            MCPProfileAccess(profileID: local.id),
        ])
        try store.saveMCPProject(seeded, sealingKey: sealedKey, previousKey: nil)
        try store.executeForTesting(
            "UPDATE mcp_project_profile SET liveRead = 1 WHERE profileID = ?",
            arguments: [reporting.id]
        )
        let model = makeModel(store, box)

        var draft = try #require(model.draft(for: seeded.id))

        #expect(draft.verifiedLiveReads == [orders.id])
        #expect(!MCPProjectsSettingsModel.turnsLiveReadsOn(orders.id, in: draft))
        draft.access[orders.id]?.liveRead = false
        draft.access[orders.id]?.liveRead = true
        #expect(!MCPProjectsSettingsModel.turnsLiveReadsOn(orders.id, in: draft))
        #expect(!MCPProjectsSettingsModel.startsPrivilegeCheck(for: orders, in: draft))
        draft.access[reporting.id]?.liveRead = true
        #expect(MCPProjectsSettingsModel.turnsLiveReadsOn(reporting.id, in: draft))
        #expect(MCPProjectsSettingsModel.startsPrivilegeCheck(for: reporting, in: draft))
        draft.access[local.id]?.liveRead = true
        #expect(MCPProjectsSettingsModel.turnsLiveReadsOn(local.id, in: draft))
        #expect(!MCPProjectsSettingsModel.startsPrivilegeCheck(for: local, in: draft))
        #expect(model.draftForNewProject().verifiedLiveReads.isEmpty)
    }

    @Test func aDriverWithoutLiveReadsCannotTurnThemOn() throws {
        let (store, _, _) = try makeStore()
        let cache = ConnectionProfile(driverID: "redis", name: "Cache")
        try store.save(cache)
        let box = KeyBox()
        let model = makeModel(store, box)

        var draft = liveReadDraft(model, cache)
        draft.acknowledged = [.production(cache.id), .writableRole(cache.id)]
        #expect(model.save(draft) == false)

        #expect(model.errorMessage == L("Live reads are not available for \("Cache")."))
        #expect(try store.mcpProject(id: draft.id) == nil)
        #expect(box.writeCount == 0)
        for driverID in ["postgres", "mysql", "sqlite", "dynamodb"] {
            #expect(MCPProjectsSettingsModel.supportsLiveRead(ConnectionProfile(driverID: driverID, name: "x")))
        }
        for driverID in ["redis", "sqlserver", "mongodb", "qdrant", "elasticsearch", "unknown"] {
            #expect(!MCPProjectsSettingsModel.supportsLiveRead(ConnectionProfile(driverID: driverID, name: "x")))
        }
    }

    /// The editor keeps the live-read settings of a connection taken out of
    /// the project, so they come back if it is added again; until then they
    /// are neither checked nor saved.
    @Test func liveReadsOfAConnectionOutsideTheProjectAreIgnored() throws {
        let (store, orders, events) = try makeStore()
        let box = KeyBox()
        let model = makeModel(store, box)

        var draft = model.draftForNewProject()
        draft.name = "Billing"
        draft.profileIDs = [orders.id]
        draft.access[events.id] = .init(liveRead: true, redactedColumns: ["email"])
        #expect(model.save(draft))

        let saved = try #require(try store.verifiedMCPProject(id: draft.id, key: box.key))
        #expect(saved.project.profiles == [MCPProfileAccess(profileID: orders.id)])
    }

    @Test func redactedColumnsAreReadFromACommaSeparatedList() {
        #expect(MCPProjectsSettingsModel.redactedColumns(from: " Email, ssn ,,card_number , ") == ["Email", "ssn", "card_number"])
        #expect(MCPProjectsSettingsModel.redactedColumns(from: "  ").isEmpty)
    }

    /// The editor's picker offers only connections the project does not have
    /// yet, narrowed by what the user typed against the name, host, database,
    /// group and driver, without regard to case.
    @Test func assignableProfilesExcludeTheProjectsConnectionsAndMatchNameHostDatabaseAndDriver() {
        let orders = ConnectionProfile(driverID: "postgres", name: "Orders", host: "db-a.internal", database: "orders")
        let billing = ConnectionProfile(driverID: "mysql", name: "Billing", groupName: "Finance", host: "db-b.internal", database: "billing")
        let cache = ConnectionProfile(driverID: "redis", name: "Session cache", host: "cache.internal")
        let profiles = [orders, billing, cache]
        var draft = MCPProjectsSettingsModel.Draft(id: UUID(), name: "api", isEnabled: true, workspaceRoots: [], profileIDs: [orders.id])

        #expect(MCPProjectsSettingsModel.assignableProfiles(profiles, in: draft, matching: "").map(\.id) == [billing.id, cache.id])
        #expect(MCPProjectsSettingsModel.assignableProfiles(profiles, in: draft, matching: "   ").map(\.id) == [billing.id, cache.id])
        #expect(MCPProjectsSettingsModel.assignableProfiles(profiles, in: draft, matching: "BILL").map(\.id) == [billing.id])
        #expect(MCPProjectsSettingsModel.assignableProfiles(profiles, in: draft, matching: "db-b").map(\.id) == [billing.id])
        #expect(MCPProjectsSettingsModel.assignableProfiles(profiles, in: draft, matching: "finance").map(\.id) == [billing.id])
        #expect(MCPProjectsSettingsModel.assignableProfiles(profiles, in: draft, matching: "redis").map(\.id) == [cache.id])
        #expect(MCPProjectsSettingsModel.assignableProfiles(profiles, in: draft, matching: "orders").isEmpty)
        #expect(MCPProjectsSettingsModel.assignableProfiles(profiles, in: draft, matching: "nothing here").isEmpty)

        draft.profileIDs = []
        #expect(MCPProjectsSettingsModel.assignableProfiles(profiles, in: draft, matching: "orders").map(\.id) == [orders.id])
    }

    /// The editor lists the project's connections in the order they were
    /// added; a connection deleted since the project was saved is skipped.
    @Test func assignedProfilesFollowTheDraftOrderAndSkipDeletedConnections() {
        let orders = ConnectionProfile(driverID: "postgres", name: "Orders", host: "db-a.internal", database: "orders")
        let cache = ConnectionProfile(driverID: "redis", name: "Session cache", host: "cache.internal")
        let draft = MCPProjectsSettingsModel.Draft(
            id: UUID(), name: "api", isEnabled: true, workspaceRoots: [], profileIDs: [cache.id, UUID(), orders.id])

        #expect(MCPProjectsSettingsModel.assignedProfiles([orders, cache], in: draft).map(\.id) == [cache.id, orders.id])
        #expect(MCPProjectsSettingsModel.assignedProfiles([], in: draft).isEmpty)
    }

    /// A saved project called `name`, as the editor opens it.
    private func savedDraft(named name: String, in model: MCPProjectsSettingsModel) throws -> MCPProjectsSettingsModel.Draft {
        var draft = model.draftForNewProject()
        draft.name = name
        #expect(model.save(draft))
        return try #require(model.draft(for: draft.id))
    }
}
