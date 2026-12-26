import Foundation

/// The statements whose plans the tests of `SQLServerPlanReader` read, and the
/// tables they are about. `SQLServerPlanServerTests` runs them on real
/// servers.
enum SQLServerPlanWorkload {
    struct Statement: Sendable {
        var name: String
        var sql: String
    }

    /// The rows in the tables that are read whole.
    static let rowCounts = [
        "customers": 2_000, "products": 500, "orders": 100_000, "events": 24_000, "visits": 20_000, "stock": 10,
        "sales": 100_000, "empty_table": 0, "deliveries": 0,
    ]

    /// One batch in each line.
    static let setup = lines("""
        CREATE TABLE digits (d int)
        INSERT INTO digits VALUES (0),(1),(2),(3),(4),(5),(6),(7),(8),(9)
        CREATE TABLE numbers (n int NOT NULL PRIMARY KEY)
        INSERT INTO numbers SELECT 1 + a.d + 10*b.d + 100*c.d + 1000*d.d + 10000*e.d FROM digits a, digits b, \
        digits c, digits d, digits e
        CREATE TABLE customers (id int NOT NULL CONSTRAINT customers_pkey PRIMARY KEY, name varchar(60), city \
        varchar(40), invited_by int)
        INSERT INTO customers SELECT n, concat('customer ', n), choose(1 + n % 4, 'Oakmont', 'Lindell', 'Marsh \
        Hill', 'Seaford'), iif(n < 2, 1, n / 2) FROM numbers WHERE n <= 2000
        CREATE TABLE products (id int NOT NULL CONSTRAINT products_pkey PRIMARY KEY, name varchar(60), price \
        int)
        INSERT INTO products SELECT n, concat('product ', n), 1 + n * 7 % 500 FROM numbers WHERE n <= 500
        CREATE TABLE orders (id int NOT NULL CONSTRAINT orders_pkey PRIMARY KEY, customer_id int, product_id \
        int, status varchar(10), total decimal(10, 2), note varchar(100))
        INSERT INTO orders SELECT n, 1 + n % 2000, 1 + n * 13 % 500, iif(n % 100 = 0, 'late', 'done'), n % 997 + \
        0.5, concat('note ', cast(n * 7919 AS varbinary(4)), ' and a few more words that make the row wider') \
        FROM numbers
        CREATE INDEX orders_customer_id ON orders (customer_id)
        CREATE PARTITION FUNCTION by_quarter (int) AS RANGE LEFT FOR VALUES (3, 6, 9)
        CREATE PARTITION SCHEME by_quarter AS PARTITION by_quarter ALL TO ([PRIMARY])
        CREATE TABLE events (id int, month int, kind varchar(10)) ON by_quarter (month)
        INSERT INTO events SELECT n, 1 + n % 12, concat('kind ', n % 5) FROM numbers WHERE n <= 24000
        CREATE TABLE empty_table (id int, name varchar(20))
        CREATE TABLE visits (id int, page varchar(40), seconds int)
        INSERT INTO visits SELECT n, cast(n % 300 AS varchar(40)), n % 60 FROM numbers WHERE n <= 20000
        CREATE INDEX visits_page ON visits (page)
        CREATE TABLE sales (id int, day int, amount int)
        CREATE CLUSTERED COLUMNSTORE INDEX sales_columns ON sales
        INSERT INTO sales SELECT n, n % 365, n % 100 FROM numbers
        CREATE TABLE audit_log (id int)
        CREATE TABLE stock (id int NOT NULL CONSTRAINT stock_pkey PRIMARY KEY, amount int)
        INSERT INTO stock SELECT n, n FROM numbers WHERE n <= 10
        CREATE TABLE deliveries (id int NOT NULL CONSTRAINT deliveries_pkey PRIMARY KEY, order_id int REFERENCES \
        orders (id))
        CREATE VIEW late_orders AS SELECT id, customer_id FROM orders WHERE status = 'late'
        CREATE VIEW order_counts AS SELECT customer_id, count(*) AS orders FROM orders GROUP BY customer_id
        CREATE TRIGGER stock_changed ON stock AFTER UPDATE AS INSERT INTO audit_log SELECT id FROM orders WHERE \
        note LIKE '%7f7%'
        CREATE PROCEDURE late_report @customer int AS BEGIN IF @customer > 0 SELECT * FROM orders WHERE \
        customer_id = @customer ELSE SELECT count(*) FROM orders WHERE status = 'late'; SELECT max(price) FROM \
        products END
        CREATE FUNCTION order_total (@customer int) RETURNS int AS BEGIN DECLARE @total int = 0; SELECT @total = \
        @total + 1 FROM orders WHERE customer_id = @customer; RETURN @total END
        CREATE FUNCTION best_customers (@least int) RETURNS @found TABLE (id int, orders int) AS BEGIN INSERT \
        INTO @found SELECT customer_id, count(*) FROM orders GROUP BY customer_id HAVING count(*) >= @least; \
        RETURN END
        CREATE FUNCTION with_tax (@price decimal(10, 2)) RETURNS decimal(10, 2) WITH INLINE = OFF AS BEGIN RETURN \
        @price * 1.2 END
        CREATE PROCEDURE one_report @kind int AS IF @kind = 1 SELECT * FROM orders WHERE status = 'late'
        UPDATE STATISTICS orders WITH FULLSCAN
        UPDATE STATISTICS customers WITH FULLSCAN
        """)

