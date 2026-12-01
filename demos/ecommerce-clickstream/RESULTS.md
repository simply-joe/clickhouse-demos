# Results: local VM, not Cloud (4 vCPU, 8 GiB, ClickHouse 26.11.8.9)

**Timing method** (the same for every demo in this repo): a long-running local
ClickHouse server (26.11.8.9, timezone UTC, no TLS) with `query_log` on. Load the
data, wait until background merges finish, then run `queries.sql` three times.
Rows read, the first run and the median of 3 come from `system.query_log`.

Tested on 2026-12-01. Every number below was measured that way, including the
side measurements and the 100M scale.

The README's commands were also run once with `clickhouse client` 26.11 against
a local ClickHouse server, with the user and password taken from the
environment: the schema, the load and all eight queries succeeded.

**Not tested on ClickHouse Cloud:** no write access to a Cloud service yet. On
Cloud, expect different numbers: a network round trip per query, object storage
behind a local cache, and a different service size. Here the data had just been
written, so the OS file cache was warm for every run.

## Load (default: 10M events)

| Step | Time | Notes |
|---|---|---|
| `schema.sql` | 8 ms | database, 2 tables, 1 materialized view |
| `data/generate.sql` | 5.0 s | 10,017,027 rows; peak memory of the INSERT 220 MiB; the MV filled during the same INSERT |

## Tables (after background merges)

| Table | Rows | Compressed | Uncompressed |
|---|---|---|---|
| `events` | 10,017,027 | 141.96 MiB | 315.40 MiB |
| `daily_product_stats` | 870,079 | 6.45 MiB | 33.19 MiB |

The rollup's row count and the rows read below change by a few rows from one
load to the next, because the day boundaries depend on the time the generator
runs. The events themselves are the same every time.

## Queries (10M events)

| Query | What it shows | Rows read | First run | Median of 3 |
|---|---|---|---|---|
| Q1 | Dataset overview (full scan, exact distinct counts) | 10,017,027 | 140 ms | 140 ms |
| Q2 | Daily funnel, last 30 days (date prefix of the key) | 5,382,354 | 21 ms | 20 ms |
| Q3 | One product, last 30 days (date + product in the key) | 835,584 | 9 ms | 9 ms |
| Q4 | `EXPLAIN indexes = 1` for Q3: 658/1,225 granules after Min-Max, 102/658 after PrimaryKey | – | 2 ms | 2 ms |
| Q5 | Bytes per column (`system.columns`) | – | 2 ms | 2 ms |
| Q6 | Rollup vs raw size (`system.parts`) | – | 1 ms | 1 ms |
| Q7 | Top 10 products by conversion per country, last 7 days, raw events | 1,474,770 | 19 ms | 19 ms |
| Q8 | The same from the materialized view (headline query) | 105,562 | 8 ms | 8 ms |

- Rows read are `read_rows` of the first run. Q4–Q6 read only system tables,
  so they show "–".
- Q7 and Q8 return the same 150 rows; the outputs were compared byte for byte.
- Every query is under the 2 s limit. The headline query (Q8) is under 100 ms;
  only Q1, a full scan with exact distinct counts, is above 100 ms.

## Scaling: 10M vs 100M events

Same VM, same queries, same method. Only the setting at the top of
`data/generate.sql` changed: 2,450,000 sessions for 10M events, 24,500,000
sessions for 100M.

| | 10M events | 100M events | Change |
|---|---|---|---|
| Sessions (the setting) | 2,450,000 | 24,500,000 | 10× |
| `events` rows | 10,017,027 | 100,173,977 | 10× |
| `events` on disk | 141.96 MiB | 1.23 GiB | 8.9× |
| `daily_product_stats` rows | 870,079 | 944,561 | 1.09× |
| `daily_product_stats` on disk | 6.45 MiB | 10.65 MiB | 1.65× |
| Load (`generate.sql`) | 5.0 s | 43.7 s | 8.7× |
| Load peak memory | 220 MiB | 257 MiB | 1.2× |

**Q7 (raw events) vs Q8 (rollup)**, the same question at both scales:

| Query | Scale | Rows read | First run | Median of 3 |
|---|---|---|---|---|
| Q7, raw events | 10M | 1,474,770 | 19 ms | 19 ms |
| Q7, raw events | 100M | 14,708,885 | 113 ms | 106 ms |
| Q8, rollup | 10M | 105,562 | 8 ms | 8 ms |
| Q8, rollup | 100M | 122,318 | 9 ms | 9 ms |

- With 10× the events, Q7 reads 10.0× more rows and its median rises 5.6×
  (19 ms to 106 ms). Q8 reads 1.16× more rows and its median goes from 8 ms to
  9 ms.
- Q7 and Q8 return identical rows at both scales (150 rows, compared byte for byte).
- The rollup can never hold more than days × countries × products rows: 61
  calendar days (the 60-day span starts and ends mid-day) × 15 × 1,000 = 915,000.
  At 100M, 944,561 rows held 914,953 distinct keys: 3% of the rows were not
  merged yet (background merges had stopped for the moment with 5 parts left),
  which is why Q8 read a few more rows. After `OPTIMIZE TABLE daily_product_stats FINAL`, Q8 read
  105,936 rows, the same as at 10M, with a median of 8 ms.

**All queries at both scales:**

| Query | Rows read, 10M | Median, 10M | Rows read, 100M | Median, 100M |
|---|---|---|---|---|
| Q1 | 10,017,027 | 140 ms | 100,173,977 | 1,376 ms |
| Q2 | 5,382,354 | 20 ms | 53,830,999 | 164 ms |
| Q3 | 835,584 | 9 ms | 4,128,768 | 20 ms |
| Q4 | – | 2 ms | – | 3 ms |
| Q5 | – | 2 ms | – | 2 ms |
| Q6 | – | 1 ms | – | 2 ms |
| Q7 | 1,474,770 | 19 ms | 14,708,885 | 106 ms |
| Q8 | 105,562 | 8 ms | 122,318 | 9 ms |

Every query stays under the 2 s limit at 100M. The closest is Q1, a full scan
with exact distinct counts, at 1.38 s.

## Side measurements

These were measured once on the 10M data with temporary tables on the same
server, then dropped. They are not part of the demo run. Both tables had the
same `ORDER BY` and were merged to one part per partition (`OPTIMIZE ... FINAL`)
before measuring. Timings are the median of 3 from `system.query_log`.

**LowCardinality vs plain String**, for the five string columns (`event_type`,
`page`, `category`, `country`, `device`): a copy of `events` with `String`
instead of `LowCardinality(String)`, loaded with `INSERT ... SELECT * FROM events`.

| | LowCardinality(String) | String | Ratio |
|---|---|---|---|
| On disk (5 columns) | 21.52 MiB | 58.07 MiB | 2.7× |
| Uncompressed (5 columns) | 46.87 MiB | 640.58 MiB | 13.7× |
| `GROUP BY country, device, event_type`, median of 3 | 55 ms | 94 ms | 1.7× |
| `WHERE country = 'DE' AND device = 'mobile'`, median of 3 | 8 ms | 37 ms | 4.6× |

**Codec for `event_time`**: tables with only `event_time` and `product_id`,
sorted by the same key as `events`.

| Codec | `event_time` on disk |
|---|---|
| `Delta, ZSTD(1)` (used in schema.sql) | 16.60 MiB |
| `DoubleDelta, ZSTD(1)` | 16.66 MiB |
| `Delta, LZ4` | 23.58 MiB |
| `ZSTD(1)` | 27.25 MiB |
| default (LZ4) | 37.55 MiB |
