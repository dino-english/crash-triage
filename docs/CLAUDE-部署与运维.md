# 部署与运维

> 拆分自 CLAUDE.md（crash-triage@2377dad，change `agent-config-governance` 第 8 组），逐节原样迁入。

## 代码与状态分离

| | 路径 | 说明 |
|---|---|---|
| 代码 `ROOT` | 本仓库 clone 目录 | 脚本按自身位置解析（`bin/` 的上级），**不写死绝对路径**——clone 到哪都能跑 |
| 运行数据 `STATE` | `${XDG_STATE_HOME:-~/.local/state}/crash-triage` | logs / 快照 / 历史 / 每日报告 / `path.env` / `local.env` / 生成好的 plist |

```bash
SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export CRASH_REPORT_ROOT="${CRASH_REPORT_ROOT:-$(dirname "$SELF_DIR")}"
STATE="${CRASH_REPORT_STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/crash-triage}"
```

分开的理由不是洁癖：`git clean -xfd` / 重新 clone 会连同被忽略的文件一起抹掉，而 `last-snapshot.json` 丢了会把下周所有 issue 报成新增（2026-08-07 那类事故）。

**归档 `report-index.jsonl` 也在 `$STATE`**（2026-08-20 从仓库移出）。它存不可再生的飞书文档 URL，但「入 git」这个持久化手段在这里不成立——追加它的是无人值守的生产机，**那台机器推不了 git**（无凭证），条目只会躺在工作区：`git clean` 就全没、脏工作区卡住 `pull --ff-only`、两台机器必然分叉（三样都实测踩到）。仓库里那份留作历史存档，运行时不再写入。

`REPOS_ROOT` 同样自动探测：优先运行根的**同级目录**（业务仓库通常和本仓库并排 clone，只读 fetch），没有才用 `$ROOT/repos` 隔离 clone。

## 调度：Hermes cron（launchd 为备选）

**实际调度器是 Hermes cron**（`~/.hermes/cron/jobs.json`），job 都是 `no_agent=true` + `script`：

| job | job id | 调度 | 包装脚本 |
|---|---|---|---|
| `crash-daily` | `72f0850e6688` | `30 8 * * *` | `~/.hermes/scripts/crash-daily.sh` |
| `crash-weekly` | `6d834f1f6da5` | `30 5 * * 1` | `~/.hermes/scripts/crash-weekly.sh` |
| `diag-hourly`（L0） | `01c4ed7d509e`（2026-11-26 注册） | `5 * * * *` | `~/.hermes/scripts/diag-hourly.sh` |
| `issue-comments` | `f72436a6e75d`（2026-12-27 注册） | `20 9-21 * * *` | `~/.hermes/scripts/issue-comments.sh` |

**堆栈页评论写回**（change `add-issue-stack-pages`）：
- 注册：`hermes cron create '20 9-21 * * *' --name issue-comments --no-agent --script issue-comments.sh`；包装脚本由 `install.sh` 生成，必须带 `HERMES_HOME`（堆栈页是那个应用建的，换应用读不到评论）。2026-12-27 核过：网关的 LaunchAgent 自带 `HERMES_HOME`，日报卡片的发送者就是那个应用（`cli_aaf7d7fc…`），两边一致。
- 开关：`$STATE/local.env` 的 `CRASH_REPORT_ISSUE_NOTE_WRITE=1`。不设就什么都不处理（不读评论、不写 Crashlytics），页面上也不出现写回说明。
- 写 note 用日报机 gcloud 当前登录的账号现取令牌，换账号后作者跟着变；没有写权限时不回复同事，记进日志、下个小时再试。
- 日志 `$STATE/logs/issue-comments.log`；连续 3 次没处理完就告警，之后每 13 次（约一天）再提醒一次（计数 `$STATE/.issue-comments-fails`，成功即删）。
- 2026-12-27 上线：先按台账补建 90 个历史 issue 的页（两轮共 7 分钟，一轮上限 240 秒，超了再跑一次 `link`），台账时间线 174 处旧链接一次换完。手工补建大批页时，分享设置会因时间上限没轮到，跑一次 `refresh` 补上，再看 `issue-pages.json` 里 `shared` 是不是全为 true。
- 回退：`hermes cron pause f72436a6e75d` 停写回；堆栈页本身随 `deliver.sh` 走，不受影响。

