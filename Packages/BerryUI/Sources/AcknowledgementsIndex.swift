import Foundation

/// The third-party software in this build, as
/// `scripts/third-party/generate-notices.py --bundle` lists it in
/// `Acknowledgements.json` when `scripts/make_app.sh` packages the app.
/// `Tests/Fixtures/Acknowledgements` is written by that script, and its
/// tests fail when the two differ.
struct AcknowledgementsIndex: Decodable, Equatable, Sendable {
    /// The format this type reads.
    static let supportedSchemaVersion = 1

    struct Component: Decodable, Equatable, Identifiable, Sendable {
        /// Unique in the index. The name is not: two packages contain
        /// BoringSSL, and Mermaid contains two versions of `d3-array`.
        let id: String
        let name: String
        /// Missing for code copied from a project at no particular release.
        let version: String?
        let revision: String?
        /// SPDX license expression.
        let spdx: String
        let url: String
        /// The project a fork was made from.
        let upstream: String?
        /// The `id` of the component that contains this one.
        let parent: String?
        let copyright: [String]?
        /// The folder of the app with the source, in a variant that carries it.
        let sourceInApp: String?
        /// Where the source of the shipped version is offered.
        let sourceOffer: String?
        let texts: [LicenseText]
    }

    struct LicenseText: Decodable, Equatable, Sendable {
        /// `license` or `notice`.
        let role: String
        /// Relative to the folder of the index.
        let path: String
    }

    let schemaVersion: Int
    let components: [Component]
}

/// The `Acknowledgements` folder of an app bundle. Reading it blocks, so
/// callers stay off the main actor.
struct AcknowledgementsFolder: Sendable {
    enum ReadError: Error, Equatable {
        case unsupportedIndex
        case pathNotAllowed(String)
    }

    let url: URL

    /// The folder in the running app, or nil when it runs without one, as
    /// `swift run` does. The index sits in the app's own resources and not in
    /// `berryModuleBundle`: it describes the whole app and is written when
    /// the app is packaged.
    static func inMainBundle() -> AcknowledgementsFolder? {
        Bundle.main.resourceURL.map { AcknowledgementsFolder(url: $0.appendingPathComponent("Acknowledgements", isDirectory: true)) }
    }

    /// Fails unless the index is complete: a list with entries left out would
    /// pass for the whole list.
    func index() throws -> AcknowledgementsIndex {
        let data = try Data(contentsOf: url.appendingPathComponent("Acknowledgements.json"))
        let index = try JSONDecoder().decode(AcknowledgementsIndex.self, from: data)
        guard index.schemaVersion == AcknowledgementsIndex.supportedSchemaVersion, !index.components.isEmpty else {
            throw ReadError.unsupportedIndex
        }
        return index
    }

    /// The content of a file the index names. Every text is a file directly
    /// in `licenses`; any other path, and a link out of that folder, is
    /// refused.
    func text(at path: String) throws -> String {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0] == "licenses", !["", ".", ".."].contains(parts[1]) else {
            throw ReadError.pathNotAllowed(path)
        }
        let licenses = url.resolvingSymlinksInPath().appendingPathComponent("licenses", isDirectory: true)
        let file = licenses.appendingPathComponent(String(parts[1]), isDirectory: false).resolvingSymlinksInPath()
        guard file.deletingLastPathComponent().path == licenses.path else {
            throw ReadError.pathNotAllowed(path)
        }
        return String(decoding: try Data(contentsOf: file), as: UTF8.self)
    }
}
