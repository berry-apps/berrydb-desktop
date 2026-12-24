/// The statements whose plans the tests of `MySQLPlanReader` read, and the
/// tables they are about. `MySQLPlanServerTests` runs them on real servers.
enum MySQLPlanWorkload {
    struct Statement: Sendable {
        var name: String
        var sql: String
    }

    static let setup = [
        "CREATE TABLE digits (d int)",
        "INSERT INTO digits VALUES (0),(1),(2),(3),(4),(5),(6),(7),(8),(9)",
        "CREATE TABLE numbers (n int PRIMARY KEY)",
        """
            INSERT INTO numbers SELECT 1 + a.d + 10*b.d + 100*c.d + 1000*d.d + 10000*e.d FROM digits a, digits b, \
            digits c, digits d, digits e
            """,
        "CREATE TABLE customers (id int PRIMARY KEY, name varchar(60), city varchar(40), invited_by int)",
        """
            INSERT INTO customers SELECT n, concat('customer ', n), elt(1 + n % 4, 'Oakmont', 'Lindell', 'Marsh \
            Hill', 'Seaford'), greatest(1, n DIV 2) FROM numbers WHERE n <= 2000
            """,
        "CREATE TABLE products (id int PRIMARY KEY, name varchar(60), price int)",
        "INSERT INTO products SELECT n, concat('product ', n), 1 + n * 7 % 500 FROM numbers WHERE n <= 500",
        """
            CREATE TABLE orders (id int PRIMARY KEY, customer_id int, product_id int, status varchar(10), total \
            decimal(10, 2), note varchar(100), KEY orders_customer_id (customer_id))
            """,
        """
            INSERT INTO orders SELECT n, 1 + n % 2000, 1 + n * 13 % 500, if(n % 100 = 0, 'late', 'done'), n % 997 + \
            0.5, concat(hex(n * 7919), ' ', hex(n * 104729), ' ', hex(n * 15485863), ' and a few more words') FROM \
            numbers
            """,
        """
            CREATE TABLE events (id int, month int, kind varchar(10)) PARTITION BY RANGE (month) (PARTITION p1 \
            VALUES LESS THAN (4), PARTITION p2 VALUES LESS THAN (7), PARTITION p3 VALUES LESS THAN (10), PARTITION \
            p4 VALUES LESS THAN (13))
            """,
        "INSERT INTO events SELECT n, 1 + n % 12, concat('kind ', n % 5) FROM numbers WHERE n <= 24000",
        "CREATE TABLE empty_table (id int, name varchar(20))",
        "CREATE TABLE small_table (id int, name varchar(20))",
        "INSERT INTO small_table SELECT n, concat('row ', n) FROM numbers WHERE n <= 40",
        "CREATE TABLE articles (id int PRIMARY KEY, body text, FULLTEXT KEY articles_body (body))",
        """
            INSERT INTO articles SELECT n, concat('text about thing', n % 50, ' and more') FROM numbers WHERE n <= \
            1000
            """,
        "CREATE VIEW late_orders AS SELECT id, customer_id FROM orders WHERE status = 'late'",
        "CREATE VIEW order_counts AS SELECT customer_id, count(*) AS orders FROM orders GROUP BY customer_id",
        "CREATE TABLE audit_log (id int)",
        "CREATE TABLE stock (id int PRIMARY KEY, amount int)",
        "INSERT INTO stock SELECT n, n FROM numbers WHERE n <= 10",
        """
            CREATE TRIGGER stock_changed AFTER UPDATE ON stock FOR EACH ROW INSERT INTO audit_log SELECT id FROM \
            orders WHERE note LIKE '%7f7%'
            """,
        "ANALYZE TABLE numbers, customers, products, orders, events, empty_table, small_table, articles, stock",
    ]

