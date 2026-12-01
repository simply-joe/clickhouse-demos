# E-commerce clickstream: product dashboards in milliseconds

## The story

An online retailer's analytics team runs its product dashboards on a data
warehouse. Each tile takes 20+ seconds to load, and running the dashboards costs
too much.

The audience is the analytics engineer who owns the event model and the
dashboard SQL. They care about how the table is laid out, what it costs, and
whether the numbers match.

This demo loads 10 million synthetic clickstream events (views, add-to-carts,
purchases) into ClickHouse and answers the same dashboard questions in
milliseconds. It shows:

- an `ORDER BY` key designed for the dashboard's filters: date first, then product;
- a materialized view that keeps daily product stats current as data arrives;
- `LowCardinality` for repeated strings;
- the headline query: the top 10 products by conversion rate (purchases / views)
  in each country over the last 7 days, in under 100 ms.

Talking points:

1. **The sort key is the index.** ClickHouse stores rows sorted by the
   `ORDER BY` key and skips every block that cannot match. With the date first
   and the product second, a 30-day tile reads about half of the table and a
   single-product drill-down reads 8% of it. No secondary indexes. (Q2–Q4)
2. **Compute the rollup once, when the data arrives.** A materialized view turns
   every insert into daily stats per product and country: 870K rows for 10M
   events. The rollup grows with days × countries × products, not with
   traffic: at 10× the events, Q8 reads about the same rows. (Q6, Q8, Scaling)
3. **Same answer from either table.** Q7 (raw events) and Q8 (rollup) return
   identical rows, and Q8 reads 14× fewer of them. There is no separate pipeline
   or cache to keep in sync.
4. **LowCardinality is one keyword in the DDL.** The five string columns take
   2.7× less disk and 13.7× less uncompressed data than plain `String`; a
   filter on two of them runs 4.6× faster and a GROUP BY 1.7× faster. (Q5, and the measurements in [RESULTS.md](RESULTS.md))

The numbers in this README come from the local test in [RESULTS.md](RESULTS.md):
a 4-vCPU VM, not ClickHouse Cloud, timed on a long-running local server (the
method is at the top of RESULTS.md).

## What's in this folder

```
ecommerce-clickstream/
├── README.md          this file
├── .env.example       connection variables, placeholders only
├── schema.sql         database, tables, materialized view
├── data/generate.sql  synthetic data generator (pure SQL; 10M rows by default, one setting to scale)
├── queries.sql        Q1–Q8, the demo in story order
└── RESULTS.md         sizes and timings from the last test run
```

## Setup

You need a ClickHouse Cloud service and the `clickhouse` binary, which includes
the client:

```bash
curl https://clickhouse.com/ | sh     # downloads ./clickhouse; move it onto your PATH
```

`clickhouse client` reads `CLICKHOUSE_USER` and `CLICKHOUSE_PASSWORD` from the
environment, so the password never appears in a command line. Pass the host and
the port as options: when `--port` is on the command line, the client ignores
`CLICKHOUSE_HOST` and connects to localhost (seen with 26.11). The small `ch`
function below does this for every command.

The user needs to create databases, tables and materialized views and insert
data; the service's `default` user can.

```bash
cd demos/ecommerce-clickstream
cp .env.example .env        # fill in the values from the service's Connect dialog (Native)
set -a; . ./.env; set +a    # export them into this shell
ch() { clickhouse client --host "$CLICKHOUSE_HOST" --port "$CLICKHOUSE_PORT" --secure "$@"; }
ch -q "SELECT version()"    # connection check
```

`.env` is gitignored. Never commit it.

## Run order

Run the steps from `demos/ecommerce-clickstream/`, in the shell where you
exported `.env` and defined `ch`. The times are from the local test VM.

