-- E-commerce clickstream: schema
-- Run first. Creates the database, the raw events table, the daily rollup table
-- and the materialized view that keeps the rollup current on every insert.
-- Plain MergeTree engines: ClickHouse Cloud turns them into SharedMergeTree.

CREATE DATABASE IF NOT EXISTS demo_ecommerce_clickstream;

-- ---------------------------------------------------------------------------
-- events: one row per clickstream event (view, add_to_cart, purchase).
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS demo_ecommerce_clickstream.events
(
    -- Event timestamps are stored in UTC. Delta stores the small gaps between
    -- neighbouring timestamps (rows are time-sorted inside each day and product),
    -- and ZSTD compresses those gaps far better than the raw 4-byte values.
    event_time  DateTime('UTC') CODEC(Delta, ZSTD(1)),

    -- Every repeated string is LowCardinality: each part stores a small
    -- dictionary of distinct values plus a 1-2 byte index per row, and
    -- filters and GROUP BY run on the index instead of comparing strings.
    -- Rule of thumb: use it below ~10,000 distinct values per column.
    event_type  LowCardinality(String),   -- view | add_to_cart | purchase
    page        LowCardinality(String),   -- page type the event fired on
    category    LowCardinality(String),   -- 20 categories
    country     LowCardinality(String),   -- 15 ISO country codes
    device      LowCardinality(String),   -- mobile | desktop | tablet

    -- IDs are integers, not strings: 4-8 bytes per row, fast to hash and join.
    user_id     UInt32,
    session_id  UInt64,
    product_id  UInt32,

    -- Money as Decimal, not Float: sums of prices stay exact.
    price       Decimal(10, 2)
)
ENGINE = MergeTree
-- Monthly partitions are for data lifecycle (drop or move a whole month with
-- one command), not for speed: the ORDER BY key already prunes by date.
-- Months keep the partition count low; daily partitions would create too many parts.
PARTITION BY toYYYYMM(event_time)
-- The sort key follows the dashboard's filters, most selective prefix first:
--   1. toDate(event_time): every dashboard tile has a date range, so the
--      first key column lets ClickHouse skip every granule outside it.
--   2. product_id: within a day, a single product's rows sit together, so a
--      product drill-down reads a few granules per day instead of the whole day.
--   3. event_time: keeps rows time-ordered inside each (day, product), which
--      is what makes the Delta codec on event_time pay off.
ORDER BY (toDate(event_time), product_id, event_time);

-- ---------------------------------------------------------------------------
-- daily_product_stats: one row per day, country and product.
-- This is the table the product dashboard reads. Its size grows with
-- days x countries x products, not with traffic: 10x more events next year
-- adds almost no rows here.
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS demo_ecommerce_clickstream.daily_product_stats
(
    day           Date,
    country       LowCardinality(String),
    category      LowCardinality(String),
    product_id    UInt32,
    views         UInt64,
    add_to_carts  UInt64,
    purchases     UInt64,
    revenue       Decimal(18, 2)
)
-- SummingMergeTree adds up the numeric columns of rows that share the same
-- ORDER BY key when parts merge in the background. Merges happen eventually,
-- so queries must still use sum(...) and GROUP BY (see queries.sql).
ENGINE = SummingMergeTree
PARTITION BY toYYYYMM(day)
-- day first for date-range pruning, then country for per-country tiles.
-- category is in the key because each product has exactly one category:
-- it does not change the grouping, and it lets category filters prune too.
ORDER BY (day, country, category, product_id);

-- ---------------------------------------------------------------------------
-- daily_product_stats_mv: runs on every INSERT into events and writes the
-- aggregated block into daily_product_stats. No batch job, no extra pipeline.
-- It only sees rows inserted after it exists, so it is created before the
-- data load. To backfill existing data, run its SELECT as an INSERT INTO
-- daily_product_stats once.
-- ---------------------------------------------------------------------------
CREATE MATERIALIZED VIEW IF NOT EXISTS demo_ecommerce_clickstream.daily_product_stats_mv
TO demo_ecommerce_clickstream.daily_product_stats
AS SELECT
    toDate(event_time)                   AS day,
    country,
    category,
    product_id,
    countIf(event_type = 'view')         AS views,
    countIf(event_type = 'add_to_cart')  AS add_to_carts,
    countIf(event_type = 'purchase')     AS purchases,
    sumIf(price, event_type = 'purchase') AS revenue
FROM demo_ecommerce_clickstream.events
GROUP BY day, country, category, product_id;
