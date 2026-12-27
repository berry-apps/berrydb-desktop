// Checks Sparkle EdDSA (Ed25519) signatures with the public key alone.
//
// Sparkle's own `sign_update --verify` cannot do this: it loads the private
// key (from a file or the Keychain) before verifying and checks against the
// public key derived from it, so it never compares with the key the app
// embeds (SU_PUBLIC_ED_KEY). Every check here takes the public key from the
// SU_PUBLIC_ED_KEY environment variable and nothing else.
//
// Usage:
//   swift scripts/sparkle-feed-signature.swift check-key
//       Reads the private key (base64, as SPARKLE_PRIVATE_ED_KEY holds it)
//       from standard input and fails unless its public key is
//       SU_PUBLIC_ED_KEY. The key is never echoed, not even in an error.
//   swift scripts/sparkle-feed-signature.swift verify-feed <file|-> [bundle identifier]
//       Verifies the signature sign_update embeds in an appcast, then checks
//       that the feed has at least one enclosure and that every enclosure
//       carries a sparkle:edSignature attribute. With a bundle identifier,
//       also that the channel names it, as an app with
//       SURequireFeedBundleIdentifier does (Sparkle/SUAppcastDriver.m).
//   swift scripts/sparkle-feed-signature.swift verify-file <file> <signature>
//       Verifies a detached signature (a DMG or a delta) as `sign_update -p`
//       prints it.
//
// Exit: 0 valid, 1 invalid or unreadable, 2 usage error.
//
// The feed format follows Sparkle 2.11.1: sign_update appends
// "<!-- sparkle-signatures:\nedSignature: <base64>\nlength: <n>\n-->\n" and
// signs every byte before it (common_cli/Signing.swift, signAppcast); the
// client takes the content as the bytes before the LAST occurrence of that
// prefix (Sparkle/SPUExtractSignedFeed.m, SPUExtractAppcastContent).
import CryptoKit
import Foundation

func fail(_ message: String, code: Int32 = 1) -> Never {
    FileHandle.standardError.write(Data("sparkle-feed-signature: \(message)\n".utf8))
    exit(code)
}

func usage() -> Never {
    fail("usage: sparkle-feed-signature.swift check-key | verify-feed <file|-> [bundle identifier] | verify-file <file> <signature>", code: 2)
}

func publicKeyFromEnvironment() -> Curve25519.Signing.PublicKey {
    let encoded = (ProcessInfo.processInfo.environment["SU_PUBLIC_ED_KEY"] ?? "")
        .trimmingCharacters(in: .whitespacesAndNewlines)
    guard !encoded.isEmpty else { fail("SU_PUBLIC_ED_KEY is not set") }
    guard let raw = Data(base64Encoded: encoded), raw.count == 32,
          let key = try? Curve25519.Signing.PublicKey(rawRepresentation: raw) else {
        fail("SU_PUBLIC_ED_KEY is not a base64-encoded 32-byte Ed25519 public key")
    }
    return key
}

func readInput(_ path: String) -> Data {
    if path == "-" {
        return FileHandle.standardInput.readDataToEndOfFile()
    }
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe) else {
        fail("cannot read \(path)")
    }
    return data
}

func checkKey() {
    let expected = publicKeyFromEnvironment().rawRepresentation
    let input = FileHandle.standardInput.readDataToEndOfFile()
    let encoded = String(decoding: input, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    guard !encoded.isEmpty else { fail("no private key on standard input") }
    guard let secret = Data(base64Encoded: encoded) else {
        fail("the private key on standard input is not base64")
    }
    // The two layouts sign_update accepts (common_cli/Secret.swift at 2.11.1):
    // a 32-byte seed, which generate_keys writes today, or the older 96 bytes
    // of a 64-byte expanded private key followed by its 32-byte public key.
    // CryptoKit derives a public key only from a seed, so for the older
    // layout this compares the public half stored in the secret; the signing
    // step's verification of a real signature covers the private half.
    let derived: Data
    let format: String
    switch secret.count {
    case 32:
        guard let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: secret) else {
            fail("the private key on standard input is not a valid Ed25519 seed")
        }
        derived = key.publicKey.rawRepresentation
        format = "32-byte seed"
    case 96:
        derived = secret.subdata(in: 64..<96)
        format = "96-byte legacy key, public half compared"
    default:
        fail("the private key decodes to \(secret.count) bytes; sign_update accepts 32 or 96")
    }
    guard derived == expected else {
        fail("the private key does not match SU_PUBLIC_ED_KEY: updates signed with it would be rejected by the app")
    }
    print("the private key matches SU_PUBLIC_ED_KEY (\(format))")
}

func range(of needle: String, in data: Data, backwards: Bool = false, from start: Int = 0) -> Range<Int>? {
    let bytes = Data(needle.utf8)
    let searchRange = data.startIndex.advanced(by: start)..<data.endIndex
    guard let found = data.range(of: bytes, options: backwards ? .backwards : [], in: searchRange) else {
        return nil
    }
    return (found.lowerBound - data.startIndex)..<(found.upperBound - data.startIndex)
}