    static let statements = [
        Statement(name: "scan", sql: "SELECT * FROM orders"),
        Statement(name: "scan-filter", sql: "SELECT * FROM orders WHERE product_id = 7"),
        Statement(name: "scan-limit", sql: "SELECT * FROM orders LIMIT 10"),
        Statement(name: "scan-filter-limit", sql: "SELECT * FROM orders WHERE product_id = 7 LIMIT 10"),
        Statement(name: "key-lookup", sql: "SELECT * FROM orders WHERE id = 7"),
        Statement(name: "key-missing", sql: "SELECT * FROM orders WHERE id = -5"),
        Statement(name: "index-lookup", sql: "SELECT * FROM orders WHERE customer_id = 5"),
        Statement(name: "index-lookup-filter", sql: "SELECT * FROM orders WHERE customer_id = 5 AND product_id = 7"),
        Statement(name: "index-range", sql: "SELECT * FROM orders WHERE customer_id < 10"),
        Statement(name: "key-range", sql: "SELECT * FROM orders WHERE id BETWEEN 100 AND 2000"),
        Statement(name: "index-only", sql: "SELECT customer_id FROM orders"),
        Statement(name: "key-order-limit", sql: "SELECT * FROM orders ORDER BY id LIMIT 10"),
        Statement(name: "count", sql: "SELECT COUNT(*) FROM orders"),
        Statement(name: "largest", sql: "SELECT MAX(id) FROM orders"),
        Statement(
            name: "join-of-three-tables",
            sql: """
                SELECT c.name, o.id, p.name FROM orders o JOIN customers c ON c.id = o.customer_id JOIN products p \
                ON p.id = o.product_id WHERE o.status = 'late' ORDER BY o.id
                """
        ),
        Statement(
            name: "join-lookups",
            sql: "SELECT c.name, o.total FROM customers c JOIN orders o ON o.customer_id = c.id"
        ),
        Statement(name: "join-no-index", sql: "SELECT count(*) FROM customers c JOIN products p ON p.price = c.invited_by"),
        Statement(
            name: "join-limit",
            sql: "SELECT c.name, o.note FROM orders o JOIN customers c ON c.id = o.customer_id LIMIT 20"
        ),
        Statement(
            name: "join-anti",
            sql: "SELECT c.name FROM customers c LEFT JOIN orders o ON o.customer_id = c.id WHERE o.id IS NULL"
        ),
        Statement(
            name: "join-self",
            sql: "SELECT a.name, b.name AS invited_by FROM customers a JOIN customers b ON b.id = a.invited_by"
        ),
        Statement(
            name: "join-key-constant",
            sql: "SELECT * FROM customers c JOIN orders o ON o.customer_id = c.id WHERE c.id = 7"
        ),
        Statement(name: "join-empty", sql: "SELECT * FROM orders o JOIN empty_table e ON e.id = o.product_id"),
        Statement(name: "group", sql: "SELECT status, count(*) FROM orders GROUP BY status"),
        Statement(name: "group-index", sql: "SELECT customer_id, count(*) FROM orders GROUP BY customer_id"),
        Statement(
            name: "group-sort",
            sql: "SELECT product_id, sum(total) AS s FROM orders GROUP BY product_id ORDER BY s DESC LIMIT 5"
        ),
        Statement(name: "distinct", sql: "SELECT DISTINCT status FROM orders"),
        Statement(name: "sort", sql: "SELECT * FROM orders ORDER BY note"),
        Statement(name: "sort-limit", sql: "SELECT * FROM orders ORDER BY note LIMIT 10"),
        Statement(
            name: "derived-join",
            sql: """
                SELECT p.name, t.n FROM products p JOIN (SELECT product_id, count(*) AS n FROM orders GROUP BY \
                product_id) t ON t.product_id = p.id
                """
        ),
        Statement(
            name: "derived-limit",
            sql: """
                SELECT * FROM (SELECT * FROM orders ORDER BY note LIMIT 100) t JOIN customers c ON c.id = \
                t.customer_id
                """
        ),
        Statement(
            name: "subquery-value",
            sql: "SELECT * FROM products WHERE price > (SELECT avg(product_id) FROM orders WHERE note LIKE '%7f7%')"
        ),
        Statement(
            name: "subquery-in-output",
            sql: """
                SELECT p.id, (SELECT count(*) FROM orders o WHERE o.product_id = p.id) FROM products p WHERE p.id <= \
                20
                """
        ),
        Statement(
            name: "subquery-in",
            sql: "SELECT * FROM customers WHERE id IN (SELECT customer_id FROM orders WHERE status = 'late')"
        ),
        Statement(
            name: "subquery-not-in",
            sql: """
                SELECT c.id FROM customers c WHERE c.id NOT IN (SELECT o.customer_id FROM orders o WHERE o.note LIKE \
                '%7f7%')
                """
        ),
        Statement(
            name: "subquery-exists-constant",
            sql: "SELECT * FROM products WHERE EXISTS (SELECT 1 FROM orders WHERE note = 'x')"
        ),
        Statement(
            name: "common-table",
            sql: """
                WITH noted AS (SELECT product_id, count(*) AS n FROM orders WHERE note LIKE '%7f7%' GROUP BY \
                product_id) SELECT * FROM noted WHERE n > 1
                """
        ),
        Statement(
            name: "common-table-read-twice",
            sql: """
                WITH noted AS (SELECT product_id, count(*) AS n FROM orders WHERE note LIKE '%7f7%' GROUP BY \
                product_id) SELECT a.product_id FROM noted a JOIN noted b ON b.n = a.n + 1
                """
        ),
        Statement(
            name: "recursive",
            sql: """
                WITH RECURSIVE chain AS (SELECT id, invited_by FROM customers WHERE id = 1999 UNION ALL SELECT c.id, \
                c.invited_by FROM chain JOIN customers c ON c.id = chain.invited_by WHERE chain.id > 1) SELECT \
                count(*) FROM chain
                """
        ),
        Statement(
            name: "recursive-no-index",
            sql: """
                WITH RECURSIVE below AS (SELECT id FROM customers WHERE id = 1 UNION SELECT c.id FROM below JOIN \
                customers c ON c.invited_by = below.id) SELECT * FROM below
                """
        ),
        Statement(
            name: "union",
            sql: "SELECT id FROM orders WHERE product_id = 7 UNION SELECT id FROM orders WHERE customer_id = 5"
        ),
        Statement(
            name: "union-sort",
            sql: "SELECT id FROM orders WHERE product_id = 7 UNION ALL SELECT id FROM customers ORDER BY id LIMIT 5"
        ),
        Statement(name: "except", sql: "SELECT id FROM customers EXCEPT SELECT product_id FROM orders"),
        Statement(name: "window", sql: "SELECT id, row_number() OVER (ORDER BY total) FROM orders"),
        Statement(name: "partitions-pruned", sql: "SELECT * FROM events WHERE month = 2"),
        Statement(name: "partition-named", sql: "SELECT COUNT(*) FROM events PARTITION (p1)"),
        Statement(name: "partitions-none", sql: "SELECT * FROM events WHERE month = 40"),
        Statement(name: "empty-table", sql: "SELECT * FROM empty_table"),
        Statement(name: "or-two-indexes", sql: "SELECT * FROM orders WHERE customer_id = 5 OR id < 3000"),
        Statement(name: "fulltext", sql: "SELECT * FROM articles WHERE MATCH (body) AGAINST ('thing7')"),
        Statement(name: "never", sql: "SELECT * FROM orders WHERE 1 = 0"),
        Statement(name: "view", sql: "SELECT * FROM late_orders WHERE customer_id < 100"),
        Statement(name: "view-group", sql: "SELECT * FROM order_counts WHERE orders > 100"),
        Statement(name: "update", sql: "UPDATE orders SET status = 'done' WHERE product_id = 7"),
        Statement(name: "update-key", sql: "UPDATE orders SET total = 0 WHERE id = 7"),
        Statement(
            name: "update-join",
            sql: "UPDATE orders o JOIN customers c ON c.id = o.customer_id SET o.total = 0 WHERE c.id < 100"
        ),
        Statement(
            name: "update-subquery",
            sql: """
                UPDATE customers c SET city = (SELECT max(o.status) FROM orders o WHERE o.product_id = c.id) WHERE \
                c.id < 100
                """
        ),
        Statement(name: "update-commented", sql: "-- old ones\nUPDATE orders SET status = 'done' WHERE product_id = 7"),
        Statement(name: "delete", sql: "DELETE FROM orders WHERE product_id = 7"),
        Statement(name: "insert", sql: "INSERT INTO small_table VALUES (41, 'x')"),
        Statement(name: "replace", sql: "REPLACE INTO products VALUES (1, 'x', 1)"),
    ]
}
