-- The sample database that "Open Sample Database" builds: a small, fictional
-- store with customers, products, orders and their line items.
--
-- SampleDatabase.swift runs this script once, in a single transaction, with
-- foreign keys enforced. Every value is derived from a fixed literal or a row
-- counter, never from random() or the current time, so each build produces
-- the same rows. Names are invented and every email address uses the
-- reserved example.com domain (RFC 2606).

CREATE TABLE customers (
    id          INTEGER PRIMARY KEY,
    name        TEXT NOT NULL,
    email       TEXT NOT NULL UNIQUE,
    city        TEXT NOT NULL,
    created_at  TEXT NOT NULL
);

CREATE TABLE products (
    id        INTEGER PRIMARY KEY,
    name      TEXT NOT NULL UNIQUE,
    category  TEXT NOT NULL,
    price     REAL NOT NULL CHECK (price > 0)
);

CREATE TABLE orders (
    id           INTEGER PRIMARY KEY,
    customer_id  INTEGER NOT NULL REFERENCES customers (id),
    status       TEXT NOT NULL
                 CHECK (status IN ('pending', 'shipped', 'delivered', 'cancelled')),
    ordered_at   TEXT NOT NULL
);

CREATE TABLE order_items (
    id          INTEGER PRIMARY KEY,
    order_id    INTEGER NOT NULL REFERENCES orders (id) ON DELETE CASCADE,
    product_id  INTEGER NOT NULL REFERENCES products (id),
    quantity    INTEGER NOT NULL CHECK (quantity > 0),
    unit_price  REAL NOT NULL CHECK (unit_price > 0),
    UNIQUE (order_id, product_id)
);

CREATE INDEX orders_customer_id ON orders (customer_id);
CREATE INDEX orders_status_ordered_at ON orders (status, ordered_at);
CREATE INDEX order_items_product_id ON order_items (product_id);

-- Revenue per product, counting delivered orders only.
CREATE VIEW product_revenue AS
SELECT
    p.id                                AS product_id,
    p.name                              AS product,
    p.category                          AS category,
    SUM(oi.quantity)                    AS units_sold,
    ROUND(SUM(oi.quantity * oi.unit_price), 2) AS revenue
FROM products p
JOIN order_items oi ON oi.product_id = p.id
JOIN orders o ON o.id = oi.order_id
WHERE o.status = 'delivered'
GROUP BY p.id, p.name, p.category;

INSERT INTO products (id, name, category, price) VALUES
    (1,  'Juniper Desk Lamp',        'Home',     34.90),
    (2,  'Harbor Throw Blanket',     'Home',     48.00),
    (3,  'Pebble Wall Clock',        'Home',     27.50),
    (4,  'Lantern Scented Candle',   'Home',     12.75),
    (5,  'Copperleaf Kettle',        'Kitchen',  59.00),
    (6,  'Saffron Chef Knife',       'Kitchen',  72.40),
    (7,  'Maple Cutting Board',      'Kitchen',  24.95),
    (8,  'Brightside Mug Set',       'Kitchen',  19.80),
    (9,  'Inkwell Notebook',         'Office',    8.50),
    (10, 'Ridgeline Desk Organizer', 'Office',   22.00),
    (11, 'Quillstone Pen Pack',      'Office',    6.25),
    (12, 'Northwind Monitor Stand',  'Office',   45.60),
    (13, 'Fernhill Trowel',          'Garden',   14.30),
    (14, 'Meadow Seed Collection',   'Garden',    9.90),
    (15, 'Brookside Watering Can',   'Garden',   21.45),
    (16, 'Thistle Pruning Shears',   'Garden',   26.80),
    (17, 'Summit Daypack',           'Outdoors', 64.00),
    (18, 'Trailmark Water Bottle',   'Outdoors', 17.20),
    (19, 'Cinder Camp Stove',        'Outdoors', 89.99),
    (20, 'Driftwood Hammock',        'Outdoors', 54.50),
    (21, 'The Quiet Orchard',        'Books',    15.99),
    (22, 'Maps of Nowhere',          'Books',    18.40),
    (23, 'A Field Guide to Clouds',  'Books',    23.00),
    (24, 'Recipes from the Pantry',  'Books',    29.95);

-- 40 customers: every pairing of 8 first names with 5 surnames. The 0-based
-- row number n picks first name n / 5 and surname n % 5, so each pair, and
-- each email address, occurs once.
WITH RECURSIVE
    n(i) AS (SELECT 0 UNION ALL SELECT i + 1 FROM n WHERE i < 39),
    first_names(k, name) AS (VALUES
        (0, 'Avery'), (1, 'Blake'), (2, 'Casey'), (3, 'Dana'),
        (4, 'Emery'), (5, 'Finley'), (6, 'Harper'), (7, 'Jordan')),
    surnames(k, name) AS (VALUES
        (0, 'Applewood'), (1, 'Brightwater'), (2, 'Cobblestone'),
        (3, 'Dunmore'), (4, 'Elderglen')),
    cities(k, name) AS (VALUES
        (0, 'Northport'), (1, 'Riverton'), (2, 'Lakeside'),
        (3, 'Hillcrest'), (4, 'Seabrook'), (5, 'Oakmont'))
INSERT INTO customers (id, name, email, city, created_at)
SELECT
    n.i + 1,
    f.name || ' ' || s.name,
    lower(f.name) || '.' || lower(s.name) || '@example.com',
    c.name,
    date('2025-01-01', '+' || (n.i * 4) || ' days')
FROM n
JOIN first_names f ON f.k = n.i / 5
JOIN surnames s ON s.k = n.i % 5
JOIN cities c ON c.k = n.i % 6
ORDER BY n.i;

-- 120 orders, one every three days from 2025-06-01. The most recent ones are
-- still pending or shipped; every eleventh earlier order was cancelled.
WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 120)
INSERT INTO orders (id, customer_id, status, ordered_at)
SELECT
    i,
    ((i * 7) % 40) + 1,
    CASE
        WHEN i > 112 THEN 'pending'
        WHEN i > 100 THEN 'shipped'
        WHEN i % 11 = 0 THEN 'cancelled'
        ELSE 'delivered'
    END,
    date('2025-06-01', '+' || ((i - 1) * 3) || ' days')
FROM n
ORDER BY i;

-- One to four line items per order (1 + order id % 4). Line k of order o
-- takes product ((o * 5 + k * 11) % 24) + 1: 11 and 24 share no factor, so
-- the four lines of an order never repeat a product. The unit price is the
-- product's list price.
WITH RECURSIVE lines(order_id, line) AS (
    SELECT id, 1 FROM orders
    UNION ALL
    SELECT order_id, line + 1 FROM lines WHERE line < 1 + (order_id % 4)
)
INSERT INTO order_items (order_id, product_id, quantity, unit_price)
SELECT
    l.order_id,
    p.id,
    1 + ((l.order_id + l.line * 3) % 3),
    p.price
FROM lines l
JOIN products p ON p.id = ((l.order_id * 5 + l.line * 11) % 24) + 1
ORDER BY l.order_id, l.line;
