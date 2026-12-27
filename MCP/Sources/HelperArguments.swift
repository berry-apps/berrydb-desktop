import Foundation

/// The command line of `berrydb-mcp`: `--project <uuid|name>`, optional and
/// given at most once, and in a build for tests `--socket-path <absolute path>`,
/// which points the helper at a relay other than the app's and exists for
/// tests.
///
/// Neither value is a secret; both are visible in the process list. An
/// explicit project is a selection input, not an authorization: the app
/// still verifies the project on every request.
public struct HelperArguments: Equatable {
    /// The `--project` value trimmed of surrounding whitespace, passed on to
    /// the app, which reads it as a project ID or name; nil lets the host's
    /// roots or the working directory decide.
    public let project: String?
    /// The socket to connect to instead of the app's; always absolute.
    public let socketPath: String?

    public init(project: String?, socketPath: String?) {
        self.project = project
        self.socketPath = socketPath
    }

    /// Whether this build knows `--socket-path`: a debug build, and the one
    /// that `.github/workflows/release-mode-tests.yml` tests.
    #if DEBUG || BERRYDB_RELEASE_TESTS
    public static let hasSocketFlag = true
    #else
    public static let hasSocketFlag = false
    #endif

    /// Parses the arguments that follow the executable name. Any argument
    /// other than the flags and their values is rejected rather than
    /// ignored, so a misspelled flag in a host configuration fails loudly
    /// instead of silently serving a different project.
    public static func parse(_ arguments: [String], hasSocketFlag: Bool = Self.hasSocketFlag) throws -> HelperArguments {
        var project: String?
        var socketPath: String?
        var remaining = arguments[...]
        while let flag = remaining.popFirst() {
            switch flag {
            case "--project":
                guard project == nil else { throw HelperArgumentsError.repeated(flag) }
                guard let value = remaining.popFirst() else { throw HelperArgumentsError.missingValue(flag) }
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { throw HelperArgumentsError.invalidProject }
                project = trimmed
            case "--socket-path" where hasSocketFlag:
                guard socketPath == nil else { throw HelperArgumentsError.repeated(flag) }
                guard let value = remaining.popFirst() else { throw HelperArgumentsError.missingValue(flag) }
                guard value.hasPrefix("/") else { throw HelperArgumentsError.relativeSocketPath }
                socketPath = value
            default:
                throw rejection(of: flag)
            }
        }
        return HelperArguments(project: project, socketPath: socketPath)
    }

    /// The error for an argument that is no flag of this build. A stray positional
    /// argument is not echoed at all, and of a flag only the leading run of
    /// ASCII letters and hyphens is kept, plus an `=` that directly follows
    /// it, because the rest of `--socket-path=<path>`, `--socket-path<path>`
    /// or `-s<path>` may be a local path, and the error is printed on
    /// standard error.
    private static func rejection(of argument: String) -> HelperArgumentsError {
        guard argument.hasPrefix("-") else { return .positional }
        let name = argument.prefix { $0 == "-" || ($0.isASCII && $0.isLetter) }
        let equals = argument.dropFirst(name.count).first == "=" ? "=" : ""
        return .unknown(name + equals)
    }
}

/// Why a command line was rejected. `description` is the text printed after
/// `berrydb-mcp: ` on standard error; it names at most the offending flag and
/// never carries a value given on the command line.
public enum HelperArgumentsError: Error, Equatable, CustomStringConvertible {
    /// An argument that starts with `-` but is neither flag, cut to the
    /// characters a flag name can have.
    case unknown(String)
    /// An argument that is not a flag, such as a stray value.
    case positional
    case missingValue(String)
    case repeated(String)
    case invalidProject
    case relativeSocketPath

    public var description: String {
        switch self {
        case let .unknown(argument):
            return "unknown argument '\(argument)'"
        case .positional:
            return "unexpected positional argument"
        case let .missingValue(flag):
            return "missing value for \(flag)"
        case let .repeated(flag):
            return "\(flag) given more than once"
        case .invalidProject:
            return "--project expects a project UUID or name"
        case .relativeSocketPath:
            return "--socket-path expects an absolute path"
        }
    }
}
