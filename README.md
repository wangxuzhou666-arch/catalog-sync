# catalog-sync

[Chinese (zh-CN)](README.zh-CN.md) · v0.1.0rc1, a release candidate · MIT

catalog-sync is a Python command-line tool that copies records out of a web service your team has
an account on and into a database or an HTTP endpoint you run. The work is split into three
commands, and each one can be run again on its own:

- **`pull`** lists the items, fetches each item's detail record and pictures, and keeps every raw
  response on disk. A stopped pull continues with `--resume`; a later pull fetches details again
  only for items whose change marker moved.
- **`normalize`** turns the stored responses into typed records with a YAML mapping. It reads only
  the stored responses, so a corrected mapping is applied without fetching anything.
- **`load`** upserts the records into a target (SQLite, Postgres, JSONL, CSV, or your own service
  over HTTP), keyed by `(source, source_id)`. It writes only the fields the mapping lists, never
  deletes a row, and takes a backup before it writes, except into an HTTP target, whose backups are
  the receiving service's job.

A value that does not parse becomes `null` plus a named issue in the record; nothing is guessed. An
item whose request fails is left out and retried on the next pull while the rest load. Logins,
pulls, normalizes and loads are recorded in an audit log, with counts and ids but no field values.

[Connect a source, step by step](#connect-a-source-step-by-step) ·
[What a run leaves behind](#what-a-run-leaves-behind) ·
[Four failures, reproduced](docs/troubleshooting.md) · [Where to go next](#where-to-go-next)

## What it does not do

- **No connector for a real service ships in this repository.** The sources here are a Mock SaaS
  that serves invented data on 127.0.0.1, and `replay`, which reads a stored snapshot. To read your
  own service you write a connector: [docs/connector-guide.md](docs/connector-guide.md) goes from
  the browser's network tab to a first pull, and `catalog-sync new-connector` generates a package
  that passes its own tests against a fake service.
- **A connector fits only a service whose web app gets its data from JSON endpoints your own login
  can call.** Not supported: requests signed by the page's JavaScript, sites that serve only HTML,
  CAPTCHAs and second factors (a person logs in instead), single sign-on that never yields a token
  the tool can hold, and push or real-time feeds
  ([what a connector cannot do](docs/connector-guide.md#what-this-cannot-do)).
- **Two record types ship**, `material` and `supplier`. Any other type needs a schema file of your
  own ([data contract, section 1](docs/data-contract.md#1-entities-and-schema-versions)).
- **Stored rows are neither migrated nor deleted.** When a field changes meaning, rows already in a
  target stay as they are ([data contract, section 1](docs/data-contract.md#1-entities-and-schema-versions));
  rows the source stopped returning are reported and kept
  ([section 12](docs/data-contract.md#12-re-import-retry-and-vanished-records)).
- **The compliance declaration is checked for completeness, not for truth.** A source that makes
  requests is refused until its config names the data owner, the authorization, the terms you
  reviewed, a request ceiling and a retention period. Whether those statements are true is yours to
  answer ([docs/compliance.md](docs/compliance.md)).
- **The tests use only invented data and the Mock SaaS.** Nothing here shows that a particular
  real service works ([docs/acceptance.md](docs/acceptance.md#what-it-proves-and-what-it-does-not)).

## Connect a source, step by step

This connects the Mock SaaS, loads its 24 materials into SQLite and then into an HTTP endpoint, and
checks the rows. Every command below was run in a clone of commit `0e0299b` on 2026-11-30 (macOS
26.5 on arm64, Python 3.13, uv 0.13.5, sqlite3 3.51), in this order, and every output is what it
printed. Run ids, times, token ids and process ids will differ on your machine; the counts should
not.

You need Python 3.11 to 3.13, [uv](https://docs.astral.sh/uv/), the `sqlite3` and `openssl`
commands, a clone of this repository, and the ports 8766 and 8780 free. Run everything from the
repository root, in one shell.

**1. Install, and give the run a workspace.**

```console
$ uv sync
$ export CATALOG_SYNC_HOME="$(mktemp -d)"
```

The workspace holds the raw responses, the run state, the stored login and the audit log. Keep it
outside the clone: with a real source, the raw responses are someone else's data.

**2. Write the config.** Save this as `catalog-sync.toml` in the repository root (git ignores it):

```toml
# Which connector reads the source, which login it uses, where the service answers.
[sources.mock-materials]
plugin = "mock.materials"
credential = "mock"
base_url = "http://127.0.0.1:8766"
request_gap_s = 0.02          # seconds between requests; at least 60 / max_requests_per_minute

# Who owns the data and on what authority it is read. Without this block,
# pull, inspect and run stop with exit code 4 before any request is made.
[sources.mock-materials.compliance]
data_owner = "Demo Co (invented data)"
authorization = "own_account"
authorization_ref = "demo/mock-saas"
tos_url = "http://127.0.0.1:8766/terms"
tos_reviewed_on = 2026-10-26
max_requests_per_minute = 3000
retention_days = 7

# The login. The account comes from MOCK_SAAS_USER and MOCK_SAAS_PASSWORD,
# else the mock's public demo account.
[credentials.mock]
base_url = "http://127.0.0.1:8766"

# A SQLite table in the workspace.
[sinks.materials-db]
kind = "sqlite"
path = "{workspace}/out/mock.db"
table = "materials"

# Your own service over HTTP (here, the reference receiver).
[sinks.platform]
kind = "http"
url = "http://127.0.0.1:8780/api/v1/ingest"
auth_header_env = "PLATFORM_TOKEN"   # the name of the variable, never the token
```

A real source needs the same parts: a source block that names its connector (`plugin`) and the
connector's options, the compliance block, a credential, and one or more sinks. Every key is listed
in the [configuration reference](docs/README.md#configuration-reference).

**3. Start the source and log in.** The Mock SaaS defaults to port 8765; this guide starts it on
8766, the port the config names.

```console
$ uv run catalog-sync mock serve --port 8766 --detach --pid-file mock.pid
mock SaaS started: http://127.0.0.1:8766
$ uv run catalog-sync login mock --form
credential 'mock' stored (HTTP login), expires 2026-12-07 15:16 UTC (7.0 day(s) left)
  token id: 8900b...(16 chars)
  keys: AUTHORIZATION
```

**4. Look at the source before pulling.** `inspect` makes a few requests and stores nothing. The
last two lines are the raw field names a mapping reads from, as `list.<field>` and
`detail.<field>`. The `total` counts the rows of the top folder; the 24 materials sit in a folder
tree below it.

```console
$ uv run catalog-sync inspect mock-materials
source: mock-materials (mock.materials)
total:  6
folders (2):
  Demo Woven [f-woven]
  Demo Knit [f-knit]
folder 0: the service reports 6 row(s) in total; the first page has 4 item(s) and 2 folder(s)
listing row fields: code, currency, id, name, price, thumbnail_url, type, updated_at
detail record fields: code, composition, currency, id, name, price, supplier_id, supplier_name, swatch_url, thumbs, weight, width
```

**5. Pull, normalize, load.**

```console
$ uv run catalog-sync pull mock-materials
run 20261130T151602Z-9bebd4 (mock.materials): complete
  items: 24
  list   : 24 done
  detail : 24 done
  assets : 24 done
  fetched this time: 24 detail, 48 assets
$ uv run catalog-sync normalize mock-materials --out out/materials.jsonl
normalized run 20261130T151602Z-9bebd4 (mock.materials): 24 record(s) -> out/materials.jsonl
  issues: composition:unknown_code x3, weight_gsm:source_zero x3
$ uv run catalog-sync load --sink materials-db --input out/materials.jsonl --dry-run
load -> materials-db (sqlite), dry run, nothing written:
  inserted 24, updated 0, unchanged 0
$ uv run catalog-sync load --sink materials-db --input out/materials.jsonl
load -> materials-db (sqlite), written:
  inserted 24, updated 0, unchanged 0
  backup: nothing stored yet (0 row(s) before)
```

`normalize` used the mapping the Mock connector ships,
[`src/catalog_sync/plugins/mock/mappings/materials.yaml`](src/catalog_sync/plugins/mock/mappings/materials.yaml);
`--mapping FILE` uses yours. The `issues` line counts the problems it found, by kind. `out/` is
git-ignored; for a real source, write the normalized file into the workspace instead.

**6. Check the loaded rows.**

```console
$ sqlite3 "$CATALOG_SYNC_HOME/out/mock.db" "select count(*) from materials"
24
$ sqlite3 -header "$CATALOG_SYNC_HOME/out/mock.db" "select source_id, code, weight_gsm, width_cm, price from materials order by source_id limit 3"
source_id|code|weight_gsm|width_cm|price
mat-0001|MOCK-0001|250.0|148.0|{"amount":"44.59","currency":"USD"}
mat-0002|MOCK-0002|370.0|146.1|{"amount":"44.39","currency":"USD"}
mat-0003|MOCK-0003|160.0|148.0|{"amount":"36.94","currency":"USD"}
$ sqlite3 -header "$CATALOG_SYNC_HOME/out/mock.db" "select source_id, weight_gsm, composition_raw, issues from materials where issues != '[]' order by source_id"
source_id|weight_gsm|composition_raw|issues
mat-0006|100.0|60%PES/40%ZZ|["composition:unknown_code:ZZ"]
mat-0008||95%PA/5%EA|["weight_gsm:source_zero"]
mat-0014|100.0|70%WO/30%ZZ|["composition:unknown_code:ZZ"]
mat-0016||70%EA/30%PES|["weight_gsm:source_zero"]
mat-0022|230.0|70%PA/30%ZZ|["composition:unknown_code:ZZ"]
mat-0024||60%LI/40%VI|["weight_gsm:source_zero"]
```

For `mat-0001` the source wrote `"250 gsm"` and `"148"` (the raw response is shown
[below](#what-a-run-leaves-behind)); the row holds numbers in grams per square metre and
centimetres. Six rows carry an issue, matching the counts `normalize` printed. For three, the
source wrote a weight of 0, which this mapping treats as "not filled in" (`zero_is_missing: true`),
so `weight_gsm` is empty. Three use the fibre code `ZZ`, which the mapping's code table does not
list, so that share of the composition has no fibre name. The rows are loaded anyway; what is
missing is empty, and the reason is in `issues`
([data contract, sections 6 and 7](docs/data-contract.md#6-missing-null-empty-and-unparseable)).

Loading the same file again changes nothing. A backup of the 24 rows is taken first all the same:

```console
$ uv run catalog-sync load --sink materials-db --input out/materials.jsonl
load -> materials-db (sqlite), written:
  inserted 0, updated 0, unchanged 24
  backup: mock.db.bak-20261130T151605043245Z (24 row(s) before)
```

**7. Load into your own service over HTTP.** The `http` sink POSTs batches of JSON to one endpoint.
What the receiving side has to do (write only the fields the request lists, never delete, answer a
repeated `Idempotency-Key` with the stored result) is in
[docs/platform-contract.md](docs/platform-contract.md). The repository includes a reference
receiver that does it and stores into SQLite. The token goes into an environment variable; the
config holds only the variable's name.

```console
$ export PLATFORM_TOKEN="$(openssl rand -hex 16)"
$ uv run catalog-sync mock platform serve --db out/platform.db --detach --pid-file platform.pid
mock platform started: http://127.0.0.1:8780
$ uv run catalog-sync load --sink platform --input out/materials.jsonl
load -> platform (http), written:
  inserted 24, updated 0, unchanged 0
  backup: none taken: the rows live on the receiving platform, whose own backups and history are the way back (docs/platform-contract.md)
$ uv run catalog-sync load --sink platform --input out/materials.jsonl
load -> platform (http), written:
  inserted 0, updated 0, unchanged 24
  1 request(s) were replays the platform had already applied (same idempotency key): counted as unchanged
  backup: none taken: the rows live on the receiving platform, whose own backups and history are the way back (docs/platform-contract.md)
$ sqlite3 out/platform.db "select count(*) from material"
24
```

The second load sent the same bytes, so the receiver answered from its stored result and applied
nothing.

**8. Stop both servers.**

```console
$ uv run catalog-sync mock stop --pid-file platform.pid
mock server stopped (pid 2891)
$ uv run catalog-sync mock stop --pid-file mock.pid
mock server stopped (pid 2844)
```

Each server writes its log next to its pid file, as `mock.log` and `platform.log`.

## What a run leaves behind

In the workspace:

```console
$ (cd "$CATALOG_SYNC_HOME" && find . -maxdepth 4 | sort)
.
./audit.jsonl
./cache
./cache/runs
./cache/runs/20261130T151602Z-9bebd4
./cache/runs/20261130T151602Z-9bebd4/assets
./cache/runs/20261130T151602Z-9bebd4/detail
./cache/runs/20261130T151602Z-9bebd4/list
./cache/runs/20261130T151602Z-9bebd4/manifest.jsonl
./cache/runs/20261130T151602Z-9bebd4/run.json
./credentials
./credentials/mock.cred
./out
./out/mock.db
./out/mock.db.bak-20261130T151605043245Z
./state.sqlite
```

| Path | What it holds |
|---|---|
| `cache/runs/<run_id>/` | The raw responses of one pull: `list/` (listing rows), `detail/` (detail records), `assets/` (pictures), and `manifest.jsonl` with the sha256 and size of every file, checked on every read. `cache purge` deletes runs older than the source's `retention_days`, except runs that unchanged items still depend on. |
| `state.sqlite` | Which runs exist and how far each item got; `pull --resume` and incremental pulls read it. |
| `credentials/mock.cred` | The stored login, mode `0600`. |
| `audit.jsonl` | One JSON line per command that touches data: time, command, outcome, run id, counts, sinks. No token, URL or field value. |
| `out/mock.db`, `out/mock.db.bak-<stamp>` | The SQLite target, and the copy taken before the second load wrote. The tool never deletes a backup. |

And in the repository root, `out/materials.jsonl` with its sidecar `out/materials.jsonl.meta.json`
(run id, `mapping_sha256`, record count, the fields the load may write); `load` needs both
([data contract, section 2](docs/data-contract.md#2-the-normalized-file)). The layout and how to
back it up: [docs/deploy.md](docs/deploy.md#where-state-and-audit-live-and-backing-up).

Every loaded row names the raw response it came from:

```console
$ sqlite3 "$CATALOG_SYNC_HOME/out/mock.db" "select raw_ref, fetched_at, source_version from materials where source_id = 'mat-0001'"
20261130T151602Z-9bebd4:mat-0001|2026-11-30T15:16:02.378422+00:00|2026-01-01T00:01:00Z
$ cat "$CATALOG_SYNC_HOME"/cache/runs/*/detail/mat-0001.json
{"code":"MOCK-0001","composition":"95%LI/5%VI","currency":"USD","id":"mat-0001","name":"Demo Plain 01","price":"44.59","supplier_id":"sup-007","supplier_name":"Mock Spinners","swatch_url":"http://127.0.0.1:8766/media/swatch/mat-0001.jpg","thumbs":[],"weight":"250 gsm","width":"148"}
```

`raw_ref` is `<run_id>:<source_id>`; `source_version` is the source's change marker, which decides
whether the next pull fetches the item again
([data contract, section 4](docs/data-contract.md#4-provenance)).

The audit log records that each step happened and with what counts, not which rows:

```console
$ uv run catalog-sync audit show
TIME                             COMMAND    OUTCOME                SOURCE           RUN                      COUNTS
2026-11-30T15:16:02.058548+00:00 login      ok                     mock             -                        
2026-11-30T15:16:04.423989+00:00 pull       ok                     mock.materials   20261130T151602Z-9bebd4  asset_fetches=48, detail_fetches=24, failed_items=0, items=24
2026-11-30T15:16:04.610961+00:00 normalize  ok                     mock.materials   20261130T151602Z-9bebd4  records=24, records_with_issues=6, skipped=0
2026-11-30T15:16:04.759808+00:00 load       dry_run                mock.materials   20261130T151602Z-9bebd4  absent=0, inserted=24, unchanged=0, updated=0
2026-11-30T15:16:04.897515+00:00 load       ok                     mock.materials   20261130T151602Z-9bebd4  absent=0, inserted=24, unchanged=0, updated=0
2026-11-30T15:16:05.044391+00:00 load       ok                     mock.materials   20261130T151602Z-9bebd4  absent=0, inserted=0, unchanged=24, updated=0
2026-11-30T15:16:05.630057+00:00 load       ok                     mock.materials   20261130T151602Z-9bebd4  absent=0, inserted=24, unchanged=0, updated=0
2026-11-30T15:16:05.773131+00:00 load       ok                     mock.materials   20261130T151602Z-9bebd4  absent=0, inserted=0, unchanged=24, updated=0
$ tail -n 1 "$CATALOG_SYNC_HOME/audit.jsonl"
{"ts": "2026-11-30T15:16:05.773131+00:00", "command": "load", "outcome": "ok", "source": "mock.materials", "run_id": "20261130T151602Z-9bebd4", "profile": null, "counts": {"absent": 0, "inserted": 0, "unchanged": 24, "updated": 0}, "compliance_sha256": "d90091421f418525391bebeadbdfd3f8d3b2eac6e1a0d5eb519afe4c196b16b0", "credential_hash": null, "sinks": ["platform"]}
```

`compliance_sha256` is the hash of the compliance block in force when the command ran
([data contract, section 13](docs/data-contract.md#13-backups-and-the-audit-log)).

## When something goes wrong

[docs/troubleshooting.md](docs/troubleshooting.md) causes four failures with the Mock SaaS, by
editing a mapping, a normalized file or the flags the mock starts with, and shows the commands,
their output and the fix. In short:

| What you see | What it means | What to do |
|---|---|---|
| `normalize` prints a new issue whose count equals the record count, such as `width_cm:unparseable x24` | A mapping rule reads the wrong source field | Fix the rule and run `normalize` again; it reads only the stored responses |
| `load` exits 1 with `invalid record: TypeError: weight_gsm: expected number, got str` | The normalized file was changed after `normalize` | Load the file `normalize` wrote, or normalize again; nothing was written |
| `pull` exits 5, and `runs show` lists `failed detail mat-0012: detail request answered HTTP 404` | Single items failed; the others were pulled and can be loaded | When the source serves them again, `pull --resume RUN`; only the failed items are fetched |
| `pull` exits 2 on an `HTTP 401` part-way through, while `auth status` still says `fresh` | The service stopped accepting a token whose stated expiry has not passed | `login mock --form --force`, then `pull --resume RUN`; without `--force`, `login` keeps the refused token |

One mistake is not detected at all: a misspelled path in a mapping (`detail.wieght`) reads as an
absent value and gives `null` without an issue. After changing a mapping, compare the null count of
each field before loading (troubleshooting, case 1).

## Where to go next

- **Write a connector for your service:** [docs/connector-guide.md](docs/connector-guide.md).
- **What a record holds**, how empty and unparseable values are written, the issue codes, and
  exactly what a load changes: [docs/data-contract.md](docs/data-contract.md). A generated
  side-by-side run, from raw response to stored row, is in [examples/contract/](examples/contract/).
- **What your HTTP endpoint has to do**, with the exact request and answer:
  [docs/platform-contract.md](docs/platform-contract.md).
- **Every command and option**, the offline `replay` demo, the Docker one-command demo
  (`tools/demo.sh`, not run for this guide) and `catalog-sync init`: [docs/README.md](docs/README.md).
- **Running on a schedule**, in Docker Compose or under systemd, and renewing credentials:
  [docs/deploy.md](docs/deploy.md).
- **What the compliance gate enforces** and what stays with you: [docs/compliance.md](docs/compliance.md).

## What was tested

For commit `0e0299b`, [CI run 40616941446](https://github.com/wangxuzhou666-arch/catalog-sync/actions/runs/40616941446)
passed: lint, type checks and the test suite on Python 3.11, 3.12 and 3.13; the Postgres sink
against `postgres:16`; the clean-install acceptance harness on Linux with Python 3.12, which
reported `18 PASS, 0 FAIL, 0 NOT_RUN`; and the Docker demo, which printed
`PASS: 24 materials, 9 suppliers; 24 matching HTTP records; repeat import unchanged.` What each
acceptance scenario checks is in [docs/acceptance.md](docs/acceptance.md#the-scenarios); the `csv`
sink has contract tests but is not part of those scenarios
([supported scope](docs/acceptance.md#supported-scope)). CI runs the demo blocks of
[docs/README.md](docs/README.md) as written; it does not run the walk-through on this page.

## Contributing, security and license

Report a problem or propose a change through
[issues](https://github.com/wangxuzhou666-arch/catalog-sync/issues); say which source and target you
used and at which step it failed, and use synthetic data, never real credentials or records. The
rules for connectors and pull requests are in [CONTRIBUTING.md](CONTRIBUTING.md); vulnerabilities
go to [SECURITY.md](SECURITY.md). Only process data you are authorized to access and export, and
follow the source service's terms ([docs/compliance.md](docs/compliance.md)). This project is not
affiliated with any vendor whose service a connector talks to. MIT, see [LICENSE](LICENSE).
