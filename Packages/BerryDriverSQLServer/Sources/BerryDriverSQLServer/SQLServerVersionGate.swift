import Foundation

/// Decides after login whether the server is recent enough for this driver.
///
/// SQL Server 2012 (major version 11) is the oldest release the driver
/// works with: `SQLServerDialect.limitClause` pages with `OFFSET ... FETCH`,
/// which the ORDER BY reference lists as "SQL Server 2012 (11.x) and later
/// versions"
/// (https://learn.microsoft.com/en-us/sql/t-sql/queries/select-order-by-clause-transact-sql).
/// SQL Server 2008 and 2008 R2 left extended support in July 2019
/// (https://learn.microsoft.com/en-us/lifecycle/products/microsoft-sql-server-2008-r2).
///
/// Only the on-premises engine is checked. Cloud editions are let through
/// unchecked, which is no statement that they work: their version numbers
/// say nothing about the T-SQL they accept. The SERVERPROPERTY reference
/// states that "version 12 of Azure SQL Database is newer than version 16 of
/// SQL Server"
/// (https://learn.microsoft.com/en-us/sql/t-sql/functions/serverproperty-transact-sql),
/// and a dedicated SQL pool in Azure Synapse Analytics (EngineEdition 6)
/// reports 10.0.x
/// (https://learn.microsoft.com/en-us/azure/synapse-analytics/sql-data-warehouse/release-notes-10-0-10106-0),
/// which a version-only check would take for SQL Server 2008. The grid's
/// paging does not work on that pool either: the ORDER BY reference above
/// gives Azure Synapse Analytics a syntax without `OFFSET ... FETCH` and
/// leaves it out of the clause's "Applies to" list. It still connects, as it
/// did before this check existed.
enum SQLServerVersionGate {
    static let minimumMajorVersion = 11

    /// `SERVERPROPERTY` returns `sql_variant`, which the row decoder has no
    /// case for, so both values are cast to text. `ProductVersion` and
    /// `EngineEdition` are both listed in the SQL Server 2008 R2 reference
    /// (https://learn.microsoft.com/en-us/previous-versions/sql/sql-server-2008-r2/ms174396(v=sql.105)),
    /// so the probe itself runs on the servers it refuses.
    static let probeSQL =
        "SELECT CAST(SERVERPROPERTY('ProductVersion') AS varchar(128)), "
        + "CAST(SERVERPROPERTY('EngineEdition') AS varchar(16))"

    /// EngineEdition values of the on-premises engine: 1 Personal or
    /// Desktop, 2 Standard, 3 Enterprise, 4 Express. Every other value names
    /// a cloud service (5 SQL Database, 6 Azure Synapse Analytics, 8 Azure
    /// SQL Managed Instance, 9 Azure SQL Edge, 11 Synapse serverless SQL pool
    /// or Microsoft Fabric, 12 SQL database in Microsoft Fabric), per the
    /// SERVERPROPERTY reference.
    static let onPremisesEngineEditions: ClosedRange<Int> = 1...4

    enum Decision: Equatable {
        case supported
        /// The connection is refused with this message.
        case unsupported(String)
        /// The probe gave values that could not be read. The connection
        /// goes ahead and the reason is logged: refusing a server on a value
        /// this code does not understand would lock out servers that work.
        case undetermined(String)
    }

    static func decide(productVersion: String?, engineEdition: String?) -> Decision {
        let editionText = engineEdition?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard let edition = Int(editionText) else {
            return .undetermined("EngineEdition is \(describe(engineEdition))")
        }
        guard onPremisesEngineEditions.contains(edition) else { return .supported }

        let versionText = productVersion?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let parts = versionText.split(separator: ".", omittingEmptySubsequences: false)
        guard let major = majorVersion(of: productVersion) else {
            return .undetermined("ProductVersion is \(describe(productVersion))")
        }
        guard major < minimumMajorVersion else { return .supported }

        let minor = parts.count > 1 && isDigits(parts[1]) ? Int(parts[1]) : nil
        let found = releaseName(major: major, minor: minor).map { "\($0) (version \(versionText))" }
            ?? "version \(versionText)"
        return .unsupported(
            "The server runs SQL Server \(found). BerryDB requires SQL Server 2012 (version 11.0) or later. "
                + "Upgrade the server, or connect to one that runs SQL Server 2012 or later.")
    }

    /// The major version, or `Int64.max` on Azure and in Fabric, which report
    /// 12 and have the features of the newest server
    /// (https://learn.microsoft.com/en-us/sql/t-sql/functions/serverproperty-transact-sql).
    /// Nil when either value cannot be read.
    static func featureVersion(productVersion: String?, engineEdition: String?) -> Int64? {
        guard let edition = Int(engineEdition?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") else { return nil }
        return [5, 8, 12].contains(edition) ? .max : majorVersion(of: productVersion).map { Int64($0) }
    }

    /// The version where it tells which privileges the server has: on the
    /// on-premises engine alone. Azure SQL Database, SQL Managed Instance and
    /// Fabric all report 12 and have the features of the newest server
    /// (https://learn.microsoft.com/en-us/sql/t-sql/functions/serverproperty-transact-sql).
    static func onPremisesVersion(productVersion: String?, engineEdition: String?) -> String? {
        guard let edition = Int(engineEdition?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""),
              onPremisesEngineEditions.contains(edition), majorVersion(of: productVersion) != nil else { return nil }
        return productVersion?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The number before the first dot. Nil when it cannot be read.
    private static func majorVersion(of productVersion: String?) -> Int? {
        let text = productVersion?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "", major = text.prefix { $0 != "." }
        return isDigits(major) ? Int(major) : nil
    }

    /// Release names of the versions this gate refuses, from Microsoft's
    /// build number list
    /// (https://support.microsoft.com/servicing/sql/kb321185-download-and-install-latest-updates).
    private static func releaseName(major: Int, minor: Int?) -> String? {
        switch (major, minor) {
        case (10, 50): "2008 R2"
        case (10, 0): "2008"
        case (9, _): "2005"
        case (8, _): "2000"
        default: nil
        }
    }

    private static func isDigits(_ text: Substring) -> Bool {
        !text.isEmpty && text.allSatisfy { $0.isASCII && $0.isNumber }
    }

    private static func describe(_ value: String?) -> String {
        guard let value else { return "NULL" }
        return "\"\(value)\""
    }
}
