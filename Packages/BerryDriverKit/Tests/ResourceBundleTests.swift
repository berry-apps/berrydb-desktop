import Foundation
import Testing

@testable import BerryDriverKit

@Suite("Resource bundles of the packaged app and of a run from the build directory")
struct ResourceBundleTests {
    /// The signed app has them in `Contents/Resources`, and a program without
    /// a package has them beside it.
    @Test(arguments: ["Shop.app/Contents/Resources", "Shop.app"])
    func aBundleIsFoundWhereItIsShipped(folder: String) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("bundles-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("Shop.app/Contents/Resources"), withIntermediateDirectories: true
        )
        let place = root.appendingPathComponent(folder).appendingPathComponent("Texts.bundle")
        try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
        let program = try #require(Bundle(url: root.appendingPathComponent("Shop.app")))

        let found = try #require(resourceBundle(named: "Texts.bundle", of: program))
        #expect(found.bundleURL.standardizedFileURL.path == place.standardizedFileURL.path)
        #expect(resourceBundle(named: "Missing.bundle", of: program) == nil)
    }

    @Test func theBundleInTheResourcesOfTheAppComesFirst() throws {
        let app = FileManager.default.temporaryDirectory.appendingPathComponent("bundles-\(UUID().uuidString)/Shop.app")
        defer { try? FileManager.default.removeItem(at: app.deletingLastPathComponent()) }
        let shipped = app.appendingPathComponent("Contents/Resources/Texts.bundle")
        for place in [shipped, app.appendingPathComponent("Texts.bundle")] {
            try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
        }
        let program = try #require(Bundle(url: app))
        let found = try #require(resourceBundle(named: "Texts.bundle", of: program))
        #expect(found.bundleURL.standardizedFileURL.path == shipped.standardizedFileURL.path)
    }
}
