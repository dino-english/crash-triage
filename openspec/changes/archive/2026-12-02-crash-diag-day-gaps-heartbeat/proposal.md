## Why

日报、周报「技术诊断报错」一节的日级断数（`diag_daily_gaps`）和每小时告警原来的判据是同一个毛病：拿**报错行**判。某个数据源某天 0 行报错、而前 7 天每天都有，就把这一节降级成「取数失败」。每小时那一侧 2026-12-02 已经误报（change `crash-diag-missing-heartbeat`，F77）。

日级还没误报，但在往那边走：GA4 一侧只剩旧版本用户，生产日聚合里 GA4 的报错行从 11-28 的 538 行降到 12-01 的 323 行，全部诊断事件从 11-24 的 407 万条降到 12-01 的 24 万条。等到某一天 GA4 一条报错都没有，日报当天、周报整整一周的这一节都会显示「取数失败」，而数据其实在。

## What Changes

- 日级断数改看**心跳行**：每个数据源每个 MYT 日的全部 `app_diagnostic` 事件数。某来源当天 0 条事件、而前 7 天每天都有，才算断数。报错行为 0 不再触发。
- 两条日聚合查询（`diag-daily.sql`、`diag-daily.hogql`）各多返回一种心跳行，和报错行同一次扫描，BigQuery 不多计费。
- 心跳行存进新文件 `$STATE/diag/daily-beat.jsonl`（`{d, src, events}`），取过的每一天都有一行，0 条也写 0；不进 `daily.jsonl`。
- `diag_daily_ensure` 多一步：最近 13 天里没有心跳行的日（上线前取的、文件丢了）一并补取。
- 产物内容不变：这一节的表格、激增判定、周报统计仍只读 `daily.jsonl` 的报错行。

## Capabilities

### Modified Capabilities

- `crash-perf-tech-diagnostics`：「技术诊断报错签名口径」里日报、周报的断数判据，从「当天有没有报错行」改为「当天有没有任何诊断事件」，并新增一条场景：一整天没有人报错不算断数。

## Impact

- 只改技术诊断日聚合的取数与断数判定：`bin/lib/diag.sh`、`bin/sql/diag-daily.sql`、`bin/sql/diag-daily.hogql`，`bin/lib/core/diag.sh` 只改注释。L0、崩溃 / 性能 / 放量各段不变。
- 费用：日常不变（同一次扫描）。一次性：上线后日报首跑补前 7 天心跳，GA4 8 张表 dry-run 18.6 GB；之后第一次周报再补更早的 7 天，约 19 GB（同样 8 张表量级）。都在各自 60 GB 上限内。
- 首跑那次这一节会比平时慢，其余各段不受影响。
- 回退：revert 本 change 的提交，日报机 `update.sh`。旧代码不读 `daily-beat.jsonl`，留着无害。
- 依赖：规格增量建立在 `crash-diag-missing-heartbeat` 之上，先归档那个。
