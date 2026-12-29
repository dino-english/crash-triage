---
name: crash-report-debug
description: crash-triage 流水线的调试与验证流程（DRY_RUN / NO_DELIVER / 等价性测试），不真投递地验证卡片、索引页、manifest 与产物。用于：改完脚本想看效果、只验索引页或投递清单不发群、验证降级路径、等价性回归；或当用户提到 DRY_RUN、NO_DELIVER、不投递、验卡片、验索引页、跑批测试、等价性验收、影子跑、整跑、用生产数据验证、在日报机上测 时。
---

# crash-report-debug

## 核心事实（先读）

1. **DRY_RUN ≠ NO_DELIVER**：`CRASH_REPORT_DRY_RUN=1` 打完卡片预览就 `exit 0`，**跑不到 build_index / manifest**；要验索引页或投递清单必须用 `CRASH_REPORT_NO_DELIVER=1`（走完整链路，只是不投）。
2. ⚠️ **整跑要 5 分钟以上，别设短超时**——进程被信号杀掉会触发 ERR trap，把「被杀」当成故障告警发进群（2026-08-20 因 2 分钟超时误报实测）。
3. **投递目标由机器决定**：`$STATE/local.env` 的 `CRASH_REPORT_CHAT_ID`。开发机是 `ou_` 私聊，`deliver.sh` 据此**自动跳过归档 / 索引页覆盖 / 台账同步**——所以开发机上敢真投，正式产物不受影响。
4. ⚠️ **L2 的基线提升在 NO_DELIVER 闸门之前**（`crash-weekly.sh`）——「跑两次对比产物」在 L2 不成立，第二次必然零变化。**测试前先备份 `$STATE/last-snapshot.json`**，测完还原。
5. **活数据上 diff 永远不为空**（滚动窗口锚在跑批时刻）——等价性回归必须冻结缓存，完整协议走 `eqv-check` skill（`CRASH_REPORT_BQ_CACHE`，**生产禁用**）。

## 流程

```bash
bash bin/check-scripts.sh                            # ① 改脚本后必跑（十项静态检查）
CRASH_REPORT_DRY_RUN=1 bash bin/crash-daily.sh       # ② 快速看卡片预览（跑不到索引页）
CRASH_REPORT_NO_DELIVER=1 bash bin/crash-daily.sh    # ③ 完整链路：验索引页 / manifest / 产物
ls "$STATE/runs/$(date +%F)/L1/"                     # ④ 产物落在 runs/<日期>/L1/<时刻>/
CRASH_REPORT_SKIP_ANALYSIS=1 ...crash-weekly.sh      # 验 L2 降级路径（不必等额度耗尽）
FACT_CACHE_BASELINE=<跑批前快照> bash bin/test/assert-fact-cache.sh   # 事实层缓存断言
```

补投：产物已落盘时直接 `bash bin/deliver.sh <manifest路径>`，投递失败不影响生成脚本退出码。

## 用生产数据在本机验证（部署前，「测完」第二、三步）

⚠️ 只在改动碰到取数 / 渲染 / 投递时整跑。只改了某一个子步骤（产物内容不变）的，按生产的调用方式单独跑那一步，不整跑（CLAUDE.md「测完」一条）。
- **只改 SQL、结果应不变**（如加分区下界）：取生产当次审计里的查询参数（`$STATE/audit/daily-<run_id>.events.jsonl` 的 `type=="query"`；⚠️ 只有 L1 记了参数，L2 审计只有 `bq.call` 的 `sql_head` / `sql_sha`，L2 的参数按代码现算），改前 SQL 加 `--maximum_bytes_billed=1` 只读服务端缓存（同账号 24 小时内同文 SQL 才命中，没命中直接报错、不计费），改后 SQL 真跑，逐条比。⚠️ `APPROX_QUANTILES` 和并列行序每次都可能不同，只比样本数与行集合（2026-12-21 同一条 SQL 连跑两次 663 / 664）。
- **只改发送方式**（如压缩卡片 JSON）：拿生产 `publish/card.json`，抽 `send_card` 原文真发私聊，读回 `raw_card_content` 与按改前方式发的那张逐项比；读回是飞书归一化后的格式，⛔ 不能拿源 JSON 的字符串直接比。

