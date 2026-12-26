import Darwin
import Foundation

/// A problem with the person's OpenSSH configuration, in words that name the
/// file and the line.
public struct SSHConfigProblem: Error, Equatable, Sendable, LocalizedError {
    public let message: String
    /// The file or folder BerryDB may not read, so that choosing it again
    /// can help.
    public let unreadable: String?

    public init(message: String, unreadable: String? = nil) {
        self.message = message
        self.unreadable = unreadable
    }

    public var errorDescription: String? { message }
}

/// A line of a configuration file.
struct SSHConfigPlace: Equatable, Sendable {
    let file: String
    let line: Int

    var words: String { "\(file) line \(line)" }

    func problem(_ message: String) -> SSHConfigProblem { SSHConfigProblem(message: "\(words): \(message)") }
}

/// A setting that holds for a server and that BerryDB does not use.
public struct SSHConfigUnused: Equatable, Sendable, Identifiable {
    /// The keyword as the file writes it.
    public let keyword: String
    public let value: String
    public let file: String
    public let line: Int

    public var id: String { "\(file):\(line):\(keyword)" }
}

/// The way to a server that is reached through others.
enum SSHConfigProxy: Equatable, Sendable {
    /// `ProxyJump none` or `ProxyCommand none`.
    case direct
    case jumps([SSHConfigJump])
    /// `ProxyCommand`, which is never run.
    case command(SSHConfigPlace)
}

/// One server of a `ProxyJump`.
struct SSHConfigJump: Equatable, Sendable {
    var user: String?
    var host: String
    var port: Int?
}

/// What the files say of one server, before defaults are filled in.
struct SSHConfigOptions: Equatable, Sendable {
    var hostName: String?
    var user: String?
    var port: Int?
    var identityFiles: [String] = []
    var certificateFiles: [String] = []
    var identityAgent: String?
    var proxy: SSHConfigProxy?
    var tag: String?
    var hostKeyAlias: String?
    /// Where `CanonicalizeHostname` turns another name into the host name.
    var canonicalizes: SSHConfigPlace?
    var unused: [SSHConfigUnused] = []
    /// Whether a pattern that says more than "any host" matched the name.
    var isNamed = false
}

/// Reads OpenSSH client configuration files as ssh does: `readconf.c` and
/// `match.c` of OpenSSH 10.6p1
/// (https://github.com/openssh/openssh-portable/blob/V_10_6_P1/readconf.c).
/// The first value of a setting wins, except `IdentityFile` and
/// `CertificateFile`, which add up.
///
/// It starts no program, also where ssh would: `Match exec` cannot be
/// decided, and a setting below it that would count is a problem.
struct SSHConfigReader {
    /// The person and the Mac the files are read for.
    struct Surroundings: Sendable {
        /// The real home folder, which in a sandboxed app is not
        /// `NSHomeDirectory()`.
        var home: String
        var user: String
        var userID: uid_t
        var hostName: String
        var variables: [String: String]
    }

    /// Whether the settings that follow count for the server.
    private enum Activity {
        case active, inactive
        /// Depends on something BerryDB does not find out, in words.
        case undecided(String)

        /// Inside a file that was included where `self` held.
        func containing(_ inner: Activity) -> Activity {
            switch (self, inner) {
            case (.inactive, _), (_, .inactive): .inactive
            case (.undecided, _): self
            case (.active, _): inner
            }
        }
    }

    /// `READCONF_MAX_DEPTH`.
    private static let maximumDepth = 16
    /// More files than any configuration has, so that files that include
    /// each other twice end soon.
    private static let maximumFiles = 512
    private static let maximumSize = 1 << 20

    /// Settings of an interactive session, which a tunnel does not have.
    /// They are not worth a line in the list of unused settings.
    private static let sessionOnly: Set<String> = [
        "sendenv", "setenv", "requesttty", "escapechar", "visualhostkey", "loglevel", "logverbose", "forwardx11",
        "forwardx11trusted", "forwardx11timeout", "xauthlocation", "sessiontype", "stdinnull", "forkafterauthentication",
        "enableescapecommandline", "ignoreunknown", "batchmode", "obscurekeystroketiming",
    ]

