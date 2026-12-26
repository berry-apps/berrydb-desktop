import AppKit
import BerryCore
import BerryDriverKit
import BerryTunnel
import SwiftUI
import Testing

@testable import BerryUI

@MainActor
@Suite("SSH connection notice")
struct TunnelNoticeTests {
    private static let ended = SSHTunnelProblem.ended(.connectionClosed)
    private static let refused = SSHTunnelProblem.failed("SSH: the server refused the sign-in")

    /// Everything that can be lost, with `count` settings at the end.
    private static func everything(settings count: Int = 12) -> SessionLoss {
        SessionLoss(
            hadTransaction: true, settings: (1...count).map { "setting_number_\($0)" }, hadOtherState: true,
            commitUnanswered: true, databaseInDoubt: true
        )
    }

    private func down(_ phase: SSHTunnelStatus.Phase, _ problem: SSHTunnelProblem? = ended) -> TunnelWatch.State {
        .down(SSHTunnelStatus(phase: phase, problem: problem))
    }

    @Test func aConnectionThatLostNothingSaysNothing() {
        #expect(TunnelNotice(state: .connected, loss: SessionLoss()) == nil)
    }

    @Test func whatWasLostIsNamed() throws {
        let loss = SessionLoss(hadTransaction: true, settings: ["statement_timeout", "search_path"])
        let notice = try #require(TunnelNotice(state: .connected, loss: loss))
        #expect(notice.canDismiss)
        #expect(notice.detail.contains(L("The open transaction is gone. What it had not committed was not saved.")))
        #expect(notice.detail.contains("statement_timeout"))
        #expect(notice.detail.contains("search_path"))
        // Never "not saved" for a COMMIT without an answer.
        let unanswered = try #require(TunnelNotice(state: .connected, loss: SessionLoss(commitUnanswered: true)))
        #expect(unanswered.detail == L("The connection was lost while a transaction was being committed, so it is not known whether it was saved. Check the data before you run it again."))
        let inDoubt = try #require(TunnelNotice(state: .connected, loss: SessionLoss(databaseInDoubt: true)))
        #expect(!inDoubt.detail.isEmpty)
        let other = try #require(TunnelNotice(state: .connected, loss: SessionLoss(hadOtherState: true)))
        #expect(!other.detail.isEmpty)
        // One does not hide the other.
        let both = SessionLoss(settings: ["statement_timeout"], hadOtherState: true)
        let detail = try #require(TunnelNotice(state: .connected, loss: both)).detail
        #expect(detail.contains("statement_timeout"))
        #expect(detail.contains(other.detail))
    }

    /// The error itself sends a coding agent to a window of BerryDB, and the
    /// person is in one.
    @Test func aServerTakenOffTheListSaysWhatReconnectAsks() throws {
        let error = DriverError.sshHostKeyUnknown(
            host: "bastion.example", port: 22, keyType: "ED25519", fingerprint: "SHA256:one", listed: nil)
        let question = try #require(SSHHostKeyQuestion(error: error))
        let state = down(.stopped(.refused), .failed(error.localizedDescription))
        let notice = try #require(TunnelNotice(state: state, loss: SessionLoss(), question: question))
        #expect(notice.detail.contains("bastion.example:22"))
        #expect(!notice.detail.contains("SHA256:one"))
        #expect(notice.tryTitle != nil)
    }

    @Test func eachStateOffersWhatCanBeDoneInIt() throws {
        let nothing = SessionLoss()
        let next = ContinuousClock.now + .seconds(8)
        let waiting = try #require(TunnelNotice(state: down(.waiting(until: next)), loss: nothing))
        #expect(waiting.canStop && waiting.tryTitle != nil)
        #expect(waiting.secondsLeft(at: next - .seconds(8)) == 9)
        #expect(waiting.secondsLeft(at: next + .seconds(1)) == 1)
        let connecting = try #require(TunnelNotice(state: down(.connecting), loss: nothing))
        #expect(connecting.canStop && connecting.tryTitle == nil && connecting.isBusy)
        let offline = try #require(TunnelNotice(state: down(.noNetwork), loss: nothing))
        #expect(!offline.canStop && offline.tryTitle != nil)
        let stopped = try #require(TunnelNotice(state: down(.stopped(.refused), Self.refused), loss: nothing))
        #expect(stopped.detail == "SSH: the server refused the sign-in")
        #expect(!stopped.canStop && stopped.tryTitle != nil)
        let failed = try #require(TunnelNotice(state: .failed("no answer"), loss: nothing))
        #expect(failed.detail == "no answer" && failed.tryTitle != nil)
    }

