import BerryKeyValueKit
import Foundation
import NIOCore
import Valkey

/// One command as its arguments, each sent as the bytes it is. The commands
/// valkey-swift declares take field names as text and decode names in replies
/// as text (1.4.0), which changes the ones that are not UTF-8.
@available(macOS 15, *)
struct RedisCommand: ValkeyCommand {
    private struct Argument: RESPRenderable, Hashable {
        let data: Data
        var respEntries: Int { 1 }
        func encode(into commandEncoder: inout ValkeyCommandEncoder) { data.encode(into: &commandEncoder) }
    }

    static var name: String { "COMMAND" }

    private let arguments: [Argument]
    /// Which of the client's two time limits applies.
    let isBlocking: Bool
    var keysAffected: [ValkeyKey] { [] }

    init(_ arguments: [KeyValueBytes], isBlocking: Bool = false) {
        self.arguments = arguments.map { Argument(data: $0.data) }
        self.isBlocking = isBlocking
    }

    func encode(into commandEncoder: inout ValkeyCommandEncoder) {
        commandEncoder.encodeArray(arguments)
    }
}

@available(macOS 15, *)
extension KeyValueReply {
    init(_ token: RESPToken) {
        switch token.value {
        case .simpleString(let text), .bigNumber(let text): self = .status(String(buffer: text))
        case .simpleError(let text), .bulkError(let text): self = .error(String(buffer: text))
        case .bulkString(let bytes): self = .bytes(KeyValueBytes(Data(bytes.readableBytesView)))
        // The format, such as `txt`, and a colon come before the text:
        // https://github.com/redis/redis-specifications/blob/master/protocol/RESP3.md
        case .verbatimString(let bytes): self = .bytes(KeyValueBytes(Data(bytes.readableBytesView.dropFirst(4))))
        case .number(let number): self = .integer(number)
        case .double(let number): self = .double(number)
        case .boolean(let flag): self = .bool(flag)
        case .null: self = .null
        case .array(let items), .push(let items): self = .list(items.map(KeyValueReply.init))
        case .set(let items): self = .set(items.map(KeyValueReply.init))
        case .map(let pairs), .attribute(let pairs):
            self = .map(pairs.map { Pair(key: KeyValueReply($0.key), value: KeyValueReply($0.value)) })
        }
    }
}

/// What went wrong, in the server's words where there are any: the error type
/// of valkey-swift is no `LocalizedError` (1.4.0), so its
/// `localizedDescription` says only "error 1".
@available(macOS 15, *)
func readable(_ error: any Error) -> any Error {
    guard let error = error as? ValkeyClientError else { return error }
    switch error.errorCode {
    case .commandError: return KeyValueServerError(message: error.message ?? "\(error.errorCode)")
    case .cancelled: return CancellationError()
    case .timeout: return KeyValueConnectionError.noAnswer
    case .connectionClosed, .connectionClosing, .connectionClosedDueToCancellation, .clientIsShutDown,
         .connectionCreationCircuitBreakerTripped:
        return KeyValueConnectionError.lost
    default: return KeyValueServerError(message: [error.errorCode.description, error.message].compactMap { $0 }.joined(separator: " "))
    }
}
