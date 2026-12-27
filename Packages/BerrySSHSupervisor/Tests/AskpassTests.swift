import Foundation
import Testing

@testable import BerrySSHSupervisorCore

/// The prompts are the ones ssh passes to the askpass program as its only
/// argument, copied from OpenSSH 10.6p1 (`ssh -V` on macOS 27) and from the
/// format of OpenSSH 9.8p1, which macOS 15 ships, where the fingerprint line
/// has no colon and ends with a full stop.
@Suite("Askpass answers")
struct AskpassTests {
    static let presented = "SHA256:jwcUTA9m97/PENHTx2+U3sLGO5dA1wQ6JsadKMFsYz4"
    static let pinned = "SHA256:3ElirzsmfOTDvg4Zlnwa5NvYlVCWE6srOd1em9eawXE"

    static let firstPrompt106 = """
        The authenticity of host 'hop0 ([127.0.0.1]:22999)' can't be established.
        RSA key fingerprint is: \(presented)
        This key is not known by any other names.
        """ + "\nAre you sure you want to continue connecting (yes/no/[fingerprint])? "
    static let firstPrompt98 = """
        The authenticity of host 'hop0 ([127.0.0.1]:22999)' can't be established.
        ED25519 key fingerprint is \(presented).
        This key is not known by any other names.
        """ + "\nAre you sure you want to continue connecting (yes/no/[fingerprint])? "
    static let reask = "Please type 'yes', 'no' or the fingerprint: "

    @Test(arguments: [firstPrompt106, firstPrompt98])
    func aPinnedHostIsAnsweredWithThePinNotWithWhatTheServerShows(prompt: String) {
        let result = Askpass.reply(to: prompt, hosts: [AskpassHost(alias: "hop0", pin: Self.pinned)])
        #expect(result.reply == .answer(Self.pinned))
        #expect(result.presented?.alias == "hop0")
        #expect(result.presented?.key.fingerprint == Self.presented)
    }

    @Test(arguments: [firstPrompt106, firstPrompt98])
    func aHostWithoutAPinIsAnsweredNoAndItsKeyIsReported(prompt: String) throws {
        let result = Askpass.reply(to: prompt, hosts: [AskpassHost(alias: "hop0")])
        #expect(result.reply == .answer("no"))
        let presented = try #require(result.presented)
        #expect(presented.alias == "hop0")
        #expect(presented.key.fingerprint == Self.presented)
        #expect(presented.key.type == (prompt == Self.firstPrompt106 ? "RSA" : "ED25519"))
        #expect(Askpass.PresentedKey(report: presented.key.report) == presented.key)
    }

    @Test(arguments: ["", "RSA", "\(presented)", "\(presented) RSA more", "MD5:aa:bb RSA"])
    func aReportThatIsNoKeyIsReadAsNone(report: String) {
        #expect(Askpass.PresentedKey(report: report) == nil)
    }

    /// The questions of `ControlMaster ask`, from mux.c of OpenSSH 10.6p1. Only
    /// a local forward is for the app to decide, and only when it said so.
    @Test(arguments: [
        "Allow shared connection to bastion? ", "Terminate shared connection to bastion? ",
        "Open dynamic forward 127.0.0.1:1080 -> * on bastion?",
        "Open remote forward LOCALHOST:1 -> 10.0.0.1:22 on bastion?", "Allow forward to path /tmp/s",
        "Allow forward to [10.0.0.1]:22? ", "Disable further multiplexing on shared connection to bastion? ",
        "Allow multiplex proxy connection?",
    ])
    func whatAControlSocketOffersIsRefused(prompt: String) {
        #expect(Askpass.reply(to: prompt, hosts: [], asksAppAboutForwards: true).reply == .refuse)
        let forward = "Open local forward ./f1:-2 -> 10.0.0.1:5432 on bastion?"
        #expect(Askpass.reply(to: forward, hosts: [], asksAppAboutForwards: true).reply == .askApp)
        #expect(Askpass.reply(to: forward, hosts: []).reply == .refuse)
    }

