import BerryDriverKit
import Testing

@testable import BerryCore

@Suite("Statements that a routine builds while it runs")
struct RunTimeStatementTests {
    private static let forms: [(DriverID, [String])] = [
        (.postgres, [
            "EXECUTE q;", "EXECUTE 'VACUUM';", "EXECUTE (q);", "RETURN QUERY EXECUTE q USING p_id;", "FOR r IN EXECUTE q LOOP NULL; END LOOP;",
            "OPEN c FOR EXECUTE q;", "EXECUTE format('%s', q) INTO n;", "PERFORM query_to_xml(q, true, true, '');",
            "x := pg_catalog.query_to_xml(q, true, true, '');", "PERFORM dblink_exec(q);", "SELECT * FROM dblink(q) AS t(id int);",
            "SELECT * FROM crosstab(q) AS t(id int);", "PERFORM run_command_on_workers(q);", "PERFORM pg_background_launch(q);",
            "PERFORM table_to_xml(q, true, true, '');",
        ]),
        (.mysql, ["PREPARE s FROM @q;", "PREPARE s FROM 'x';", "EXECUTE s;", "EXECUTE IMMEDIATE q;", "CALL sys.execute_prepared_stmt(@q);"]),
        (.sqlserver, [
            "EXEC (@q)", "EXEC(@q)", "EXECUTE (@q) AT srv",
            "EXEC sp_send_dbmail @query = @q", "EXEC msdb.dbo.sp_add_jobstep @command = @q", "EXEC xp_cmdshell @q",
            "EXEC master..xp_cmdshell @q", "EXEC sp_execute_remote N'a', @q", "EXEC @q", "EXEC @status = @q", "EXEC sp_executesql @q", "EXEC sys.sp_executesql @q",
            "EXEC [sp_executesql] @q", "EXEC master..sp_executesql @q", "EXEC sp_MSforeachtable @q", "SELECT * FROM OPENQUERY(srv, 'x')",
            "SELECT * FROM OPENROWSET('x', 'y', 'z')", "DELETE OPENQUERY(srv, 'x')", "INSERT INTO OPENQUERY(srv, 'x') VALUES (1)",
        ]),
    ]

    @Test func everyFormOfRunTimeSQLIsFound() {
        for (driver, statements) in Self.forms {
            let routine = ScannedRoutine(driver)
            for statement in statements {
                let spaced = statement.replacing(" ", with: " /* it's */\n")
                for text in [statement, statement.uppercased(), statement.lowercased(), spaced] {
                    #expect(routine.scan(routine.statement(text)).gaps == [.runTimeStatement], "\(driver): \(text)")
                }
            }
        }
    }

    private func gaps(_ driver: DriverID, _ body: String) -> [RoutineGap] {
        let routine = ScannedRoutine(driver)
        return routine.scan(routine.statement(body)).gaps
    }

    @Test func theFunctionOfATriggerIsNoRunTimeSQL() {
        var routine = ScannedRoutine(.postgres, kind: .trigger)
        routine.routines = [RoutineID(kind: .function, name: "note_change()", database: "app")]
        for word in ["FUNCTION", "PROCEDURE"] {
            let found = routine.scan("""
            CREATE TRIGGER p BEFORE UPDATE OF n ON public.items FOR EACH ROW
            WHEN (old.* IS DISTINCT FROM new.*) EXECUTE \(word) app.note_change('orders')
            """)
            #expect(routine.described(found) == ["calls note_change()"])
            #expect(found.isReadInFull)
        }
    }

    @Test func aGrantOfExecuteIsNoRunTimeSQL() {
        #expect(gaps(.postgres, "GRANT EXECUTE ON FUNCTION total_of(integer) TO clerk; REVOKE EXECUTE ON PROCEDURE p FROM clerk;").isEmpty)
        #expect(gaps(.mysql, "GRANT SELECT, EXECUTE ON shop.* TO clerk;").isEmpty)
        #expect(gaps(.sqlserver, "GRANT EXECUTE ON dbo.p TO clerk DENY EXEC ON dbo.p TO guest").isEmpty)
    }