    /// Reads the names only: what cannot be decided does not matter then.
    var isListing = false
    private let surroundings: Surroundings
    /// The name asked for.
    private let original: String
    /// What `Host` compares with: the name asked for, and in the final pass
    /// the host name it stands for.
    private var host: String
    /// The host name, once the first pass has settled it.
    private var settledHost: String?
    private var isFinalPass = false
    private var wantsFinalPass = false
    private var filesRead = 0
    private var activity = Activity.active
    private(set) var options: SSHConfigOptions
    /// Every name a `Host` line gives without a pattern, in order.
    private(set) var names: [String] = []

    /// `preset` holds what is decided already, as options on the command line
    /// of ssh are.
    init(name: String, preset: SSHConfigOptions = SSHConfigOptions(), surroundings: Surroundings) {
        original = name
        host = name
        options = preset
        self.surroundings = surroundings
    }

    /// Reads the files in the order ssh does, a second time if they contain
    /// `Match final`. A file that does not exist is skipped.
    mutating func read(userFile: String, systemFile: String?) throws {
        try pass(userFile: userFile, systemFile: systemFile)
        let settled = try resolvedHost()
        settledHost = settled
        guard wantsFinalPass else { return }
        isFinalPass = true
        host = settled
        try pass(userFile: userFile, systemFile: systemFile)
    }

    private mutating func pass(userFile: String, systemFile: String?) throws {
        activity = .active
        try readFile(userFile, isUser: true, checksOwner: true, within: .active, depth: 0)
        guard let systemFile else { return }
        activity = .active
        do {
            try readFile(systemFile, isUser: false, checksOwner: false, within: .active, depth: 0)
        } catch let problem as SSHConfigProblem where problem.unreadable != nil {
            // The App Sandbox can keep it from the app; nobody can choose it.
        }
    }

    /// The address the name stands for: `HostName` with `%h` as the name.
    func resolvedHost() throws -> String {
        if let settledHost { return settledHost }
        guard let hostName = options.hostName else { return original.lowercasedHost }
        return try Self.expand(hostName, tokens: ["h": original], variables: nil).lowercasedHost
    }

    /// The user to sign in as. ssh.c expands a `User` of the files, with every
    /// token but `%r`, which stands for the result.
    func resolvedUser() throws -> String {
        guard let user = options.user else { return surroundings.user }
        return try Self.expand(user, tokens: try hostTokens(), variables: surroundings.variables)
    }

    // MARK: - Files

