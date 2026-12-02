## 1. 实现

- [x] 1.1 `diag-hourly.sql` / `diag-hourly.hogql`：`UNION ALL` 心跳行（`code = '__beat__'`，events = 该小时全部接口结果事件数）
- [x] 1.2 `diag-hourly.sh`：取数后把心跳行分出来存 `beat.jsonl`（`{h, src, events}`，`upsert_hourly` 加目标文件参数）；`win_rows <小时> <文件>`；`diag_missing` 传心跳行；`write_coverage` 记 `beat:1`
- [x] 1.3 `core/diag.sh`：`diag_need_dates` 把没有 `beat:1` 的日期算作要取；注释同步

## 2. 测试

- [x] 2.1 `core-diag.sh`：覆盖记录没有 `beat` 标记 → 要取
- [x] 2.2 `fn-diag-hourly.sh`：夹具两边加心跳行；① 断言心跳行的存法、不进签名判定、coverage 带 `beat:1`；① 另断言 `hourly.jsonl` 里没有心跳行；新增 ⑦a「当天 GA4 一条报错都没有、接口结果事件照常有 → 不判缺失」；⑦「整段无数据 → 数据缺失」照旧通过。95 项全过
- [x] 2.3 变异：`diag_missing` 的入参改回 `hourly.jsonl` → ⑦a 四项变红（同时 ⑦ 变红，因为 ⑦a 之后状态不同），还原后全绿
- [x] 2.4 `check-scripts.sh` 全部通过
- [x] 2.5 用生产 `$STATE/diag` 只读副本在本机回放 2026-12-02 11:00（不投递）：自动回填 7 天（GA4 1177 行、PostHog 529 行），判定「数据 ok」、退出码 0（生产当时判缺失）。心跳行 GA4 08–11 点为 80 / 79 / 92 / 106，与同时段直接查 BigQuery 的 80 / 79 / 90 / 80 对得上（10、11 点多出的是晚到事件）；PostHog 为 487 / 737 / 464 / 771
- [x] 2.6 回归：11-30 这个 UTC 日的报错行，生产旧文件与新代码重取各 147 行，GA4 一侧逐行相同；PostHog 有 4 行各多 1 条事件（生产是 12-01 08:06 取的，推测是之后晚到的日志）
- [x] 2.7 反向（真实数据）：副本里删掉 GA4 当天 10、11 点的心跳行，`diag_missing` 返回 `ga4`；不删返回空
- [x] 2.8 新旧 SQL dry-run 字节数相同（8 张日表 15,337,052,869 字节）
- [x] 2.9 回退实测（生产副本，2026-12-02）：初版把心跳行存在 `hourly.jsonl`，旧版 `diag_evaluate` 读到会报 jq 错误 → 改存 `beat.jsonl`。改后依次跑：新代码判 11 点（回填，数据 ok）→ 新代码重跑同一小时（不再回填）→ 旧代码（HEAD）判 12 点（rc=0，数据 ok）→ 新代码判 12 点（rc=0，不回填）
- [x] 2.11 独立只读审查（2026-12-02）：#1 `beat.jsonl` 丢了而 coverage 还带 `beat` 标记时断数静默不报 → 开跑时文件不存在或为空就不认那些标记、重取前 7 天（夹具 ⑦b，变异后 4 项变红）；#2 EXIT trap 补 `.rows.$$.json.b.r`；#3 用最终代码和干净的生产副本重做 2.5–2.7，结果相同（回放 11 点数据 ok；11-30 报错行 GA4 零差异、PostHog 4 行；删心跳后报 `ga4`），另测删掉 `beat.jsonl` 后重跑会重取、再跑不重取。夹具 99 项全过，`check-scripts.sh` 全部通过
- [x] 2.10 首次回填的实际计费（本机回放那次，`JOBS_BY_USER`）：7 张日表一条查询 12.11 GB、2 秒；当天 intraday 0.04 GB

## 3. 文档与上线

- [x] 3.1 docs/CLAUDE-部署与运维.md、docs/CLAUDE-架构与数据口径.md、docs/CLAUDE-失效模式登记.md（F77）、crash-oncall agent、morning-verify skill 同步
- [x] 3.2 提交、推送（super 与 origin）；日报机 `update.sh`（与 change `crash-diag-day-gaps-heartbeat` 同一次提交、同一次上线，维护者 2026-12-02 同意；上线结果记在维护者会话里）

部署后监控（不挡归档）：上线后第一轮 L0 自动回填前 7 天，日志应出现「本地基线（GA4）缺 UTC 日 … → 回填」，之后各轮「前 7 天同小时基线完整」。
