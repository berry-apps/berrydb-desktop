import BerryDriverKit

/// A JSON document as the server wrote it: members in their order, one that
/// is repeated kept each time, numbers with every digit. `JSONSerialization`
/// keeps none of the three, and refuses a document of more than 512 levels
/// (observed on macOS 27.3), which a plan of many nested steps reaches.
///
/// The parts are one flat list, each container followed by what is in it.
/// Reading, walking and freeing it therefore takes no recursion, so a deep
/// document cannot use up the stack of the thread it is read on.
struct OrderedJSON: Sendable {
    enum Kind: Sendable {
        case object, array, string, number
        /// `true`, `false` or `null`.
        case word
    }

    enum Failure: Error, Equatable {
        /// `offset` is the UTF-8 byte at which the text stops being JSON.
        case notWellFormed(offset: Int)
        case tooDeep
        case tooManyParts
        case cancelled
    }

    struct Part: Sendable {
        var kind: Kind
        /// Nil for what is not a member of an object.
        var name: String?
        /// Where it stands in the text, a string with its quotes.
        var source: Range<Int>
        /// The position in `parts` after everything that is in this one.
        var next: Int
    }

    static let depthLimit = 2_000
    /// A part takes about 50 bytes besides its text, so a document of short
    /// values takes many times its own size. A step of a PostgreSQL plan has
    /// about 25.
    static let partLimit = 1_000_000

    private(set) var parts: [Part] = []
    private let bytes: [UInt8]

    init(_ text: String) throws(Failure) {
        bytes = Array(text.utf8)
        try read()
    }

    /// The positions of the members or elements of the part at `container`,
    /// in order; none for a part that holds no others.
    func children(of container: Int) -> some Sequence<Int> {
        let end = parts[container].next
        return sequence(first: container + 1) { parts[$0].next }.prefix { $0 < end }
    }

    func member(_ name: String, of object: Int) -> Int? {
        children(of: object).first { parts[$0].name == name }
    }

    /// The part as it stands in the document.
    func source(of part: Int) -> String {
        String(decoding: bytes[parts[part].source], as: UTF8.self)
    }

    /// A string without its quotes and escapes, any other part as `source`.
    func text(of part: Int) -> String {
        guard parts[part].kind == .string else { return source(of: part) }
        return Self.unescaped(bytes[parts[part].source.dropFirst().dropLast()])
    }

    // MARK: Reading

    private mutating func read() throws(Failure) {
        var offset = 0
        var open: [Int] = []
        var name: String?
        while true {
            guard parts.count < Self.partLimit else { throw .tooManyParts }
            if parts.count.isMultiple(of: 4_096), Task.isCancelled { throw .cancelled }
            // A value starts here.
            skipSpace(&offset)
            guard offset < bytes.count else { throw .notWellFormed(offset: offset) }
            let start = offset, position = parts.count
            var isContainer = false
            switch bytes[offset] {
            case UInt8(ascii: "{"), UInt8(ascii: "["):
                guard open.count < Self.depthLimit else { throw .tooDeep }
                let isObject = bytes[offset] == UInt8(ascii: "{")
                offset += 1
                append(isObject ? .object : .array, name, start..<offset)
                open.append(position)
                skipSpace(&offset)
                isContainer = offset >= bytes.count || bytes[offset] != Self.closing(isObject)
                if isContainer {
                    name = isObject ? try readName(&offset) : nil
                }
            case UInt8(ascii: "\""):
                try skipString(&offset)
                append(.string, name, start..<offset)
            case UInt8(ascii: "-"), UInt8(ascii: "0")...UInt8(ascii: "9"):
                try skipNumber(&offset)
                append(.number, name, start..<offset)
            default:
                try skipWord(&offset)
                append(.word, name, start..<offset)
            }
            if isContainer { continue }

            // Behind a value: another one, or the end of what holds it.
            while true {
                skipSpace(&offset)
                guard let container = open.last else {
                    guard offset == bytes.count else { throw .notWellFormed(offset: offset) }
                    return
                }
                guard offset < bytes.count else { throw .notWellFormed(offset: offset) }
                let isObject = parts[container].kind == .object
                if bytes[offset] == Self.closing(isObject) {
                    offset += 1
                    parts[container].source = parts[container].source.lowerBound..<offset
                    parts[container].next = parts.count
                    open.removeLast()
                } else if bytes[offset] == UInt8(ascii: ","), parts.count > container + 1 {
                    offset += 1
                    name = isObject ? try readName(&offset) : nil
                    break
                } else {
                    throw .notWellFormed(offset: offset)
                }
            }
        }
    }

    private static func closing(_ isObject: Bool) -> UInt8 {
        isObject ? UInt8(ascii: "}") : UInt8(ascii: "]")
    }

    private mutating func append(_ kind: Kind, _ name: String?, _ source: Range<Int>) {
        parts.append(Part(kind: kind, name: name, source: source, next: parts.count + 1))
    }

    private func skipSpace(_ offset: inout Int) {
        while offset < bytes.count, [0x20, 0x0A, 0x0D, 0x09].contains(bytes[offset]) { offset += 1 }
    }

    /// The name of a member and the colon behind it.
    private func readName(_ offset: inout Int) throws(Failure) -> String {
        skipSpace(&offset)
        let start = offset
        try skipString(&offset)
        let name = Self.unescaped(bytes[(start + 1)..<(offset - 1)])
        skipSpace(&offset)
        guard offset < bytes.count, bytes[offset] == UInt8(ascii: ":") else { throw .notWellFormed(offset: offset) }
        offset += 1
        return name
    }

