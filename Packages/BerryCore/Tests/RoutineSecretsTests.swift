import BerryDriverKit
import Foundation
import Testing

@testable import BerryCore

private func plpgsql(_ body: String) -> String {
    "CREATE FUNCTION f() RETURNS void LANGUAGE plpgsql AS $$ \(body) $$"
}

/// Every value to mask stands between `‹` and `›`, and every other literal
/// stays.
@Suite("Secrets in the text of a routine")
struct RoutineSecretsTests {
    private let mask = SQLSecretRedactor.mask

    /// All ways to ask see the same: the masked text, the prompt before a
    /// write, the editor, and the check before a statement is run.
    /// - Parameter isAlone: Whether the text is one routine and nothing else.
    private func check(_ marked: String, _ driver: DriverID, isAlone: Bool = true, sourceLocation: SourceLocation = #_sourceLocation) {
        let sql = marked.filter { !"‹›".contains($0) }
        let expected = marked.replacingOccurrences(of: "‹[^›]*›", with: mask, options: .regularExpression)
        let shown = SQLSecretRedactor.redact(sql, driver: driver)
        #expect(shown == expected, sourceLocation: sourceLocation)
        #expect(SQLSecretRedactor.redact(shown, driver: driver) == expected, sourceLocation: sourceLocation)
        if isAlone { #expect(SQLSecretRedactor.redact(routine: sql, driver: driver) == expected, sourceLocation: sourceLocation) }
        #expect(SQLSecretRedactor.holdsPassword(sql, driver: driver), sourceLocation: sourceLocation)
        #expect(!SQLSecretRedactor.holdsPassword(shown, driver: driver), sourceLocation: sourceLocation)
        #expect(SQLSecretRedactor.setsMask(shown, driver: driver), sourceLocation: sourceLocation)
        #expect(!SQLSecretRedactor.redact(sql, driver: nil).contains("zq"), sourceLocation: sourceLocation)
        let prompts = DangerGuard.classify(sql, driver: driver).map(\.display)
        #expect(prompts.filter { $0.contains("zq") }.isEmpty, "\(prompts)", sourceLocation: sourceLocation)
    }

    // MARK: What gives a value to a name

    @Test(arguments: [
        (plpgsql("BEGIN v_password := '‹zq1x›'; PERFORM g('kept'); END"), .postgres),
        (plpgsql("BEGIN v_token := '‹zq1x›' || v_host || '‹zq2x›'; v_note := 'kept'; END"), .postgres),
        (plpgsql("BEGIN SELECT '‹zq1x›' INTO v_password; SELECT 'kept' INTO v_note; END"), .postgres),
        ("CREATE PROCEDURE p() BEGIN SET @api_key = '‹zq1x›'; SET @note = 'kept'; SET @token := '‹zq2x›'; END", .mysql),
        ("CREATE PROCEDURE dbo.p AS SELECT @token = N'‹zq1x›', @note = N'kept' SET @apiKey = '‹zq2x›' SELECT 'kept'", .sqlserver),
        ("CREATE TRIGGER t AFTER INSERT ON a BEGIN UPDATE c SET api_key = '‹zq1x›', note = 'kept'; END", .sqlite),
    ] as [(String, DriverID)])
    func anAssignmentToASecretIsMasked(marked: String, driver: DriverID) { check(marked, driver) }

    @Test(arguments: [
        (plpgsql("DECLARE v_secret CONSTANT varchar(20) NOT NULL := '‹zq1x›'; v_note text := 'kept'; BEGIN END"), .postgres),
        (plpgsql("DECLARE v_token cfg.value%TYPE = '‹zq1x›'; BEGIN END"), .postgres),
        ("CREATE PROCEDURE p() BEGIN DECLARE v_secret varchar(20) CHARACTER SET utf8mb4 DEFAULT '‹zq1x›'; DECLARE a char(4) DEFAULT 'kept'; END", .mysql),
        ("CREATE PROCEDURE p() BEGIN DECLARE v_password, a varchar(20) DEFAULT '‹zq1x›'; END", .mysql),
        ("CREATE PROCEDURE p AS DECLARE @pwd AS nvarchar(50) = N'‹zq1x›', @note nvarchar(50) = N'kept'", .sqlserver),
    ] as [(String, DriverID)])
    func aDeclaredSecretIsMasked(marked: String, driver: DriverID) { check(marked, driver) }

    @Test(arguments: [
        (plpgsql("BEGIN IF p_token <> '‹zq1x›' THEN RAISE 'kept'; END IF; END"), .postgres),
        (plpgsql("BEGIN IF '‹zq1x›' = p_token OR v_note = 'kept' THEN RETURN; END IF; END"), .postgres),
        (plpgsql("BEGIN IF p_token IS DISTINCT FROM '‹zq1x›' THEN RAISE 'kept'; END IF; END"), .postgres),
        ("CREATE TRIGGER t BEFORE INSERT ON a FOR EACH ROW WHEN (((new.api_key)::text = '‹zq1x›'::text)) EXECUTE FUNCTION f('kept')", .postgres),
        ("CREATE PROCEDURE p() BEGIN IF p_token NOT IN ('‹zq1x›', '‹zq2x›') THEN SET @a = 'kept'; END IF; END", .mysql),
        ("CREATE PROCEDURE p AS IF @api_key = '‹zq1x›' PRINT 'kept'", .sqlserver),
        ("CREATE PROCEDURE p AS SELECT CASE @token WHEN '‹zq1x›' THEN 1 ELSE 0 END, 'kept'", .sqlserver),
        ("CREATE TRIGGER t AFTER INSERT ON a WHEN NEW.token = '‹zq1x›' BEGIN SELECT 'kept'; END", .sqlite),
    ] as [(String, DriverID)])
    func aComparisonWithASecretIsMasked(marked: String, driver: DriverID) { check(marked, driver) }

    @Test(arguments: [
        (plpgsql("BEGIN PERFORM call_api(secret_key => '‹zq1x›', note => 'kept'); END"), .postgres),
        ("CREATE PROCEDURE p AS EXEC dbo.call_api @secret_key = N'‹zq1x›', @note = N'kept'", .sqlserver),
    ] as [(String, DriverID)])
    func aNamedArgumentIsMasked(marked: String, driver: DriverID) { check(marked, driver) }

    @Test(arguments: [
        (plpgsql("BEGIN INSERT INTO cfg (name, api_key) VALUES ('kept', '‹zq1x›'), ('kept', '‹zq2x›'); END"), .postgres),
        (plpgsql("BEGIN UPDATE cfg SET (api_key, name) = ('‹zq1x›', 'kept'); END"), .postgres),
        ("CREATE PROCEDURE p() BEGIN INSERT INTO cfg (api_key, name) SELECT '‹zq1x›', 'kept' UNION ALL SELECT '‹zq2x›', 'kept'; END", .mysql),
        ("CREATE PROCEDURE p AS INSERT dbo.cfg ([name], [Api Key]) OUTPUT inserted.id VALUES (N'kept', N'‹zq1x›') SELECT 'kept'", .sqlserver),
        ("CREATE TRIGGER t AFTER INSERT ON a BEGIN INSERT INTO cfg (name, token) VALUES ('kept', '‹zq1x›'); END", .sqlite),
    ] as [(String, DriverID)])
    func theColumnOfAnInsertDecides(marked: String, driver: DriverID) { check(marked, driver) }

    @Test(arguments: [
        (plpgsql("BEGIN v := pgp_sym_encrypt('kept', '‹zq1x›', 'cipher-algo=aes256'); END"), .postgres),
        ("CREATE PROCEDURE p() BEGIN SET @v = AES_ENCRYPT('kept', '‹zq1x›'); END", .mysql),
        ("CREATE PROCEDURE p AS SET @v = ENCRYPTBYPASSPHRASE(N'‹zq1x›', N'kept')", .sqlserver),
        ("CREATE PROCEDURE p AS EXEC master.dbo.sp_addlinkedsrvlogin 'kept', 'false', NULL, 'sa', '‹zq1x›'", .sqlserver),
    ] as [(String, DriverID)])
    func thePhraseOfAnEncryptionIsMasked(marked: String, driver: DriverID) { check(marked, driver) }

    @Test(arguments: [
        (plpgsql("BEGIN v := 'Authorization: Bearer ‹zq1x›'; END"), .postgres),
        (plpgsql("BEGIN v := http_header('Authorization', 'Bearer ‹zq1xK9zq›'); END"), .postgres),
        (plpgsql("BEGIN v := 'Authorization: Bearer ' || '‹zq1x›' || v_end; END"), .postgres),
        (plpgsql(#"BEGIN v := '{"api_key": "‹zq1x›", "user": "kept"}'; END"#), .postgres),
        ("CREATE PROCEDURE p() BEGIN SET @u = 'https://ann:‹zq1x›@api.example/v1'; END", .mysql),
        ("CREATE PROCEDURE p AS SET @h = N'Authorization: Basic ‹zq1x›'", .sqlserver),
    ] as [(String, DriverID)])
    func aBearerTokenInTextIsMasked(marked: String, driver: DriverID) { check(marked, driver) }

    @Test(arguments: [
        ("CREATE FUNCTION f(p_token text DEFAULT '‹zq1x›', p_note text DEFAULT 'kept') RETURNS int LANGUAGE sql AS 'SELECT 1'", .postgres),
        ("CREATE PROCEDURE p @token nvarchar(20) = N'‹zq1x›', @note nvarchar(20) = N'kept' AS SELECT 1", .sqlserver),
        ("CREATE OR REPLACE FUNCTION public.f()\n LANGUAGE sql\n SET \"app.api_key\" TO '‹zq1x›'\nAS $function$SELECT 'kept'$function$", .postgres),
    ] as [(String, DriverID)])
    func aDefaultOfAParameterIsMasked(marked: String, driver: DriverID) { check(marked, driver) }

    @Test(arguments: [
        (plpgsql("BEGIN EXECUTE 'INSERT INTO cfg (name, api_key) VALUES (''kept'', ''‹zq1x›'')'; END"), .postgres),
        (plpgsql("BEGIN EXECUTE $q$SET app.api_key TO '‹zq1x›'$q$; END"), .postgres),
        ("CREATE FUNCTION f() RETURNS void LANGUAGE plpgsql AS 'BEGIN v_token := ''‹zq1x›''; v_note := ''kept''; END'", .postgres),
        ("CREATE PROCEDURE p AS EXEC(N'UPDATE cfg SET api_key = N''‹zq1x›'', name = N''kept''')", .sqlserver),
        (#"CREATE PROCEDURE p() BEGIN PREPARE s FROM "UPDATE cfg SET api_key = '‹zq1x›', name = 'kept'"; END"#, .mysql),
    ] as [(String, DriverID)])
    func aStatementInAStringIsRead(marked: String, driver: DriverID) { check(marked, driver) }

    @Test(arguments: [
        (plpgsql("BEGIN -- once password=‹zq1x› was used\n NULL; END"), .postgres),
        ("CREATE PROCEDURE p() BEGIN /* api_key: ‹zq1x› */ SET @note = 'kept'; END", .mysql),
    ] as [(String, DriverID)])
    func aSecretInACommentIsMasked(marked: String, driver: DriverID) { check(marked, driver) }

    /// Around the name, the comparison is the same.
    @Test(arguments: [
        (plpgsql("BEGIN IF COALESCE(p_token, '') <> '‹zq1x›' THEN RAISE 'kept'; END IF; END"), .postgres),
        (plpgsql("BEGIN IF encode(digest(p_token, 'sha256'), 'hex') = '‹zq1x›' THEN RETURN; END IF; END"), .postgres),
        ("CREATE PROCEDURE p AS IF ISNULL(@api_key, '') <> '‹zq1x›' THROW 50000, 'kept', 1", .sqlserver),
        ("CREATE PROCEDURE p AS SET @h = ISNULL(LOWER(@api_key), N'‹zq1x›')", .sqlserver),
        ("CREATE PROCEDURE p() BEGIN IF '‹zq1x›' <> IFNULL(p_token, '') OR STRCMP('‹zq2x›', p_token) <> 0 THEN SET @a = 'kept'; END IF; END", .mysql),
    ] as [(String, DriverID)])
    func aFunctionAroundTheNameIsPassed(marked: String, driver: DriverID) { check(marked, driver) }

    /// The name says nothing, and the function that gets it does.
    @Test(arguments: [
        (plpgsql("DECLARE v_k text := '‹zq1x›'; v_note text := 'kept'; BEGIN v := pgp_sym_encrypt(v_note, v_k::text); END"), .postgres),
        ("CREATE FUNCTION f(p_k text DEFAULT '‹zq1x›') RETURNS bytea LANGUAGE sql AS $$ SELECT pgp_sym_encrypt('kept', p_k) $$", .postgres),
        ("CREATE PROCEDURE p() BEGIN SET @k = SHA2('‹zq1x›', 512); SET @a = 'kept'; SET @c = AES_ENCRYPT(@a, @k); END", .mysql),
        ("CREATE PROCEDURE p AS DECLARE @k nvarchar(20) = N'‹zq1x›', @a nvarchar(20) = N'kept'; SET @c = ENCRYPTBYPASSPHRASE(@k, @a)", .sqlserver),
    ] as [(String, DriverID)])
    func aVariableThatIsAKeyIsASecret(marked: String, driver: DriverID) { check(marked, driver) }

    @Test func aKeyIsOneInItsOwnRoutineOnly() {
        let sql = "CREATE PROCEDURE p() BEGIN SET @k = 'zq1x'; SET @c = AES_ENCRYPT('kept', @k); END; "
            + "CREATE PROCEDURE q() BEGIN SET @k = 'kept'; END"
        #expect(SQLSecretRedactor.redact(sql, driver: .mysql) == sql.replacingOccurrences(of: "zq1x", with: mask))
    }

    @Test(arguments: [
        (plpgsql("BEGIN INSERT INTO settings (name, kind, value) VALUES ('app.api_key', 'kept', '‹zq1x›'), ('city', 'kept', 'kept'); END"), .postgres),
        (plpgsql("BEGIN INSERT INTO s VALUES ('api_key', '‹zq1x›') ON CONFLICT (n) DO UPDATE SET value = '‹zq2x›', note = 'kept'; END"), .postgres),
        (plpgsql("BEGIN PERFORM set_config('app.api_key', '‹zq1x›', false); PERFORM set_config('app.city', 'kept', false); END"), .postgres),
        (plpgsql("BEGIN v := jsonb_build_object('user', 'kept', 'X-Api-Key', '‹zq1x›', 'kind', 'password', 'a', 'kept'); END"), .postgres),
        (plpgsql("BEGIN UPDATE settings SET value = '‹zq1x›', note = 'kept' WHERE name = 'api_key' AND city = 'kept'; END"), .postgres),
        (plpgsql("BEGIN MERGE INTO c USING (VALUES ('kept', '‹zq1x›')) AS s (name, api_key) ON true WHEN MATCHED THEN DO NOTHING; END"), .postgres),
        (plpgsql("BEGIN WITH c (name, api_key) AS (VALUES ('kept', '‹zq1x›')) INSERT INTO t SELECT * FROM c; END"), .postgres),
        ("CREATE PROCEDURE p() BEGIN SET @a = JSON_SET(@a, '$.api_key', '‹zq1x›', '$.city', 'kept'); END", .mysql),
        ("CREATE PROCEDURE p AS EXEC sp_set_session_context N'api_key', N'‹zq1x›'; EXEC sp_set_session_context N'city', N'kept'", .sqlserver),
        ("CREATE PROCEDURE p AS EXEC dbo.put @name = N'api_key', @value = N'‹zq1x›', @note = N'kept'", .sqlserver),
    ] as [(String, DriverID)])
    func aTextThatNamesASecretDecidesAboutTheNext(marked: String, driver: DriverID) { check(marked, driver) }

    @Test(arguments: [
        (plpgsql("BEGIN EXECUTE format('ALTER ROLE app PASSWORD %L VALID UNTIL %L', '‹zq1x›', 'kept'); END"), .postgres),
        (plpgsql("BEGIN EXECUTE format('INSERT INTO %I (name, %I) VALUES (%L, %L)', 'cfg', 'api_key', 'kept', '‹zq1x›'); END"), .postgres),
        (plpgsql("BEGIN v := format('%2$s Authorization: Bearer %1$s', '‹zq1x›', 'kept'); END"), .postgres),
        (plpgsql("BEGIN EXECUTE 'ALTER ROLE app PASSWORD ' || quote_literal('‹zq1x›'); END"), .postgres),
        (plpgsql("BEGIN EXECUTE 'UPDATE cfg SET name = $1, api_key = $2' USING 'kept', '‹zq1x›'; END"), .postgres),
        ("CREATE PROCEDURE p AS SET @s = N'ALTER LOGIN app WITH PASSWORD = ' + QUOTENAME('‹zq1x›', '''')", .sqlserver),
    ] as [(String, DriverID)])
    func anArgumentFillsThePlaceOfASecret(marked: String, driver: DriverID) { check(marked, driver) }

    @Test(arguments: [
        ("CREATE FUNCTION app.get_api_key() RETURNS text LANGUAGE sql AS $$ SELECT 'kept'; SELECT '‹zq1x›' WHERE 'kept' <> '' $$", .postgres),
        ("CREATE FUNCTION get_api_key(p_kind text) RETURNS text LANGUAGE plpgsql AS $$ BEGIN IF p_kind = 'kept' THEN RETURN '‹zq1x›'; END IF; END $$",
         .postgres),
        ("CREATE FUNCTION get_api_key() RETURNS varchar(40) DETERMINISTIC RETURN '‹zq1x›'", .mysql),
        ("CREATE FUNCTION get_api_key() RETURNS varchar(40) BEGIN SET @a = 'kept'; RETURN '‹zq1x›'; END", .mysql),
        ("CREATE FUNCTION [dbo].[Get Api Key]() RETURNS nvarchar(40) AS BEGIN RETURN CASE @a WHEN 'kept' THEN N'‹zq1x›' END END", .sqlserver),
    ] as [(String, DriverID)])
    func aFunctionNamedForASecretReturnsOne(marked: String, driver: DriverID) { check(marked, driver) }

    @Test(arguments: [
        ("CREATE TRIGGER t AFTER INSERT ON a BEGIN UPDATE c SET api_key = \"‹zq1x›\", note = 'kept'; END", .sqlite),
        ("CREATE PROCEDURE p AS SET @api_key = \"‹zq1x›\"", .sqlserver),
    ] as [(String, DriverID)])
    func aTextInDoubleQuotesIsMasked(marked: String, driver: DriverID) { check(marked, driver) }

    @Test(arguments: [
        ("DO $$ BEGIN v_token := '‹zq1x›'; v_note := 'kept'; END $$", .postgres),
        ("DO LANGUAGE plpgsql 'BEGIN v_token := ''‹zq1x›''; END'", .postgres),
        ("DO $$ BEGIN CREATE FUNCTION f() RETURNS void AS $x$ BEGIN v_token := '‹zq1x›'; v_note := 'kept'; END $x$ LANGUAGE plpgsql; END $$",
         .postgres),
        ("CREATE FUNCTION begin() RETURNS void AS 'BEGIN v_token := ''‹zq1x›''; v_note := ''kept''; END' LANGUAGE plpgsql", .postgres),
        ("CREATE EVENT e ON SCHEDULE EVERY 1 DAY DO BEGIN SET @a = 'kept'; SET @api_key = '‹zq1x›'; END", .mysql),
        ("CREATE OR REPLACE PACKAGE BODY k AS PROCEDURE p() AS BEGIN SET @api_key = '‹zq1x›'; END; END", .mysql),
    ] as [(String, DriverID)])
    func blocksEventsAndPackagesAreRoutines(marked: String, driver: DriverID) { check(marked, driver) }

    @Test(arguments: [
        ("CREATE PROCEDURE p AS EXEC xp_cmdshell 'bcp db.dbo.t out c:\\t.txt -c -S srv -U kept -P ‹zq1x›'", .sqlserver),
        (plpgsql("BEGIN COPY t FROM PROGRAM 'curl -s -u kept:‹zq1x› https://api.example/v1'; END"), .postgres),
        (plpgsql("BEGIN -- IF p_token <> '‹zq1x›' THEN don't\n NULL; END"), .postgres),
        ("CREATE PROCEDURE p AS CREATE SYMMETRIC KEY k WITH KEY_SOURCE = '‹zq1x›', IDENTITY_VALUE = 'kept' ENCRYPTION BY CERTIFICATE c", .sqlserver),
        ("CREATE PROCEDURE p AS EXEC sp_setapprole 'kept', {Encrypt N'‹zq1x›'}, 'odbc'", .sqlserver),
        (plpgsql("BEGIN CREATE SERVER s FOREIGN DATA WRAPPER w OPTIONS (host 'kept', token '‹zq1x›'); END"), .postgres),
        (plpgsql("BEGIN v_aes_key := '‹zq1x›'; v_role_key := 'kept'; END"), .postgres),
    ] as [(String, DriverID)])
    func otherPlacesOfASecret(marked: String, driver: DriverID) { check(marked, driver) }

    /// A number stands without quotes, and so does its mask.
    @Test func aNumberIsMasked() {
        let sql = "CREATE PROCEDURE p() BEGIN SET @pin = 918273; SET @note = 918273; SET @otp = 0; END"
        let shown = SQLSecretRedactor.redact(sql, driver: .mysql)
        #expect(shown == "CREATE PROCEDURE p() BEGIN SET @pin = \(mask); SET @note = 918273; SET @otp = 0; END")
        #expect(SQLSecretRedactor.redact(shown, driver: .mysql) == shown)
        #expect(SQLSecretRedactor.setsMask(shown, driver: .mysql))
    }

    // MARK: What stays

    @Test(arguments: [
        "v_password := NULL;", "v_password := '';", "v_password := p_password;", "v_token := f(p_token, v_salt);", "IF v_token IS NULL THEN x := 'kept'; END IF;",
        "v_token := (SELECT value FROM cfg WHERE name = 'kept');", "INSERT INTO cfg (name, api_key) VALUES ('kept', p_key);",
        "SELECT token, name INTO a, b FROM s WHERE name = 'kept';", "UPDATE user_token t SET name = 'kept' WHERE id = 1;",
        "v_sql := 'SELECT 1 FROM s WHERE token = ''' || v_a || ''' AND name = ''' || v_b || '''';", "RAISE 'Wrong token: %', v_id;",
        "RAISE 'The net user count is wrong';", "v := 'The bearer token is missing';", "v := 'Basic plan';",
        "v := digest(v_a, 'sha256');", "v := encode(v_a, 'hex');",
        // A text that is run, a length, a format and the name of a setting.
        "EXECUTE 'SELECT token FROM s WHERE id = 1' INTO v_token;",
        "EXECUTE 'SELECT token FROM ' || quote_ident(t) || ' WHERE name = ''a''' INTO v_token;",
        "EXECUTE format('SELECT %I FROM s WHERE name = %L', 'token', 'kept') INTO v_token;",
        "EXECUTE 'UPDATE s SET note = $1 WHERE token = $2' USING 'kept', v_token;", "IF length(p_token) >= 4096 THEN x := 'kept'; END IF;",
        "v_token := encode(gen_random_bytes(32), 'hex');", "v_token := current_setting('app.api_key', true);",
        "SELECT current_setting('app.api_key') INTO v_token;", "v_token := COALESCE((SELECT value FROM cfg WHERE name = 'api_key'), v_a);",
        "x := CASE v_token WHEN v_a THEN 'active' ELSE 'expired' END;", "RAISE 'Invalid token: expected 32 characters';",
        "IF v_kind IN ('token', 'kept') THEN x := ARRAY['password', 'kept']; END IF;", "x := replace(v_a, 'password', 'kept');",
        "x := 'password'; y := 'kept';", "PERFORM f('password'); PERFORM g('kept');", "IF v_kind = 'password' THEN RETURN; END IF;",
        // A column, no value, and a setting that is no secret.
        "UPDATE cfg SET api_key = p_key;", "INSERT INTO cfg (n) VALUES (1) ON CONFLICT (n) DO UPDATE SET api_key = p_key;",
        "SET app.api_key TO DEFAULT;", "SET app.city TO kept;",
        "PERFORM pg_notify('token', 'kept');", "x := regexp_replace(v_a, 'password', 'kept');",
        "PERFORM has_column_privilege('s', 'token', 'SELECT');", "UPDATE settings SET value = 'kept' WHERE name = 'city';",
        "v_token := '''' || replace(v_a, '''', '''''') || '''';",
    ])
    func whatIsNoSecretStays(body: String) {
        let sql = plpgsql("BEGIN \(body) END")
        #expect(SQLSecretRedactor.redact(sql, driver: .postgres) == sql)
        #expect(SQLSecretRedactor.redact(routine: sql, driver: .postgres) == sql)
    }

    /// The code between two texts is shown, and nothing else that stands there.
    @Test(arguments: [
        "x := f('password' /* zq1x */, 'kept');", "x := f('password', 918273, 'kept');", "x := f('password', $q$zq1x$q$);",
        "PERFORM set_config('password', 'zq1x', false);", "EXECUTE 'ALTER ROLE app PASSWORD ''zq1x''' || v_a;",
    ])
    func aValueBehindATextThatEndsInAPasswordStaysMasked(body: String) {
        for sql in [plpgsql("BEGIN \(body) END"), "DO $$ BEGIN \(body) END $$"] {
            let shown = SQLSecretRedactor.redact(sql, driver: .postgres)
            #expect(!shown.contains("zq1x") && !shown.contains("918273"), "\(shown)")
        }
    }

    /// Of PL/pgSQL, behind a text that ends in the word "password".
    private static let statementsWithABareValue: [String] = [
        // Behind a word that opens a block.
        "IF v_a THEN ALTER USER app PASSWORD zq1x; END IF;", "IF v_a THEN NULL; ELSIF v_b THEN CREATE USER app IDENTIFIED BY zq1x; END IF;",
        "WHILE v_a LOOP ALTER ROLE app PASSWORD = zq1x; END LOOP;", "FOR r IN SELECT 1 LOOP ALTER ROLE app PASSWORD \"zq1x\"; END LOOP;",
        "CASE WHEN v_a THEN ALTER USER app PASSWORD zq1x; END CASE;", "IF v_a THEN NULL; ELSE ALTER USER app PASSWORD zq-1x; END IF;",
        "IF v_a THEN SET app.api_key TO zq1x; END IF;", "IF v_a THEN CREATE SERVER s FOREIGN DATA WRAPPER w OPTIONS (token zq1x); END IF;",
        // Whatever signs it has, and in the branch of a CASE that is a statement.
        "IF v_a THEN ALTER USER app PASSWORD zq(1x; END IF;", "IF v_a THEN NULL; ELSE CREATE USER app IDENTIFIED BY zq(1x; END IF;",
        "WHILE v_a LOOP CREATE USER app IDENTIFIED BY zq(1x; END LOOP;", "y := zq(1x;", "y := zq(1)x;",
        "CASE WHEN v_a THEN y := zq1x; END CASE;", "CASE v_x WHEN 1 THEN y := zq1x; ELSE y := zq2x; END CASE;",
        // Any word of a statement that names a secret or gives a value.
        "y := \"zq1x\";", "y := (zq1x);", "y := v_a + zq1x;", "y := v_a || zq1x;", "y[1] := zq1x;", "y = zq1x;",
        "y := zqPassword;", "y := f(v_a) || zq1x;",
        "IF api_key = \"zq1x\" THEN NULL; END IF;", "IF p_token <> zq1x THEN NULL; END IF;", "IF p_token != zq1x THEN NULL; END IF;",
        "IF p_token IN (v_a, zq1x) THEN NULL; END IF;", "IF p_token NOT LIKE zq1x THEN NULL; END IF;", "IF zq1x = p_token THEN NULL; END IF;",
        "IF p_token IS DISTINCT FROM zq1x THEN NULL; END IF;", "v_token := CASE WHEN v_a THEN v_b ELSE zq1x END;", "SELECT zq1x INTO v_token;",
        "SELECT v_a, zq1x INTO v_b, v_token;", "PERFORM h(v_a, token => zq1x);", "PERFORM h(y := zq1x);",
        "PERFORM h(token => v_a || zq1x);", "PERFORM h(token => (h(v_a) || zq1x), y := v_b);", "RETURN zq1x;", "RETURN v_a || zq1x;",
        "INSERT INTO cfg AS c (name, api_key) SELECT v_a, zq1x;", "INSERT INTO cfg (name, api_key) VALUES(v_a, zq1x);",
        "UPDATE cfg SET name = v_a, api_key = zq1x WHERE id = 1;", "UPDATE cfg SET (name, api_key) = (v_a, zq1x);",
        "MERGE INTO c USING (VALUES (v_a, zq1x)) AS s (name, api_key) ON true WHEN MATCHED THEN DO NOTHING;",
        "WITH c (name, api_key) AS (SELECT v_a, zq1x) INSERT INTO t SELECT * FROM c;",
        // A comment, whatever it says.
        "y := g(v_a); -- zq1x\n", "y := g(v_a); /* zq1x\n * zq2x */", "NULL; -- zq1x -- zq2x\n",
    ]

    /// The quotes around the value are not doubled, or there are none.
    private static let bodiesWithABareValue: [String] = [
        "EXECUTE 'ALTER ROLE app PASSWORD 'zq1x' LOGIN';", "EXECUTE 'ALTER ROLE app PASSWORD'zq1x' LOGIN';",
        "EXECUTE 'ALTER ROLE app PASSWORD 'zq-x!y zq' LOGIN';", "EXECUTE 'ALTER ROLE app PASSWORD' zq1x ' LOGIN';",
        "EXECUTE 'ALTER ROLE app PASSWORD' zq1x==' LOGIN';", "EXECUTE 'ALTER ROLE app PASSWORD' zq1x(' LOGIN';",
        "EXECUTE 'CREATE USER MAPPING FOR app SERVER s OPTIONS (user 'u', password 'zq1x')';",
        "PERFORM dblink_connect('host=db password='zq1x' user=u');", "PERFORM dblink_connect('host=db password=' || zq1x || ' user=u');",
        "PERFORM set_config('password', zq1x, 'x');", "PERFORM f('password'); SET app.api_key TO zq1x; PERFORM g('x');",
        "PERFORM f('password'); CREATE USER app IDENTIFIED BY zq1x; PERFORM g('x');",
        "PERFORM f('password'); ALTER USER app PASSWORD zq1x; PERFORM g('x');",
        "PERFORM f('password'); CREATE SERVER s FOREIGN DATA WRAPPER w OPTIONS (token zq1x); PERFORM g('x');",
        "PERFORM f('password'); COPY t FROM STDIN WITH (password zq1x); PERFORM g('x');",
        "PERFORM f('password'); \\set token zq1x\n PERFORM g('x');", "PERFORM f('password'); y := zq1x; PERFORM g('x');",
        "PERFORM f('password'); INSERT INTO cfg (name, api_key) VALUES (v_a, zq1x); PERFORM g('x');",
        "PERFORM f('password'); y := v_a; -- the token is zq1x\n PERFORM g('x');", "EXECUTE 'ALTER ROLE app PASSWORD')zq1x(' LOGIN';",
        "EXECUTE 'ALTER ROLE app PASSWORD';zq1x:=' LOGIN';",
    ] + statementsWithABareValue.map { "PERFORM f('password'); \($0) PERFORM g('x');" }

    @Test(arguments: bodiesWithABareValue)
    func aWordThatCanBeTheValueIsMasked(body: String) {
        for sql in [plpgsql("BEGIN \(body) END"), "DO $$ BEGIN \(body) END $$"] {
            let shown = SQLSecretRedactor.redact(sql, driver: .postgres)
            #expect(!shown.contains("zq") && shown.contains(mask), "\(shown)")
            #expect(SQLSecretRedactor.redact(routine: sql, driver: .postgres) == shown)
            #expect(SQLSecretRedactor.redact(shown, driver: .postgres) == shown)
            #expect(SQLSecretRedactor.setsMask(shown, driver: .postgres), "\(shown)")
        }
    }

    /// A text can end in the word "password" and say no more. The statements
    /// behind it stay, and so does a record of what changes in them.
    @Test(arguments: [
        "SELECT id INTO v_id FROM users WHERE name = p_name AND hash = p_hash; IF v_id IS NULL THEN RAISE EXCEPTION 'Invalid username or password'; "
            + "END IF; UPDATE users SET last_login = now() WHERE id = v_id; RETURN ‹v_id›;",
        "EXECUTE 'ALTER ROLE ' || quote_ident(p_role) || ' PASSWORD '‹ || quote_literal(p_pwd)›; "
            + "UPDATE accounts SET changed = now() WHERE name = p_role; RETURN;",
        "IF p_field = 'password' THEN INSERT INTO audit (field, who) VALUES (p_field, current_user); END IF; RETURN NEW;",
        "IF v_a THEN RAISE EXCEPTION 'Wrong password'; ELSE DELETE FROM attempts WHERE name = p_name; END IF; PERFORM g('kept');",
        "PERFORM f('password'‹, v_a)›; UPDATE t SET a = v_b WHERE id = 1; PERFORM g('kept');",
        "EXECUTE concat('ALTER ROLE ', v_r, ' PASSWORD '‹, quote_literal(p_pwd))›; UPDATE t SET a = v_b; PERFORM g('kept');",
        "IF v_a THEN RAISE EXCEPTION 'Wrong password'; END IF; UPDATE users SET hash = crypt(p_password, gen_salt('bf')) WHERE id = v_id;",
        "PERFORM f('password'); INSERT INTO log (who, at) VALUES (p_name, h(p_password)); TRUNCATE t; PERFORM g('kept');",
        "PERFORM f('password'); PERFORM h(token => ‹v_b›, v_a); RETURN h(v_a); PERFORM g('kept');",
        "PERFORM f('password'); v_ok := h(p_password, v_a); IF p_password IS NULL THEN RETURN; END IF; PERFORM g('kept');",
        "PERFORM f('password'); MERGE INTO t USING s ON t.id = s.id WHEN MATCHED THEN DO NOTHING; PERFORM g('kept');",
        "PERFORM f('password'); v_c := CASE WHEN v_a THEN v_b ELSE v_d END; SELECT CASE WHEN v_a THEN v_b END INTO v_c; PERFORM g('kept');",
        "PERFORM f('password'); WHILE v_a LOOP NULL; END LOOP outer_loop; PERFORM g('kept');",
        // The verb, the table and the columns, and what a call is handed.
        "PERFORM f('password'); INSERT INTO app.users (name, password) VALUES (‹p_name›, ‹p_password›); RETURN ‹v_id›; PERFORM g('kept');",
        "PERFORM f('password'); INSERT INTO users (name, password) VALUES(‹p_name›, crypt(p_password, v_salt)); PERFORM g('kept');",
        "PERFORM f('password'); UPDATE users SET password = ‹p_new›, changed = now() WHERE name = ‹p_name›; PERFORM g('kept');",
        "PERFORM f('password'); SELECT password INTO v_pwd FROM users WHERE name = ‹p_name›; PERFORM g('kept');",
        "PERFORM f('password'); SELECT password INTO v_pwd FROM users u, roles AS r WHERE u.name = ‹p_name›; PERFORM g('kept');",
        "PERFORM f('password'); UPDATE users u SET password = ‹p_new› WHERE u.name = ‹p_name›; PERFORM g('kept');",
    ])
    func theStatementsBehindATextStay(marked: String) {
        let body = marked.filter { !"‹›".contains($0) }
        let expected = marked.replacingOccurrences(of: "‹[^›]*›", with: mask, options: .regularExpression)
        for (sql, shown) in [(plpgsql("BEGIN \(body) END"), plpgsql("BEGIN \(expected) END")), ("DO $$ BEGIN \(body) END $$", "DO $$ BEGIN \(expected) END $$")] {
            #expect(SQLSecretRedactor.redact(sql, driver: .postgres) == shown)
            #expect(SQLSecretRedactor.redact(routine: sql, driver: .postgres) == shown)
            #expect(SQLSecretRedactor.redact(shown, driver: .postgres) == shown)
        }
    }

    /// A text is read until it stays the same, and a mask that stands without
    /// quotes says nothing of the code beside it.
    @Test func aMaskHidesNothingBesideIt() {
        let sql = plpgsql("BEGIN x := f('password'); y := g('kept'); PERFORM h('password', v_a, 'x'); END")
        let expected = plpgsql("BEGIN x := f('password'); y := g('kept'); PERFORM h('password'\(mask)'x'); END")
        #expect(SQLSecretRedactor.redact(sql, driver: .postgres) == expected)
        #expect(SQLSecretRedactor.redact(routine: sql, driver: .postgres) == expected)
        #expect(SQLSecretRedactor.redact(expected, driver: .postgres) == expected)
    }

    /// Also one that is a word of the language.
    @Test(arguments: [("PASSWORD ';null;' LOGIN", ";null;"), ("PASSWORD'null ' LOGIN", "null"), ("PASSWORD' null' LOGIN", "null")])
    func aValueThatTouchesItsQuotesIsMasked(end: String, value: String) {
        let shown = SQLSecretRedactor.redact(plpgsql("BEGIN EXECUTE 'ALTER ROLE app \(end)'; END"), driver: .postgres)
        #expect(!shown.contains(value) && shown.contains("' LOGIN'"), "\(shown)")
    }

    @Test func theCodeAroundASettingIsMaskedWithIt() {
        for sql in [plpgsql("BEGIN PERFORM f('password'§'x'); END"), "DO $$ BEGIN PERFORM f('password'§'x'); END $$"] {
            let written = sql.replacingOccurrences(of: "§", with: "); SET search_path TO zq1x; PERFORM g(")
            #expect(SQLSecretRedactor.redact(written, driver: .postgres) == sql.replacingOccurrences(of: "§", with: mask))
        }
    }

    /// PostgreSQL takes it as it stands.
    @Test(arguments: [
        (plpgsql("BEGIN SET app.api_key TO ‹zq1x›; PERFORM g('kept'); END"), .postgres),
        ("DO $$ BEGIN SET LOCAL app.api_key = ‹zq-1x›; SET app.city = kept; END $$", .postgres),
        (plpgsql("BEGIN ALTER ROLE app SET app.api_key = ‹9zq1x›; END"), .postgres),
        (plpgsql("BEGIN SET app.api_key TO \"‹zq1x›\"; END"), .postgres),
        (plpgsql("BEGIN EXECUTE 'SET app.api_key TO ‹zq1x›'; END"), .postgres),
        ("CREATE FUNCTION f() RETURNS int LANGUAGE sql SET app.api_key = ‹zq1x› AS $$ SELECT 1 $$", .postgres),
        ("ALTER FUNCTION f() SET app.api_key = ‹zq1x›", .postgres),
    ] as [(String, DriverID)])
    func theValueOfASettingNeedsNoQuotes(marked: String, driver: DriverID) { check(marked, driver) }

    /// There the word behind `=` is the name of another one.
    @Test(arguments: [
        ("CREATE PROCEDURE p() BEGIN SET v_token = p_token; SET NEW.token = OLD.token; END", .mysql),
        ("CREATE PROCEDURE p() LANGUAGE SQL BEGIN SET v_token = p_token; END", .mysql),
        ("ALTER PROCEDURE p AS SET @token = @other", .sqlserver),
    ] as [(String, DriverID)])
    func aVariableThatIsSetFromAnotherStays(sql: String, driver: DriverID) {
        #expect(SQLSecretRedactor.redact(sql, driver: driver) == sql)
        #expect(SQLSecretRedactor.redact(routine: sql, driver: driver) == sql)
    }

    /// Without a `;` nothing but the next word ends a value.
    @Test func aStatementBehindAValueStays() {
        let head = "CREATE PROCEDURE p AS SET @token = 'zq1x' "
        for rest in ["SELECT 'kept'", "PRINT 'kept'", "IF @a = 'kept' SELECT 1", "EXEC q 'kept'", "INSERT INTO t (a) VALUES ('kept')"] {
            #expect(SQLSecretRedactor.redact(head + rest, driver: .sqlserver) == "CREATE PROCEDURE p AS SET @token = '\(mask)' " + rest)
        }
        // A parenthesis that never closes ends with its statement.
        #expect(SQLSecretRedactor.redact("CREATE PROCEDURE p() BEGIN SET @token = f('zq1x'; SET @a = 'kept'; END", driver: .mysql)
            == "CREATE PROCEDURE p() BEGIN SET @token = f('\(mask)'; SET @a = 'kept'; END")
    }

    @Test(arguments: [
        ("api_key", true), ("p_token", true), ("apiKey", true), ("v_password", true), ("secret_key", true), ("\"Api Key\"", true),
        ("public_key", false), ("primary_key", false), ("token_count", false), ("key", false), ("password_expired", false),
    ])
    func namesOfSecretsAndTheirNeighbours(name: String, isSecret: Bool) {
        let shown = SQLSecretRedactor.redact(plpgsql("BEGIN UPDATE t SET \(name) = 'zq1x'; END"), driver: .postgres)
        #expect(shown.contains("zq1x") != isSecret, "\(shown)")
    }

    @Test func aNameKeepsItsMeaningInAnyQuotes() {
        for name in ["[Api Key]", "[cfg].[Api Key]", "@token", "cfg.[api_key]"] {
            for driver in [DriverID.sqlserver, nil] {
                let shown = SQLSecretRedactor.redact("CREATE PROCEDURE [dbo].[p] AS UPDATE cfg SET \(name) = 'zq1x', a = 'kept'", driver: driver)
                #expect(!shown.contains("zq1x") && shown.contains("kept"), "\(shown)")
            }
        }
        let shown = SQLSecretRedactor.redact("CREATE PROCEDURE p() BEGIN UPDATE cfg SET `api_key` = 'zq1x'; END", driver: .mysql)
        #expect(!shown.contains("zq1x"), "\(shown)")
    }

    // MARK: Every question

    /// A `;` cuts the body, and only its first piece says what it is.
    @Test(arguments: ["", #" SET @note = 'it\'s';"#])
    func everyQuestionSeesTheSamePlaces(between: String) {
        let sql = "CREATE PROCEDURE p() BEGIN SET @api_key = 'zq1x';\(between) SET @token = 'zq2x'; END"
        let shown = "CREATE PROCEDURE p() BEGIN SET @api_key = '\(mask)';\(between) SET @token = '\(mask)'; END"
        #expect(SQLSecretRedactor.redact(sql, driver: .mysql) == shown)
        #expect(SQLSecretRedactor.redact(routine: sql, driver: .mysql) == shown)
        #expect(SQLSecretRedactor.holdsPassword(sql, driver: .mysql) && !SQLSecretRedactor.holdsPassword(shown, driver: .mysql))
        #expect(SQLSecretRedactor.setsMask(shown, driver: .mysql) && !SQLSecretRedactor.setsMask(sql, driver: .mysql))
        for value in ["zq1x", "zq2x"] {
            #expect(SQLSecretRedactor.showsPassword(in: (sql as NSString).range(of: value), of: sql, driver: .mysql))
            let message = SQLSecretRedactor.redact(message: "right syntax to use near ''\(value)'' at line 1", of: [sql], driver: .mysql)
            #expect(!message.contains(value), "\(message)")
        }
        let prompts = DangerGuard.classify(sql, driver: .mysql).map(\.display)
        #expect(prompts.filter { $0.contains("zq") }.isEmpty, "\(prompts)")
        #expect(prompts.joined().contains("@token = '\(mask)'"), "\(prompts)")
    }

    @Test func aMaskedRoutineIsNotRun() {
        for sql in [
            plpgsql("BEGIN v_token := '\(mask)'; END"), plpgsql("BEGIN v := 'Authorization: Bearer \(mask)'; END"),
            plpgsql("BEGIN EXECUTE 'UPDATE cfg SET api_key = ''\(mask)'''; END"), plpgsql("BEGIN -- api_key=\(mask)\n NULL; END"),
        ] {
            #expect(SQLSecretRedactor.setsMask(sql, driver: .postgres), "\(sql)")
        }
        // A routine that masks a value itself.
        #expect(!SQLSecretRedactor.setsMask(plpgsql("BEGIN RETURN '\(mask)'; END"), driver: .postgres))
    }

    @Test func theEditorKnowsThatARoutineHoldsAPassword() {
        #expect(SQLSecretRedactor.holdsPassword(plpgsql("BEGIN v_token := 'zq1x'; END"), driver: .postgres))
        #expect(!SQLSecretRedactor.holdsPassword(plpgsql("BEGIN v_note := 'kept'; END"), driver: .postgres))
        #expect(!SQLSecretRedactor.holdsPassword("SELECT * FROM s WHERE token = 'x1'", driver: .postgres))
    }

    @Test func anEarlierMaskIsKept() {
        let before = "BEGIN PERFORM dblink_connect('host=db password=\(mask)'); v_token := 'zq1x'; ALTER ROLE a PASSWORD '\(mask)'; END"
        let after = before.replacingOccurrences(of: "zq1x", with: mask)
        #expect(SQLSecretRedactor.redact(plpgsql(before), driver: .postgres) == plpgsql(after))
        #expect(SQLSecretRedactor.redact(routine: before, driver: .postgres) == after)
    }

    /// Texts of a few pieces in any order.
    @Test func maskingTwiceIsMaskingOnce() {
        let pieces = [
            "'", "'", "''", "\"", " ", " ", "\n", ";", "(", ")", ",", "||", " := ", " = ", "@token", "v_password ", "api_key", "text ", "DEFAULT ",
            "'zq1x'", "'token='", "Bearer ", "INSERT INTO t (api_key) VALUES ", "SELECT ", "CASE ", "END ", "--", "/*", "*/", "\\", "$$", "9182",
        ]
        var numbers = ValueMaskTests.Numbers(state: 5)
        var changing: [String] = []
        for round in 0..<8_000 {
            let text = (0..<Int.random(in: 3...12, using: &numbers)).map { _ in pieces.randomElement(using: &numbers)! }.joined()
            let driver = [DriverID.postgres, .mysql, .sqlserver, .sqlite][round % 4]
            guard let once = SQLSecretRedactor.redact(routine: text, driver: driver),
                  let twice = SQLSecretRedactor.redact(routine: once, driver: driver)
            else { continue }
            if once != twice { changing.append(text) }
        }
        #expect(changing.isEmpty)
    }

    // MARK: Parts and broken texts

    /// Neither says that it belongs to a routine.
    @Test func aBodyAndItsParametersAreReadAlone() {
        #expect(SQLSecretRedactor.redact(routine: "BEGIN SET NEW.token = 'zq1x'; END", driver: .mysql) == "BEGIN SET NEW.token = '\(mask)'; END")
        #expect(SQLSecretRedactor.redact(routine: "p_id integer, p_token text DEFAULT 'zq1x'::text", driver: .postgres)
            == "p_id integer, p_token text DEFAULT '\(mask)'::text")
    }

    /// These say something about a secret and return none.
    @Test(arguments: ["check_password", "is_valid_token", "generate_password", "hash_password", "count_tokens", "city"])
    func aFunctionWithAnotherNameReturnsNone(name: String) {
        let sql = "CREATE FUNCTION \(name)() RETURNS text LANGUAGE plpgsql AS $$ BEGIN RETURN 'kept'; END $$"
        #expect(SQLSecretRedactor.redact(sql, driver: .postgres) == sql)
    }

    /// A body in a literal ends with its statement, and what follows is a
    /// statement as any other.
    @Test(arguments: [
        ("DO $$ BEGIN v_token := '‹zq1x›'; END $$; SELECT * FROM sessions WHERE token = 'x1'", .postgres),
        ("DO $$ BEGIN v_token := '‹zq1x›'; END $$; UPDATE sessions SET api_key = 'x1' WHERE id = 1; "
            + "CREATE FUNCTION f() RETURNS int LANGUAGE sql AS $$ SELECT 1 $$ -- token: ‹zq2x›", .postgres),
        ("-- token: ‹zq1x›\nDO $$ BEGIN NULL; END $$; SELECT 'x1' AS token; DO $$ BEGIN v_token := '‹zq2x›'; END $$", .postgres),
        ("CREATE FUNCTION f() RETURNS text LANGUAGE sql BEGIN ATOMIC SELECT 1; SELECT id FROM s WHERE token = '‹zq1x›'; END; "
            + "SELECT * FROM sessions WHERE token = 'x1'", .postgres),
        ("CREATE FUNCTION f() RETURNS void AS 'BEGIN v_token := ''‹zq1x›''; END' LANGUAGE plpgsql; SELECT * FROM s WHERE token = 'x1'", .postgres),
    ] as [(String, DriverID)])
    func aBodyInALiteralEndsWithItsStatement(marked: String, driver: DriverID) {
        check(marked, driver, isAlone: false)
        let sql = marked.filter { !"‹›".contains($0) }
        #expect(DangerGuard.classify(sql, driver: driver).map(\.display).joined().contains("x1'"))
    }

    @Test func aStatementBehindARoutineIsAnOrdinaryOne() {
        for sql in [
            "DO $$ BEGIN PERFORM 1; END $$; SELECT * FROM sessions WHERE token = 'x1'",
            "ALTER FUNCTION f() OWNER TO app; UPDATE sessions SET note = 'a' WHERE token = 'x1'",
            "CREATE FUNCTION f() RETURNS int LANGUAGE sql AS 'SELECT 1'; SELECT * FROM sessions WHERE token = 'x1'",
        ] {
            #expect(SQLSecretRedactor.redact(sql, driver: .postgres) == sql)
            #expect(!SQLSecretRedactor.setsMask(sql.replacingOccurrences(of: "x1", with: mask), driver: .postgres))
            if !sql.hasPrefix("ALTER") { #expect(SQLSecretRedactor.redact(sql, driver: nil) == sql) }
        }
    }

    /// With no engine known these have a body that is cut at each `;`.
    @Test func aLiteralBehindAnotherASEndsNoBody() {
        for start in [
            "CREATE PROCEDURE p WITH EXECUTE AS 'dbo' AS SET LANGUAGE us_english; ",
            "CREATE PROCEDURE p() LANGUAGE SQL BEGIN SELECT a AS 'b'; ", "CREATE PROCEDURE p AS SELECT a AS 'b'; ",
        ] {
            let sql = start + "SET @token = 'zq1x'; END"
            #expect(SQLSecretRedactor.redact(sql, driver: nil) == sql.replacingOccurrences(of: "zq1x", with: mask))
        }
    }

    /// The text that is run is what differs.
    @Test func twoRoutinesStayTwo() {
        let texts = ["a", "b"].map { plpgsql("BEGIN EXECUTE 'SELECT token FROM s WHERE city = ''\($0)''' INTO v_token; END") }
        #expect(SQLSecretRedactor.redact(routine: texts[0], driver: .postgres) != SQLSecretRedactor.redact(routine: texts[1], driver: .postgres))
    }

    @Test func anUnclosedQuoteGivesNoText() {
        for (text, driver) in [
            ("BEGIN SET @a = 'zq1x; END", DriverID.mysql), ("BEGIN /* SET @a = 1; END", .mysql),
            (plpgsql("BEGIN v := 'zq1x; END"), .postgres), ("CREATE FUNCTION f() RETURNS int AS $$ BEGIN", .postgres),
        ] {
            #expect(SQLSecretRedactor.redact(routine: text, driver: driver) == nil, "\(text)")
        }
        // An apostrophe in a comment opens nothing, and one reading of a
        // backslash is enough.
        for (text, driver) in [
            ("BEGIN -- don't\n SET @a = 1; END", DriverID.mysql), (#"BEGIN SET @a = 'C:\'; END"#, .mysql),
            (plpgsql("BEGIN -- don't\n END"), .postgres), ("CREATE FUNCTION f() RETURNS int AS $$$$", .postgres),
            ("CREATE FUNCTION f() RETURNS int LANGUAGE plpython3u AS $$ # don't $$", .postgres),
        ] {
            #expect(SQLSecretRedactor.redact(routine: text, driver: driver) == text, "\(text)")
        }
    }

    /// A quote ends the value or not by a setting of the server.
    @Test func aBackslashIsReadBothWays() {
        for driver in [DriverID.mysql, .postgres] {
            let shown = SQLSecretRedactor.redact(routine: #"BEGIN v_token := 'zq1x\'; v_note := 'zq2x\'; END"#, driver: driver)
            #expect(shown?.contains("zq1x") == false, "\(shown ?? "nil")")
        }
    }

    /// The signs for a text are those of the language.
    @Test func aBodyInAnotherLanguageIsReadAsWords() {
        let sql = "CREATE FUNCTION f() RETURNS int LANGUAGE plpython3u AS $$\napi_key = \"zq1x\"\nname = \"kept\"\n$$"
        #expect(SQLSecretRedactor.redact(sql, driver: .postgres) == sql.replacingOccurrences(of: "zq1x", with: mask))
    }

    @Test(arguments: [
        "SET @token = 'x'; ", "token := (SELECT ", "INSERT INTO t (token) VALUES (", "INSERT INTO t (token) SELECT 'a', ", "DECLARE token, ",
        "'token=' || ", "CASE token WHEN ", "'Authorization: a ", "bearer ", "f(token = ", "$a$ token := ", "-- token: x\n", "SET @pwd = 'a\\';",
        "COALESCE(token, ", "AES_ENCRYPT(@k, ", "format('token = %L', ", "'token=%s' || format(", "EXECUTE 'a $1' USING ", "EXEC p 'token', ",
        "('token', ", "UPDATE t SET a = 'x', ", "UPDATE t SET a = 'x' WHERE b = 'token' ", "CASE WHEN ", "(SELECT a FROM ",
        "WITH c (token) AS (SELECT 'a', ",
        "(VALUES ('token', ", "OPTIONS (token 'x', ", "bcp -P ", "curl -u a", "-- 'x'\n", "DO $$ ",
        "CREATE PROCEDURE q() SET @k = 'x'; ", "RETURN SELECT 'a', ",
    ])
    func aLongBodyTakesLinearTime(piece: String) {
        SQLSecretRedactorTests().expectLinearTime(
            { "CREATE PROCEDURE p() BEGIN " + String(repeating: piece, count: $0) }, pieces: 500,
            redact: { text in
                for driver in [DriverID.mysql, .postgres] {
                    _ = SQLSecretRedactor.redact(text, driver: driver)
                    _ = DangerGuard.classify(text, driver: driver)
                }
                return ""
            }
        )
    }

    /// None of them ends the value that the first one begins.
    @Test(arguments: ["!", "#", "%", "?", "@", "^", "!,", "?)"])
    func aRunOfSignsTakesLinearTime(signs: String) {
        SQLSecretRedactorTests().expectLinearTime(
            { "DO $$ BEGIN PERFORM f('password'); y := " + String(repeating: signs, count: $0) + "; PERFORM g('x'); END $$" },
            redact: { SQLSecretRedactor.redact($0, driver: .postgres) }
        )
    }

    /// Each call has the next one, and all that is in it, for its first argument.
    @Test(arguments: [("format(", "'kept'", ", 1)"), ("f(format(", "'kept'", " || 'token=%s', 1))"), ("sp_executesql ", "'a', '@p int', 1", "")])
    func aFirstArgumentInAnotherTakesLinearTime(open: String, middle: String, close: String) {
        SQLSecretRedactorTests().expectLinearTime(
            { "CREATE PROCEDURE p() BEGIN SET @a = " + String(repeating: open, count: $0) + middle + String(repeating: close, count: $0) + "; END" },
            pieces: 500, redact: { text in
                for driver in [DriverID.mysql, .sqlserver] { _ = SQLSecretRedactor.redact(text, driver: driver) }
                return ""
            }
        )
    }

    /// The prompt before a write shows each piece of a script by itself.
    @Test func eachPieceOfAScriptBelongsToItsRoutine() {
        let body = "CREATE PROCEDURE p() BEGIN SET @a = 'kept'; SET @token = 'zq1x'; END"
        for start in ["", "/* \(String(repeating: "long ", count: 1_000)) */ ", "# don't\n", "SELECT 1; "] {
            let prompts = DangerGuard.classify(start + body, driver: .mysql).map(\.display).joined(separator: "\n")
            #expect(!prompts.contains("zq1x") && prompts.contains("@token = '\(mask)'"), "\(prompts.suffix(200))")
        }
        let prompts = DangerGuard.classify("DO $$ BEGIN DELETE FROM s WHERE token = 'zq1x'; END $$", driver: .postgres).map(\.display)
        #expect(prompts.filter { $0.contains("zq1x") }.isEmpty, "\(prompts)")
    }

    /// Words of a table that also begin a routine.
    @Test func aLongScriptIsClassifiedInLinearTime() {
        SQLSecretRedactorTests().expectLinearTime(
            { "CREATE TABLE processed_orders (a int);" + String(repeating: "INSERT INTO processed_orders VALUES (1);", count: $0) }, pieces: 500,
            redact: { text in
                _ = DangerGuard.classify(text, driver: .mysql)
                return ""
            }
        )
    }
}
