import BerryDriverKit
import Darwin
import Foundation

/// Why the connection's password could not be handed to a client tool.
public enum ClientPasswordFileError: Error, Equatable, LocalizedError {
    /// The password, user name or host holds a line break or a null
    /// character, which the file the tool reads cannot hold.
    case unsupportedCharacter(CLIExecutable)
    /// The password does not fit on one line of an option file.
    case passwordTooLong(CLIExecutable)
    /// The directory the files are written to is not a directory of this
    /// user's, so a file in it could be read or replaced by someone else.
    case directoryNotPrivate

    public var errorDescription: String? {
        switch self {
        case .unsupportedCharacter(let executable):
            "\(executable.binaryName) was not started: the connection's password, user name or host contains a line break or a null character, which the file it reads the password from cannot hold."
        case .passwordTooLong(let executable):
            "\(executable.binaryName) was not started: the connection's password is too long for the file it reads the password from."
        case .directoryNotPrivate:
            "The command-line client was not started: the folder for password files in the temporary directory does not belong to this user alone."
        }
    }
}

/// The file a client tool reads the connection's password from: a password
/// file for psql and pg_restore, an option file for mysql.
///
/// The password is not put in PGPASSWORD or MYSQL_PWD. The environment of a
/// process is shown to other processes of the same user: on macOS 27.3
/// `ps -E` printed a variable set for a Homebrew binary the same user had
/// started. It is also inherited by every program the tool starts. Both
/// vendors advise against the variables:
/// https://www.postgresql.org/docs/current/libpq-envars.html
/// https://dev.mysql.com/doc/refman/8.4/en/environment-variables.html
///
/// A file is written for one run, readable by its owner only, in a
/// directory only its owner can list, and removed when the tool exits.
public struct ClientPasswordFile: Equatable, Sendable {
    let kind: ToolRunFile.Kind
    let contents: Data

    /// A PostgreSQL password file of one line, `host:port:database:user:password`.
    /// `host`, `port` and `user` are the values given to the tool as -h, -p
    /// and -U, which libpq looks the line up by; nil, for an option that is
    /// not given, becomes `*`, which matches whatever libpq then defaults
    /// to. The line is therefore used only for the profile's server and
    /// user, where PGPASSWORD was sent to any server a script's `\connect`
    /// named.
    ///
    /// The database is `*`. A plain dump made with `pg_dump --create`, and
    /// every pg_dumpall dump, switches database with `\connect`, and libpq
    /// looks the file up again for the new connection: a password found in
    /// the file is kept per host and is not among the settings psql copies
    /// from the old connection (pqConnectOptions2 in
    /// src/interfaces/libpq/fe-connect.c at REL_16_STABLE).
    ///
    /// A backslash escapes a colon or a backslash in any field. No escape
    /// exists for a line feed, and trailing carriage returns are removed
    /// with the line ending (passwordFromFile and pg_strip_crlf in the same
    /// file), so a password with either is refused, as is a null character,
    /// which ends a C string.
    /// https://www.postgresql.org/docs/current/libpq-pgpass.html
    static func pgpass(
        host: String?, port: Int?, user: String?, password: String, for executable: CLIExecutable
    ) throws -> ClientPasswordFile {
        // Compared as bytes: a carriage return followed by a line feed is a
        // single `Character` that equals neither.
        for field in [host, user, password] {
            guard let bytes = field?.utf8 else { continue }
            if bytes.contains(0x0A) || bytes.contains(0) {
                throw ClientPasswordFileError.unsupportedCharacter(executable)
            }
        }
        if password.utf8.last == 0x0D {
            throw ClientPasswordFileError.unsupportedCharacter(executable)
        }
        let fields = [
            host.map(pgpassEscaped) ?? "*",
            port.map(String.init) ?? "*",
            "*",
            user.map(pgpassEscaped) ?? "*",
            pgpassEscaped(password),
        ]
        return ClientPasswordFile(kind: pgpassKind, contents: Data((fields.joined(separator: ":") + "\n").utf8))
    }

    private static func pgpassEscaped(_ field: String) -> String {
        var escaped = String.UnicodeScalarView()
        for scalar in field.unicodeScalars {
            if scalar == "\\" || scalar == ":" { escaped.append("\\") }
            escaped.append(scalar)
        }
        return String(escaped)
    }

    /// The longest line every client reads whole. MariaDB's client, and
    /// MySQL's before 8.0, read an option file with fgets into a buffer of
    /// 4096 bytes, less one, so a longer line is split and its rest is read
    /// as another option, which the client would name in an error
    /// (mysys/my_default.c at mariadb-11.8). MySQL 8.4.13 read a line of
    /// 5000 bytes whole.
    static let mysqlLineLimit = 4093

