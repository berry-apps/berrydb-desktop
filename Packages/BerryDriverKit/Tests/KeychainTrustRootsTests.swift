import Foundation
import Security
import Testing
@testable import BerryDriverKit

@Suite("Keychain trust roots exported for libpq")
struct KeychainTrustRootsTests {
    private typealias Entry = KeychainTrustRoots.SettingsEntry

    @Test("An empty settings array trusts the certificate as a root for every use")
    func emptySettingsTrust() {
        #expect(KeychainTrustRoots.decision(for: []) == .trusted)
    }

    @Test("A root trusted for SSL, or for every policy, is trusted")
    func sslTrust() {
        #expect(KeychainTrustRoots.decision(for: [Entry(policy: .ssl, isConditional: false, result: .trustRoot)]) == .trusted)
        #expect(KeychainTrustRoots.decision(for: [Entry(policy: .any, isConditional: false, result: .trustRoot)]) == .trusted)
    }

    @Test("Trust for a non-root certificate is not exported, since OpenSSL would not use it as an anchor")
    func trustAsRootIgnored() {
        #expect(KeychainTrustRoots.decision(for: [Entry(policy: .ssl, isConditional: false, result: .trustAsRoot)]) == .unspecified)
        #expect(KeychainTrustRoots.decision(for: [Entry(policy: .any, isConditional: false, result: .trustAsRoot)]) == .unspecified)
        let candidates = [KeychainTrustRoots.Candidate(der: Self.added, isSystemAnchor: false)]
        let trustedAsRoot = Self.lookup([Self.added: [.user: Self.settings(.trustAsRoot)]])
        #expect(KeychainTrustRoots.trustedRoots(candidates, lookup: trustedAsRoot).isEmpty)
    }

    @Test("Trust for another policy only, such as S/MIME, does not count for SSL")
    func otherPolicyIgnored() {
        let entries = [Entry(policy: .other, isConditional: false, result: .trustRoot)]
        #expect(KeychainTrustRoots.decision(for: entries) == .unspecified)
    }

