import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverSQLServer
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

@Suite("SQL secret redactor")
struct SQLSecretRedactorTests {
    private let mask = SQLSecretRedactor.mask

    /// Each sample also goes through `holdsPassword`, which has to say whether
    /// the text was changed.
    private func redact(_ sql: String, _ driver: DriverID?) -> String {
        let redacted = SQLSecretRedactor.redact(sql, driver: driver)
        #expect(SQLSecretRedactor.holdsPassword(sql, driver: driver) == (redacted != sql), "\(sql)")
        return redacted
    }

    @Test func aTextWithOnlyTheMaskHoldsNoPassword() {
        for (sql, holds) in [
            ("ALTER ROLE a PASSWORD 'hunter2'", true), ("ALTER ROLE a PASSWORD '\(mask)'", false),
            ("ALTER ROLE a PASSWORD '\(mask)'; ALTER ROLE b PASSWORD 'hunter2'", true), ("ALTER ROLE a PASSWORD ''", false),
            ("SELECT password FROM users", false),
        ] {
            #expect(SQLSecretRedactor.holdsPassword(sql, driver: .postgres) == holds, "\(sql)")
        }
    }

    @Test func redactsPostgresCreateRolePassword() {
        #expect(redact(#"CREATE ROLE "app" WITH LOGIN PASSWORD 'hunter2'"#, .postgres)
            == #"CREATE ROLE "app" WITH LOGIN PASSWORD '\#(mask)'"#)
        #expect(redact("alter user app encrypted password E'hun\\'ter2' valid until '2030-01-01'", .postgres)
            == "alter user app encrypted password E'\(mask)' valid until '2030-01-01'")
        #expect(redact("ALTER ROLE app PASSWORD $pw$hun'ter2$pw$ CREATEDB", .postgres)
            == "ALTER ROLE app PASSWORD $pw$\(mask)$pw$ CREATEDB")
        #expect(redact("CREATE ROLE app PASSWORD U&'hunter2'", .postgres) == "CREATE ROLE app PASSWORD U&'\(mask)'")
        // Two literals on two lines are one value.
        #expect(redact("CREATE ROLE app PASSWORD 'hun'\n'ter2'", .postgres)
            == "CREATE ROLE app PASSWORD '\(mask)'\n'\(mask)'")
        // Written with the wrong quotes, the statement fails and is recorded.
        #expect(redact(#"CREATE ROLE app PASSWORD "hunter2""#, .postgres) == #"CREATE ROLE app PASSWORD "\#(mask)""#)
    }

    @Test func redactsAPasswordInsideADoBlock() {
        let block = "DO $$ BEGIN IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'app') THEN "
            + "CREATE ROLE app LOGIN PASSWORD 'hunter2'; END IF; END $$"
        #expect(redact(block, .postgres) == block.replacingOccurrences(of: "hunter2", with: mask))
    }

    @Test func redactsConnectionStringsInProse() {
        for (text, expected) in [
            ("postgres://app:hunter2@db1/shop", "postgres://app:\(mask)@db1/shop"),
            ("The queue, see amqp://app:hunter2@mq1 for more", "The queue, see amqp://app:\(mask)@mq1 for more"),
            ("host=db1 password=hunter2", "host=db1 password=\(mask)"),
            ("The customer's password is never stored", "The customer's password is never stored"),
            ("Total in cents", "Total in cents"),
        ] {
            #expect(SQLSecretRedactor.redact(prose: text) == expected)
            #expect(SQLSecretRedactor.redact(prose: expected) == expected)
        }
    }

    @Test func redactsMySQLIdentifiedBy() {
        #expect(redact("CREATE USER `app`@`%` IDENTIFIED BY 'hunter2'", .mysql)
            == "CREATE USER `app`@`%` IDENTIFIED BY '\(mask)'")
        #expect(redact(
            #"CREATE USER a IDENTIFIED WITH 'caching_sha2_password' BY "one" REQUIRE SSL, b IDENTIFIED BY 'two' COMMENT 'ops'"#,
            .mysql
        ) == #"CREATE USER a IDENTIFIED WITH 'caching_sha2_password' BY "\#(mask)" REQUIRE SSL, b IDENTIFIED BY '\#(mask)' COMMENT 'ops'"#)
        #expect(redact("ALTER USER a IDENTIFIED WITH mysql_native_password AS '*6C8989366EAF75BB'", .mysql)
            == "ALTER USER a IDENTIFIED WITH mysql_native_password AS '\(mask)'")
        #expect(redact("CREATE USER a IDENTIFIED VIA ed25519 USING PASSWORD('hunter2')", .mysql)
            == "CREATE USER a IDENTIFIED VIA ed25519 USING PASSWORD('\(mask)')")
        // Without BY the statement is a syntax error, recorded like any other.
        #expect(redact("CREATE USER a IDENTIFIED 'hunter2'", .mysql) == "CREATE USER a IDENTIFIED '\(mask)'")
    }

    @Test func redactsMySQLSetPassword() {
        #expect(redact("SET PASSWORD = 'hunter2'", .mysql) == "SET PASSWORD = '\(mask)'")
        #expect(redact("SET PASSWORD FOR 'bob'@'%' = 'new' REPLACE 'old'", .mysql)
            == "SET PASSWORD FOR 'bob'@'%' = '\(mask)' REPLACE '\(mask)'")
        #expect(redact("SET PASSWORD FOR 'bob'@'%' = PASSWORD('hunter2')", .mysql)
            == "SET PASSWORD FOR 'bob'@'%' = PASSWORD('\(mask)')")
    }

    @Test func redactsSQLServerLoginPassword() {
        #expect(redact("CREATE LOGIN [app] WITH PASSWORD = 'hunter2', CHECK_POLICY = OFF", .sqlserver)
            == "CREATE LOGIN [app] WITH PASSWORD = '\(mask)', CHECK_POLICY = OFF")
        #expect(redact("ALTER LOGIN [app] WITH PASSWORD = N'mật khẩu' OLD_PASSWORD = N'cũ'", .sqlserver)
            == "ALTER LOGIN [app] WITH PASSWORD = N'\(mask)' OLD_PASSWORD = N'\(mask)'")
        #expect(redact("CREATE LOGIN [app] WITH PASSWORD = 0x0200AB12 HASHED", .sqlserver)
            == "CREATE LOGIN [app] WITH PASSWORD = \(mask) HASHED")
    }

    @Test func redactsPasswordWithBackslashOnMySQL() {
        #expect(redact(#"CREATE USER a IDENTIFIED BY 'p\\w\'d' PASSWORD EXPIRE"#, .mysql)
            == "CREATE USER a IDENTIFIED BY '\(mask)' PASSWORD EXPIRE")
        // Under NO_BACKSLASH_ESCAPES the backslash is part of the password
        // and the quote after it ends the literal.
        #expect(redact(#"CREATE USER a IDENTIFIED BY 'pw\' PASSWORD EXPIRE"#, .mysql)
            == "CREATE USER a IDENTIFIED BY '\(mask)' PASSWORD EXPIRE")
    }

    @Test func fallbackRedactsWhenLexerIsAmbiguous() {
        // With no engine named, a backslash or a `#` reads several ways.
        #expect(redact(#"ALTER USER a IDENTIFIED BY 'p\w' # rotate"#, nil) == "ALTER USER a IDENTIFIED BY '\(mask)' # rotate")
        #expect(redact("ALTER USER a /* x */ IDENTIFIED /**/ BY -- new\n 'hunter2' #", nil)
            == "ALTER USER a /* x */ IDENTIFIED /**/ BY -- new\n '\(mask)' #")
        #expect(redact("ALTER ROLE a PASSWORD $$hunter2$$", nil) == "ALTER ROLE a PASSWORD $$\(mask)$$")
        // A quote that never closes leaves the end of the password unknown.
        #expect(redact("CREATE USER a IDENTIFIED BY 'hunter2", .mysql) == "CREATE USER a IDENTIFIED BY '\(mask)")
        #expect(redact("CREATE USER o'brien IDENTIFIED BY 'hunter2'", .mysql)
            == "CREATE USER o'brien IDENTIFIED BY '\(mask)")
        #expect(redact("CREATE ROLE a PASSWORD 'it's hunter2'", .postgres) == "CREATE ROLE a PASSWORD '\(mask)")
    }

    /// The write gate classifies every statement before it runs, half-typed
    /// ones too.
    @Test func classifiesTextThatStopsAtAnOpeningQuote() {
        let unfinished = [
            "SELECT $$", "DO $a$", "DO $a$ $a", "ALTER ROLE a PASSWORD '", "ALTER ROLE a PASSWORD E'",
            "CREATE ROLE a PASSWORD \"", "ALTER ROLE a PASSWORD $$", "ALTER ROLE a PASSWORD 'hunter2",
            "SELECT 1; ALTER ROLE a PASSWORD 'hunter2",
        ]
        for sql in unfinished {
            for driver in [DriverID.postgres, .mysql, .sqlserver, .sqlite, nil] {
                let shown = DangerGuard.classify(sql, driver: driver).map(\.display)
                #expect(shown.allSatisfy { !$0.contains("hunter") && !$0.hasSuffix("2") }, "\(shown)")
            }
        }
        // Only PostgreSQL has dollar quotes.
        for driver in [DriverID.postgres, nil] {
            let shown = DangerGuard.classify("ALTER ROLE a PASSWORD $$hunter2$", driver: driver).map(\.display)
            #expect(shown.allSatisfy { !$0.contains("hunter") }, "\(shown)")
        }
    }

    /// Cut anywhere, a statement is still masked without a trap, by every
    /// engine's rules.
    @Test func readsEveryPrefixOfAStatement() {
        let statements = [
            #"CREATE ROLE a PASSWORD E'h\'x' 'y' VALID UNTIL 'z'"#,
            "DO $a$ BEGIN EXECUTE 'CREATE ROLE a PASSWORD ''o''''x'''; END $a$",
            "ALTER ROLE a PASSWORD $p$x$p$ $$y$$; SELECT 1",
            #"PREPARE s FROM 'CREATE USER a IDENTIFIED BY \'o\\\'x\''"#,
            "EXEC sp_executesql N'ALTER LOGIN [a] WITH PASSWORD = N''x'' OLD_PASSWORD = N''y'''",
            "SET PASSWORD FOR 'a'@'%' = PASSWORD('x') REPLACE \"y\" /* c */ -- d",
            "CREATE USER a IDENTIFIED WITH `p` BY _utf8mb4'mật khẩu', b IDENTIFIED BY U&\"x\"",
            "CREATE LOGIN a WITH PASSWORD = 0x02AB HASHED; UPDATE t SET password = f(g('x'))",
            "SELECT dblink('host=db password=''x'''), 'a://b:x@c' /* PASSWORD 'x' */ -- ;pwd = x",
            "SELECT 'a' PASSWORD 'x';pwd=y, $$password=z$$, $p$ Pwd=q",
            "SELECT * FROM OPENROWSET(N'p', 'Server=db;Pwd=x';'';N'y', 'SELECT 1'), OPENROWSET('p', \"d\";'u';'z'",
            "EXEC('SELECT * FROM OPENROWSET(''p'', ''d'';''u'';''x'', t)')",
            #"CREATE TABLE t (a int) `REMOTE_PASSWORD`='x' COMMENT='user "a", password "b\\"c"' CONNECTION='mysql://a:b?c d@e/f'"#,
        ]
        for statement in statements {
            for length in 0...statement.count {
                let sql = String(statement.prefix(length))
                for driver in [DriverID.postgres, .mysql, .sqlserver, .sqlite, nil] {
                    let once = redact(sql, driver)
                    #expect(once.hasPrefix(String(sql.prefix(3))))
                    _ = DangerGuard.classify(sql, driver: driver)
                    _ = SQLSecretRedactor.redact(message: "error near '\(sql.suffix(9))'", of: [sql], driver: driver)
                }
            }
        }
    }

    /// Text that a statement runs doubles or escapes the quotes of its
    /// literals.
    @Test func redactsAPasswordInsideTextThatRuns() {
        let statements: [(String, DriverID)] = [
            ("DO $$ BEGIN EXECUTE 'CREATE ROLE app PASSWORD ''hunter2'''; END $$", .postgres),
            ("DO $$ BEGIN EXECUTE 'ALTER ROLE app PASSWORD ''hunter2'' VALID UNTIL ''2030-01-01'''; END $$", .postgres),
            ("EXEC('CREATE LOGIN [app] WITH PASSWORD = ''hunter2''')", .sqlserver),
            ("EXEC sp_executesql N'CREATE LOGIN [app] WITH PASSWORD = N''hunter2'', CHECK_POLICY = OFF'", .sqlserver),
            ("PREPARE s FROM 'CREATE USER app IDENTIFIED BY ''hunter2'''", .mysql),
            (#"PREPARE s FROM 'CREATE USER app IDENTIFIED BY \'hunter2\''"#, .mysql),
            ("PREPARE s FROM \"CREATE USER app IDENTIFIED BY 'hunter2'\"", .mysql),
        ]
        for (sql, driver) in statements {
            #expect(redact(sql, driver) == sql.replacingOccurrences(of: "hunter2", with: mask))
        }
        // A quote in the password is doubled twice.
        #expect(redact("EXEC('CREATE LOGIN a WITH PASSWORD = ''o''''brien'', CHECK_POLICY = OFF')", .sqlserver)
            == "EXEC('CREATE LOGIN a WITH PASSWORD = ''\(mask)'', CHECK_POLICY = OFF')")
        // An empty password has nothing to mask.
        let empty = "DO $$ BEGIN CREATE ROLE app PASSWORD '' VALID UNTIL '2030-01-01'; END $$"
        #expect(redact(empty, .postgres) == empty)
    }

    @Test func redactsAPasswordHandedToAFunction() {
        #expect(redact("UPDATE users SET password = crypt('hunter2', gen_salt('bf'))", .postgres)
            == "UPDATE users SET password = crypt('\(mask)', gen_salt('bf'))")
        let nested = "UPDATE users SET password = hex ( sha2('hunter2', 256)), note = 'a\\w'"
        let shown = "UPDATE users SET password = hex ( sha2('\(mask)', 256)), note = 'a\\w'"
        #expect(redact(nested, .mysql) == shown)
        #expect(redact(nested, nil) == shown)
    }

    @Test func leavesOtherLiteralsAlone() {
        let statements: [(String, DriverID)] = [
            ("SELECT * FROM users WHERE name = 'ann' AND password IS NOT NULL", .postgres),
            ("INSERT INTO users (name, password) VALUES ('ann', 'x')", .mysql),
            ("SELECT 'IDENTIFIED BY ''hunter2''', note FROM t", .mysql),
            ("SELECT 1 -- the password of 'ann' is old", .postgres),
            ("SELECT secret, pwd FROM users WHERE secret = 'x' AND pwd = 'y'", .sqlserver),
            ("SELECT * FROM log WHERE line LIKE '%password=x%' OR line = 'reset the password = now'", .postgres),
            ("SELECT 'https://db.example/reset?user=a@b', 'password'", .postgres),
            ("SELECT password AS \"Password\" FROM t", .postgres),
            ("SELECT * FROM users WHERE password IN ('x') OR lower(name) = 'ann'", .postgres),
            ("SELECT identified, kind AS 'flag' FROM t", .mysql),
            (#"INSERT INTO notes (password, body) VALUES (NULL, 'it\'s')"#, .mysql),
            ("ALTER USER a PASSWORD EXPIRE INTERVAL 90 DAY COMMENT 'ops'", .mysql),
            ("ALTER ROLE a PASSWORD NULL VALID UNTIL '2030-01-01'", .postgres),
            ("CREATE USER a IDENTIFIED BY ''", .mysql),
            ("SELECT * FROM orders WHERE city = 'Hà Nội'", .sqlserver),
            ("CREATE TABLE t (a int) ENGINE=FEDERATED CONNECTION='backend/t'", .mysql),
            ("CREATE TABLE t (a int) ENGINE=FEDERATED CONNECTION='mysql://ann@db:3306/shop/t'", .mysql),
            ("CREATE TABLE t (a int) ENGINE=FEDERATED CONNECTION='mysql://ann:@db:3306/shop/t'", .mysql),
            (#"CREATE TABLE t (a int) ENGINE=SPIDER COMMENT='srv "backend", table "t"'"#, .mysql),
            (#"CREATE TABLE t (a int) COMMENT='user "ann", password ""'"#, .mysql),
            (#"CREATE TABLE t (a int COMMENT 'the "password" of ann', b int COMMENT 'old password "x"')"#, .mysql),
            ("CREATE TABLE t (a int) ENGINE=SPIDER `REMOTE_USER`='ann' `REMOTE_TABLE`='t'", .mysql),
            ("SELECT 'https://db.example:443/a?b=c@d', 'https://db.example/a?user=b&next=c'", .postgres),
            ("SELECT * FROM OPENROWSET(BULK 'C:\\a.csv', FORMATFILE = 'C:\\a.fmt', SINGLE_CLOB) AS r", .sqlserver),
            ("SELECT * FROM OPENROWSET('p', 'Server=db;Trusted_Connection=yes', 'SELECT 1') AS r", .sqlserver),
            ("SELECT * FROM OPENROWSET('p', 'db';'sa';'', 'SELECT 1') AS r", .sqlserver),
            ("SELECT * FROM users WHERE password_hint = 'my ' || 'cat'", .postgres),
            ("SELECT 'password_hint=' || 'my cat', 'password' || 'x', 'password'", .postgres),
            ("SELECT 'the password = ' + 'none', N'pwd' + 'x'", .sqlserver),
            ("SELECT 'password=' || name || 'x', 'password=', 'x' FROM users", .postgres),
            ("SELECT 'password='::text AS a, 'x' AS b", .postgres),
            ("SELECT (('password='::text || name) || 'x'::text), f('password='::text), 'x'::text", .postgres),
            ("SELECT CONCAT('password', 'x'), LOCATE('password=', 'x'), CONCAT(REPLACE('password=', 'a', 'b'), 'x')", .mysql),
        ]
        for (sql, driver) in statements { #expect(redact(sql, driver) == sql) }
        // Only the literal after the word is a password.
        #expect(redact("UPDATE users SET name = 'ann', password = 'hunter2' WHERE id = 1", .postgres)
            == "UPDATE users SET name = 'ann', password = '\(mask)' WHERE id = 1")
    }

    @Test(arguments: [
        ("SELCT 1; -- ALTER ROLE ann PASSWORD '‹hunter2›'", .postgres),
        ("/* ALTER LOGIN a WITH PASSWORD = N'‹hunter2›' */ SELECT 'x' -- don't", .sqlserver),
        ("SELECT 1 # SET PASSWORD = '‹hunter2›'\n, 2", .mysql),
        ("SELECT 1 -- CONNECTION 'host=db password=‹hunter2›'", .postgres),
        ("SELECT 1 -- Server=db;Pwd=‹hunter2›", .sqlserver),
        ("CREATE SUBSCRIPTION s CONNECTION 'host=db password=‹hunter2 dbname=x›' PUBLICATION p", .postgres),
        ("CREATE SUBSCRIPTION s CONNECTION 'host=db password = ‹''hunter 2''›' PUBLICATION p", .postgres),
        ("CREATE SUBSCRIPTION s CONNECTION $$host=db password=‹hunter2›$$ PUBLICATION p", .postgres),
        ("CREATE SUBSCRIPTION s CONNECTION 'postgresql://ann:‹hunter2›@db/x' PUBLICATION p", .postgres),
        ("SELECT * FROM dblink('\n password=‹hunter2›', 'SELECT 1') AS t (a int)", .postgres),
        ("DO $$ BEGIN PERFORM dblink_connect('host=db password=‹hunter2›'); END $$", .postgres),
        ("SELECT 'a\\', dblink('host=db password=‹hunter2›')", nil),
        ("SELECT * FROM OPENROWSET('MSOLEDBSQL', 'Server=db;UID=sa;Pwd=‹{hunter;2}›', 'SELECT 1')", .sqlserver),
        ("SELECT * FROM OPENDATASOURCE('MSOLEDBSQL', 'Data Source=db;User ID=sa;Password=‹hunter2›').x.dbo.t", .sqlserver),
        ("CREATE CREDENTIAL c WITH IDENTITY = 'ann', SECRET = '‹hunter2›'", .sqlserver),
        ("ALTER DATABASE SCOPED CREDENTIAL c WITH IDENTITY = 'ann', SECRET = N'‹hunter2›'", .sqlserver),
        ("EXEC sp_addlinkedsrvlogin @rmtsrvname = 'db', @rmtuser = 'sa', @rmtpassword = N'‹hunter2›'", .sqlserver),
        ("EXEC sp_addlinkedserver @server = 'db', @provstr = 'Server=db;Pwd=‹hunter2›'", .sqlserver),
        ("EXEC ('EXEC sp_addlogin @loginame = ''ann'', @passwd = ''‹hunter2›''')", .sqlserver),
        ("CREATE TABLE t (a int) ENGINE=FEDERATED CONNECTION='mysql://ann:‹hunter2›@db:3306/shop/t'", .mysql),
        ("CREATE TABLE t (a int) ENGINE=FEDERATED CONNECTION='mysql://ann:‹hun?ter 2#hunter›@db/shop/t'", .mysql),
        ("CREATE TABLE t (a int) ENGINE=CONNECT CONNECTION='jdbc:mysql://db/shop?user=ann&password=‹hunter2›'", .mysql),
        ("CREATE TABLE t (a int) ENGINE=CONNECT `OPTION_LIST`='user=ann,password=‹hunter2,host=db›'", .mysql),
        ("CREATE TABLE t (a int) ENGINE=SPIDER `REMOTE_PASSWORD`='‹hunter2›' `REMOTE_USER`='ann'", .mysql),
        (#"CREATE TABLE t (a int) ENGINE=SPIDER COMMENT='user "ann", password "‹hunter2", table "t"›'"#, .mysql),
        ("CREATE TABLE t (a int) ENGINE=SPIDER CONNECTION='user ''ann'', password ''‹hunter2''›'", .mysql),
        ("CREATE SUBSCRIPTION s CONNECTION 'postgresql://db/x?password=‹hunter2›' PUBLICATION p", .postgres),
        ("CREATE USER MAPPING FOR ann SERVER s OPTIONS (user 'ann', password '‹hunter2›')", .postgres),
        ("ALTER USER MAPPING FOR ann SERVER s OPTIONS (SET sslpassword '‹hunter2›')", .postgres),
        ("SELECT * FROM OPENROWSET('MSOLEDBSQL', 'db';'sa';'‹hunter2›', 'SELECT 1') AS r", .sqlserver),
        ("EXEC ('SELECT * FROM OPENROWSET(''p'', ''db'';''sa'';''‹hunter2›'', ''SELECT 1'') AS r')", .sqlserver),
        ("SELECT 'password=' || '‹hunter2›'", .postgres),
        ("SELECT dblink_connect('host=db password=' || E'‹hunter2›')", .postgres),
        ("SELECT 'host=' || h || ' password=' /* a */ || -- b\n '‹hunter2›' FROM t", .postgres),
        ("CREATE VIEW v AS SELECT ('password='::text || '‹hunter2›'::text) AS c", .postgres),
        ("SELECT 'password='::character varying || '‹hunter2›' AS c", .postgres),
        ("SELECT 'password='\n'‹hunter2›'", .postgres),
        ("DO $$ BEGIN PERFORM dblink_connect('host=db password=' -- a\n || '‹hunter2›'); END $$", .postgres),
        ("DO $$ BEGIN PERFORM dblink_connect(concat('host=db password=', '‹hunter2›')); END $$", .postgres),
        ("SELECT 'Server=db;Pwd=' + N'‹hunter2›'", .sqlserver),
        ("EXEC sp_addlinkedserver @server = 'db', @provstr = 'Server=db;Pwd=' + '‹hunter2›'", .sqlserver),
        ("SELECT CONCAT('host=', upper(h), ' password=', '‹hunter2›') FROM t", .mysql),
        ("SELECT concat_ws('', 'password=', /* a */ '‹hunter2›')", .mysql),
        ("UPDATE users SET password = '' || '‹hunter2›' WHERE id = 1", .postgres),
        // The way PostgreSQL shows an expression.
        ("SELECT dblink((('host=db'::text || ' password='::text) || '‹hunter2›'::text), 'SELECT 1'::text)", .postgres),
        ("ALTER TABLE t ADD CHECK ((dsn <> (('password='::text) || ('‹hunter2›'::text))))", .postgres),
        ("ALTER TABLE t ADD CHECK (((dsn)::text <> (('password='::character varying)::text || '‹hunter2›'::text)))", .postgres),
        ("SELECT concat(('host=db'::text || ' password='::text), '‹hunter2›'::text)", .postgres),
        ("DO $$ BEGIN PERFORM f((('a=1'::text || ' password='::text) /* b */ ) || ( '‹hunter2›'::text)); END $$", .postgres),
        (#"SELECT CONCAT(a, 'x\'', 'password=', '‹hunter2›')"#, .mysql),
    ] as [(String, DriverID?)])
    func masksEveryFormOfASecret(marked: String, driver: DriverID?) throws {
        let sql = marked.filter { !"‹›".contains($0) }
        let open = try #require(marked.firstIndex(of: "‹")), close = try #require(marked.firstIndex(of: "›"))
        let expected = "\(marked[..<open])\(mask)\(marked[marked.index(after: close)...])"
        #expect(redact(sql, driver) == expected)
        #expect(!redact(sql, nil).contains("hunter"))
        #expect(redact(redact(sql, driver), driver) == expected)
        // The write prompt shows the text from the first token to the last.
        #expect(DangerGuard.classify(sql, driver: driver).allSatisfy { !$0.display.contains("hunter") })
        #expect(SQLSecretRedactor.showsPassword(in: NSRange(sql.startIndex..., in: sql), of: sql, driver: driver))
    }

    /// Every part of a password in several literals.
    @Test func masksEachOfTheLiteralsThatAreJoined() {
        #expect(redact("SELECT 'password=hun' || 'ter' || '2', 'x' || 'y'", .postgres)
            == "SELECT 'password=\(mask)' || '\(mask)' || '\(mask)', 'x' || 'y'")
        #expect(redact("UPDATE users SET password = 'hun' + 'ter2', note = 'a' + 'b'", .sqlserver)
            == "UPDATE users SET password = '\(mask)' + '\(mask)', note = 'a' + 'b'")
    }

    @Test func masksEveryPieceInTheParenthesesOfPostgreSQL() {
        let view = "SELECT (((('host=db'::text || ' password='::text) || 'hun'::text) || 'ter'::text) || '2'::text) AS dsn, 'x'::text AS y"
        let shown = "SELECT (((('host=db'::text || ' password='::text) || '\(mask)'::text) || '\(mask)'::text) || '\(mask)'::text) AS dsn, 'x'::text AS y"
        #expect(redact(view, .postgres) == shown)
        #expect(redact(view, nil) == shown)
    }

    /// The literal that ends in `\'` can be read in two ways, so the lexer
    /// does not read these.
    @Test func aCommaBehindAConcatJoinsNothing() {
        #expect(redact(#"UPDATE users SET name = CONCAT(a, 'x\''), password = 'pw', role = 'admin' WHERE id = 1"#, .mysql)
            == #"UPDATE users SET name = CONCAT(a, 'x\''), password = '\#(mask)', role = 'admin' WHERE id = 1"#)
        #expect(redact(#"INSERT INTO t VALUES (CONCAT(a, 'x\''), 'host=db password=pw', 'admin')"#, .mysql)
            == #"INSERT INTO t VALUES (CONCAT(a, 'x\''), 'host=db password=\#(mask)', 'admin')"#)
    }

    @Test func leavesALongViewAlone() {
        let columns = (0..<2000).map { "'c\($0)=' || t.c\($0) || ', ' AS label_\($0), t.password_hint = 'hint \($0)' AS is_\($0)" }
        let view = "CREATE VIEW v AS SELECT " + columns.joined(separator: ",\n") + " FROM t"
        #expect(redact(view, .postgres) == view)
    }

    /// A text that grows eightfold may not take sixty-four times as long.
    /// Each piece makes the scan look for what follows it.
    @Test(arguments: [
        "'password=' /* ", "'password=' -- ", "'password=' -- a\n", "PASSWORD /* ", "-- PASSWORD\n", "pwd= ", "'password=' || ",
        "CONCAT('password=', ", "-- 'password=' )\n) ",
    ])
    func readsALongTextInLinearTime(piece: String) {
        // The quote that never closes keeps the lexer from reading it.
        expectLinearTime { "x " + String(repeating: piece, count: $0) + "\n'" }
    }

    /// One string of many pieces, beside one that can be read in two ways.
    @Test(arguments: ["a://b ", "a://b '' ", #"a://b \' "#])
    func readsALongLiteralInLinearTime(piece: String) {
        expectLinearTime { "SELECT '" + String(repeating: piece, count: $0) + #"', 'y\''"# }
    }

    private func expectLinearTime(_ text: (Int) -> String) {
        let clock = ContinuousClock()
        func time(_ count: Int) -> Duration {
            let sql = text(count)
            return (0..<3).map { _ in clock.measure { _ = SQLSecretRedactor.redact(sql, driver: .mysql) } }.min() ?? .zero
        }
        let short = time(2_000), long = time(16_000)
        #expect(long < short * 32, "\(short), then \(long)")
    }

    @Test func redactingTwiceChangesNothingMore() {
        for (sql, driver) in [
            ("SET PASSWORD FOR 'bob'@'%' = 'new' REPLACE 'old'", DriverID.mysql),
            ("CREATE USER a IDENTIFIED BY 'hunter2", .mysql),
            ("CREATE LOGIN [app] WITH PASSWORD = N'x'", .sqlserver),
        ] {
            let once = redact(sql, driver)
            #expect(redact(once, driver) == once)
        }
    }

    /// Whatever the dialects write for a password, no part of it is shown.
    @Test(arguments: ["hunter2", "it's", #"a\'b"#, #"end\"#, "\u{0301}x'", "mật khẩu", "x' PASSWORD 'y", "a\"b`c$$d"])
    func generatedStatementsShowNoPassword(password: String) throws {
        let dialects: [(any SQLDialect, DriverID)] = [
            (PostgresDialect(), .postgres), (SQLServerDialect(), .sqlserver),
            (MySQLDialect().adjustedForQuotingSettings(.text("STRICT_TRANS_TABLES")), .mysql),
            (MySQLDialect().adjustedForQuotingSettings(.text("NO_BACKSLASH_ESCAPES")), .mysql),
        ]
        for (dialect, driver) in dialects {
            for sql in [
                dialect.createUserSQL(username: "app", password: password, host: nil),
                dialect.alterUserPasswordSQL(username: "app", password: password, host: nil),
            ] {
                let sql = try #require(sql)
                let literal = dialect.plainQuotedString(password)
                let prefix = literal.hasPrefix("N") ? "N" : literal.hasPrefix("E") ? "E" : ""
                let head = sql.unicodeScalars.dropLast(literal.unicodeScalars.count)
                for shown in [redact(sql, driver), redact(sql, nil)] {
                    #expect(shown.hasPrefix(String(head) + "\(prefix)'\(mask)"), "\(sql) shown as \(shown)")
                    #expect(shown.unicodeScalars.count <= head.count + prefix.count + mask.count + 2, "\(shown)")
                }
            }
        }
    }

    // MARK: Error messages

    private func message(_ text: String, _ sql: String, _ driver: DriverID) -> String {
        SQLSecretRedactor.redact(message: text, of: [sql], driver: driver)
    }

    @Test func masksThePasswordAnErrorQuotes() {
        let mysql = "CREATE USER a IDENTIFIED 'hunter2'"
        #expect(message("right syntax to use near ''hunter2'' at line 1", mysql, .mysql)
            == "right syntax to use near ''\(mask)'' at line 1")
        #expect(message(#"syntax error at or near "'hunter2'""#, "CREATE ROLE a PASSWORD = 'hunter2'", .postgres)
            == #"syntax error at or near "'\#(mask)'""#)
        #expect(message("Incorrect syntax near 'hunter2'.", "CREATE LOGIN a WITH PASSWORD 'hunter2'", .sqlserver)
            == "Incorrect syntax near '\(mask)'.")
        // The server cut its excerpt inside the password.
        #expect(message("near 'IDENTIFIED BY 'hunt' at line 1", "CREATE USER a X IDENTIFIED BY 'hunter2'", .mysql)
            == "near 'IDENTIFIED BY '\(mask)' at line 1")
        // Doubled in the statement, single in the message.
        #expect(message("Incorrect syntax near 'o'brien'.", "CREATE LOGIN a WITH PASSWORD 'o''brien'", .sqlserver)
            == "Incorrect syntax near '\(mask)'.")
        // The password has no known end, so any excerpt can hold a part.
        #expect(message("use near 's hunter2'' at line 1", "CREATE USER a IDENTIFIED BY 'it's hunter2'", .mysql)
            == "use near '\(mask)'")
    }

    /// MySQL quotes the connection string of a FEDERATED table it refuses, cut
    /// after 64 characters.
    @Test func masksThePasswordInAnAddressAnErrorQuotes() {
        let sql = "CREATE TABLE t (a int) ENGINE=FEDERATED CONNECTION='mysql://ann:hunter2@db'"
        #expect(message("The data source connection string 'mysql://ann:hunter2@db' is not in the correct format", sql, .mysql)
            == "The data source connection string 'mysql://ann:\(mask)@db' is not in the correct format")
        #expect(message("The data source connection string 'mysql://ann:hunt' is not in the correct format", sql, .mysql)
            == "The data source connection string 'mysql://ann:\(mask)' is not in the correct format")
        #expect(message("Table 'hunter2x' exists: ann, hunter2", sql, .mysql) == "Table 'hunter2x' exists: ann, hunter2")
    }

    /// The server ended the literal at the quote after the backslash, so it
    /// stopped at the rest of the password.
    @Test func masksTheRestOfAPasswordAnErrorQuotes() {
        #expect(message(#"syntax error at or near "hunter2""#, #"CREATE ROLE a PASSWORD 'it\'hunter2'"#, .postgres)
            == "syntax error at or near '\(mask)'")
        #expect(message("use near 's hunter2'' at line 1", #"CREATE USER a IDENTIFIED BY 'it\'s hunter2'"#, .mysql)
            == "use near '\(mask)'")
        #expect(message("Incorrect syntax near 'hunter2'.", #"CREATE LOGIN a WITH PASSWORD = N'it\'hunter2'"#, .sqlserver)
            == "Incorrect syntax near '\(mask)'")
        #expect(message(#"syntax error at or near "$$hunter2$$""#, "CREATE ROLE a PASSWORD 'x' $$hunter2$$", .postgres)
            == #"syntax error at or near "$$\#(mask)$$""#)
    }

    @Test func leavesWordsOfAnErrorThatMatchAShortPassword() {
        let sql = "CREATE USER bob IDENTIFIED BY 'a'"
        let text = "Operation CREATE USER failed for 'bob'@'%', a password is too short"
        #expect(message(text, sql, .mysql) == text)
        #expect(message(text, "SELECT 1", .mysql) == text)
    }

    // MARK: The mask as a password

    @Test func recognisesTheMaskOnlyWhereAPasswordBelongs() {
        #expect(SQLSecretRedactor.setsMask("ALTER ROLE a PASSWORD '\(mask)'", driver: .postgres))
        #expect(SQLSecretRedactor.setsMask("CREATE LOGIN a WITH PASSWORD = N'\(mask)'", driver: .sqlserver))
        #expect(!SQLSecretRedactor.setsMask("SELECT '\(mask)' AS password", driver: .postgres))
        #expect(!SQLSecretRedactor.setsMask("ALTER ROLE a PASSWORD 'x'", driver: .postgres))
    }

    /// A statement copied from history would set the mask as the password, so
    /// it is refused before anything is sent.
    @Test func aStatementThatSetsTheMaskIsNotSent() async throws {
        let connection = RecordedConnection()
        let session = Session(
            id: UUID(), profileID: nil, isProduction: false, config: ConnectionConfig(driver: .postgres, name: "recorded"),
            connection: connection, capabilities: Capabilities(), dialect: PostgresDialect(),
            driverDisplayName: "Recorded", tunnel: nil, recordHistory: false
        )
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        let error = await #expect(throws: DriverError.self) {
            for try await _ in QueryService.execute(
                "ALTER ROLE a PASSWORD '\(mask)'", on: session, autoLimit: nil, recordHistory: false
            ) {}
        }

        guard case .passwordMasked = error else {
            Issue.record("refused with \(String(describing: error))")
            return
        }
        #expect(connection.statements == [])
    }
}
