import Testing

/// Statements whose slow step is known from how the tables are filled, with
/// the tables they run on. Their plans, estimated and measured, are recorded
/// from real servers in `Fixtures` (`PostgresPlanServerTests`).
enum PostgresPlanWorkload {
    struct Statement: Sendable, CustomTestStringConvertible {
        /// Also the name of the recorded file.
        let name: String
        /// Steers the planner to the shape the statement is here for.
        var settings: [String] = []
        let sql: String
        /// The step that takes most of the estimated cost and of the time, as
        /// `operation object`. Worked out from the tables below before any
        /// plan was read; nil where two steps are close or the plan is cheap.
        var slowStep: String?

        var testDescription: String { name }
    }

    /// `orders` holds 100,000 rows of about 150 bytes and is the only table
    /// that takes long to read. `customers` holds 2,000 and `products` 500.
    /// `orders.product_id` and `orders.note` have no index.
    static let setup: [String] = [
        "CREATE SCHEMA shop",
        "SET search_path = shop",
        "CREATE TABLE customers (id int PRIMARY KEY, name text, city text, invited_by int)",
        """
        INSERT INTO customers SELECT n, 'customer ' || n, (ARRAY['Oakmont', 'Lindell', 'Marsh Hill', 'Seaford'])[1 + n % 4],
            greatest(1, n / 2) FROM generate_series(1, 2000) n
        """,
        "CREATE TABLE products (id int PRIMARY KEY, name text, price int)",
        "INSERT INTO products SELECT n, 'product ' || n, 1 + n * 7 % 500 FROM generate_series(1, 500) n",
        """
        CREATE TABLE orders (id int PRIMARY KEY, customer_id int, product_id int, status text, total numeric(10, 2),
            note text)
        """,
        """
        INSERT INTO orders SELECT n, 1 + n % 2000, 1 + n * 13 % 500, CASE WHEN n % 100 = 0 THEN 'late' ELSE 'done' END,
            n % 997 + 0.5, md5(n::text) || md5((n + 1)::text) || md5((n + 2)::text) FROM generate_series(1, 100000) n
        """,
        "CREATE INDEX orders_customer_id ON orders (customer_id)",
        "CREATE TABLE events (id int, month int, kind text) PARTITION BY RANGE (month)",
        """
        DO $$ BEGIN FOR m IN 1..12 LOOP
            EXECUTE format('CREATE TABLE events_%s PARTITION OF events FOR VALUES FROM (%s) TO (%s)', m, m, m + 1);
        END LOOP; END $$
        """,
        "INSERT INTO events SELECT n, 1 + n % 12, 'kind ' || n % 5 FROM generate_series(1, 24000) n",
        "CREATE TABLE empty_table (id int, name text)",
        "CREATE TABLE small_table (id int, name text)",
        "INSERT INTO small_table SELECT n, 'row ' || n FROM generate_series(1, 40) n",
        "CREATE TABLE audited (id int, name text)",
        "CREATE TABLE audit_log (id int, name text)",
        "CREATE RULE audit AS ON INSERT TO audited DO ALSO INSERT INTO audit_log VALUES (new.id, new.name)",
        """
        DO $$ BEGIN EXECUTE 'CREATE TABLE wide_table (' ||
            (SELECT string_agg('column_' || n || ' int', ', ') FROM generate_series(1, 200) n) || ')'; END $$
        """,
        "CREATE TABLE stock (id int PRIMARY KEY, amount int)",
        "INSERT INTO stock SELECT n, n FROM generate_series(1, 10) n",
        """
        CREATE FUNCTION count_orders() RETURNS trigger LANGUAGE plpgsql AS
            $$ BEGIN PERFORM count(*) FROM orders WHERE note LIKE '%7f7%'; RETURN new; END $$
        """,
        "CREATE TRIGGER stock_changed AFTER UPDATE ON stock FOR EACH ROW EXECUTE FUNCTION count_orders()",
        "VACUUM ANALYZE",
    ]

    private static let noOtherJoin = ["SET enable_hashjoin = off", "SET enable_mergejoin = off"]

    private static let parallel = [
        "SET max_parallel_workers_per_gather = 2", "SET parallel_setup_cost = 0", "SET parallel_tuple_cost = 0",
        "SET min_parallel_table_scan_size = 0",
    ]

    private static let rowsOfOneCustomer = """
        SELECT s.name, o.total FROM orders o CROSS JOIN small_table s WHERE o.customer_id = 5 ORDER BY o.total
        """

