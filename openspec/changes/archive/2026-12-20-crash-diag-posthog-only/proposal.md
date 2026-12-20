## Why

GA4 后台的 BigQuery 导出设置在 2026-12-18 前后加了排除事件 `screen_view`、`app_diagnostic`（2026-12-20 用 GA4 Admin API v1alpha `properties/538991439/bigQueryLinks` 读回 `excludedEvents`）。BigQuery 里 `app_diagnostic` 从 `events_20261217` 起所有版本都是 0（12-16 还有 63,675 条），其余事件照常导出。

技术诊断的 GA4 一侧因此永久为 0，被 L0 判成「数据缺失」：12-19 05:00、11:00 与 12-20 00:00 往日报群发了 3 张橙色卡；12-20 日报的「五、技术诊断报错」整节降级成「取数失败」（PostHog 那边 346 行也没展示）。L0 每小时还在为这一侧扫一张 GA4 表，钱白花。

维护者 2026-12-20 定：技术诊断只用 PostHog。

## What Changes

- L0（每小时告警）、L1（日报）、L2（周报）、回填脚本**不再查 GA4**，新数据只取 PostHog Logs。
- 「数据缺失」（L0）与「断数」（L1 / L2）**只判 PostHog**；本地留着的 GA4 历史行不参与断数判定。
- 本地已有的 GA4 历史行（`hourly.jsonl` 15 天、`daily.jsonl` 60 天）照旧参与基线和「前 4 周未出现」，仍按平台 × 版本 × 天取设备多的一边。
- 删掉只为 GA4 存在的代码：GA4 版 SQL 模板（`diag-tables.sql`、`diag-hourly.sql`、`diag-daily.sql`、`diag-breakdown.sql`）、`SQL_DIAG_API_PRED`、`diag_pick_suffix`、GA4 取数函数与覆盖记录；回填脚本去掉 `--dry-run`、`--posthog-only`。
- L0 告警卡的分布去掉国家（PostHog Logs 没有国家，只剩 GA4 能给）；说明文字改成只来自 PostHog。

## Capabilities

### New Capabilities

（无）

### Modified Capabilities

- `crash-perf-tech-diagnostics`：数据源从「GA4 与 PostHog 二选一」改为只取 PostHog（历史 GA4 行仍作基线）；断数只判 PostHog；告警分布不再按国家。

## Impact

- 代码：`bin/diag-hourly.sh`、`bin/lib/diag.sh`、`bin/lib/core/diag.sh`、`bin/lib/posthog.sh`、`bin/lib/bq.sh`、`bin/diag-backfill.sh`、`bin/crash-daily.sh` / `bin/crash-weekly.sh`（调用参数）、删 4 个 GA4 SQL 模板；测试 `bin/test/core-diag.sh`、`fn-diag-hourly.sh`、`fn-diag-daily-fail.sh`、`fn-diag-daily-lock.sh`。
- 代价（维护者接受）：iOS 2.1.2、Android 2.1.1 之前的旧版本（12-19 约 175 台活跃设备，只算 20 台以上的版本），以及还没合入迁移、仍只发 GA4 的开发分支，它们的诊断从此看不到。
- 费用：L0 每小时少扫一张 GA4 表，L1 / L2 少扫每天两张。
- 不在本 change：support 的影响面工具 `error_impact`（另一个仓库 `daily-machine-hermes-ops` 的 change `impact-posthog-only`）；GA4 导出设置本身。
