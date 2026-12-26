import BerryDriverTestKit
import BerryStore
import Foundation
import SwiftUI
import Testing

@testable import BerryTunnel
@testable import BerryUI

@Suite("SSH certificates in the settings")
struct SSHCertificateReviewTests {
    private func review(_ path: String, key: String, now: Date = Date()) -> SSHCertificateReview {
        SSHCertificateReview(reading: SSHCertificateReview.Files(path: path, keyPath: key), now: now)
    }

    @Test func theCertificateNextToTheKeyIsSuggested() throws {
        let files = try SSHTestCertificates()
        let key = try files.makeKey("me")
        #expect(review("", key: key).suggestion == nil)
        let certificate = try files.sign("me")
        #expect(review("", key: key).suggestion == certificate)
        #expect(review("", key: "").suggestion == nil)
        // Not once one is chosen.
        #expect(review(certificate, key: key).suggestion == nil)
    }

    @Test func whatItSaysIsShown() throws {
        let files = try SSHTestCertificates()
        let key = try files.makeKey("me")
        let path = try files.sign("me", identity: "ann@example", userNames: ["ann", "deploy"])
        let shown = review(path, key: key)
        let certificate = try #require(shown.certificate)
        let end = try #require(certificate.validUntil)
        #expect(shown.rows.map(\.value) == [
            "ann@example", "ann, deploy", certificate.authority, SSHCertificate.text(for: end),
        ])
        #expect(shown.rows.first?.name == L("Certificate identity"))
        #expect(shown.refusal == nil && shown.warning == nil)
        #expect(shown.userNameWarning(for: "ann") == nil)
        #expect(shown.userNameWarning(for: "") == nil)
        let warning = try #require(shown.userNameWarning(for: "root"))
        #expect(warning.contains("root"))
    }

    /// A column has an identity too, which is a word of its own in
    /// Vietnamese.
    @Test func theIdentityOfACertificateIsNotThatOfAColumn() throws {
        let path = try #require(berryModuleBundle.path(forResource: "vi", ofType: "lproj"))
        let texts = try #require(Bundle(path: path))
        let certificate = texts.localizedString(forKey: "Certificate identity", value: "?", table: nil)
        let column = texts.localizedString(forKey: "Identity", value: "?", table: nil)
        #expect(certificate == "Định danh" && column == "Tự tăng")
    }

    /// It can be renewed after the settings are saved, so it stops nobody
    /// from saving them.
    @Test func anExpiredOrMissingFileIsAWarning() throws {
        let files = try SSHTestCertificates()
        let key = try files.makeKey("me")
        let path = try files.sign("me")
        let certificate = try SSHCertificate.read(atPath: path)
        let end = try #require(certificate.validUntil)
        let start = try #require(certificate.validFrom)
        let expired = review(path, key: key, now: end)
        #expect(expired.refusal == nil)
        #expect(expired.warning?.contains(SSHCertificate.text(for: end)) == true)
        let early = review(path, key: key, now: start.addingTimeInterval(-1))
        #expect(early.refusal == nil)
        #expect(early.warning?.contains(SSHCertificate.text(for: start)) == true)
        let missing = review(files.path("gone-cert.pub"), key: key)
        #expect(missing.refusal == nil && missing.warning != nil)
    }

    @Test func aFileThatCanNeverWorkIsRefused() throws {
        let files = try SSHTestCertificates()
        let key = try files.makeKey("me")
        let other = try files.makeKey("other")
        let ofOther = review(try files.sign("other"), key: key)
        #expect(ofOther.refusal == L("This certificate belongs to another private key."))
        let ofHost = review(try files.sign("me", isForHosts: true), key: key)
        #expect(ofHost.refusal?.contains("server") == true)
        #expect(review(other, key: key).refusal != nil)
        #expect(review(files.path("me.pub"), key: key).refusal != nil)
    }

    @Test func aJumpHostKeepsItsCertificateWithItsKey() {
        let saved = SSHJumpHostProfile(
            host: "edge", username: "hop", keyPath: "/keys/a", certificatePath: "/keys/a-cert.pub",
            certificateBookmark: Data([1]))
        var draft = SSHJumpHostDraft(editing: saved, hasStoredPassword: false)
        #expect(draft.jumpHost == saved)
        #expect(draft.problem == nil)
        #expect(SSHJumpHostDraft.signIn(of: saved) == L("Certificate"))

        draft.certificateRefusal = "refused"
        #expect(draft.problem == L("Choose another certificate."))
        draft.certificatePath = "/keys/b-cert.pub"
        #expect(draft.jumpHost.certificateBookmark == nil)
        draft.pickedCertificateBookmark = (path: "/keys/b-cert.pub", bookmark: Data([2]))
        #expect(draft.jumpHost.certificateBookmark == Data([2]))

        // Without the key file it signs in nothing.
        draft.keyPath = ""
        draft.password = "typed"
        #expect(draft.jumpHost.certificatePath == nil)
        #expect(draft.problem == nil)
    }

    @MainActor
    @Test func theStatusSaysWhatTheEndOfTheCertificateMeans() throws {
        let files = try SSHTestCertificates()
        try files.makeKey("me")
        let certificate = try SSHCertificate.read(atPath: try files.sign("me"))
        let end = try #require(certificate.validUntil)
        let used = SSHCertificateInUse(server: "bastion:22", certificate: certificate)
        let before = end.addingTimeInterval(-1)
        let valid = SSHStatusDetail.note(on: used, at: before)
        let expired = SSHStatusDetail.note(on: used, at: end)
        #expect(valid != expired)
        for note in [valid, expired] {
            #expect(note.contains("bastion:22"))
            #expect(note.contains(SSHCertificate.text(for: end)))
        }
        let connected = L("SSH: connected")
        #expect(TunnelMark.text(for: .connected, certificates: [used], at: before) == connected)
        #expect(TunnelMark.text(for: .connected, certificates: [], at: end) == connected)
        #expect(TunnelMark.text(for: .connected, certificates: [used], at: end)
            == L("SSH: connected, certificate expired"))

        let forever = try SSHCertificate.read(atPath: try files.sign("me", validity: "always:forever"))
        let endless = SSHCertificateInUse(server: "bastion:22", certificate: forever)
        #expect(SSHStatusDetail.note(on: endless).contains("bastion:22"))
    }

    @MainActor
    @Test(.enabled(if: ViewSnapshot.folder != nil))
    func pictures() async throws {
        let files = try SSHTestCertificates()
        let key = try files.makeKey("id_ed25519")
        try files.makeKey("other")
        let certificate = try files.sign("id_ed25519", identity: "ann@example.com", userNames: ["ann", "deploy"])
        let wrong = try files.sign("other")
        let shown = [("suggested", ""), ("chosen", certificate), ("other-key", wrong)]
        for (name, path) in shown {
            let form = Form {
                SSHCertificateField(
                    path: .constant(path), refusal: .constant(nil),
                    files: SSHCertificateReview.Files(path: path, keyPath: key), username: "root",
                    chooseLabel: "Choose", onPick: { _ in })
            }
            try await ViewSnapshot.write(
                "ssh-certificate-\(name)", size: CGSize(width: 520, height: 320), form.formStyle(.grouped))
        }
        let read = try SSHCertificate.read(atPath: certificate)
        let used = SSHCertificateInUse(server: "bastion.example.com:22", certificate: read)
        let status = SSHStatusDetail(status: L("SSH: connected"), servers: [], certificates: [used])
        try await ViewSnapshot.write("ssh-certificate-status", size: CGSize(width: 420, height: 160), status)
    }
}
