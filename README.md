# clickhouse-demos

Demos for ClickHouse Cloud, built from synthetic data. Each one can be loaded
and run live on a call in under 15 minutes. Every demo lives in its own folder,
`demos/<slug>/`, with a README that tells its story query by query.

## Load a demo on ClickHouse Cloud

`scripts/load.sh` loads any demo into a ClickHouse Cloud service:

```bash
scripts/load.sh ecommerce-clickstream             # drop and recreate the demo database, load it, print row counts
scripts/load.sh --dry-run ecommerce-clickstream   # run every query of the demo once, print each query's time
scripts/load.sh --help
```

You need bash (the macOS default, 3.2, works), the `clickhouse` binary
(`curl https://clickhouse.com/ | sh`, or set `CLICKHOUSE_BIN`), and a user on
the service that can create databases, tables and materialized views and
insert data. The service's `default` user can. The script works from any
directory.

**What it does**

1. Checks `demos/<slug>/`: `schema.sql`, `data/generate.sql` and `queries.sql`
   must exist, and `schema.sql` must create `demo_<slug with underscores>`.
   That is the only database the script ever drops.
2. Connects and prints the host, the user, where each setting came from and the
   server version.
3. Drops the demo database, if it exists, and recreates it with `schema.sql`.
   There is no confirmation prompt.
4. Runs `data/generate.sql` and prints the row count and size of each table.

`--dry-run` skips steps 3 and 4. It runs `queries.sql` against the database
that is already loaded, discards the results, and prints each query's time
next to its `-- Qn.` title. Use it right before a call.

**Connection settings**

The environment comes first. `demos/<slug>/.env` fills in only what the
environment leaves unset.

| Variable | Default | |
|---|---|---|
| `CLICKHOUSE_HOST` | none (required) | for example `your-service.clickhouse.cloud`, from the service's Connect dialog |
| `CLICKHOUSE_PORT` | `9440` | native protocol over TLS |
| `CLICKHOUSE_USER` | `default` | |
| `CLICKHOUSE_PASSWORD` | asked for at the terminal | see below |
| `CLICKHOUSE_SECURE` | `1` | `0` turns TLS off, for a local test server only |
| `CLICKHOUSE_BIN` | `clickhouse` on your PATH | path to the binary |

`.env` holds one `KEY=value` per line. A value may be wrapped in single or
double quotes, and nothing in it is expanded. The script reads the file without
executing it. Each demo has a `.env.example` to copy. Every `.env` is gitignored.

**The password**

The script never prints the password and never puts it on a command line: it
reaches `clickhouse client` through the `CLICKHOUSE_PASSWORD` environment
variable, so it is not in the command line that `ps` shows. Give it one of
three ways, best first:

1. **From your password manager, for one command.** The `$(...)` keeps the
   password out of your shell history:
   ```bash
   # 1Password CLI
   CLICKHOUSE_PASSWORD="$(op read 'op://<vault>/<item>/password')" scripts/load.sh ecommerce-clickstream
   # macOS Keychain
   CLICKHOUSE_PASSWORD="$(security find-generic-password -s '<item>' -w)" scripts/load.sh ecommerce-clickstream
   ```
   The host and the user can stay in `demos/<slug>/.env`, which then holds no secret.
2. **At the prompt.** Leave `CLICKHOUSE_PASSWORD` unset. The script asks for it
   without echoing, so you can paste it from the password manager.
3. **In `demos/<slug>/.env`.** This works, but the password then sits on disk in
   plain text. If you do it, run `chmod 600` on the file.

If the login fails, check the `Settings:` line of the output. A
`CLICKHOUSE_PASSWORD` left over in your shell wins over the one in `.env`.

## Conventions for every demo

Every demo works with `scripts/load.sh`:

- **Files:** `demos/<slug>/` holds `README.md`, `.env.example`, `schema.sql`,
  `data/generate.sql`, `queries.sql` and `RESULTS.md`. The slug is lowercase
  with hyphens: an industry plus a use case, never a customer name.
- **Database:** `schema.sql` starts with
  `CREATE DATABASE IF NOT EXISTS demo_<slug with underscores>;`, and every
  statement uses fully qualified names.
- **Load:** `data/generate.sql` fills the empty database in one run, after
  `schema.sql`, in well under 15 minutes. It uses synthetic data only.
- **Queries:** each query in `queries.sql` starts with a `-- Qn. <title>` comment
  and only reads.
- **README:** Setup and Run order lead with `scripts/load.sh <slug>` and
  `--dry-run`. The manual `clickhouse client` commands follow as the
  step-by-step path.
- **RESULTS.md:** states its timing method in the header. Every demo is timed on a
  long-running local server with `query_log` on, after background merges
  finish, as the median of 3 runs read from `system.query_log`.

The full set of design choices, from sort keys to generator style, is in
[demos/ecommerce-clickstream/README.md](demos/ecommerce-clickstream/README.md),
section "Design choices".

## License

Apache-2.0, see [LICENSE](LICENSE). All data in this repository is synthetic.
