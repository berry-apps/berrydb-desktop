import Foundation

/// Splits a typed line into arguments by the rules of `redis-cli`:
/// https://redis.io/docs/latest/develop/tools/cli/#string-quoting-and-escaping
public enum KeyValueCommandLine {
    public enum Failure: Error, Equatable {
        case unclosedQuote
        /// Something stands right behind a closing quote.
        case textAfterQuote
    }

    public static func arguments(of line: String) throws(Failure) -> [KeyValueBytes] {
        let bytes = Array(line.utf8)
        var result: [KeyValueBytes] = []
        var index = 0
        while true {
            while index < bytes.count, isSpace(bytes[index]) { index += 1 }
            guard index < bytes.count else { return result }
            var argument = Data()
            while index < bytes.count, !isSpace(bytes[index]) {
                let byte = bytes[index]
                index += 1
                guard byte == UInt8(ascii: "\"") || byte == UInt8(ascii: "'") else {
                    argument.append(byte)
                    continue
                }
                index = try quoted(by: byte, in: bytes, from: index, into: &argument)
                guard index == bytes.count || isSpace(bytes[index]) else { throw .textAfterQuote }
            }
            result.append(KeyValueBytes(argument))
        }
    }

    /// The place behind the closing quote.
    private static func quoted(by quote: UInt8, in bytes: [UInt8], from start: Int, into argument: inout Data) throws(Failure) -> Int {
        var index = start
        while index < bytes.count {
            let byte = bytes[index]
            index += 1
            if byte == quote { return index }
            guard byte == UInt8(ascii: "\\"), index < bytes.count else {
                argument.append(byte)
                continue
            }
            let escaped = bytes[index]
            index += 1
            guard quote == UInt8(ascii: "\"") else {
                // Only the quote itself is escaped between single quotes.
                if escaped != quote { argument.append(byte) }
                argument.append(escaped)
                continue
            }
            if escaped == UInt8(ascii: "x"), index + 1 < bytes.count,
               let high = digit(bytes[index]), let low = digit(bytes[index + 1]) {
                argument.append(high << 4 | low)
                index += 2
                continue
            }
            switch escaped {
            case UInt8(ascii: "n"): argument.append(0x0A)
            case UInt8(ascii: "r"): argument.append(0x0D)
            case UInt8(ascii: "t"): argument.append(0x09)
            case UInt8(ascii: "b"): argument.append(0x08)
            case UInt8(ascii: "a"): argument.append(0x07)
            default: argument.append(escaped)
            }
        }
        throw .unclosedQuote
    }

    private static func digit(_ byte: UInt8) -> UInt8? {
        Character(Unicode.Scalar(byte)).hexDigitValue.map(UInt8.init)
    }

    private static func isSpace(_ byte: UInt8) -> Bool { byte == 0x20 || (0x09...0x0D).contains(byte) }
}
