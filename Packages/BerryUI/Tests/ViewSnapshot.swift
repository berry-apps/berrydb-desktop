import AppKit
import SwiftUI
import Testing

/// Pictures of views for a person to look at. They are made only when
/// `BERRYDB_PICTURES` names a folder, and nothing compares them: fonts and
/// materials differ between versions of macOS.
///
/// `BERRYDB_PICTURE_LANGUAGE` is the language, one for each run.
@MainActor
enum ViewSnapshot {
    enum Appearance: String, CaseIterable {
        case light, dark

        var name: NSAppearance.Name { self == .light ? .aqua : .darkAqua }
    }

    nonisolated static let folder = ProcessInfo.processInfo.environment["BERRYDB_PICTURES"].map { URL(fileURLWithPath: $0) }
    nonisolated static let language = ProcessInfo.processInfo.environment["BERRYDB_PICTURE_LANGUAGE"] ?? "en"

    /// Shows `view` in a window that is not on the screen, and writes
    /// `name.language.appearance.png`.
    /// - Parameter prepare: runs when the view is laid out, for example to
    ///   scroll it.
    static func write(
        _ view: some View, named name: String, size: CGSize, appearance: Appearance = .light,
        settling: Duration = .milliseconds(400), prepare: (NSView) async throws -> Void = { _ in }
    ) async throws {
        let folder = try #require(folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // As if the app were started with this language.
        UserDefaults.standard.setVolatileDomain(["AppleLanguages": [language]], forName: UserDefaults.argumentDomain)

        let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: appearance.name)
        window.contentView = host
        defer { window.contentView = nil }
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: settling)
        try await prepare(host)
        host.layoutSubtreeIfNeeded()

        let picture = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2), pixelsHigh: Int(size.height * 2), bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        picture.size = size
        host.cacheDisplay(in: host.bounds, to: picture)
        let png = try #require(picture.representation(using: .png, properties: [:]))
        try png.write(to: folder.appendingPathComponent("\(name).\(language).\(appearance.rawValue).png"))
    }
}
