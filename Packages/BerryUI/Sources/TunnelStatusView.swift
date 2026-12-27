import BerryCore
import BerryTunnel
import SwiftUI

/// What the window says about the SSH connection. Pure, so that the texts can
/// be tested without a tunnel.
struct TunnelNotice: Equatable {
    var title: String
    var detail: String
    /// The next try, for a detail that counts down to it.
    var nextTry: ContinuousClock.Instant?
    var isBusy = false
    var isWarning = true
    var canStop = false
    /// The title of the button that tries at once, nil without one.
    var tryTitle: String?
    var canDismiss = false

    /// Nil when there is nothing to say. `question` is what the person is
    /// asked when they reconnect.
    init?(state: TunnelWatch.State, loss: SessionLoss, question: SSHHostKeyQuestion? = nil) {
        let lost = Self.text(for: loss)
        switch state {
        case .connected:
            guard !loss.isNothing else { return nil }
            title = L("Reconnected")
            detail = lost
            canDismiss = true
        case .reopening:
            title = L("Reconnecting…")
            detail = Self.joined(L("The SSH connection is back. Connecting to the database."), lost)
            isBusy = true
            isWarning = false
        case .failed(let message):
            title = L("Database Not Connected")
            detail = Self.joined(message, lost)
            tryTitle = L("Reconnect")
        case .down(let status):
            let cause = Self.cause(of: status, question: question)
            switch status.phase {
            case .connected, .connecting:
                title = L("Reconnecting…")
                isBusy = true
                canStop = true
            case .waiting(let until):
                title = L("SSH Connection Lost")
                nextTry = until
                tryTitle = L("Try Now")
                canStop = true
            case .noNetwork:
                title = L("No Network")
                detail = Self.joined(L("BerryDB reconnects as soon as the Mac is online."), lost)
                tryTitle = L("Try Now")
                return
            case .stopped(.unanswered):
                title = L("SSH Connection Lost")
                detail = Self.joined(L("The SSH server has not answered for ten minutes, so BerryDB stopped trying. It tries again when the Mac wakes or changes networks."), cause, lost)
                tryTitle = L("Reconnect")
                return
            case .stopped(.byPerson), .stopped(.refused):
                title = L("SSH Connection Lost")
                tryTitle = L("Reconnect")
            }
            detail = Self.joined(cause, lost)
        }
    }

    private static func joined(_ parts: String...) -> String { joined(parts) }

    private static func joined(_ parts: [String]) -> String { parts.filter { !$0.isEmpty }.joined(separator: " ") }

    /// The error of a server without a trusted key is written for a coding
    /// agent, which has to send the person to a window.
    private static func cause(of status: SSHTunnelStatus, question: SSHHostKeyQuestion?) -> String {
        if let question, question.trusted == nil {
            return L("The SSH server \(question.server) is not on the list of those you trust. Choose Reconnect to look at its key.")
        }
        guard let problem = status.problem else { return "" }
        return text(for: problem)
    }

    static func text(for problem: SSHTunnelProblem) -> String {
        switch problem {
        case .ended(.keepAliveUnanswered): L("The SSH server stopped answering.")
        case .ended(.connectionClosed): L("The SSH server or the network closed the connection.")
        case .failed(let message): message
        }
    }

    /// Empty when nothing was lost.
    static func text(for loss: SessionLoss) -> String {
        var parts: [String] = []
        if loss.commitUnanswered {
            parts.append(L("The connection was lost while a transaction was being committed, so it is not known whether it was saved. Check the data before you run it again."))
        }
        if loss.hadTransaction {
            parts.append(L("The open transaction is gone. What it had not committed was not saved."))
        }
        if loss.databaseInDoubt {
            parts.append(L("A statement that can change the current database got no answer. Check which database is the current one."))
        }
        if !loss.settings.isEmpty {
            let names = loss.settings.formatted(.list(type: .and))
            parts.append(L("These settings were not restored: \(names). Set them again if you need them."))
        }
        if loss.hadOtherState {
            parts.append(L("Temporary tables, prepared statements, locks and other state of the old connection are gone."))
        }
        return joined(parts)
    }

    /// The whole seconds until `nextTry`, at least one.
    func secondsLeft(at now: ContinuousClock.Instant = .now) -> Int {
        guard let nextTry else { return 0 }
        return max(1, Int((nextTry - now).components.seconds) + 1)
    }
}

/// The notice across the top of a window while the SSH connection is down, and
/// after it came back without everything the session had.
struct TunnelBanner: View {
    let notice: TunnelNotice
    let tryNow: () -> Void
    let stop: () -> Void
    let dismiss: () -> Void
    /// The title VoiceOver has said. Each try would say the same again.
    @State private var announced = ""
    @State private var scroller = PageScroller()