⛔ **测试在本地机做，确认无误后才上生产；生产机只做只读查询**（维护者规则，钩子 R4 拦：在日报机上跑 bin/ 下的跑批脚本、`hermes cron run`、往 `~/.hermes/scripts/` 写文件，带 /tmp 影子副本也拦；用户叫补发时例外，见 docs/CLAUDE-部署与运维.md「补发」）。
开发机自己的 `$STATE` 陈旧，所以要用**生产 STATE 的只读副本**在本机跑：

1. 本机 `pgrep -fl "crash-daily|crash-weekly|diag-hourly"` 确认没在跑批。整跑计费：12-21 生产 L1 78.3 GiB（`INFORMATION_SCHEMA.JOBS`），其中性能查询约 77 GiB；14ad924 加分区下界后 dry-run 估 L1 约 9 GiB、L2 性能段 35 → 6 GiB（推算，12-22 / 12-28 首跑后实测再填）。**超过 20 GB 先报维护者**。
2. 数据：`ssh dino911s-mac-mini 'tar czf - -C ~/.local/state crash-triage' | tar xzf - -C <scratchpad>/verify`，每条链路一份副本。
   - 副本里的 `path.env` 换成**本机**的，生产机的工具路径在本机无效。
   - 副本里的 `local.env` 换成**本机**的（投递目标是本机应用下的维护者私聊），再追加该链路需要的凭据，比如 `CRASH_REPORT_POSTHOG_API_KEY`（普通赋值），然后 `chmod 600`。
3. 业务仓：直接用本机仓（`REPOS_ROOT` 不设，自动探测同级目录）。12-03 起本机 iOS / Android 的 origin 设了 `tagOpt=--no-tags`，`repo_fetch` 不再撞 tag 冲突（2026-12-21 周报整跑实测「同步仓库」通过）；本机仓没设的，先 `git config remote.origin.tagOpt --no-tags`。
   - ⚠️ 本机 fetch 到的是**此刻**的远端，比生产那次跑批新：fixmap 与生产当天的对不上时，先查跑批之后有没有新推的提交（`git log --remotes=super --since=<生产跑批时刻> -i --grep=crashlytics`），别先怀疑代码（2026-12-21：两个 `chore(merge)` 同步提交和一个新修复分支）。
4. 跑：`CRASH_REPORT_STATE_DIR=<副本> CRASH_REPORT_NO_DELIVER=1 REPOS_ROOT=<…> bash bin/crash-daily.sh`，放后台跑（钩子 R3）。本机 claude 登录正常，模型层也能验到。
   - 周报模型路径（🚨 的 P0 / P1）不花模型额度也能验：`AGENT_CMD=<替身脚本>`，替身把副本里生产当周的 `runs/<日>/L2/<时刻>/analysis/{snapshot.json,report.md,priorities.json}` 复制进本轮 analysis 目录后 `exit 0`（本轮目录取 `ls -dt $CRASH_REPORT_STATE_DIR/runs/*/L2/2*/analysis | head -1`，与来源相同就拒绝）。2026-12-21 用它测出模型理由照抄「修了仍在」。只验卡片 jq 走 `bin/test/fn-week-card.sh`，不用整跑。
5. 读回：`lark-cli docs +create --as bot --content - < <副本>/publish/docs/daily.xml` 建临时文档，`docs +fetch` 读回，核完删掉（`drive +delete --as bot --type docx --file-token <文档 token> --yes`，不带 `--yes` 不删；⚠️ 参数名是 `--file-token` 不是 `--token`，写错时报 `unknown flag`、什么都没删，删完再 `docs +fetch` 一次，看到 `3380003` 才算删掉）；遇到 429 就退避重试。
   - ⛔ 副本上不要跑 `deliver.sh` 实投：副本的 `docs.json` 是生产的，当天的键（如 `daily-2026-12-20`）指向群里那份当天日报。自测模式只跳过索引页、归档和台账，仍会 `overwrite` 它（2026-12-20 用 `CRASH_REPORT_DRY_RUN=1` 预演时发现）。告警卡要实发，就在副本 `local.env` 里把 `CRASH_REPORT_DIAG_ALERT_CHAT_ID` 设成本机私聊，回放 L0（见下面 L0 一节的读回方法）。
   - ⚠️ `docs +fetch` 默认 `--detail simple`，**不带任何样式**：底色、文字颜色、callout 底色全被省掉（12-21 实测源 757 处底色、读回 0 处）。改了配色或要核颜色，用 `--detail full`，颜色读回是 `rgb(…)` 写法（如绿色 `rgb(46,161,33)`）；只核文字和结构用默认即可。
   - 读回范围 = 这次改动碰到的产物：卡片、文档之外，改了台账显示就把 `ledger_sync` 里的三份（FATAL / NON_FATAL 现状表、时间线增量）拼成一份 markdown 临时文档读回；改了索引页就读回 `index_doc`（`index.xml`）。