    @Test("A deny for SSL wins, even when it is limited to one application or host name")
    func denyWins() {
        #expect(KeychainTrustRoots.decision(for: [Entry(policy: .ssl, isConditional: false, result: .deny)]) == .denied)
        #expect(KeychainTrustRoots.decision(for: [
            Entry(policy: .ssl, isConditional: true, result: .deny),
            Entry(policy: .any, isConditional: false, result: .trustRoot),
        ]) == .denied)
    }

    @Test("Trust limited to one application, host name or key usage is not exported")
    func conditionalTrustIgnored() {
        let entries = [Entry(policy: .ssl, isConditional: true, result: .trustRoot)]
        #expect(KeychainTrustRoots.decision(for: entries) == .unspecified)
    }

    @Test("Unspecified entries fall through to the next one")
    func unspecifiedFallsThrough() {
        let entries = [
            Entry(policy: .ssl, isConditional: false, result: .unspecified),
            Entry(policy: .ssl, isConditional: false, result: .trustRoot),
        ]
        #expect(KeychainTrustRoots.decision(for: entries) == .trusted)
    }

    @Test("The user domain overrides the admin domain, which overrides the system")
    func domainPrecedence() {
        let deny = [Entry(policy: .ssl, isConditional: false, result: .deny)]
        let trust = [Entry(policy: .ssl, isConditional: false, result: .trustRoot)]
        #expect(!KeychainTrustRoots.isTrustedForSSL(isSystemAnchor: true, user: deny, admin: nil, system: nil))
        #expect(!KeychainTrustRoots.isTrustedForSSL(isSystemAnchor: true, user: nil, admin: deny, system: nil))
        #expect(KeychainTrustRoots.isTrustedForSSL(isSystemAnchor: true, user: trust, admin: deny, system: nil))
        #expect(!KeychainTrustRoots.isTrustedForSSL(isSystemAnchor: false, user: deny, admin: trust, system: nil))
    }

    @Test("A system anchor without settings is trusted; another certificate is not")
    func defaults() {
        #expect(KeychainTrustRoots.isTrustedForSSL(isSystemAnchor: true, user: nil, admin: nil, system: nil))
        #expect(!KeychainTrustRoots.isTrustedForSSL(isSystemAnchor: false, user: nil, admin: nil, system: nil))
        let smimeOnly = [Entry(policy: .other, isConditional: false, result: .trustRoot)]
        #expect(!KeychainTrustRoots.isTrustedForSSL(isSystemAnchor: false, user: smimeOnly, admin: nil, system: nil))
    }

    @Test("A deny for the SSL policy is read as an SSL deny")
    func parsesSSLDeny() {
        let entries = KeychainTrustRoots.entries(from: [[
            kSecTrustSettingsPolicy as String: SecPolicyCreateSSL(true, nil),
            kSecTrustSettingsResult as String: NSNumber(value: SecTrustSettingsResult.deny.rawValue),
        ]])
        #expect(entries == [Entry(policy: .ssl, isConditional: false, result: .deny)])
    }

    @Test("Another policy is read as not SSL")
    func parsesOtherPolicy() {
        let entries = KeychainTrustRoots.entries(from: [[
            kSecTrustSettingsPolicy as String: SecPolicyCreateBasicX509(),
        ]])
        #expect(entries == [Entry(policy: .other, isConditional: false, result: .trustRoot)])
    }

    @Test("A missing result defaults to trust; a host name limits the entry")
    func parsesDefaultsAndConditions() {
        let entries = KeychainTrustRoots.entries(from: [
            [:],
            [
                kSecTrustSettingsPolicy as String: SecPolicyCreateSSL(true, nil),
                kSecTrustSettingsPolicyString as String: "db.example",
            ],
        ])
        #expect(entries == [
            Entry(policy: .any, isConditional: false, result: .trustRoot),
            Entry(policy: .ssl, isConditional: true, result: .trustRoot),
        ])
    }

    @Test("Settings that cannot be read deny the certificate instead of trusting it")
    func unreadableSettingsDeny() {
        let unknownResult = KeychainTrustRoots.entries(from: [[kSecTrustSettingsResult as String: NSNumber(value: 99)]])
        #expect(KeychainTrustRoots.decision(for: unknownResult) == .denied)
        let notAPolicy = KeychainTrustRoots.entries(from: [[kSecTrustSettingsPolicy as String: "ssl"]])
        #expect(KeychainTrustRoots.decision(for: notAPolicy) == .denied)
        let notADictionary = KeychainTrustRoots.entries(from: ["garbage"])
        #expect(KeychainTrustRoots.decision(for: notADictionary) == .denied)
    }

    @Test("The exported file holds the given certificates and is readable by its owner alone")
    func exportedFile() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("KeychainTrustRootsTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        // Any bytes do: the file only wraps them in PEM armour.
        let certificates = [Data(repeating: 0xA5, count: 100), Data([0x30, 0x03, 0x02, 0x01, 0x01])]
        let file = try KeychainTrustRoots.writePEMFile(in: directory, certificates: certificates)
        defer { KeychainTrustRoots.removeFile(file) }
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)

        let pem = try String(contentsOf: file, encoding: .utf8)
        let blocks = pem.components(separatedBy: "-----END CERTIFICATE-----\n").filter { !$0.isEmpty }
        let decoded = try blocks.map { block in
            let body = block
                .replacingOccurrences(of: "-----BEGIN CERTIFICATE-----\n", with: "")
                .replacingOccurrences(of: "\n", with: "")
            return try #require(Data(base64Encoded: body))
        }
        #expect(decoded == certificates)
    }

    @Test("The live export holds the system roots as certificates that parse")
    func liveExport() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("KeychainTrustRootsTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        // Reads the anchors and trust settings of this Mac and changes neither.
        let file = try KeychainTrustRoots.writePEMFile(in: directory)
        defer { KeychainTrustRoots.removeFile(file) }
        let pem = try String(contentsOf: file, encoding: .utf8)
        let blocks = pem.components(separatedBy: "-----END CERTIFICATE-----\n").filter { !$0.isEmpty }
        // The macOS system root store holds over a hundred anchors, so far
        // fewer means trust settings lookups are failing and denying them.
        #expect(blocks.count > 100)
        for block in blocks {
            let body = block
                .replacingOccurrences(of: "-----BEGIN CERTIFICATE-----\n", with: "")
                .replacingOccurrences(of: "\n", with: "")
            let der = try #require(Data(base64Encoded: body))
            #expect(SecCertificateCreateWithData(nil, der as CFData) != nil)
        }
    }

    @Test("No certificates is an error, not an empty file")
    func emptyExportThrows() {
        #expect(throws: KeychainTrustRoots.ExportError.self) {
            try KeychainTrustRoots.writePEMFile(in: FileManager.default.temporaryDirectory, certificates: [])
        }
    }

    private static let anchor = Data([0x01])
    private static let added = Data([0x02])

    private static func lookup(
        _ table: [Data: [SecTrustSettingsDomain: KeychainTrustRoots.DomainLookup]]
    ) -> (Data, SecTrustSettingsDomain) -> KeychainTrustRoots.DomainLookup {
        { der, domain in
            table[der]?[domain] ?? KeychainTrustRoots.DomainLookup(status: errSecItemNotFound, settings: nil)
        }
    }

    private static func settings(_ result: SecTrustSettingsResult) -> KeychainTrustRoots.DomainLookup {
        KeychainTrustRoots.DomainLookup(
            status: errSecSuccess,
            settings: [[kSecTrustSettingsResult as String: NSNumber(value: result.rawValue)]] as CFArray
        )
    }

    @Test("A system anchor without settings is exported once; an added certificate needs trust")
    func exportsAnchorsAndTrustedAdditions() {
        let candidates = [
            KeychainTrustRoots.Candidate(der: Self.anchor, isSystemAnchor: true),
            KeychainTrustRoots.Candidate(der: Self.anchor, isSystemAnchor: false),
            KeychainTrustRoots.Candidate(der: Self.added, isSystemAnchor: false),
        ]
        #expect(KeychainTrustRoots.trustedRoots(candidates, lookup: Self.lookup([:])) == [Self.anchor])
        let trusted = Self.lookup([Self.added: [.user: Self.settings(.trustRoot)]])
        #expect(KeychainTrustRoots.trustedRoots(candidates, lookup: trusted) == [Self.anchor, Self.added])
        let denied = Self.lookup([Self.anchor: [.admin: Self.settings(.deny)]])
        #expect(KeychainTrustRoots.trustedRoots(candidates, lookup: denied).isEmpty)
    }

    @Test("Only errSecItemNotFound means a domain has no settings for the certificate")
    func itemNotFoundMeansNoSettings() {
        #expect(KeychainTrustRoots.settings(from: .init(status: errSecItemNotFound, settings: nil)) == nil)
    }

    @Test(
        "Any other failure to read trust settings denies the certificate",
        arguments: [errSecAuthFailed, errSecInternalComponent, errSecNoTrustSettings, errSecParam]
    )
    func readFailureDenies(status: OSStatus) {
        let entries = KeychainTrustRoots.settings(from: .init(status: status, settings: nil))
        #expect(entries.map(KeychainTrustRoots.decision(for:)) == .denied)
        let candidates = [KeychainTrustRoots.Candidate(der: Self.anchor, isSystemAnchor: true)]
        let failing = Self.lookup([Self.anchor: [.user: .init(status: status, settings: nil)]])
        #expect(KeychainTrustRoots.trustedRoots(candidates, lookup: failing).isEmpty)
    }
}
