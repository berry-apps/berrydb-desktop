import BerryDriverKit
import Foundation
import Testing

@testable import BerryCore

/// Every account to take out stands between `‹` and `›` with its quotes and its
/// host, and nothing else changes.
@Suite("Accounts in the text of a routine")
struct RoutineAccountsTests {
    private func check(_ marked: String, _ driver: DriverID, names: [String]? = nil, sourceLocation: SourceLocation = #_sourceLocation) {
        let sql = marked.filter { !"‹›".contains($0) }
        let expected = marked.replacingOccurrences(of: "‹[^›]*›", with: SQLSecretRedactor.accountPlaceholder, options: .regularExpression)
        guard case .removed(let text, let found) = SQLSecretRedactor.removingAccounts(routine: sql, driver: driver) else {
            Issue.record("nothing was taken out", sourceLocation: sourceLocation)
            return
        }
        #expect(text == expected, sourceLocation: sourceLocation)
        if let names { #expect(found == names, sourceLocation: sourceLocation) }
        // The placeholder is no name.
        #expect(SQLSecretRedactor.removingAccounts(routine: text, driver: driver) == .noneNamed, sourceLocation: sourceLocation)
    }

    private func isUncertain(_ sql: String, _ driver: DriverID, sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(SQLSecretRedactor.removingAccounts(routine: sql, driver: driver) == .uncertain, sourceLocation: sourceLocation)
    }

    private func stays(_ sql: String, _ driver: DriverID, sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(SQLSecretRedactor.removingAccounts(routine: sql, driver: driver) == .noneNamed, sourceLocation: sourceLocation)
    }

    // MARK: Statements

    @Test(arguments: [
        "CREATE PROC p WITH EXECUTE AS ‹'night_batch'› AS SELECT 1",
        "with execute /* who */ as -- him\n ‹N'HARBOR\\night_batch$'› as select 1",
        "EXEC\u{A0}AS LOGIN = ‹'night batch'›; REVERT",
        "EXEC ('SELECT 1') AS USER=‹'night_batch'›",
        "SETUSER ‹'night_batch'›",
        "ALTER AUTHORIZATION ON SCHEMA::sales TO ‹[night_batch]›",
        "EXEC ('CREATE SCHEMA sales AUTHORIZATION ‹night_batch›;')",
        "GRANT SELECT ON dbo.t TO ‹night_batch›, ‹[HARBOR\\day]›, public WITH GRANT OPTION AS ‹boss›",
        "DENY VIEW DEFINITION TO ‹night_batch›",
        "REVOKE GRANT OPTION FOR SELECT ON dbo.t FROM ‹night_batch› CASCADE",
        "GRANT IMPERSONATE ON USER::‹night_batch› TO ‹boss›",
        "CREATE USER ‹night_batch› FOR LOGIN ‹[HARBOR\\night]› WITH DEFAULT_SCHEMA = dbo",
        "ALTER ROLE ‹loaders› ADD MEMBER ‹night_batch›",
        "ALTER USER ‹night_batch› WITH NAME = ‹day_batch›, LOGIN = ‹day›",
        "IF SUSER_SNAME() <> ‹N'HARBOR\\night'› OR IS_MEMBER(‹'loaders'›) = 1 RETURN",
        "IF IS_MEMBER(‹'settlement'›) = 1 AND IS_ROLEMEMBER(‹'members'›, ‹'usage_batch'›) = 1 RETURN",
        "GRANT SELECT ON t TO ‹caller›, ‹self›, ‹owner›",
        "EXEC msdb.dbo.sp_add_job @job_name = N'night', @owner_login_name = ‹N'night_batch'›",
        "EXEC msdb.dbo.sp_add_jobstep @step_name = 'a', @database_user_name=‹'night_batch'›, @retry_attempts = 5",
        "EXEC xp_logininfo ‹'HARBOR\\night'›, 'members'",
        "EXEC master..xp_logininfo @acctname = ‹'HARBOR\\night'›",
        "CREATE CREDENTIAL c WITH IDENTITY = ‹'HARBOR\\night'›, SECRET = 'x'",
        "ALTER DATABASE SCOPED CREDENTIAL c WITH IDENTITY = ‹N'night_batch'›",
        "IF NOT EXISTS (SELECT 1 FROM sys.database_principals WHERE name = ‹N'night_batch'›) RETURN",
        "SELECT 1 FROM [sys].[server_principals] AS p WITH (NOLOCK) WHERE p.type = 'S' AND (p.[name] IN (‹'night'›, ‹N'day'›))",
        "SELECT 1 FROM master..syslogins l WHERE l.loginname LIKE ‹'night%'›",
        "SELECT CASE SYSTEM_USER WHEN ‹'night'› THEN 1 WHEN ‹N'day'› THEN 2 ELSE 3 END",
        "IF ‹'night'› = LOWER(SUSER_SNAME()) RETURN",
        "IF LOGINPROPERTY(‹N'night_batch'›, 'IsLocked') = 1 RETURN",
        "SELECT IIF(‹N'night'› = USER, 1, 0) FROM t WHERE a = 1 AND NOT ‹'day'› = SYSTEM_USER",
    ])
    func anAccountOfSQLServerIsTakenOut(marked: String) { check(marked, .sqlserver) }

    @Test(arguments: [
        "CREATE DEFINER=‹`night_batch`@`%`› PROCEDURE p() SELECT 1",
        "CREATE /*!50017 DEFINER = ‹'night_batch' @ 'db1.example'› */ TRIGGER t BEFORE INSERT ON a FOR EACH ROW SET NEW.b = 1",
        "/*!50017DEFINER=‹night_batch@localhost›*/ TRIGGER t",
        "CREATE DEFINER=‹night_batch@10.0.0.1› FUNCTION f() RETURNS int RETURN 1",
        "SET ROLE ‹'night_batch'@'%'›, ‹`day_batch`›;",
        "SET ROLE ALL EXCEPT ‹night_batch›;",
        "SET DEFAULT ROLE ‹loaders› TO ‹night_batch@localhost›;",
        "GRANT SELECT, INSERT ON shop.* TO ‹night_batch@localhost›, ‹'day'@'%'› WITH GRANT OPTION;",
        "GRANT ‹loaders› TO ‹night_batch›;",
        "REVOKE ALL PRIVILEGES, GRANT OPTION FROM ‹night_batch›;",
        "GRANT PROXY ON ‹boss› TO ‹night_batch›;",
        "RENAME USER ‹a@localhost› TO ‹b@localhost›, ‹c› TO ‹d›;",
        "CREATE USER IF NOT EXISTS ‹'a'@'%'› IDENTIFIED BY 'x' REQUIRE SSL, ‹b›;",
        "BEGIN IF USER() = ‹'night_batch@localhost'› THEN SELECT 1; END IF; END",
        "SET DEFAULT ROLE ‹loaders› FOR ‹night_batch›;",
        "BEGIN KILL USER ‹night_batch›; KILL HARD QUERY USER ‹'day'@'%'›; END",
        "SET @s = 'KILL CONNECTION USER ‹night_batch›;';",
        "SET DEFAULT ROLE NONE FOR ‹night_batch@localhost›;",
        "CREATE ROLE ‹loaders› WITH ADMIN ‹night_batch›;",
        "GRANT SELECT ON t TO ‹night› AS ‹day› WITH ROLE ALL EXCEPT ‹loaders›, ‹boss›;",
        "SHOW GRANTS FOR ‹night_batch@localhost› USING ‹loaders›, ‹boss›;",
        "START REPLICA SQL_THREAD USER = ‹'repl'› PASSWORD = 'x';",
        "CREATE PROCEDURE p() START SLAVE USER=‹'repl'›;",
        "CHANGE REPLICATION SOURCE TO SOURCE_HOST='h', SOURCE_USER=‹'repl'›, PRIVILEGE_CHECKS_USER = ‹'day'@'%'›;",
        "CHANGE MASTER TO MASTER_USER = ‹'repl'›;",
        "CREATE SERVER s FOREIGN DATA WRAPPER mysql OPTIONS (USER ‹'night_batch'›, HOST 'h');",
        "BEGIN IF EXISTS (SELECT 1 FROM mysql.user WHERE user = ‹'night_batch'›) THEN SELECT 1; END IF; END",
        "SELECT 1 FROM information_schema.processlist p WHERE p.`user` <> ‹'night_batch'›;",
        "SELECT 1 FROM information_schema.routines WHERE definer = ‹'night_batch@%'›;",
        "BEGIN IF SUBSTRING_INDEX(CURRENT_USER(), '@', 1) = ‹'night_batch'› THEN SELECT 1; END IF; END",
    ])
    func anAccountOfMySQLIsTakenOut(marked: String) { check(marked, .mysql) }

    @Test(arguments: [
        "ALTER FUNCTION f() OWNER TO ‹night_batch›;",
        "CREATE FUNCTION f() RETURNS int LANGUAGE sql SET role TO ‹'night_batch'›\nAS $$ SELECT 1 $$",
        "CREATE FUNCTION f() RETURNS void LANGUAGE plpgsql AS $x$ BEGIN SET LOCAL ROLE ‹\"night-batch\"›; END $x$",
        "CREATE FUNCTION f() RETURNS void AS 'BEGIN SET ROLE ‹''night_batch''›; END' LANGUAGE plpgsql",
        "SET SESSION AUTHORIZATION ‹night_batch›;",
        "BEGIN IF TG_OP = 'UPDATE' THEN SET role = ‹'night_batch'›; END IF; END",
        "BEGIN PERFORM set_config('role', ‹'night_batch'›, true); END",
        "BEGIN CREATE SCHEMA sales AUTHORIZATION ‹night_batch›; END",
        "BEGIN GRANT SELECT ON ALL TABLES IN SCHEMA s TO GROUP ‹loaders›, ‹night_batch› GRANTED BY ‹boss›; END",
        "BEGIN GRANT ‹loaders›, ‹\"day\"› TO ‹night_batch›; REVOKE ADMIN OPTION FOR ‹loaders› FROM ‹night_batch› CASCADE; END",
        "BEGIN ALTER DEFAULT PRIVILEGES FOR ROLE ‹boss› IN SCHEMA s GRANT SELECT ON TABLES TO ‹night_batch›; END",
        "BEGIN REASSIGN OWNED BY ‹a›, ‹b› TO ‹c›; DROP OWNED BY ‹a›; END",
        "BEGIN CREATE ROLE ‹night_batch› LOGIN IN ROLE ‹loaders›; ALTER ROLE ‹night_batch› RENAME TO ‹day_batch›; END",
        "BEGIN CREATE POLICY p ON t FOR SELECT TO ‹night_batch›, PUBLIC USING (true); COMMENT ON ROLE ‹night_batch› IS 'x'; END",
        "BEGIN IF current_user IN (‹'night_batch'›, ‹'boss'›) OR ‹'day'› = session_user THEN RETURN; END IF; END",
        "BEGIN IF pg_has_role(current_user, ‹'loaders'›, 'MEMBER') THEN RETURN; END IF; END",
        "BEGIN IF pg_has_role(‹'settlement'›, 'USAGE, SET') THEN RETURN; END IF; END",
        "ALTER TABLE t OWNER TO ‹owner›;",
        "ALTER TABLE ALL IN TABLESPACE fast OWNED BY ‹night_batch›, ‹\"day\"› SET TABLESPACE slow;",
        "SELECT has_table_privilege(‹'night_batch'›, 't', 'SELECT'), pg_catalog.has_column_privilege(‹'day'›::name, 't', 'a', 'SELECT');",
        "BEGIN IF current_setting('role') = ‹'night'› OR ‹'day'› = current_setting('session_authorization', true) THEN RETURN; END IF; END",
        "DROP GROUP ‹loaders›;",
        "SELECT ‹'night_batch'›::regrole;",
        "SELECT ‹'night_batch'›::pg_catalog.regrole;",
        "SELECT CAST(‹'night_batch'› AS regrole);",
        "SELECT regrole ‹'night_batch'›;",
        "BEGIN IF to_regrole(‹'night_batch'›) IS NULL THEN RETURN; END IF; END",
        "BEGIN IF NOT EXISTS (SELECT 1 FROM pg_roles r WHERE r.rolname = ‹'night_batch'›) THEN RETURN; END IF; END",
        "SELECT 1 FROM pg_stat_activity WHERE usename IN (‹'night'›, ‹'day'›::name);",
        "SELECT 1 FROM pg_class WHERE pg_catalog.pg_get_userbyid(relowner) = ‹'night_batch'›;",
        "BEGIN IF current_user IS DISTINCT FROM ‹'night'› OR current_user !~* ‹'^day'› OR session_user::text ~ ‹'^boss'› THEN RETURN; END IF; END",
        "SELECT CASE current_user WHEN ‹'night'› THEN CASE a WHEN 'x' THEN 1 END WHEN ‹'day'› THEN 2 END;",
        "BEGIN IF ‹'night'› = lower(current_user) OR (upper((current_user)::text)) = ‹'DAY'› THEN RETURN; END IF; END",
        "CREATE USER MAPPING FOR ‹boss› SERVER s OPTIONS (user ‹'night_batch'›, password 'x');",
    ])
    func anAccountOfPostgreSQLIsTakenOut(marked: String) { check(marked, .postgres) }

    // MARK: Statements in quotes

    @Test(arguments: [
        ("BEGIN EXECUTE 'SET ROLE ‹night_batch›;'; END", .postgres),
        ("BEGIN EXECUTE 'ALTER TABLE ' || quote_ident(t) || ' OWNER TO ‹night_batch›;'; END", .postgres),
        ("BEGIN EXECUTE $q$GRANT SELECT ON t TO ‹night_batch›;$q$; END", .postgres),
        ("EXEC sp_executesql N'EXECUTE AS USER = ‹''night_batch''›; SELECT 1'", .sqlserver),
        ("SET @s = 'EXECUTE ' + 'AS USER = ‹''night_batch''›;'", .sqlserver),
        ("SET @s = CONCAT('GRANT SELECT ON ', t, ' TO ‹night_batch›;');", .mysql),
        // A piece whose beginning is not known ends with the `;`.
        ("BEGIN q := q || '; SET ROLE ‹night_batch›; '; END", .postgres),
        // A further piece is joined.
        ("BEGIN EXECUTE 'CREATE ROLE ‹night_batch› ' || options; END", .postgres),
        ("SET @s = 'GRANT SELECT ON dbo.t TO ‹night_batch› ' + @more", .sqlserver),
        // A quoted name goes on with more than a bare one can.
        ("EXEC('SELECT 1 WHERE SUSER_SNAME() = ‹''night_batch''› OR 1 = 0')", .sqlserver),
        ("BEGIN EXECUTE 'SELECT 1 WHERE ‹''night''› = current_user LIMIT 1'; END", .postgres),
        ("BEGIN EXECUTE 'SELECT 1 FROM pg_roles WHERE rolname = ‹''night''›::name ORDER BY 1'; END", .postgres),
        // What stands behind the name is a word of the statement.
        ("BEGIN EXECUTE 'CREATE ROLE ‹night_batch› NOSUPERUSER NOCREATEDB'; END", .postgres),
        ("BEGIN EXECUTE 'CREATE ROLE ‹night_batch› NOREPLICATION'; END", .postgres),
        ("BEGIN EXECUTE 'ALTER ROLE ‹night_batch› RESET ALL'; END", .postgres),
        ("EXEC('ALTER LOGIN ‹night_batch› DISABLE')", .sqlserver),
        ("EXEC('GRANT SELECT ON t TO ‹night_batch› PRINT 1')", .sqlserver),
        // Or it begins the next statement.
        ("EXEC('CREATE USER ‹night_batch› TRUNCATE TABLE dbo.log')", .sqlserver),
        ("EXEC('GRANT SELECT ON dbo.t TO ‹night_batch› WAITFOR DELAY ''00:00:01''')", .sqlserver),
        ("EXEC('DROP LOGIN ‹night_batch› RAISERROR(''done'', 0, 1) WHILE 1 = 1 BREAK')", .sqlserver),
        ("EXEC('CREATE PROC p AS ALTER ROLE ‹loaders› ADD MEMBER ‹night_batch› DBCC CHECKDB')", .sqlserver),
        ("SET @s = 'CREATE DEFINER=‹night_batch@localhost› SQL SECURITY INVOKER VIEW v AS SELECT 1';", .mysql),
        ("SET @s = 'REVOKE ‹loaders› FROM ‹night_batch› IGNORE UNKNOWN USER';", .mysql),
        ("SET @s = 'ALTER USER ‹night_batch› DISCARD OLD PASSWORD';", .mysql),
        ("SET @s = 'ALTER USER ‹night_batch› 2 FACTOR UNREGISTER';", .mysql),
        ("SET @s = 'SHOW GRANTS FOR ‹night_batch›;';", .mysql),
        ("SET @s = 'START REPLICA USER = ‹\"repl\"›;';", .mysql),
        // The name goes on in the next text.
        ("BEGIN EXECUTE 'SET ROLE ‹night' || '_batch›;'; END", .postgres),
    ] as [(String, DriverID)])
    func anAccountInAStatementInQuotesIsTakenOut(marked: String, driver: DriverID) { check(marked, driver) }

    // MARK: What is none

    @Test(arguments: [
        ("CREATE PROCEDURE p WITH EXECUTE AS CALLER AS EXECUTE AS_OF 'x'", .sqlserver),
        ("CREATE PROCEDURE p WITH EXECUTE AS OWNER AS UPDATE users SET role = 'clerk'", .sqlserver),
        ("CREATE PROCEDURE p() SQL SECURITY DEFINER UPDATE users SET role = 'clerk'", .mysql),
        ("CREATE DEFINER=CURRENT_USER() PROCEDURE p() BEGIN SET ROLE NONE; SET role := 'clerk'; END", .mysql),
        ("CREATE PROCEDURE p(p_who text) SELECT 1 FROM r WHERE definer = p_who", .mysql),
        ("UPDATE users SET role = 'clerk' WHERE id = 1; RESET ROLE; SET ROLE NONE", .postgres),
        ("BEGIN INSERT INTO u VALUES (1) ON CONFLICT DO UPDATE SET role = 'clerk'; ALTER TABLE u DROP role; END", .postgres),
        ("BEGIN SET search_path TO 'shop'; PERFORM set_config('app.tenant', p, true); END", .postgres),
        ("SELECT has_table_privilege('t', 'SELECT'), has_column_privilege('t', 'a', 'SELECT')", .postgres),
        ("SELECT has_table_privilege('public', 't', 'SELECT'), app.has_table_privilege('x', 't', 'SELECT')", .postgres),
        ("SELECT current_setting('role') = 'none', current_setting('app.role') = 'x'", .postgres),
        ("KILL 17; SELECT user 'x' FROM t", .mysql),
        ("BEGIN ALTER SEQUENCE s OWNED BY \"t\".id; ALTER SEQUENCE s OWNED BY t.id; ALTER TABLE t OWNER TO CURRENT_USER; END", .postgres),
        ("UPDATE t SET note = 'EXECUTE AS ''x'''", .sqlite),
        // A piece whose beginning is not known, without such words.
        ("SET @s = @s + ' SELECT l.id FROM login l WHERE l.name = ''x'''", .sqlserver),
        ("SET @s = @s + ' AND name = ''x'' ORDER BY login'", .sqlserver),
        ("BEGIN q := q || ' DO UPDATE SET role = ''clerk'''; q := a || ' to ' || b; END", .postgres),
        ("SET @role = CONCAT(@role, ' WITH ADMIN OPTION');", .mysql),
        // The words are no reserved ones, so they can name a table or a column.
        ("SELECT l.id FROM login l WHERE l.id = 1", .sqlserver),
        ("SELECT id FROM login ORDER BY id", .sqlserver),
        ("ALTER TABLE t ADD member int", .sqlserver),
        ("SELECT 1 FROM t WHERE user_name = 'alice' AND original_login <> 'x'", .sqlserver),
        ("UPDATE t SET user_name = 'a' + @x", .sqlserver),
        ("SELECT 1 FROM t WHERE t.[user] = 'alice' OR name = 'x' OR \"who\" = 'user'", .sqlserver),
        ("SELECT 1 FROM sys.database_principals p JOIN t ON t.id = p.principal_id WHERE name = 'x'", .sqlserver),
        ("SELECT 1 FROM t WHERE name = 'x' AND id IN (SELECT principal_id FROM sys.database_principals)", .sqlserver),
        ("IF dbo.is_member('x') = 1 RETURN", .sqlserver),
        // The text is the name of a column, and `name` is given a value.
        ("SELECT 'Login' = SUSER_SNAME(), N'Db' = DB_NAME(), 'User' /* now */ = USER FROM t -- the login", .sqlserver),
        ("SELECT DISTINCT TOP (5) PERCENT 'Login' = SUSER_SNAME() FROM t", .sqlserver),
        ("SELECT TOP 5 WITH TIES 'Login' = SYSTEM_USER FROM t ORDER BY a", .sqlserver),
        ("CREATE PROC p AS SELECT @n = 1 FROM sys.server_principals WHERE type = 'S' UPDATE t SET a = 1, name = 'x'", .sqlserver),
        ("CREATE PROC p AS CREATE USER [public] SELECT l.id FROM login l", .sqlserver),
        ("CREATE PROC p AS EXEC q SET @owner_login_name = 'x'", .sqlserver),
        ("DECLARE @owner_login_name sysname; SET @owner_login_name = 'x'", .sqlserver),
        ("CREATE CREDENTIAL c WITH IDENTITY = 'Managed Identity'", .sqlserver),
        ("CREATE DATABASE SCOPED CREDENTIAL c WITH IDENTITY = 'HTTPEndpointHeaders', SECRET = '{}'", .sqlserver),
        ("CREATE TABLE t (id int IDENTITY(1, 1), user_name int)", .sqlserver),
        ("SELECT user 'x' FROM t WHERE user = 'alice'", .mysql),
        ("SELECT 1 FROM t WHERE definer = 'x' OR current_role = 'x'", .mysql),
        ("SELECT 1 FROM t WHERE new.user = 'alice' OR rolname = 'x'", .postgres),
        ("SELECT 1 FROM t WHERE system_user = 'x'", .postgres),
        // The result of the function is no account.
        ("SELECT region_of(current_user) = 'EU', coalesce(current_user, 'x')", .postgres),
        ("SELECT 1 WHERE current_user IN (SELECT a FROM t WHERE b = 'x')", .postgres),
    ] as [(String, DriverID)])
    func whatNamesNoAccountStays(sql: String, driver: DriverID) { stays(sql, driver) }

    /// A search for the words would change these.
    @Test(arguments: [
        ("BEGIN -- SET ROLE night_batch\n /* tell the owner to wait */ RETURN; END", .postgres),
        ("BEGIN RAISE NOTICE 'Please tell the owner to wait'; RAISE NOTICE 'Set role for all users'; END", .postgres),
        ("SELECT 'We execute as user = x', 'Authorization failed' -- EXECUTE AS USER = 'x'", .sqlserver),
        ("SELECT 'DEFINER is a word' # DEFINER=`a`@`b`\n", .mysql),
        ("INSERT INTO log VALUES ('create user')", .mysql),
        ("INSERT INTO log VALUES ('Create user accounts failed')", .mysql),
    ] as [(String, DriverID)])
    func aCommentAndASentenceStay(sql: String, driver: DriverID) { stays(sql, driver) }

    // MARK: What is not certain

    @Test(arguments: [
        ("SET @s = 'EXECUTE AS USER = ' + @who + ';'", .sqlserver),
        ("SET @s = 'EXECUTE AS USER = ''' + @who + ''''", .sqlserver),
        ("EXECUTE AS USER = @who", .sqlserver),
        ("EXECUTE AS USER = 'night_batch", .sqlserver),
        ("EXEC sp_setapprole 'night_batch', 'x'", .sqlserver),
        ("EXEC sp_add_job @job_name = 'a', @owner_login_name = @who", .sqlserver),
        ("SELECT 1 WHERE 'night' + '_batch' = SUSER_SNAME()", .sqlserver),
        ("SET @s = @s + ' ''night'' = SUSER_SNAME()'", .sqlserver),
        ("SET @s = CONCAT('SET ROLE ', who);", .mysql),
        // The text ends somewhere else by NO_BACKSLASH_ESCAPES.
        ("SET @s = 'CREATE DEFINER=\\'night_batch\\'@\\'%\\' VIEW'", .mysql),
        ("BEGIN EXECUTE 'SET ROLE ' || quote_ident(who); END", .postgres),
        ("BEGIN EXECUTE 'SET ROLE night_' || part; END", .postgres),
        ("BEGIN EXECUTE format('SET ROLE %I', who); END", .postgres),
        ("BEGIN s := 'SET ROLE '; EXECUTE s || who; END", .postgres),
        ("BEGIN SET role TO E'night\\x5fbatch'; END", .postgres),
        ("BEGIN SET ROLE U&\"night_batch\"; END", .postgres),
        ("BEGIN PERFORM set_config('role', who, true); END", .postgres),
        ("BEGIN PERFORM set_config(name, 'night_batch', true); END", .postgres),
        ("CREATE FUNCTION f() RETURNS void LANGUAGE plpython3u AS $$ plpy.execute(\"SET ROLE night_batch\") $$", .postgres),
        // A word that is not known stands behind the name.
        ("BEGIN EXECUTE 'CREATE ROLE night_batch UNENCRYPTED PASSWORD ''x'''; END", .postgres),
        ("EXEC('GRANT SELECT ON t TO night_batch SEND ON CONVERSATION @h')", .sqlserver),
        // How the statement begins is only known when it runs, and the same
        // words name a table or a column in another one.
        ("SET @s = @cols + N' FROM login l WHERE l.id = @id'", .sqlserver),
        ("SET @s += N' FOR LOGIN night_batch'", .sqlserver),
        ("SET @s = @s + N' ADD MEMBER night_batch'", .sqlserver),
        ("SET @s = @s + N' DROP MEMBER ' + @who", .sqlserver),
        ("SET @s = @s + ' WITH LOGIN = night_batch'", .sqlserver),
        ("SET @s = 'GRANT SELECT ON t'; SET @s = @s + ' TO night_batch'", .sqlserver),
        ("SET @credential = @credential + ' WITH IDENTITY = ''night_batch'''", .sqlserver),
        ("SET @s = @s + ', @owner_login_name = ''night_batch'''", .sqlserver),
        ("BEGIN q := q || ' SET role = ''clerk'' WHERE id = 1'; END", .postgres),
        ("BEGIN q := q || ' DROP ROLE night_batch'; END", .postgres),
        ("BEGIN q := q || ', revoke FROM orders'; END", .postgres),
        ("BEGIN q := q || ' IN ROLE loaders'; END", .postgres),
        ("SET @s = CONCAT(@s, ' WHERE definer = ''night_batch''');", .mysql),
        ("SET @s = CONCAT(@s, ' SOURCE_USER = ''repl''');", .mysql),
        ("BEGIN q := q || ' OWNER TO night_batch'; END", .postgres),
        ("BEGIN q := q || ' OWNER TO night_batch;'; END", .postgres),
        ("BEGIN q := q || ' CREATE ROLE night_batch LOGIN'; END", .postgres),
        ("BEGIN q := q || ' SET LOCAL role = night_batch;'; END", .postgres),
        ("BEGIN EXECUTE q || ' TO ' || a || ', night_batch'; END", .postgres),
        ("BEGIN q := q || ' SERVER s OPTIONS (HOST ''h'', USER ''night_batch'')'; END", .postgres),
        ("SET @s = CONCAT(@s, ' OPTIONS (USER ''night_batch'')');", .mysql),
        ("SET @s += ' ALTER AUTHORIZATION ON t TO night_batch;'", .sqlserver),
        ("SET @s = @s + ' ALTER ROLE loaders ADD MEMBER night_batch;'", .sqlserver),
        // The end of a GRANT, with the object and without it.
        ("SET @s = N'GRANT ' + @right; SET @s = @s + N' ON dbo.t TO night_batch'", .sqlserver),
        ("BEGIN EXECUTE q || ' ON ' || quote_ident(t) || ' TO night_batch'; END", .postgres),
        ("SET @s = CONCAT(@s, ' ON shop.* TO night_batch@localhost'); PREPARE q FROM @s; EXECUTE q;", .mysql),
    ] as [(String, DriverID)])
    func whatIsNotCertainIsSaid(sql: String, driver: DriverID) { isUncertain(sql, driver) }

    /// Nothing behind the name tells a statement from a sentence.
    @Test(arguments: [
        ("EXEC('CREATE USER night_batch')", .sqlserver), ("EXEC dbo.note 'Create user failed'", .sqlserver),
        ("EXEC('EXECUTE AS USER = ''night_batch''')", .sqlserver), ("BEGIN EXECUTE 'SET ROLE night_batch'; END", .postgres),
        ("BEGIN EXECUTE $q$GRANT SELECT ON t TO night_batch$q$; END", .postgres), ("SET @s = 'SHOW GRANTS FOR night_batch';", .mysql),
        // Written like a sentence, whatever stands behind it.
        ("BEGIN PERFORM note('Grant access to users, then try again'); END", .postgres),
    ] as [(String, DriverID)])
    func aTextThatEndsWithTheNameIsNotCertain(sql: String, driver: DriverID) { isUncertain(sql, driver) }

    /// It is shown and never runs, whatever its words are.
    @Test(arguments: [
        ("PRINT 'create user failed ' + ERROR_MESSAGE()", .sqlserver), ("PRINT 'CREATE LOGIN FAILED FOR ' + @name", .sqlserver),
        ("PRINT (N'CREATE USER night_batch;')", .sqlserver), ("RAISERROR('Create user failed', 16, 1)", .sqlserver),
        ("RAISERROR (N'DROP LOGIN night_batch;', 16, 1)", .sqlserver), ("BEGIN RAISE NOTICE 'create role failed for %', n; END", .postgres),
        ("BEGIN RAISE NOTICE 'create user failed, see log'; END", .postgres), ("BEGIN RAISE 'create user failed; see log'; END", .postgres),
        ("BEGIN RAISE EXCEPTION 'Grant access to users, then try again'; END", .postgres),
        ("BEGIN SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'create user failed; see log'; END", .mysql),
    ] as [(String, DriverID)])
    func aMessageIsNoStatement(sql: String, driver: DriverID) { stays(sql, driver) }

    /// The statement behind it is read, and no word of the message is a name.
    @Test func whatStandsBehindAMessageIsRead() {
        check("PRINT 'create user failed ' + @x EXEC('CREATE USER ‹night_batch›;') -- failed for ‹night_batch›", .sqlserver, names: ["night_batch"])
    }

    /// None of them manages accounts, so an answer that is not certain would say
    /// nothing.
    @Test(arguments: [
        "CREATE FUNCTION f(n text) RETURNS int LANGUAGE plpgsql AS $$ BEGIN INSERT INTO users (name, role) VALUES (n, 'member'); RETURN 1; END $$",
        "BEGIN q := 'SELECT id FROM users WHERE true'; IF u > 0 THEN q := q || ' AND user_id = ' || u; END IF; RETURN QUERY EXECUTE q; END",
        "BEGIN RAISE NOTICE 'Moved % to %', a, b; PERFORM pg_notify('owner', a || ' to ' || b || ' rows'); END",
        "BEGIN EXECUTE format('ALTER TABLE %I.%I RENAME TO %I', s, t, t || '_old'); END",
        "BEGIN q := q || ' RENAME TO orders_old'; EXECUTE q; END",
        "BEGIN UPDATE users SET role = 'admin', last_login = now() WHERE id = p_id; END",
        "BEGIN EXECUTE 'UPDATE ' || quote_ident(t) || ' SET role = ''clerk'' WHERE id = $1' USING p; END",
        "BEGIN IF NOT FOUND THEN RAISE EXCEPTION 'User % has no role', u USING HINT = 'Ask the owner of the group'; END IF; END",
        "BEGIN INSERT INTO audit (who, what) VALUES (current_user, 'delete'); RETURN OLD; END",
        "BEGIN PERFORM set_config('search_path', 'app, pg_temp', true); EXECUTE 'CREATE INDEX ON ' || t || ' (owner)'; END",
        "BEGIN q := q || ' WHERE user_name = ' || quote_literal(n) || ' ORDER BY user_name'; END",
        "BEGIN RAISE NOTICE '%', who || ' may grant rights to others'; RAISE EXCEPTION 'Create user % failed', who; END",
    ])
    func anOrdinaryRoutineOfPostgreSQLIsCertain(sql: String) { stays(sql, .postgres) }

    @Test(arguments: [
        "CREATE PROC p @name nvarchar(50) AS BEGIN INSERT INTO dbo.users (name, role) VALUES (@name, N'member') END",
        "CREATE PROC p AS SET @s = @s + N' AND user_name = @name'; EXEC sp_executesql @s, N'@name sysname', @name = @name",
        "CREATE PROC p AS PRINT @app + ': no access for login ' + @login",
        "CREATE PROC p AS RAISERROR('User %s has no role in this group', 16, 1, @who)",
        "CREATE PROC p AS PRINT @user + ' to ' + @owner; PRINT @user + ' to ''' + @owner + ''''",
        "CREATE PROC p AS EXEC('ALTER TABLE dbo.t ADD member int'); UPDATE t SET role = 'clerk'",
        "CREATE TRIGGER t ON dbo.users AFTER UPDATE AS INSERT INTO dbo.audit SELECT id, SUSER_SNAME(), 'update' FROM inserted",
        "CREATE PROC p AS BEGIN TRY EXEC dbo.load_users END TRY BEGIN CATCH PRINT 'Login failed: ' + ERROR_MESSAGE() END CATCH",
        "CREATE PROC p AS SELECT @list = STRING_AGG(name, ',') FROM dbo.groups WHERE owner = 'x'",
        "CREATE PROC p AS SET @s = 'UPDATE ' + @t + ' SET name = ''x'', login = ''y'' WHERE id = ' + @id; EXEC(@s)",
        "CREATE PROC p AS SET @s = @s + N' ORDER BY ' + @column + N' OFFSET 10 ROWS'; EXEC(@s)",
        "CREATE PROC p AS PRINT 'Create user ' + @name + ' failed'",
    ])
    func anOrdinaryRoutineOfSQLServerIsCertain(sql: String) { stays(sql, .sqlserver) }

    @Test(arguments: [
        "CREATE PROCEDURE p() BEGIN SET @s = CONCAT(@s, ' AND user = ?'); PREPARE q FROM @s; EXECUTE q USING @u; END",
        "BEGIN SET @s = CONCAT(@s, ' AND user = ''alice'''); END",
        "BEGIN SET @s = CONCAT(@s, ' AND u.user = ''', v, ''''); END",
        "BEGIN SELECT CONCAT(v_user, ' with role ', v_role); END",
        "BEGIN INSERT INTO log (user, role) VALUES (USER(), 'member'); END",
        "BEGIN UPDATE users SET user = 'x', role = 'y' WHERE id = 1; END",
        "BEGIN SELECT 1 FROM t WHERE user = 'alice' AND role = 'owner'; END",
        "BEGIN SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'The user has no role in this group'; END",
        "CREATE PROCEDURE p(p_owner int) BEGIN START TRANSACTION; UPDATE t SET owner = p_owner; COMMIT; END",
        "CREATE PROCEDURE p(p_user int) BEGIN SET @s = CONCAT('ALTER TABLE ', t, ' RENAME TO ', t, '_old'); END",
        "CREATE PROCEDURE p(p_user int) BEGIN SET v = CONCAT(a, ' to ', b); END",
        "BEGIN WITH role AS (SELECT 1 AS id) SELECT id FROM role; END",
    ])
    func anOrdinaryRoutineOfMySQLIsCertain(sql: String) { stays(sql, .mysql) }

    // MARK: Where a name stands once more

    /// Nothing runs in a comment.
    @Test(arguments: [
        ("EXECUTE AS LOGIN = ‹'CORP\\jane'› /* ‹Jane› wrote it, not janet or mary_jane. ‹CORP\\Jane› knows. */ SELECT 1", .sqlserver),
        ("-- made for ‹night_batch›\nCREATE PROC p WITH EXECUTE AS ‹'night_batch'› AS PRINT 'x'", .sqlserver),
        ("CREATE FUNCTION f() RETURNS int LANGUAGE sql SET role TO ‹'night_batch'›\nAS $$ SELECT 1 -- ‹night_batch›\n$$", .postgres),
        ("CREATE DEFINER=‹`night_batch`@`%`› PROCEDURE p() SELECT 1 # ‹Night_Batch›\n", .mysql),
        ("BEGIN SET ROLE ‹nächte›; END -- ‹nächte›, übernächte, nächtebuch", .postgres),
        ("BEGIN SET ROLE ‹day›; END -- by ‹day›", .postgres),
        ("CREATE FUNCTION f() RETURNS void LANGUAGE plpython3u SET role TO ‹'night_batch'› AS $$ print('done') $$", .postgres),
    ] as [(String, DriverID)])
    func aNameThatWasFoundIsTakenOutOfComments(marked: String, driver: DriverID) { check(marked, driver) }

    /// The word is the name of something else in code. In a comment it stays only
    /// when every server has the name, or when the comment is a hint.
    @Test(arguments: [
        (
            """
            BEGIN GRANT SELECT ON orders TO ‹app›, ‹orders›; -- for ‹orders› and ‹app›
            UPDATE orders SET app = 'app' WHERE kind = 'orders' AND "app" = 'the orders'; END
            """, .postgres
        ),
        ("SET ROLE ‹root›; SELECT 1 -- the root of the tree\n", .mysql),
        ("EXECUTE AS USER = ‹'dbo'›; SELECT 1 FROM dbo.t -- dbo.t", .sqlserver),
        ("EXECUTE AS USER = ‹'sales'›; SELECT \"sales\", 'sales' FROM sales.t", .sqlserver),
        ("GRANT SELECT ON t TO ‹a›; -- a table", .postgres),
        ("GRANT SELECT ON t TO ‹orders›; SELECT /*+ BKA(orders) */ id FROM orders /* for ‹orders› */", .mysql),
    ] as [(String, DriverID)])
    func aWordWithAnotherMeaningStays(marked: String, driver: DriverID) { check(marked, driver) }

    /// A schema is often named like its role, and a state like a group of people.
    @Test(arguments: [
        (
            """
            CREATE FUNCTION public.share(s text) RETURNS void LANGUAGE plpgsql SECURITY DEFINER
            SET search_path TO 'app', 'pg_temp' AS $$
            BEGIN EXECUTE 'GRANT USAGE ON SCHEMA ' || quote_ident(s) || ' TO ‹app›;'; END $$
            """, .postgres
        ),
        ("BEGIN SET ROLE ‹app›; PERFORM set_config('search_path', 'app, pg_temp', true), current_setting('app.tenant'); END", .postgres),
        ("BEGIN SET ROLE ‹app›; PERFORM 1 FROM t WHERE table_schema = 'app' AND note = 'for app'; s := format('%I.%I', ' app ', t); END", .postgres),
        ("BEGIN SET ROLE ‹clerk›; PERFORM 1 FROM t WHERE a = ANY ('{clerk,manager}') OR a LIKE 'clerk%' OR a = 'clerk-7'; END", .postgres),
        ("BEGIN SET ROLE ‹clerk›; EXECUTE 'UPDATE t SET status = ''clerk'''; EXECUTE 'SELECT 1 FROM clerk -- clerk'; END", .postgres),
        ("BEGIN SET ROLE ‹night_batch›; RAISE NOTICE 'run by night_batch'; RAISE NOTICE 'Grant night_batch more rights'; END", .postgres),
        ("BEGIN SET ROLE ‹day›; x := date_trunc('day', now()) - interval '1 day'; END", .postgres),
        ("EXECUTE AS USER = ‹'clerk'›; UPDATE t SET status = N'clerk' FROM STRING_SPLIT('clerk,manager', ',') -- a ‹clerk›", .sqlserver),
        ("EXECUTE AS LOGIN = ‹'CORP\\jane'›; RAISERROR('jane must look, CORP\\Jane.', 16, 1)", .sqlserver),
        ("SET ROLE ‹clerk›; SET @s = CONCAT('clerk', ' and clerk'); SELECT 'it is clerk@localhost';", .mysql),
    ] as [(String, DriverID)])
    func anotherTextStaysWhateverItHolds(marked: String, driver: DriverID) { check(marked, driver) }

    /// Nothing tells whether it is code there.
    @Test func aNameInAnotherLanguageIsNotCertain() {
        let sql = "CREATE FUNCTION f() RETURNS void LANGUAGE plpython3u SET role TO 'night_batch' AS $$ print('night_batch') $$"
        #expect(SQLSecretRedactor.removingAccounts(routine: sql, driver: .postgres) == .uncertain)
    }

    /// The text of a procedure without a `;` is one statement.
    @Test(arguments: [
        ("GRANT SELECT ON a TO b%\n", .sqlserver), ("EXECUTE AS USER = 'b%' PRINT 'for b%' -- b%\n", .sqlserver),
        ("DENY SELECT ON [a] TO [b%] IF IS_MEMBER('c%') = 1 PRINT 'b%'\n", .sqlserver),
        ("GRANT SELECT ON a TO `b%`; SELECT CONCAT('for b%', USER()) -- b%\n", .mysql),
        ("SET ROLE b% ", .postgres), ("SELECT 1 WHERE lower(current_user) = 'b%' OR (a) = 'for b%' ", .postgres),
    ] as [(String, DriverID)])
    func manyAccountsAreReadInLinearTime(piece: String, driver: DriverID) {
        SQLSecretRedactorTests().expectLinearTime(
            { count in (0..<count).map { piece.replacingOccurrences(of: "%", with: "\($0)") }.joined() },
            redact: { Self.withoutAccounts($0, driver) }
        )
    }

    /// Each of the calls stands in the one before it, and none closes. The last
    /// is one name with a dot behind each part.
    @Test(arguments: ["USER(", "IS_MEMBER(", "'a' + (", "name."])
    func nestedCallsAreReadInLinearTime(piece: String) {
        SQLSecretRedactorTests().expectLinearTime(
            { count in "EXECUTE AS USER = 'night' SELECT " + String(repeating: piece, count: count) }, redact: { Self.withoutAccounts($0) }
        )
    }

    @Test func aLongListOfAccountsIsReadInLinearTime() {
        SQLSecretRedactorTests().expectLinearTime(
            { count in "GRANT SELECT ON a TO " + (0..<count).map { "b\($0)" }.joined(separator: ", ") }, redact: { Self.withoutAccounts($0) }
        )
    }

    /// Each word of the comment can begin a name.
    @Test func aLongCommentIsReadInLinearTime() {
        SQLSecretRedactorTests().expectLinearTime(
            { count in "EXECUTE AS USER = 'night' /* " + String(repeating: "nights night-shift night ", count: count) + "*/" },
            redact: { Self.withoutAccounts($0) }
        )
    }

    private static func withoutAccounts(_ sql: String, _ driver: DriverID = .sqlserver) -> String {
        guard case .removed(let text, _) = SQLSecretRedactor.removingAccounts(routine: sql, driver: driver) else {
            Issue.record("nothing was taken out")
            return sql
        }
        return text
    }

    // MARK: The names

    @Test func theNamesAreGivenOnceWithoutQuotesAndHost() {
        check("CREATE DEFINER=‹`night``batch`@`%`› PROCEDURE p() BEGIN SET ROLE ‹boss›; SET ROLE ‹'boss'›; END", .mysql, names: ["night`batch", "boss"])
        check("EXECUTE AS LOGIN = ‹N'HARBOR\\night'›; SELECT 1 -- for ‹HARBOR\\night›", .sqlserver, names: ["HARBOR\\night"])
    }

    /// A quote that is escaped in one text says nothing about the others.
    @Test func anEscapedQuoteElsewhereIsNoDoubt() {
        check("CREATE DEFINER=‹`a`@`b`› PROCEDURE p() SELECT 'it\\'s'", .mysql, names: ["a"])
    }
}