| Step | Command | Time |
|---|---|---|
| 1. Schema | `ch --queries-file schema.sql` | under 1 s |
| 2. Data | `ch --time --queries-file data/generate.sql` | about 5 s (about 45 s at 100M, see Scaling) |
| 3. Dry run | `ch --time --queries-file queries.sql > /dev/null` | under 1 s |
| 4. Demo | `ch`, then paste Q1–Q8 one at a time | your pace |

You can also paste the three files into the SQL console of the Cloud service, in
the same order.

Before a call:

- **Rebuild if the data is old.** The generator places its 60 days so that they
  end at the time you run it, and the queries use `today()`. If you loaded more
  than a few days before the call, rebuild; the load took about 5 s on the test VM.
- **Reset:** `ch -q "DROP DATABASE demo_ecommerce_clickstream"`, then steps 1
  and 2. Running `generate.sql` again without dropping the database
  first doubles every row.
- **Timezone:** events are stored in UTC, and `today()` uses the service's
  timezone (UTC by default on Cloud).

## The demo, query by query

After each query the client prints `Elapsed` and `Processed N rows`. The rows
processed are the point of most of these queries.

**Q1. What we are working with.** 10M events from 2.45M sessions, 300K users
and 1,000 products over 60 days. As in real traffic, most views never reach a
cart: 86% of events are views, 10% add-to-carts, 5% purchases.

**Q2. Daily funnel tile, last 30 days.** The date is first in the sort key, so
ClickHouse skips the older 30 days without reading them: about 5.4M of 10M rows
processed.

**Q3. One product, last 30 days.** This is the "time + product" query. Inside
each day the rows are sorted by product, so ClickHouse reads only this product's
few blocks per day: about 0.8M rows, 8% of the table.

**Q4. Why Q3 is fast.** `EXPLAIN indexes = 1` shows the decision before any data
is read. `Min-Max` keeps the parts that cover the last 30 days (658 of 1,225
granules), then `PrimaryKey` keeps the granules that can hold product 10321
(102 of 658).

**Q5. What LowCardinality buys.** Each of the five string columns costs under
one byte per row on disk. As plain `String`, the same five columns took 2.7×
more disk and 13.7× more uncompressed data (RESULTS.md). The biggest column is `session_id`:
random 64-bit IDs do not compress, and neither do real session IDs.

**Q6. What the materialized view built.** The view ran inside the INSERT of
step 2: 870K rollup rows in 6.5 MiB, next to 10M events in 142 MiB. No batch job,
no scheduler.

**Q7. The dashboard question on raw events.** The top 10 products by conversion
rate in each country, over the last 7 complete days, for products with at least
100 views (so 2 views and 1 purchase cannot win). It returns 150 rows, 10 per
country. It is fast even on raw events (about 19 ms locally at 10M), because
the key reads only 7 days, 1.5M rows. On their warehouse, this is the 20-second
tile.

**Q8. The headline query: the same answer from the rollup.** The same 150 rows,
in about 8 ms locally, reading 106K rows (14× fewer). The rollup can never hold
more than days × countries × products rows. At 10× the events, Q7 reads 10× more
rows and Q8 reads about the same (see Scaling). For a single-country tile, add
`AND country = 'DE'` to the WHERE clause.

## Scaling

The session count is the only scale setting. It is the first line of the
INSERT in [data/generate.sql](data/generate.sql):

```sql
WITH
    2450000 AS sessions  -- SCALE: 2450000 = 10M events (default), 24500000 = 100M events
```

Events, users and load time grow with it; the catalogue (1,000 products), the
15 countries and the 60-day span stay fixed. So the raw table grows, and the
daily rollup stays at most 61 days × 15 countries × 1,000 products = 915,000
rows. To run at 100M, change the number to `24500000`, then reset and load as
in Run order.

