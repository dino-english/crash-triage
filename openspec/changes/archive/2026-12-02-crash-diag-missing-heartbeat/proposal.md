## Why

2026-12-02 12:05，L0 每小时告警在日报群发了一张「⚠️ 技术诊断数据缺失 · 11:00」，写 GA4 一侧「可能是上报或导出中断」，同时非零退出、`health-diag.json` 记失败（09、10、11 三个小时都判成缺失）。实际 GA4 导出没有断：当时 intraday 表每小时一万多条事件、约 2000 条 `app_diagnostic`、约 80 条接口结果事件（`api_result`），只是其中接口报错为 0 条。

原因是「数据缺失」拿**报错行**判：某一侧本小时和上一小时没有任何报错行、而前 7 天同一小时每天都有，就算断数。App 从 iOS 2.1.2、Android 2.1.1 起把诊断改发 PostHog（F75），GA4 一侧只剩旧版本用户：Android 2.1.0 的诊断设备数（UTC 0–3 点）从 11-25 的 545 台降到 12-02 的 29 台，接口报错从每小时 15–31 条降到 0–2 条。连续两小时没有人报错成了常态，这类误报会越来越多。

## What Changes

- 「数据缺失」改看**心跳行**：每个数据源每个 MYT 小时的全部接口结果事件数（成功 + 失败）。某一侧本小时和上一小时都没有接口结果事件、而前 7 天同一小时每天都有，才算断数。报错行为 0 不再触发。
- 两条小时取数查询（`diag-hourly.sql`、`diag-hourly.hogql`）各多返回一种心跳行，和报错行同一次扫描，BigQuery 不多计费。
- 心跳行存进本地新文件 `$STATE/diag/beat.jsonl`（`{h, src, events}`），不进 `hourly.jsonl`，不参与签名激增判定。
- 覆盖记录加 `beat:1` 标记：没有标记的 UTC 日（上线前取的）当作没取过，上线后首次运行自动重取前 7 天，补齐心跳基线。
- 卡片文案、6 小时去重、非零退出、按数据源各判各的，都不变。

## Capabilities

### Modified Capabilities

- `crash-perf-tech-diagnostics`：「技术诊断报错签名口径」里每小时告警的断数判据，从「有没有报错行」改为「有没有接口结果事件」，并新增一条场景：没有人报错不算断数。

## Impact

- 只改 L0：`bin/diag-hourly.sh`、`bin/lib/core/diag.sh`（`diag_need_dates` 认 `beat` 标记，`diag_missing` 的入参改为心跳行）、`bin/sql/diag-hourly.sql`、`bin/sql/diag-hourly.hogql`。L1 / L2 不变。
- 费用：日常不变（同一次扫描）。上线后首次运行一次性重取前 7 天 GA4 日表，2026-12-02 本机回放实测 7 张日表 12.11 GB、2 秒，在 40 GB 回填上限内。
- 不影响日报、周报。上线后第一轮 L0 多花一次回填的时间。
- 回退：revert 本 change 的提交，日报机 `update.sh`。旧代码不读 `beat.jsonl`，覆盖记录里多出的 `beat` 字段它也不看；`beat.jsonl` 留着无害。
- 未覆盖：日报、周报的日级断数（`diag_day_gaps`）也拿报错行判。GA4 一侧现在每天还有几十条报错，暂时不会误报；量再降下去会有同样的问题，见 change `crash-diag-day-gaps-heartbeat`。
