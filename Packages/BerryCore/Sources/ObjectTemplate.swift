import BerryDriverKit

/// The statement that creates an object of a schema, to fill in. It has the
/// client commands an editor of the engine needs around a body.
public enum ObjectTemplate {
    /// Nil where the engine has no such object, or none that SQL creates.
    public static func sql(for kind: SchemaObjectKind, driver: DriverID?) -> String? {
        switch (driver, kind) {
        case (.postgres, .view), (.mysql, .view), (.sqlserver, .view), (.sqlite, .view), (.libsql, .view):
            """
            CREATE VIEW new_view AS
            SELECT * FROM table_name;
            """
        case (.postgres, .function):
            """
            CREATE OR REPLACE FUNCTION new_function()
            RETURNS integer
            LANGUAGE plpgsql
            AS $$
            BEGIN
                RETURN 0;
            END;
            $$;
            """
        case (.postgres, .procedure):
            """
            CREATE OR REPLACE PROCEDURE new_procedure()
            LANGUAGE plpgsql
            AS $$
            BEGIN
                NULL;
            END;
            $$;
            """
        case (.postgres, .trigger):
            """
            CREATE OR REPLACE FUNCTION new_trigger_function()
            RETURNS trigger
            LANGUAGE plpgsql
            AS $$
            BEGIN
                RETURN NEW;
            END;
            $$;

            CREATE TRIGGER new_trigger
            BEFORE INSERT ON table_name
            FOR EACH ROW
            EXECUTE FUNCTION new_trigger_function();
            """
        case (.mysql, .function):
            """
            DELIMITER //
            CREATE FUNCTION new_function()
            RETURNS INT
            DETERMINISTIC
            BEGIN
                RETURN 0;
            END //
            DELIMITER ;
            """
        case (.mysql, .procedure):
            """
            DELIMITER //
            CREATE PROCEDURE new_procedure()
            BEGIN
                SET @last_run = NOW();
            END //
            DELIMITER ;
            """
        case (.mysql, .trigger):
            """
            DELIMITER //
            CREATE TRIGGER new_trigger
            BEFORE INSERT ON table_name
            FOR EACH ROW
            BEGIN
                SET @last_insert = NOW();
            END //
            DELIMITER ;
            """
        case (.sqlserver, .function):
            """
            CREATE FUNCTION dbo.new_function()
            RETURNS int
            AS
            BEGIN
                RETURN 0;
            END;
            """
        case (.sqlserver, .procedure):
            """
            CREATE PROCEDURE dbo.new_procedure
            AS
            BEGIN
                SET NOCOUNT ON;
                SELECT 1;
            END;
            """
        case (.sqlserver, .trigger):
            """
            CREATE TRIGGER new_trigger
            ON table_name
            AFTER INSERT
            AS
            BEGIN
                SET NOCOUNT ON;
            END;
            """
        case (.sqlite, .trigger), (.libsql, .trigger):
            """
            CREATE TRIGGER new_trigger
            AFTER INSERT ON table_name
            BEGIN
                SELECT NEW.rowid;
            END;
            """
        default: nil
        }
    }
}