    static let statements: [Statement] = [
        Statement(
            name: "join-of-three-tables",
            sql: """
                SELECT c.name, o.id, p.name FROM orders o JOIN customers c ON c.id = o.customer_id
                JOIN products p ON p.id = o.product_id WHERE o.status = 'late' ORDER BY o.id
                """,
            slowStep: "Seq Scan orders"
        ),
        Statement(
            name: "large-sort", settings: ["SET work_mem = '256kB'"], sql: "SELECT * FROM orders ORDER BY note",
            slowStep: "Sort"
        ),
        // The server has no statistics on the expression and expects 500 rows
        // of the 50,000.
        Statement(name: "wrong-count", sql: "SELECT * FROM orders WHERE id % 2 = 0 ORDER BY note"),
        Statement(
            name: "hash-in-parts", settings: ["SET work_mem = '256kB'", "SET enable_mergejoin = off"],
            sql: "SELECT count(*) FROM orders a JOIN orders b ON b.note = a.note"
        ),
        Statement(
            name: "groups-on-disk", settings: ["SET work_mem = '256kB'", "SET enable_sort = off"],
            sql: "SELECT note, count(*) FROM orders GROUP BY note"
        ),
        // Every order of the joins is compared, and each table has 40 rows.
        Statement(
            name: "many-joins", settings: ["SET join_collapse_limit = 11", "SET geqo = off"],
            sql: "SELECT count(*) FROM small_table t0" + (1...10).map { " JOIN small_table t\($0) ON t\($0).id = t0.id" }.joined()
        ),
        // 2,000 lookups of 50 rows each.
        Statement(
            name: "nested-loop-lookups", settings: noOtherJoin + ["SET enable_memoize = off"],
            sql: "SELECT c.name, o.total FROM customers c JOIN orders o ON o.customer_id = c.id",
            slowStep: "Index Scan orders"
        ),
        // orders is read from start to end for each of 20 products.
        Statement(
            name: "nested-loop-full-reads",
            sql: """
                SELECT p.name, n.orders FROM products p
                CROSS JOIN LATERAL (SELECT count(*) AS orders FROM orders o WHERE o.product_id = p.id) n WHERE p.id <= 20
                """,
            slowStep: "Seq Scan orders"
        ),
        // products is read once and kept, so what takes long is comparing
        // 1,000,000 pairs.
        Statement(
            name: "nested-loop-kept-rows", settings: noOtherJoin,
            sql: "SELECT count(*) FROM customers c JOIN products p ON p.price + c.id = 0",
            slowStep: "Nested Loop"
        ),
        Statement(
            name: "subquery-in-output",
            sql: "SELECT p.id, (SELECT count(*) FROM orders o WHERE o.product_id = p.id) FROM products p WHERE p.id <= 20",
            slowStep: "Seq Scan orders"
        ),
        // One of the 20 products passes, after orders was read for each.
        Statement(
            name: "subquery-in-filter",
            sql: """
                SELECT p.id FROM products p WHERE p.id <= 20
                AND (SELECT sum(o.id) FROM orders o WHERE o.product_id = p.id) = 9965400
                """,
            slowStep: "Seq Scan orders"
        ),
        // The smallest id is found by walking the primary key of orders until
        // the product matches.
        Statement(
            name: "subquery-for-smallest-value",
            sql: """
                SELECT p.id FROM products p WHERE p.id <= 20
                AND (SELECT min(o.id) FROM orders o WHERE o.product_id = p.id) = 77
                """,
            slowStep: "Index Scan orders"
        ),
        Statement(
            name: "subquery-hashed",
            sql: "SELECT c.id FROM customers c WHERE c.id NOT IN (SELECT o.customer_id FROM orders o WHERE o.note LIKE '%7f7%')",
            slowStep: "Seq Scan orders"
        ),
        Statement(
            name: "common-table-read-twice",
            sql: """
                WITH noted AS MATERIALIZED (
                    SELECT product_id, count(*) AS orders FROM orders WHERE note LIKE '%7f7%' GROUP BY product_id
                ) SELECT a.product_id FROM noted a JOIN noted b ON b.orders = a.orders + 1
                """,
            slowStep: "Seq Scan orders"
        ),
        Statement(
            name: "limit-stops-early",
            sql: "SELECT c.name, o.note FROM orders o JOIN customers c ON c.id = o.customer_id LIMIT 20000"
        ),
        Statement(
            name: "parallel-group", settings: parallel,
            sql: "SELECT product_id, count(*) FROM orders WHERE note LIKE '%7f7%' GROUP BY product_id",
            slowStep: "Parallel Seq Scan orders"
        ),
        Statement(
            name: "parallel-with-value-worked-out-first", settings: parallel,
            sql: "SELECT count(*) FROM orders WHERE total > (SELECT max(length(note)) FROM orders WHERE note LIKE '%7f7%')"
        ),
        Statement(
            name: "nested-loop-remembered-lookups", settings: noOtherJoin,
            sql: "SELECT o.id, p.name FROM orders o JOIN products p ON p.id = o.product_id"
        ),
        Statement(
            name: "branch-that-never-runs",
            sql: "SELECT o.id FROM products p JOIN orders o ON o.customer_id = p.id WHERE p.name = 'none'"
        ),
        Statement(
            name: "update", sql: "UPDATE orders SET status = 'done' WHERE product_id = 7", slowStep: "Seq Scan orders"
        ),
        Statement(
            name: "update-with-join",
            sql: "UPDATE orders o SET total = 0 FROM customers c WHERE c.id = o.customer_id AND c.id < 100"
        ),
        Statement(name: "partitions", sql: "SELECT count(*) FROM events WHERE kind = 'kind 1'"),
        Statement(name: "empty-table", sql: "SELECT * FROM empty_table"),
        Statement(name: "small-table", sql: "SELECT * FROM small_table WHERE id < 10"),
        Statement(name: "one-step", sql: "SELECT * FROM orders WHERE product_id = 7", slowStep: "Seq Scan orders"),
        Statement(name: "one-step-by-index", sql: "SELECT * FROM orders WHERE id = 7", slowStep: "Index Scan orders"),
        // The value is worked out once, at the step that compares with it.
        Statement(
            name: "value-worked-out-first",
            sql: """
                SELECT c.name, p.name FROM customers c JOIN products p ON p.id = c.id
                WHERE p.price > (SELECT avg(product_id) FROM orders WHERE note LIKE '%7f7%') ORDER BY c.name
                """,
            slowStep: "Seq Scan orders"
        ),
        Statement(
            name: "self-join",
            sql: "SELECT a.name, b.name AS invited_by FROM customers a JOIN customers b ON b.id = a.invited_by"
        ),
        Statement(name: "wide-table", sql: "SELECT * FROM wide_table a JOIN wide_table b ON b.column_1 = a.column_2"),
        // No index can answer it, so the server uses a step it was told not
        // to use.
        Statement(
            name: "step-turned-off", settings: ["SET enable_seqscan = off"],
            sql: "SELECT status, count(*) FROM orders GROUP BY status"
        ),
        Statement(name: "bitmap", sql: "SELECT * FROM orders WHERE customer_id = 5 OR id < 3000"),
        Statement(
            name: "recursive",
            sql: """
                WITH RECURSIVE chain AS (
                    SELECT id, invited_by FROM customers WHERE id = 1999
                    UNION SELECT c.id, c.invited_by FROM chain JOIN customers c ON c.id = chain.invited_by
                ) SELECT count(*) FROM chain
                """
        ),
        Statement(
            name: "window", sql: "SELECT n, sum(n) OVER (ORDER BY n DESC) FROM generate_series(1, 20000) n"
        ),
        Statement(name: "rule-adds-a-statement", sql: "INSERT INTO audited VALUES (1, 'one')"),
        // The server states the cost of the value at both steps above it.
        Statement(
            name: "condition-looked-at-once",
            sql: "SELECT * FROM products WHERE EXISTS (SELECT 1 FROM orders WHERE note = 'x')", slowStep: "Seq Scan orders"
        ),
        Statement(
            name: "common-table-read-once",
            sql: """
                WITH noted AS MATERIALIZED (SELECT * FROM orders WHERE note LIKE '%7f7%')
                SELECT * FROM noted WHERE product_id < 10
                """,
            slowStep: "Seq Scan orders"
        ),
        // The rows are sorted before the first one is given, so the limit
        // saves none of that.
        Statement(
            name: "limit-after-a-sort", settings: ["SET max_parallel_workers_per_gather = 2"],
            sql: "SELECT * FROM (SELECT * FROM orders ORDER BY note LIMIT 100) t JOIN customers c ON c.id = t.customer_id"
        ),
        Statement(name: "update-with-trigger", sql: "UPDATE stock SET amount = amount + 1 WHERE id = 3"),
        Statement(
            name: "window-that-stops",
            sql: "SELECT * FROM (SELECT id, row_number() OVER (ORDER BY id) AS place FROM orders) t WHERE place <= 10"
        ),
        // One statement with and without the use of an index, as before and
        // after it is made.
        Statement(
            name: "before-an-index",
            settings: ["SET enable_indexscan = off", "SET enable_bitmapscan = off", "SET max_parallel_workers_per_gather = 0"],
            sql: rowsOfOneCustomer
        ),
        Statement(name: "after-an-index", settings: ["SET enable_bitmapscan = off"], sql: rowsOfOneCustomer),
    ]
}
