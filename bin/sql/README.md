# SQL 片段

日报、周报、台账用的 BigQuery 查询，每个文件一个指标块。

## 占位符约定

脚本用 `q_render` 替换后再喂给 `bq query`：

| 占位符 | 替换为 | 示例 |
|---|---|---|
| `{{TABLE}}` | 完整表名 | `dino-english-497507.firebase_performance.com_prime_dino_english_IOS` |
| `{{DAYS}}` | 回看天数（崩溃 / 会话类 SQL） | `1`（日报）/ `7`（周报） |
| `{{LCD_START}}` / `{{LCD_END}}` | 性能 SQL 的完整日窗口起止（`YYYY-MM-DD`） | `2026-12-17` / `2026-12-19` |
| `{{DAY}}` | `daily-perf-1d.sql` 的单日 | `2026-12-19` |
| `{{SLOW_MS}}` | 慢启动阈值（仅 `perf-startup-by-os.sql`） | `2000` |
| `{{VERSIONS}}` | 版本白名单（**带引号的逗号列表**，非裸值） | `"1.5.4"` / `"1.5.4","1.5.3"` |
| `{{WINS}}` | 窗口天数清单，升序（仅 `perf-windows.sql`） | `1,3,30` |
| `{{LIMIT}}` | 返回条数上限（排行类 SQL；`perf-screens.sql` 生产传 1000 取全部页面，超过 100 要同时设 `BQ_MAX_ROWS`） | `10` |
| `{{MIN_SESSIONS}}` | 已停用：没有 SQL 再用它过滤，传了也不起作用 | — |
| `{{ERROR_TYPES}}` | 错误类型白名单（仅 `crash-dimensions-nodenom.sql`）⚠️ iOS 须传 `'NON_FATAL'`——实测 iOS 60 天仅 5 次致命崩溃，按致命口径出来是空表 | `'FATAL','ANR'` |

⚠️ 替换统一走 `bin/lib/query.sh` 的 `q_render`（Python 字面替换，漏传占位符当场失败），不用 sed：

```bash
. bin/lib/query.sh; SQL_DIR=bin/sql
q_render perf-screens.sql LIMIT=10 TABLE="$TBL" LCD_START=2026-12-17 LCD_END=2026-12-19 VERSIONS='"1.5.4"' \
  | bq query --use_legacy_sql=false --dry_run
```

⛔ **查新表先看分区方式**（F82）：`bq show --format=json <表> | jq .timePartitioning`。有 `field` 就按那一列过滤；没有（性能表就是）要过滤 `_PARTITIONDATE`，否则日期条件裁不掉分区、每条扫全表。写完用 `--dry_run` 对比加不加日期条件的字节数，相同就是没裁剪。

## 版本过滤：两套字段路径，谓词写在 SQL 文件里

版本字段在三个数据集里路径不同，**不可共用一套谓词模板**（bq 实测 schema）：

| 数据集 | 字段路径 |
|---|---|
| `firebase_performance` | `app_display_version`（顶层 STRING） |
| `firebase_crashlytics` | `application.display_version`（RECORD 嵌套） |
| `firebase_sessions` | `application.display_version`（RECORD 嵌套） |

因此脚本只替换 `{{VERSIONS}}` 的**值**，`IN (...)` 谓词与字段路径由各 SQL 文件自己写——
让「哪张表的版本字段叫什么」这个知识留在知道表结构的地方。

## 文件