    private static func scrollView(in view: NSView) -> NSScrollView? {
        (view as? NSScrollView) ?? view.subviews.lazy.compactMap { scrollView(in: $0) }.first
    }

    /// What was not restored stands at the end of the text.
    @Test func aLongNoticeScrollsAndDoesNotGrow() async throws {
        func banner(_ loss: SessionLoss) throws -> TunnelBanner {
            let notice = try #require(TunnelNotice(state: .connected, loss: loss))
            return TunnelBanner(notice: notice, tryNow: {}, stop: {}, dismiss: {})
        }
        func height(_ loss: SessionLoss) throws -> CGFloat {
            NSHostingController(rootView: try banner(loss)).sizeThatFits(in: CGSize(width: 480, height: 1_000)).height
        }
        let short = SessionLoss(hadTransaction: true)
        #expect(try height(short) < height(Self.everything()))
        #expect(try height(Self.everything()) == height(Self.everything(settings: 200)))

        for (loss, scrolls) in [(short, false), (Self.everything(), true)] {
            let shown = try banner(loss)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let content = NSHostingView(rootView: VStack(spacing: 0) {
                shown
                Spacer(minLength: 0)
            })
            window.contentView = content
            defer { window.contentView = nil }
            content.layoutSubtreeIfNeeded()
            guard scrolls else {
                #expect(Self.scrollView(in: content) == nil)
                continue
            }
            try await GridWindow.untilShown { (Self.scrollView(in: content)?.documentView?.frame.height ?? 0) > 0 }
            let scroll = try #require(Self.scrollView(in: content))
            let text = try #require(scroll.documentView)
            #expect(scroll.contentView.bounds.height < text.frame.height)
            // As high as the text is at this width, so that its end is there.
            let whole = NSAttributedString(
                string: shown.notice.detail, attributes: [.font: NSFont.preferredFont(forTextStyle: .callout)]
            )
            let room = CGSize(width: scroll.contentView.bounds.width, height: .greatestFiniteMagnitude)
            let needed = whole.boundingRect(with: room, options: [.usesLineFragmentOrigin, .usesFontLeading]).height
            #expect(text.frame.height > needed * 0.9)
        }
    }

    /// Every state at a wide and at a narrow size.
    @Test(.enabled(if: ViewSnapshot.folder != nil))
    func pictures() async throws {
        let lost = SessionLoss(hadTransaction: true, settings: ["statement_timeout", "search_path"])
        let states: [(String, TunnelWatch.State, SessionLoss)] = [
            ("waiting", down(.waiting(until: .now + .seconds(30))), SessionLoss()),
            ("connecting", down(.connecting), lost),
            ("no-network", down(.noNetwork), SessionLoss()),
            ("refused", down(.stopped(.refused), Self.refused), SessionLoss()),
            ("unanswered", down(.stopped(.unanswered)), lost),
            ("reopening", .reopening, SessionLoss()),
            ("database", .failed("The database system is starting up"), SessionLoss()),
            ("back", .connected, lost),
            ("commit", .connected, SessionLoss(commitUnanswered: true, databaseInDoubt: true)),
            ("everything", down(.stopped(.unanswered)), Self.everything()),
        ]
        for width in [900.0, 480.0] {
            let banners = VStack(spacing: 14) {
                ForEach(states, id: \.0) { _, state, loss in
                    VStack(alignment: .leading, spacing: 4) {
                        TunnelMark(state: state).padding(.leading, 12)
                        if let notice = TunnelNotice(state: state, loss: loss) {
                            TunnelBanner(notice: notice, tryNow: {}, stop: {}, dismiss: {})
                        }
                    }
                }
            }
            try await ViewSnapshot.write(
                "tunnel-\(Int(width))", size: CGSize(width: width, height: width > 600 ? 900 : 1_240), banners)
        }
    }
}
