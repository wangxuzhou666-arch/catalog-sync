# Troubleshooting: four failures you can reproduce with the Mock SaaS

Four things that go wrong when a real service is connected, each caused here on purpose with the
built-in Mock SaaS: a mapping rule that reads the wrong field, a normalized file that was changed
before it was loaded, single items that fail while the rest of the pull succeeds, and a token that
the service stops accepting part-way through a pull. For each one: the commands, what they printed,
how to read that output, and the fix.

1. [A mapping rule reads the wrong source field](#1-a-mapping-rule-reads-the-wrong-source-field)
2. [The file handed to `load` was changed after `normalize`](#2-the-file-handed-to-load-was-changed-after-normalize)
3. [Some items fail; the rest load; the rerun fetches only the failed ones](#3-some-items-fail-the-rest-load-the-rerun-fetches-only-the-failed-ones)
4. [The service stops accepting the token part-way through a pull](#4-the-service-stops-accepting-the-token-part-way-through-a-pull)
5. [Exit codes seen on this page](#exit-codes-seen-on-this-page)

**How this was recorded.** Every command below was run in a clone of commit `0e0299b` on 2026-11-30
(macOS 26.5 on arm64, Python 3.13, uv 0.13.5, sqlite3 3.51), and every output is what it printed. Run ids, times, token ids, backup stamps and process ids will differ on your machine; the
counts and messages should not. Where the exit code matters it is shown with `echo $?`.

**Before you start**, follow the [README walk-through](../README.md#connect-a-source-step-by-step) to
the end, in the same shell: `CATALOG_SYNC_HOME` points at a workspace with one run of 24 materials,
loaded into the `materials-db` sink, `out/materials.jsonl` holds the normalized records, and both
servers are stopped. Cases 1 and 2 work on that workspace and need no server. Cases 3 and 4 start
the mock with one of its trap flags (`catalog-sync mock serve --help` lists them) and use a new
workspace each. Files these cases write in the checkout go to `out/`, which git ignores.

## 1. A mapping rule reads the wrong source field

A mapping is written from field names you read in the browser's network tab or in the output of
`inspect`, and two fields that sit next to each other are easy to swap. Here the rule for
`width_cm` is pointed at the weight field, in a copy of the mapping the Mock connector ships:

```console
$ sed 's/\[detail\.width\]/[detail.weight]/' src/catalog_sync/plugins/mock/mappings/materials.yaml > out/mapping.yaml
$ diff src/catalog_sync/plugins/mock/mappings/materials.yaml out/mapping.yaml
31c31
<     from: [detail.width]
---
>     from: [detail.weight]
$ uv run catalog-sync normalize mock-materials --mapping out/mapping.yaml --out out/check.jsonl
normalized run 20261130T151602Z-9bebd4 (mock.materials): 24 record(s) -> out/check.jsonl
  issues: composition:unknown_code x3, weight_gsm:source_zero x3, width_cm:unparseable x24
$ grep -c '"width_cm": null' out/check.jsonl
24
```

**How to tell.** Compare the `issues` line with the one from the walk-through
(`composition:unknown_code x3, weight_gsm:source_zero x3`). One new issue kind, on one field, with
a count equal to the number of records, means the rule is wrong, not the data: a few bad source
values would not hit every record. `width_cm:unparseable` says a non-blank value was found and the
parser refused it ([data contract, section 7](data-contract.md#7-issue-codes)). To see the value the
rule read, open the raw response in the cache (a record's `raw_ref` names the run; this workspace
has only one, so the glob matches one file):

```console
$ cat "$CATALOG_SYNC_HOME"/cache/runs/*/detail/mat-0001.json
{"code":"MOCK-0001","composition":"95%LI/5%VI","currency":"USD","id":"mat-0001","name":"Demo Plain 01","price":"44.59","supplier_id":"sup-007","supplier_name":"Mock Spinners","swatch_url":"http://127.0.0.1:8766/media/swatch/mat-0001.jpg","thumbs":[],"weight":"250 gsm","width":"148"}
```

The width parser was handed `"250 gsm"`.

**Fix.** Correct the rule and normalize again. `normalize` reads only the cache: the mock is not
running and nothing is fetched.

```console
$ cp src/catalog_sync/plugins/mock/mappings/materials.yaml out/mapping.yaml
$ uv run catalog-sync normalize mock-materials --mapping out/mapping.yaml --out out/check.jsonl
normalized run 20261130T151602Z-9bebd4 (mock.materials): 24 record(s) -> out/check.jsonl
  issues: composition:unknown_code x3, weight_gsm:source_zero x3
$ grep -c '"width_cm": null' out/check.jsonl
0
```

### What this does not catch

Two mistakes of the same kind give no issue, or fewer issues than records.

A misspelled path. A path that does not exist reads as absent, and an absent value is skipped
without an issue ([section 6, rule 2](data-contract.md#6-missing-null-empty-and-unparseable)):

```console
$ sed 's/\[detail\.weight\]/[detail.wieght]/' src/catalog_sync/plugins/mock/mappings/materials.yaml > out/typo.yaml
$ uv run catalog-sync normalize mock-materials --mapping out/typo.yaml --out out/typo.jsonl
normalized run 20261130T151602Z-9bebd4 (mock.materials): 24 record(s) -> out/typo.jsonl
  issues: composition:unknown_code x3
$ grep -c '"weight_gsm": null' out/materials.jsonl out/typo.jsonl
out/materials.jsonl:3
out/typo.jsonl:24
```

The only trace in the `normalize` output is that `weight_gsm:source_zero x3` is gone. Every weight
is null.

A wrong field whose values happen to parse. Reading the width field into `weight_gsm` flags 16
records; the other 8 widths are bare numbers (`"148"`), which the weight parser accepts:

```console
$ sed 's/\[detail\.weight\]/[detail.width]/' src/catalog_sync/plugins/mock/mappings/materials.yaml > out/swap.yaml
$ uv run catalog-sync normalize mock-materials --mapping out/swap.yaml --out out/swap.jsonl
normalized run 20261130T151602Z-9bebd4 (mock.materials): 24 record(s) -> out/swap.jsonl
  issues: composition:unknown_code x3, weight_gsm:unparseable x16
$ grep -c '"weight_gsm": null' out/swap.jsonl
16
$ grep -c '"weight_gsm": 148.0' out/swap.jsonl
8
```

So after changing a mapping, compare the null count of each field with the previous normalized file
before you load. The opposite mistake, a rule for a field the schema does not have, is refused
before any data is read (exit code 1):

```console
$ sed 's/^  weight_gsm:/  weight_gms:/' src/catalog_sync/plugins/mock/mappings/materials.yaml > out/name.yaml
$ uv run catalog-sync normalize mock-materials --mapping out/name.yaml --out out/name.jsonl
error: mapping name.yaml: field 'weight_gms' is not a field a mapping can fill for schema 'material' (its fields: ['category', 'code', 'composition', 'composition_raw', 'folder_paths', 'images', 'name', 'price', 'supplier', 'tags', 'use_cases', 'weight_gsm', 'width_cm']; pass-through values go under extra.<namespace>.<name>)
```

## 2. The file handed to `load` was changed after `normalize`

Between `normalize` and `load` the records are a plain JSON Lines file, and a script or a person can
change it: a value "corrected" by hand, a copy cut short, a field added by another program. Here a
weight is replaced with text:

```console
$ sed '2s/"weight_gsm": [0-9.]*/"weight_gsm": "heavy"/' out/materials.jsonl > out/edited.jsonl
$ cp out/materials.jsonl.meta.json out/edited.jsonl.meta.json
$ uv run catalog-sync load --sink materials-db --input out/edited.jsonl
error: invalid record: TypeError: weight_gsm: expected number, got str
$ echo $?
1
```

(`load` reads the sidecar `<file>.meta.json` next to the records, so the copy needs one too.)

**How to tell.** `invalid record:` means the file was refused while it was being read, before the
sink was opened. The message names the field and the type the schema expects, but not the line.
Find the line yourself:

```console
$ grep -n '"weight_gsm": "' out/edited.jsonl | cut -c 1-60
2:{"source": "mock.materials", "source_id": "mat-0007", "cod
```

Nothing was written. No new backup appeared, and the last line of the audit log is still the
`normalize` from case 1: `load` reads its input before it starts the audited part
(`cmd_load` in [`src/catalog_sync/cli_pipeline.py`](../src/catalog_sync/cli_pipeline.py)), so a load
refused while reading leaves no audit line.

```console
$ ls "$CATALOG_SYNC_HOME/out"
mock.db
mock.db.bak-20261130T151605043245Z
$ tail -n 1 "$CATALOG_SYNC_HOME/audit.jsonl" | cut -c 1-110
{"ts": "2026-11-30T15:16:54.600775+00:00", "command": "normalize", "outcome": "ok", "source": "mock.materials"
```

Two other changes are refused the same way. A removed line, because the sidecar records how many
records the file holds:

```console
$ sed '5d' out/materials.jsonl > out/truncated.jsonl
$ cp out/materials.jsonl.meta.json out/truncated.jsonl.meta.json
$ uv run catalog-sync load --sink materials-db --input out/truncated.jsonl
error: truncated.jsonl holds 23 record(s) but its metadata says 24: the file was edited or truncated after normalising
```

A key the schema does not declare:

```console
$ sed '3s/"supplier": /"colour": "red", "supplier": /' out/materials.jsonl > out/extra.jsonl
$ cp out/materials.jsonl.meta.json out/extra.jsonl.meta.json
$ uv run catalog-sync load --sink materials-db --input out/extra.jsonl
error: invalid record: ValueError: unknown fields ['colour']
```

What is not checked: whether a value is plausible. A schema has no range, required or enum rules;
the only constraint is the key ([data contract, section 5](data-contract.md#5-field-reference)).

**Fix.** Do not edit normalized files. A value that needs a different reading belongs in the
mapping (case 1), followed by a new `normalize`. Load the file `normalize` wrote:

```console
$ uv run catalog-sync load --sink materials-db --input out/materials.jsonl
load -> materials-db (sqlite), written:
  inserted 0, updated 0, unchanged 24
  backup: mock.db.bak-20261130T151655302594Z (24 row(s) before)
```

## 3. Some items fail; the rest load; the rerun fetches only the failed ones

On a real service one item's detail can answer 404 while the listing still shows it (deleted in
between, or not visible to your account), and the other items are fine. `--gone-every 12` makes the
mock answer 404, for good, to the detail of every 12th material. This case uses a new workspace: in
the walk-through's workspace every item is already pulled, so a new pull would request no detail.

```console
$ uv run catalog-sync mock serve --port 8766 --gone-every 12 --detach --pid-file mock.pid
mock SaaS started: http://127.0.0.1:8766
$ export CATALOG_SYNC_HOME="$(mktemp -d)"
$ uv run catalog-sync login mock --form
credential 'mock' stored (HTTP login), expires 2026-12-07 15:16 UTC (7.0 day(s) left)
  token id: 1e04a...(16 chars)
  keys: AUTHORIZATION
$ uv run catalog-sync pull mock-materials
run 20261130T151655Z-ebccd7 (mock.materials): complete with failures
  items: 24
  list   : 24 done
  detail : 22 done, 2 failed
  assets : 2 pending, 22 done
  fetched this time: 24 detail, 44 assets
  failed detail mat-0012: detail request answered HTTP 404
  failed detail mat-0024: detail request answered HTTP 404
$ echo $?
5
```

**How to tell.** Exit code 5 means the pull finished and some items failed; it is not 1. The
`failed` lines name each item, the stage and the reason. They are kept with the run, so they can be
listed again later:

```console
$ uv run catalog-sync runs list
RUN                      SOURCE           STATUS                    ITEMS FAILED USED BY  STARTED
20261130T151655Z-ebccd7  mock.materials   complete_with_failures       24      2      22  2026-11-30T15:16:55.895785+00:00
USED BY: items whose current raw data lives in that run (such a run is never purged)
$ uv run catalog-sync runs show 20261130T151655Z-ebccd7
run:      20261130T151655Z-ebccd7
source:   mock.materials
status:   complete_with_failures
started:  2026-11-30T15:16:55.895785+00:00
finished: 2026-11-30T15:16:57.801587+00:00
listing:  complete
items:    24
  list   : 24 done
  detail : 22 done, 2 failed
  assets : 2 pending, 22 done
cache:    114 file(s), 300.1 kB
used by:  22 item(s) whose current raw data is in this run
failed detail mat-0012: detail request answered HTTP 404
failed detail mat-0024: detail request answered HTTP 404
```

What did arrive can be loaded now. `normalize` leaves the two items out instead of building them
from their listing rows (a record without its detail would carry null weights and prices, and a load
would write those nulls over good values), and it marks the file as not a complete snapshot, so no
stored row is reported as gone from the source
([data contract, section 10](data-contract.md#10-failures-and-isolation)):

```console
$ uv run catalog-sync normalize mock-materials --out out/materials.jsonl
normalized run 20261130T151655Z-ebccd7 (mock.materials): 22 record(s) -> out/materials.jsonl
  skipped mat-0012: not fully pulled (assets, detail)
  skipped mat-0024: not fully pulled (assets, detail)
  issues: composition:unknown_code x3, weight_gsm:source_zero x2
$ grep -E '"(record_count|is_full_snapshot)"' out/materials.jsonl.meta.json
  "record_count": 22,
  "is_full_snapshot": false
$ uv run catalog-sync load --sink materials-db --input out/materials.jsonl
load -> materials-db (sqlite), written:
  inserted 22, updated 0, unchanged 0
  backup: nothing stored yet (0 row(s) before)
```

**Fix.** Once the source serves the two items again (here: restart the mock without the flag),
resume the same run. A restarted mock no longer accepts the tokens it issued before, so log in with
`--force`; case 4 shows why a plain `login` is not enough.

```console
$ uv run catalog-sync mock stop --pid-file mock.pid
mock server stopped (pid 3785)
$ uv run catalog-sync mock serve --port 8766 --detach --pid-file mock.pid
mock SaaS started: http://127.0.0.1:8766
$ uv run catalog-sync login mock --form --force
credential 'mock' stored (HTTP login), expires 2026-12-07 15:16 UTC (7.0 day(s) left)
  token id: 88ffb...(16 chars)
  keys: AUTHORIZATION
$ uv run catalog-sync pull mock-materials --resume 20261130T151655Z-ebccd7
run 20261130T151655Z-ebccd7 (mock.materials): complete
  items: 24
  list   : 24 done
  detail : 24 done
  assets : 24 done
  fetched this time: 2 detail, 4 assets
$ uv run catalog-sync normalize mock-materials --out out/materials.jsonl
normalized run 20261130T151655Z-ebccd7 (mock.materials): 24 record(s) -> out/materials.jsonl
  issues: composition:unknown_code x3, weight_gsm:source_zero x3
$ uv run catalog-sync load --sink materials-db --input out/materials.jsonl
load -> materials-db (sqlite), written:
  inserted 2, updated 0, unchanged 22
  backup: mock.db.bak-20261130T151659758029Z (22 row(s) before)
$ sqlite3 "$CATALOG_SYNC_HOME/out/mock.db" "select count(*) from materials"
24
```

The resumed pull fetched only the two failed details and their four pictures, and the load inserted
those two and left the other 22 rows as they were. The audit log has the whole sequence:

```console
$ uv run catalog-sync audit show
TIME                             COMMAND    OUTCOME                SOURCE           RUN                      COUNTS
2026-11-30T15:16:55.753184+00:00 login      ok                     mock             -                        
2026-11-30T15:16:57.805124+00:00 pull       ok_with_failures       mock.materials   20261130T151655Z-ebccd7  asset_fetches=44, detail_fetches=24, failed_items=2, items=24
2026-11-30T15:16:58.404440+00:00 normalize  ok                     mock.materials   20261130T151655Z-ebccd7  records=22, records_with_issues=5, skipped=2
2026-11-30T15:16:58.549575+00:00 load       ok                     mock.materials   20261130T151655Z-ebccd7  absent=0, inserted=22, unchanged=0, updated=0
2026-11-30T15:16:59.194592+00:00 login      ok                     mock             -                        
2026-11-30T15:16:59.448430+00:00 pull       ok                     mock.materials   20261130T151655Z-ebccd7  asset_fetches=4, detail_fetches=2, failed_items=0, items=24
2026-11-30T15:16:59.617719+00:00 normalize  ok                     mock.materials   20261130T151655Z-ebccd7  records=24, records_with_issues=6, skipped=0
2026-11-30T15:16:59.759937+00:00 load       ok                     mock.materials   20261130T151655Z-ebccd7  absent=0, inserted=2, unchanged=22, updated=0
$ uv run catalog-sync mock stop --pid-file mock.pid
mock server stopped (pid 3841)
```

Without `--resume`, the next plain `pull` retries the two items as well: an item that never finished
pulling counts as changed ([section 10](data-contract.md#10-failures-and-isolation)). With
`catalog-sync run PROFILE`, which pulls, normalizes and loads in one command, the same failure exits
5 while the failed items stay within `--max-failed-ratio` of those fetched (default 0.10; 2 of 24 is
8.3%) and 1 above it; what arrived is loaded either way
([acceptance scenario S5](acceptance.md#the-scenarios)).

## 4. The service stops accepting the token part-way through a pull

A service can refuse a token before the expiry it states: it was revoked, the password changed, the
service rotated its keys. `--expire-after 20` makes the mock accept 20 data requests per login and
answer 401 after that, whatever the token's expiry says. A new workspace again, so that the pull has
details to request.

```console
$ uv run catalog-sync mock serve --port 8766 --expire-after 20 --detach --pid-file mock.pid
mock SaaS started: http://127.0.0.1:8766
$ export CATALOG_SYNC_HOME="$(mktemp -d)"
$ uv run catalog-sync login mock --form
credential 'mock' stored (HTTP login), expires 2026-12-07 15:17 UTC (7.0 day(s) left)
  token id: 523f6...(16 chars)
  keys: AUTHORIZATION
$ uv run catalog-sync pull mock-materials
error: GET http://127.0.0.1:8766/api/v1/materials/mat-0009 was rejected with HTTP 401: the credential is expired or not accepted. Renew it with: catalog-sync login mock --paste-curl - (paste a copied cURL command) or catalog-sync login mock --browser
$ echo $?
2
```

**How to tell.** Exit code 2 is a credential problem. The pull stopped at the first 401 and did not
retry it ([compliance.md](compliance.md#what-the-tool-does-not-do-non-evasion), "Stop on a
refusal"). The part that misleads: on this machine the token still looks valid, because
`auth status` judges a stored token by the expiry it carries, without asking the service.

```console
$ uv run catalog-sync auth status mock
credential: mock (kind mock)
state:      fresh
expiry:     expires 2026-12-07 15:17 UTC (7.0 day(s) left)
token id:   523f6...(16 chars)
renew when: fewer than 2 day(s) are left
```

The error message names the request but not the run; `runs list` and `runs show` do:

```console
$ uv run catalog-sync runs list
RUN                      SOURCE           STATUS                    ITEMS FAILED USED BY  STARTED
20261130T151700Z-3a2f8b  mock.materials   interrupted                  24      0       0  2026-11-30T15:17:00.767681+00:00
USED BY: items whose current raw data lives in that run (such a run is never purged)
$ uv run catalog-sync runs show 20261130T151700Z-3a2f8b
run:      20261130T151700Z-3a2f8b
source:   mock.materials
status:   interrupted
started:  2026-11-30T15:17:00.767681+00:00
finished: 2026-11-30T15:17:01.264220+00:00
listing:  complete
items:    24
  list   : 24 done
  detail : 11 pending, 13 done
  assets : 24 pending
cache:    39 file(s), 16.1 kB
used by:  0 item(s) whose current raw data is in this run
```

`login` makes the same judgement, so a plain `login` keeps the token the service has just refused:

```console
$ uv run catalog-sync login mock --form
credential 'mock' is still valid (expires 2026-12-07 15:17 UTC (7.0 day(s) left)); nothing to do. Use --force to log in again anyway.
```

**Fix.** Log in with `--force`, then resume the run:

```console
$ uv run catalog-sync login mock --form --force
credential 'mock' stored (HTTP login), expires 2026-12-07 15:17 UTC (7.0 day(s) left)
  token id: ddc5d...(16 chars)
  keys: AUTHORIZATION
$ uv run catalog-sync pull mock-materials --resume 20261130T151700Z-3a2f8b
run 20261130T151700Z-3a2f8b (mock.materials): complete
  items: 24
  list   : 24 done
  detail : 24 done
  assets : 24 done
  fetched this time: 11 detail, 48 assets
```

The resumed pull requested the 11 details that were pending and all 48 pictures; the 13 details that
had arrived before the 401 were not requested again. The audit log records the refused pull as
`error:AuthExpired`, without a run id, and the plain login that changed nothing as `unchanged`:

```console
$ uv run catalog-sync audit show
TIME                             COMMAND    OUTCOME                SOURCE           RUN                      COUNTS
2026-11-30T15:17:00.617425+00:00 login      ok                     mock             -                        
2026-11-30T15:17:01.266321+00:00 pull       error:AuthExpired      mock.materials   -                        
2026-11-30T15:17:02.131196+00:00 login      unchanged              mock             -                        
2026-11-30T15:17:02.288797+00:00 login      ok                     mock             -                        
2026-11-30T15:17:03.947653+00:00 pull       ok                     mock.materials   20261130T151700Z-3a2f8b  asset_fetches=48, detail_fetches=11, failed_items=0, items=24
$ uv run catalog-sync mock stop --pid-file mock.pid
mock server stopped (pid 3868)
```

The 401 message suggests `login mock --paste-curl -` or `login mock --browser`. The Mock's credential
also takes `--form`, used here. Each of them skips the login while the stored token is unexpired
unless `--force` is given (`_login` in
[`src/catalog_sync/cli_credentials.py`](../src/catalog_sync/cli_credentials.py)). Under a scheduler,
`catalog-sync schedule` reports an expired credential on every cycle and keeps going, because only a
login on the host can fix it ([command reference](README.md#command-reference)).

## Exit codes seen on this page

| Exit code | Where | Meaning |
|---|---|---|
| 1 | Case 1 (a rule for an unknown field), case 2 | The input was refused before anything was written. |
| 2 | Case 4 | The credential is missing, expired or not accepted. |
| 5 | Case 3 | The pull finished, and some items failed. |

The full table, with 3 (the failure fuse), 4 (no valid compliance declaration) and 130
(interrupted), is in the [command reference](README.md#command-reference).
