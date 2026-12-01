-- E-commerce clickstream: synthetic data generator
--
-- Scale: the session count is the only setting. It is the first line of the
-- INSERT below (WITH <number> AS sessions). Events grow linearly with sessions:
--      2,450,000 sessions ->  10,017,027 events (default; about 5 s on a 4-vCPU VM)
--     24,500,000 sessions -> 100,173,977 events (about 45 s; see RESULTS.md, "Scaling")
-- Users grow with sessions (300,000 per 2.45M sessions). The catalogue (1,000
-- products), the 15 countries and the 60-day span stay fixed, so the daily
-- rollup never holds more than 61 days x 15 x 1,000 = 915,000 keys; the raw
-- events grow, the rollup does not.
-- The event count for a given session count is the same on every run.
--
-- Span:  the 60 days that end one hour before you run it, so "the last 7 days"
--        always has data. If the data gets old, rebuild: DROP DATABASE, then
--        schema.sql and this file. Running this file twice doubles every row.
-- Shape: deterministic. Every value comes from cityHash64 of the session
--        number, so each run produces the same sessions, products and funnels,
--        only shifted to the current date. No files, no downloads.
--
-- How the data is built:
--   session  -> user (the country belongs to the user), device, start time
--               (sessions arrive in time order and traffic grows toward
--               recent days)
--   session  -> 1-6 product interactions (1,000 products; a few best sellers
--               get most of the traffic, as in a real catalogue)
--   interaction -> funnel: view, then maybe add_to_cart, then maybe purchase.
--               Each product has its own cart and purchase rates, varied by
--               country, so conversion rates differ per product and market.
-- The materialized view from schema.sql fills daily_product_stats during this insert.

INSERT INTO demo_ecommerce_clickstream.events
    (event_time, event_type, page, category, country, device,
     user_id, session_id, product_id, price)
WITH
    2450000 AS sessions  -- SCALE: 2450000 = 10M events (default), 24500000 = 100M events
SELECT
    session_start + toIntervalSecond(step * 90 + step_jitter + stage * 25) AS event_time,
    ['view', 'add_to_cart', 'purchase'][stage + 1]                         AS event_type,
    if(stage = 2, '/checkout', view_page)                                  AS page,
    category,
    country,
    device,
    user_id,
    session_id,
    product_id,
    price
FROM
(
    WITH
        ['US', 'GB', 'DE', 'FR', 'CA', 'AU', 'BR', 'JP', 'NL', 'ES', 'IT', 'IN', 'MX', 'SE', 'PL'] AS countries,
        [30,   10,   9,    7,    6,    5,    5,    5,    4,    4,    4,    4,    3,    2,    2]    AS country_weights, -- percent
        ['electronics', 'phones', 'laptops', 'audio', 'home', 'kitchen', 'furniture', 'garden', 'fashion', 'shoes',
         'beauty', 'sports', 'outdoors', 'toys', 'books', 'grocery', 'pets', 'baby', 'automotive', 'office'] AS categories,
        [20,  80,   300,  15,  5,   5,   40,   5,   10,  25,  4,   8,   10,  5,   5,  2,  3,   5,   5,   2]   AS category_min_price,
        [900, 1200, 2500, 400, 300, 250, 1500, 300, 250, 220, 120, 400, 600, 150, 60, 40, 120, 300, 500, 200] AS category_max_price,
        pow(2, 64) AS hash_range,  -- cityHash64(...) / hash_range is a uniform number in [0, 1)
        toUInt32(round(sessions * 300000 / 2450000)) AS users  -- 300,000 users per 2.45M sessions
    SELECT
        number                                                      AS session_number,
        step,

        -- Session attributes
        cityHash64(session_number, 'session')                       AS session_id,
        toUInt32(1 + cityHash64(session_number, 'user') % users)    AS user_id,
        countries[arrayFirstIndex(w -> w > cityHash64(user_id, 'country') % 100, arrayCumSum(country_weights))] AS country,
        multiIf(cityHash64(session_number, 'device') % 100 < 55, 'mobile',
                cityHash64(session_number, 'device') % 100 < 93, 'desktop',
                'tablet')                                           AS device,
        -- Sessions arrive in time order, as in a real stream: session 0 starts 60 days
        -- before the end (one hour ago), the last one at the end. The power > 1 puts
        -- more sessions in recent days (traffic grows), plus up to a minute of jitter.
        now() - toIntervalSecond(3600
            + toUInt32(60 * 86400 * pow(1 - session_number / sessions, 1.15))
            + cityHash64(session_number, 'start') % 60)            AS session_start,
        toUInt32(cityHash64(session_number, step, 'jitter') % 60)   AS step_jitter,

        -- Product: popularity rank 0..999 with a long tail (rank 0 is the best seller),
        -- scattered over product IDs 10000..10999 so IDs do not reveal the rank.
        toUInt32(floor(1000 * pow(cityHash64(session_number, step, 'product') / hash_range, 2.5))) AS product_rank,
        toUInt32(10000 + (product_rank * 7919 + 321) % 1000)        AS product_id,
        1 + cityHash64(product_id, 'category') % 20                 AS category_index,
        categories[category_index]                                  AS category,
        -- Prices are log-uniform inside the category's range and end in .99.
        toDecimal64(floor(category_min_price[category_index]
                          * pow(category_max_price[category_index] / category_min_price[category_index],
                                cityHash64(product_id, 'price') / hash_range)) + 0.99, 2) AS price,
        multiIf(cityHash64(session_number, step, 'page') % 100 < 60, '/product',
                cityHash64(session_number, step, 'page') % 100 < 80, '/search',
                cityHash64(session_number, step, 'page') % 100 < 95, '/category',
                '/')                                                AS view_page,

        -- Funnel: P(add_to_cart | view) is 3-20% per product, scaled 0.5-1.5x per country;
        -- P(purchase | add_to_cart) is 25-65% per product.
        least(0.6, (0.03 + 0.17 * cityHash64(product_id, 'cart') / hash_range)
                   * (0.5 + cityHash64(product_id, country, 'market') / hash_range)) AS p_cart,
        0.25 + 0.40 * cityHash64(product_id, 'buy') / hash_range   AS p_buy,
        cityHash64(session_number, step, 'funnel') / hash_range    AS funnel_draw,
        1 + (funnel_draw < p_cart) + (funnel_draw < p_cart * p_buy) AS funnel_depth  -- 1, 2 or 3 events
    FROM numbers(sessions)
    ARRAY JOIN range(1 + cityHash64(number, 'steps') % 6) AS step
)
ARRAY JOIN range(funnel_depth) AS stage;

SELECT
    'events loaded'                          AS step,
    formatReadableQuantity(count())          AS events,
    min(event_time)                          AS first_event,
    max(event_time)                          AS last_event
FROM demo_ecommerce_clickstream.events;