**L0 每小时诊断告警**（change `crash-tech-diagnostics`）：
- 注册：`hermes cron create '5 * * * *' --name diag-hourly --no-agent --script diag-hourly.sh`；包装脚本由 `install.sh` 生成（⚠️ `update.sh` 不生成，只在缺失时提示）。整点后 5 分钟跑，判定上一个完整 MYT 小时，并复判再往前一小时（晚到事件，复判时才达到阈值的签名发「复判补报」卡；`hits.jsonl` / `evals.jsonl` 的复判行带 `recheck:true`，`health-diag.json` 的 `recheck_sent` 是补报数）。
- 投递目标**只认** `$STATE/local.env` 的 `CRASH_REPORT_DIAG_ALERT_CHAT_ID`，未设置 → 照常计算、不投递、日志写原因，⛔ 不回落日报群。L0 自身失败的告警卡也只发这个目标，且只在「上次成功 → 本次失败」时发一次（标记 `$STATE/diag/.alerted-failure`，下次成功才删）。
- 回退：`hermes cron pause 01c4ed7d509e` 停 L0；L0 只写 `$STATE/diag/` 里的小时聚合 / 去重状态与 `health-diag.json`，⛔ 不碰 L1 / L2 的基准。停用后这些文件留着无害；彻底撤掉就删 `diag/hourly.jsonl`、`beat.jsonl`、`coverage-posthog.json`、`coverage.json`（12-20 前 GA4 一侧的）、`alerted.json`、`hits.jsonl`（⚠️ `daily*.json*` 是 L1 / L2 的日聚合，不要一起删）。
- **数据缺失**（PostHog 本小时与上一小时都没有任何接口结果事件（`api_result`，成功失败都算；本地 `diag/beat.jsonl` 的心跳行），而前 7 天同小时**每天**都有；12-20 起只判 PostHog，GA4 历史心跳行不参与，F79）时：发一张橙色「数据缺失」卡（6 小时去重），之后**非零退出**、`health-diag.json` 写 `ok:false`，不再叠加一张泛化的失败卡。spec 对这种情况的要求是「检查失败不冒充平稳」。
- **L0 停摆由 L1 卡片兜底**：`health-diag.json` 存在且超过 3 小时没跑、最近一次失败或读不出时，日报卡片加一行。cron 停了或锁残留时，L0 自己发不出任何告警。
- **投递目标 = 日报群**「Dino 崩溃 & 性能日/周报」（`oc_655033f1f85fa04f9eac25d56f056fc9`）：维护者 2026-11-27 定，同日 14:25 写进生产机 `local.env`（备份 `local.env.bak-20261127-pm`）。在此之前（11-26 16:05 ～ 11-27 14:05）发的是「Dino AI 客服测试」群 `oc_706585b425aa175d888509b372deaebe`，那个群只是测试用。⚠️ 仍然只认 `CRASH_REPORT_DIAG_ALERT_CHAT_ID`：这一行删掉就不投递，⛔ 不会自动回落到 `CRASH_REPORT_CHAT_ID`。`$STATE/diag/hits.jsonl` 记每次命中，`evals.jsonl` 记每小时接近阈值的签名（量化晚到事件），2026-12-04 汇总命中数与实际费用报维护者。

⚠️ **生产机包装脚本与 `install.sh` 模板不一致**（2026-11-26 上线 L0 时发现，是既有情况）：模板生成的 crash-daily / crash-weekly 包装会 `export HERMES_HOME`，生产机现有的那两份没有这一行。整体重跑 `install.sh` 会把这一行补进去，日报 / 周报发卡用的应用身份可能跟着变（有 `HERMES_HOME` 时 lark-cli 用 `~/.lark-cli/hermes/config.json` 的应用「Dino AI Data Assistant」）。⛔ 没核实之前不要在生产机整体跑 `install.sh`；只生成某一个包装时，抽出 `install.sh` 里对应那一段单独执行（L0 就是这么装的，见 `.claude/skills/deploy-prod/`）。

