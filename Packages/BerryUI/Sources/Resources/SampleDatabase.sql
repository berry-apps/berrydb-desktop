-- The sample database that "Open Sample Database" builds: one year of a small,
-- fictional store, from its suppliers and products to orders, parcels,
-- payments and reviews.
--
-- SampleDatabase.swift runs this script once, in a single transaction, with
-- foreign keys enforced. Every value is a fixed literal or is computed from
-- row numbers, never from random() or the current time, so each build
-- produces the same rows. People, suppliers and street addresses are
-- invented, and every email address uses the reserved domains example.com
-- and example.org (RFC 2606).
--
-- The data is a snapshot taken on 2026-12-17: nothing is dated later. Times
-- are in UTC, and amounts are in US dollars.

CREATE TABLE customers (
    id          INTEGER PRIMARY KEY,
    name        TEXT NOT NULL,
    email       TEXT NOT NULL UNIQUE,
    city        TEXT NOT NULL,
    created_at  TEXT NOT NULL
);

CREATE TABLE addresses (
    id           INTEGER PRIMARY KEY,
    customer_id  INTEGER NOT NULL REFERENCES customers (id) ON DELETE CASCADE,
    street       TEXT NOT NULL,
    postal_code  TEXT NOT NULL,
    city         TEXT NOT NULL,
    country      TEXT NOT NULL
);

-- A category without a parent is a top-level one.
CREATE TABLE categories (
    id         INTEGER PRIMARY KEY,
    parent_id  INTEGER REFERENCES categories (id) ON DELETE SET NULL,
    name       TEXT NOT NULL UNIQUE
);

CREATE TABLE suppliers (
    id       INTEGER PRIMARY KEY,
    name     TEXT NOT NULL UNIQUE,
    email    TEXT NOT NULL,
    country  TEXT NOT NULL
);

CREATE TABLE products (
    id           INTEGER PRIMARY KEY,
    name         TEXT NOT NULL UNIQUE,
    category_id  INTEGER NOT NULL REFERENCES categories (id),
    price        REAL NOT NULL CHECK (price > 0)
);

-- Who can deliver a product to the store, and at what price.
CREATE TABLE product_suppliers (
    product_id      INTEGER NOT NULL REFERENCES products (id) ON DELETE CASCADE,
    supplier_id     INTEGER NOT NULL REFERENCES suppliers (id) ON DELETE CASCADE,
    unit_cost       REAL NOT NULL CHECK (unit_cost > 0),
    lead_time_days  INTEGER NOT NULL CHECK (lead_time_days > 0),
    PRIMARY KEY (product_id, supplier_id)
);

-- An order stays pending until everything in it has been sent. Without a
-- billing address, the invoice goes to the shipping address.
CREATE TABLE orders (
    id                   INTEGER PRIMARY KEY,
    customer_id          INTEGER NOT NULL REFERENCES customers (id),
    shipping_address_id  INTEGER NOT NULL REFERENCES addresses (id),
    billing_address_id   INTEGER REFERENCES addresses (id),
    status               TEXT NOT NULL
                         CHECK (status IN ('pending', 'shipped', 'delivered', 'cancelled')),
    ordered_at           TEXT NOT NULL
);

CREATE TABLE order_items (
    id          INTEGER PRIMARY KEY,
    order_id    INTEGER NOT NULL REFERENCES orders (id) ON DELETE CASCADE,
    product_id  INTEGER NOT NULL REFERENCES products (id),
    quantity    INTEGER NOT NULL CHECK (quantity > 0),
    unit_price  REAL NOT NULL CHECK (unit_price > 0),
    UNIQUE (order_id, product_id)
);

-- One parcel. An order can be sent in more than one.
CREATE TABLE shipments (
    id             INTEGER PRIMARY KEY,
    order_id       INTEGER NOT NULL REFERENCES orders (id) ON DELETE CASCADE,
    tracking_code  TEXT NOT NULL UNIQUE,
    shipped_at     TEXT NOT NULL,
    delivered_at   TEXT CHECK (delivered_at > shipped_at)
);