    /// An option file whose `[client]` group holds the password and nothing
    /// else, so that `--defaults-file` naming it sets no other option.
    ///
    /// The value is quoted, which keeps a `#` from starting a comment and
    /// spaces at either end from being trimmed. Inside the quotes a
    /// backslash and a double quote are escaped with a backslash, and a
    /// line feed and a carriage return are written as `\n` and `\r`.
    /// https://dev.mysql.com/doc/refman/8.4/en/option-files.html
    /// `my_print_defaults` 8.4.13 returned each of 28 passwords written this
    /// way unchanged, among them ones with `#`, `;`, `=`, both quotes, a
    /// trailing backslash, a line feed, spaces at both ends and non-ASCII
    /// text. MariaDB's `my_print_defaults` 11.8.10 did the same for ten such
    /// passwords, the longest filling a line of `mysqlLineLimit` bytes, and
    /// its client signed in with each.
    static func mysqlOptionFile(password: String, for executable: CLIExecutable) throws -> ClientPasswordFile {
        var escaped = String.UnicodeScalarView()
        for scalar in password.unicodeScalars {
            switch scalar {
            case "\0": throw ClientPasswordFileError.unsupportedCharacter(executable)
            case "\\": escaped.append(contentsOf: #"\\"#.unicodeScalars)
            case "\"": escaped.append(contentsOf: #"\""#.unicodeScalars)
            case "\n": escaped.append(contentsOf: #"\n"#.unicodeScalars)
            case "\r": escaped.append(contentsOf: #"\r"#.unicodeScalars)
            default: escaped.append(scalar)
            }
        }
        let line = "password=\"\(String(escaped))\""
        guard line.utf8.count <= mysqlLineLimit else {
            throw ClientPasswordFileError.passwordTooLong(executable)
        }
        return ClientPasswordFile(kind: optionFileKind, contents: Data("[client]\n\(line)\n".utf8))
    }

    // MARK: - Files

    /// An unlocked file is removed whatever its age. Its run has ended, and
    /// a tool that outlived a run that crashed has already signed in; if it
    /// connects again, as psql does at a `\connect`, it finds no password
    /// and stops, which is preferred to keeping the password on disk.
    private static let pgpassKind = ToolRunFile.Kind(namePrefix: "pgpass-", nameSuffix: "", staleAge: 0)
    private static let optionFileKind = ToolRunFile.Kind(namePrefix: "client-", nameSuffix: ".cnf", staleAge: 0)

    /// Where the app writes the files: a directory of its own inside the
    /// temporary directory, which is inside the container when the app is
    /// sandboxed. The bundled psql and pg_restore inherit the app's
    /// sandbox, so they can read it there.
    static var directory: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("berrydb-client-auth", isDirectory: true)
    }

    /// Writes the file in `directory`, creating the directory for its owner
    /// only, and returns its URL. The file stays locked until
    /// `ToolRunFile.remove(_:)`; files that earlier runs left in the
    /// directory are removed first.
    func write(in directory: URL) throws -> URL {
        try Self.makePrivate(directory)
        Self.removeLeftFiles(in: directory)
        return try ToolRunFile.write(contents, kind: kind, in: directory)
    }

    /// Removes the password files that runs of the app which did not end
    /// normally left behind. A file a running import of any app process
    /// still uses is locked and stays.
    public static func removeFilesLeftByEarlierRuns() {
        removeFilesLeftByEarlierRuns(in: directory)
    }

    static func removeFilesLeftByEarlierRuns(in directory: URL) {
        guard isPrivate(directory) else { return }
        removeLeftFiles(in: directory)
    }

    /// Removes the password files of runs this process has not finished.
    /// For a normal quit: the process exits without waiting for an import,
    /// so the import's own cleanup never runs. The tool goes on without the
    /// app; like one that outlived a crash, it has signed in already or
    /// finds no password.
    public static func removeFilesInUse() {
        removeFilesInUse(in: directory)
    }

    static func removeFilesInUse(in directory: URL) {
        for kind in [pgpassKind, optionFileKind] {
            ToolRunFile.removeHeld(kind: kind, in: directory)
        }
    }

    private static func removeLeftFiles(in directory: URL) {
        for kind in [pgpassKind, optionFileKind] {
            ToolRunFile.removeStale(kind: kind, in: directory)
        }
    }

    /// Whether `directory` is a directory, not a link to one, that belongs
    /// to this user.
    private static func isPrivate(_ directory: URL) -> Bool {
        var info = stat()
        return lstat(directory.path, &info) == 0
            && info.st_mode & S_IFMT == S_IFDIR
            && info.st_uid == getuid()
    }

    /// Creates `directory` for its owner only, or takes group and other
    /// access away from one this user already owns. The temporary directory
    /// can be one every user writes to, where another user could have made
    /// the directory first: that one is refused.
    private static func makePrivate(_ directory: URL) throws {
        if mkdir(directory.path, 0o700) != 0, errno != EEXIST {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO, userInfo: [NSFilePathErrorKey: directory.path])
        }
        guard isPrivate(directory), chmod(directory.path, 0o700) == 0 else {
            throw ClientPasswordFileError.directoryNotPrivate
        }
    }
}
