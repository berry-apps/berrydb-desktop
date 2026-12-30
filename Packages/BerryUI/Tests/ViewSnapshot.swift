import AppKit
import BerryDriverTestKit
import SwiftUI
import Testing

/// Draws a view as it looks in a window, which is not on the screen.
///
/// With `BERRYDB_PICTURES` set to a folder, `write` also saves the pictures
/// there as `<name>.<light|dark>.png`, for a person to look at. Nothing
/// compares them: fonts and materials differ between versions of macOS. The
/// texts are in the language of the test process, which is English;
/// `scripts/with-picture-language.sh vi` before the command makes them
/// Vietnamese.
@MainActor
enum ViewSnapshot {
    enum Look: String, CaseIterable {
        case light, dark

        var appearance: NSAppearance? { NSAppearance(named: self == .light ? .aqua : .darkAqua) }
    }

    /// A suite that only makes pictures is enabled by this.
    nonisolated static let folder = ProcessInfo.processInfo.environment["BERRYDB_PICTURES"].map { URL(fileURLWithPath: $0) }

    /// `view` at `size` and two pixels per point, once `settle` has passed for
    /// work it starts itself.
    /// - Parameter prepare: runs after that, for example to scroll the view.
    static func picture(
        of view: some View, size: CGSize, look: Look = .light, settle: Duration = .milliseconds(150),
        prepare: (NSView) async throws -> Void = { _ in }
    ) async throws -> NSBitmapImageRep {
        let host = NSHostingView(
            rootView: view.frame(width: size.width, height: size.height).background(Color(nsColor: .windowBackgroundColor))
        )
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = look.appearance
        window.contentView = host
        defer { window.contentView = nil }
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: settle)
        try await prepare(host)
        try await Task.sleep(for: .milliseconds(50))
        host.layoutSubtreeIfNeeded()

        let bitmap = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2), pixelsHigh: Int(size.height * 2), bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        bitmap.size = size
        host.cacheDisplay(in: host.bounds, to: bitmap)
        return bitmap
    }

    /// Lays `view` out until something is so. SwiftUI does it in its own time,
    /// on a busy machine after seconds.
    static func wait(for view: NSView, _ location: SourceLocation = #_sourceLocation, until isTrue: () -> Bool) async throws {
        let deadline = ContinuousClock.now + hangLimit
        while !isTrue(), ContinuousClock.now < deadline {
            view.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(isTrue(), sourceLocation: location)
    }

    /// A part of a view under test that can be found again: SwiftUI draws its
    /// own buttons without an `NSView` for each.
    struct Marker: NSViewRepresentable {
        final class Found: NSView {}

        func makeNSView(context: Context) -> Found { Found() }
        func updateNSView(_ view: Found, context: Context) {}
    }

    /// The part of `view` that the marker takes, in the coordinates of its
    /// window. Nil when nothing of it is drawn.
    static func markedFrame(in view: NSView) -> CGRect? {
        if let marker = view as? Marker.Found { return marker.convert(marker.bounds, to: nil) }
        for part in view.subviews {
            if let frame = markedFrame(in: part) { return frame }
        }
        return nil
    }

    static func scrollView(in view: NSView) -> NSScrollView? {
        (view as? NSScrollView) ?? view.subviews.lazy.compactMap { scrollView(in: $0) }.first
    }

    /// Puts the keyboard into the first text field of a view.
    static func editor(in view: NSView) throws -> NSTextView {
        func fields(_ view: NSView) -> [NSTextField] { [view as? NSTextField].compactMap { $0 } + view.subviews.flatMap(fields) }
        let field = try #require(fields(view).first { $0.isEditable })
        view.window?.makeFirstResponder(field)
        return try #require(field.currentEditor() as? NSTextView)
    }

    /// Draws `view` in each look, and saves the pictures when there is a
    /// folder.
    static func write(
        _ name: String, size: CGSize, looks: [Look] = Look.allCases, settle: Duration = .milliseconds(150),
        prepare: (NSView) async throws -> Void = { _ in }, _ view: some View
    ) async throws {
        for look in looks {
            let bitmap = try await picture(of: view, size: size, look: look, settle: settle, prepare: prepare)
            guard let folder else { continue }
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let file = folder.appendingPathComponent("\(name).\(look.rawValue).png")
            try #require(bitmap.representation(using: .png, properties: [:])).write(to: file)
        }
    }

    /// In the light look only: drawn outside a window on the screen, an alert
    /// has no background of its own, and its light text on none cannot be
    /// read.
    static func write(_ name: String, _ alert: NSAlert) throws {
        guard let folder else { return }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        alert.window.appearance = Look.light.appearance
        alert.layout()
        let view = try #require(alert.window.contentView)
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let file = folder.appendingPathComponent("\(name).\(Look.light.rawValue).png")
        try #require(bitmap.representation(using: .png, properties: [:])).write(to: file)
    }
}