Measured on the local test VM (a long-running local server, not Cloud; method
and all queries in [RESULTS.md](RESULTS.md#scaling-10m-vs-100m-events)):

| | 10M events | 100M events |
|---|---|---|
| Load | 5.0 s | 43.7 s |
| Q7, raw events: rows read | 1,474,770 | 14,708,885 (10×) |
| Q7, raw events: median of 3 | 19 ms | 106 ms |
| Q8, rollup: rows read | 105,562 | 122,318 (1.16×) |
| Q8, rollup: median of 3 | 8 ms | 9 ms |

Talking point: with 10× the events, the raw-table query reads 10× more rows and
crosses 100 ms. The rollup query reads about the same rows and stays under
10 ms, because the rollup grows with the catalogue, not with traffic. At 100M a
few rollup rows were still waiting for a background merge, which accounts for
the extra 16% rows read.

## Design choices

This is the first demo in the repo, so it also sets the conventions for later
demos. Copy what fits.

**Layout and naming**

- One folder per demo, `demos/<slug>/`. The slug is the industry plus the use
  case (`ecommerce-clickstream`), never a customer name.
- One database per demo, `demo_<slug with underscores>`. Every statement uses
  fully qualified names (`demo_ecommerce_clickstream.events`), so nothing depends
  on the current database, and `DROP DATABASE` resets everything.
- The same files in every demo: `README.md`, `.env.example`, `schema.sql`,
  `data/` (the generator), `queries.sql`, `RESULTS.md`. Add `extras/` only when a
  demo needs more (a dashboard, a refreshable MV, an app).
- Connection details come only from environment variables; `.env.example` holds
  placeholders.

**Schema** (each choice has a comment in [schema.sql](schema.sql))

- Derive the `ORDER BY` from the queries. First the filter that every query has
  (the date), then the main drill-down dimension (the product), then the
  timestamp, which keeps rows in time order for compression.
- `PARTITION BY` month, for data lifecycle (drop a month in one command), not for
  speed. The sort key already prunes by date.
- `LowCardinality(String)` for repeated strings with fewer than about 10,000
  distinct values; integers for IDs; `Decimal` for money; `DateTime` in UTC.
- Add a codec only after measuring it. `Delta, ZSTD(1)` made `event_time` 2.3×
  smaller here (RESULTS.md); every other column keeps the default.
- Plain `MergeTree` engines; ClickHouse Cloud turns them into SharedMergeTree.
- Rollups: a materialized view writes `TO` a `SummingMergeTree` table and is
  created before the data load. Queries on the rollup always use `sum()` and
  `GROUP BY`, because rows with the same key merge in the background, at some
  later point.

**Data generator** (see the header of [data/generate.sql](data/generate.sql))

- Pure SQL inside ClickHouse: `INSERT ... SELECT ... FROM numbers(N)`. No files,
  no downloads, no Python.
- Deterministic: every value comes from `cityHash64(row number, 'salt')`, so
  each run builds the same rows. Only the timestamps follow `now()`, so "the last
  7 days" always has data.
- Realistic where the story needs it: sessions that hang together, a long tail
  of product popularity, per-product funnel rates, events inserted in time order
  as in a real stream.
- Scale is one setting at the top of the INSERT (the session count), and the
  header states the row count each value gives.

**Queries**

- 5–8 numbered queries in story order, from a simple aggregate to the headline
  query. Each one has a comment saying what it proves.
- Relative dates (`today()`) over complete days, so the results do not depend on
  the time of day.
- Each query runs in under 2 s; this demo's headline query runs in under 100 ms.

**Results**

- `RESULTS.md` comes from a real test run and says where it ran and how it was
  timed. Every demo uses the same method: a long-running local server with
  `query_log` on, timings taken after background merges finish, the median of 3
  runs read from `system.query_log`.

## Data source and license

All data is synthetic, generated by [data/generate.sql](data/generate.sql). No
real customer, user, product or order data is used: the product IDs, categories,
countries, prices and conversion rates are all generated. The repository is
licensed under Apache-2.0 (see `LICENSE` at the repository root).