| 文件 | 指标 | 数据源 |
|---|---|---|
| `perf-screens.sql` | 页面慢帧率 / 冻结帧率 | `firebase_performance` |
| `perf-windows.sql` | 判定版本的性能指标，一条查询取回多个窗口（日报、周报健康度的最近完整日 / 30 天，和日报退化比较的 3 天）；占位符 `WINS` 是升序的天数清单 | `firebase_performance` |
| `perf-network.sql` | 自家 API 的 P50/P95 延迟与错误率 | `firebase_performance` |
| `perf-traces.sql` | 启动耗时等自定义 trace | `firebase_performance` |
| `crash-issue-stacks.sql` | 指定 issue 的代表堆栈与影响范围（堆栈页用；占位符 `PLAT` / `TABLE` / `DAYS` / `IDS`） | `firebase_crashlytics` |
| `sessions-by-version.sql` | 各版本会话数 / 设备数（**修复验证的分母**） | `firebase_sessions` |
| `crash-issues.sql` | 致命崩溃 issue 聚合（issue_id / title / 事件数 / 最新时间戳） | `firebase_crashlytics` |
| `crash-issue-windows.sql` | 指定 issue 的 24 小时 / 7 天 / 30 天次数与台数、每日次数、集中度（全部版本） | `firebase_crashlytics` |
| `crash-rate.sql` | 崩溃率（分子 `firebase_crashlytics` 事件数 / 分母 `firebase_sessions` 会话数） | 双表 |
| `crash-error-types.sql` | 三类事件的事件数 / 受影响安装数 / **前后台分布**（一次查询取三类；归一化表达式**全仓只此一处**） | `firebase_crashlytics` |
| `crash-dimensions-nodenom.sql` | 无分母维度（页面 / 内存档等 sessions 表没有的维度）——⛔ **永远不给率**，⚠️ 列序与 `crash-dimensions.sql` 不同 | `firebase_crashlytics` |
| `crash-nonfatal-issues.sql` | NON_FATAL issue 聚合（含 `subtitle`，见下方注意） | `firebase_crashlytics` |
| `latest-versions.sql` | 版本清单解析（**日报唯一版本源**，返回候选版本 + 会话/设备数） | `firebase_sessions` |

### `error_type` 三类，不要用 `is_fatal` 代替

`is_fatal = TRUE` **等价于** `error_type = 'FATAL'`。ANR 与 NON_FATAL 的 `is_fatal` 都是 FALSE——
崩溃系 SQL 沿用致命过滤，会让这两类**整体不可见**（2026-08-22 前一直如此）。

实测分布（近 14 天）：

| 平台 | FATAL | ANR | NON_FATAL |
|---|---|---|---|
| Android | 105 | 93 | 131 |
| iOS | 4 | **无此行** | 1020 |

iOS 系统层无 ANR 概念，数据源不产出该类事件——渲染处必须写「无此概念」，不能留空或填 0。

### ⚠️ NON_FATAL 必须取 `issue_subtitle`

iOS 的 NON_FATAL `issue_title` **恒为 Crashlytics SDK 的包装帧**
（`FIRCLSNonFatalError.m - -[FIRCLSNonFatalError initWithError:...]`），top issue 三条标题一模一样、
零区分度；信息全在 subtitle（`DinoEnglishKit.SafeDecodeFallback (1)` / `com.apple.coreaudio.avfaudio (-50)`）。

Android 两者互补：title 是位置（`MicrosoftRecognizer.releaseRecognizerLocked`）、
subtitle 是异常类型（`java.util.concurrent.TimeoutException`）。故两列都出，渲染层分列呈现。

同一 `issue_id` 可能有多个 subtitle（实测 iOS 一个 issue 有 3 个错误码变体），
按 issue_id 分组、subtitle 取 `APPROX_TOP_COUNT` 的头部——**不用 `ANY_VALUE`**，
它可能挑中只出现一次的边缘变体，让读者以为那是主要形态。

## 阈值说明（Firebase 定义，非我们设的）

- **慢帧**：单帧渲染 > 16ms
- **冻结帧**：单帧渲染 > 700ms（用户直接可感知的卡死）

## 待补

- 崩溃率升级为 crash-free：**会话率可做**（`firebase_session_id` 覆盖率近 100%），见 change `crash-free-session-rate`；
  **用户率在 BigQuery 里算不出**——`crashlytics.installation_uuid`（64 字符十六进制）与 `sessions.instance_id`（22 字符 base64url）
  是两个 ID 体系，实测 JOIN 匹配 0 行；全版本的用户率取自 Firebase 接口（`bin/fetch-console-stats.py`）。当前崩溃率保持「事件数/会话数」口径不变。
- `firebase_crashlytics` 目前只有 REALTIME 表（行数少，可能仍在回填），若后续出每日批表需复评 D3。
