import BerryDriverKit
import BerryDriverMySQL
import BerryDriverTestKit
import Foundation
import Testing
@testable import BerryCore

/// Runs mysqldump-shaped scripts through the same path the import sheets
/// use when no mysql client can be run: `SQLStreamReader` statements
/// executed one by one on the session's connection.
@Suite("MySQL script import")
struct MySQLScriptImportTests {
    @Test(.enabled(if: TestServer.mysql != nil))
    func routinesTriggersAndRawBinaryValuesImport() async throws {
        DriverRegistry.register(MySQLDriver.self)
        let server = TestServer.mysql!
        let database = "berrydb_import_\(UUID().uuidString.prefix(8).lowercased())"
        let manager = ConnectionManager()
        let session = try await manager.open(ConnectionConfig(
            driver: .mysql, name: "import", host: server.host, port: server.port,
            username: server.username, password: server.password, database: server.database
        ))
        _ = try await Self.rows("CREATE DATABASE `\(database)`", on: session)
        // Dropped before returning: a deferred Task would not run before the
        // test process exits.
        var failure: (any Error)?
        do {
            try await Self.importAndCheck(into: database, on: session)
        } catch {
            failure = error
        }
        _ = try? await Self.rows("DROP DATABASE IF EXISTS `\(database)`", on: session)
        await manager.close(session.id)
        if let failure { throw failure }
    }

    private static func importAndCheck(into database: String, on session: Session) async throws {
        // The shapes mysqldump 8.4.13 writes for a trigger (--triggers), a
        // routine (--routines), a VARBINARY value without --hex-blob, and a
        // trigger created under NO_BACKSLASH_ESCAPES whose body holds '*/'.
        var script = Data("""
        /*!40101 SET @OLD_CHARACTER_SET_CLIENT=@@CHARACTER_SET_CLIENT */;
        /*!50503 SET NAMES utf8mb4 */;
        /*!40014 SET @OLD_FOREIGN_KEY_CHECKS=@@FOREIGN_KEY_CHECKS, FOREIGN_KEY_CHECKS=0 */;
        USE `\(database)`;
        --
        -- Table structure for table `item`
        --
        CREATE TABLE `item` (`id` int NOT NULL, `name` varchar(50), `bin` varbinary(16), PRIMARY KEY (`id`));
        CREATE TABLE `audit` (`msg` varchar(50));
        LOCK TABLES `item` WRITE;
        INSERT INTO `item` VALUES (1,'Tiếng Việt; \\'q\\'',_binary '\\0
        """.utf8)
        script.append(contentsOf: [0xFF, 0x80, 0xC3])
        script.append(Data("""
        '),(2,NULL,NULL);
        UNLOCK TABLES;
        DELIMITER ;;
        /*!50003 CREATE*/ /*!50017 DEFINER=CURRENT_USER*/ /*!50003 TRIGGER `item_ai` AFTER INSERT ON `item` FOR EACH ROW BEGIN
          INSERT INTO audit (msg) VALUES (CONCAT('inserted; ', NEW.id));
        END */;;
        DELIMITER ;
        DELIMITER ;;
        CREATE PROCEDURE `item_count`(OUT n INT)
        BEGIN
          SELECT COUNT(*) INTO n FROM item;
          SET n = n + 0;
        END ;;
        DELIMITER ;
        /*!50003 SET @saved_sql_mode       = @@sql_mode */ ;
        /*!50003 SET sql_mode              = 'NO_BACKSLASH_ESCAPES' */ ;
        DELIMITER ;;
        /*!50003 CREATE*/ /*!50017 DEFINER=CURRENT_USER*/ /*!50003 TRIGGER `item_bi` BEFORE INSERT ON `item` FOR EACH ROW SET NEW.name = IF(NEW.id = 4, CONCAT(NEW.name, '*/', 'C:\\'), NEW.name) */;;
        DELIMITER ;
        /*!50003 SET sql_mode              = @saved_sql_mode */ ;
        /*!40014 SET FOREIGN_KEY_CHECKS=@OLD_FOREIGN_KEY_CHECKS */;
        INSERT INTO `item` VALUES (3,'after',NULL);
        INSERT INTO `item` VALUES (4,'x',NULL);
        -- Dump completed

        """.utf8))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mysql_import_\(UUID().uuidString).sql")
        try script.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        for try await statement in SQLStreamReader.statements(from: url, syntax: .mysql, chunkSize: 7) {
            _ = try await rows(statement.sql, on: session)
        }

        #expect(try await rows("SELECT id, name, HEX(bin) FROM `\(database)`.item ORDER BY id", on: session) == [
            [.int(1), .text("Tiếng Việt; 'q'"), .text("00FF80C3")],
            [.int(2), .null, .null],
            [.int(3), .text("after"), .null],
            [.int(4), .text("x*/C:\\"), .null],
        ])
        #expect(try await rows("SELECT msg FROM `\(database)`.audit ORDER BY msg", on: session) == [
            [.text("inserted; 3")], [.text("inserted; 4")],
        ])
        _ = try await rows("CALL `\(database)`.item_count(@n)", on: session)
        #expect(try await rows("SELECT @n", on: session) == [[.int(4)]])
    }

    private static func rows(_ sql: String, on session: Session) async throws -> [[BerryValue]] {
        var rows: [[BerryValue]] = []
        for try await event in QueryService.execute(sql, on: session, autoLimit: nil, recordHistory: false, dangerPreconfirmed: true) {
            if case .rows(let batch) = event { rows += batch }
        }
        return rows
    }
}
