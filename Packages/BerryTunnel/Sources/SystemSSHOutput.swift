import Foundation

/// What ssh printed on its standard error, with the words of a server kept
/// apart from its own.
///
/// At `LogLevel ERROR` ssh passes on text of a server in the lines below,
/// after which it exits (packet.c and sshconnect2.c of OpenSSH 10.6p1):
/// - "Received disconnect from 10.0.0.2 port 22:2: <text>";
/// - "berry@10.0.0.2: Permission denied (<methods>).";
/// - "Unable to negotiate with 10.0.0.2 port 22: no matching cipher found.
///   Their offer: <names>".
/// ssh escapes what it logs, but not line breaks (`VIS_SAFE` in vis(3)). What
/// follows the first of these lines can be the server's too, so nothing is
/// read from it.
struct SystemSSHOutput: Equatable {
    /// The message a server ended the connection with (RFC 4253, section
    /// 11.1).
    struct Goodbye: Equatable {
        /// The server's address as ssh knows it: "UNKNOWN" for one behind a
        /// jump host, whose connection is a pipe.
        let address: String
        /// The rest of its line and `further` ones, which the server chose the
        /// breaks of.
        let text: String

        init?(line: Substring, further: ArraySlice<Substring>) {
            let start = "Received disconnect from "
            guard line.hasPrefix(start) else { return nil }
            let rest = line.dropFirst(start.count)
            address = String(rest.prefix { $0 != " " })
            // "<address> port <number>:<reason code>: <text>"
            let parts = rest.split(separator: ": ", maxSplits: 1, omittingEmptySubsequences: false)
            text = ([parts.count == 2 ? parts[1] : ""] + further).joined(separator: "\n")
        }
    }

    /// The lines that ssh itself wrote, without what
    /// `SSHServerAlgorithms.logOption` adds. Of the methods of a refused
    /// sign-in only those that can be names are left.
    let own: String
    let goodbye: Goodbye?

    init(_ standardError: String) {
        var own: [String] = []
        var goodbye: Goodbye?
        let lines = SSHServerAlgorithms.withoutLog(standardError)
            .split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        for (index, line) in lines.enumerated() {
            // ssh itself goes on with "Disconnected from 10.0.0.2 port 22".
            let further = lines[(index + 1)...].prefix { !$0.hasPrefix("Disconnected from ") }
            goodbye = Goodbye(line: line, further: further)
            if goodbye != nil { break }
            if let refusal = Self.refusal(line) {
                own.append(refusal)
                break
            }
            own.append(String(line))
            if line.hasPrefix("Unable to negotiate with ") { break }
        }
        self.own = own.joined(separator: "\n")
        self.goodbye = goodbye
    }

    /// Whether ssh printed nothing.
    var isEmpty: Bool { goodbye == nil && own.allSatisfy(\.isWhitespace) }

    private static let refusalStart = ": Permission denied ("

    /// Whether a server refused the sign-in.
    var saysPermissionDenied: Bool { own.contains(Self.refusalStart) }

    private static func refusal(_ line: Substring) -> String? {
        guard let start = line.range(of: refusalStart) else { return nil }
        let names = methods(in: line).joined(separator: ",")
        return "\(line[..<start.upperBound])\(names))."
    }

    /// The methods that `line` says a server had left when it did not let ssh
    /// in: "berry@10.0.0.2: Permission denied (publickey,password)."
    static func methods(in line: Substring) -> [Substring] {
        guard let start = line.range(of: refusalStart) else { return [] }
        let names = line[start.upperBound...].prefix { $0 != ")" }.split(separator: ",")
        return Array(names.filter(SSHNegotiationFailure.isName).prefix(10))
    }
}
