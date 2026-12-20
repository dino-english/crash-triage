## Context

技术诊断原先两个数据源（design 决策 8，change `crash-tech-diagnostics`）：GA4 导出与 PostHog Logs 各取各的、行带 `src`，读的时候按平台 × 版本 × 天取设备多的一边；断数按来源各判各的。GA4 导出自 2026-12-17 的日表起排除了 `app_diagnostic`（见 proposal），GA4 一侧从此恒为 0。

## Goals / Non-Goals

**Goals：** 不再因 GA4 恒为 0 报「数据缺失」「取数失败」；不再为 GA4 一侧花扫描费；PostHog 断数照常能报。

**Non-Goals：** 恢复 GA4 导出（不归本仓）；补看旧版本的诊断；清理生产机上已有的 GA4 本地文件（留着无害，回退时还用得上）。

## Decisions

1. **删掉 GA4 取数，不做「截止日期」开关。** 截止日期开关要保留整套 GA4 代码只为 60 天内的历史回放，说不出存在的理由；GA4 若恢复导出，从本 change 之前的提交拿回即可（推翻条件见下）。
2. **历史 GA4 行不删、仍参与读取。** `hourly.jsonl` / `daily.jsonl` 里 `src=ga4`（或没有 `src` 的旧行）照旧经 `diag_pick` 二选一，所以基线、「前 4 周未出现」在过渡期不突变；`diag_pick` 保持原样。
3. **断数只判 PostHog，改在核心层。** `diag_missing`、`diag_day_gaps` 只对 `posthog` 判定，历史 GA4 心跳行被忽略。改在核心一处，L0 与 L1 / L2 两个调用方不各写一份过滤（F1）。
4. **覆盖记录只留 PostHog。** L0 的 `coverage.json`、L1 / L2 的 `daily-coverage.json`（GA4）不再读写；文件留在生产机上不删。
5. **告警分布去掉国家。** 分布只来自 PostHog，`k2` 恒为空，继续渲染「未知」只是噪声；HogQL 的列不变（`k2 = ''`），只改卡片渲染。
6. **L0 不再 source `bq.sh`、不 `bq_init`。** L0 只剩 PostHog 查询，少一个失败点；`query.sh`（`q_render`）仍要，`ph_query` 用它。

## Risks / Trade-offs

- 旧版本与仍发 GA4 的开发分支的诊断看不到 → 维护者接受；日报 / 周报说明文字写明只来自 PostHog。
- 过渡期基线混着 GA4 历史行：当前小时 / 当天没有 GA4 行，旧版本的桶不会判出激增，只会显示为 0。签名级的数是跨版本相加的，所以还有两个副作用：一是基线含旧版本、当期不含，激增更难触发，到 12-24 历史行移出 7 天窗口后消失；二是周报环比里集中在旧版本的签名显示为下降（本机试跑 12-20 周报：`/app/v2/onboarding-journey/bootstrap × http_409` 本周日均 3.4、上周 16.1，-79%，主力版本无），12-21、12-28 两期受影响。保留历史换来的是「前 4 周未出现」不把旧版本见过的签名误报成新出现。说明框已写明旧版本 12-17 起不在统计内 → 可接受，15 天（L0）/ 60 天（L2）后自然出窗。

## Migration Plan

部署：日报机 `update.sh`（无新凭据、无新 cron）。不需要回填：PostHog 覆盖记录已完整。

回退：开发机 revert 本 change 的提交并推送 → 日报机 `update.sh`。GA4 覆盖记录还在，旧代码回来后照常按覆盖记录补取；GA4 一侧仍会报断数（导出排除未撤之前）。

推翻条件：GA4 恢复导出 `app_diagnostic`，且有需要看的旧版本 / 只发 GA4 的分支。
