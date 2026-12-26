import CryptoKit
import Foundation
import Testing
@testable import BerryUI

/// Pins the vendored mermaid.min.js to the release recorded in
/// `Sources/Resources/mermaid-version.txt`. Replacing the script without
/// updating the record, or recording a release older than the security floor,
/// fails here instead of shipping silently.
@Suite("Vendored mermaid.min.js provenance")
struct MermaidVendoredScriptTests {
    /// The first 11.x release that fixes every advisory published against
    /// Mermaid: GHSA-7rqq-prvp-x9jh and GHSA-8gwm-58g9-j8pw (11.10.0);
    /// GHSA-87f9-hvmw-gh4p, GHSA-ghcm-xqfw-q4vr, GHSA-xcj9-5m2h-648r and
    /// GHSA-6m6c-36f7-fhxh (11.15.0); GHSA-6x64-9x62-f2gx, GHSA-c4c3-pg64-4m4v,
    /// GHSA-2v8p-3f2j-5mp7, GHSA-3rrr-jr9j-h3q3 and GHSA-rhh3-jpg6-66xh
    /// (11.16.1). Source: https://github.com/mermaid-js/mermaid/security/advisories
    private static let securityFloor = [11, 16, 1]

    private static let recordURL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("Sources/Resources/mermaid-version.txt")

    /// `key value` lines of the record; `#` lines are comments.
    private static func record() throws -> [String: String] {
        let text = try String(contentsOf: recordURL, encoding: .utf8)
        var fields: [String: String] = [:]
        for line in text.split(separator: "\n") where !line.hasPrefix("#") {
            let parts = line.split(separator: " ", maxSplits: 1)
            if parts.count == 2 { fields[String(parts[0])] = String(parts[1]) }
        }
        return fields
    }

    private static func bundledScript() throws -> Data {
        let url = try #require(berryModuleBundle.url(forResource: "mermaid.min", withExtension: "js"))
        return try Data(contentsOf: url)
    }

    @Test func bundledScriptMatchesTheRecordedHash() throws {
        let expected = try #require(try Self.record()["sha256"])
        let actual = SHA256.hash(data: try Self.bundledScript()).map { String(format: "%02x", $0) }.joined()
        #expect(actual == expected)
    }

    @Test func bundledScriptIsTheRecordedVersion() throws {
        let version = try #require(try Self.record()["version"])
        let script = try #require(String(data: try Self.bundledScript(), encoding: .utf8))
        #expect(script.contains("\"\(version)\""), "mermaid.min.js does not carry version \(version)")
    }

    @Test func recordedVersionIsNotBelowTheSecurityFloor() throws {
        let version = try #require(try Self.record()["version"])
        let components = version.split(separator: ".").map { Int($0) ?? -1 }
        #expect(components.count == 3, "not a release version: \(version)")
        #expect(components.lexicographicallyPrecedes(Self.securityFloor) == false,
                "\(version) is older than \(Self.securityFloor.map(String.init).joined(separator: "."))")
    }

    /// The license notices of the code bundled into mermaid.min.js are listed
    /// per release, from that release's source maps. A different script needs
    /// a regenerated notice file, so the notice must name the same release
    /// and tarball as the record.
    @Test func licenseNoticeIsForTheRecordedVersion() throws {
        let fields = try Self.record()
        let version = try #require(fields["version"])
        let source = try #require(fields["source"])
        let notice = try String(contentsOf: Self.noticeURL, encoding: .utf8)
        #expect(notice.hasPrefix("Mermaid \(version) "), "NOTICE-Mermaid.txt is not for mermaid \(version)")
        #expect(notice.contains("(\(source))"))
        #expect(notice.contains("Applies to: mermaid \(version) (LICENSE)"))
    }

    private static let noticeURL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("deploy/third-party-notices/NOTICE-Mermaid.txt")

    /// Only the official npm registry tarball is an accepted source, and the
    /// record keeps the registry's integrity value so the download can be
    /// checked again later.
    @Test func recordedSourceIsTheNpmRegistryTarball() throws {
        let fields = try Self.record()
        let version = try #require(fields["version"])
        #expect(fields["source"] == "https://registry.npmjs.org/mermaid/-/mermaid-\(version).tgz")
        #expect(fields["integrity"]?.hasPrefix("sha512-") == true)
    }
}