CREATE TABLE shipment_items (
    id           INTEGER PRIMARY KEY,
    shipment_id  INTEGER NOT NULL REFERENCES shipments (id) ON DELETE CASCADE,
    order_id     INTEGER NOT NULL,
    product_id   INTEGER NOT NULL,
    quantity     INTEGER NOT NULL CHECK (quantity > 0),
    UNIQUE (shipment_id, product_id),
    FOREIGN KEY (order_id, product_id) REFERENCES order_items (order_id, product_id)
);

-- At most one payment per order, for its full amount. An order that has not
-- been paid has no row here.
CREATE TABLE payments (
    id           INTEGER PRIMARY KEY,
    order_id     INTEGER NOT NULL UNIQUE REFERENCES orders (id) ON DELETE CASCADE,
    method       TEXT NOT NULL CHECK (method IN ('card', 'bank transfer', 'gift card')),
    amount       REAL NOT NULL CHECK (amount > 0),
    paid_at      TEXT NOT NULL,
    refunded_at  TEXT CHECK (refunded_at > paid_at)
);

-- A review outlives the account of the customer who wrote it.
CREATE TABLE reviews (
    id           INTEGER PRIMARY KEY,
    product_id   INTEGER NOT NULL REFERENCES products (id) ON DELETE CASCADE,
    customer_id  INTEGER REFERENCES customers (id) ON DELETE SET NULL,
    rating       INTEGER NOT NULL CHECK (rating BETWEEN 1 AND 5),
    body         TEXT NOT NULL,
    created_at   TEXT NOT NULL
);