    @Test func aPlainCallIsNoRunTimeSQL() {
        for call in ["EXEC dbo.x", "EXECUTE dbo.x @id = 1", "EXEC @status = dbo.x 'y'", "EXEC [dbo].[x]"] {
            #expect(gaps(.sqlserver, call).isEmpty, "\(call)")
        }
        #expect(gaps(.mysql, "CALL x('y');").isEmpty)
        #expect(gaps(.postgres, "CALL x('y'); PERFORM x.execute;").isEmpty)
    }

    @Test func executeAsOwnerIsNoRunTimeSQL() {
        let routine = ScannedRoutine(.sqlserver)
        let found = routine.scan("CREATE PROCEDURE dbo.p WITH EXECUTE AS OWNER AS EXECUTE AS CALLER; DELETE orders; REVERT")
        #expect(routine.described(found) == ["writes orders"])
        #expect(found.isReadInFull)
    }

    /// What is added to it can still follow, so the gap stays.
    @Test func aTextThatStandsThereAsAWholeIsRead() {
        let forms: [(DriverID, String)] = [
            (.postgres, "EXECUTE 'DELETE FROM orders';"), (.postgres, "EXECUTE $q$DELETE FROM orders$q$ USING n;"),
            (.postgres, #"EXECUTE E'DELETE\nFROM orders WHERE note = \'x\'';"#),
            (.mysql, #"PREPARE s FROM 'DELETE FROM orders WHERE note = \'x\'';"#), (.mysql, "EXECUTE IMMEDIATE 'DELETE FROM orders';"),
            (.sqlserver, "EXEC ('DELETE FROM orders')"), (.sqlserver, "EXEC sp_executesql N'DELETE FROM orders WHERE id = @id', N'@id int', 1"),
            (.sqlserver, "EXEC sp_executesql @stmt = N'DELETE orders'"), (.sqlserver, "EXEC ('EXEC (''DELETE orders'')')"),
        ]
        for (driver, body) in forms {
            let routine = ScannedRoutine(driver)
            let found = routine.scan(routine.statement(body))
            #expect(routine.described(found) == ["writes orders"], "\(driver): \(body)")
            #expect(found.gaps == [.runTimeStatement], "\(driver): \(body)")
        }
        var routine = ScannedRoutine(.sqlserver)
        routine.facts.settings = ["QUOTED_IDENTIFIER OFF"]
        #expect(routine.uses(#"EXEC ("DELETE orders")"#) == ["writes orders"])
    }

    /// `orders` can be the beginning of a longer name, or a value.
    @Test func aNameInATextThatIsPutTogetherIsOnlyNamed() {
        let forms: [(DriverID, String)] = [
            (.postgres, "EXECUTE 'DELETE FROM orders' || suffix;"), (.postgres, "EXECUTE format('DELETE FROM %I.orders', s);"),
            (.postgres, "q := 'DELETE FROM ' || quote_ident('orders'); EXECUTE q;"),
            (.mysql, "SET @q = CONCAT('DELETE FROM orders WHERE id = ', p_id); PREPARE s FROM @q;"),
            (.sqlserver, "DECLARE @q nvarchar(max) = N'DELETE FROM dbo.orders WHERE id = ' + @id EXEC (@q)"),
            (.sqlserver, "EXEC ('DELETE FROM orders' + @suffix)"),
            // It only creates what would delete.
            (.sqlserver, "EXEC ('CREATE PROCEDURE dbo.x AS DELETE FROM orders')"),
        ]
        for (driver, body) in forms {
            let routine = ScannedRoutine(driver)
            #expect(routine.uses(body) == ["named orders"], "\(driver): \(body)")
        }
    }

    /// The names in it are of tables of the other server.
    @Test func aTextForAnotherServerNamesNoTableHere() {
        let forms: [(DriverID, String)] = [
            (.sqlserver, "EXEC ('DELETE FROM dbo.orders') AT srv"), (.sqlserver, "EXEC ('DELETE FROM orders') AS USER = 'clerk' AT srv"),
            (.sqlserver, "EXEC ('DELETE FROM orders WHERE id = ' + @id) AT srv"), (.sqlserver, "SELECT * FROM OPENQUERY(srv, 'SELECT * FROM orders') x"),
            (.sqlserver, "INSERT INTO OPENQUERY(srv, 'SELECT id FROM orders') VALUES (1)"),
            (.sqlserver, "EXEC sp_execute_remote @data_source_name = N'a', @stmt = N'DELETE FROM orders'"),
            (.sqlserver, "EXEC crm.sys.sp_executesql N'DELETE FROM orders'"),
            (.sqlserver, #"EXEC xp_cmdshell 'bcp "SELECT * FROM shop.dbo.orders" queryout a.txt', NO_OUTPUT"#),
            (.postgres, "PERFORM dblink_exec('DELETE FROM orders');"), (.postgres, "PERFORM dblink_exec('srv', 'DELETE FROM orders');"),
            (.postgres, "SELECT * FROM dblink('SELECT id FROM orders') AS t(id int);"),
        ]
        for (driver, body) in forms {
            let routine = ScannedRoutine(driver)
            let found = routine.scan(routine.statement(body))
            #expect(found == RoutineUses(uses: [], gaps: [.runTimeStatement]), "\(driver): \(body)")
        }
        // This is the database of the connection.
        #expect(ScannedRoutine(.sqlserver).uses("EXEC shop.sys.sp_executesql N'DELETE FROM orders'") == ["writes orders"])
    }

    /// Where such a text runs, or whether it is SQL, is not told.
    @Test func aTextThatIsHandedOnIsOnlyNamed() {
        let forms: [(DriverID, String)] = [
            (.sqlserver, "EXEC msdb.dbo.sp_send_dbmail @recipients = 'a', @query = N'SELECT * FROM dbo.orders'"),
            (.sqlserver, "EXEC sp_MSforeachdb 'DELETE FROM orders'"), (.sqlserver, "EXEC ('USE crm; DELETE FROM orders')"),
            (.postgres, "PERFORM run_command_on_workers('DELETE FROM orders');"), (.postgres, "PERFORM table_to_xml('orders', true, true, '');"),
        ]
        for (driver, body) in forms {
            let routine = ScannedRoutine(driver)
            let found = routine.scan(routine.statement(body))
            #expect(routine.described(found) == ["named orders"], "\(driver): \(body)")
            #expect(found.gaps == [.runTimeStatement], "\(driver): \(body)")
        }
    }

    /// The families of functions are told by the beginning of the name.
    @Test func aRoutineOrTableWithSuchANameIsStillGiven() {
        var routine = ScannedRoutine(.postgres)
        let table = routine.scan(routine.statement("INSERT INTO crosstab_results (id) VALUES (1);"))
        #expect(routine.described(table) == ["writes ?crosstab_results"])
        #expect(table.isReadInFull)
        routine.routines = [RoutineID(kind: .function, name: "dblink_sync()", database: "public")]
        let call = routine.scan(routine.statement("PERFORM dblink_sync();"))
        #expect(routine.described(call) == ["calls dblink_sync()"])
        #expect(call.gaps == [.runTimeStatement])
    }

    /// The word is a value there, as far as the text shows.
    @Test func aTextThatNothingRunsNamesNoTable() {
        for driver in [DriverID.postgres, .mysql, .sqlserver] {
            let routine = ScannedRoutine(driver)
            #expect(routine.uses("DELETE FROM items WHERE kind = 'orders';") == ["writes items"])
        }
    }
}
