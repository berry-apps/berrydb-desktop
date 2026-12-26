import AppKit
import BerryCore
import BerryCredentials
import BerryDataSourceKit
import BerryDriverKit
import BerryDriverSQLite
import BerryKeyValueKit
import BerryStore
import SwiftUI
import Testing

@testable import BerryUI

/// Registered under an id that no driver of its family has.
private struct LabelTestStore: DataSourceDriver {
    static let id = DriverID.libsql
    static let displayName = "Store"
    static let kind = DataSourceKind.document
    static let capabilities = DataSourceCapabilities()
    func connect(_ config: ConnectionConfig) async throws -> any DataSourceConnection { GateTestDataSourceConnection() }
}

private struct LabelTestCache: KeyValueDriver {
    static let id = DriverID.libsql
    static let displayName = "Cache"
    static let capabilities = KeyValueCapabilities()
    func connect(_ config: ConnectionConfig) async throws -> any KeyValueConnection { GateTestKeyValueConnection() }
}

@MainActor
@Suite("Connection environment")
struct ConnectionEnvironmentTests {
    nonisolated static let customer = EnvironmentLabel.custom(name: "Customer Test", color: .purple)
    nonisolated static let labels: [EnvironmentLabel] =
        [.development, .staging, .production] + EnvironmentLabel.Color.allCases.map { .custom(name: "Customer Test", color: $0) }

    private func profile(_ label: EnvironmentLabel?, group: String? = nil) -> ConnectionProfile {
        var profile = ConnectionProfile(driverID: "postgres", name: "Shop", groupName: group)
        profile.environment = label
        return profile
    }

