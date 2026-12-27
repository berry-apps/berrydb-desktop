import BerryCore
import BerryDriverKit
import BerryStore
import Foundation
import SwiftUI
import Testing

@testable import BerryUI

@Suite("A URL pasted as a host")
struct PastedServerURLTests {
    private static let drivers: [(DriverID, String)] = [
        (.postgres, "postgresql"), (.mysql, "mysql"), (.redis, "redis"), (.sqlserver, "sqlserver"),
        (.qdrant, "https"), (.elasticsearch, "https"), (.dynamodb, "http"),
    ]

    @Test(arguments: drivers)
    func eachPartGoesToItsField(driver: DriverID, scheme: String) throws {
        let url = try #require(PastedServerURL(" \(scheme)://ann:s3%40cret@db.example:7000/ ", driver: driver))
        #expect(url.host == "db.example")
        #expect(url.port == 7000)
        #expect(url.username == "ann")
        #expect(url.password == "s3@cret")
        #expect(url.database == nil)
    }

    @Test func theDatabaseAndTheQueryAreRead() throws {
        let url = try #require(PastedServerURL("postgres://db.example/shop?sslmode=verify-full", driver: .postgres))
        #expect(url.database == "shop")
        #expect(url.tlsMode == .verifyFull)
        #expect(url.port == nil)
        #expect(url.password == nil)

        let jdbc = "jdbc:postgresql://db.example:5432/shop?user=ann&password=s3cret"
        let java = try #require(PastedServerURL(jdbc, driver: .postgres))
        #expect(java.host == "db.example")
        #expect(java.username == "ann")
        #expect(java.password == "s3cret")
    }

    @Test func theSchemeSaysWhetherThereIsTLS() {
        #expect(PastedServerURL("rediss://:pw@cache.example", driver: .redis)?.tlsMode == .require)
        #expect(PastedServerURL("rediss://:pw@cache.example", driver: .redis)?.username == nil)
        #expect(PastedServerURL("redis://cache.example/3", driver: .redis)?.tlsMode == nil)
        #expect(PastedServerURL("http://localhost:9200", driver: .elasticsearch)?.tlsMode == .disable)
    }

    /// What the drivers and tools of each database write for encryption.
    @Test(arguments: [
        "mysql://db.example/shop?ssl-mode=REQUIRED", "mysql://db.example/shop?sslMode=required",
        "jdbc:mysql://db.example/shop?useSSL=true", "mysql://db.example/shop?tls=skip-verify",
        "postgres://db.example/shop?sslmode=require", "jdbc:postgresql://db.example/shop?ssl=true",
        "postgres://db.example/shop?ssl=true&sslmode=disable", "mssql://db.example/shop?encrypt=true",
    ])
    func aURLCanAskForEncryption(text: String) {
        #expect(PastedServerURL(text, driver: .mysql)?.tlsMode == .require)
    }

    @Test(arguments: [
        ("mysql://db.example/shop?ssl-mode=VERIFY_IDENTITY", TLSMode.verifyFull),
        ("mysql://db.example/shop?ssl=true&ssl-mode=VERIFY_CA", .verifyCA),
        ("mysql://db.example/shop?ssl-mode=PREFERRED", .prefer),
        ("mysql://db.example/shop?ssl-mode=DISABLED", .disable),
        ("mysql://db.example/shop?useSSL=false", nil), ("mysql://db.example/shop", nil),
    ] as [(String, TLSMode?)])
    func aURLSaysNoMoreThanItsWords(text: String, mode: TLSMode?) {
        #expect(PastedServerURL(text, driver: .mysql)?.tlsMode == mode)
    }

    @Test func anIPv6AddressIsTakenOutOfItsBrackets() {
        let postgres = PastedServerURL("postgres://[fe80::1%25en0]:5433/shop", driver: .postgres)
        #expect(postgres?.host == "fe80::1%en0")
        #expect(postgres?.port == 5433)
        #expect(PastedServerURL("postgres://[::1]:5433", driver: .postgres)?.host == "::1")
        #expect(PastedServerURL("http://[::1]:9200", driver: .elasticsearch)?.host == "[::1]")
    }

    /// Left in the field, where the form refuses it.
    @Test(arguments: [
        "db.example:5432", "postgres://ann:s3/cret@db.example/shop", "postgres://ann:s3?cret@db.example/shop",
        "postgres://", "postgres://db.example:x/shop", "sqlserver://db.example:1433;password=s3cret",
    ])
    func aTextWithTwoReadingsIsNotTakenApart(text: String) {
        #expect(PastedServerURL(text, driver: .postgres) == nil)
    }

    @Test func theUserOfAnSSHHostIsTakenOut() throws {
        let short = try #require(PastedServerURL(sshHost: "ann@bastion.example"))
        #expect(short.host == "bastion.example")
        #expect(short.username == "ann")
        #expect(short.port == nil)
        let long = try #require(PastedServerURL(sshHost: "ssh://ann@bastion.example:2222"))
        #expect(long.host == "bastion.example")
        #expect(long.port == 2222)
        for host in ["bastion.example", "::1", "ann@bastion.example/home", "ann@"] {
            #expect(PastedServerURL(sshHost: host) == nil, "\(host)")
        }
    }

    @Test func aURLNeverTakesTheCheckOfTheCertificateAway() {
        #expect(PastedServerURL.tlsMode(.disable, over: .prefer) == .disable)
        #expect(PastedServerURL.tlsMode(nil, over: .prefer) == .prefer)
        for asked in TLSMode.allCases where asked != .verifyFull {
            #expect(PastedServerURL.tlsMode(asked, over: .verifyFull) == .verifyFull)
            #expect(PastedServerURL.tlsMode(asked, over: .verifyCA) == .verifyCA)
        }
        #expect(PastedServerURL.tlsMode(.verifyFull, over: .verifyCA) == .verifyFull)
    }