    private mutating func readFile(
        _ path: String, isUser: Bool, checksOwner: Bool, within outer: Activity, depth: Int
    ) throws {
        filesRead += 1
        guard depth <= Self.maximumDepth, filesRead <= Self.maximumFiles else {
            throw SSHConfigProblem(message: "\(path): too many files include each other")
        }
        guard let data = try contents(of: path, checksOwner: checksOwner) else { return }
        let lines = data.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false)
        for (index, bytes) in lines.enumerated() {
            let place = SSHConfigPlace(file: path, line: index + 1)
            guard let line = try SSHConfigLine(bytes, at: place) else { continue }
            try apply(line, at: place, isUser: isUser, within: outer, depth: depth)
        }
    }

    /// Nil for a file that does not exist. ssh refuses a file others could
    /// have written, since it decides where the person signs in to.
    private func contents(of path: String, checksOwner: Bool) throws -> Data? {
        let descriptor = Darwin.open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else {
            let code = errno
            if code == ENOENT || code == ENOTDIR { return nil }
            throw Self.unreadable(path, code)
        }
        defer { Darwin.close(descriptor) }
        var status = stat()
        guard fstat(descriptor, &status) == 0 else { throw Self.unreadable(path, errno) }
        guard status.st_mode & S_IFMT == S_IFREG else { throw SSHConfigProblem(message: "\(path) is not a file") }
        if checksOwner {
            let isOwn = status.st_uid == 0 || status.st_uid == surroundings.userID
            guard isOwn, status.st_mode & 0o022 == 0 else {
                throw SSHConfigProblem(
                    message: "\(path) can be changed by other users of this Mac, so it is not used. "
                        + "Allow only yourself to write to it (chmod go-w)")
            }
        }
        guard status.st_size <= Self.maximumSize else { throw SSHConfigProblem(message: "\(path) is too large") }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
        do {
            return try handle.read(upToCount: Self.maximumSize) ?? Data()
        } catch {
            throw Self.unreadable(path, EIO)
        }
    }

    private static func unreadable(_ path: String, _ code: Int32) -> SSHConfigProblem {
        SSHConfigProblem(message: "cannot read \(path): \(String(cString: strerror(code)))", unreadable: path)
    }

    /// The files `pattern` names, in the order of glob(3), as ssh reads them.
    private func files(matching pattern: String, at place: SSHConfigPlace) throws -> [String] {
        var result = glob_t()
        defer { globfree(&result) }
        let status = Darwin.glob(pattern, 0, nil, &result)
        if status == 0 {
            return (0..<Int(result.gl_matchc)).compactMap { index in
                result.gl_pathv[index].map { String(cString: $0) }
            }
        }
        guard status == GLOB_NOMATCH else { throw place.problem("cannot look for \(pattern)") }
        // glob(3) reports a folder that may not be read as one without a match.
        let plain = pattern.prefix { !"*?[".contains($0) }
        let isPattern = plain.count < pattern.count
        let looked = isPattern ? String(plain[..<(plain.lastIndex(of: "/") ?? plain.startIndex)]) : pattern
        let descriptor = Darwin.open(looked, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        if descriptor >= 0 {
            Darwin.close(descriptor)
        } else if errno == EPERM || errno == EACCES {
            throw Self.unreadable(looked, errno)
        }
        return []
    }

    // MARK: - Lines

    private mutating func apply(
        _ line: SSHConfigLine, at place: SSHConfigPlace, isUser: Bool, within outer: Activity, depth: Int
    ) throws {
        switch line.keyword {
        case "host":
            activity = outer.containing(hostActivity(line.arguments))
        case "match":
            activity = outer.containing(try matchActivity(line.arguments, at: place))
        case "include":
            try include(line.arguments, at: place, isUser: isUser, depth: depth)
        case "hostname":
            try set(\.hostName, to: line.arguments.first, at: place)
        case "user":
            try set(\.user, to: line.arguments.first, at: place)
        case "tag":
            try set(\.tag, to: line.arguments.first, at: place)
        case "identityagent":
            try set(\.identityAgent, to: line.arguments.first, at: place)
        case "port":
            guard options.port == nil, try counts(at: place) else { return }
            guard let port = SSHConfigJump.port(line.arguments.first ?? "") else {
                throw place.problem("the port \(line.rest) is not a number from 1 to 65535")
            }
            options.port = port
        case "identityfile":
            try add(line.arguments.first, to: \.identityFiles, at: place)
        case "certificatefile":
            try add(line.arguments.first, to: \.certificateFiles, at: place)
        case "proxyjump":
            guard options.proxy == nil, try counts(at: place) else { return }
            guard let proxy = SSHConfigJump.proxy(line.rest) else {
                throw place.problem("ProxyJump \(line.rest) is not a list of servers")
            }
            options.proxy = proxy
        case "proxycommand":
            guard options.proxy == nil, try counts(at: place) else { return }
            options.proxy = line.rest.lowercased() == "none" ? .direct : .command(place)
        case "canonicalizehostname":
            let isOn = line.arguments.first.map { ["yes", "always"].contains($0.lowercased()) } ?? false
            guard isOn, options.canonicalizes == nil, !isListed("canonicalizehostname"), try counts(at: place) else {
                return note(line, at: place, isUser: isUser)
            }
            options.canonicalizes = place
        case "identitiesonly":
            // BerryDB never offers a key other than the one it was told to.
            break
        case "hostkeyalias":
            if case .active = activity, options.hostKeyAlias == nil { options.hostKeyAlias = line.arguments.first }
            note(line, at: place, isUser: isUser)
        default:
            note(line, at: place, isUser: isUser)
        }
    }

    /// Whether a setting read now holds for the server. Throws where that
    /// would take a program or a look at the Mac that BerryDB does not do.
    private func counts(at place: SSHConfigPlace) throws -> Bool {
        switch activity {
        case .active: return true
        case .inactive: return false
        case .undecided(let reason):
            guard !isListing else { return false }
            throw place.problem(reason)
        }
    }

    private mutating func set(
        _ option: WritableKeyPath<SSHConfigOptions, String?>, to value: String?, at place: SSHConfigPlace
    ) throws {
        guard options[keyPath: option] == nil, try counts(at: place) else { return }
        options[keyPath: option] = value
    }

    private mutating func add(
        _ file: String?, to files: WritableKeyPath<SSHConfigOptions, [String]>, at place: SSHConfigPlace
    ) throws {
        guard let file, try counts(at: place), !options[keyPath: files].contains(file) else { return }
        options[keyPath: files].append(file)
    }

    private func isListed(_ keyword: String) -> Bool { options.unused.contains { $0.keyword.lowercased() == keyword } }

    /// Remembers a setting that would hold in ssh and does not in BerryDB.
    /// Those of the system's file are the same for every server and not the
    /// person's own.
    private mutating func note(_ line: SSHConfigLine, at place: SSHConfigPlace, isUser: Bool) {
        guard isUser else { return }
        if case .inactive = activity { return }
        guard !Self.sessionOnly.contains(line.keyword), !isListed(line.keyword) else { return }
        options.unused.append(SSHConfigUnused(
            keyword: line.writtenKeyword, value: line.rest, file: place.file, line: place.line))
    }

    private mutating func include(
        _ arguments: [String], at place: SSHConfigPlace, isUser: Bool, depth: Int
    ) throws {
        let outer = activity
        for argument in arguments {
            var path = try Self.expand(argument, tokens: try tokens(), variables: surroundings.variables, at: place)
            if path.hasPrefix("~") {
                guard isUser else { throw place.problem("the path \(argument) cannot start with ~ here") }
                path = try home(path, at: place)
            } else if !path.hasPrefix("/") {
                path = (isUser ? surroundings.home + "/.ssh/" : "/etc/ssh/") + path
            }
            for file in try files(matching: path, at: place) {
                activity = outer
                try readFile(file, isUser: isUser, checksOwner: true, within: outer, depth: depth + 1)
            }
            // What the file selected does not hold behind it.
            activity = outer
        }
    }

    // MARK: - Host and Match

    private mutating func hostActivity(_ patterns: [String]) -> Activity {
        if !isFinalPass {
            for pattern in patterns where Self.isName(pattern) && !names.contains(pattern) { names.append(pattern) }
        }
        var matched: [String] = []
        for pattern in patterns {
            if pattern.hasPrefix("!") {
                if SSHPatternList.matches(pattern: pattern.dropFirst(), host) { return .inactive }
            } else if SSHPatternList.matches(pattern: pattern[...], host) {
                matched.append(pattern)
            }
        }
        if !isFinalPass, matched.contains(where: Self.saysMoreThanAny) { options.isNamed = true }
        return matched.isEmpty ? .inactive : .active
    }

    private static func isName(_ pattern: String) -> Bool { !pattern.isEmpty && !pattern.contains { "*?!".contains($0) } }

    private static func saysMoreThanAny(_ pattern: String) -> Bool { pattern.contains { !"*?,".contains($0) } }

    /// `match_cfg_line()`. ssh looks at the criteria from left to right and
    /// runs a command only when those before it hold; here the others decide
    /// first, so that a command matters only where it alone is left.
    private mutating func matchActivity(_ arguments: [String], at place: SSHConfigPlace) throws -> Activity {
        var rest = arguments[...]
        var count = 0
        var holds = true
        var saysName = false
        var undecided: String?
        while let written = rest.popFirst() {
            let isNegated = written.hasPrefix("!")
            var criterion = isNegated ? String(written.dropFirst()) : written
            if criterion.lowercased() == "all" {
                guard count <= 1, rest.isEmpty else { throw place.problem("Match all stands alone") }
                if holds { holds = !isNegated }
                count += 1
                break
            }
            count += 1
            if ["final", "canonical"].contains(criterion.lowercased()) {
                if criterion.lowercased() == "final", !isNegated { wantsFinalPass = true }
                if isFinalPass == isNegated { holds = false }
                continue
            }
            let value: String
            if let equals = criterion.firstIndex(of: "=") {
                value = String(criterion[criterion.index(after: equals)...])
                criterion = String(criterion[..<equals])
            } else if let next = rest.popFirst() {
                value = next
            } else {
                throw place.problem("Match \(written) has no value")
            }
            let name = criterion.lowercased()
            guard !value.isEmpty || name == "tagged" || name == "command" else {
                throw place.problem("Match \(written) has no value")
            }
            guard let isMatch = try matches(name, value, at: place) else {
                undecided = name == "exec"
                    ? "Match exec would run a program, which BerryDB never does, so it cannot tell whether this holds"
                    : "BerryDB cannot check Match \(criterion), so it cannot tell whether this holds"
                continue
            }
            if isMatch == isNegated { holds = false }
            if !isNegated, name.hasSuffix("host"), Self.saysMoreThanAny(value) { saysName = true }
        }
        guard count > 0 else { throw place.problem("Match has no criterion") }
        guard holds else { return .inactive }
        if saysName, !isFinalPass { options.isNamed = true }
        return undecided.map(Activity.undecided) ?? .active
    }

    /// Nil for a criterion that BerryDB does not check.
    private func matches(_ criterion: String, _ value: String, at place: SSHConfigPlace) throws -> Bool? {
        switch criterion {
        case "host":
            return SSHPatternList.matches(value.lowercased(), try resolvedHost().lowercased())
        case "originalhost":
            return SSHPatternList.matches(value.lowercased(), original.lowercased())
        case "user":
            return SSHPatternList.matches(value, options.user ?? surroundings.user)
        case "localuser":
            return SSHPatternList.matches(value, surroundings.user)
        case "tagged":
            let tag = options.tag ?? ""
            return tag.isEmpty ? value.isEmpty : SSHPatternList.matches(value, tag)
        case "command":
            // A tunnel runs none.
            return value.isEmpty
        case "sessiontype":
            return SSHPatternList.matches(value, "none")
        default:
            return nil
        }
    }

    // MARK: - Tokens

    /// The `%` tokens of ssh_config(5), as far as BerryDB knows them now.
    func tokens() throws -> [Character: String] {
        var tokens = try hostTokens()
        tokens["r"] = try resolvedUser()
        return tokens
    }

    private func hostTokens() throws -> [Character: String] {
        let host = try resolvedHost()
        let shortName = surroundings.hostName.prefix { $0 != "." }
        return [
            "L": String(shortName), "d": surroundings.home, "h": host, "i": "\(surroundings.userID)",
            "k": options.hostKeyAlias ?? original, "l": surroundings.hostName, "n": original,
            "p": "\(options.port ?? 22)", "u": surroundings.user,
        ]
    }

    /// The path a setting names: `~` first, then tokens and variables, as
    /// `load_public_identity_files()` in ssh.c does.
    func path(_ written: String) throws -> String {
        let path = written.hasPrefix("~") ? try home(written, at: nil) : written
        return try Self.expand(path, tokens: try tokens(), variables: surroundings.variables)
    }

    private func home(_ path: String, at place: SSHConfigPlace?) throws -> String {
        guard path == "~" || path.hasPrefix("~/") else {
            let message = "the home folder of another user in \(path) is not supported"
            throw place?.problem(message) ?? SSHConfigProblem(message: message)
        }
        return surroundings.home + path.dropFirst()
    }

    /// `text` as a value that `expand` turns back into it. A `${` in it is
    /// not kept apart, and neither a host nor a user name has one.
    static func literal(_ text: String) -> String { text.replacingOccurrences(of: "%", with: "%%") }

    /// `text` with its `%` tokens, and with `${…}` where `variables` is given.
    static func expand(
        _ text: String, tokens: [Character: String], variables: [String: String]?, at place: SSHConfigPlace? = nil
    ) throws -> String {
        func problem(_ message: String) -> SSHConfigProblem {
            place?.problem(message) ?? SSHConfigProblem(message: message)
        }
        var expanded = ""
        var rest = Substring(text)
        while let character = rest.popFirst() {
            if character == "%" {
                guard let token = rest.popFirst(), let value = token == "%" ? "%" : tokens[token] else {
                    throw problem("BerryDB does not know a % sign as written in \(text)")
                }
                expanded += value
            } else if character == "$", rest.hasPrefix("{"), let variables {
                guard let end = rest.firstIndex(of: "}") else { throw problem("\(text) has no closing }") }
                let name = String(rest[rest.index(after: rest.startIndex)..<end])
                guard let value = variables[name] else {
                    throw problem(
                        "\(text) needs the variable \(name), which is not set for BerryDB. "
                            + "Apps do not see what a shell sets")
                }
                expanded += value
                rest = rest[rest.index(after: end)...]
            } else {
                expanded.append(character)
            }
        }
        return expanded
    }
}

