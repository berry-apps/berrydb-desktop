import Foundation

/// Checks a JSON text and lays it out again. Only the white space between the
/// tokens changes, so a number keeps every digit it is written with, and
/// repeated keys and their order stay, all of which a parsed document loses.
/// The grammar is that of https://www.rfc-editor.org/rfc/rfc8259.
public enum JSONText {
    public struct Problem: Error, Equatable, Sendable {
        public enum Reason: Equatable, Sendable, CaseIterable {
            case noValue, noComma, noColon, noKey, commaAtEnd, badWord, badNumber, badEscape, controlCharacter
            case unclosedString, unclosedArray, unclosedObject, textAfterEnd
        }

        public let reason: Reason
        /// Counted from 1, the column in characters.
        public let line: Int
        public let column: Int
        /// Where it is in UTF-16 code units, as a text view counts.
        public let offset: Int
    }

    public enum Layout: Sendable {
        /// One entry per line, two spaces per level.
        case indented
        case compact
    }

    /// Deeper documents are not laid out: their indentation alone grows with
    /// the square of the depth.
    static let maxDepth = 500

    /// What is wrong with `text`; nil for a valid document.
    public static func problem(in text: String) -> Problem? {
        var text = text
        return text.withUTF8 { bytes in
            var scanner = Scanner(bytes)
            return scanner.run { _ in }.map { problem($0.reason, at: $0.offset, in: bytes) }
        }
    }

    /// `text` in `layout`, or nil when it is no valid document or too deep.
    public static func laidOut(_ text: String, _ layout: Layout) -> String? {
        var text = text
        return text.withUTF8 { bytes in
            var scanner = Scanner(bytes)
            var writer = Writer(layout: layout)
            writer.output.reserveCapacity(bytes.count + bytes.count / 2)
            let failure = scanner.run { writer.write($0, from: bytes) }
            guard failure == nil, !writer.isTooDeep else { return nil }
            return String(decoding: writer.output, as: UTF8.self)
        }
    }

    /// How deep `data` nests its arrays and objects, and how many values it has
    /// with them, the names of keys left out. Nil when it is no valid document.
    /// A parser that follows the nesting with its own calls can run out of
    /// stack on a small text, so ask this before one gets a text from outside.
    public static func extent(of data: Data) -> (levels: Int, values: Int)? {
        data.withUnsafeBytes { raw in
            var scanner = Scanner(raw.bindMemory(to: UInt8.self))
            var level = 0, levels = 0, values = 0
            let failure = scanner.run { token in
                switch token {
                case .open:
                    level += 1
                    levels = max(levels, level)
                    values += 1
                case .close: level -= 1
                case .scalar: values += 1
                // What stands before a colon is the name of a key.
                case .colon: values -= 1
                case .comma: break
                }
            }
            return failure == nil ? (levels: levels, values: values) : nil
        }
    }

    private static func problem(_ reason: Problem.Reason, at offset: Int, in bytes: UnsafeBufferPointer<UInt8>) -> Problem {
        let before = bytes[..<offset]
        let start = before.lastIndex(of: UInt8(ascii: "\n")).map { $0 + 1 } ?? 0
        let line = before.count { $0 == UInt8(ascii: "\n") } + 1
        return Problem(
            reason: reason, line: line, column: String(decoding: before[start...], as: UTF8.self).count + 1,
            offset: String(decoding: before, as: UTF8.self).utf16.count
        )
    }

    fileprivate enum Token {
        case open(UInt8), close(UInt8), comma, colon
        case scalar(Range<Int>)
    }

    private struct Writer {
        let layout: Layout
        var output: [UInt8] = []
        var isTooDeep = false
        private var depth = 0
        private var isAfterOpen = false

        init(layout: Layout) { self.layout = layout }

        mutating func write(_ token: Token, from bytes: UnsafeBufferPointer<UInt8>) {
            guard !isTooDeep else { return }
            let wasAfterOpen = isAfterOpen
            isAfterOpen = false
            switch token {
            case .open(let byte):
                if wasAfterOpen { breakLine() }
                output.append(byte)
                depth += 1
                isTooDeep = depth > JSONText.maxDepth
                isAfterOpen = true
            case .close(let byte):
                depth -= 1
                if !wasAfterOpen { breakLine() }
                output.append(byte)
            case .comma:
                output.append(UInt8(ascii: ","))
                breakLine()
            case .colon:
                output.append(UInt8(ascii: ":"))
                if case .indented = layout { output.append(UInt8(ascii: " ")) }
            case .scalar(let range):
                if wasAfterOpen { breakLine() }
                output.append(contentsOf: bytes[range])
            }
        }

        private mutating func breakLine() {
            guard case .indented = layout else { return }
            output.append(UInt8(ascii: "\n"))
            output.append(contentsOf: repeatElement(UInt8(ascii: " "), count: depth * 2))
        }
    }

    /// Reads token by token and keeps the open brackets in a list of its own,
    /// so that a deep document cannot exhaust the stack.
    private struct Scanner {
        private enum Expected { case value, valueOrClose, key, keyOrClose, colon, commaOrClose }

        private let bytes: UnsafeBufferPointer<UInt8>
        private var at = 0
        private var open: [UInt8] = []

        init(_ bytes: UnsafeBufferPointer<UInt8>) { self.bytes = bytes }