-- SQLite does not index the referencing columns of a foreign key by itself
-- (https://www.sqlite.org/foreignkeys.html, section 3).
CREATE INDEX addresses_customer_id ON addresses (customer_id);
CREATE INDEX categories_parent_id ON categories (parent_id);
CREATE INDEX products_category_id ON products (category_id);
CREATE INDEX product_suppliers_supplier_id ON product_suppliers (supplier_id);
CREATE INDEX orders_customer_id ON orders (customer_id);
CREATE INDEX orders_shipping_address_id ON orders (shipping_address_id);
CREATE INDEX orders_billing_address_id ON orders (billing_address_id);
CREATE INDEX orders_status_ordered_at ON orders (status, ordered_at);
CREATE INDEX order_items_product_id ON order_items (product_id);
CREATE INDEX shipments_order_id ON shipments (order_id);
CREATE INDEX shipment_items_order_id_product_id ON shipment_items (order_id, product_id);
CREATE INDEX reviews_product_id ON reviews (product_id);
CREATE INDEX reviews_customer_id ON reviews (customer_id);

-- Revenue per product, counting delivered orders only.
CREATE VIEW product_revenue AS
SELECT
    p.id                                AS product_id,
    p.name                              AS product,
    c.name                              AS category,
    SUM(oi.quantity)                    AS units_sold,
    ROUND(SUM(oi.quantity * oi.unit_price), 2) AS revenue
FROM products p
JOIN categories c ON c.id = p.category_id
JOIN order_items oi ON oi.product_id = p.id
JOIN orders o ON o.id = oi.order_id
WHERE o.status = 'delivered'
GROUP BY p.id, p.name, c.name;

INSERT INTO categories (id, parent_id, name) VALUES
    (1,  NULL, 'Home'),
    (2,  NULL, 'Office'),
    (3,  NULL, 'Outdoors'),
    (4,  NULL, 'Books'),
    (5,  1,    'Kitchen'),
    (6,  1,    'Decor'),
    (7,  2,    'Stationery'),
    (8,  2,    'Desk Accessories'),
    (9,  3,    'Garden'),
    (10, 3,    'Camping'),
    (11, 4,    'Fiction'),
    (12, 4,    'Nonfiction');

INSERT INTO products (id, name, category_id, price) VALUES
    (1,  'Juniper Desk Lamp',        8,  34.90),
    (2,  'Harbor Throw Blanket',     6,  48.00),
    (3,  'Pebble Wall Clock',        6,  27.50),
    (4,  'Lantern Scented Candle',   6,  12.75),
    (5,  'Copperleaf Kettle',        5,  59.00),
    (6,  'Saffron Chef Knife',       5,  72.40),
    (7,  'Maple Cutting Board',      5,  24.95),
    (8,  'Brightside Mug Set',       5,  19.80),
    (9,  'Inkwell Notebook',         7,   8.50),
    (10, 'Ridgeline Desk Organizer', 8,  22.00),
    (11, 'Quillstone Pen Pack',      7,   6.25),
    (12, 'Walnut Monitor Stand',     8,  45.60),
    (13, 'Fernhill Trowel',          9,  14.30),
    (14, 'Meadow Seed Collection',   9,   9.90),
    (15, 'Brookside Watering Can',   9,  21.45),
    (16, 'Thistle Pruning Shears',   9,  26.80),
    (17, 'Summit Daypack',           10, 64.00),
    (18, 'Trailmark Water Bottle',   10, 17.20),
    (19, 'Cinder Camp Stove',        10, 89.99),
    (20, 'Driftwood Hammock',        10, 54.50),
    (21, 'The Quiet Orchard',        11, 15.99),
    (22, 'Maps of Nowhere',          11, 18.40),
    (23, 'A Field Guide to Clouds',  12, 23.00),
    (24, 'Recipes from the Pantry',  12, 29.95);

INSERT INTO suppliers (id, name, email, country) VALUES
    (1, 'Alderbank Homeware',        'orders@alderbank.example.org',   'United Kingdom'),
    (2, 'Vasco & Filhos Ceramics',   'export@vascofilhos.example.org', 'Portugal'),
    (3, 'Kitayama Cutlery Works',    'sales@kitayama.example.org',     'Japan'),
    (4, 'Lindqvist Paper Mill',      'order@lindqvist.example.org',    'Sweden'),
    (5, 'Hofkamp Garden Supply',     'trade@hofkamp.example.org',      'Netherlands'),
    (6, 'Tallowpine Outfitters',     'sales@tallowpine.example.org',   'Canada'),
    (7, 'Marlowe Lane Books',        'trade@marlowelane.example.org',  'Ireland'),
    (8, 'Thornquist Joinery',        'office@thornquist.example.org',  'United States');

INSERT INTO product_suppliers (product_id, supplier_id, unit_cost, lead_time_days) VALUES
    (1, 1, 17.40, 12), (1, 8, 18.95, 7),
    (2, 1, 23.50, 14),
    (3, 1, 12.80, 12), (3, 8, 13.60, 9),
    (4, 1, 4.90, 10),
    (5, 1, 28.75, 12), (5, 2, 26.40, 18), (5, 3, 31.20, 25),
    (6, 3, 36.90, 25),
    (7, 8, 11.30, 7), (7, 6, 12.10, 10),
    (8, 2, 8.60, 18), (8, 1, 9.75, 12),
    (9, 4, 3.10, 9),
    (10, 8, 10.20, 7),
    (11, 4, 2.35, 9),
    (12, 8, 21.80, 14),
    (13, 5, 6.15, 6), (13, 1, 6.90, 12),
    (14, 5, 3.70, 5),
    (15, 5, 9.40, 6), (15, 2, 10.85, 18),
    (16, 5, 12.60, 6), (16, 3, 14.90, 25),
    (17, 6, 31.00, 15),
    (18, 6, 7.25, 10),
    (19, 6, 46.50, 15),
    (20, 6, 25.90, 15), (20, 5, 27.30, 11),
    (21, 7, 7.20, 4),
    (22, 7, 8.30, 4),
    (23, 7, 10.35, 4),
    (24, 7, 13.50, 4);

INSERT INTO customers (id, name, email, city, created_at) VALUES
    (1,  'Amelia Hartley',    'amelia.hartley@example.com',      'Bristol',      '2025-10-01 16:54:00'),
    (2,  'Mateo Arrieta',     'mateo.arrieta@example.com',       'Valencia',     '2025-10-29 15:28:00'),
    (3,  'Ingrid Solheim',    'ingrid.solheim@example.com',      'Bergen',       '2025-11-22 17:12:00'),
    (4,  'Haruto Ishimori',   'haruto.ishimori@example.com',     'Kyoto',        '2025-12-16 16:30:00'),
    (5,  'Chloé Marchand',    'chloe.marchand@example.com',      'Lyon',         '2025-12-19 20:11:00'),
    (6,  'Daniel Okonjo',     'daniel.okonjo@example.com',       'Lagos',        '2025-12-21 12:09:00'),
    (7,  'Sofia Lindgren',    'sofia.lindgren@example.com',      'Gothenburg',   '2025-12-23 20:56:00'),
    (8,  'Lucas Brandão',     'lucas.brandao@example.com',       'Curitiba',     '2025-12-26 08:38:00'),
    (9,  'Hannah Reuter',     'hannah.reuter@example.com',       'Hamburg',      '2025-12-29 15:41:00'),
    (10, 'Priya Venkatesan',  'priya.venkatesan@example.com',    'Bengaluru',    '2026-01-01 18:10:00'),
    (11, 'Thomas Hadley',     'thomas.hadley@example.com',       'Portland',     '2026-01-03 09:03:00'),
    (12, 'Marta Zielonka',    'marta.zielonka@example.com',      'Kraków',       '2026-01-12 11:38:00'),
    (13, 'Yassine Berrahou',  'yassine.berrahou@example.com',    'Rabat',        '2026-01-23 15:20:00'),
    (14, 'Grace Pemberton',   'grace.pemberton@example.com',     'Halifax',      '2026-02-14 21:12:00'),
    (15, 'Chiara Montorsi',   'chiara.montorsi@example.com',     'Bologna',      '2026-02-23 18:18:00'),
    (16, 'Noah Bergström',    'noah.bergstrom@example.com',      'Uppsala',      '2026-03-03 18:05:00'),
    (17, 'Aisha Rahimi',      'aisha.rahimi@example.com',        'Leeds',        '2026-03-12 12:26:00'),
    (18, 'Pieter de Vos',     'pieter.de.vos@example.com',       'Utrecht',      '2026-03-27 21:05:00'),
    (19, 'Camila Arancibia',  'camila.arancibia@example.com',    'Valparaíso',   '2026-04-09 13:48:00'),
    (20, 'Oliver Brandt',     'oliver.brandt@example.com',       'Leipzig',      '2026-04-21 12:01:00'),
    (21, 'Mei Ling Tan',      'mei.ling.tan@example.com',        'Singapore',    '2026-05-29 20:06:00'),
    (22, 'Marcus Ellison',    'marcus.ellison@example.com',      'Atlanta',      '2026-06-14 21:18:00'),
    (23, 'Lotte Verhaeghe',   'lotte.verhaeghe@example.com',     'Ghent',        '2026-07-01 08:54:00'),
    (24, 'Diego Arreola',     'diego.arreola@example.com',       'Guadalajara',  '2026-07-23 11:13:00'),
    (25, 'Freya Nørgaard',    'freya.norgaard@example.com',      'Aarhus',       '2026-08-16 08:30:00'),
    (26, 'Arjun Kulkarni',    'arjun.kulkarni@example.com',      'Pune',         '2026-08-18 19:25:00'),
    (27, 'Eilidh Murray',     'eilidh.murray@example.com',       'Edinburgh',    '2026-08-20 17:40:00'),
    (28, 'Nikos Vlahakis',    'nikos.vlahakis@example.com',      'Thessaloniki', '2026-08-22 18:17:00'),
    (29, 'Julia Moser',       'julia.moser@example.com',         'Graz',         '2026-08-25 12:21:00'),
    (30, 'Ethan Caldwell',    'ethan.caldwell@example.com',      'Denver',       '2026-08-27 14:48:00'),
    (31, 'Minseo Han',        'minseo.han@example.com',          'Busan',        '2026-09-07 10:15:00'),
    (32, 'Beatriz Quintela',  'beatriz.quintela@example.com',    'Porto',        '2026-09-17 08:03:00'),
    (33, 'Cian Moynihan',     'cian.moynihan@example.com',       'Galway',       '2026-09-26 15:11:00'),
    (34, 'Zeynep Aksoy',      'zeynep.aksoy@example.com',        'Izmir',        '2026-10-06 11:28:00'),
    (35, 'Charlotte Reeves',  'charlotte.reeves@example.com',    'Melbourne',    '2026-10-16 19:49:00'),
    (36, 'Vojtěch Hrubý',     'vojtech.hruby@example.com',       'Brno',         '2026-11-11 18:24:00'),
    (37, 'Naomi Fletcher',    'naomi.fletcher@example.com',      'Wellington',   '2026-11-18 14:13:00'),
    (38, 'Antoine Mercier',   'antoine.mercier@example.com',     'Montreal',     '2026-11-25 21:51:00'),
    (39, 'Margaux Delorme',   'margaux.delorme@example.com',     'Marseille',    '2026-12-04 08:13:00'),
    (40, 'Jonas Keller',      'jonas.keller@example.com',        'Zurich',       '2026-12-12 21:38:00');

-- Addresses 1 to 40 are the customers' homes, under the same number. The rest
-- are second addresses, where some customers work.
INSERT INTO addresses (id, customer_id, street, postal_code, city, country) VALUES
    (1,  1,  '27 Orchard Road', 'BS6 5QN', 'Bristol', 'United Kingdom'),
    (2,  2,  'Calle del Olivo 14', '46003', 'Valencia', 'Spain'),
    (3,  3,  'Fjellveien 82', '5019', 'Bergen', 'Norway'),
    (4,  4,  '18-4 Sakura-cho', '604-8152', 'Kyoto', 'Japan'),
    (5,  5,  '36 rue des Tilleuls', '69003', 'Lyon', 'France'),
    (6,  6,  '9 Palm Grove Close', '101233', 'Lagos', 'Nigeria'),
    (7,  7,  'Björkgatan 21', '413 05', 'Gothenburg', 'Sweden'),
    (8,  8,  'Rua das Araucárias 415', '80420-120', 'Curitiba', 'Brazil'),
    (9,  9,  'Lindenallee 58', '20259', 'Hamburg', 'Germany'),
    (10, 10, '112 Temple Tree Road', '560038', 'Bengaluru', 'India'),
    (11, 11, '2418 Alder Street', '97214', 'Portland', 'United States'),
    (12, 12, 'ul. Lipowa 17', '30-702', 'Kraków', 'Poland'),
    (13, 13, '25 rue des Orangers', '10020', 'Rabat', 'Morocco'),
    (14, 14, '640 Birch Lane', 'B3H 2K5', 'Halifax', 'Canada'),
    (15, 15, 'Via dei Platani 9', '40126', 'Bologna', 'Italy'),
    (16, 16, 'Kungsängsgatan 44', '753 22', 'Uppsala', 'Sweden'),
    (17, 17, '5 Willow Terrace', 'LS6 3HN', 'Leeds', 'United Kingdom'),
    (18, 18, 'Kastanjelaan 73', '3581 BE', 'Utrecht', 'Netherlands'),
    (19, 19, 'Pasaje Los Aromos 230', '2340000', 'Valparaíso', 'Chile'),
    (20, 20, 'Ahornweg 12', '04109', 'Leipzig', 'Germany'),
    (21, 21, '31 Jasmine Walk', '438912', 'Singapore', 'Singapore'),
    (22, 22, '1875 Magnolia Avenue', '30307', 'Atlanta', 'United States'),
    (23, 23, 'Kerkstraat 28', '9000', 'Ghent', 'Belgium'),
    (24, 24, 'Calle Jacarandas 506', '44160', 'Guadalajara', 'Mexico'),
    (25, 25, 'Skovvejen 39', '8000', 'Aarhus', 'Denmark'),
    (26, 26, '7 Lotus Garden Lane', '411004', 'Pune', 'India'),
    (27, 27, '62 Rowan Crescent', 'EH9 1QS', 'Edinburgh', 'United Kingdom'),
    (28, 28, 'Odos Elaion 15', '546 22', 'Thessaloniki', 'Greece'),
    (29, 29, 'Rosengasse 6', '8010', 'Graz', 'Austria'),
    (30, 30, '930 Juniper Court', '80205', 'Denver', 'United States'),
    (31, 31, '24 Dongbaek-gil', '48094', 'Busan', 'South Korea'),
    (32, 32, 'Rua das Camélias 87', '4150-164', 'Porto', 'Portugal'),
    (33, 33, '3 Hawthorn Drive', 'H91 X4T2', 'Galway', 'Ireland'),
    (34, 34, 'Zeytin Sokak 19', '35220', 'Izmir', 'Turkey'),
    (35, 35, '148 Wattle Street', '3065', 'Melbourne', 'Australia'),
    (36, 36, 'Lipová 33', '602 00', 'Brno', 'Czechia'),
    (37, 37, '51 Rata Street', '6012', 'Wellington', 'New Zealand'),
    (38, 38, '2205 rue des Érables', 'H2K 3V4', 'Montreal', 'Canada'),
    (39, 39, '11 avenue des Pins', '13008', 'Marseille', 'France'),
    (40, 40, 'Buchenweg 45', '8004', 'Zurich', 'Switzerland'),
    (41, 1,  'Unit 4, 90 Harbour Walk', 'BS1 6TE', 'Bristol', 'United Kingdom'),
    (42, 4,  '2-15 Minamihama', '530-0011', 'Osaka', 'Japan'),
    (43, 7,  'Hamngatan 8', '411 14', 'Gothenburg', 'Sweden'),
    (44, 9,  'Speicherhof 3', '20457', 'Hamburg', 'Germany'),
    (45, 11, '700 Foundry Row, Suite 210', '97209', 'Portland', 'United States'),
    (46, 14, '88 Wharf Street', 'B3J 1P8', 'Halifax', 'Canada'),
    (47, 18, 'Molenkade 126', '1019 AA', 'Amsterdam', 'Netherlands'),
    (48, 22, '415 Mill Yard, Floor 3', '30312', 'Atlanta', 'United States'),
    (49, 27, '17 Foundry Lane', 'G3 8HB', 'Glasgow', 'United Kingdom'),
    (50, 35, '26 Woolstore Road', '3220', 'Geelong', 'Australia');

-- 120 orders over a year, further apart at first and closer together towards
-- the end. The store gains customers as it grows: the first orders come from
-- customers 1 to 14, the last ones from customers 1 to 37. The remainder by
-- the prime 107 scatters them, so that some customers order often and some
-- never. An even-numbered order of a customer with a second address is sent
-- there and billed to the home address.
WITH RECURSIVE
    n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 120),
    picked(i, customer_id) AS (
        SELECT i, 1 + ((i * 27 + i * i * 4) % 107) % min(14 + i / 4, 37) FROM n
    )
