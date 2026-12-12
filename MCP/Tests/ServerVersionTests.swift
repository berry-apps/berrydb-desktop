import BerryDBMCP
import Foundation
import Testing

/// The app around a packaged helper, and the version the helper reports.
/// Every layout here is a throwaway directory; no real app bundle is read.
struct ServerVersionTests {
    /// A temporary directory removed when the test ends.
    private final class Sandbox {
        let root: URL

        init() throws {
            root = FileManager.default.temporaryDirectory
                .appendingPathComponent("berrydb-server-version-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }

        deinit { try? FileManager.default.removeItem(at: root) }

        /// Creates `<name>.app/Contents/<folder>/berrydb-mcp`, with
        /// `Contents/Info.plist` holding `plist` when it is not nil, and
        /// returns the executable's URL.
        func app(
            _ name: String = "BerryDB", folder: String = "Helpers", plist: [String: Any]?
        ) throws -> URL {
            let contents = root.appendingPathComponent("\(name).app/Contents", isDirectory: true)
            let directory = contents.appendingPathComponent(folder, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            if let plist {
                let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
                try data.write(to: contents.appendingPathComponent("Info.plist"))
            }
            let executable = directory.appendingPathComponent("berrydb-mcp")
            try Data().write(to: executable)
            return executable
        }
    }

    /// The version comes from the helper's own embedded `Info.plist`, which
    /// a release build stamps; the app around it is never read, because the
    /// sandboxed helper may not read it.
    @Test
    func theEmbeddedVersionIsReported() {
        #expect(HelperBundle.serverVersion(embeddedInfo: ["CFBundleShortVersionString": "1.2.3"]) == "1.2.3")
    }

    /// A plain `swift build` embeds the committed `MCP/Info.plist`, which
    /// carries no version.
    @Test
    func aBuildWithoutAStampedVersionReportsDev() {
        #expect(HelperBundle.serverVersion(embeddedInfo: nil) == "dev")
        #expect(HelperBundle.serverVersion(embeddedInfo: ["CFBundleIdentifier": "dev.berrydb.mcp"]) == "dev")
        #expect(HelperBundle.serverVersion(embeddedInfo: ["CFBundleShortVersionString": ""]) == "dev")
    }

    /// The committed plist must stay free of release numbers: the release
    /// stamps them into a copy, and a number here would be reported by every
    /// build that skipped the stamp.
    @Test
    func theCommittedInfoPlistCarriesNoVersion() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Info.plist")
        let plist = try #require(
            PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil) as? [String: Any]
        )
        #expect(plist["CFBundleIdentifier"] as? String == "dev.berrydb.mcp")
        #expect(plist["CFBundleShortVersionString"] == nil)
        #expect(plist["CFBundleVersion"] == nil)
    }

    @Test
    func theAppAroundAPackagedHelperIsFound() throws {
        let sandbox = try Sandbox()
        let helper = try sandbox.app(plist: nil)
        let app = sandbox.root.appendingPathComponent("BerryDB.app", isDirectory: true)

        #expect(HelperBundle.enclosingApp(of: helper)?.resolvingSymlinksInPath() == app.resolvingSymlinksInPath())
    }

    /// A helper anywhere else, such as `.build/debug`, has no app to launch.
    @Test
    func aHelperOutsideAnAppHasNoEnclosingApp() throws {
        let sandbox = try Sandbox()
        let tool = try sandbox.app(folder: "Tools", plist: nil)

        #expect(HelperBundle.enclosingApp(of: tool) == nil)
        #expect(HelperBundle.enclosingApp(of: sandbox.root.appendingPathComponent("berrydb-mcp")) == nil)
    }
}
