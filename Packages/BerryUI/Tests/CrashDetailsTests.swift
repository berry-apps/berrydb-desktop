import AppKit
import SwiftUI
import Testing

@testable import BerryUI

@MainActor
@Suite("Crash details", .serialized)
final class CrashDetailsTests {
    private let domain: String
    private let defaults: UserDefaults
    private static let binaries: Set<String> = ["BerryDB", "libswiftCore.dylib"]
    private static let moment = Date(timeIntervalSince1970: 1_797_000_000)
    private static let time = moment..<moment
    private static let build = "0BA28CE2-8718-3CB3-BEF4-6DD44464EBE2"

    init() throws {
        let domain = "CrashDetailsTests-\(UUID().uuidString)"
        self.domain = domain
        defaults = try #require(UserDefaults(suiteName: domain))
    }

    deinit { UserDefaults.standard.removePersistentDomain(forName: domain) }

    private static func stack(of names: [String], crashed: Bool, address: Int = 4_300_000_000) -> [String: Any] {
        var frames: [[String: Any]] = []
        for (index, name) in names.enumerated().reversed() {
            var frame: [String: Any] = [
                "binaryName": name, "binaryUUID": build, "address": address + index,
                "offsetIntoBinaryTextSegment": 256 + index, "sampleCount": 1,
            ]
            if !frames.isEmpty { frame["subFrames"] = frames }
            frames = [frame]
        }
        return ["threadAttributed": crashed, "callStackRootFrames": frames]
    }

    /// The shape of `MXCrashDiagnostic.dictionaryRepresentation()`, as
    /// MetricKit of macOS 27.3 fills it.
    private static func diagnostic(
        _ changes: [String: Any] = [:], stacks: [[String: Any]]? = nil
    ) -> [AnyHashable: Any] {
        let other = Self.stack(of: ["libOther.dylib"], crashed: false)
        let crashed = Self.stack(of: ["libswiftCore.dylib", "BerryDB"], crashed: true)
        let threads: [[String: Any]] = stacks ?? [other, crashed]
        var facts: [String: Any] = [
            "appVersion": "1.3.0", "appBuildVersion": "42", "osVersion": "macOS 15.3 (24D60)", "deviceType": "Mac15,3",
            "platformArchitecture": "arm64e", "regionFormat": "VN", "bundleIdentifier": "dev.berrydb", "pid": 77,
            "exceptionType": 6, "exceptionCode": 1, "signal": 5,
            "terminationReason": "Namespace SIGNAL, Code 5 Trace/BPT trap: 5",
        ]
        facts.merge(changes) { _, new in new }
        let tree: [String: Any] = ["callStackPerThread": true, "callStacks": threads]
        return ["version": "1.0.0", "callStackTree": tree, "diagnosticMetaData": facts]
    }

    private static func details(
        _ changes: [String: Any] = [:], stacks: [[String: Any]]? = nil, recorded: Range<Date> = CrashDetailsTests.time
    ) throws -> CrashDetails {
        try #require(CrashDetails(diagnostic(changes, stacks: stacks), recorded: recorded, binaries: binaries))
    }

    // MARK: The text

