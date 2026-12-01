# Results: local VM, not Cloud (4 vCPU, 8 GiB, ClickHouse 26.11.8.9)

Tested on 2026-12-01 with `clickhouse local`, `TZ=UTC`, starting from an empty
data directory: `schema.sql`, then `data/generate.sql`, then `queries.sql` three
times, each run in a new process.

The README's commands were also run once with `clickhouse client` 26.11 against
a local ClickHouse server (no TLS), with the user and password taken from the
environment: schema, load (5.1 s, same 10,017,027 rows) and all eight queries
succeeded.

**Not tested on ClickHouse Cloud:** no write access to a Cloud service yet. On
Cloud, expect different numbers: a network round trip per query, object storage
behind a local cache, and a different service size. The data had just been
written, so the OS file cache was warm for every run here.

## Load

| Step | Time | Notes |
|---|---|---|
| `schema.sql` | under 0.01 s | database, 2 tables, 1 materialized view |
| `data/generate.sql` | 5.3 s | 10,017,027 rows; peak memory 563 MiB; the MV filled during the same INSERT |

## Tables

| Table | Rows | Compressed | Uncompressed |
|---|---|---|---|
| `events` | 10,017,027 | 141.92 MiB | 315.37 MiB |
| `daily_product_stats` | 870,715 | 6.45 MiB | 33.22 MiB |

The rollup's row count and the rows read below change by a few rows from one
load to the next, because the day boundaries depend on the time the generator
runs. The events themselves are the same every time.

## Queries

| Query | What it shows | Rows read | First run | Median of 3 |
|---|---|---|---|---|
| Q1 | Dataset overview (full scan, exact distinct counts) | 10,017,027 | 215 ms | 203 ms |
| Q2 | Daily funnel, last 30 days (date prefix of the key) | 5,387,649 | 30 ms | 30 ms |
| Q3 | One product, last 30 days (date + product in the key) | 925,696 | 11 ms | 11 ms |
| Q4 | `EXPLAIN indexes = 1` for Q3: 660/1,226 granules after Min-Max, 113/660 after PrimaryKey | – | 4 ms | 4 ms |
| Q5 | Bytes per column (`system.columns`) | – | 8 ms | 8 ms |
| Q6 | Rollup vs raw size (`system.parts`) | – | 2 ms | 2 ms |
| Q7 | Top 10 products by conversion per country, last 7 days, raw events | 1,478,036 | 25 ms | 25 ms |
| Q8 | The same from the materialized view (headline query) | 105,529 | 8 ms | 9 ms |

- Rows read come from `EXPLAIN ESTIMATE`: the rows in the granules that
  ClickHouse selects to read.
- Q7 and Q8 return the same 150 rows; the outputs were compared byte for byte.
- Every query is under the 2 s limit. The headline query (Q8) is under 100 ms;
  only Q1, a full scan with exact distinct counts, is above 100 ms.

## Scaling: 10M vs 100M events

Tested on 2026-12-01 on the same VM with the same queries. Only the setting at
the top of `data/generate.sql` changed: 2,450,000 sessions for 10M events,
24,500,000 sessions for 100M.

How it was measured: a long-running local ClickHouse server (26.11.8.9, UTC,
no TLS), not `clickhouse local`. A new `clickhouse local` process starts
background merges when it opens the tables, and those merges ran alongside
the short queries and made their timings noisy. For each scale: load, wait
until the background merges finished, then run `queries.sql` three times.
Rows read and durations come from `system.query_log`. That is why the 10M
numbers here differ slightly from the table above.

| | 10M events | 100M events | Change |
|---|---|---|---|
| Sessions (the setting) | 2,450,000 | 24,500,000 | 10× |
| `events` rows | 10,017,027 | 100,173,977 | 10× |
| `events` on disk | 141.97 MiB | 1.22 GiB | 8.8× |
| `daily_product_stats` rows | 870,580 | 944,105 | 1.08× |
| `daily_product_stats` on disk | 6.46 MiB | 10.65 MiB | 1.6× |
| Load (`generate.sql`) | 5.1 s | 43.3 s | 8.5× |
| Load peak memory | 220 MiB | 259 MiB | 1.2× |