/// A line that is not empty and no comment.
struct SSHConfigLine {
    /// In lower case, as keywords are compared.
    let keyword: String
    let writtenKeyword: String
    /// Everything behind the keyword, for the settings that take the rest of
    /// the line.
    let rest: String
    /// The values: separated by white space, with quotes and escapes resolved.
    let arguments: [String]

    private static let quote = UInt8(ascii: "\""), equals = UInt8(ascii: "="), hash = UInt8(ascii: "#")

    private static let escapable = [UInt8(ascii: "'"), quote, UInt8(ascii: "\\")]

    private static func isWhite(_ byte: UInt8) -> Bool { byte == 0x20 || byte == 0x09 || byte == 0x0D }

    init?(_ bytes: Data, at place: SSHConfigPlace) throws {
        var line = Array(bytes.drop(while: Self.isWhite))
        while let last = line.last, Self.isWhite(last) || last == 0x0C { line.removeLast() }
        guard let first = line.first, first != Self.hash else { return nil }
        let end = line.firstIndex { Self.isWhite($0) || $0 == Self.equals || $0 == Self.quote } ?? line.endIndex
        var value = line[end...].drop(while: Self.isWhite)
        // One = may stand between a keyword and its value.
        if value.first == Self.equals { value = value.dropFirst().drop(while: Self.isWhite) }
        writtenKeyword = String(decoding: line[..<end], as: UTF8.self)
        keyword = writtenKeyword.lowercased()
        guard !keyword.isEmpty, !value.isEmpty else { throw place.problem("a value is missing") }
        guard let values = Self.split(Array(value)) else { throw place.problem("a quote is not closed") }
        arguments = values
        rest = String(decoding: value, as: UTF8.self)
    }