    /// Six lines, and the upper half of the next one as a sign of more.
    private static let detailLimit: CGFloat = 98

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                if notice.isBusy {
                    ProgressView().controlSize(.small).accessibilityHidden(true)
                } else {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: notice.title).fontWeight(.semibold)
                    if !notice.detail.isEmpty {
                        // A server's own message can be long, and what was
                        // lost stands behind it.
                        ViewThatFits(in: .vertical) {
                            detail
                            ScrollView { detail.frame(maxWidth: .infinity, alignment: .leading) }
                                .scrollIndicatorsFlash(onAppear: true)
                                .scrolledByKeys(scroller)
                        }
                        .frame(maxHeight: Self.detailLimit)
                        .fixedSize(horizontal: false, vertical: true)
                    }
                    if notice.nextTry != nil {
                        TimelineView(.periodic(from: .now, by: 1)) { _ in
                            Text(L("Next try in \(notice.secondsLeft()) s"))
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                    }
                }
                Spacer(minLength: 8)
                if notice.canStop { Button(L("Stop"), action: stop) }
                if let title = notice.tryTitle { Button(title, action: tryNow) }
                if notice.canDismiss { Button(L("Dismiss"), action: dismiss) }
            }
            .font(.callout)
            .controlSize(.small)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(notice.isWarning ? AnyShapeStyle(Color.orange.opacity(0.12)) : AnyShapeStyle(.bar))
            Divider()
        }
        .onChange(of: notice.title, initial: true) {
            guard !notice.isBusy, notice.title != announced else { return }
            announced = notice.title
            NSAccessibility.announce(notice.title + ". " + notice.detail)
        }
    }

    private var detail: some View {
        Text(verbatim: notice.detail)
            .foregroundStyle(.secondary)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
    }
}

extension View {
    /// Shows how the SSH connection of `watch` is doing while there is
    /// something to say about it. One for each window, which `tryNow` names
    /// as the place for the questions.
    func tunnelBanner(_ watch: TunnelWatch?, tryNow: @escaping @MainActor () -> Void) -> some View {
        safeAreaInset(edge: .top, spacing: 0) {
            if let watch, let notice = TunnelNotice(state: watch.state, loss: watch.loss, question: watch.question) {
                TunnelBanner(notice: notice, tryNow: tryNow, stop: watch.stop, dismiss: watch.dismissLoss)
            }
        }
    }
}

/// The small mark in the header that says how the SSH connection is doing. A
/// click shows what protects it.
struct TunnelMark: View {
    let state: TunnelWatch.State
    /// Read when the popover opens, since they change with each sign-in.
    var servers: () -> [SSHServerAlgorithms] = { [] }
    var certificates: () -> [SSHCertificateInUse] = { [] }
    @State private var isOpen = false

    static func text(for state: TunnelWatch.State, certificates: [SSHCertificateInUse], at now: Date) -> String {
        switch state {
        case .connected:
            let isExpired = certificates.contains { $0.certificate.problem(at: now) != nil }
            return isExpired ? L("SSH: connected, certificate expired") : L("SSH: connected")
        case .down(let status):
            if case .stopped = status.phase { return L("SSH: stopped") }
            return L("SSH: reconnecting")
        case .reopening:
            return L("SSH: reconnecting")
        case .failed:
            return L("SSH: connected, database not connected")
        }
    }

    var body: some View {
        // A certificate can expire while nothing else changes.
        TimelineView(.periodic(from: .now, by: 60)) { _ in
            mark(Self.text(for: state, certificates: certificates(), at: Date()))
        }
    }

    private func mark(_ text: String) -> some View {
        Button { isOpen = true } label: {
            Label {
                Text(verbatim: "SSH")
            } icon: {
                Image(systemName: state == .connected ? "lock.fill" : "lock.slash")
            }
            .font(.caption)
            .foregroundStyle(state == .connected ? AnyShapeStyle(.secondary) : AnyShapeStyle(.orange))
        }
        .buttonStyle(.plain)
        .help(text)
        .accessibilityLabel(text)
        .popover(isPresented: $isOpen, arrowEdge: .bottom) {
            SSHStatusDetail(status: text, servers: servers(), certificates: certificates())
        }
    }
}

/// What protects the connection to each SSH server of the route.
struct SSHStatusDetail: View {
    let status: String
    let servers: [SSHServerAlgorithms]
    var certificates: [SSHCertificateInUse] = []

    /// Until when the certificate counts, and what its end means for the
    /// open connection.
    static func note(on used: SSHCertificateInUse, at now: Date = Date()) -> String {
        guard let end = used.certificate.validUntil else {
            return L("\(used.server): the certificate does not expire.")
        }
        let date = SSHCertificate.text(for: end)
        guard now >= end else { return L("\(used.server): the certificate is valid until \(date).") }
        return L("\(used.server): the certificate expired on \(date). This connection stays open. The next sign-in needs a new certificate.")
    }

    /// One block for each server, as it is copied.
    static func text(_ servers: [SSHServerAlgorithms]) -> String {
        let blocks: [String] = servers.map { server in
            let exchange: String = L("Key exchange:"), cipher: String = L("Cipher:"), key: String = L("Host key:")
            let lines: [String] = [
                server.server, "\(exchange) \(server.keyExchange)", "\(cipher) \(server.cipher)", "\(key) \(server.hostKeyType)",
            ]
            return lines.joined(separator: "\n")
        }
        return blocks.joined(separator: "\n\n")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: status).font(.headline)
            if servers.isEmpty {
                Text(L("The algorithms are shown while the SSH connection is up."))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text(verbatim: Self.text(servers))
                    .font(.callout)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                Button(L("Copy")) { NSPasteboard.general.copyText(Self.text(servers)) }
            }
            ForEach(certificates, id: \.server) { used in
                Text(verbatim: Self.note(on: used))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14)
        .frame(width: 340, alignment: .leading)
    }
}