INSERT INTO orders (id, customer_id, shipping_address_id, billing_address_id, status, ordered_at)
SELECT
    p.i,
    p.customer_id,
    COALESCE(second.id, p.customer_id),
    CASE WHEN second.id IS NOT NULL THEN p.customer_id END,
    CASE
        WHEN p.i IN (12, 31, 44, 58, 73, 90, 99, 106) THEN 'cancelled'
        WHEN p.i >= 115 THEN 'pending'
        WHEN p.i >= 110 THEN 'shipped'
        ELSE 'delivered'
    END,
    datetime(
        '2025-12-19 07:00:00',
        '+' || (p.i * 5 - p.i * p.i / 60) || ' days',
        '+' || ((p.i * p.i * 11 + p.i * 217) % 900) || ' minutes'
    )
FROM picked p
LEFT JOIN addresses second
    ON second.customer_id = p.customer_id AND second.id > 40 AND p.i % 2 = 0
ORDER BY p.i;

-- One to four lines per order (1 + order id % 4). The products of an order
-- are 11 apart, counted modulo 24: 11 and 24 share no factor, so the four
-- lines of an order never repeat a product. Nobody buys two of a product that
-- costs more than 40 dollars. The unit price is the product's list price.
WITH RECURSIVE lines(order_id, line) AS (
    SELECT id, 1 FROM orders
    UNION ALL
    SELECT order_id, line + 1 FROM lines WHERE line < 1 + (order_id % 4)
)
INSERT INTO order_items (order_id, product_id, quantity, unit_price)
SELECT
    l.order_id,
    p.id,
    CASE WHEN p.price > 40 THEN 1 ELSE 1 + (l.order_id * l.order_id + l.line * 5) % 7 % 3 END,
    p.price
