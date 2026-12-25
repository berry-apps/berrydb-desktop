import AppKit
import SwiftUI
import Testing

@testable import BerryUI

@MainActor
@Suite("Crash details", .serialized)
struct CrashDetailsTests {
    /// The shape of `MXCrashDiagnostic.dictionaryRepresentation()`, with
    /// something private in every field that can hold free text.
    private static func diagnostic(signal: Int = 5, frames: Int = 2) -> [AnyHashable: Any] {
        var stack: [[AnyHashable: Any]] = []
        for index in (0..<frames).reversed() {
            var frame: [AnyHashable: Any] = [
                "binaryName": index == 0 ? "libswiftCore.dylib" : "/Users/minh/Applications/BerryDB", "binaryUUID": "00000000-0000-0000-0000-000000000000",
                "address": 4_300_000_000, "offsetIntoBinaryTextSegment": 100 + index, "sampleCount": 1,
            ]
            if !stack.isEmpty { frame["subFrames"] = stack }
            stack = [frame]
        }
        let other: [String: Any] = ["binaryName": "libOther.dylib", "offsetIntoBinaryTextSegment": 7]
        return [
            "version": "1.0.0",
            "callStackTree": [
                "callStackPerThread": true,
                "callStacks": [
                    ["threadAttributed": false, "callStackRootFrames": [other]],
                    ["threadAttributed": true, "callStackRootFrames": stack],
                ],
            ],
            "diagnosticMetaData": [
                "appVersion": "1.3.0", "appBuildVersion": "42", "osVersion": "macOS 15.3 (24D60)", "deviceType": "Mac15,3",
                "platformArchitecture": "arm64", "regionFormat": "VN", "exceptionType": 6, "exceptionCode": 1, "signal": signal,
                "terminationReason": "Namespace DYLD, Code 1 Library not loaded: /Users/minh/secret.dylib",
                "virtualMemoryRegionInfo": "0 is not in any region: /Users/minh",
                "objectiveCexceptionReason": [
                    "exceptionName": "NSRangeException", "composedMessage": "SELECT * FROM patients", "formatString": "%@",
                    "arguments": ["db.internal", "hunter2"], "className": "NSException", "exceptionType": "minh",
                ],
            ],
        ]
    }

    @Test func theTextNamesTheVersionsAndTheThreadThatCrashed() {
        #expect(CrashDetails.text(of: Self.diagnostic()) == """
        BerryDB 1.3.0 (42)
        macOS 15.3 (24D60), Mac15,3, arm64
        Exception type 6, code 1
        Signal 5, Trace/BPT trap: 5
        Termination: Namespace DYLD, Code 1
        Exception: NSRangeException

        Crashed thread
        0  libswiftCore.dylib + 100
        1  BerryDB + 101

        Binaries
        BerryDB  00000000-0000-0000-0000-000000000000
        libswiftCore.dylib  00000000-0000-0000-0000-000000000000

        """)
    }

    @Test func nothingPrivateIsInTheText() throws {
        let text = try #require(CrashDetails.text(of: Self.diagnostic()))
        for word in ["minh", "Users", "patients", "SELECT", "db.internal", "hunter2", "secret"] {
            #expect(!text.contains(word), "\(word)")
        }
    }

    /// As after a function that called itself without end.
    @Test func aDeepStackIsReadToItsEnd() throws {
        let text = try #require(CrashDetails.text(of: Self.diagnostic(frames: 5_000)))
        #expect(text.contains("\n4999  BerryDB + 5099\n"))
    }

    @Test func anAppThatWasEndedDidNotCrash() {
        #expect(CrashDetails.text(of: Self.diagnostic(signal: 9)) == nil)
        #expect(CrashDetails.text(of: Self.diagnostic(signal: 15)) == nil)
        #expect(CrashDetails.text(of: [:]) != nil)
    }

    @Test func theDetailsStayUntilTheyAreDismissed() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let defaults = try #require(UserDefaults(suiteName: "CrashDetailsTests-\(UUID().uuidString)"))
        func launch() -> CrashReports {
            let reports = CrashReports(defaults: defaults)
            reports.open(in: folder)
            return reports
        }
        let first = launch()
        #expect(first.details == nil)
        first.receive("one")
        #expect(first.details == "one")
        let second = launch()
        #expect(second.details == "one")
        second.dismiss()
        #expect(second.details == nil && launch().details == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)

        defaults.set(false, forKey: AppPreference.showsCrashDetails)
        second.receive("two")
        #expect(second.details == nil && launch().details == nil)
    }

    /// A connection can be opened while the notice is shown.
    @Test func theNoticeTakesItsPlaceAboveTheContent() throws {
        let reports = CrashReports()
        var heights: [CGFloat] = []
        func height() -> CGFloat {
            let content = GeometryReader { room in
                Color.clear.onAppear { heights.append(room.size.height) }
            }
            let host = NSHostingView(rootView: content.crashNotice(reports).frame(width: 600, height: 400))
            host.frame = CGRect(x: 0, y: 0, width: 600, height: 400)
            let window = NSWindow(contentRect: host.frame, styleMask: [], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            defer { window.contentView = nil }
            host.layoutSubtreeIfNeeded()
            return heights.last ?? 0
        }
        #expect(height() == 400)
        reports.receive("details")
        let below = height()
        #expect(below < 380 && below > 300)
    }

    @Test(.enabled(if: ViewSnapshot.folder != nil)) func pictures() async throws {
        let reports = CrashReports()
        let text = try #require(CrashDetails.text(of: Self.diagnostic(frames: 30)))
        reports.receive(text)
        let content = Text(verbatim: "No Active Connection").frame(maxWidth: .infinity, maxHeight: .infinity)
        try await ViewSnapshot.write("crash-notice", size: CGSize(width: 700, height: 200), content.crashNotice(reports))
        try await ViewSnapshot.write("crash-notice-narrow", size: CGSize(width: 340, height: 200), content.crashNotice(reports))
        try await ViewSnapshot.write("crash-sheet", size: CGSize(width: 560, height: 420), CrashDetailsSheet(details: text, onDelete: {}))
    }
}