**改调度**：`hermes cron edit <job id> --schedule "<cron 表达式>"`（改完 `hermes cron list` 核对 `Next run`）。
⚠️ 非交互 ssh 里必须先 `. ~/.local/state/crash-triage/path.env; export PATH="$PATH:$HOME/.local/bin"`，否则 `hermes` 不在 PATH（它在 `~/.local/bin`，`path.env` 只含跑批要用的工具，2026-12-29 部署重写后不再带这个目录），
`update.sh` 会报「无 hermes cron 任务」——那是假故障，不是真的没注册。

⚠️ **L1 由 `0 7 * * *` 改为 `30 8 * * *`**（2026-08-27，change `crash-data-completeness` 第 4 组）。
回退：`hermes cron edit 72f0850e6688 --schedule "0 7 * * *"`。
理由：perf 分区约 23:54 UTC 落地，而 07:00(+08) = 23:00 UTC **系统性地早 54 分钟**，白白多背一天滞后。
⛔ **这个改动必须在新代码之后**，顺序反了会出假信号：旧代码用 `MAX(DATE(event_timestamp))` 取「最新可用单日」，
23:00 UTC 跑时残日还没落地、侥幸取中完整日；挪到 00:30 UTC 残日已落地，就会拿 7 小时切片去比完整天
（实测 iOS 1.5.4：残日 29 样本 P95 548ms vs 完整日 192 样本 1044ms，渲染成「−496ms ↓」的假改善，F33）。

包装脚本由 `bin/install.sh` 生成（写死 `ROOT` / `STATE` / `CHAT_ID` / `LARK_PROFILE` 后 exec 主脚本），**勿手改**——改配置重跑 `install.sh` / `update.sh`。`stdout` 重定向到 `/dev/null`：`--no-agent` 会把 stdout 原样投递，而卡片由脚本自己用 lark-cli 发。

**launchd plist 保留作弹性方案**（`bin/*.plist`，当前未装载）。必须是绝对路径，仓库里存的是带 `__ROOT__` / `__STATE__` 占位符的模板，由 `setup.sh` 按本机实际路径生成到 `$STATE/`——不手改、也不把带本机路径的脏文件写回仓库。

⚠️ **只能有一个调度器在跑**：launchd 与 Hermes cron 同时触发会双跑。卡片有幂等键不会重复，但**并发写 `docs.json` / 归档 JSONL 会互相覆盖**（脚本假设单写者）。装 plist 前先 `hermes cron pause`。

## 验收链与 check-scripts 十项

没有单元测试。验收链：`check-scripts.sh` → DRY RUN → 抽查 2–3 个数值与 Firebase 控制台对得上（[bin/INSTALL.md](bin/INSTALL.md) §6）。

⛔ `check-scripts.sh` 是**十项**检查（2026-08-23 起，change `crash-perf-functional-core`；
第 10 项 2026-09-05 加）。⚠️ **以脚本头部的清单为准**——本节曾长期列 7 条却写「九项」，
条目也与脚本不符（多了 `md2docx.py 语法`、少了第 6/7 项），2026-09-05 对齐：

1. `bash -n` 语法（递归扫 `bin/**/*.sh`）
2. **`$VAR` 紧邻多字节字符** —— 反复踩的那个坑（`"${miss:+（$miss）}"` 在 `set -u` 下报
   `miss?: unbound variable`，bash 把全角括号的字节并进了变量名）
3. **依赖方向 lint** —— 核心层不得出现取数 / 投递 / 模型 / 状态目录
4. **重复定义检测** —— 同名函数出现在两个及以上**生产**文件即失败（⛔ 不比对 `bin/test/`，
   夹具的桩本就不该收口；豁免清单以数据形式集中在脚本内）
5. **bq 直连收口 lint** —— `bq query` 出现在 `bin/lib/bq.sh` 之外即失败（豁免 `install.sh` 探活）。
   findings F5 的护栏：没有它时每个照着旧写法新增的取数函数都在扩大等价性缓存的缺口
