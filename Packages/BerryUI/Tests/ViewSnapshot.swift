import AppKit
import SwiftUI
import Testing

@testable import BerryUI

/// Draws a view as it looks in a window, for tests that check what a person
/// would see.
///
/// With `BERRYDB_PICTURE_DIR` set, `write` also saves the picture there as
/// `<name>-<light|dark>.png`. Strings are English, the language of the test
/// runner, which a bundle inside it follows whatever language it is told.
/// Another language takes a copy of `BerryDB_BerryUI.bundle` with that
/// language's strings as its `en.lproj`, in a folder named in
/// `PACKAGE_RESOURCE_BUNDLE_PATH`.
@MainActor
enum ViewSnapshot {
    enum Look: String, CaseIterable {
        case light, dark

        var appearance: NSAppearance? { NSAppearance(named: self == .light ? .aqua : .darkAqua) }
    }

    static let folder = ProcessInfo.processInfo.environment["BERRYDB_PICTURE_DIR"].map(URL.init(fileURLWithPath:))

    /// `view` at `size`, once `settle` has passed for work it starts itself.
    static func picture(
        of view: some View, size: NSSize, look: Look = .light, settle: Duration = .milliseconds(150)
    ) async throws -> NSBitmapImageRep {
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false
        )
        window.appearance = look.appearance
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height)
            .background(Color(nsColor: .windowBackgroundColor)))
        window.contentView = host
        defer { window.contentView = nil }
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: settle)
        host.layoutSubtreeIfNeeded()
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        return bitmap
    }

    /// Draws `view` in both looks and saves the pictures when a folder is
    /// given.
    static func write(
        _ name: String, size: NSSize, settle: Duration = .milliseconds(150), _ view: some View
    ) async throws {
        for look in Look.allCases {
            let bitmap = try await picture(of: view, size: size, look: look, settle: settle)
            #expect(bitmap.pixelsWide > 0)
            guard let folder else { continue }
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let file = folder.appendingPathComponent("\(name)-\(look.rawValue).png")
            try #require(bitmap.representation(using: .png, properties: [:])).write(to: file)
        }
    }
}