    @Test func onlyAModeThatAutomaticDoesNotCoverLeavesIt() {
        #expect(TLSMode.allCases.filter(PastedServerURL.leavesAutomatic) == [.disable, .verifyCA, .verifyFull])
    }

    @Test func typingIsNoPaste() {
        #expect(!PastedServerURL.isPasted("postgres://u", over: "postgres://"))
        #expect(!PastedServerURL.isPasted("postgres:/", over: "postgres://"))
        #expect(PastedServerURL.isPasted("postgres://u:p@h", over: ""))
        #expect(PastedServerURL.isPasted("postgres://h", over: "a.much.longer.host.example"))
    }

    /// What each driver takes as its host.
    private static func hosts(of driver: DriverID) -> [String] {
        let names = ["localhost", "db.example", "db.example:7000", "10.0.0.7", "::1", "[::1]:7000", "fe80::1%en0"]
        switch driver {
        case .sqlite: return [""]
        case .libsql:
            return ["libsql://your-db.turso.io", "https://your-db.turso.io", "http://127.0.0.1:8080", "your-db.turso.io"]
        // Empty is AWS itself.
        case .dynamodb: return names + [""]
        case .sqlserver: return names + ["SQL01\\SQLEXPRESS"]
        case .postgres, .mysql, .redis, .mongodb, .qdrant, .elasticsearch: return names
        }
    }

    @Test(arguments: DriverID.allCases)
    func theFormTakesTheHostOfEveryDriver(driver: DriverID) {
        for host in Self.hosts(of: driver) {
            #expect(!ConnectionSheet.refusesHost(host, driver: driver), "\(host)")
        }
        let url = "scheme://ann:s3cret@db.example/shop"
        #expect(ConnectionSheet.refusesHost(url, driver: driver) == (driver != .libsql && driver != .sqlite))
    }

    /// What the mark in the sidebar is about.
    @Test func aHostOrANameWithAPasswordIsMarked() {
        let url = "postgres://ann:s3cret@db.example/shop"
        func exposed(host: String, name: String, driverID: String = "postgres") -> ConnectionSheet.Exposed? {
            ConnectionSheet.exposed(in: ConnectionProfile(driverID: driverID, name: name, host: host))
        }
        #expect(exposed(host: url, name: "Shop") == .host)
        #expect(exposed(host: url, name: url) == .host)
        #expect(exposed(host: "db.example", name: "Shop \(url)") == .name)
        #expect(exposed(host: "libsql://db.example", name: url, driverID: "libsql") == .name)
        #expect(exposed(host: "db.example", name: "ann:s3cret@db.example") == .name)
        #expect(exposed(host: "db.example", name: "ann@db.example") == nil)
        #expect(exposed(host: "db.example", name: "postgres://ann@db.example") == nil)
        #expect(exposed(host: "db.example", name: "Shop postgres://ann@db.example/shop") == nil)
    }

    @Test func thePasswordInASavedHostIsNotShown() {
        let url = "postgres://ann:s3cret@db.example/shop"
        var profile = ConnectionProfile(
            driverID: "mongodb", name: "Shop", host: url, port: 27017, mongoAdditionalHosts: "ann:s3cret@b.example:27017",
            sshEnabled: true, sshHost: "ops:s3cret@bastion.example", sshUsername: "ops")
        profile.sshJumpHosts = [SSHJumpHostProfile(host: "ops:s3cret@jump.example", username: "ops")]
        let other = ConnectionProfile(driverID: "mongodb", name: "Shop", host: url + "2", port: 27017)
        let texts = [profile.shownAddress, SchemaCompareText.label(of: profile, among: [other])]
        for text in texts { #expect(text.contains("db.example") && !text.contains("s3cret"), "\(text)") }
        #expect(profile.shownAddress.contains("bastion.example") && profile.shownAddress.contains("jump.example"))
    }

    @Test func aPortIsSplitFromTheHostButNotFromAnIPv6Address() {
        let name = ConnectionSheet.splitHostPort(" db.example:5432\n")
        #expect(name.host == "db.example")
        #expect(name.port == 5432)
        let address = ConnectionSheet.splitHostPort("2001:db8::5")
        #expect(address.host == "2001:db8::5")
        #expect(address.port == nil)
        let bracketed = ConnectionSheet.splitHostPort("[::1]:5432")
        #expect(bracketed.host == "[::1]")
        #expect(bracketed.port == 5432)
    }
}

/// For a person to look at.
@MainActor
@Suite("Whole address as host pictures", .enabled(if: ViewSnapshot.folder != nil), .serialized)
struct WholeAddressPictures {
    /// The form as the mark in the sidebar opens it, and as Edit does.
    @Test(arguments: [true, false])
    func aSavedAddress(isTakenApart: Bool) async throws {
        let address = "postgres://ann:s3cret@db.example/shop"
        let sheet = ConnectionSheet(
            profile: ConnectionProfile(driverID: "postgres", name: address, host: address, port: 5432),
            availableDrivers: [.postgres],
            onTest: { _, _ in ConnectionTestReport(steps: [], errorMessage: nil) }, onSave: { _, _ in true },
            takesHostApart: isTakenApart
        )
        let name = isTakenApart ? "address-taken-apart" : "address-as-saved"
        try await ViewSnapshot.write(name, size: CGSize(width: 540, height: 900), sheet)
    }
}
