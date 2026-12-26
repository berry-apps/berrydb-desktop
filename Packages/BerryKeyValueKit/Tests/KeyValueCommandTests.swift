import BerryDriverKit
import Foundation
import Testing

@testable import BerryKeyValueKit

@Suite("Commands of the key-value console")
struct KeyValueCommandTests {
    private func command(_ line: String) throws -> KeyValueCommand {
        KeyValueCommand(try KeyValueCommandLine.arguments(of: line))
    }

    @Test(arguments: [
        ("GET  key ", ["GET", "key"]),
        (#"SET k "a b""#, ["SET", "k", "a b"]),
        (#"SET k 'it\'s \n'"#, ["SET", "k", #"it's \n"#]),
        (#"SET k "say \"hi\"\n\t\\""#, ["SET", "k", "say \"hi\"\n\t\\"]),
        (#"SET k """#, ["SET", "k", ""]),
        (#"SET k "{\"a\": 1}""#, ["SET", "k", #"{"a": 1}"#]),
        ("SET k {\u{e9}}", ["SET", "k", "{é}"]),
        ("", []),
        (" \t", []),
    ])
    func aLineIsSplitAsRedisCLIDoes(_ line: String, _ expected: [String]) throws {
        #expect(try KeyValueCommandLine.arguments(of: line) == expected.map { KeyValueBytes($0) })
    }

    @Test func escapedBytesAreBytes() throws {
        #expect(try KeyValueCommandLine.arguments(of: #""\xff\x00\xZZ""#) == [KeyValueBytes(Data([0xFF, 0x00]) + Data("xZZ".utf8))])
    }

    @Test func aBrokenLineIsRefused() {
        #expect(throws: KeyValueCommandLine.Failure.unclosedQuote) { try KeyValueCommandLine.arguments(of: #"SET k "a"#) }
        #expect(throws: KeyValueCommandLine.Failure.textAfterQuote) { try KeyValueCommandLine.arguments(of: #"SET k "a"b"#) }
    }

    /// What a preview shows can be typed back.
    @Test func quotedArgumentsReadBack() throws {
        for bytes in [Data(), Data("a b".utf8), Data([0xFF, 0x22, 0x5C, 0x0A]), Data("it's".utf8), Data("é".utf8)] {
            #expect(try KeyValueCommandLine.arguments(of: KeyValueBytes(bytes).quoted) == [KeyValueBytes(bytes)])
        }
    }

    @Test func theTableReadsAsItIsWritten() throws {
        let names = KeyValueCommandInfo.all.map(\.name)
        #expect(Set(names).count == names.count)
        #expect(names.allSatisfy { $0 == $0.uppercased() && $0.split(separator: " ").count <= 2 })
        let get = try #require(try command("get k").info)
        #expect(get.name == "GET" && get.syntax == "key" && !get.waits)
        #expect(try command("client list").info?.name == "CLIENT LIST")
        #expect(try command("BLPOP q 0").info?.waits == true)
        #expect(try command("OBJECT ENCODING k").info?.syntax == "ENCODING | FREQ | IDLETIME | REFCOUNT key")
        #expect(KeyValueCommandInfo.completions(of: "hge").map(\.name) == ["HGET", "HGETALL", "HGETDEL", "HGETEX"])
        #expect(KeyValueCommandInfo.completions(of: "").isEmpty)
    }

    private static let update = WriteEffect.dataWrite(.update, hasTopLevelWhere: true)

    @Test(arguments: [
        ("GET k", WriteEffect.read),
        ("get k", .read),
        ("SET k v", update),
        ("LPUSH l v", .dataWrite(.insert, hasTopLevelWhere: true)),
        ("SPOP s", .dataWrite(.delete, hasTopLevelWhere: true)),
        ("DEL k", .schemaDrop(.drop)),
        ("EXPIRE k 1", .schemaDrop(.drop)),
        ("FLUSHDB", .schemaDrop(.database)),
        ("flushall async", .schemaDrop(.server)),
        ("REPLICAOF host 1", .schemaDrop(.server)),
        ("CLUSTER RESET", .schemaDrop(.server)),
        ("REPLICAOF no one", .serverSideEffect),
        ("SWAPDB 0 1", .serverWide(.swapDatabases)),
        ("SLOWLOG RESET", .schemaDrop(.records)),
        ("ACL LOG", .read),
        ("ACL LOG RESET", .schemaDrop(.records)),
        ("CONFIG GET maxmemory", .read),
        ("CONFIG SET maxmemory 1", .serverSideEffect),
        ("SHUTDOWN", .serverWide(.stop)),
        ("SHUTDOWN ABORT", .serverSideEffect),
        ("FAILOVER TO h 1", .serverWide(.stop)),
        ("CLIENT KILL 1:1", .sessionControl),
        ("ACL SETUSER u on", .privilege),
        ("ACL DELUSER u", .accountDrop),
        ("EVAL s 0", .procedural),
        ("EVAL_RO s 0", .read),
        ("MULTI", .transactionControl),
        ("SELECT 1", .sessionState),
        ("SORT k", .read),
        ("SORT k ALPHA STORE d", update),
        ("GEORADIUS k 1 1 1 M STORE d", update),
        ("GETEX k", .read),
        ("GETEX k EX 1", update),
        ("JSON.SET k $ 1", .unknown),
        ("CLIENT", .unknown),
        ("CONFIG FROB", .unknown),
        ("DEBUG SLEEP 1", .unknown),
        ("debug flushall", .schemaDrop(.server)),
        ("\"\"", .unknown),
    ])
    func whatACommandDoes(_ line: String, _ effect: WriteEffect) throws {
        #expect(try command(line).operation.effect == effect)
    }

    @Test func aDeletedKeyIsNamed() throws {
        #expect(try command("DEL k").operation.typedName == "k")
        #expect(try command("DEL k l").operation.typedName == nil)
        #expect(try command("EXPIRE k 10 NX").operation.typedName == "k")
        #expect(try command("ACL DELUSER ann").operation.typedName == "ann")
        #expect(try command("FLUSHDB ASYNC").operation.typedName == nil)
    }

    @Test(arguments: ["SUBSCRIBE c", "psubscribe *", "MONITOR", "script debug yes", "RESET", "HELLO 3", "QUIT", "CLIENT REPLY OFF", "client tracking on"])
    func whatTakesTheConnectionIsKnown(_ line: String) throws {
        #expect(try command(line).takesConnection)
    }

    @Test(arguments: [
        ("AUTH s3cret", "AUTH ••••••"),
        ("AUTH ann s3cret", "AUTH •••••• ••••••"),
        ("auht s3cret", "auht ••••••"),
        ("ACL SETUSER ann on >s3cret ~* +@all", "ACL SETUSER ann on •••••• ~* +@all"),
        ("ACL SETUSER ann ON <s3cret #s3cret !s3cret s3cret", "ACL SETUSER ann ON •••••• •••••• •••••• ••••••"),
        ("CONFIG SET requirepass s3cret", "CONFIG SET requirepass ••••••"),
        ("CONFIG SET maxmemory 1 masterauth s3cret more", "CONFIG SET maxmemory 1 masterauth •••••• ••••••"),
        ("CONFIG SET tls-key-file-pass s3cret", "CONFIG SET tls-key-file-pass ••••••"),
        ("HELLO 3 AUTH ann s3cret", "HELLO 3 AUTH •••••• ••••••"),
        ("MIGRATE h 1 \"\" 0 10 AUTH s3cret KEYS a b", "MIGRATE h 1 \"\" 0 10 AUTH •••••• KEYS a b"),
        ("MIGRATE h 1 k 0 10 AUTH keys", "MIGRATE h 1 k 0 10 AUTH ••••••"),
        ("MIGRATE h 1 k 0 10 AUTH2 ann s3cret", "MIGRATE h 1 k 0 10 AUTH2 •••••• ••••••"),
        ("SENTINEL SET main auth-pass s3cret", "SENTINEL SET main auth-pass ••••••"),
        ("MODULE LOAD m.so password s3cret", "MODULE LOAD m.so password ••••••"),
        ("NEWCMD x password s3cret", "NEWCMD x password ••••••"),
    ])
    func passwordsAreNotShown(_ line: String, _ shown: String) throws {
        let typed = try command(line)
        #expect(typed.display == shown)
        #expect(typed.operation.display == shown)
        #expect(typed.hasSecrets)
    }

    @Test(arguments: ["GET auth:1", "HSET user password x", "ACL SETUSER ann on nopass ~* &* +get -del (+set ~a)", "CONFIG GET requirepass"])
    func otherArgumentsAre(_ line: String) throws {
        #expect(try command(line).display == line)
        #expect(try !command(line).hasSecrets)
    }

    @Test func anErrorDoesNotRepeatThePassword() throws {
        let setUser = try command("ACL SETUSER ann >s3cret")
        #expect(!setUser.withoutSecrets("ERR modifier '>s3cret': bad").contains("s3cret"))
        let unknown = try command("AUHT s3cret-that-is-long")
        #expect(!unknown.withoutSecrets("ERR unknown command 'AUHT', with args beginning with: 's3cret-th").contains("s3c"))
        #expect(try command("GET k").withoutSecrets("ERR k") == "ERR k")
    }
}