    @Test func theTextNamesTheVersionsAndTheThreadThatCrashed() throws {
        let raised = ["exceptionName": "NSRangeException"]
        #expect(try Self.details(["objectiveCexceptionReason": raised]).text == """
        BerryDB 1.3.0 (42)
        macOS 15.3 (24D60), Mac15,3, arm64e
        Recorded 2026-12-11T14:40:00Z
        Exception type 6, code 1
        Signal 5, SIGTRAP
        Termination SIGNAL, code 5
        Exception NSRangeException

        Crashed thread
        0  libswiftCore.dylib + 0x100
        1  BerryDB + 0x101

        Binaries
        libswiftCore.dylib  \(Self.build)
        BerryDB  \(Self.build)

        """)
    }

    /// A private word in every field that holds text, known or not.
    @Test func noTextOfTheRecordIsTakenOver() throws {
        let secret = "minh"
        let exception: [String: Any] = [
            "exceptionName": secret, "composedMessage": "SELECT \(secret)", "formatString": secret, "arguments": [secret],
            "className": secret, "exceptionType": secret, "later": secret,
        ]
        var crashed = Self.stack(of: ["/Users/\(secret)/lib\(secret).dylib", secret], crashed: true)
        crashed["threadName"] = secret
        var changes: [String: Any] = [
            "objectiveCexceptionReason": exception, "later": secret, "virtualMemoryRegionInfo": "/Users/\(secret)",
            "terminationReason": "Namespace DYLD, Code 1 Library not loaded: /Users/\(secret)/a.dylib",
        ]
        for field in ["appVersion", "appBuildVersion", "osVersion", "deviceType", "platformArchitecture", "regionFormat", "bundleIdentifier"] {
            changes[field] = secret
        }
        #expect(try Self.details(changes, stacks: [crashed]).text == """
        BerryDB ? (?)
        ?, ?, ?
        Recorded 2026-12-11T14:40:00Z
        Exception type 6, code 1
        Signal 5, SIGTRAP
        Termination DYLD, code 1

        Crashed thread
        0  other-1 + 0x100
        1  other-1 + 0x101

        Binaries
        other-1  \(Self.build)

        """)
        let unknown = try Self.details(["terminationReason": "Namespace MINH, Code 1"])
        #expect(!unknown.text.contains("MINH") && !unknown.text.contains("Termination"))
    }

    @Test func aFieldOfAnotherTypeOrShapeIsLeftOut() throws {
        let frame: [String: Any] = ["binaryName": 5, "binaryUUID": "minh", "offsetIntoBinaryTextSegment": "minh"]
        let stack: [String: Any] = ["threadAttributed": true, "callStackRootFrames": [frame]]
        let text = try Self.details(["osVersion": 15, "terminationReason": 3, "appVersion": "1.3.0 minh"], stacks: [stack]).text
        #expect(text.contains("BerryDB ? (42)\n?, Mac15,3"))
        #expect(text.contains("\n0  other-1 + 0x0\n") && text.hasSuffix("\nother-1  ?\n"))
        #expect(!text.contains("minh"))
        #expect(CrashDetails([:], recorded: Self.time, binaries: []) != nil)
    }

    @Test func onlyLibrariesOfMacOSAndOfTheAppAreNamed() {
        let images = [
            "/System/Library/Frameworks/AppKit.framework/Versions/C/AppKit", "/usr/lib/libobjc.A.dylib",
            "/Users/minh/BerryDB.app/Contents/MacOS/BerryDB", "/Users/minh/libminh.dylib", "/usr/local/lib/libacme.dylib",
            "/Users/minh/BerryDB.app.old/Contents/MacOS/Old", "/System/Volumes/Data/Users/minh/libhome.dylib",
        ]
        let names = CrashDetails.knownBinaries(images: images, app: "/Users/minh/BerryDB.app")
        #expect(names == ["dyld", "AppKit", "libobjc.A.dylib", "BerryDB"])
        let home = "/System/Volumes/Data/Users/minh/"
        let own = CrashDetails.knownBinaries(images: [home + "B.app/Contents/MacOS/BerryDB", home + "libhome.dylib"], app: home + "B.app")
        #expect(own == ["dyld", "BerryDB"])
        #expect(CrashDetails.knownBinaries().contains("AppKit"))
    }

    /// As after a function that called itself without end.
    @Test func aDeepStackIsCutInTheMiddle() throws {
        let deep = Self.stack(of: Array(repeating: "BerryDB", count: 5_000), crashed: true)
        let text = try Self.details(stacks: [deep]).text
        #expect(text.contains("\n149  BerryDB + 0x195\n... 4800 calls left out ...\n4950  BerryDB"))
        #expect(text.contains("\n4999  BerryDB + 0x1487\n"))
        #expect(text.utf8.count < 65_536)
        let whole = Self.stack(of: Array(repeating: "BerryDB", count: 200), crashed: true)
        #expect(try !Self.details(stacks: [whole]).text.contains("left out"))
    }

    @Test func allThreadsAreShownWhenNoneIsMarked() throws {
        let stacks = [Self.stack(of: ["BerryDB"], crashed: false), Self.stack(of: ["BerryDB"], crashed: false)]
        let text = try Self.details(stacks: stacks).text
        #expect(text.components(separatedBy: "\nThread\n").count == 3)
        #expect(!text.contains("Crashed thread"))
    }

    /// The details can come long after the crash, over an app that runs.
    @Test func theTextAndTheNoticeSayWhenItWas() throws {
        let day = Self.moment..<Self.moment.addingTimeInterval(86_400)
        let crash = try Self.details(recorded: day)
        #expect(crash.text.contains("\nRecorded between 2026-12-11T14:40:00Z and 2026-12-12T14:40:00Z\n"))
        // The time does not make it another crash.
        #expect(try crash.id == Self.details().id)
        let style = Date.IntervalFormatStyle(
            date: .abbreviated, time: .shortened, locale: Locale(identifier: "de_DE"),
            calendar: Calendar(identifier: .gregorian), timeZone: .gmt
        )
        let moment = CrashNotice.sentence(Self.time, style: style)
        let span = CrashNotice.sentence(day, style: style)
        #expect(moment.contains("(\(style.format(Self.time)))") && moment.contains("14:40"))
        #expect(span.contains("(\(style.format(day)))") && span != moment)
    }

    /// macOS can mark a thread as the one that crashed and leave it empty.
    @Test func aMarkedThreadWithoutCallsDoesNotHideTheOthers() throws {
        let empty: [String: Any] = ["threadAttributed": true, "callStackRootFrames": [[String: Any]]()]
        let other = Self.stack(of: ["BerryDB"], crashed: false)
        let text = try Self.details(stacks: [empty, other]).text
        #expect(text.contains("\nThread\n0  BerryDB + 0x100\n") && !text.contains("Crashed thread"))
        let bare = try Self.details(stacks: [empty]).text
        #expect(bare.hasSuffix("\n\nThe record holds no calls.\n") && !bare.contains("Crashed thread"))
    }

    // MARK: What is a crash

    @Test func anAppThatWasEndedDidNotCrash() {
        @MainActor func isCrash(_ changes: [String: Any]) -> Bool {
            CrashDetails(Self.diagnostic(changes), recorded: Self.time, binaries: []) != nil
        }
        // A restart of the Mac, Force Quit, and an update of the running app.
        #expect(!isCrash(["signal": 15, "exceptionType": 10]))
        #expect(!isCrash(["signal": 9, "exceptionType": 10]))
        #expect(!isCrash(["signal": 9, "exceptionType": 1, "terminationReason": "Namespace CODESIGNING, Code 2"]))
        #expect(isCrash(["signal": 11, "exceptionType": 1]))
        #expect(isCrash(["signal": 9, "exceptionType": 12]))
    }

    @Test func theSameFaultInAnotherRunIsAnotherCrash() throws {
        let first = try Self.details()
        #expect(try Self.details() == first)
        let otherProcess = try Self.details(["pid": 78])
        #expect(otherProcess.text == first.text && otherProcess.id != first.id)
        let moved = try Self.details(stacks: [Self.stack(of: ["libswiftCore.dylib", "BerryDB"], crashed: true, address: 5_000)])
        #expect(moved.text == first.text && moved.id != first.id)
    }

    /// No test starts the app itself, and without this line it never hears of
    /// a crash.
    @Test func theAppListensFromItsStart() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let app = try String(contentsOf: root.appendingPathComponent("App/Sources/BerryDBApp.swift"), encoding: .utf8)
        let lines = app.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        #expect(lines.contains("CrashReports.shared.start()"))
    }

    // MARK: Keeping and dismissing

    @Test func theDetailsStayUntilTheyAreDismissedAndDoNotReturn() throws {
        let crash = try Self.details()
        let first = CrashReports(defaults: defaults)
        #expect(first.details == nil)
        first.receive([crash])
        #expect(first.details == crash)

        let second = CrashReports(defaults: defaults)
        #expect(second.details == crash)
        second.dismiss(crash)
        #expect(second.details == nil && defaults.object(forKey: AppPreference.crashDetails) == nil)
        second.receive([crash])
        #expect(second.details == nil)

        let third = CrashReports(defaults: defaults)
        third.receive([crash])
        #expect(third.details == nil)
        // The same fault once more, in a later run.
        try third.receive([Self.details(["pid": 78])])
        #expect(third.details?.text == crash.text)
    }

    @Test func dismissingLeavesACrashThatWasNotShown() throws {
        let reports = CrashReports(defaults: defaults)
        let old = try Self.details()
        let new = try Self.details(["pid": 78, "signal": 11])
        reports.receive([old])
        reports.receive([new])
        reports.dismiss(old)
        #expect(reports.details == new)
    }

    @Test func offKeepsNothing() throws {
        let reports = CrashReports(defaults: defaults)
        #expect(reports.isOn)
        let crash = try Self.details()
        reports.receive([crash])
        reports.isOn = false
        #expect(reports.details == nil && defaults.object(forKey: AppPreference.crashDetails) == nil)
        let later = try Self.details(["pid": 78])
        reports.receive([later])
        #expect(reports.details == nil && defaults.object(forKey: AppPreference.crashDetails) == nil)
        reports.isOn = true
        reports.receive([crash, later])
        #expect(reports.details == nil)
        #expect(CrashReports(defaults: defaults).isOn)
        // All that stays is a hash of each crash, and nothing of the report.
        let hashes = try #require(defaults.stringArray(forKey: AppPreference.receivedCrashes))
        #expect(hashes == [crash.id, later.id])
        #expect(hashes.allSatisfy { $0.count == 64 && $0.allSatisfy(\.isHexDigit) })
    }

    // MARK: The screen

    @Test func whatIsShownIsCopiedAndSaved() throws {
        let text = try Self.details().text
        #expect(PlanDocumentView.lines(of: text) == text)
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        CrashDetailsSheet.copy(text, to: pasteboard)
        #expect(pasteboard.string(forType: .string) == text)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).txt")
        defer { try? FileManager.default.removeItem(at: file) }
        try CrashDetailsSheet.write(text, to: file)
        #expect(try Data(contentsOf: file) == Data(text.utf8))
    }

    /// A workspace window, with the height that its content has.
    @MainActor private final class Workspace {
        let window: NSWindow
        private(set) var contentHeight: CGFloat = 0

        init(_ reports: CrashReports) {
            let window = NSWindow(
                contentRect: CGRect(x: 0, y: 0, width: 600, height: 400),
                styleMask: [.titled, .closable], backing: .buffered, defer: false
            )
            self.window = window
            window.isReleasedWhenClosed = false
            let content = GeometryReader { [weak self] room in
                Color.clear.onChange(of: room.size.height, initial: true) { [weak self] _, height in self?.contentHeight = height }
            }
            let host = NSHostingView(rootView: content.crashNotice(reports, in: { [weak window] in window }))
            // The window keeps its size, as one that a person sized does.
            host.sizingOptions = []
            window.contentView = host
        }

        func wait(until isDone: @MainActor (CGFloat) -> Bool) async throws {
            try await CrashDetailsTests.wait(window) { isDone(contentHeight) }
        }
    }

    private static func wait(_ window: NSWindow, until isDone: @MainActor () -> Bool) async throws {
        for _ in 0..<30_000 where !isDone() {
            window.contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private static func splitViews(in view: NSView?) -> [NSSplitView] {
        var found: [NSSplitView] = []
        if let split = view as? NSSplitView { found.append(split) }
        for child in view?.subviews ?? [] { found += splitViews(in: child) }
        return found
    }

    /// The details arrive after the windows opened. The notice takes a line
    /// above the content, in one window only.
    @Test func oneWindowShowsTheNoticeAndTheNextTakesOver() async throws {
        let reports = CrashReports(defaults: defaults)
        let first = Workspace(reports)
        try await first.wait { reports.windows.count == 1 && $0 == 400 }
        let second = Workspace(reports)
        defer { for workspace in [first, second] { workspace.window.contentView = nil } }
        try await second.wait { reports.windows.count == 2 && $0 == 400 }
        #expect(reports.windows.count == 2)
        #expect(first.contentHeight == 400 && second.contentHeight == 400)

        try reports.receive([Self.details()])
        try await first.wait { $0 < 400 }
        #expect(first.contentHeight < 390 && first.contentHeight > 300)
        #expect(second.contentHeight == 400)

        first.window.close()
        try await second.wait { _ in reports.windows.count == 1 }
        #expect(reports.windows.count == 1)
        try await second.wait { $0 < 400 }
        #expect(second.contentHeight < 390)

        reports.dismiss(try #require(reports.details))
        try await second.wait { $0 == 400 }
        #expect(second.contentHeight == 400)
    }

    /// The assistant is shown by building the content of the window anew.
    @Test func openingTheAssistantLeavesTheNoticeInItsWindow() async throws {
        let reports = CrashReports(defaults: defaults)
        let first = try WorkspacePanes.openSmallestWindow(WorkspaceViewModel(storePath: ":memory:"), crashReports: reports).window
        defer { first.orderOut(nil); first.contentViewController = nil }
        try await Self.wait(first) { reports.windows.count == 1 }
        let second = try WorkspacePanes.openSmallestWindow(WorkspaceViewModel(storePath: ":memory:"), crashReports: reports).window
        defer { second.orderOut(nil); second.contentViewController = nil }
        try await Self.wait(second) { reports.windows.count == 2 }
        let windows = reports.windows
        #expect(windows.count == 2)

        let columns = Self.splitViews(in: first.contentView).count
        #expect(WindowCloseObserver.showAssistant(in: [first]))
        try await Self.wait(first) { Self.splitViews(in: first.contentView).count > columns }
        #expect(reports.windows == windows)

        // The notice takes a line above the assistant as well.
        let assistant = try #require(Self.splitViews(in: first.contentView).last)
        @MainActor func isBelowALine() -> Bool {
            let top = assistant.convert(assistant.bounds, to: nil).maxY
            return top < first.contentLayoutRect.maxY - 10
        }
        try await Self.wait(first) { !isBelowALine() }
        #expect(!isBelowALine())
        try reports.receive([Self.details()])
        try await Self.wait(first) { isBelowALine() }
        #expect(isBelowALine())
        #expect(reports.windows == windows)
    }

    @Test(.enabled(if: ViewSnapshot.folder != nil)) func pictures() async throws {
        let reports = CrashReports(defaults: defaults)
        let deep = Self.stack(of: Array(repeating: "BerryDB", count: 260), crashed: true)
        let crash = try Self.details(stacks: [deep])
        reports.receive([crash])
        let content = Text(verbatim: "No connection").frame(maxWidth: .infinity, maxHeight: .infinity)
            .crashNotice(reports, in: { nil })
        try await ViewSnapshot.write("crash-notice", size: CGSize(width: 700, height: 200), content)
        try await ViewSnapshot.write("crash-notice-narrow", size: CGSize(width: 320, height: 200), content)
        let sheet = CrashDetailsSheet(details: crash.text, onDelete: {})
        try await ViewSnapshot.write("crash-sheet", size: CGSize(width: 580, height: 460), sheet)
        try await ViewSnapshot.write("crash-sheet-narrow", size: CGSize(width: 460, height: 340), sheet)
    }
}
