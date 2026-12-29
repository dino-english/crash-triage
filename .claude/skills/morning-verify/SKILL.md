---
name: morning-verify
description: 生产 cron 跑批后的核验——executions.db、health run_id、审计事件流、台账同步四查。部署新代码后的首个跑批日必用。
---

# 跑批后核验（生产机）

前置：`ssh dino911@dino911s-mac-mini`，`S=~/.local/state/crash-triage`，
bq/hermes 需先 `. $S/path.env; export PATH="$PATH:$HOME/.local/bin"`。

1. **调度层**：`sqlite3 "file:$HOME/.hermes/cron/executions.db?immutable=1" "SELECT job_id,status,claimed_at,finished_at FROM executions ORDER BY claimed_at DESC LIMIT 8;"`
   ——看 crash-daily / crash-weekly 的 status（⚠️ `hermes cron run` 的 `Ran now: failed` 是假故障，以这里为准）。
2. **健康层**：`cat $S/health-daily.json $S/health.json`——`ok:true` 且 `run_id` 是今晨时间戳。
3. **审计层**（2026-08-23 起有）：
   ```bash
   A=$(ls -t $S/audit/daily-*.jsonl | head -1)
   jq -c type $A >/dev/null && echo 可解析; jq -r .type $A | sort | uniq -c
   jq -c 'select(.type=="run.end")' $A     # 必须存在且 ok:true
   ```
   查任何可疑数字：`jq -c 'select(.payload.sql=="<某>.sql")' $A` 给出表/窗口/行数/耗时/rc。
4. **台账同步**（仅周一 L2 后）：核对飞书台账 `TtpwdhgKroMH1DxJumojTflrppz`——
   FATAL 现状表未被扰动、NON_FATAL 表正确替换、变更时间线历史未丢（sync_ledger 全程不 overwrite）。
5. **L0 每小时诊断告警**（2026-11-26 起，job id `01c4ed7d509e`）：
   - `jq -c . $S/health-diag.json`：`ok:true`，且 `last_run` 在最近 1 小时内。`ok:false` 且 `error` 以「数据缺失」开头时（判据是那一侧连续两小时没有任何接口结果事件，不是没有报错，F77），12-20 起只判 PostHog（F79）：查摄入和 key（见下面 PostHog 一条）。
   - `sqlite3 "file:$HOME/.hermes/cron/executions.db?immutable=1" "SELECT status,claimed_at FROM executions WHERE job_id='01c4ed7d509e' ORDER BY claimed_at DESC LIMIT 6;"` 应该每小时一条。
   - PostHog（2026-11-27 起；12-20 起是唯一数据源）：`jq -r 'keys | join(" ")' $S/diag/coverage-posthog.json` 应包含今天的 UTC 日；`ok:false` 且日志里是「PostHog：…」时，先查 `local.env` 有没有 `CRASH_REPORT_POSTHOG_API_KEY`、PostHog 接口回了什么（日志里有 HTTP 码和 detail 原文）。
   - 命中记录看 `tail $S/diag/hits.jsonl`（`recheck:true` 是复判上一小时的行，`sent:true` 才是补报发出的）。日报卡片上出现「L0 … 没有运行 / 最近一次失败」那一行时，从这一项开始查。
6. **issue 状态同步**（L1 / L2 日志里「issue 状态同步：…」那一行）：「已过保留期 N 条」是 Crashlytics 删掉了超过 93 天没事件的老 issue，N 慢慢增加是正常的，不是故障（F76）。「⚠️ 失败 N 条」才要查：日志紧挨着有每条的回包原文。
7. **查询失败与控制台数据**：卡片上出现「⚠️ 本轮有 N 条数据查询失败」时，
   `jq -c 'select(.type=="bq.call" and .payload.rc!=0)' $A` 看是哪几条（周报把 `$A` 换成 `$S/audit/weekly-*.jsonl` 最新一份）。
   报错原文在 `$S/logs/bq-stderr-<run_id>.log`；条数也含子步骤「修复是否已发版」的查询，它的原文在 `$S/runs/<日期>/L{1,2}/<时刻>/fix-release-bq-stderr.log`。
   用户口径 crash-free 写「本轮没取到」时，在日志里搜「控制台数据没有取全」。
8. **评论写回**（job id `f72436a6e75d`，每天 9–21 点 :20，当天第一次是 09:20）：第 1 项只列最近 8 条，会被别的任务占满，单独查：
   `sqlite3 "file:$HOME/.hermes/cron/executions.db?immutable=1" "SELECT status,claimed_at FROM executions WHERE job_id='f72436a6e75d' ORDER BY claimed_at DESC LIMIT 3;"`，status 应为 completed。
9. 失败排查入口：`ls -t $S/logs | head` + `$S/runs/<日期>/L{1,2}/latest/`。