6. 收尾：删掉 scratchpad 里的副本。副本里有凭据和生产数据，⛔ 不留。⚠️ 删除放在**所有读回做完之后**：整跑时设 `CRASH_REPORT_BQ_CACHE=<scratchpad>/bq-l1` 之类的本地结果缓存，补验重跑照用；提前删掉再重跑，查询会重新计费，BigQuery 服务端缓存不一定接得住（2026-12-21：先清了副本和缓存，补验台账、索引页时重跑两条链路，160 个查询只命中 46 个，iOS 性能 6 条查询没有同文 SQL，计费 16.5 GiB）。

⚠️ 为什么不在生产机上做（2026-11-27 实测）：
- ssh 会话打不开登录钥匙串，`claude -p` 报 `OAuth session expired and could not be refreshed`，模型层验不到。失败的同时 claude 还会在生产 `~/.claude/` 写出一份空令牌的 `.credentials.json`。
- `fetch-issue-states.py` 在 ssh 下连 MCP 会一直挂着，只能手动 `kill -9`。
- 跑批进程和生产共用同一台机器、同一套凭据。

## 不负责什么

- 零行为重构的等价性验收 → `eqv-check` skill（冻结缓存严格 diff 协议）
- 改指标口径 → `crash-metric-change` skill（先做口径校验）
- 部署生产机 / 跑批后核验 → `deploy-prod` / `morning-verify` skill
- 深度定位某个崩溃 → `firebase-crash-triage` skill
- 部署 / 调度问题 → docs/CLAUDE-部署与运维.md

## L0 每小时诊断告警（change `crash-tech-diagnostics`）

- **回放某个小时**：`CRASH_REPORT_STATE_DIR=<临时目录> CRASH_REPORT_DIAG_HOUR="2026-11-23 18" bash bin/diag-hourly.sh`。
  - 投递目标只认临时目录里 `local.env` 的 `CRASH_REPORT_DIAG_ALERT_CHAT_ID`，没有这个文件就不投递。⛔ 不要在生产机的 `$STATE` 上回放，会写坏去重状态。
  - 判定结果看 `diag/last-eval.json`，渲染出的卡片看 `last-card.json`；复判补报卡看 `last-card-recheck.json`（回放某小时会同时复判它的上一小时）。
  - 实发后读回：`lark-cli api GET /open-apis/im/v1/messages/<日志里的 message_id> --params '{"card_msg_content_type":"raw_card_content"}' --as bot`，取 `.data.items[0].body.content | fromjson | .json_card | fromjson` 的全部字符串，与 `last-card*.json` 逐项比对。⛔ 不要说「卡片读不回、要人看」（docs/CLAUDE-lark-cli勘误.md）。同一小时重跑幂等键不变，飞书返回旧消息、不真发——验新版式要换键。
- **零字节、零投递的夹具**：`bash bin/test/fn-diag-hourly.sh`。它桩掉 bq、curl（PostHog，`bin/test/fake-posthog-curl.py`）和 lark-cli，跑真实的脚本。
- 日报 / 周报那一节回放用 `CRASH_REPORT_DIAG_DAY=<日>`，L1 填前一日，L2 填跑批日。冻结数据照旧用 `CRASH_REPORT_BQ_CACHE`。
- 回填历史用 `bash bin/diag-backfill.sh <天数>`：12-20 起只补 PostHog、不计费，不再有 `--dry-run` / `--posthog-only`。

