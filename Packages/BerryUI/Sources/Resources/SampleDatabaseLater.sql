-- The second sample database: the store of SampleDatabase.sql one version of
-- its schema later. SampleDatabase.swift runs this script after that one, in
-- the same transaction, so the two files hold the same rows and differ only
-- in what follows: a new column, a column of another type, and an index that
-- is gone.

-- Customers can leave a phone number for the courier.
ALTER TABLE customers ADD COLUMN phone TEXT;

-- A rating can have half stars. SQLite cannot change the type of a column
-- (https://www.sqlite.org/lang_altertable.html), so the table is built again
-- and its rows are copied. No other table refers to it.
CREATE TABLE reviews_with_half_stars (
    id           INTEGER PRIMARY KEY,
    product_id   INTEGER NOT NULL REFERENCES products (id) ON DELETE CASCADE,
    customer_id  INTEGER REFERENCES customers (id) ON DELETE SET NULL,
    rating       REAL NOT NULL CHECK (rating BETWEEN 1 AND 5),
    body         TEXT NOT NULL,
    created_at   TEXT NOT NULL
);
INSERT INTO reviews_with_half_stars SELECT * FROM reviews;
DROP TABLE reviews;
ALTER TABLE reviews_with_half_stars RENAME TO reviews;
CREATE INDEX reviews_product_id ON reviews (product_id);
CREATE INDEX reviews_customer_id ON reviews (customer_id);

-- Few orders have a billing address of their own, and nothing looks them up
-- by it.
DROP INDEX orders_billing_address_id;
