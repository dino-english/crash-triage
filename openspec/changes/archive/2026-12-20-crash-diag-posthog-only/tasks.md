## 1. 实现

- [x] 1.1 `core/diag.sh`：`diag_missing`、`diag_day_gaps` 只判 `posthog`；删 `diag_pick_suffix`；`diag_card` 分布去掉国家、脚注改成只来自 PostHog；注释同步
- [x] 1.2 `diag-hourly.sh`：删 GA4 取数（`fetch_days`、`coverage.json`、GA4 回填、分布查询的 GA4 一半）；不再 source `bq.sh`、不 `bq_init`
- [x] 1.3 `lib/diag.sh`：删 `diag_daily_fetch` 与 GA4 覆盖记录；`diag_daily_ensure` 只补 PostHog，去掉计费上限参数；`crash-daily.sh` / `crash-weekly.sh` 调用处同步
- [x] 1.4 `diag-backfill.sh`：只补 PostHog，去掉 `--dry-run`、`--posthog-only`
- [x] 1.5 删 `bin/sql/diag-{tables,hourly,daily,breakdown}.sql` 与 `bq.sh` 的 `SQL_DIAG_API_PRED`；`posthog.sh` 的注释与 `diag_ph_note`同步（`bin/sql/README.md` 没列诊断 SQL，不用改）

## 2. 测试

- [x] 2.1 `core-diag.sh`：GA4 心跳缺失不再判断数；PostHog 照常判；卡片分布不带国家
- [x] 2.2 `fn-diag-hourly.sh`、`fn-diag-daily-fail.sh`、`fn-diag-daily-lock.sh`：去掉 GA4 桩与断言，断言不再调用 bq
- [x] 2.3 变异：`diag_missing` 改回两个来源都判 → 夹具变红
- [x] 2.4 `check-scripts.sh` 全部通过
- [x] 2.5 用生产 `$STATE` 只读副本在本机回放 L0 `2026-12-19 05` 与 `2026-12-20 00`（生产当时判 GA4 缺失并发卡）：数据 ok、退出码 0、不调 bq
- [x] 2.6 用生产 `$STATE` 只读副本在本机整跑 L1 `NO_DELIVER`，`DIAG_DAY=2026-12-19`：「五、技术诊断报错」不再是「取数失败」，PostHog 行照常呈现（rc=0，签名 54 个；另整跑 L2 `NO_DELIVER` + `SKIP_ANALYSIS`，rc=0，「七、技术诊断报错」正常）
- [x] 2.7 实发私聊（测试目标）并读回文档，核对「五、技术诊断报错」的说明与表格（L1 文档经临时文档读回，第五节 30 行与本地一致，核完已删；L0 告警卡调低阈值回放 12-19 20:00 实发私聊，读回分布只到平台 × 版本、脚注是新文字）

## 3. 文档与上线

- [x] 3.1 `CLAUDE.md`、`bin/INSTALL.md`、docs/CLAUDE-部署与运维.md、docs/CLAUDE-架构与数据口径.md、docs/CLAUDE-失效模式登记.md、crash-oncall agent、morning-verify 与 deploy-prod skill 同步；另有 README.md、crash-report-debug skill、docs/CLAUDE-测试盲区.md；失效模式登记新增 F79
- [ ] 3.2 提交、推送（super 与 origin）、日报机 `update.sh`（每步先问维护者）