6. **printf 格式串里的字面 %**（F22：只在运行时炸，`bash -n` 查不出）
7. **顶层「先用后定」**（F24 同源：常量/函数定义晚于使用，报错常被 EXIT trap 吞成 0）
8. **纯函数断言**（`bin/test/run.sh`）+ **全部函数级夹具**（`bin/test/fn-*.sh`，生产 shell 设置下）。
   ⚠️ 同项内还钉了两条夹具纪律（2026-09-21）：
   ⛔ 夹具里**不得出现 `exit 0`**——唯一合法结尾是 `h_summary`；缺依赖要跳过就 **`exit 77`**，
   由循环单独计数并在「✅ 全部通过」**之前**打出「⛔ 跳过不是通过」。
   起因：`fn-fetch-events-mcp.sh` 曾用 `exit 0` 静默跳过，把 429 退避等分支藏在一片 ✅ 里（盲区⑥）
9. ShellCheck（可选）
10. **过期论断 lint** —— 已登记的、已被订正的结论不得复活。⚠️ 能力边界：只认**登记在册**的，
    认不出没登记的；它防的是「同一条已知错误结论再次复活」，不是「发现新的错误结论」。
    起因：「Android 未采用提交约定」这条 2026-09-01 已订正的结论在仓库里留了三份拷贝，
    09-05 修了两处漏了第三处，而漏掉那处最贵——L2 跑了扫描器、拿到 4 条 Android 命中后扔掉。

外加可选的 ShellCheck（未安装则跳过，不影响退出码——生产机不该为开发期工具多一项装机步骤）。

⚠️ **必须递归扫描 `bin/**/*.sh`**。早先只扫 `bin/*.sh`，于是 `bin/lib/` 与 `bin/test/` 下的新代码
**完全不受任何检查**——实测第一个放进 `bin/test/` 的脚本就带着 `$SCRIPT（` 通过了自检、运行时才炸；
改递归后立刻抓出 6 处。

### 运行数据布局（`$STATE/`，均不入库）

```
$STATE/                          # ${XDG_STATE_HOME:-~/.local/state}/crash-triage
├── issues/<32位id>.json         事实层：崩溃事件详情，一次抓永久留，不参与清理
├── ledger/LEDGER.md             台账本地源（L2 产出，同步飞书）
│   ├── dispositions.json        ⛔ **人工资产**：issue 处置结论，人工独占写入、跑批只读
│   └── snapshots/               历史专项快照 md（从仓库移入）
├── runs/<日期>/{L1,L2}/<时刻>/  跑批产物（物证），保留 30 天，附 latest 软链
├── reports/<日期>-{daily,weekly}.md  报告 markdown 本地副本，保留 90 天
├── backup/                      不可再生内容的备份，⛔ 不自动清理
│   └── dispositions/            ⚠️ 唯一有自动写入者的子目录：L2 收尾落结论存储副本
│                                （其余仍是人手放的：corrupt-issues-* 是隔离区不是备份）
├── logs/                        保留 60 天，**整目录按 mtime 清**（含 bq-stderr-<TS>.log）
├── audit/                       审计事件流，每次跑批一个 JSONL（查询的表、行数、耗时、退出码都在这里）
├── publish/                     每次运行 rm -rf 重建的投递目录
├── diag/                        技术诊断（change crash-tech-diagnostics），见下表
│   ├── hourly.jsonl / beat.jsonl / alerted.json / hits.jsonl / evals.jsonl / last-*.json（含 last-card-recheck.json）   L0 每小时告警
│   ├── coverage-posthog.json                                                   L0 的覆盖（coverage.json 是 12-20 前 GA4 的，不再读写）
│   └── daily.jsonl / daily-beat.jsonl / daily-coverage-posthog.json（daily-coverage.json 同上）   L1 / L2 的日聚合
├── path.env                     setup.sh 探测生成（只有 PATH），install.sh / update.sh 每次覆写
├── local.env                    机器本地配置（CRASH_REPORT_CHAT_ID / CRASH_REPORT_DIAG_ALERT_CHAT_ID / CRASH_REPORT_POSTHOG_API_KEY / CLAUDE_CODE_OAUTH_TOKEN / CRASH_REPORT_ISSUE_NOTE_WRITE，600），**人手写，脚本永不覆写**
└── *.json                       基准文件，**保持顶层不动**（见下表）
```

三条约定（都是踩过的坑）：