    @Test(arguments: labels)
    func theNameIsReadableOnItsColour(label: EnvironmentLabel) {
        func linear(_ value: Double) -> Double { value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4) }
        let red = 0.2126 * linear(label.fill.red), green = 0.7152 * linear(label.fill.green), blue = 0.0722 * linear(label.fill.blue)
        #expect(1.05 / (red + green + blue + 0.05) >= 4.5)
    }

    @Test func aLongNameIsCutOnTheBadgeOnly() {
        let label = EnvironmentLabel.custom(name: "Customer acceptance test", color: .teal)
        #expect(EnvironmentBadge(label: label).text == "Customer acce…")
        #expect(EnvironmentBadge(label: label, isWhole: true).text == "Customer acceptance test")
        #expect(label.shortTitle == "Customer acce…")
        #expect(label.title == "Customer acceptance test")
        #expect(Self.customer.shortTitle == "Customer Test")
    }

    // MARK: Editor

    @Test(arguments: [nil] + labels.map(Optional.some))
    func theEditorKeepsALabel(label: EnvironmentLabel?) {
        #expect(EnvironmentDraft(label).label == label)
        #expect(EnvironmentDraft(label).isComplete)
    }

    @Test func aCustomLabelNeedsANameOfLimitedLength() {
        var draft = EnvironmentDraft(nil)
        draft.kind = .custom
        #expect(!draft.isComplete)
        draft.customName = String(repeating: "a", count: 60)
        #expect(draft.isComplete)
        #expect(draft.customName.count == EnvironmentLabel.longestCustomName)
    }

    @Test(arguments: [nil, .staging, customer] as [EnvironmentLabel?])
    func takingProductionAwaySaysWhatBecomesLessStrict(label: EnvironmentLabel?) throws {
        let question = try #require(ProtectionQuestion(saved: profile(.production, group: "Production"), changed: profile(label, group: "Production")))
        guard case .loosens(let losses) = question else {
            Issue.record("\(question)")
            return
        }
        #expect(losses.count == 5)
        #expect(losses.allSatisfy(question.message.contains))
    }

    @Test func otherChangesOfTheLabelAskNothing() {
        #expect(ProtectionQuestion(saved: profile(.staging), changed: profile(nil)) == nil)
        #expect(ProtectionQuestion(saved: profile(nil), changed: profile(.production, group: "Production")) == nil)
        #expect(ProtectionQuestion(saved: profile(.production), changed: profile(.production)) == nil)
    }

    @Test func theLabelIsOfferedOnceForAGroupOfThatName() {
        #expect(ProtectionQuestion(saved: nil, changed: profile(nil, group: "production")) == .offersProduction)
        #expect(ProtectionQuestion(saved: profile(nil), changed: profile(nil, group: "Production")) == .offersProduction)
        #expect(ProtectionQuestion(saved: profile(nil, group: "Production"), changed: profile(nil, group: "Production")) == nil)
        #expect(ProtectionQuestion(saved: nil, changed: profile(.staging, group: "Production")) == nil)
        #expect(ProtectionQuestion(saved: nil, changed: profile(nil, group: "Products")) == nil)
    }

    // MARK: Open connections

    @Test func aCopyOfAConnectionHasItsLabel() throws {
        let file = TemporaryStoreFile()
        defer { file.remove() }
        let workspace = try WorkspaceViewModel(storePath: file.path)
        workspace.save(profile: profile(Self.customer), secrets: ConnectionSecrets())
        workspace.duplicate(profile: try #require(workspace.profiles.first))
        #expect(workspace.profiles.map(\.environment) == [Self.customer, Self.customer])
    }

    @Test func aStricterLabelCountsAtOnceInEveryWindowAndALooserOneDoesNot() async throws {
        DriverRegistry.register(SQLiteDriver.self)
        let file = TemporaryStoreFile(), database = TemporaryStoreFile()
        defer { file.remove(); database.remove() }
        FileManager.default.createFile(atPath: database.path, contents: nil)
        let editing = try WorkspaceViewModel(storePath: file.path)
        var saved = ConnectionProfile(driverID: "sqlite", name: "Shop", filePath: database.path)
        saved.environment = .staging
        editing.save(profile: saved, secrets: ConnectionSecrets())
        let connected = try WorkspaceViewModel(storePath: file.path)
        await connected.connect(profile: saved)
        let session = try #require(connected.session)
        #expect(connected.openProtection?.label == .staging)

        saved.environment = .production
        editing.save(profile: saved, secrets: ConnectionSecrets())
        #expect(session.isProduction)
        #expect(connected.isProductionSession)

        saved.environment = nil
        editing.save(profile: saved, secrets: ConnectionSecrets())
        #expect(session.isProduction)
        #expect(connected.openProtection?.label == .production)
        await connected.connect(profile: saved)
        #expect(connected.openProtection == ConnectionProtection())
        connected.disconnect()
        #expect(connected.openProtection == nil)
    }

    /// Another window saves the connection as Production while this one still
    /// waits for the Keychain.
    @Test(arguments: ["sql", "documents", "keys"])
    func aStricterLabelSavedWhileAWindowConnectsCounts(family: String) async throws {
        DriverRegistry.register(SQLiteDriver.self)
        DataSourceRegistry.register(LabelTestStore.self)
        KeyValueRegistry.register(LabelTestCache.self)
        let file = TemporaryStoreFile(), database = TemporaryStoreFile()
        defer { file.remove(); database.remove() }
        FileManager.default.createFile(atPath: database.path, contents: nil)
        let editing = try WorkspaceViewModel(storePath: file.path)
        var saved = ConnectionProfile(driverID: family == "sql" ? "sqlite" : "libsql", name: "Shop", filePath: database.path)
        editing.save(profile: saved, secrets: ConnectionSecrets())
        let connecting = try WorkspaceViewModel(storePath: file.path)
        let opened = saved
        saved.environment = .production
        let stricter = saved
        connecting.secretReader = { _, _ in
            DispatchQueue.main.sync {
                MainActor.assumeIsolated { editing.save(profile: stricter, secrets: ConnectionSecrets()) }
            }
            return nil
        }
        switch family {
        case "documents": await connecting.connectDataSource(profile: opened)
        case "keys": await connecting.connectKeyValue(profile: opened)
        default: await connecting.connect(profile: opened)
        }
        let protections = [
            connecting.session?.protection, connecting.dataSourceSession?.protection, connecting.keyValueSession?.protection,
        ].compactMap { $0 }
        #expect(protections.map(\.label) == [.production])
        // Connecting also stores the bookmark of the file.
        #expect(try BerryStore(path: file.path).allProfiles().map(\.environment) == [.production])
        #expect(connecting.profiles.allSatisfy { $0.fileBookmark != nil })
        connecting.disconnect()
    }

    // MARK: Texts

    @Test func bothLanguagesHaveTheSameTexts() throws {
        func keys(_ language: String) throws -> Set<String> {
            let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("Sources/Resources/\(language).lproj/Localizable.strings")
            return Set(try #require(NSDictionary(contentsOf: file) as? [String: String]).keys)
        }
        let english = try keys("en"), vietnamese = try keys("vi")
        #expect(english.symmetricDifference(vietnamese).isEmpty)
        let losses = ProtectionQuestion.losses(from: ConnectionProtection(isProduction: true), to: ConnectionProtection())
        for key in losses + ["Development", "Staging", "Production", "Custom…", "Shown as"] { #expect(english.contains(key), "\(key)") }
    }
}

/// For a person to look at.
@MainActor
@Suite("Connection environment pictures", .enabled(if: ViewSnapshot.folder != nil), .serialized)
struct ConnectionEnvironmentPictures {
    private func sheet(_ label: EnvironmentLabel?) -> some View {
        var profile = ConnectionProfile(driverID: "postgres", name: "Shop", host: "db.example")
        profile.environment = label
        return ConnectionSheet(
            profile: profile, availableDrivers: [.postgres], onTest: { _, _ in ConnectionTestReport(steps: [], errorMessage: nil) },
            onSave: { _, _ in true }, tab: .advanced
        )
    }

    @Test func theEditor() async throws {
        let size = CGSize(width: 540, height: 660)
        try await ViewSnapshot.write("editor-none", size: size, sheet(nil))
        try await ViewSnapshot.write("editor-production", size: size, sheet(.production))
        try await ViewSnapshot.write("editor-custom", size: size, sheet(.custom(name: "Customer acceptance test", color: .teal)))
    }

    @Test func theBadges() async throws {
        let labels = ConnectionEnvironmentTests.labels
        try await ViewSnapshot.write("badges", size: CGSize(width: 220, height: 260), VStack(alignment: .leading) {
            ForEach(labels, id: \.self) { label in
                HStack {
                    Text(verbatim: "orders-replica-eu-west-1").lineLimit(1)
                    Spacer(minLength: 4)
                    EnvironmentBadge(label: label)
                }
            }
        }.padding(8))
        for label in [EnvironmentLabel.staging, .production] {
            try await ViewSnapshot.write("strip-\(label.title)", size: CGSize(width: 360, height: 40), ConnectionStrip(name: "Shop · orders")
                .environment(\.connectionEnvironment, label))
        }
    }
}
