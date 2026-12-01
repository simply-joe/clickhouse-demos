-- E-commerce clickstream: story queries
-- Run after schema.sql and data/generate.sql, one at a time, in order.
-- After each query, clickhouse client prints "Elapsed" and "Processed N rows":
-- the rows read are the point of Q2-Q4 and Q7-Q8.
-- "Last N days" means the N complete days before today (today is still filling up).

-- Q1. What we are working with.
-- Proves: 10M events, 60 days, a realistic funnel (most views never reach a cart).
SELECT
    formatReadableQuantity(count())          AS events,
    uniqExact(session_id)                    AS sessions,
    uniqExact(user_id)                       AS users,
    uniqExact(product_id)                    AS products,
    min(event_time)                          AS first_event,
    max(event_time)                          AS last_event,
    countIf(event_type = 'view')             AS views,
    countIf(event_type = 'add_to_cart')      AS add_to_carts,
    countIf(event_type = 'purchase')         AS purchases
FROM demo_ecommerce_clickstream.events;

-- Q2. Dashboard tile: daily funnel and revenue, last 30 days.
-- Proves: the date at the front of the ORDER BY key skips every granule
-- outside the range, so about half of the 10M rows are read, not all of them.
SELECT
    toDate(event_time)                    AS day,
    countIf(event_type = 'view')          AS views,
    countIf(event_type = 'add_to_cart')   AS add_to_carts,
    countIf(event_type = 'purchase')      AS purchases,
    sumIf(price, event_type = 'purchase') AS revenue
FROM demo_ecommerce_clickstream.events
WHERE toDate(event_time) >= today() - 30
  AND toDate(event_time) < today()
GROUP BY day
ORDER BY day;

-- Q3. Product drill-down: one product, last 30 days, by day.
-- 10321 is the best seller; any product_id from 10000 to 10999 works.
-- Proves: date + product_id in the key means ClickHouse reads only this
-- product's rows inside each day, a small fraction of the table.
SELECT
    toDate(event_time)                  AS day,
    countIf(event_type = 'view')        AS views,
    countIf(event_type = 'add_to_cart') AS add_to_carts,
    countIf(event_type = 'purchase')    AS purchases,
    round(100 * purchases / views, 2)   AS conversion_pct
FROM demo_ecommerce_clickstream.events
WHERE product_id = 10321
  AND toDate(event_time) >= today() - 30
  AND toDate(event_time) < today()
GROUP BY day
ORDER BY day;

-- Q4. Why Q3 is fast: ask ClickHouse which granules it reads.
-- Proves: "Min-Max" drops the parts older than 30 days, then "PrimaryKey"
-- keeps only the granules (8,192-row blocks) that can hold product 10321.
-- Granules shows selected/total; all of this happens before any data is read.
EXPLAIN indexes = 1
SELECT count()
FROM demo_ecommerce_clickstream.events
WHERE product_id = 10321
  AND toDate(event_time) >= today() - 30
  AND toDate(event_time) < today();

-- Q5. What LowCardinality buys: bytes on disk per column.
-- Proves: each of the five LowCardinality string columns costs under one byte
-- per row on disk. The biggest column is session_id: random 64-bit IDs do not
-- compress, which is also true of real session IDs.
SELECT
    name,
    type,
    formatReadableSize(data_compressed_bytes)   AS compressed,
    formatReadableSize(data_uncompressed_bytes) AS uncompressed,
    round(data_compressed_bytes / (SELECT count() FROM demo_ecommerce_clickstream.events), 3) AS bytes_per_row
FROM system.columns
WHERE database = 'demo_ecommerce_clickstream'
  AND table = 'events'
ORDER BY data_compressed_bytes DESC;

-- Q6. What the materialized view built during the load.
-- Proves: the daily rollup is an order of magnitude smaller than the raw
-- events, and it was filled by the INSERT itself, with no batch job.
SELECT
    table,
    formatReadableQuantity(sum(rows))              AS row_count,
    formatReadableSize(sum(data_compressed_bytes)) AS on_disk
FROM system.parts
WHERE database = 'demo_ecommerce_clickstream'
  AND active
GROUP BY table
ORDER BY sum(rows) DESC;

-- Q7. The dashboard question on the raw events.
-- Top 10 products by conversion rate (purchases / views) in each country,
-- last 7 days, products with at least 100 views (so 2 views and 1 purchase
-- cannot win). Returns 150 rows: 10 per country.
-- Proves: even on raw events this is fast, because the key reads only 7 days.
SELECT
    country,
    product_id,
    category,
    countIf(event_type = 'view')      AS views,
    countIf(event_type = 'purchase')  AS purchases,
    round(100 * purchases / views, 2) AS conversion_pct
FROM demo_ecommerce_clickstream.events
WHERE toDate(event_time) >= today() - 7
  AND toDate(event_time) < today()
GROUP BY country, category, product_id
HAVING views >= 100
ORDER BY country, conversion_pct DESC, views DESC, product_id
LIMIT 10 BY country;

-- Q8. The wow query: the same answer from the materialized view.
-- Proves: identical result to Q7, reading a fraction of the rows. The rollup
-- grows with days x countries x products, not with traffic, so this stays
-- this fast when the events table is 100x bigger.
-- sum() and GROUP BY are required: SummingMergeTree merges rows eventually.
SELECT
    country,
    product_id,
    category,
    sum(views)                        AS views,
    sum(purchases)                    AS purchases,
    round(100 * purchases / views, 2) AS conversion_pct
FROM demo_ecommerce_clickstream.daily_product_stats
WHERE day >= today() - 7
  AND day < today()
GROUP BY country, category, product_id
HAVING views >= 100
ORDER BY country, conversion_pct DESC, views DESC, product_id
LIMIT 10 BY country;
