-- examples/seed.sql
-- Demo data for the backup -> restore -> rollback cycle.
-- Creates a database "app" with an "app" schema: 10 users, 8 products, 16 orders.
--
-- Usage:
--   docker compose exec -T postgres psql -U postgres -d postgres < examples/seed.sql
--
-- Not re-runnable: it stops with an error if the database "app" already exists.

\set ON_ERROR_STOP on

CREATE DATABASE app;
\connect app

CREATE SCHEMA app;

-- Database-level setting, so db_settings.sql has something to capture and restore
ALTER DATABASE app SET search_path TO 'app', 'public';

CREATE TABLE app.users (
  id         integer PRIMARY KEY,
  name       text NOT NULL,
  email      text NOT NULL UNIQUE,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE app.products (
  id          integer PRIMARY KEY,
  name        text NOT NULL,
  price_cents integer NOT NULL CHECK (price_cents >= 0)
);

CREATE TABLE app.orders (
  id         integer PRIMARY KEY,
  user_id    integer NOT NULL REFERENCES app.users (id),
  product_id integer NOT NULL REFERENCES app.products (id),
  quantity   integer NOT NULL CHECK (quantity > 0),
  ordered_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX orders_user_id_idx    ON app.orders (user_id);
CREATE INDEX orders_product_id_idx ON app.orders (product_id);

INSERT INTO app.users (id, name, email) VALUES
  (1,  'Alice Martin',   'alice@example.com'),
  (2,  'Bob Chen',       'bob@example.com'),
  (3,  'Carla Gomez',    'carla@example.com'),
  (4,  'David Okafor',   'david@example.com'),
  (5,  'Elena Petrova',  'elena@example.com'),
  (6,  'Farid Haddad',   'farid@example.com'),
  (7,  'Grace Kim',      'grace@example.com'),
  (8,  'Hiro Tanaka',    'hiro@example.com'),
  (9,  'Isabel Duarte',  'isabel@example.com'),
  (10, 'Jonas Berg',     'jonas@example.com');

INSERT INTO app.products (id, name, price_cents) VALUES
  (1, 'Mechanical keyboard',  8900),
  (2, 'Wireless mouse',       3500),
  (3, 'USB-C hub',            4500),
  (4, '27" monitor',         21900),
  (5, 'Laptop stand',         2900),
  (6, 'Webcam',               5900),
  (7, 'Desk lamp',            3200),
  (8, 'Noise-cancelling headphones', 17900);

INSERT INTO app.orders (id, user_id, product_id, quantity, ordered_at) VALUES
  (1,  1,  1, 1, now() - interval '30 days'),
  (2,  1,  2, 1, now() - interval '30 days'),
  (3,  2,  4, 2, now() - interval '27 days'),
  (4,  3,  3, 1, now() - interval '25 days'),
  (5,  3,  5, 1, now() - interval '24 days'),
  (6,  4,  8, 1, now() - interval '21 days'),
  (7,  5,  6, 1, now() - interval '19 days'),
  (8,  5,  7, 2, now() - interval '18 days'),
  (9,  6,  2, 3, now() - interval '15 days'),
  (10, 7,  1, 1, now() - interval '12 days'),
  (11, 7,  4, 1, now() - interval '10 days'),
  (12, 8,  3, 2, now() - interval '8 days'),
  (13, 9,  8, 1, now() - interval '6 days'),
  (14, 9,  5, 1, now() - interval '4 days'),
  (15, 10, 6, 1, now() - interval '2 days'),
  (16, 10, 7, 1, now() - interval '1 day');