- **顶层只放基准文件**，跑批中间产物一律落 `runs/<日期>/L1/<时刻>/`。`index-render.md` 的路径要交给 `deliver.sh`，而 `publish/` 下次跑批即被 `rm -rf`，放 `runs/` 补投时才找得到。基准文件不进子目录是因为丢失后果严重（`docs.json` 丢 → 新建整套重复飞书文档；`last-snapshot.json` 丢 → 全部 issue 报成新增），保持原位 = 零迁移风险。
- **清理不能按文件名前缀分网**：L1 只删 `daily-*.log`、L2 只删 `weekly-*.log`，`bq-stderr-*.log` 从两张网中间漏过去永不清理。现按 `find "$STATE/logs" -type f -mtime +60` 整目录清。同理 L2 那条 `snapshot-*.json` 遗留清理必须带 `-maxdepth 1`，否则递归进 `runs/` 与 `backup/`。
- ⚠️ **`path.env` 是新名**（旧 `config.env`——它是探测结果缓存不是配置，叫 config 会诱导人把真配置写进去然后被覆写）。读取端的 `config.env` 回落分支**已于 2026-08-21 全部移除**（提交 `93bbb72`），现在只剩 `setup.sh:48` 的 `rm -f "$STATE/config.env"` 清理旧文件。

| 文件 | 作用 |
|---|---|
| `daily-snapshot.json` | issue 生命周期判定基准 + 当日版本集回溯。核心键是 `issue_seen: {"<32位id>": "<末次出现日期>"}`，**数据源是 BigQuery issue id**，随 `HISTORY_KEEP`(90 天) 滚动清理（末次出现早于保留期起点即丢弃）。⚠️ 同文件里的 `ios_ids` / `android_ids` 来自 MCP 且**长期为空数组**，是迁移前的遗留字段，生命周期判定已不读它们。⚠️ 判「上一轮」取 `issue_seen` 里的**最大日期**而非「昨天」——漏跑一天时按「昨天」会把所有 issue 误判成回归。基准为空时**只建基线不标新增**。 |
| `metrics-history.jsonl` | 天级单日值滚动 **90 天**（`HISTORY_KEEP`，**按版本存储**）；无 `versions` 键的旧口径行读取时自动丢弃并提示 |
| `perf-history.jsonl` | L2 性能周维度趋势，滚动 **12 周**（`PERF_HISTORY_KEEP`，约一季度）；WoW 对比的基准 |
| `weekly-metrics.jsonl` | L2 主力版本崩溃率、crash-free、ANR、非致命的周环比基准（没有会话、设备和性能字段） |
| `issue-seen.json` | 台账生命周期基准（每条 issue 的首次纳入、最近一次出现）。⛔ 丢了无法重算，首次纳入日期会全部变成当天 |
| `docs.json` | 文档台账：决定覆盖还是新建。带日期后缀的键保留 90 天（`DOC_KEEP_DAYS`），`index` / `ledger` 无日期后缀、永不清理 |
| `folders.json` | 目录 token 缓存，按 profile 隔离 |
| `issue-pages.json` | 堆栈页台账：`<平台>\|<32位id>` → 页面链接、各段指纹、已处理的评论。丢了会重建一套页，旧页还能打开但不再更新。自测投私聊时用另一份 `issue-pages-test.json` |
| `report-index.jsonl` | 历次日报/周报的飞书文档 URL，索引页据此渲染归档表；**不可再生**（飞书端无法枚举本 bot 文档），2026-08-20 从仓库移入 |
| `last-snapshot.json` | L2 变化检测基准；**首跑无基准时只建基线不报新增**（否则刷一屏「新增」）。⚠️ **提升在 `NO_DELIVER` 闸门之前**（`crash-weekly.sh` 的 `cp "$SNAP_NEW" "$SNAP_LAST"`），所以「跑两次对比产物」这个验收方法在 L2 上不成立——第二次会看到零变化。测试前先备份它 |
| `health-daily.json` / `health.json` / `health-diag.json` | L1 / L2 / L0 的健康状态 |
| `diag/hourly.jsonl` + `coverage-posthog.json` | L0 的小时聚合（签名 × 平台 × 版本，保留 15 天）与「各 UTC 日何时取、带不带心跳行」；同目录 `beat.jsonl` 是每来源每小时一行的心跳（全部接口结果事件数，断数判定用，同样保留 15 天；单独丢了它，下次运行也会重取前 7 天）。丢了不致命：下次运行自动从 PostHog 回填前 7 天（不计费，⛔ 不当作基线 0）；12-20 前的 GA4 历史行补不回来（GA4 已不导出这个事件），换机时一起带走 |
| `diag/coverage.json` / `daily-coverage.json` | 12-20 前 GA4 一侧的覆盖记录，change `crash-diag-posthog-only` 起不再读写，留着无害。本地行带 `src` 区分来源，GA4 历史行（`src=ga4` 或没有 `src`）仍参与读取时的二选一，写入只写 `src=posthog` |
| `diag/alerted.json` | L0 去重状态 `{签名: {sent, first, last}}`。丢了 → 正在持续的激增会再发一张卡 |
| `diag/daily.jsonl` + `daily-coverage-posthog.json` | L1 / L2 的技术诊断日聚合（全版本，保留 60 天）。同目录 `daily-beat.jsonl` 是日级心跳（每来源每天一行：当天全部 `app_diagnostic` 事件数，0 条也写 0），日级断数只看它；丢了会自动补：日报补前 7 天（PostHog，不计费），周报再补到前 13 天。L1 每天重取前一日、缺历史自动补；周报「前 4 周未出现」靠它。生产机首次启用前一次性回填过 **35 天**，覆盖周报「前 4 周」（2026-11-26，当时含 GA4，计费 47.41 GB，写入 19507 行）。12-20 起 `bash bin/diag-backfill.sh <天数>` 只补 PostHog、不计费 |
| `ledger/dispositions.json` | issue 处置结论（`issue_id` → `{first_seen, disposition, note}`，键跨 `error_type` 统一）。⛔ **不可重算的人工资产**：人工独占写入，跑批只读、前后逐字节一致。**L2 收尾自动落副本到 `backup/dispositions/`**（内容变化时才落，落后 `cmp` 校验；失败只告警不中止跑批）。⚠️ 它防的是误覆写 / 误删 / 损坏，⛔ **防不住整台机器丢失**——异地那一层仍靠人工 scp。⚠️ 它是 NON_FATAL 现状表人工结论的**唯一**存续途径——那张表是按受影响安装取头部的滚动榜单，旧做法「从上一版表格解析再写回」在行掉榜时就把结论丢了。⛔ 不在 `$STATE` 里就等于永久丢失，**必须与 `last-snapshot.json` 同级纳入备份**（`git clean -xfd` / 换机都会抹掉）。文件缺失 → 降级渲染 + 标注；⛔ 内容损坏 → 台账本轮不更新且整跑非零退出，绝不以空结论覆写 |