FROM lines l
JOIN products p ON p.id = 1 + ((l.order_id * 4 + l.order_id * l.order_id) % 113 + l.line * 11) % 24
ORDER BY l.order_id, l.line;

-- A bank transfer takes a day or two to arrive, the other methods minutes.
-- Orders 31 and 73 were cancelled because no payment came, and order 118 is
-- still waiting for one. The other cancelled orders were refunded.
WITH totals(order_id, status, ordered_at, amount, method) AS (
    SELECT
        o.id,
        o.status,
        o.ordered_at,
        ROUND(SUM(oi.quantity * oi.unit_price), 2),
        CASE (o.id * 7 + o.id / 3) % 10
            WHEN 2 THEN 'bank transfer'
            WHEN 6 THEN 'bank transfer'
            WHEN 9 THEN 'gift card'
            ELSE 'card'
        END
    FROM orders o
    JOIN order_items oi ON oi.order_id = o.id
    WHERE o.id NOT IN (31, 73, 118)
    GROUP BY o.id
),
paid(order_id, status, method, amount, paid_at) AS (
    SELECT
        order_id,
        status,
        method,
        amount,
        datetime(
            ordered_at,
            '+' || CASE method
                WHEN 'bank transfer' THEN 1100 + (order_id * 131) % 1300
                ELSE 1 + order_id % 4
            END || ' minutes'
        )
    FROM totals
)
INSERT INTO payments (order_id, method, amount, paid_at, refunded_at)
SELECT
    order_id,
    method,
    amount,
    paid_at,
    CASE status
        WHEN 'cancelled' THEN datetime(paid_at, '+' || (1500 + (order_id * 97) % 2000) || ' minutes')
    END
