import BerryCore
import BerryTunnel
import SwiftUI

/// What the settings have to say about a certificate and the private key it
/// is to go with.
struct SSHCertificateReview: Equatable, Sendable {
    /// The files, with the bookmarks through which a sandboxed app reads
    /// them.
    struct Files: Equatable, Sendable {
        var path: String
        var bookmark: Data?
        var keyPath: String
        var keyBookmark: Data?
    }

    private(set) var path = ""
    private(set) var certificate: SSHCertificate?
    /// Why it can never be signed in with, which keeps the settings from
    /// being saved.
    private(set) var refusal: String?
    /// Why it does not work now.
    private(set) var warning: String?
    /// The certificate next to the key, where none is chosen.
    private(set) var suggestion: String?

    init() {}

    /// Reads the files. They can be on a slow volume.
    init(reading files: Files, now: Date = Date()) {
        let scopes = [files.bookmark, files.keyBookmark].compactMap { bookmark in
            bookmark.flatMap { try? FileBookmark.resolve($0) }?.startAccess()
        }
        defer { withExtendedLifetime(scopes) {} }
        path = files.path
        guard !path.isEmpty else {
            let usual = SSHCertificate.usualPath(forKeyAt: files.keyPath)
            if !files.keyPath.isEmpty, (try? SSHCertificate.read(atPath: usual)) != nil { suggestion = usual }
            return
        }
        do {
            let read = try SSHCertificate.read(atPath: path)
            certificate = read
            var problem = read.problem(at: now)
            if problem != .forHosts, !files.keyPath.isEmpty, read.belongs(toKeyAt: files.keyPath) == false {
                problem = .otherKey
            }
            if let problem { note(problem) }
        } catch {
            note(error as? SSHCertificateProblem ?? .missing)
        }
    }

    /// The certificate the SSH config file has for the key of `server`, nil
    /// when there is none.
    init?(of server: SSHConfigRoute.Server) {
        let reviews = server.certificatePaths.map { path in
            SSHCertificateReview(reading: Files(path: path, keyPath: server.keyPath ?? ""))
        }
        guard let chosen = reviews.first(where: { $0.refusal == nil }) ?? reviews.first else { return nil }
        self = chosen
    }

    private mutating func note(_ problem: SSHCertificateProblem) {
        switch problem {
        case .missing:
            warning = L("There is no file at this path. BerryDB does not sign in with the private key alone.")
        case .unreadable(let reason):
            warning = L("The certificate cannot be read: \(reason)")
        case .expired(let date):
            warning = L("The certificate expired on \(SSHCertificate.text(for: date)). BerryDB reads the file again for each connection.")
        case .notYetValid(let date):
            warning = L("The certificate is not valid before \(SSHCertificate.text(for: date)).")
        case .notACertificate:
            refusal = L("This file is not an OpenSSH certificate for an Ed25519, ECDSA or RSA key.")
        case .forHosts:
            refusal = L("This is the certificate of a server, which shows that the server is the right one. Choose the certificate that was made for you.")
        case .otherKey:
            refusal = L("This certificate belongs to another private key.")
        }
    }

    /// A server can be set up to accept other names, so this is no refusal.
    func userNameWarning(for username: String) -> String? {
        guard let certificate, refusal == nil, !username.isEmpty, !certificate.userNames.contains(username) else {
            return nil
        }
        return L("The certificate is not made for the user name \(username). The server may refuse it.")
    }

    struct Row: Identifiable, Equatable {
        let name: String
        let value: String
        var id: String { name }
    }

    var rows: [Row] {
        guard let certificate else { return [] }
        let names = certificate.userNames.isEmpty ? L("None") : certificate.userNames.joined(separator: ", ")
        let end = certificate.validUntil.map { SSHCertificate.text(for: $0) } ?? L("Never")
        return [
            Row(name: L("Certificate identity"), value: certificate.identity),
            Row(name: L("User names"), value: names),
            Row(name: L("Signed by"), value: certificate.authority),
            Row(name: L("Expires"), value: end),
        ]
    }
}

/// Chooses the certificate that goes with a private key and shows what it
/// says.
struct SSHCertificateField: View {
    @Binding var path: String
    /// `SSHCertificateReview.refusal` of what is chosen.
    @Binding var refusal: String?
    let files: SSHCertificateReview.Files
    let username: String
    let chooseLabel: String
    let onPick: (URL) -> Void
    @State private var review = SSHCertificateReview()

    var body: some View {
        HStack {
            TextField(L("Certificate (optional)"), text: $path)
                .truncationMode(.middle)
            Button(L("Choose…"), action: pick)
                .accessibilityLabel(chooseLabel)
        }
        .task(id: files) {
            let files = files
            let review = await Task.detached { SSHCertificateReview(reading: files) }.value
            guard !Task.isCancelled else { return }
            self.review = review
            refusal = review.refusal
        }
        if let suggestion = review.suggestion {
            let name = (suggestion as NSString).lastPathComponent
            HStack {
                Text(L("A certificate lies next to the key: \(name)"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button(L("Use")) { onPick(URL(fileURLWithPath: (suggestion as NSString).expandingTildeInPath)) }
                    .accessibilityLabel(L("Use the certificate next to the key"))
            }
        }
        SSHCertificateDetails(review: review, username: username)
    }

    @MainActor
    private func pick() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        if !files.keyPath.isEmpty {
            let key = (files.keyPath as NSString).expandingTildeInPath
            panel.directoryURL = URL(fileURLWithPath: key).deletingLastPathComponent()
        }
        if panel.runModal() == .OK, let url = panel.url { onPick(url) }
    }
}

/// The certificate that goes with the key the SSH config file names.
struct SSHConfigCertificate: View {
    let server: SSHConfigRoute.Server
    @State private var review: SSHCertificateReview?

    var body: some View {
        Group {
            LabeledContent(L("Certificate")) {
                Text(verbatim: review?.path ?? server.certificatePaths.first ?? "")
                    .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
            }
            .task(id: server) {
                let server = server
                let found = await Task.detached { SSHCertificateReview(of: server) }.value
                if !Task.isCancelled { review = found }
            }
            if let review { SSHCertificateDetails(review: review, username: server.username) }
        }
    }
}

struct SSHCertificateDetails: View {
    let review: SSHCertificateReview
    let username: String

    var body: some View {
        ForEach(review.rows) { row in
            LabeledContent(row.name) {
                Text(verbatim: row.value).lineLimit(2).truncationMode(.middle).textSelection(.enabled)
            }
        }
        if let refusal = review.refusal { note(refusal, .red) }
        if let warning = review.warning { note(warning, .orange) }
        if let warning = review.userNameWarning(for: username) { note(warning, .orange) }
    }

    private func note(_ text: String, _ color: Color) -> some View {
        Label {
            Text(verbatim: text).fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: "exclamationmark.triangle").foregroundStyle(color)
        }
        .font(.caption)
        .textSelection(.enabled)
    }
}