旧口径周报归档 `ledger/weekly-index.jsonl` 由 `build_index()` 读时与 `report-index.jsonl` 合并，避免历史断链。

**归档的异地备份靠人工**，不在关键路径上——想留一份进 git 就手工拷回仓库提交：

```bash
scp dino911@dino911s-mac-mini:.local/state/crash-triage/report-index.jsonl reports/
```

生产机推不了 git，所以不能指望它自己备份；这条命令在有凭证的机器上跑。

⚠️ **2026-09-28 补**：`dispositions.json` 的**本机**副本已由 L2 跑批自动维护
（`backup/dispositions/`，内容变化才落 + `cmp` 校验）。⛔ 但那只解决误覆写与误删——
下面这条异地拷贝**仍然必须人工做**，机器整台丢了本机副本跟着一起没。

⛔ **`ledger/dispositions.json` 与 `report-index.jsonl` 同属「丢了就没了」那一档**，且它比归档更贵——
归档至少还能从飞书文档里一条条抄回来，处置结论是人看了钻取报告之后的判断，**没有任何地方能重算**。
换机 / 重装 / `$STATE` 重建时必须一起带走：

```bash
scp dino911@dino911s-mac-mini:.local/state/crash-triage/ledger/dispositions.json "$STATE/ledger/"
```

⚠️ 清理派生数据（缓存、快照、`runs/`）时 ⛔ 不得连带它——它不是派生产物。

## 部署实例：飞书侧固定资源

租户 / 应用 ID、文件夹 token、固定文档 URL、scope 现状、不要删的历史文档、`docs.json` /
`folders.json` 的键格式——**这些是这套部署独有的查阅型事实，不是代码**，已移到
[bin/INSTALL.md §12](bin/INSTALL.md)。运行时它们缓存在 `$STATE/docs.json` 与
`$STATE/folders.json`（机器本地、不入库），INSTALL.md 那份是缓存丢失 / 换机器时的兜底。

