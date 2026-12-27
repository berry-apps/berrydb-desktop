import BerryCore
import BerryDriverKit
import BerryStore
import SwiftUI
import Testing

@testable import BerryUI

@MainActor
@Suite("TLS choice in the connection sheet")
struct ConnectionTLSChoiceTests {
    private func sheet(_ mode: String, caCertPath: String? = nil, driverID: String = "postgres") -> ConnectionSheet {
        ConnectionTLSChoicePictures.sheet(mode, caCertPath: caCertPath, driverID: driverID)
    }

    @Test func anUnknownModeStaysAndIsNotSaved() {
        let unknown = sheet("verifyPinned", caCertPath: "/certs/ca.pem")
        #expect(!unknown.isValid)
        #expect(unknown.builtProfile().tlsMode == "verifyPinned")
        #expect(unknown.builtProfile().tlsCACertPath == "/certs/ca.pem")
    }

    @Test func verifyCANeedsAFileToBeSaved() {
        #expect(!sheet(TLSMode.verifyCA.rawValue).isValid)
        #expect(sheet(TLSMode.verifyCA.rawValue, caCertPath: "/certs/ca.pem").isValid)
        #expect(sheet(TLSMode.verifyCA.rawValue, driverID: "redis").isValid)
    }

    @Test(arguments: [TLSMode.disable, .prefer, .require, .verifyFull])
    func theOtherModesAreSavedAsTheyAre(mode: TLSMode) {
        #expect(sheet(mode.rawValue).isValid)
        #expect(sheet(mode.rawValue).builtProfile().tlsMode == mode.rawValue)
    }

    @Test func theRiskIsSaidWhereTheServerIsNotChecked() {
        func risk(_ driver: DriverID, _ mode: TLSMode, host: String = "db.example", usesTunnel: Bool = false) -> String? {
            ConnectionTLSText.passwordRisk(driver: driver, mode: mode, host: host, usesTunnel: usesTunnel)
        }
        for driver in [DriverID.postgres, .mysql, .sqlserver] {
            #expect(risk(driver, .prefer)?.contains("right server") == true)
            #expect(risk(driver, .require)?.contains("right server") == true)
            #expect(risk(driver, .verifyFull) == nil)
        }
        for driver in [DriverID.mongodb, .redis, .elasticsearch, .qdrant] {
            #expect(risk(driver, .prefer) == nil)
            #expect(risk(driver, .disable)?.contains("not encrypted") == true)
        }
        #expect(risk(.dynamodb, .disable) == nil)
        for host in ["", "localhost", "127.0.0.1", "::1"] {
            #expect(risk(.postgres, .disable, host: host) == nil)
        }
        #expect(risk(.postgres, .prefer, usesTunnel: true) == nil)
    }

    /// “No verify” is said only of the drivers that do not.
    @Test func aModeIsNamedByWhatTheDriverDoes() {
        #expect(ConnectionTLSText.name(of: .prefer, driver: .postgres) == "Prefer (no verify)")
        #expect(ConnectionTLSText.name(of: .prefer, driver: .mongodb) == "Prefer")
        #expect(ConnectionTLSText.name(of: .require, driver: .redis) == "Require")
        #expect(ConnectionTLSText.caption(of: .require, driver: .mysql)?.contains("isn't checked") == true)
        #expect(ConnectionTLSText.caption(of: .require, driver: .mongodb)?.contains("is checked") == true)
        #expect(ConnectionTLSText.caption(of: .prefer, driver: .mongodb)?.contains("SSH tunnel") == true)
    }
}

/// For a person to look at.
@MainActor
@Suite("TLS choice pictures", .enabled(if: ViewSnapshot.folder != nil), .serialized)
struct ConnectionTLSChoicePictures {
    private static let size = CGSize(width: 540, height: 660)

    static func sheet(
        _ mode: String, caCertPath: String? = nil, driverID: String = "postgres", host: String = "db.example",
        tab: ConnectionSheet.ConfigTab = .general
    ) -> ConnectionSheet {
        var profile = ConnectionProfile(
            driverID: driverID, name: "Shop", host: host, port: 5432, username: "app", database: "shop",
            tlsMode: mode, tlsCACertPath: caCertPath
        )
        // "Prefer" is a choice only where it is marked as one.
        if mode == TLSMode.prefer.rawValue { profile.choose(.prefer) }
        return ConnectionSheet(
            profile: profile, availableDrivers: [.postgres, .mongodb, .redis],
            onTest: { _, _ in ConnectionTestReport(steps: [], errorMessage: nil) }, onSave: { _, _ in true }, tab: tab
        )
    }

    @Test func whereTheServerIsChosen() async throws {
        let prefer = TLSMode.prefer.rawValue
        try await ViewSnapshot.write("tls-general-unchecked", size: Self.size, Self.sheet(prefer))
        try await ViewSnapshot.write("tls-general-this-mac", size: Self.size, looks: [.light], Self.sheet(prefer, host: "localhost"))
        try await ViewSnapshot.write("tls-general-off", size: Self.size, Self.sheet(TLSMode.disable.rawValue))
        try await ViewSnapshot.write("tls-general-no-file", size: Self.size, Self.sheet(TLSMode.verifyCA.rawValue))
        try await ViewSnapshot.write("tls-general-unknown", size: Self.size, Self.sheet("verifyPinned"))
        // The tallest form of General with the notice.
        try await ViewSnapshot.write("tls-general-mongodb-off", size: Self.size, Self.sheet(TLSMode.disable.rawValue, driverID: "mongodb"))
    }

    @Test func theTLSTab() async throws {
        let verifyCA = TLSMode.verifyCA.rawValue
        try await ViewSnapshot.write("tls-tab-unchecked", size: Self.size, Self.sheet(TLSMode.prefer.rawValue, tab: .tls))
        try await ViewSnapshot.write("tls-tab-no-file", size: Self.size, Self.sheet(verifyCA, tab: .tls))
        try await ViewSnapshot.write("tls-tab-file", size: Self.size, Self.sheet(verifyCA, caCertPath: "/certs/company-ca.pem", tab: .tls))
        try await ViewSnapshot.write("tls-tab-unknown", size: Self.size, Self.sheet("verifyPinned", tab: .tls))
        try await ViewSnapshot.write(
            "tls-tab-mongodb-prefer", size: Self.size, Self.sheet(TLSMode.prefer.rawValue, driverID: "mongodb", tab: .tls)
        )
    }
}
