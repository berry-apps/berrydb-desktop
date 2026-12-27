import BerryDBMCP
import Foundation
import Testing

struct HelperArgumentsTests {
    private let project = UUID(uuidString: "6F9619FF-8B86-D011-B42D-00C04FC964FF")!

    @Test
    func noArgumentsSelectsNothingExplicitly() throws {
        #expect(try HelperArguments.parse([]) == HelperArguments(project: nil, socketPath: nil))
    }

    @Test
    func projectAndSocketPathAreParsedInEitherOrder() throws {
        let expected = HelperArguments(project: project.uuidString, socketPath: "/tmp/mcp.sock")

        #expect(
            try HelperArguments.parse(["--project", project.uuidString, "--socket-path", "/tmp/mcp.sock"])
                == expected
        )
        #expect(
            try HelperArguments.parse(["--socket-path", "/tmp/mcp.sock", "--project", project.uuidString])
                == expected
        )
    }

    /// The flag of the tests is an unknown argument in a release build, and
    /// its path is not repeated.
    @Test
    func aBuildWithoutTheSocketFlagRefusesIt() throws {
        #expect(throws: HelperArgumentsError.unknown("--socket-path")) {
            try HelperArguments.parse(["--socket-path", "/tmp/mcp.sock"], hasSocketFlag: false)
        }
        #expect(
            try HelperArguments.parse(["--project", "shop"], hasSocketFlag: false)
                == HelperArguments(project: "shop", socketPath: nil)
        )
    }

    @Test
    func eachFlagIsOptional() throws {
        #expect(
            try HelperArguments.parse(["--project", project.uuidString.lowercased()])
                == HelperArguments(project: project.uuidString.lowercased(), socketPath: nil)
        )
        #expect(
            try HelperArguments.parse(["--socket-path", "/var/mcp.sock"])
                == HelperArguments(project: nil, socketPath: "/var/mcp.sock")
        )
    }

    /// The app chooses the store, so the flag that once named one is now
    /// refused like any unknown flag rather than silently ignored.
    @Test
    func storePathIsNoLongerAccepted() {
        #expect(throws: HelperArgumentsError.unknown("--store-path")) {
            try HelperArguments.parse(["--store-path", "/tmp/store.sqlite"])
        }
    }

    @Test
    func unknownFlagIsRejected() {
        #expect(throws: HelperArgumentsError.unknown("--verbose")) {
            try HelperArguments.parse(["--verbose"])
        }
        #expect(throws: HelperArgumentsError.unknown("-v")) {
            try HelperArguments.parse(["-v"])
        }
    }

    /// An `=` form or a stray value may carry a store path; the error keeps
    /// only the flag name, or nothing of a positional argument.
    @Test
    func rejectedArgumentsNeverCarryTheirValue() {
        #expect(throws: HelperArgumentsError.unknown("--socket-path=")) {
            try HelperArguments.parse(["--socket-path=/Users/me/mcp.sock"])
        }
        #expect(throws: HelperArgumentsError.positional) {
            try HelperArguments.parse(["--project", project.uuidString, "/Users/me/mcp.sock"])
        }
    }

    /// A value written straight after a flag, with no `=` or space, is cut
    /// off at the first character that cannot be part of a flag name.
    @Test
    func valueAttachedToAFlagIsNeverEchoed() {
        #expect(throws: HelperArgumentsError.unknown("--socket-path")) {
            try HelperArguments.parse(["--socket-path/Users/me/mcp.sock"])
        }
        #expect(throws: HelperArgumentsError.unknown("-s")) {
            try HelperArguments.parse(["-s/Users/me/mcp.sock"])
        }
        #expect(throws: HelperArgumentsError.unknown("--socket-path=")) {
            try HelperArguments.parse(["--socket-path=~/mcp.sock"])
        }
    }

    @Test
    func flagWithoutValueIsRejected() {
        #expect(throws: HelperArgumentsError.missingValue("--project")) {
            try HelperArguments.parse(["--project"])
        }
        #expect(throws: HelperArgumentsError.missingValue("--socket-path")) {
            try HelperArguments.parse(["--project", project.uuidString, "--socket-path"])
        }
    }

    @Test
    func repeatedFlagIsRejected() {
        #expect(throws: HelperArgumentsError.repeated("--project")) {
            try HelperArguments.parse(["--project", project.uuidString, "--project", UUID().uuidString])
        }
        #expect(throws: HelperArgumentsError.repeated("--project")) {
            try HelperArguments.parse(["--project", "Billing", "--project", "Ledger"])
        }
        #expect(throws: HelperArgumentsError.repeated("--project")) {
            try HelperArguments.parse(["--project", "Billing", "--project", project.uuidString])
        }
        #expect(throws: HelperArgumentsError.repeated("--socket-path")) {
            try HelperArguments.parse(["--socket-path", "/a.sock", "--socket-path", "/b.sock"])
        }
    }

    /// The value is passed on to the app trimmed of surrounding whitespace;
    /// the app decides whether it names a project by ID or by name, as it
    /// does for every helper.
    @Test
    func projectIsTrimmedAndPassedOnAsGiven() throws {
        func parsed(_ value: String) throws -> String? {
            try HelperArguments.parse(["--project", value]).project
        }
        #expect(try parsed(project.uuidString) == project.uuidString)
        #expect(try parsed(" \(project.uuidString)\n") == project.uuidString)
        #expect(try parsed("  Shop Ops \n") == "Shop Ops")
    }

    @Test
    func projectNameMustNotBeBlank() {
        #expect(throws: HelperArgumentsError.invalidProject) {
            try HelperArguments.parse(["--project", ""])
        }
        #expect(throws: HelperArgumentsError.invalidProject) {
            try HelperArguments.parse(["--project", " \t\n"])
        }
    }

    /// The value after `--project` is taken as given, even when it looks
    /// like a flag; what follows it is then rejected as a stray argument.
    @Test
    func aFlagAfterProjectIsTakenAsItsValue() {
        #expect(throws: HelperArgumentsError.positional) {
            try HelperArguments.parse(["--project", "--socket-path", "/tmp/mcp.sock"])
        }
    }

    @Test
    func socketPathMustBeAbsolute() {
        #expect(throws: HelperArgumentsError.relativeSocketPath) {
            try HelperArguments.parse(["--socket-path", "mcp.sock"])
        }
        #expect(throws: HelperArgumentsError.relativeSocketPath) {
            try HelperArguments.parse(["--socket-path", "~/mcp.sock"])
        }
        #expect(throws: HelperArgumentsError.relativeSocketPath) {
            try HelperArguments.parse(["--socket-path", ""])
        }
    }

    @Test
    func errorMessagesNameTheOffendingFlag() {
        #expect(HelperArgumentsError.unknown("--verbose").description == "unknown argument '--verbose'")
        #expect(HelperArgumentsError.positional.description == "unexpected positional argument")
        #expect(HelperArgumentsError.missingValue("--project").description == "missing value for --project")
        #expect(HelperArgumentsError.repeated("--project").description == "--project given more than once")
        #expect(HelperArgumentsError.invalidProject.description == "--project expects a project UUID or name")
        #expect(HelperArgumentsError.relativeSocketPath.description == "--socket-path expects an absolute path")
    }
}