改代码时只需记住三条：

- ⚠️ **open_id 按 app 隔离**，跨 app 用报 `99992361`。群 ID（`oc_`）是租户级的，不受影响。
- ⚠️ **两台机器的 `docs.json` 指向同一份索引页与台账**，所以开发机跑一次就会覆盖群里那份。
  `deliver.sh` 据此设了自测闸门：投 `ou_` 时跳过归档 / 索引页 / 台账同步。
- **投递目标由机器决定，不由命令决定。** 每台机器在 `$STATE/local.env` 写自己的
  `CRASH_REPORT_CHAT_ID`（开发机 `ou_` 私聊，**只有生产机填 `oc_` 群**）。该文件人手写、
  脚本永不覆写；加载点在三个入口**解析 `CHAT_ID` 之前**，普通赋值会盖掉命令行传入的同名
  环境变量——所以 `CRASH_REPORT_CHAT_ID=oc_… bash bin/crash-daily.sh` 在开发机上仍只发私聊。
  `deliver.sh` 另用它压过 manifest 里的 `chat_id`（不一致时打印一行），挡住拿别处的 manifest
  在本机补投。样例见 [bin/local.env.example](bin/local.env.example)。起因是 2026-08-20 一次测试
  命令行直接写了正式群 ID。


## 链路对照（拆分前 CLAUDE.md「这是什么」全表）

三条独立链路（详见 [bin/INSTALL.md](bin/INSTALL.md) §0）：

| | L0 诊断告警 `diag-hourly.sh` | L1 日报 `crash-daily.sh` | L2 周报 `crash-weekly.sh` |
|---|---|---|---|
| 定时 | 每小时 :05（Hermes cron，2026-11-26 起） | 每天 08:30（Hermes cron） | 每周一 05:30（Hermes cron） |
| 数据源 | `app_diagnostic`：PostHog Logs | BigQuery（crashlytics / sessions / performance）+ `app_diagnostic` 一节（PostHog Logs） | BigQuery（`fetch-snapshot-bq.sh`）+ git 反查 + `app_diagnostic` 一节（PostHog Logs） |
| 用不用模型 | 否 | 否（`fetch-snapshot.sh` light 对照除外） | **数据层否**；仅分析层（`report.md` 根因/方案）用模型，失败只降级 |
| 职责 | 接口类签名每小时激增告警，只给分布不给结论 | **高频数据呈现**，不做分析、不碰结论 | **分析与结论沉淀** |
| 产出 | 命中时一张告警卡（目标只认 `CRASH_REPORT_DIAG_ALERT_CHAT_ID`） | 群卡片 + 日报 + 索引页（**不含台账**，change `crash-ledger-l2-ownership`） | 周报文档 + 群卡片 + 索引页归档 + **台账同步** |
| 性能 | — | 日维度当期值 | 周维度趋势 + WoW（不出根因） |
| 版本口径 | 不按版本过滤（签名级，分布里列版本） | **只统计最新 2 个版本**（按版本号），按版本分列 + 版本间对比 | **主力版本**（近 7 天会话量 top2） |

**三条链路都只读业务仓库，不 commit / 不 push / 不改业务代码。**

## 常用命令（完整版，含 SQL 手工验证示例）

## 常用命令

