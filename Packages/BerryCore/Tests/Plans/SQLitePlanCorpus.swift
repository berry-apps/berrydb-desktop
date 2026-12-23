/// A small database and the statements that a plan was once described wrongly
/// for, one on each line, among many plain ones.
enum SQLitePlanCorpus {
    /// The numbers of rows differ, so that a count of rows tells the table.
    static let setup = lines(of: #"""
        CREATE TABLE a40 (id INTEGER PRIMARY KEY, x INT, y INT, flag INT, j TEXT)
        INSERT INTO a40 WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 40) SELECT i, i % 7, i % 5, i % 2, json_object('city', i % 3) FROM n
        CREATE TABLE b30 (id INTEGER PRIMARY KEY, x INT, y INT)
        INSERT INTO b30 SELECT id, x, y FROM a40 WHERE id <= 30
        CREATE TABLE c20 (id INTEGER PRIMARY KEY, x INT, y INT)
        INSERT INTO c20 SELECT id, x, y FROM a40 WHERE id <= 20
        CREATE TABLE d25 (id INTEGER PRIMARY KEY, x INT, y INT)
        INSERT INTO d25 SELECT id, x, y FROM a40 WHERE id <= 25
        CREATE INDEX d25_x ON d25 (x)
        CREATE TABLE w15 (id TEXT PRIMARY KEY, x INT, y INT) WITHOUT ROWID
        INSERT INTO w15 SELECT 'k' || id, x, y FROM a40 WHERE id <= 15
        CREATE TABLE empty0 (id INTEGER PRIMARY KEY, x INT, y INT)
        CREATE TABLE big (id INTEGER PRIMARY KEY, kind TEXT, flag INT, x INT, pad TEXT)
        INSERT INTO big WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 400) SELECT i, 'k' || (i % 3), i % 2, i % 50, printf('%080d', i) FROM n
        CREATE INDEX big_kind ON big (kind)
        CREATE INDEX big_flag ON big (flag)
        CREATE UNIQUE INDEX big_ux ON big (x, id)
        CREATE TABLE konst (id INTEGER PRIMARY KEY, v INT, w INT, p TEXT)
        INSERT INTO konst SELECT id, 1, x, pad FROM big
        CREATE INDEX konst_v ON konst (v)
        CREATE INDEX konst_part ON konst (w) WHERE w > 45
        CREATE INDEX konst_expr ON konst (w * 2)
        CREATE TABLE sk2 (a INT, b INT, c TEXT)
        INSERT INTO sk2 SELECT id % 3, x, pad FROM big
        CREATE INDEX sk2_ab ON sk2 (a, b)
        CREATE TABLE wrd (k INT, v INT, z INT, PRIMARY KEY (k, v)) WITHOUT ROWID
        INSERT INTO wrd SELECT id, x, flag FROM big
        CREATE TABLE trg (id INTEGER PRIMARY KEY, v INT)
        INSERT INTO trg SELECT id, x FROM a40
        CREATE TRIGGER trg_u AFTER UPDATE ON trg BEGIN UPDATE a40 SET x = x WHERE y = new.v; END
        CREATE VIEW va AS SELECT b30.id, b30.x FROM a40 b30
        CREATE VIEW va2 (p, q) AS SELECT * FROM va WHERE x > 1
        CREATE VIEW va3 AS WITH big AS (SELECT * FROM c20) SELECT big.id, va2.p FROM big JOIN va2 ON va2.p = big.id + 0
        CREATE VIEW vlim AS SELECT * FROM a40 ORDER BY y LIMIT 3
        CREATE VIEW vunion AS SELECT id, x FROM a40 UNION ALL SELECT id, x FROM b30
        CREATE VIEW vcor AS SELECT m.id, (SELECT count(*) FROM c20 s WHERE s.x = m.x) n FROM a40 m
        CREATE TRIGGER va_i INSTEAD OF INSERT ON va BEGIN INSERT INTO empty0 VALUES (new.id, new.x, 0); END
        CREATE TABLE customers (id INTEGER PRIMARY KEY, name TEXT, email TEXT, city TEXT, created_at TEXT)
        INSERT INTO customers SELECT id, 'n' || x, 'e' || id, 'c' || y, '2026' FROM a40
        CREATE TABLE categories (id INTEGER PRIMARY KEY, name TEXT, parent_id INT)
        INSERT INTO categories SELECT id, 'n' || x, x FROM c20
        CREATE INDEX categories_parent_id ON categories (parent_id)
        CREATE TABLE suppliers (id INTEGER PRIMARY KEY, name TEXT)
        INSERT INTO suppliers SELECT id, 'n' || x FROM c20
        CREATE TABLE products (id INTEGER PRIMARY KEY, name TEXT, category_id INT)
        INSERT INTO products SELECT id, 'n' || x, y FROM b30
        CREATE INDEX products_category_id ON products (category_id)
        CREATE TABLE orders (id INTEGER PRIMARY KEY, customer_id INT, shipping_address_id INT, status TEXT, ordered_at TEXT, total INT)
        INSERT INTO orders SELECT id, x, id % 9, kind, '2026-' || x, flag FROM big
        CREATE INDEX orders_customer_id ON orders (customer_id)
        CREATE INDEX orders_shipping_address_id ON orders (shipping_address_id)
        CREATE INDEX orders_status_ordered_at ON orders (status, ordered_at)
        CREATE TABLE order_items (id INTEGER PRIMARY KEY, order_id INT, product_id INT, quantity INT)
        INSERT INTO order_items SELECT id, x, y, 1 FROM b30
        CREATE INDEX order_items_product_id ON order_items (product_id)
        CREATE TABLE payments (id INTEGER PRIMARY KEY, order_id INT)
        CREATE TABLE reviews (id INTEGER PRIMARY KEY, product_id INT, customer_id INT, rating INT, body TEXT)
        INSERT INTO reviews SELECT id, x, y, x, 'c' || id FROM b30
        CREATE INDEX reviews_product_id ON reviews (product_id)
        CREATE INDEX reviews_customer_id ON reviews (customer_id)
        CREATE VIEW product_revenue AS SELECT p.id AS product_id, sum(i.quantity) AS n FROM products p JOIN order_items i ON i.product_id = p.id GROUP BY p.id
        CREATE TABLE t (a INTEGER PRIMARY KEY, b INT, c TEXT, d INT)
        INSERT INTO t SELECT id, x, 'x', y FROM a40
        CREATE INDEX t_partial ON t (b) WHERE c = 'x'
        CREATE INDEX t_bd ON t (b, d)
        CREATE TABLE "order items" (id INTEGER PRIMARY KEY, x INT)
        INSERT INTO "order items" SELECT id, x FROM c20
        CREATE TABLE "a USING INDEX b" (id INTEGER PRIMARY KEY, x INT)
        INSERT INTO "a USING INDEX b" SELECT id, x FROM c20
        CREATE INDEX "ix (q)" ON "a USING INDEX b" (x)
        CREATE TABLE wr (k TEXT PRIMARY KEY, v INT) WITHOUT ROWID
        INSERT INTO wr SELECT id, x FROM w15
        CREATE INDEX wr_v ON wr (v)
        CREATE VIRTUAL TABLE ft USING fts5 (body)
        CREATE VIEW "v quoted" ("a b") AS /* FROM nothing */ SELECT "x y".id FROM "order items" AS "x y"
        CREATE VIEW v_o AS SELECT o.id, zz.name FROM orders o JOIN customers zz ON zz.id = o.customer_id
        CREATE VIEW v_c AS SELECT orders.id FROM customers orders
        CREATE VIEW v_d AS SELECT DISTINCT city, id FROM customers
        CREATE VIEW v_customers AS SELECT * FROM customers
        CREATE TABLE audit (id INTEGER PRIMARY KEY, m TEXT)
        CREATE TABLE expr (a TEXT, b INT)
        CREATE INDEX expr_l ON expr (lower(a))
        CREATE TABLE sk (a INT, b INT)
        CREATE INDEX sk_ab ON sk (a, b)
        """#)

    static let statements = lines(of: #"""
        SELECT max(c.x),(SELECT count(*) FROM c20 r WHERE r.x=max(c.x)) FROM a40 c
        SELECT c.y,(SELECT count(*) FROM c20 r WHERE r.x=c.y) FROM a40 c GROUP BY c.y
        SELECT * FROM a40 c WHERE c.id=7 OR c.x IN (SELECT r.y FROM c20 r WHERE r.x=c.y)
        SELECT * FROM a40 c WHERE c.y=99 AND c.x IN (SELECT r.y FROM c20 r WHERE r.x=c.y)
        SELECT * FROM a40 a CROSS JOIN b30 b CROSS JOIN c20 c WHERE a.x+b.x+c.x>0
        SELECT * FROM a40 a CROSS JOIN orders o CROSS JOIN c20 c WHERE o.customer_id=a.id AND c.x<>o.id
        SELECT * FROM big a CROSS JOIN a40 o CROSS JOIN c20 c WHERE o.id=a.id AND c.x<>o.id
        SELECT * FROM a40 a CROSS JOIN b30 b WHERE a.id+0=5 AND b.x<>a.x
        SELECT * FROM a40 a CROSS JOIN b30 b WHERE a.id+0=500 AND b.x<>a.x
        SELECT DISTINCT kind FROM big
        SELECT DISTINCT status FROM orders
        SELECT DISTINCT a.x FROM a40 a, b30 b
        SELECT DISTINCT a.x FROM a40 a CROSS JOIN b30 b WHERE b.y<>a.y
        SELECT id FROM c20 INTERSECT SELECT id FROM big ORDER BY 1
        SELECT id FROM empty0 INTERSECT SELECT id FROM big ORDER BY 1
        SELECT id FROM c20 EXCEPT SELECT id FROM big ORDER BY 1
        SELECT id FROM big WHERE id<5 INTERSECT SELECT x FROM a40 ORDER BY 1
        WITH m AS MATERIALIZED (SELECT * FROM big) SELECT * FROM m LIMIT 1
        SELECT * FROM (SELECT x,count(*) n FROM big GROUP BY x) LIMIT 1
        SELECT * FROM a40 WHERE x+1=5
        SELECT * FROM a40 WHERE x=y
        SELECT * FROM a40 WHERE j->>'$.city'='1'
        SELECT * FROM a40 WHERE NOT (x=5)
        SELECT * FROM a40 WHERE x=5 OR x+y=3
        SELECT * FROM a40 WHERE CASE WHEN x=1 THEN 1 ELSE 0 END
        SELECT * FROM a40 WHERE x=length(j)
        SELECT * FROM a40 WHERE x=5 OR length(j)=3
        SELECT count(*) FILTER (WHERE x=5) FROM a40
        SELECT count(*) FILTER (WHERE x=5) AS n, y FROM a40 GROUP BY y
        SELECT * FROM big NOT INDEXED WHERE kind='k1'
        SELECT * FROM big WHERE flag=1
        SELECT * FROM big WHERE kind='k1' COLLATE NOCASE
        SELECT * FROM big WHERE +kind='k1'
        SELECT * FROM big WHERE kind='k1'
        SELECT * FROM big WHERE kind>='k0'
        SELECT * FROM a40 a CROSS JOIN b30 b ON b.x+0=a.x
        SELECT * FROM a40 a CROSS JOIN b30 b ON b.x<>a.x AND a.y=1
        SELECT * FROM a40 a CROSS JOIN b30 b ON b.x-a.x<2
        SELECT * FROM a40 a CROSS JOIN b30 b ON a.y=1
        SELECT x,(SELECT count(*) FROM c20 r WHERE c.x=3) FROM a40 c
        SELECT * FROM a40 ORDER BY j LIMIT 0
        SELECT * FROM json_each('[1,2]')
        SELECT * FROM va
        SELECT * FROM va2
        SELECT * FROM va3
        SELECT * FROM "v quoted"
        SELECT * FROM vlim
        SELECT * FROM vunion WHERE x=3
        SELECT * FROM vcor
        SELECT * FROM vcor WHERE n>1
        SELECT * FROM va b30 JOIN va a40 ON a40.id=b30.id
        SELECT * FROM va JOIN b30 ON b30.id=va.id
        UPDATE trg SET v=1 WHERE id=3
        DELETE FROM trg WHERE v=3
        UPDATE a40 SET x=(SELECT count(*) FROM b30 b WHERE b.y=a40.y)
        UPDATE a40 SET x=(SELECT count(*) FROM b30 b WHERE b.y=a40.y) WHERE id=3
        INSERT INTO b30 SELECT * FROM c20 WHERE true ON CONFLICT(id) DO UPDATE SET x=excluded.x+(SELECT count(*) FROM a40)
        INSERT INTO va VALUES(5,6)
        DELETE FROM a40 WHERE id IN (SELECT id FROM va WHERE x=1)
        SELECT * FROM a40 a RIGHT JOIN b30 b ON b.x=a.x+0
        SELECT * FROM a40 a FULL JOIN b30 b ON b.x<>a.x
        SELECT * FROM a40 a LEFT JOIN b30 b ON b.x<>a.x WHERE a.id=3
        SELECT * FROM a40 WHERE EXISTS (SELECT 1 FROM b30)
        SELECT * FROM a40 a WHERE EXISTS (SELECT 1 FROM b30 b WHERE b.x<>a.x)
        SELECT * FROM a40 a WHERE NOT EXISTS (SELECT 1 FROM b30 b WHERE b.x=a.x)
        SELECT * FROM a40 WHERE x IN (SELECT x FROM b30 WHERE y=2)
        SELECT * FROM a40 WHERE x NOT IN (SELECT x FROM b30 WHERE y=2)
        SELECT sum(x) OVER (ORDER BY id), (SELECT count(*) FROM c20 WHERE c20.x=a40.x) FROM a40
        SELECT *, rank() OVER (PARTITION BY y ORDER BY x) FROM a40
        WITH RECURSIVE r(i) AS (SELECT id FROM a40 WHERE id=1 UNION SELECT b.id FROM b30 b, r WHERE b.x=r.i) SELECT * FROM r
        WITH RECURSIVE r(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM r WHERE i<50) SELECT count(*) FROM r CROSS JOIN a40 WHERE a40.x<>r.i
        SELECT * FROM a40 WHERE x BETWEEN 1 AND 2
        SELECT * FROM a40 WHERE x IS NULL
        SELECT x FROM big ORDER BY x
        SELECT * FROM big WHERE x%7=1 ORDER BY x
        SELECT kind,count(*) FROM big GROUP BY kind
        SELECT * FROM big WHERE flag+0=5 ORDER BY kind
        SELECT * FROM wr WHERE v>1
        SELECT * FROM a40 a WHERE a.x=(SELECT max(b.x) FROM b30 b)
        SELECT * FROM a40 a, (SELECT x, count(*) n FROM b30 GROUP BY x) g WHERE g.x=a.x
        SELECT * FROM a40 a LEFT JOIN (b30 b JOIN c20 c ON c.id=b.id) ON b.x=a.x
        EXPLAIN QUERY PLAN SELECT * FROM a40 WHERE x=5
        SELECT 1 WHERE 5 IN (SELECT x FROM a40)
        VALUES((SELECT count(*) FROM a40)),((SELECT max(x) FROM b30))
        SELECT * FROM a40 WHERE (x,y)=(1,2)
        SELECT * FROM a40 WHERE (x,y) IN (SELECT x,y FROM b30)
        DELETE FROM a40 RETURNING (SELECT count(*) FROM b30 b WHERE b.x=a40.x)
        SELECT (SELECT count(*) FROM b30 b WHERE b.x=a.x AND EXISTS(SELECT 1 FROM c20 c WHERE c.y=b.y+a.y)) FROM a40 a
        SELECT * FROM a40 a WHERE a.id=1 UNION ALL SELECT * FROM a40 b WHERE b.id=2
        SELECT min(x),max(x) FROM a40
        SELECT * FROM a40 a JOIN b30 b USING(x)
        SELECT * FROM a40 a NATURAL JOIN b30 b
        SELECT count(*), (SELECT count(*) FROM c20 r WHERE r.x<>max(c.x)) FROM a40 c
        SELECT c.y, count(*) FROM a40 c GROUP BY c.y HAVING c.y IN (SELECT r.y FROM c20 r WHERE r.x<>c.y)
        SELECT kind FROM big GROUP BY kind
        SELECT count(DISTINCT kind) FROM big
        SELECT DISTINCT kind FROM big WHERE kind>'k0'
        SELECT DISTINCT b.kind FROM big b JOIN a40 a ON a.id=b.id
        SELECT DISTINCT kind, count(*) FROM big GROUP BY kind
        SELECT DISTINCT a FROM sk2
        SELECT * FROM sk2 WHERE b=7
        SELECT * FROM a40 WHERE x IN (SELECT DISTINCT kind FROM big)
        SELECT * FROM (SELECT DISTINCT kind FROM big) q JOIN a40 ON a40.x=q.kind
        SELECT x FROM a40 UNION SELECT x FROM b30
        SELECT id FROM a40 UNION SELECT id FROM b30 ORDER BY 1
        SELECT x FROM a40 INTERSECT SELECT x FROM b30
        SELECT x FROM a40 EXCEPT SELECT x FROM b30
        SELECT kind FROM big WHERE id=1 EXCEPT SELECT j FROM a40 ORDER BY 1
        SELECT * FROM konst WHERE v=1
        SELECT * FROM konst WHERE v>0
        SELECT * FROM konst WHERE v=1 ORDER BY p
        SELECT count(*) FROM konst WHERE v=1 AND p>'0'
        SELECT w FROM konst WHERE w>490
        SELECT * FROM konst WHERE w>495 ORDER BY w
        SELECT count(*) FROM konst WHERE w>490
        SELECT * FROM konst WHERE w*2=14
        SELECT * FROM konst WHERE w*2>14 ORDER BY w*2
        SELECT * FROM big WHERE x=1 OR kind='k1'
        SELECT * FROM big WHERE x=1 OR pad='k1'
        SELECT * FROM big b JOIN a40 a ON a.id=b.x
        SELECT * FROM big b JOIN a40 a ON a.id=b.x WHERE a.y=2
        SELECT count(*) FROM big b JOIN big c ON c.pad=b.pad
        WITH m AS (SELECT * FROM a40) SELECT * FROM m b30 JOIN m c20 ON b30.id=c20.id
        WITH m AS MATERIALIZED (SELECT * FROM a40) SELECT * FROM m b30 JOIN m c20 ON b30.id=c20.id
        WITH b30 AS (SELECT * FROM a40) SELECT * FROM b30 WHERE x=1
        WITH b30 AS (SELECT * FROM a40) SELECT * FROM b30 JOIN main.b30 z ON z.id=b30.id
        WITH b30 AS (SELECT * FROM a40) SELECT * FROM main.b30
        WITH b30 AS MATERIALIZED (SELECT * FROM a40 c20) SELECT * FROM b30
        SELECT * FROM (WITH b30 AS (SELECT * FROM a40) SELECT * FROM b30) q
        SELECT * FROM (WITH b30 AS (SELECT * FROM a40) SELECT * FROM b30) q JOIN b30 ON b30.id=q.id
        SELECT * FROM a40 b30 WHERE x=1 UNION ALL SELECT id,x,y,1,2 FROM b30 a40 WHERE y=1
        SELECT * FROM a40/* c */b30 WHERE id>3
        SELECT * FROM (a40 AS c20 JOIN b30 AS a40 ON a40.id=c20.id)
        SELECT * FROM a40 a, (VALUES(1),(2)) b30 WHERE a.x=b30.column1
        SELECT * FROM a40 a JOIN b30 b ON a.x=b.x, c20 a40
        DELETE FROM a40 AS b30 WHERE b30.x=1
        UPDATE OR IGNORE a40 AS b30 SET x=1 WHERE y=2
        UPDATE a40 SET x=b.x FROM b30 b JOIN c20 c ON c.id=b.id WHERE b.id=a40.id
        UPDATE a40 SET x=q.x FROM (SELECT x,max(id) i FROM b30 GROUP BY x) q WHERE q.i=a40.id
        UPDATE wrd SET z=1 WHERE v=3
        SELECT * FROM wrd WHERE v=3
        SELECT * FROM wrd WHERE k=3
        SELECT count(*) FROM wrd
        SELECT z FROM wrd ORDER BY k
        INSERT INTO trg SELECT id+100,x FROM a40 WHERE x=2 ON CONFLICT(id) DO UPDATE SET v=excluded.v WHERE v=3
        INSERT INTO trg VALUES(1,2) ON CONFLICT(id) DO UPDATE SET v=(SELECT max(x) FROM b30 WHERE y=excluded.v)
        SELECT (SELECT y FROM b30 b WHERE b.x=a.x) FROM a40 a
        SELECT (SELECT y FROM b30 b WHERE b.x=a.x ORDER BY y) FROM a40 a
        SELECT * FROM a40 a WHERE a.x>(SELECT avg(x) FROM a40 b WHERE b.y=a.y)
        SELECT * FROM a40 ORDER BY x LIMIT 3 OFFSET 1
        SELECT * FROM a40 a WHERE a.id IN (SELECT id FROM b30 WHERE x=a.x LIMIT 1)
        SELECT * FROM a40 a LEFT JOIN b30 b ON a.y=99 AND b.x<>a.x
        SELECT * FROM empty0 e CROSS JOIN big b WHERE b.pad<>e.x
        SELECT * FROM a40 a CROSS JOIN empty0 e CROSS JOIN big b WHERE b.pad<>e.x
        SELECT * FROM big b LEFT JOIN a40 a ON a.id=b.id LEFT JOIN c20 c ON c.x+0=a.x+0
        SELECT max(x) FROM a40 GROUP BY y
        SELECT min(id) FROM a40 WHERE x=3
        SELECT max(b.x) FROM a40 a CROSS JOIN b30 b WHERE b.id=a.id
        SELECT * FROM a40 WHERE rowid>5 AND x=1
        SELECT * FROM a40 WHERE x LIKE 'a%'
        SELECT * FROM a40 WHERE x IN (1,2) AND length(j)>2
        SELECT * FROM a40 WHERE x=5 COLLATE NOCASE
        SELECT * FROM a40 WHERE flag AND 1=1
        SELECT * FROM a40 WHERE x IS NOT NULL AND y NOTNULL
        SELECT * FROM a40 WHERE x IS NOT 5
        SELECT * FROM a40 WHERE NOT x IN (1,2)
        SELECT * FROM a40 WHERE x<<1 = 4
        SELECT * FROM a40 WHERE x||y='12'
        SELECT * FROM a40 WHERE -x=-5
        SELECT * FROM a40 WHERE 5=5
        SELECT * FROM a40 WHERE id>0 OR x=1
        SELECT * FROM a40 a JOIN b30 b ON a.id=b.id WHERE EXISTS(SELECT 1 FROM c20 c WHERE c.x=b.y)
        SELECT a.id, b.id FROM a40 a, a40 b WHERE a.x<b.x
        SELECT * FROM ft JOIN a40 a ON a.id=ft.rowid WHERE ft MATCH 'x'
        SELECT * FROM a40, json_each(a40.j) e WHERE e.value=1
        SELECT * FROM a40 WHERE id IN (SELECT value FROM json_each('[1,2]'))
        WITH RECURSIVE t2(id,d) AS (SELECT id,0 FROM a40 WHERE x=1 UNION ALL SELECT b.id,d+1 FROM t2 CROSS JOIN b30 b WHERE b.x=t2.id+0 AND d<3) SELECT * FROM t2
        WITH RECURSIVE t2(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM t2 LIMIT 5) SELECT * FROM t2
        SELECT * FROM va3 WHERE id IN (SELECT q FROM va2)
        SELECT * FROM vlim c20 JOIN c20 z ON z.id=c20.id
        SELECT * FROM va3 a JOIN va3 b ON a.id=b.id
        SELECT sum(x) OVER w, lag(y) OVER w FROM a40 WINDOW w AS (PARTITION BY y ORDER BY id)
        SELECT x, (SELECT group_concat(y) FROM (SELECT y FROM b30 b WHERE b.x=a.x ORDER BY y)) FROM a40 a
        SELECT DISTINCT a.x, (SELECT count(*) FROM c20 r WHERE r.y>a.x) FROM a40 a
        SELECT id FROM a40 ORDER BY (SELECT count(*) FROM c20 r WHERE r.x>a40.x) LIMIT 3
        CREATE TABLE z9 AS SELECT kind FROM big WHERE pad='x'
        SELECT * FROM a40 a WHERE a.id=1 AND EXISTS (SELECT 1 FROM b30 b, c20 c WHERE b.x=c.x AND b.y=a.y)
        SELECT * FROM a40 WHERE x=(SELECT x FROM b30 WHERE id=3)
        SELECT * FROM a40 WHERE EXISTS (SELECT 1 FROM big WHERE kind<>'z') ORDER BY y
        SELECT * FROM a40 WHERE id IN (SELECT x FROM big LIMIT 3) ORDER BY y
        SELECT * FROM a40 a, b30 b, c20 c
        SELECT * FROM customers c LEFT JOIN reviews r ON r.customer_id=c.id CROSS JOIN categories k
        SELECT * FROM orders o JOIN order_items i ON i.order_id=o.id CROSS JOIN suppliers s
        SELECT c.city, (SELECT count(*) FROM reviews r WHERE r.body>c.city) FROM customers c GROUP BY c.city
        SELECT x, x%7 FROM big WHERE x%7=1 ORDER BY x
        SELECT * FROM a40 WHERE id=3 AND x IN (SELECT y FROM b30 b WHERE b.x=a40.x)
        SELECT * FROM a40 WHERE id=3 AND (id=4 OR x IN (SELECT y FROM b30 b WHERE b.x<>a40.x))
        SELECT * FROM vunion LIMIT 1
        SELECT * FROM (SELECT * FROM a40 UNION ALL SELECT *,1,2 FROM b30) ORDER BY y LIMIT 1
        SELECT id FROM a40 UNION ALL SELECT id FROM b30 ORDER BY id LIMIT 1
        SELECT id FROM a40 INTERSECT SELECT id FROM c20 INTERSECT SELECT id FROM b30 ORDER BY 1
        SELECT * FROM a40 a JOIN (SELECT id FROM c20 INTERSECT SELECT id FROM big ORDER BY 1) q ON q.id=a.id
        SELECT * FROM a40 WHERE id IN (SELECT id FROM c20 EXCEPT SELECT id FROM big)
        SELECT x FROM a40 a WHERE a.flag=1 AND EXISTS(SELECT 1 FROM b30 WHERE x=99)
        SELECT 1 FROM a40 WHERE 1=2
        SELECT * FROM a40 a LEFT JOIN b30 b ON 0
        SELECT * FROM empty0 e, big b WHERE b.pad=e.x
        SELECT * FROM a40 a WHERE a.x=1 AND a.y=(SELECT count(*) FROM big b WHERE b.pad>a.j)
        SELECT count(*) FROM (SELECT DISTINCT kind FROM big)
        SELECT DISTINCT x FROM big ORDER BY x
        SELECT kind, count(DISTINCT flag) FROM big GROUP BY kind
        SELECT DISTINCT kind FROM big WHERE flag=1
        SELECT * FROM a40 a JOIN b30 b ON b.x=a.x AND b.y>a.y WHERE a.id=3
        DELETE FROM big WHERE id IN (SELECT id FROM a40 LIMIT 2)
        SELECT * FROM a40 WHERE 1 IN (SELECT flag FROM big) AND 0
        SELECT * FROM va3 v JOIN vcor w ON w.id=v.id
        SELECT * FROM product_revenue p JOIN orders c ON c.id=p.product_id
        SELECT * FROM t WHERE c='x'
        SELECT b FROM t WHERE c='x' ORDER BY b
        SELECT count(*) FROM t
        SELECT * FROM t WHERE b=1 OR d=2
        SELECT * FROM orders WHERE customer_id=1 OR shipping_address_id=2
        SELECT * FROM customers UNION SELECT * FROM customers
        SELECT id FROM customers UNION ALL SELECT id FROM orders WHERE id=3
        SELECT name FROM customers UNION SELECT name FROM products ORDER BY 1
        WITH RECURSIVE c(id,p) AS (SELECT id,parent_id FROM categories WHERE id=1 UNION ALL SELECT x.id,x.parent_id FROM categories x JOIN c ON x.parent_id=c.id) SELECT * FROM c
        SELECT id, row_number() OVER (PARTITION BY customer_id ORDER BY ordered_at) FROM orders
        SELECT name,(SELECT count(*) FROM orders o WHERE o.customer_id=c.id) FROM customers c WHERE id=1
        SELECT name,(SELECT count(*) FROM reviews r) FROM customers c WHERE id=1
        SELECT name,(SELECT sum(rating) FROM reviews r) FROM customers c WHERE id=1
        SELECT * FROM customers c WHERE EXISTS (SELECT 1 FROM orders o WHERE o.customer_id=c.id)
        SELECT * FROM customers c WHERE NOT EXISTS (SELECT 1 FROM reviews o WHERE o.rating=c.id)
        SELECT * FROM v_o
        SELECT * FROM v_o JOIN products o ON o.id=v_o.id
        SELECT * FROM v_c
        SELECT * FROM v_customers
        SELECT * FROM "order items" WHERE x=2
        SELECT * FROM "a USING INDEX b" WHERE x=2
        SELECT * FROM "a USING INDEX b" AS "z USING INDEX (q)"
        SELECT * FROM wr WHERE k='a'
        SELECT * FROM wr
        SELECT v FROM wr ORDER BY v
        SELECT * FROM wr ORDER BY v
        SELECT * FROM ft WHERE ft MATCH 'a'
        SELECT * FROM ft
        SELECT * FROM customers c JOIN ft ON ft.rowid=c.id
        SELECT * FROM orders ORDER BY total LIMIT 5
        SELECT * FROM customers ORDER BY name LIMIT 5
        SELECT name FROM customers ORDER BY id LIMIT 5
        INSERT INTO audit(m) SELECT name FROM customers
        UPDATE customers SET name='x' WHERE id=1
        DELETE FROM customers WHERE id=1
        DELETE FROM customers
        SELECT * FROM t WHERE d=5
        SELECT max(name) FROM products
        SELECT min(id) FROM products
        SELECT max(customer_id) FROM orders
        SELECT count(DISTINCT city) FROM customers
        SELECT * FROM customers a JOIN customers b ON a.name=b.name
        SELECT * FROM orders o JOIN reviews r ON r.rating=o.total
        SELECT * FROM customers WHERE id IN (1,2,3)
        SELECT * FROM customers WHERE id IN (SELECT customer_id FROM orders)
        SELECT * FROM customers WHERE id IN (SELECT id FROM orders)
        SELECT * FROM expr WHERE lower(a)='x'
        SELECT * FROM customers WHERE id=1 OR 1=1
        SELECT * FROM customers WHERE 0
        VALUES (1),(2),(3)
        SELECT * FROM (VALUES (1),(2)) v
        SELECT * FROM orders o LEFT JOIN customers c ON c.id=o.customer_id
        SELECT * FROM orders o RIGHT JOIN customers c ON c.id=o.customer_id
        SELECT * FROM orders o FULL JOIN products c ON c.name=o.status
        SELECT * FROM product_revenue
        SELECT * FROM orders WHERE status IS NOT NULL
        SELECT * FROM orders WHERE status='late' AND ordered_at > '2026'
        SELECT * FROM orders WHERE status LIKE 'a%'
        SELECT * FROM orders INDEXED BY orders_customer_id WHERE customer_id > 0
        SELECT rowid FROM customers
        SELECT * FROM sqlite_schema
        SELECT * FROM pragma_table_info('customers')
        SELECT * FROM orders WHERE customer_id=(SELECT id FROM customers WHERE name='x')
        WITH big AS (SELECT * FROM orders WHERE id=1) SELECT * FROM big b1 JOIN big b2 ON b1.id=b2.id
        SELECT city, count(*) FROM customers GROUP BY city ORDER BY 2 DESC
        CREATE INDEX zz ON customers(name)
        CREATE TABLE zz AS SELECT * FROM customers
        SELECT customers.* FROM orders customers WHERE id=3
        REPLACE INTO audit SELECT id,name FROM customers WHERE id=1
        SELECT * FROM customers WHERE id = 1 AND name = 'LIMIT'
        SELECT max(id), max(name) FROM customers
        SELECT max(ordered_at) FROM orders WHERE status='late'
        SELECT * FROM t WHERE b=1 AND c='x' ORDER BY a LIMIT 1
        SELECT * FROM customers c WHERE c.id=1 AND EXISTS (SELECT 1 FROM orders o WHERE o.customer_id=c.id)
        SELECT * FROM customers c WHERE EXISTS (SELECT 1 FROM orders o WHERE o.id=c.id)
        SELECT min(c.name) FROM orders o JOIN customers c ON c.id=o.customer_id
        SELECT max(o.ordered_at) FROM customers c JOIN orders o ON o.customer_id=c.id
        SELECT max(c.name) FROM customers c JOIN reviews r ON r.customer_id=c.id
        SELECT city, count(*) FROM customers GROUP BY city LIMIT 5
        SELECT count(*) FROM reviews WHERE rating=5 LIMIT 1
        SELECT name,(SELECT sum(rating) FROM reviews r WHERE r.rating=c.id) FROM customers c
        SELECT count(*) FROM customers a, products b
        SELECT x, x+1 FROM (SELECT (SELECT max(rating) FROM reviews) x FROM customers) ORDER BY x
        SELECT id FROM customers WHERE (SELECT max(rating) FROM reviews)>3 ORDER BY (SELECT max(rating) FROM reviews)
        SELECT (SELECT count(*) FROM reviews) AS n FROM customers GROUP BY n HAVING n>1 ORDER BY n
        WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<400) SELECT c.* FROM n JOIN customers c ON c.id=n.i
        SELECT group_concat(name ORDER BY city) FROM customers
        DELETE FROM orders WHERE id=1
        DELETE FROM products WHERE id=1
        UPDATE customers SET city='x' WHERE name='a'
        INSERT INTO customers(name) SELECT name FROM customers
        SELECT * FROM t AS "t USING INDEX x" WHERE c='q'
        SELECT * FROM customers AS "a EXISTS"
        SELECT * FROM customers AS "b LEFT-JOIN"
        SELECT * FROM customers WHERE id=1 UNION ALL SELECT * FROM customers WHERE id=2 ORDER BY 1
        SELECT * FROM temp.sqlite_schema
        SELECT 1 FROM customers a WHERE a.city = (SELECT b.city FROM customers b WHERE b.id=a.id)
        SELECT * FROM (SELECT * FROM customers LIMIT 3) a JOIN orders b ON b.id=a.id
        SELECT * FROM orders o JOIN (SELECT customer_id, count(*) n FROM orders GROUP BY 1) q ON q.n=o.id+0
        SELECT * FROM customers c LEFT JOIN orders o ON o.status=c.city LEFT JOIN payments p ON p.id=o.id
        SELECT status, max(ordered_at) FROM orders GROUP BY status
        SELECT * FROM t WHERE b IN (SELECT id FROM customers) AND d>3
        SELECT * FROM sk WHERE b=7
        UPDATE customers SET city=o.status FROM orders o WHERE o.customer_id=customers.id
        INSERT INTO audit VALUES(9,'x') ON CONFLICT(id) DO UPDATE SET m='y'
        INSERT INTO audit SELECT id,name FROM customers WHERE id=1
        WITH a AS (SELECT * FROM orders) DELETE FROM reviews WHERE customer_id IN (SELECT customer_id FROM a)
        SELECT * FROM customers JOIN v_d ON v_d.id=customers.id+0
        SELECT * FROM customers a LEFT OUTER JOIN orders b ON b.customer_id=a.id, products
        SELECT * FROM ((customers a JOIN orders b ON a.id=b.customer_id) JOIN products p)
        SELECT * FROM [order items] [x y], `customers` WHERE [x y].id=customers.id
        SELECT * FROM customers NOT INDEXED WHERE name='a'
        SELECT * FROM (SELECT id FROM customers c) c JOIN orders o ON o.id=c.id
        WITH customers AS (SELECT * FROM orders) SELECT * FROM customers
        WITH customers AS MATERIALIZED (SELECT id FROM orders) SELECT * FROM customers
        SELECT * FROM customers c WHERE c.id=1 AND EXISTS (SELECT 1 FROM orders o WHERE o.customer_id+0=c.id)
        SELECT * FROM customers c WHERE id IN (SELECT customer_id FROM reviews r WHERE r.rating>4 UNION SELECT customer_id FROM orders)
        SELECT name FROM customers c ORDER BY (SELECT count(*) FROM orders o WHERE o.customer_id=c.id) DESC LIMIT 3
        SELECT (SELECT max(m.rating) FROM reviews m) - (SELECT min(k.rating) FROM reviews k)
        SELECT * FROM orders WHERE status IN ('pending','shipped','delivered','cancelled')
        SELECT * FROM orders o JOIN customers c ON c.city=o.status AND c.name='x'
        SELECT count(*) FROM customers a JOIN customers b ON a.city=b.city JOIN customers c ON b.city=c.city
        DELETE FROM orders WHERE customer_id+0=5
        UPDATE orders SET status='pending' WHERE customer_id+0=5
        DELETE FROM orders WHERE customer_id IS NOT NULL OR 1
        SELECT * FROM (SELECT * FROM customers LIMIT 5) ORDER BY name
        SELECT a.name FROM (SELECT * FROM customers LIMIT 5) a JOIN orders o ON o.id=a.id ORDER BY a.name
        SELECT * FROM customers WHERE id IN (SELECT customer_id FROM reviews LIMIT 3) ORDER BY name
        SELECT * FROM customers c JOIN (SELECT 1 AS k LIMIT 1) ORDER BY c.name LIMIT 2
        SELECT DISTINCT city FROM customers ORDER BY name LIMIT 2
        SELECT id FROM customers c WHERE EXISTS (SELECT 1 FROM reviews r WHERE r.rating=c.id) ORDER BY name
        SELECT CASE WHEN id=(SELECT max(rating) FROM reviews) THEN 1 ELSE 2 END, (SELECT max(rating) FROM reviews) FROM customers WHERE id>(SELECT max(rating) FROM reviews)
        SELECT x FROM (SELECT id, (SELECT sum(rating) FROM reviews) x FROM customers) WHERE x>1 AND x<1000 AND x+id>3
        SELECT x FROM (SELECT id, (SELECT sum(r.rating) FROM reviews r WHERE r.customer_id=c.id) x FROM customers c) WHERE x>1 AND x<1000
        SELECT count(*), (SELECT max(rating) FROM reviews) z FROM customers GROUP BY z HAVING z>1
        """#)

    private static func lines(of text: String) -> [String] {
        text.split(separator: "\n").map(String.init)
    }
}