/// Every enclosure element and whether it carries a non-empty
/// sparkle:edSignature, and the bundle identifiers directly under the channel,
/// read from the signed content only.
final class EnclosureReader: NSObject, XMLParserDelegate {
    var enclosures = 0
    var unsigned: [String] = []
    var bundleIdentifiers: [String] = []
    private var path: [String] = []
    private var text = ""

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        path.append(elementName)
        text = ""
        guard elementName == "enclosure" else { return }
        enclosures += 1
        let signature = attributeDict["sparkle:edSignature"]?.trimmingCharacters(in: .whitespaces) ?? ""
        if signature.isEmpty {
            unsigned.append(attributeDict["url"] ?? "enclosure #\(enclosures)")
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        text += string
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        if path == ["rss", "channel", "sparkle:bundleIdentifier"] {
            bundleIdentifiers.append(text.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        path.removeLast()
    }
}

func verifyFeed(_ path: String, for bundleIdentifier: String?) {
    let key = publicKeyFromEnvironment()
    let data = readInput(path)
    guard let prefix = range(of: "<!-- sparkle-signatures:\n", in: data, backwards: true) else {
        fail("\(path) has no sparkle-signatures block: the feed is unsigned")
    }
    guard let suffix = range(of: "-->", in: data, from: prefix.upperBound) else {
        fail("\(path) has an unterminated sparkle-signatures block")
    }
    let content = data.subdata(in: data.startIndex..<data.startIndex.advanced(by: prefix.lowerBound))
    let block = String(decoding: data.subdata(in: data.startIndex.advanced(by: prefix.upperBound)..<data.startIndex.advanced(by: suffix.lowerBound)), as: UTF8.self)
    let trailing = data.subdata(in: data.startIndex.advanced(by: suffix.upperBound)..<data.endIndex)
    // Sparkle ignores what follows the block. Anything but whitespace there
    // was added after signing, which is a hand edit this check reports.
    guard String(decoding: trailing, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        fail("\(path) has content after its sparkle-signatures block")
    }

    var signatureText: String?
    var length: Int?
    for line in block.split(whereSeparator: \.isNewline) {
        if line.hasPrefix("edSignature:") {
            signatureText = line.dropFirst("edSignature:".count).trimmingCharacters(in: .whitespaces)
        } else if line.hasPrefix("length:") {
            length = Int(line.dropFirst("length:".count).trimmingCharacters(in: .whitespaces))
        }
    }
    guard let signatureText, let signature = Data(base64Encoded: signatureText), signature.count == 64 else {
        fail("\(path) has no 64-byte edSignature in its sparkle-signatures block")
    }
    guard length == content.count else {
        fail("\(path) declares \(length.map(String.init) ?? "no") signed bytes but holds \(content.count)")
    }
    guard key.isValidSignature(signature, for: content) else {
        fail("\(path): the feed signature does not verify with SU_PUBLIC_ED_KEY")
    }

    let reader = EnclosureReader()
    let parser = XMLParser(data: content)
    parser.shouldResolveExternalEntities = false
    parser.delegate = reader
    guard parser.parse() else {
        fail("\(path) is not well-formed XML: \(parser.parserError.map { "\($0)" } ?? "unknown error")")
    }
    guard reader.enclosures > 0 else { fail("\(path) has no enclosure") }
    guard reader.unsigned.isEmpty else {
        fail("\(path) has enclosures without sparkle:edSignature: \(reader.unsigned.joined(separator: ", "))")
    }
    if let bundleIdentifier, !reader.bundleIdentifiers.contains(bundleIdentifier) {
        fail("\(path) does not name \(bundleIdentifier) in sparkle:bundleIdentifier: the app would refuse it")
    }
    print("\(path): feed signature valid over \(content.count) bytes; \(reader.enclosures) enclosures, each with sparkle:edSignature")
}

func verifyFile(_ path: String, _ signatureText: String) {
    let key = publicKeyFromEnvironment()
    guard let signature = Data(base64Encoded: signatureText.trimmingCharacters(in: .whitespacesAndNewlines)),
          signature.count == 64 else {
        fail("the signature for \(path) is not a base64-encoded 64-byte Ed25519 signature")
    }
    guard key.isValidSignature(signature, for: readInput(path)) else {
        fail("\(path): the signature does not verify with SU_PUBLIC_ED_KEY")
    }
    print("\(path): signature valid")
}

let arguments = Array(CommandLine.arguments.dropFirst())
switch arguments.first {
case "check-key" where arguments.count == 1:
    checkKey()
case "verify-feed" where arguments.count == 2 || arguments.count == 3:
    verifyFeed(arguments[1], for: arguments.count == 3 ? arguments[2] : nil)
case "verify-file" where arguments.count == 3:
    verifyFile(arguments[1], arguments[2])
default:
    usage()
}