```bash
# DRY RUN（投递目标由 local.env 定，不用传 CHAT_ID；ROOT 自动探测）
CRASH_REPORT_DRY_RUN=1 bash bin/crash-daily.sh
CRASH_REPORT_DRY_RUN=1 bash bin/crash-weekly.sh

# ⚠️ DRY_RUN 在打完卡片预览后就 exit 0，**跑不到 build_index / manifest**。
#    要验索引页或投递清单，用 NO_DELIVER（走完整链路，只是不投）：
CRASH_REPORT_NO_DELIVER=1 bash bin/crash-daily.sh

# ⚠️ 整跑要 5 分钟以上。别给它设短超时——进程被信号杀掉会触发 ERR trap，
#    把「被杀」当成故障告警发出去（2026-08-20 因 2 分钟超时误报进群）。

# 单条 SQL 手工验证（占位符走 q_render，漏传当场失败；先 --dry_run 看扫描量，再去掉它真跑）
. bin/lib/query.sh; SQL_DIR=bin/sql
q_render perf-screens.sql LIMIT=10 TABLE=dino-english-497507.firebase_performance.com_prime_dino_english_IOS \
    LCD_START=2026-12-17 LCD_END=2026-12-19 VERSIONS='"1.5.4"' | bq query --use_legacy_sql=false --dry_run

# 装机 / 换机后重探工具路径（换过 node/brew 位置后必须重跑，否则 cron job 起不来）
bash bin/setup.sh

# 一键装机（探路径 + 授权自检 + 生成 wrapper + 注册 cron）／更新（拉代码 + 重探 + 自检）
bash bin/install.sh
bash bin/update.sh

# 改脚本后的唯一自动检查，写完立刻跑
bash bin/check-scripts.sh

# 事实层缓存的产物断言（prompt 类代码唯一可靠的测试形式）
FACT_CACHE_BASELINE=<跑批前的 issues 快照目录> bash bin/test/assert-fact-cache.sh

# 运维
hermes cron list                                # 四个 job（crash-daily / crash-weekly / diag-hourly / issue-comments）的调度 / 上次状态
hermes cron edit <job_id> --schedule '<分 时 * * *>'   # 改时间（job id 见 list 与上方调度表；crash-daily 现行 30 8 * * *）
hermes cron pause <job_id>                      # 停掉
STATE="${XDG_STATE_HOME:-$HOME/.local/state}/crash-triage"
cat "$STATE/health-daily.json"                  # L1；L2 是 health.json，L0 是 health-diag.json
ls -t "$STATE/logs" | head                      # 日志保留 60 天
sqlite3 ~/.hermes/cron/executions.db \
  "SELECT job_id,status,claimed_at,finished_at FROM executions ORDER BY claimed_at DESC LIMIT 5;"
```

> ⚠️ `hermes cron run <id>` 手工触发**可能打印 `Ran now: failed`**，与实际成败无关——Hermes 后台派发路径只设 `executed=True` 却漏设 `execution_success`（`tools/cronjob_tools.py:1347` vs `hermes_cli/cron.py:476`）。**以 `executions.db` 的 status 和脚本日志为准**，别追这个假故障（2026-08-18 踩过；2026-12-29 补发日报那次打印的是 `succeeded`，与实际一致）。

### 补发

维护者叫补发日报 / 周报，这句话就是授权：检查过了直接发，不再要第二次确认（2026-12-29 定）。

1. **能不能补**：日报机上没有跑批在跑；错开整点任务（:05 告警、:20 评论写回），日报约 8～9 分钟。线上代码部署前已经验过，⛔ 不为补发再在维护者的机器上整跑一遍。
2. **触发**：在日报机上跑，用 Hermes 触发（会留执行记录，并带上发卡要用的 `HERMES_HOME`；⛔ 不能 ssh 直接跑脚本，缺这个变量，lark-cli 报 `not_configured`、发不出卡）：

   ```bash
   ssh -o BatchMode=yes dino911s-mac-mini 'export PATH=$HOME/.local/bin:/opt/homebrew/bin:/usr/bin:/bin; CRASH_RESEND=1 hermes cron run 72f0850e6688'
   ```

   ⚠️ 手工触发的跑批挂在这条 ssh 连接下面（不在网关进程里），放后台任务跑，发完之前不要断开连接。
   `CRASH_RESEND=1` 是给 `.claude/hooks/guard.py` 看的标记（R4 只放行带标记的日报 / 周报两个 job），脚本不读它。没人叫补发时⛔不要加。
3. **会发生什么**：群里多一张新卡片（旧卡片还在），当天文档原地覆盖、链接不变，历史按天覆盖不重复。
4. **核对**：`executions.db` 状态、`health-daily.json`、新日志、群里的卡片、读回文档。

⚠️ **周报原样重跑会丢「新增」**：周报跑完已把 `last-snapshot.json` 换成本周的，再跑就是拿本周比本周。补发周报前先把它换回上周那份（上周跑批的 `snapshot.json`，在 `$STATE/runs/<日期>/L2/<时刻>/`）；找不到就先告诉维护者「新增」会是空的。