    private func skipString(_ offset: inout Int) throws(Failure) {
        guard offset < bytes.count, bytes[offset] == UInt8(ascii: "\"") else { throw .notWellFormed(offset: offset) }
        offset += 1
        while offset < bytes.count, bytes[offset] >= 0x20 {
            let byte = bytes[offset]
            offset += 1
            if byte == UInt8(ascii: "\"") { return }
            guard byte == UInt8(ascii: "\\") else { continue }
            guard offset < bytes.count else { break }
            let escape = bytes[offset]
            offset += 1
            if escape == UInt8(ascii: "u") {
                guard Self.hexadecimal(bytes[offset...].prefix(4)) != nil else { throw .notWellFormed(offset: offset) }
                offset += 4
            } else if Self.escapes[escape] == nil {
                throw .notWellFormed(offset: offset - 1)
            }
        }
        throw .notWellFormed(offset: offset)
    }

    private func skipNumber(_ offset: inout Int) throws(Failure) {
        func skipDigits() throws(Failure) {
            let start = offset
            while offset < bytes.count, (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(bytes[offset]) { offset += 1 }
            guard offset > start else { throw .notWellFormed(offset: offset) }
        }
        func skip(_ characters: [UInt8]) -> Bool {
            guard offset < bytes.count, characters.contains(bytes[offset]) else { return false }
            offset += 1
            return true
        }
        _ = skip([UInt8(ascii: "-")])
        if !skip([UInt8(ascii: "0")]) { try skipDigits() }
        if skip([UInt8(ascii: ".")]) { try skipDigits() }
        if skip([UInt8(ascii: "e"), UInt8(ascii: "E")]) {
            _ = skip([UInt8(ascii: "+"), UInt8(ascii: "-")])
            try skipDigits()
        }
    }

    private static let words = ["true", "false", "null"].map { Array($0.utf8) }

    private func skipWord(_ offset: inout Int) throws(Failure) {
        for word in Self.words where bytes[offset...].starts(with: word) {
            offset += word.count
            return
        }
        throw .notWellFormed(offset: offset)
    }

    // MARK: Escapes

    private static let escapes: [UInt8: Unicode.Scalar] = [
        UInt8(ascii: "\""): "\"", UInt8(ascii: "\\"): "\\", UInt8(ascii: "/"): "/", UInt8(ascii: "b"): "\u{8}",
        UInt8(ascii: "f"): "\u{C}", UInt8(ascii: "n"): "\n", UInt8(ascii: "r"): "\r", UInt8(ascii: "t"): "\t",
    ]

    private static func hexadecimal(_ digits: ArraySlice<UInt8>) -> UInt16? {
        guard digits.count == 4 else { return nil }
        var value: UInt16 = 0
        for digit in digits {
            guard let number = Character(Unicode.Scalar(digit)).hexDigitValue else { return nil }
            value = value << 4 | UInt16(number)
        }
        return value
    }

    /// The text of a string that `skipString` accepted. Half of a surrogate
    /// pair on its own becomes U+FFFD.
    private static func unescaped(_ bytes: ArraySlice<UInt8>) -> String {
        guard bytes.contains(UInt8(ascii: "\\")) else { return String(decoding: bytes, as: UTF8.self) }
        var units: [UInt16] = []
        var text = ""
        func flush() {
            text += String(decoding: units, as: UTF16.self)
            units = []
        }
        var rest = bytes
        while let slash = rest.firstIndex(of: UInt8(ascii: "\\")) {
            if slash > rest.startIndex {
                flush()
                text += String(decoding: rest[..<slash], as: UTF8.self)
            }
            let escape = rest[slash + 1]
            if escape == UInt8(ascii: "u") {
                units.append(hexadecimal(rest[(slash + 2)...].prefix(4)) ?? 0xFFFD)
                rest = rest[(slash + 6)...]
            } else {
                flush()
                text.unicodeScalars.append(escapes[escape] ?? "\u{FFFD}")
                rest = rest[(slash + 2)...]
            }
        }
        flush()
        return text + String(decoding: rest, as: UTF8.self)
    }
}

extension OrderedJSON {
    /// A longer plan is shown as the server sent it.
    static let planSizeLimit = 32 * 1_024 * 1_024

    /// The plan that a server sent as one document.
    init(_ plan: RawPlan) throws(PlanReadFailure) {
        let text: String
        switch plan.rows.first?.first {
        case .json(let value), .text(let value): text = value
        default: throw .missing(plan.columns.first?.name ?? "")
        }
        guard text.utf8.count <= Self.planSizeLimit else { throw .tooLarge }
        do {
            try self.init(text)
        } catch {
            switch error {
            case .tooDeep, .tooManyParts: throw .tooLarge
            case .cancelled: throw .cancelled
            case .notWellFormed: throw .notWellFormed
            }
        }
    }

    func attribute(_ part: Int) -> PlanAttribute {
        let elements = parts[part].kind == .array ? Array(children(of: part)) : [part]
        let isPlain = elements.allSatisfy { parts[$0].kind != .array && parts[$0].kind != .object }
        return PlanAttribute(
            name: parts[part].name ?? "", values: isPlain ? elements.map { text(of: $0) } : [source(of: part)]
        )
    }
}