FROM paid
ORDER BY order_id;

-- Parcels leave one to three days after the payment and travel for two to
-- eight days. Five orders went out in two parcels, the second one four days
-- later. Of order 111 only the first has arrived. Order 115 is partly
-- shipped: its first parcel is on the way, and the rest has not been sent.
WITH
    parcels(order_id, part) AS (
        SELECT id, 1 FROM orders WHERE status IN ('shipped', 'delivered') OR id = 115
        UNION ALL
        SELECT id, 2 FROM orders WHERE id IN (23, 47, 66, 91, 111)
    ),
    sent(order_id, part, status, shipped_at) AS (
        SELECT
            o.id,
            parcels.part,
            o.status,
            datetime(
                date(payments.paid_at),
                '+' || (1 + (o.id * 5) % 3 + (parcels.part - 1) * 4) || ' days',
                '+' || (480 + (o.id * 83 + parcels.part * 47) % 540) || ' minutes'
            )
        FROM parcels
        JOIN orders o ON o.id = parcels.order_id
        JOIN payments ON payments.order_id = o.id
    )
INSERT INTO shipments (order_id, tracking_code, shipped_at, delivered_at)
SELECT
    order_id,
    printf('PX%07d', (order_id * 2 + part) * 7368787 % 9999991),
    shipped_at,
    CASE WHEN status = 'delivered' OR (order_id = 111 AND part = 1) THEN
        datetime(
            date(shipped_at),
            '+' || (2 + (order_id * order_id) % 7) || ' days',
            '+' || (510 + (order_id * 59 + part * 31) % 600) || ' minutes'
        )
    END
