import Testing

@testable import BerryDriverSQLServer

/// The post-login version decision, fed the text the probe returns. Touches
/// no server, so it runs without `BERRYDB_TEST_SQLSERVER`;
/// `SQLServerFamilySmokeTests.versionProbeIsReadAndAccepted` runs the probe
/// itself. The on-premises version strings are real builds from Microsoft's
/// build list
/// (https://support.microsoft.com/servicing/sql/kb321185-download-and-install-latest-updates),
/// and the Synapse one comes from the dedicated SQL pool release notes that
/// `SQLServerVersionGate` links. The other cloud-edition versions are
/// placeholders: only the edition decides for those.
@Suite("SQL Server version gate (no live server needed)")
struct SQLServerVersionGateTests {
    private func decide(_ version: String?, edition: String?) -> SQLServerVersionGate.Decision {
        SQLServerVersionGate.decide(productVersion: version, engineEdition: edition)
    }

    private func refusal(_ version: String, edition: String = "3") -> String? {
        guard case .unsupported(let message) = decide(version, edition: edition) else { return nil }
        return message
    }

    @Test func refusesSQLServer2008R2AndNamesBothVersions() throws {
        let message = try #require(refusal("10.50.6000.34"))
        #expect(message.contains("SQL Server 2008 R2 (version 10.50.6000.34)"))
        #expect(message.contains("SQL Server 2012 (version 11.0) or later"))
    }

    @Test func refusesSQLServer2008WithEitherMinorSpelling() throws {
        #expect(try #require(refusal("10.0.6814.4", edition: "2")).contains("SQL Server 2008 (version 10.0.6814.4)"))
        #expect(try #require(refusal("10.00.1600.22", edition: "4")).contains("SQL Server 2008 (version 10.00.1600.22)"))
    }

    @Test func refusesOlderReleases() throws {
        #expect(try #require(refusal("9.00.5324")).contains("SQL Server 2005"))
        #expect(try #require(refusal("8.00.2283", edition: "1")).contains("SQL Server 2000"))
    }

    @Test func acceptsSQLServer2012AndLater() {
        for version in ["11.0.2100.60", "11.0.7512.11", "15.0.4430.1", "16.0.4335.5", "17.0.1000.7"] {
            #expect(decide(version, edition: "3") == .supported, "\(version)")
        }
    }

    /// The SERVERPROPERTY reference gives major version 12 for Azure SQL
    /// Database and says it is newer than SQL Server 2022.
    @Test func doesNotCheckAzureSQLDatabase() {
        #expect(decide("12.0.0.0", edition: "5") == .supported)
    }

    /// A dedicated SQL pool in Azure Synapse Analytics reports 10.0.x, the
    /// same major version as SQL Server 2008, so the edition decides. Being
    /// let through says nothing about whether the driver works there.
    @Test func doesNotCheckCloudEditionsWhateverVersionTheyReport() {
        #expect(decide("10.0.10106.0", edition: "6") == .supported)
        for edition in ["5", "8", "9", "11", "12", "13"] {
            #expect(decide("10.0.0.0", edition: edition) == .supported, "edition \(edition)")
        }
    }

    @Test func doesNotRefuseWhenTheValuesCannotBeRead() {
        let unreadable: [(String?, String?)] = [
            (nil, "3"), ("", "3"), ("abc", "3"), ("v10.50", "3"), (".10", "3"),
            ("10.50.6000.34", nil), ("10.50.6000.34", ""), ("10.50.6000.34", "Enterprise"),
        ]
        for (version, edition) in unreadable {
            guard case .undetermined = decide(version, edition: edition) else {
                Issue.record("\(String(describing: version)), \(String(describing: edition)) was decided")
                continue
            }
        }
    }

    @Test func ignoresSurroundingWhitespace() {
        #expect(refusal(" 10.50.6000.34 \n", edition: " 3 ") != nil)
        #expect(decide("11.0.2100.60 ", edition: "3\n") == .supported)
    }

    /// Azure and Fabric have version 12 and the features of the newest
    /// server, so 12 without an edition says nothing.
    @Test(arguments: [
        ("16.0.4135.4", "3", 16), (" 12.0.2000.8 ", "2", 12), ("12.0.2000.8", "5", .max), ("12.0.2000.8", "8", .max),
        ("12.0.2000.8", "12", .max), ("x.1", "3", nil), ("12.0.2000.8", nil, nil), (nil, nil, nil),
    ] as [(String?, String?, Int64?)])
    func theVersionSaysWhatTheServerCanDo(version: String?, edition: String?, expected: Int64?) {
        #expect(SQLServerVersionGate.featureVersion(productVersion: version, engineEdition: edition) == expected)
    }

    @Test(arguments: [
        ("16.0.4135.4", "3", "16.0.4135.4"), (" 15.0.4430.1 ", " 2 ", "15.0.4430.1"), ("16.0.4135.4", "1", "16.0.4135.4"),
        ("16.0.4135.4", "4", "16.0.4135.4"), ("12.0.2000.8", "5", nil), ("12.0.2000.8", "8", nil), ("15.0.2000.1", "9", nil),
        ("12.0.2000.8", "12", nil), ("x.1", "3", nil), ("16.0.4135.4", nil, nil), (nil, "3", nil),
    ] as [(String?, String?, String?)])
    func onlyTheVersionOfAnOwnServerNamesARelease(version: String?, edition: String?, expected: String?) {
        #expect(SQLServerVersionGate.onPremisesVersion(productVersion: version, engineEdition: edition) == expected)
    }
}