        mutating func run(_ emit: (Token) -> Void) -> (reason: Problem.Reason, offset: Int)? {
            var expected = Expected.value
            var comma = 0
            while true {
                while at < bytes.count, [0x20, 0x09, 0x0A, 0x0D].contains(bytes[at]) { at += 1 }
                if expected == .commaOrClose, open.isEmpty { return at == bytes.count ? nil : (.textAfterEnd, at) }
                guard at < bytes.count else {
                    guard let last = open.last else { return (.noValue, at) }
                    return (last == UInt8(ascii: "[") ? .unclosedArray : .unclosedObject, at)
                }
                let byte = bytes[at]
                switch expected {
                case .colon:
                    guard byte == UInt8(ascii: ":") else { return (.noColon, at) }
                    emit(.colon)
                    at += 1
                    expected = .value
                case .commaOrClose where byte == UInt8(ascii: ","):
                    emit(.comma)
                    comma = at
                    at += 1
                    expected = open.last == UInt8(ascii: "{") ? .key : .value
                case .commaOrClose,
                     .valueOrClose where isClose(byte),
                     .keyOrClose where isClose(byte):
                    guard isClose(byte) else { return (.noComma, at) }
                    emit(.close(byte))
                    open.removeLast()
                    at += 1
                    expected = .commaOrClose
                case .key, .keyOrClose:
                    if isClose(byte) { return (.commaAtEnd, comma) }
                    guard byte == UInt8(ascii: "\"") else { return (.noKey, at) }
                    let start = at
                    if let failure = readString() { return failure }
                    emit(.scalar(start..<at))
                    expected = .colon
                case .value, .valueOrClose:
                    if byte == UInt8(ascii: "{") || byte == UInt8(ascii: "[") {
                        emit(.open(byte))
                        open.append(byte)
                        at += 1
                        expected = byte == UInt8(ascii: "{") ? .keyOrClose : .valueOrClose
                        continue
                    }
                    if isClose(byte), at > 0, bytes[comma] == UInt8(ascii: ","), open.last == UInt8(ascii: "[") {
                        return (.commaAtEnd, comma)
                    }
                    let start = at
                    if let failure = readScalar(byte) { return failure }
                    emit(.scalar(start..<at))
                    expected = .commaOrClose
                }
            }
        }

        private func isClose(_ byte: UInt8) -> Bool {
            switch open.last {
            case UInt8(ascii: "{"): byte == UInt8(ascii: "}")
            case UInt8(ascii: "["): byte == UInt8(ascii: "]")
            default: false
            }
        }

        private mutating func readScalar(_ byte: UInt8) -> (Problem.Reason, Int)? {
            switch byte {
            case UInt8(ascii: "\""): return readString()
            case UInt8(ascii: "-"), UInt8(ascii: "0")...UInt8(ascii: "9"): return readNumber()
            default: break
            }
            let start = at
            while at < bytes.count, isWordByte(bytes[at]) { at += 1 }
            guard at > start else { return (.noValue, start) }
            let word = bytes[start..<at]
            guard ["true", "false", "null"].contains(where: { word.elementsEqual($0.utf8) }) else { return (.badWord, start) }
            return nil
        }

        /// Letters, digits and everything beyond ASCII, so that a word is
        /// named as a whole.
        private func isWordByte(_ byte: UInt8) -> Bool {
            switch byte {
            case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
                 UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "_"), 0x80...: true
            default: false
            }
        }

        private mutating func readNumber() -> (Problem.Reason, Int)? {
            let start = at
            func digits(from position: Int) -> Int {
                var end = position
                while end < bytes.count, (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(bytes[end]) { end += 1 }
                return end
            }
            if bytes[at] == UInt8(ascii: "-") { at += 1 }
            let whole = digits(from: at)
            guard whole > at, whole == at + 1 || bytes[at] != UInt8(ascii: "0") else { return (.badNumber, start) }
            at = whole
            if at < bytes.count, bytes[at] == UInt8(ascii: ".") {
                let end = digits(from: at + 1)
                guard end > at + 1 else { return (.badNumber, start) }
                at = end
            }
            if at < bytes.count, bytes[at] == UInt8(ascii: "e") || bytes[at] == UInt8(ascii: "E") {
                at += 1
                if at < bytes.count, bytes[at] == UInt8(ascii: "+") || bytes[at] == UInt8(ascii: "-") { at += 1 }
                let end = digits(from: at)
                guard end > at else { return (.badNumber, start) }
                at = end
            }
            guard at == bytes.count || !(isWordByte(bytes[at]) || bytes[at] == UInt8(ascii: ".")) else { return (.badNumber, start) }
            return nil
        }

        private mutating func readString() -> (Problem.Reason, Int)? {
            let start = at
            at += 1
            while at < bytes.count {
                switch bytes[at] {
                case UInt8(ascii: "\""):
                    at += 1
                    return nil
                case UInt8(ascii: "\\"):
                    let escape = at
                    at += 1
                    guard at < bytes.count else { return (.unclosedString, start) }
                    if bytes[at] == UInt8(ascii: "u") {
                        let digits = bytes[(at + 1)...].prefix(4)
                        guard digits.count == 4, digits.allSatisfy({ isxdigit(Int32($0)) != 0 }) else { return (.badEscape, escape) }
                        at += 4
                    } else if !"\"\\/bfnrt".utf8.contains(bytes[at]) {
                        return (.badEscape, escape)
                    }
                    at += 1
                case 0..<0x20:
                    // A line break usually means that the quote is missing.
                    return bytes[at] == 0x0A || bytes[at] == 0x0D ? (.unclosedString, start) : (.controlCharacter, at)
                default:
                    at += 1
                }
            }
            return (.unclosedString, start)
        }
    }
}