FROM sent
ORDER BY shipped_at, order_id;

-- A parcel holds its whole order. In an order that was split, the first
-- parcel holds the first two lines and the second parcel the others.
WITH
    parcels(shipment_id, order_id, is_first, is_split) AS (
        SELECT
            s.id,
            s.order_id,
            ROW_NUMBER() OVER (PARTITION BY s.order_id ORDER BY s.shipped_at) = 1,
            o.status = 'pending' OR COUNT(*) OVER (PARTITION BY s.order_id) > 1
        FROM shipments s
        JOIN orders o ON o.id = s.order_id
    ),
    lines(order_id, product_id, quantity, line) AS (
        SELECT
            order_id, product_id, quantity,
            ROW_NUMBER() OVER (PARTITION BY order_id ORDER BY id)
        FROM order_items
    )
INSERT INTO shipment_items (shipment_id, order_id, product_id, quantity)
SELECT p.shipment_id, l.order_id, l.product_id, l.quantity
FROM parcels p
JOIN lines l ON l.order_id = p.order_id
WHERE NOT p.is_split OR p.is_first = (l.line <= 2)
ORDER BY p.shipment_id, l.line;

-- A review with a customer comes from someone who had received the product by
-- then. The two without one were written from accounts that have been closed.
INSERT INTO reviews (id, product_id, customer_id, rating, body, created_at) VALUES
    (1, 4, 4, 5, 'Clean, light scent and it burned evenly to the bottom.', '2026-01-11 18:22:00'),
    (2, 2, 5, 4, 'Warm and heavier than it looks. One loose thread on arrival.', '2026-02-06 20:05:00'),
    (3, 22, 3, 5, 'Finished it in two evenings. The maps at the start of each chapter are lovely.', '2026-02-08 09:47:00'),
    (4, 1, 1, 4, 'Good warm light. I would have liked a longer cord.', '2026-02-27 17:31:00'),
    (5, 17, 11, 5, 'Carried it for a week in the mountains and the straps held up well.', '2026-04-02 12:14:00'),
    (6, 12, 14, 5, 'Solid walnut, and the monitor is finally at eye level.', '2026-04-09 08:53:00'),
    (7, 19, 17, 2, 'Boils water quickly, but the gas valve is stiff and hard to turn with gloves.', '2026-04-12 19:40:00'),
    (8, 6, 13, 5, 'Very sharp out of the box and well balanced.', '2026-04-19 11:26:00'),
    (9, 18, 6, 4, 'No leaks after a month of daily use. The lid takes some getting used to.', '2026-05-18 07:58:00'),
    (10, 21, 20, 3, 'Beautiful writing, but the middle part is slow.', '2026-05-24 21:10:00'),
    (11, 17, NULL, 3, 'The zip on the front pocket started to catch after a few weeks.', '2026-06-03 16:45:00'),
    (12, 24, 16, 5, 'The lentil soup alone is worth the price.', '2026-06-21 18:02:00'),
    (13, 13, 3, 4, 'Comfortable handle, and it cuts through clay soil.', '2026-06-23 10:37:00'),
    (14, 11, 7, 4, 'Smooth ink that dries fast. I would like a set with blue.', '2026-07-01 13:19:00'),
    (15, 5, 2, 5, 'Pours without dripping and looks good on the stove.', '2026-07-08 08:24:00'),
    (16, 23, 10, 5, 'Clear pictures, and small enough to take on a walk.', '2026-07-12 15:55:00'),
    (17, 16, 9, 5, 'Still sharp after a season of roses.', '2026-07-25 17:08:00'),
    (18, 3, 14, 2, 'Nice face, but the ticking is too loud for a bedroom.', '2026-08-04 22:16:00'),
    (19, 9, 12, 4, 'Thick paper, no bleed from a fountain pen.', '2026-08-09 09:33:00'),
    (20, 10, 23, 4, 'Fits a small desk and keeps the cables out of sight.', '2026-08-11 14:41:00'),
    (21, 8, 15, 1, 'Two of the four mugs arrived chipped.', '2026-08-14 12:07:00'),
    (22, 15, 3, 5, 'Good balance when full, and the spout does not clog.', '2026-08-30 08:49:00'),
    (23, 22, 25, 4, 'An unusual story. The ending stayed with me for days.', '2026-09-13 20:28:00'),
    (24, 10, 9, 3, 'Useful, though the drawers are smaller than in the pictures.', '2026-09-19 10:12:00'),
    (25, 5, 8, 4, 'Heats quickly. The handle gets warm on a gas stove.', '2026-09-24 07:36:00'),
    (26, 11, 29, 5, 'My favorite pens for long notes.', '2026-10-02 16:20:00'),
    (27, 21, 18, 5, 'I gave one copy away and bought another.', '2026-10-05 19:03:00'),
    (28, 8, 10, 5, 'Exactly the right size for morning coffee.', '2026-10-12 06:55:00'),
    (29, 2, 27, 5, 'Soft, and it still looks new after three washes.', '2026-10-31 18:44:00'),
    (30, 19, 14, 4, 'Steady flame, even in wind. Folds down smaller than expected.', '2026-11-01 13:27:00'),
    (31, 24, NULL, 4, 'Simple recipes with ingredients that are easy to find.', '2026-11-09 17:52:00'),
    (32, 6, 22, 4, 'Holds its edge well. It has to be dried right away.', '2026-11-21 12:30:00'),
    (33, 16, 26, 4, 'Clean cuts on thick branches. The lock is a little stiff.', '2026-11-23 09:15:00'),
    (34, 23, 5, 4, 'Well organized by height and season.', '2026-11-29 15:06:00'),
    (35, 20, 33, 5, 'Easy to hang and big enough for two.', '2026-12-08 11:48:00'),
    (36, 12, 34, 3, 'Good quality, but there is a small scratch on the top.', '2026-12-13 20:39:00');