    /// ssh asks again, without naming the host, when the answer is neither
    /// yes, no nor the fingerprint of the key it holds; observed with
    /// OpenSSH 10.6p1 asking the same question until it got one of them.
    @Test(arguments: [nil, pinned])
    func aRepeatedQuestionIsAnsweredNo(pin: String?) {
        let result = Askpass.reply(to: Self.reask, hosts: [AskpassHost(alias: "hop0", pin: pin)])
        #expect(result.reply == .answer("no"))
        #expect(result.presented == nil)
    }

    @Test func aPromptForAnotherHostIsAnsweredNo() {
        let prompt = Self.firstPrompt106.replacingOccurrences(of: "'hop0 (", with: "'hop1 (")
        #expect(Askpass.reply(to: prompt, hosts: [AskpassHost(alias: "hop0")]).reply == .answer("no"))
        let prefixed = Self.firstPrompt106.replacingOccurrences(of: "'hop0 (", with: "'hop00 (")
        #expect(Askpass.reply(to: prefixed, hosts: [AskpassHost(alias: "hop0")]).reply == .answer("no"))
    }

    /// Through jump hosts each server's ssh asks about its own alias; each
    /// gets that host's pin, or "no" without one.
    @Test func eachHostOfARouteIsAnsweredWithItsOwnPin() {
        let hosts = [AskpassHost(alias: "hop0", pin: Self.pinned), AskpassHost(alias: "hop1")]
        let first = Askpass.reply(to: Self.firstPrompt106, hosts: hosts)
        #expect(first.reply == .answer(Self.pinned))
        let second = Askpass.reply(
            to: Self.firstPrompt106.replacingOccurrences(of: "'hop0 (", with: "'hop1 ("), hosts: hosts)
        #expect(second.reply == .answer("no"))
        #expect(second.presented?.alias == "hop1")
        let unknown = Askpass.reply(
            to: Self.firstPrompt106.replacingOccurrences(of: "'hop0 (", with: "'hop2 ("), hosts: hosts)
        #expect(unknown.reply == .answer("no"))
    }

    @Test func hostsRoundTripThroughTheirEnvironmentText() {
        let hosts = [AskpassHost(alias: "hop0", pin: Self.pinned), AskpassHost(alias: "hop12")]
        #expect(AskpassHost.encode(hosts) == "hop0=\(Self.pinned),hop12")
        #expect(AskpassHost.decode(AskpassHost.encode(hosts)) == hosts)
    }

    @Test(arguments: ["", "hop", "host0", "hop0,hop0", "hop0=SHA256:short", "../x", "hop0,", "hop1/..", "hop\u{0661}"])
    func hostTextThatCouldNameAnotherFileIsRefused(text: String) {
        #expect(AskpassHost.decode(text) == nil)
    }

    @Test func aHostKeyQuestionWithoutAFingerprintIsAnsweredNo() {
        let prompt = Self.firstPrompt106.replacingOccurrences(of: Self.presented, with: "MD5:aa:bb")
        #expect(Askpass.reply(to: prompt, hosts: [AskpassHost(alias: "hop0")]).reply == .answer("no"))
    }

    /// Any other yes/no question, such as the one ssh asks before it adds a
    /// key whose host has another key on record.
    @Test func anotherConfirmationIsAnsweredNo() {
        let prompt = "Warning: the ECDSA host key for 'hop0' differs from the key for the IP address\n"
            + "Are you sure you want to continue connecting (yes/no)? "
        #expect(Askpass.reply(to: prompt, hosts: [AskpassHost(alias: "hop0")]).reply == .answer("no"))
    }

    @Test(arguments: [
        "Enter passphrase for key '/tmp/id': ", "berry@127.0.0.1's password: ", "(berry@host) Password: ", "",
    ])
    func aSecretPromptGetsNoAnswerAtAll(prompt: String) {
        let result = Askpass.reply(to: prompt, hosts: [AskpassHost(alias: "hop0")])
        #expect(result.reply == .refuse)
        #expect(result.presented == nil)
    }
}
