# catalog-sync

[English](README.md) · v0.1.0rc1 候选版 · MIT

catalog-sync 是一个 Python 命令行工具：从你们团队有账号的网页服务里取出记录，写进你们自己的数据库或
HTTP 接口。整个过程拆成三条命令，每条都可以单独重跑：

- **`pull`** 列出条目，逐条取详情和图片，所有原始响应原样存到本地。中途停了，用 `--resume`
  接着拉；以后再拉，只有变更标记变了的条目才会重新取详情。
- **`normalize`** 按一份 YAML 映射，把存下来的原始响应转成带类型的记录。它只读本地存下的响应，
  映射写错了，改完重跑就行，不用重新请求。
- **`load`** 以 `(source, source_id)` 为键，把记录 upsert 进目标端（SQLite、Postgres、JSONL、CSV，
  或通过 HTTP 送进你自己的服务）。只写映射里列出的字段，从不删行；写之前先备份，HTTP 目标端除外，
  那边的备份由接收方负责。

解析不了的值写成 `null`，并在记录的 `issues` 里注明原因，不做猜测。某个条目请求失败，就先把它排除，
其余照常入库，下次拉取时再重试。登录、拉取、规范化、入库都会记进审计日志，只记计数和 id，不记字段值。

[一步步接入一个来源](#一步步接入一个来源) · [一次运行留下了什么](#一次运行留下了什么) ·
[四种故障的复现（英文）](docs/troubleshooting.md) · [接下来看什么](#接下来看什么)

## 它不做什么

- **仓库里没有任何真实服务的连接器。** 现有的数据源只有两个：在 127.0.0.1 上提供虚构数据的
  Mock SaaS，以及读取已保存快照的 `replay`。要读你自己的服务，得写一个连接器：
  [docs/connector-guide.md](docs/connector-guide.md)（英文）从浏览器开发者工具的 Network 面板讲到第一次拉取；
  `catalog-sync new-connector` 生成的包一开始就能对着假服务跑通自带的测试。
- **连接器只适用于一类服务：网页端的数据来自 JSON 接口，而且用你自己的登录就能调用。**
  不支持的情况：请求带页面 JavaScript 算出来的签名；只有 HTML、背后没有 JSON 的站点；验证码和二次验证
  （由人来登录）；单点登录最终拿不到可以保存的令牌；推送或实时数据
  （[连接器做不到的事](docs/connector-guide.md#what-this-cannot-do)）。
- **只带两种记录类型**：`material` 和 `supplier`。其他类型要自己写 schema 文件
  （[数据契约第 1 节](docs/data-contract.md#1-entities-and-schema-versions)）。
- **已入库的行不迁移，也不删除。** 字段含义变了，目标端里已有的行保持原样
  （[第 1 节](docs/data-contract.md#1-entities-and-schema-versions)）；来源不再返回的行只报告、不删除
  （[第 12 节](docs/data-contract.md#12-re-import-retry-and-vanished-records)）。
- **合规声明只查有没有填全，不查真假。** 会发请求的数据源，配置里必须写明数据归属方、授权依据、
  看过的服务条款、请求频率上限和缓存保留期，否则直接拒绝运行。这些内容是否属实，由你负责
  （[docs/compliance.md](docs/compliance.md)）。
- **测试只用了虚构数据和 Mock SaaS。** 这里没有任何结果能说明某个真实服务可以接通
  （[docs/acceptance.md](docs/acceptance.md#what-it-proves-and-what-it-does-not)）。

## 一步步接入一个来源

下面接入 Mock SaaS，把它的 24 条物料先写进 SQLite，再送进一个 HTTP 接口，最后核对入库的行。
所有命令都于 2026-11-30 在提交 `0e0299b` 的克隆里按顺序跑过（macOS 26.5，arm64，Python 3.13，
uv 0.13.5，sqlite3 3.51），输出原样照录。run id、时间、令牌 id 和进程号在你的机器上会不一样，计数不会。

需要：Python 3.11 到 3.13、[uv](https://docs.astral.sh/uv/)、`sqlite3` 和 `openssl` 命令、本仓库的克隆，
以及空闲的 8766 和 8780 端口。所有命令都在仓库根目录、同一个 shell 里执行。

**1. 安装依赖，给这次运行准备一个工作区。**

```console
$ uv sync
$ export CATALOG_SYNC_HOME="$(mktemp -d)"
```

工作区里放原始响应、运行状态、登录凭证和审计日志。把它放在克隆目录之外：接真实来源时，
原始响应是别人的数据。

**2. 写配置。** 把下面的内容存成仓库根目录下的 `catalog-sync.toml`（这个文件已被 git 忽略）：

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

接真实来源，结构也是这几块：一个 source 块，写明用哪个连接器（`plugin`）和它的选项；一个合规声明块；
一个凭证；一个或多个目标端。所有配置项见[配置参考](docs/README.zh-CN.md#配置参考)。

**3. 启动来源并登录。** Mock SaaS 默认监听 8765，这里按配置启动在 8766。

```console
$ uv run catalog-sync mock serve --port 8766 --detach --pid-file mock.pid
mock SaaS started: http://127.0.0.1:8766
$ uv run catalog-sync login mock --form
credential 'mock' stored (HTTP login), expires 2026-12-07 15:16 UTC (7.0 day(s) left)
  token id: 8900b...(16 chars)
  keys: AUTHORIZATION
```

**4. 拉取之前先看一眼。** `inspect` 只发几个请求，什么都不存。最后两行是映射可以引用的原始字段名，
写法是 `list.<字段>` 和 `detail.<字段>`。`total` 数的是顶层文件夹里的行；24 条物料分布在下面的文件夹树里。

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

**5. 拉取、规范化、入库。**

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

`normalize` 用的是 Mock 连接器自带的映射
[`src/catalog_sync/plugins/mock/mappings/materials.yaml`](src/catalog_sync/plugins/mock/mappings/materials.yaml)，
加 `--mapping FILE` 可以换成你自己的。`issues` 那一行按种类统计它发现的问题。`out/` 已被 git 忽略；
接真实来源时，规范化文件也应写进工作区。

**6. 核对入库的行。**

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

`mat-0001` 的原始响应里写的是 `"250 gsm"` 和 `"148"`（原文见[下文](#一次运行留下了什么)），入库后是以
克每平方米和厘米为单位的数字。有 6 行带问题，和 `normalize` 打印的计数对得上。其中 3 行来源把克重写成 0，
这份映射把 0 当作“没填”（`zero_is_missing: true`），所以 `weight_gsm` 为空；另外 3 行用了纤维代码 `ZZ`，
映射的代码表里没有它，这部分成分就没有纤维名。这些行照样入库，缺的值留空，原因写在 `issues` 里
（[数据契约第 6、7 节](docs/data-contract.md#6-missing-null-empty-and-unparseable)）。

同一个文件再入库一次，什么都不会变，但写之前照样先备份了这 24 行：

```console
$ uv run catalog-sync load --sink materials-db --input out/materials.jsonl
load -> materials-db (sqlite), written:
  inserted 0, updated 0, unchanged 24
  backup: mock.db.bak-20261130T151605043245Z (24 row(s) before)
```

**7. 送进你自己的服务（HTTP）。** `http` 目标端把记录分批，以 JSON POST 到一个接口。接收方要做到哪些事
（只写请求里列出的字段；从不删除；同一个 `Idempotency-Key` 再来时，直接返回上次存下的结果）写在
[docs/platform-contract.md](docs/platform-contract.md)（英文）里。仓库自带一个照此实现、数据存进 SQLite 的
参考接收端。令牌放在环境变量里，配置里只写变量名。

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

第二次入库发出的字节完全一样，接收端直接返回存下的结果，什么也没写。

**8. 停掉两个服务。**

```console
$ uv run catalog-sync mock stop --pid-file platform.pid
mock server stopped (pid 2891)
$ uv run catalog-sync mock stop --pid-file mock.pid
mock server stopped (pid 2844)
```

两个服务的日志都写在各自 pid 文件旁边：`mock.log` 和 `platform.log`。

## 一次运行留下了什么

工作区里：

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

| 路径 | 内容 |
|---|---|
| `cache/runs/<run_id>/` | 一次拉取的原始响应：`list/`（列表行）、`detail/`（详情）、`assets/`（图片），以及 `manifest.jsonl`，记录每个文件的 sha256 和大小，每次读取都会校验。`cache purge` 删除超过该来源 `retention_days` 的运行，仍被未变条目引用的除外。 |
| `state.sqlite` | 有哪些运行、每个条目走到了哪一步；`pull --resume` 和增量拉取都读它。 |
| `credentials/mock.cred` | 保存的登录凭证，权限 `0600`。 |
| `audit.jsonl` | 每条涉及数据的命令写一行 JSON：时间、命令、结果、run id、计数、目标端。不含令牌、URL 或字段值。 |
| `out/mock.db`、`out/mock.db.bak-<时间戳>` | SQLite 目标端，以及第二次入库写入前做的备份。工具从不删除备份。 |

仓库根目录下还有 `out/materials.jsonl` 和它的伴随文件 `out/materials.jsonl.meta.json`（run id、
`mapping_sha256`、记录数、入库时允许写的字段），`load` 两个都要
（[数据契约第 2 节](docs/data-contract.md#2-the-normalized-file)）。目录布局和备份方法见
[docs/deploy.md](docs/deploy.md#where-state-and-audit-live-and-backing-up)（英文）。

每一行入库记录都能追溯到它来自的原始响应：

```console
$ sqlite3 "$CATALOG_SYNC_HOME/out/mock.db" "select raw_ref, fetched_at, source_version from materials where source_id = 'mat-0001'"
20261130T151602Z-9bebd4:mat-0001|2026-11-30T15:16:02.378422+00:00|2026-01-01T00:01:00Z
$ cat "$CATALOG_SYNC_HOME"/cache/runs/*/detail/mat-0001.json
{"code":"MOCK-0001","composition":"95%LI/5%VI","currency":"USD","id":"mat-0001","name":"Demo Plain 01","price":"44.59","supplier_id":"sup-007","supplier_name":"Mock Spinners","swatch_url":"http://127.0.0.1:8766/media/swatch/mat-0001.jpg","thumbs":[],"weight":"250 gsm","width":"148"}
```

`raw_ref` 的格式是 `<run_id>:<source_id>`。`source_version` 是来源给的变更标记，下次拉取要不要重新取这个条目，
就看它变没变（[数据契约第 4 节](docs/data-contract.md#4-provenance)）。

审计日志记的是每一步做没做、计数多少，不记具体是哪些行：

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

`compliance_sha256` 是命令运行时生效的合规声明的哈希
（[数据契约第 13 节](docs/data-contract.md#13-backups-and-the-audit-log)）。

## 出了问题怎么办

[docs/troubleshooting.md](docs/troubleshooting.md)（英文）用 Mock SaaS 复现了四种故障，触发方式是改映射、
改规范化文件、或者改 Mock 的启动参数，每种都给出命令、真实输出和修法。摘要如下：

| 看到什么 | 说明什么 | 怎么办 |
|---|---|---|
| `normalize` 多出一种问题，计数等于记录总数，比如 `width_cm:unparseable x24` | 映射规则读错了源字段 | 改好规则，重跑 `normalize`；它只读本地存下的响应 |
| `load` 退出码 1，报 `invalid record: TypeError: weight_gsm: expected number, got str` | 规范化文件在 `normalize` 之后被改过 | 改用 `normalize` 写出的那份，或重新规范化；这次什么都没写入 |
| `pull` 退出码 5，`runs show` 列出 `failed detail mat-0012: detail request answered HTTP 404` | 个别条目失败，其余已经拉到，可以入库 | 来源恢复后执行 `pull --resume RUN`，只会重取失败的条目 |
| `pull` 中途遇到 `HTTP 401`，退出码 2，`auth status` 却还显示 `fresh` | 令牌还没到标注的过期时间，服务端已经不认了 | 先 `login mock --form --force`，再 `pull --resume RUN`；不加 `--force`，`login` 会留着那个被拒的令牌 |

有一种错误完全查不出来：映射里的路径拼错（比如 `detail.wieght`），会被当成“没有这个值”，结果是 `null`，
也不记问题。改完映射，入库前先对比一下各字段的空值数量（见故障复现第 1 例）。

## 接下来看什么

- **为你的服务写连接器**：[docs/connector-guide.md](docs/connector-guide.md)（英文）。
- **一条记录里有什么**，空值和解析失败怎么写，问题代码有哪些，一次入库究竟改了什么：
  [docs/data-contract.md](docs/data-contract.md)（英文）。从原始响应到入库行的逐条对照样例在
  [examples/contract/](examples/contract/)。
- **你的 HTTP 接口要做到什么**，附完整的请求和应答：[docs/platform-contract.md](docs/platform-contract.md)（英文）。
- **全部命令和选项**、离线 `replay` 演示、Docker 一键演示（`tools/demo.sh`，本页没有运行它）和
  `catalog-sync init`：[完整使用手册](docs/README.zh-CN.md)。
- **定时运行**、Docker Compose、systemd、凭证续期：[docs/deploy.md](docs/deploy.md)（英文）。
- **合规闸门管什么**、哪些仍由你负责：[docs/compliance.md](docs/compliance.md)（英文）。

## 测试情况

提交 `0e0299b` 的 [CI 运行 40616941446](https://github.com/wangxuzhou666-arch/catalog-sync/actions/runs/40616941446)
全部通过：Python 3.11、3.12、3.13 上的 lint、类型检查和测试套件；Postgres 目标端对 `postgres:16` 的测试；
Linux、Python 3.12 上的全新安装验收，结果 `18 PASS, 0 FAIL, 0 NOT_RUN`；Docker 演示，输出
`PASS: 24 materials, 9 suppliers; 24 matching HTTP records; repeat import unchanged.`。
每个验收场景检查什么，见 [docs/acceptance.md](docs/acceptance.md#the-scenarios)（英文）；`csv` 目标端有契约测试，
但不在这些场景里（[支持范围](docs/acceptance.md#supported-scope)）。CI 会原样运行[完整使用手册](docs/README.zh-CN.md)
中英文两版里的演示代码块，不运行本页的步骤。

## 参与、安全与许可

通过 [Issues](https://github.com/wangxuzhou666-arch/catalog-sync/issues) 报告问题或提议改动：写明用的是什么来源、
什么目标端，在哪一步出错；只用合成数据，不要附真实凭证或业务记录。连接器和 PR 的规则见
[CONTRIBUTING.md](CONTRIBUTING.md)，安全问题见 [SECURITY.md](SECURITY.md)。只处理你有权访问和导出的数据，
并遵守来源服务的条款（[docs/compliance.md](docs/compliance.md)）。本项目与连接器所对接服务的厂商均无关联。
MIT 许可，见 [LICENSE](LICENSE)。
