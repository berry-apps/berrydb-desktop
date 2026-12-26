import CryptoKit
import Foundation
import MachO

/// What macOS recorded about a crash, as the one text that is shown, copied
/// and saved.
///
/// It is built from an allow list. The message of an exception, the text
/// after a termination code and the description of the memory region can quote
/// a statement, a value, a host or a path in the home folder, and are left
/// out. A field that is used has to have its known shape.
struct CrashDetails: Codable, Equatable, Sendable {
    /// Tells this crash from every other one, also from the same fault in
    /// another run, whose process and addresses differ.
    let id: String
    let text: String
    /// The time in which the crash lies: MetricKit gives only the time that a
    /// whole payload covers (MXDiagnosticPayload.h). The two ends can be the
    /// same moment.
    let recorded: Range<Date>

    /// - Parameters:
    ///   - diagnostic: `MXCrashDiagnostic.dictionaryRepresentation()`. Its JSON
    ///     form is no use here: it is nil from about 255 frames on, as after a
    ///     function that calls itself without end (observed on macOS 27.3).
    ///   - recorded: the time that the payload of the diagnostic covers.
    ///   - binaries: the names that may appear, `knownBinaries()`.
    /// - Returns: nil when the app was ended from outside and did not crash.
    init?(_ diagnostic: [AnyHashable: Any], recorded: Range<Date>, binaries: Set<String>) {
        let facts = diagnostic["diagnosticMetaData"] as? [AnyHashable: Any] ?? [:]
        let signal = Self.number(facts["signal"])
        let exceptionType = Self.number(facts["exceptionType"])
        guard Self.isCrash(signal: signal, exceptionType: exceptionType) else { return nil }

        let version = Self.word(facts["appVersion"], #/[0-9][0-9A-Za-z.+\-]*/#)
        let build = Self.word(facts["appBuildVersion"], #/[0-9][0-9A-Za-z.+\-]*/#)
        let system = Self.word(facts["osVersion"], #/(?:macOS|Mac OS X) [0-9.]+ \([0-9A-Za-z]+\)/#)
        let model = Self.word(facts["deviceType"], #/[A-Za-z]+[0-9]+,[0-9]+/#)
        let processor = Self.word(facts["platformArchitecture"], #/arm64e?|x86_64h?/#)
        var lines = ["BerryDB \(version) (\(build))", "\(system), \(model), \(processor)"]
        // In UTC, so that it can be compared with any log.
        let start = recorded.lowerBound.formatted(.iso8601)
        let end = recorded.upperBound.formatted(.iso8601)
        let time = start == end ? end : "between \(start) and \(end)"
        lines.append("Recorded \(time)")
        if let exceptionType {
            let code = Self.number(facts["exceptionCode"]) ?? 0
            lines.append("Exception type \(exceptionType), code \(code)")
        }
        if let signal, let name = Self.crashSignals[signal] { lines.append("Signal \(signal), \(name)") }
        if let reason = Self.termination(facts["terminationReason"]) { lines.append(reason) }
        let exception = facts["objectiveCexceptionReason"] as? [AnyHashable: Any]
        if let name = exception?["exceptionName"] as? String, Self.exceptionNames.contains(name) {
            lines.append("Exception \(name)")
        }

        let threads = Self.stacks(in: diagnostic["callStackTree"], binaries: binaries)
        self.recorded = recorded
        text = (lines + Self.trace(threads)).joined(separator: "\n") + "\n"

        // Without the time: whether it is the same when macOS hands a crash
        // over again is not documented.
        var identity: [Int64] = [Self.number(facts["pid"]) ?? -1, signal ?? -1, exceptionType ?? -1]
        for thread in threads { identity += thread.frames.map(\.address) }
        let numbers: [String] = identity.map { String($0) }
        let digest = SHA256.hash(data: Data(numbers.joined(separator: " ").utf8))
        id = digest.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - The allow list

    /// The signals of a fault in the app itself. SIGTERM and SIGKILL are not
    /// among them: they come from a quit, a restart of the Mac, Force Quit,
    /// or from macOS when an update replaced the files of the running app.
    private static let crashSignals: [Int64: String] = [
        4: "SIGILL", 5: "SIGTRAP", 6: "SIGABRT", 7: "SIGEMT", 8: "SIGFPE", 10: "SIGBUS", 11: "SIGSEGV", 12: "SIGSYS",
    ]

    /// `EXC_GUARD` of mach/exception_types.h, a misused file or port. The app
    /// is then ended by SIGKILL and has crashed all the same.
    private static let guardException: Int64 = 12

    private static func isCrash(signal: Int64?, exceptionType: Int64?) -> Bool {
        guard let signal else { return true }
        return crashSignals[signal] != nil || exceptionType == guardException
    }

    /// The namespaces that end an app, of those in
    /// https://github.com/apple-oss-distributions/xnu/blob/main/bsd/sys/reason.h.
    private static let terminationNamespaces: Set<String> = [
        "SIGNAL", "CODESIGNING", "DYLD", "LIBXPC", "OBJC", "EXEC", "TCC", "COREANIMATION", "LIBSYSTEM", "FOUNDATION",
        "WATCHDOG", "METAL", "GUARD", "SANDBOX", "SECURITY", "PAC_EXCEPTION", "PORT_SPACE", "WEBKIT", "RUNNINGBOARD", "ROSETTA",
        "MEDIA", "SECINIT",
    ]

    /// The names that Foundation, AppKit and Core Animation give to their
    /// exceptions. Any other name was chosen by the code that raised it.
    private static let exceptionNames: Set<String> = [
        "NSGenericException", "NSRangeException", "NSInvalidArgumentException", "NSInternalInconsistencyException",
        "NSMallocException", "NSObjectInaccessibleException", "NSObjectNotAvailableException", "NSDestinationInvalidException",
        "NSPortTimeoutException", "NSInvalidSendPortException", "NSInvalidReceivePortException", "NSPortSendException",
        "NSPortReceiveException", "NSUnknownKeyException", "NSFileHandleOperationException", "NSParseErrorException",
        "NSArchiverArchiveInconsistency", "NSInvalidArchiveOperationException", "NSInvalidUnarchiveOperationException",
        "NSCharacterConversionException", "NSAccessibilityException",
        "CALayerInvalid", "CALayerInvalidGeometry",
    ]

    /// The names of the libraries of macOS and of the app that this process
    /// has loaded. Any other library, such as one a tool on this Mac put into
    /// the process, can have a person or a company in its name.
    static func knownBinaries(
        images: [String] = CrashDetails.loadedImages(), app: String = Bundle.main.bundlePath
    ) -> Set<String> {
        // dyld itself is not in its own list of images.
        var names: Set<String> = ["dyld"]
        for image in images {
            // The Data volume holds the home folders, and appears below
            // /System too.
            let isOnData = image.hasPrefix("/System/Volumes/Data/")
            let isInSystem = image.hasPrefix("/System/") && !isOnData
            let isKnown = isInSystem || image.hasPrefix("/usr/lib/") || image.hasPrefix(app + "/")
            if isKnown { names.insert(fileName(image)) }
        }
        return names
    }

    static func loadedImages() -> [String] {
        var images: [String] = []
        for index in 0..<_dyld_image_count() {
            if let name = _dyld_get_image_name(index) { images.append(String(cString: name)) }
        }
        return images
    }

    private static func fileName(_ path: String) -> String {
        path.split(separator: "/").last.map { String($0) } ?? ""
    }

    private static func number(_ value: Any?) -> Int64? { (value as? NSNumber)?.int64Value }

    private static func word(_ value: Any?, _ shape: Regex<Substring>) -> String {
        guard let word = value as? String, word.count <= 40, word.wholeMatch(of: shape) != nil else { return "?" }
        return word
    }

    /// The start of "Namespace DYLD, Code 1 Library not loaded: …".
    private static func termination(_ value: Any?) -> String? {
        guard let reason = value as? String,
              let start = reason.prefixMatch(of: #/Namespace ([A-Z_]+), Code (0x[0-9a-fA-F]{1,16}|[0-9]{1,20})/#)
        else { return nil }
        let namespace = String(start.output.1)
        guard terminationNamespaces.contains(namespace) else { return nil }
        return "Termination \(namespace), code \(start.output.2)"
    }

    // MARK: - The trace

    private struct Frame {
        /// Nil for a library that is not a known one.
        let binary: String?
        let build: String
        let offset: Int64
        let address: Int64
    }

    private struct Stack {
        let isCrashed: Bool
        let frames: [Frame]
    }

    /// The thread that crashed, or all of them when macOS does not say which
    /// one it was. A record can also mark a thread and hold no calls of it;
    /// the other threads are then all there is to go by.
    private static func stacks(in tree: Any?, binaries: Set<String>) -> [Stack] {
        let entries = (tree as? [AnyHashable: Any])?["callStacks"] as? [[AnyHashable: Any]] ?? []
        let all = entries.map { entry in
            Stack(isCrashed: entry["threadAttributed"] as? Bool == true, frames: frames(of: entry, binaries: binaries))
        }
        let filled = all.filter { !$0.frames.isEmpty }
        let crashed = filled.filter(\.isCrashed)
        return crashed.isEmpty ? filled : crashed
    }

    /// The innermost call comes first, and the one frame below each is its
    /// caller.
    private static func frames(of stack: [AnyHashable: Any], binaries: Set<String>) -> [Frame] {
        var calls: [Frame] = []
        var next = (stack["callStackRootFrames"] as? [[AnyHashable: Any]])?.first
        while let entry = next {
            let name = fileName(entry["binaryName"] as? String ?? "")
            let build = (entry["binaryUUID"] as? String).flatMap { UUID(uuidString: $0) }
            let known: String? = binaries.contains(name) ? name : nil
            let offset = number(entry["offsetIntoBinaryTextSegment"]) ?? 0
            let address = number(entry["address"]) ?? 0
            calls.append(Frame(binary: known, build: build?.uuidString ?? "?", offset: offset, address: address))
            next = (entry["subFrames"] as? [[AnyHashable: Any]])?.first
        }
        return calls
    }

    /// The calls, and the builds that their offsets belong to. A long stack
    /// is cut in the middle: a GitHub issue takes 65,536 characters, and an
    /// endless recursion repeats itself.
    private static func trace(_ stacks: [Stack]) -> [String] {
        if stacks.isEmpty { return ["", "The record holds no calls."] }
        var lines: [String] = []
        var others: [String] = []
        var builds: [String] = []
        for stack in stacks {
            lines += ["", stack.isCrashed ? "Crashed thread" : "Thread"]
            let first = stack.isCrashed ? 150 : 15
            let last = stack.isCrashed ? 50 : 5
            let omitted = first..<max(first, stack.frames.count - last)
            for (index, frame) in stack.frames.enumerated() {
                if index == omitted.lowerBound, !omitted.isEmpty { lines.append("... \(omitted.count) calls left out ...") }
                if omitted.contains(index) { continue }
                var name = frame.binary ?? ""
                if frame.binary == nil {
                    if !others.contains(frame.build) { others.append(frame.build) }
                    name = "other-\((others.firstIndex(of: frame.build) ?? 0) + 1)"
                }
                let offset = String(frame.offset, radix: 16)
                lines.append("\(index)  \(name) + 0x\(offset)")
                let line = "\(name)  \(frame.build)"
                if !builds.contains(line) { builds.append(line) }
            }
        }
        return builds.isEmpty ? lines : lines + ["", "Binaries"] + builds
    }
}