    /// `argv_split()` in misc.c; nil for a quote that is not closed.
    private static func split(_ bytes: [UInt8]) -> [String]? {
        var values: [String] = []
        var index = 0
        while index < bytes.count {
            if bytes[index] == 0x20 || bytes[index] == 0x09 {
                index += 1
                continue
            }
            if bytes[index] == hash { break }
            var argument: [UInt8] = []
            var open: UInt8?
            while index < bytes.count {
                let byte = bytes[index]
                let next = index + 1 < bytes.count ? bytes[index + 1] : 0
                let isEscape = escapable.contains(next) || (open == nil && next == 0x20)
                if byte == UInt8(ascii: "\\"), isEscape {
                    argument.append(next)
                    index += 1
                } else if open == nil, byte == 0x20 || byte == 0x09 {
                    break
                } else if open == nil, byte == quote || byte == UInt8(ascii: "'") {
                    open = byte
                } else if byte == open {
                    open = nil
                } else {
                    argument.append(byte)
                }
                index += 1
            }
            guard open == nil else { return nil }
            values.append(String(decoding: argument, as: UTF8.self))
        }
        return values
    }
}

extension SSHConfigJump {
    static func port(_ text: String) -> Int? {
        guard !text.isEmpty, text.allSatisfy({ $0.isASCII && $0.isNumber }), let port = Int(text) else { return nil }
        return (1...65535).contains(port) ? port : nil
    }