**Q7 (raw events) vs Q8 (rollup)**, the same question at both scales:

| Query | Scale | Rows read | First run | Median of 3 |
|---|---|---|---|---|
| Q7, raw events | 10M | 1,478,597 | 22 ms | 19 ms |
| Q7, raw events | 100M | 14,732,678 | 109 ms | 106 ms |
| Q8, rollup | 10M | 105,560 | 8 ms | 8 ms |
| Q8, rollup | 100M | 122,316 | 9 ms | 9 ms |

- With 10× the events, Q7 reads 10.0× more rows and its median rises 5.6×
  (19 ms to 106 ms). Q8 reads 1.16× more rows and its median goes from 8 ms to
  9 ms.
- Q7 and Q8 return identical rows at both scales (150 rows, compared byte for byte).
- The rollup can never hold more than days × countries × products rows: 61
  calendar days (the 60-day span starts and ends mid-day) × 15 × 1,000 = 915,000.
  At 100M, 944,105 rows held 914,971 distinct keys: 3% of the rows were still
  waiting for a background merge, which is why Q8 read a few more rows. After
  `OPTIMIZE TABLE daily_product_stats FINAL` (checked once with
  `clickhouse local`), Q8 read 105,936 rows, the same as at 10M.

**All queries at both scales** (same server runs):

| Query | Rows read, 10M | Median, 10M | Rows read, 100M | Median, 100M |
|---|---|---|---|---|
| Q1 | 10,017,027 | 134 ms | 100,173,977 | 1,450 ms |
| Q2 | 5,386,181 | 19 ms | 53,869,113 | 152 ms |
| Q3 | 811,008 | 8 ms | 4,046,848 | 18 ms |
| Q4 | – | 2 ms | – | 3 ms |
| Q5 | – | 2 ms | – | 2 ms |
| Q6 | – | 1 ms | – | 1 ms |
| Q7 | 1,478,597 | 19 ms | 14,732,678 | 106 ms |
| Q8 | 105,560 | 8 ms | 122,316 | 9 ms |

Every query stays under the 2 s limit at 100M. The closest is Q1, a full scan
with exact distinct counts, at 1.45 s.

## Side measurements

These were measured once on the same data with temporary tables, then dropped.
They are not part of the demo run. Both tables had the same `ORDER BY` and were
merged to one part per partition (`OPTIMIZE ... FINAL`) before measuring.

**LowCardinality vs plain String**, for the five string columns (`event_type`,
`page`, `category`, `country`, `device`): a copy of `events` with `String`
instead of `LowCardinality(String)`, loaded with `INSERT ... SELECT * FROM events`.

| | LowCardinality(String) | String | Ratio |
|---|---|---|---|
| On disk (5 columns) | 21.56 MiB | 58.04 MiB | 2.7× |
| Uncompressed (5 columns) | 46.94 MiB | 640.58 MiB | 13.6× |
| `GROUP BY country, device, event_type`, median of 5 | 86 ms | 131 ms | 1.5× |
| `WHERE country = 'DE' AND device = 'mobile'`, median of 5 | 36 ms | 69 ms | 1.9× |

**Codec for `event_time`**: tables with only `event_time` and `product_id`,
sorted by the same key as `events`.

| Codec | `event_time` on disk |
|---|---|
| `Delta, ZSTD(1)` (used in schema.sql) | 16.61 MiB |
| `DoubleDelta, ZSTD(1)` | 16.66 MiB |
| `Delta, LZ4` | 23.59 MiB |
| `ZSTD(1)` | 27.23 MiB |
| default (LZ4) | 37.55 MiB |
