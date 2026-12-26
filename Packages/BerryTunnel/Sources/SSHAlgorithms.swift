import Foundation
import NIOConcurrencyHelpers
import NIOCore

/// What protects the connection to one server of a route.
public struct SSHServerAlgorithms: Sendable, Equatable {
    /// The server's address, as `host:port`.
    public var server: String
    public var keyExchange: String
    /// From this Mac to the server. Both directions are the same wherever the
    /// two sides list their ciphers in one order for both.
    public var cipher: String
    public var hostKeyType: String

    public init(server: String, keyExchange: String, cipher: String, hostKeyType: String) {
        self.server = server
        self.keyExchange = keyExchange
        self.cipher = cipher
        self.hostKeyType = hostKeyType
    }
}

extension SSHServerAlgorithms {
    /// The name lists of one side's SSH_MSG_KEXINIT that are of interest (RFC
    /// 4253 section 7.1).
    struct Offer: Equatable {
        var keyExchange: [Substring]
        var hostKey: [Substring]
        var cipher: [Substring]

        /// The payload of a packet, nil for any other message.
        init?(payload: some Collection<UInt8>) {
            var rest = payload.dropFirst(17)
            guard payload.first == 20 else { return nil }
            func names() -> [Substring]? {
                guard rest.count >= 4 else { return nil }
                let length = rest.prefix(4).reduce(0) { $0 << 8 | Int($1) }
                rest = rest.dropFirst(4)
                guard rest.count >= length else { return nil }
                defer { rest = rest.dropFirst(length) }
                return String(decoding: rest.prefix(length), as: UTF8.self).split(separator: ",")
            }
            guard let keyExchange = names(), let hostKey = names(), let cipher = names() else { return nil }
            (self.keyExchange, self.hostKey, self.cipher) = (keyExchange, hostKey, cipher)
        }
    }

    /// What the two offers come to: of each list, the first name of the
    /// client's that the server has too (RFC 4253 section 7.1).
    init?(server: String, client: Offer, answer: Offer) {
        func first(_ list: KeyPath<Offer, [Substring]>) -> String? {
            client[keyPath: list].first(where: answer[keyPath: list].contains).map(String.init)
        }
        guard let keyExchange = first(\.keyExchange), let hostKey = first(\.hostKey), let cipher = first(\.cipher)
        else { return nil }
        self.init(server: server, keyExchange: keyExchange, cipher: cipher, hostKeyType: hostKey)
    }

    // MARK: The system ssh

    /// The option that has ssh name what it chose, at any `LogLevel`:
    /// "debug1: kex.c:choose_kex():906 (bin=/usr/bin/ssh, pid=1): kex:
    /// algorithm: curve25519-sha256" (OpenSSH 10.6p1).
    static let logOption = "LogVerbose \"kex.c:*choose*:*\""

    /// Whether `line` of ssh's standard error is there because of
    /// `logOption`.
    static func isLog(_ line: Substring) -> Bool {
        guard line.hasPrefix("debug"), let colon = line.firstIndex(of: ":") else { return false }
        return line[colon...].hasPrefix(": kex.c:")
    }

    /// What ssh itself said on its standard error. It ends its lines with a
    /// carriage return and a line feed, which Swift reads as one character
    /// that is not "\n".
    static func withoutLog(_ standardError: String) -> String {
        standardError.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            .filter { !isLog($0) }.joined(separator: "\n")
    }

    /// Reads what ssh logged, one key exchange after the other: ssh reaches a
    /// server through the one before it, so they come in the order of the
    /// route. Empty unless there is one for each of `servers`.
    static func read(log: String, servers: [String]) -> [SSHServerAlgorithms] {
        var found: [SSHServerAlgorithms] = []
        for line in log.split(whereSeparator: \.isNewline) where isLog(line) {
            guard let start = line.range(of: "): kex: ")?.upperBound else { continue }
            let text = line[start...]
            func value(_ label: String) -> String? {
                guard text.hasPrefix(label) else { return nil }
                return text.dropFirst(label.count).split(separator: " ").first.map(String.init)
            }
            if let keyExchange = value("algorithm: ") {
                guard found.count < servers.count else { break }
                found.append(SSHServerAlgorithms(
                    server: servers[found.count], keyExchange: keyExchange, cipher: "", hostKeyType: ""))
            } else if let last = found.indices.last {
                if let hostKey = value("host key algorithm: ") { found[last].hostKeyType = hostKey }
                if let cipher = value("client->server cipher: ") { found[last].cipher = cipher }
            }
        }
        let isComplete = found.count == servers.count && found.allSatisfy { !$0.cipher.isEmpty && !$0.hostKeyType.isEmpty }
        return isComplete ? found : []
    }
}

/// Reads what the two sides offer from their first packets, which are not
/// encrypted, and leaves the pipeline. SwiftNIO SSH 0.15.5 does not say what
/// it negotiated. It only looks: every byte passes on unchanged.
final class SSHOfferReader: ChannelDuplexHandler, RemovableChannelHandler {
    typealias InboundIn = ByteBuffer
    typealias InboundOut = ByteBuffer
    typealias OutboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    /// More than any KEXINIT needs. A side that sends more before it is not
    /// waited for.
    private static let limit = 64 * 1024

    private struct Side {
        var bytes: [UInt8] = []
        var offer: SSHServerAlgorithms.Offer?
        var isDone = false

        mutating func take(_ buffer: ByteBuffer) {
            guard !isDone else { return }
            bytes += buffer.readableBytesView
            // Lines before the identification line are allowed (RFC 4253
            // section 4.2). The packet after it is the KEXINIT.
            guard let start = SSHOfferReader.packetStart(in: bytes) else { return giveUpIfLong() }
            let packet = bytes[start...]
            guard packet.count >= 5 else { return }
            let length = packet.prefix(4).reduce(0) { $0 << 8 | Int($1) }
            guard length <= SSHOfferReader.limit else { return finish(nil) }
            guard packet.count >= 4 + length else { return }
            finish(SSHServerAlgorithms.Offer(payload: packet.dropFirst(5).prefix(max(0, length - 1))))
        }

        private mutating func giveUpIfLong() { if bytes.count > SSHOfferReader.limit { finish(nil) } }

        private mutating func finish(_ offer: SSHServerAlgorithms.Offer?) {
            self.offer = offer
            isDone = true
            bytes = []
        }
    }

    private var client = Side()
    private var server = Side()
    private let address: String
    private let found: NIOLockedValueBox<SSHServerAlgorithms?>

    init(address: String, found: NIOLockedValueBox<SSHServerAlgorithms?>) {
        self.address = address
        self.found = found
    }

    private static func packetStart(in bytes: [UInt8]) -> Int? {
        var line = 0
        while let end = bytes[line...].firstIndex(of: UInt8(ascii: "\n")) {
            if bytes[line...].starts(with: Array("SSH-".utf8)) { return end + 1 }
            line = end + 1
        }
        return nil
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        server.take(unwrapInboundIn(data))
        context.fireChannelRead(data)
        leaveIfDone(context)
    }

    func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        client.take(unwrapOutboundIn(data))
        context.write(data, promise: promise)
        leaveIfDone(context)
    }

    private func leaveIfDone(_ context: ChannelHandlerContext) {
        guard client.isDone, server.isDone else { return }
        if let client = client.offer, let server = server.offer {
            found.withLockedValue { $0 = SSHServerAlgorithms(server: address, client: client, answer: server) }
        }
        context.pipeline.syncOperations.removeHandler(context: context, promise: nil)
    }
}