    /// `parse_jump()` in readconf.c: `none`, or `[user@]host[:port]` or an
    /// ssh URI for each server, separated by commas.
    static func proxy(_ text: String) -> SSHConfigProxy? {
        if text.lowercased() == "none" { return .direct }
        let list = text.prefix { $0 != "#" }
        var jumps: [SSHConfigJump] = []
        for part in list.split(separator: ",", omittingEmptySubsequences: false) {
            guard let jump = SSHConfigJump(part.trimmingCharacters(in: .whitespaces)) else { return nil }
            jumps.append(jump)
        }
        return jumps.isEmpty ? nil : .jumps(jumps)
    }

    init?(_ text: String) {
        var rest = Substring(text)
        let isURI = rest.lowercased().hasPrefix("ssh://")
        if isURI {
            rest = rest.dropFirst("ssh://".count)
            if rest.hasSuffix("/") { rest = rest.dropLast() }
        }
        if let at = rest.lastIndex(of: "@") {
            let written = String(rest[..<at])
            guard let name = isURI ? written.removingPercentEncoding : written, !name.isEmpty else { return nil }
            user = name
            rest = rest[rest.index(after: at)...]
        }
        var portText: Substring?
        if rest.hasPrefix("["), let end = rest.firstIndex(of: "]") {
            host = String(rest[rest.index(after: rest.startIndex)..<end])
            let behind = rest[rest.index(after: end)...]
            guard behind.isEmpty || behind.hasPrefix(":") else { return nil }
            portText = behind.isEmpty ? nil : behind.dropFirst()
        } else if let colon = rest.firstIndex(of: ":") {
            host = String(rest[..<colon])
            portText = rest[rest.index(after: colon)...]
        } else {
            host = String(rest)
        }
        guard !host.isEmpty, !host.contains(where: { $0.isWhitespace || $0 == "/" }) else { return nil }
        if let portText, !portText.isEmpty {
            guard let number = Self.port(String(portText)) else { return nil }
            port = number
        }
    }
}

/// Patterns with `*`, `?` and a leading `!`, separated by commas
/// (`match_pattern_list()` in match.c).
enum SSHPatternList {
    static func matches(pattern: Substring, _ text: String) -> Bool {
        SSHUserKnownHosts.matches(pattern: Array(pattern.utf8), Array(text.utf8))
    }

    static func matches(_ list: String, _ text: String) -> Bool {
        var isMatched = false
        for pattern in list.split(separator: ",", omittingEmptySubsequences: false) {
            if pattern.hasPrefix("!") {
                if matches(pattern: pattern.dropFirst(), text) { return false }
            } else if matches(pattern: pattern, text) {
                isMatched = true
            }
        }
        return isMatched
    }
}

extension String {
    /// A host name in lower case, as ssh uses it. An IPv6 address keeps its
    /// zone as written.
    fileprivate var lowercasedHost: String { contains(":") ? self : lowercased() }
}