    /// Run on a server only: their answers are not kept.
    static let withoutFixture = named("""
        function-plain: SELECT id, dbo.with_tax(total) FROM orders
        procedure-one: EXEC one_report 2
        sample: SELECT * FROM orders TABLESAMPLE (5 PERCENT)
        join-without-condition: SELECT c.name, p.name FROM customers c, products p WHERE c.id <= 20
        """)

    static let statements = named("""
        scan: SELECT * FROM orders
        scan-filter: SELECT * FROM orders WHERE product_id = 7
        scan-top: SELECT TOP (10) * FROM orders
        key-lookup: SELECT * FROM orders WHERE id = 7
        index-lookup: SELECT * FROM orders WHERE customer_id = 5
        key-range: SELECT * FROM orders WHERE id BETWEEN 100 AND 2000
        index-only: SELECT customer_id FROM orders
        key-order-top: SELECT TOP (10) * FROM orders ORDER BY id
        index-order-top: SELECT TOP (10) * FROM orders ORDER BY customer_id
        count: SELECT count(*) FROM orders
        largest-no-index: SELECT max(total) FROM orders
        join-of-three-tables: SELECT c.name, o.id, p.name FROM orders o JOIN customers c ON c.id = o.customer_id \
        JOIN products p ON p.id = o.product_id WHERE o.status = 'late' ORDER BY o.id
        join-lookups: SELECT c.name, o.total FROM customers c JOIN orders o ON o.customer_id = c.id WHERE c.id < \
        40
        join-top: SELECT TOP (10) c.name, o.total FROM customers c JOIN orders o ON o.customer_id = c.id WHERE \
        c.city = 'Oakmont' AND o.status = 'late'
        join-no-index: SELECT count(*) FROM products p JOIN customers c ON c.name LIKE p.name + '%'
        join-self: SELECT a.name, b.name FROM customers a JOIN customers b ON b.id = a.invited_by
        join-left: SELECT c.name, o.id FROM customers c LEFT JOIN orders o ON o.customer_id = c.id AND o.status \
        = 'late'
        join-merge: SELECT c.name, o.id FROM customers c INNER MERGE JOIN orders o ON o.customer_id = c.id
        sort: SELECT * FROM orders ORDER BY total
        sort-top: SELECT TOP (10) * FROM orders ORDER BY total DESC, id
        offset: SELECT * FROM orders ORDER BY id OFFSET 5000 ROWS FETCH NEXT 10 ROWS ONLY
        group: SELECT product_id, count(*) FROM orders GROUP BY product_id
        group-index: SELECT customer_id, count(*) FROM orders GROUP BY customer_id
        group-rollup: SELECT product_id, status, count(*) FROM orders GROUP BY ROLLUP (product_id, status)
        distinct: SELECT DISTINCT status FROM orders
        window-running: SELECT id, sum(total) OVER (PARTITION BY customer_id ORDER BY id) FROM orders WHERE \
        customer_id < 50
        derived-join: SELECT p.name, t.n FROM products p JOIN (SELECT product_id, count(*) AS n FROM orders \
        GROUP BY product_id) t ON t.product_id = p.id
        subquery-in-output: SELECT p.name, (SELECT sum(o.total) FROM orders o WHERE o.product_id = p.id) FROM \
        products p WHERE p.id < 20
        subquery-value: SELECT * FROM products WHERE price > (SELECT avg(total) FROM orders)
        subquery-not-in: SELECT * FROM customers c WHERE c.id NOT IN (SELECT o.product_id FROM orders o)
        subquery-in-case: SELECT id, CASE WHEN total > 996 THEN (SELECT max(price) FROM products p WHERE p.id < \
        o.product_id) END FROM orders o
        apply-top: SELECT c.name, o.id FROM customers c CROSS APPLY (SELECT TOP (3) id FROM orders o WHERE \
        o.customer_id = c.id ORDER BY total DESC) o
        index-spool: SELECT c.name, (SELECT max(o.total) FROM orders o WHERE o.product_id = c.id) FROM customers \
        c
        union: SELECT customer_id FROM orders WHERE id < 100 UNION SELECT id FROM customers
        intersect: SELECT product_id FROM orders INTERSECT SELECT id FROM products
        or-two-indexes: SELECT * FROM orders WHERE id = 7 OR customer_id = 5
        common-table-read-twice: WITH t AS (SELECT product_id, sum(total) AS s FROM orders GROUP BY product_id) \
        SELECT a.product_id FROM t a JOIN t b ON b.s > a.s AND b.product_id = a.product_id + 1
        recursive: WITH r AS (SELECT id, invited_by, 0 AS level FROM customers WHERE id = 2000 UNION ALL SELECT \
        c.id, c.invited_by, r.level + 1 FROM r JOIN customers c ON c.id = r.invited_by WHERE r.id > 1) SELECT * \
        FROM r
        partitions-pruned: SELECT * FROM events WHERE month = 2
        partitions-two: SELECT count(*) FROM events WHERE month > 7
        empty-table: SELECT * FROM empty_table WHERE id = 3
        heap-scan: SELECT * FROM visits WHERE seconds = 7
        columns-stored: SELECT day, sum(amount) FROM sales GROUP BY day
        columns-scan: SELECT * FROM sales WHERE amount = 7
        view: SELECT * FROM late_orders WHERE customer_id = 100
        view-group: SELECT * FROM order_counts
        never: SELECT * FROM orders WHERE 1 = 0
        no-table: SELECT 1
        values: SELECT * FROM (VALUES (1, 'a'), (2, 'b')) t (n, s)
        function-scalar: SELECT id, dbo.order_total(id) FROM customers WHERE id < 5
        function-table: SELECT c.name, b.orders FROM dbo.best_customers(50) b JOIN customers c ON c.id = b.id
        procedure: EXEC late_report 5
        converted: SELECT * FROM visits WHERE page = 7
        parallel: SELECT o.status, count_big(*) FROM orders o CROSS JOIN customers c WHERE o.total * c.id > \
        12345 GROUP BY o.status OPTION (USE HINT('ENABLE_PARALLEL_PLAN_PREFERENCE'))
        update: UPDATE orders SET total = total + 1 WHERE status = 'late'
        update-key: UPDATE orders SET customer_id = 9 WHERE id = 7
        update-trigger: UPDATE stock SET amount = amount + 1
        delete: DELETE FROM orders WHERE product_id = 9
        delete-references: DELETE FROM orders WHERE id = 3
        insert: INSERT INTO products VALUES (501, 'new', 5)
        insert-select: INSERT INTO products SELECT id + 1000, name, 5 FROM customers
        insert-references: INSERT INTO deliveries VALUES (1, 5)
        merge: MERGE products AS t USING (SELECT id, name FROM customers WHERE id < 900) AS s ON t.id = s.id \
        WHEN MATCHED THEN UPDATE SET name = s.name WHEN NOT MATCHED THEN INSERT VALUES (s.id, s.name, 1);
        """)

    /// Each line has a name, then the statement.
    private static func named(_ text: String) -> [Statement] {
        lines(text).map { line in
            let parts = line.split(separator: ":", maxSplits: 1)
            return Statement(name: String(parts[0]), sql: parts[1].trimmingCharacters(in: .whitespaces))
        }
    }

    private static func lines(_ text: String) -> [String] { text.split(separator: "\n").map(String.init) }
}
