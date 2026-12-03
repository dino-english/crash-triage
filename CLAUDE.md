# CLAUDE.md

Dino（iOS + Android）崩溃 & 性能日报/周报流水线的**部署运行时仓库**——bash + `bq` + `jq` + Hermes cron，无应用代码、无构建、无测试框架，产出投递飞书群 `oc_655033f1f85fa04f9eac25d56f056fc9`。人类接手者的入口是 [README.md](README.md)；本文件是给 Claude Code 的工作规则。

三条独立链路（全表见 docs/CLAUDE-部署与运维.md，详规见 bin/INSTALL.md §0）：**L0 诊断告警** `diag-hourly.sh`（每小时 :05；`app_diagnostic` 接口类签名激增，GA4 与 PostHog Logs 两边都取、每个平台 × 版本 × 天取设备多的一边，只给分布不给结论；投递目标只认 `$STATE/local.env` 的 `CRASH_REPORT_DIAG_ALERT_CHAT_ID`）｜**L1 日报** `crash-daily.sh`（每天 08:30；高频数据呈现，不做分析；只统计最新 2 个版本）｜**L2 周报** `crash-weekly.sh`（周一 05:30；数据层零模型，分析层 `claude -p` 失败只降级；主力版本 = 近 7 天会话量 top2）。**三条链路都只读业务仓库，不 commit / 不 push / 不改业务代码。**

## 代码与状态分离

代码 `ROOT` = 本仓库 clone 目录（脚本自解析，不写死绝对路径）；运行数据 `STATE` = `${XDG_STATE_HOME:-~/.local/state}/crash-triage`。分离不是洁癖：`git clean -xfd` 连被忽略文件一起抹，`last-snapshot.json` 丢了会把所有 issue 报成新增。归档 `report-index.jsonl` 也在 `$STATE`（生产机推不了 git）。`REPOS_ROOT` 自动探测同级业务仓库。

## 常用命令

```bash
CRASH_REPORT_DRY_RUN=1 bash bin/crash-daily.sh      # 卡片预览后即 exit 0
CRASH_REPORT_NO_DELIVER=1 bash bin/crash-daily.sh   # 完整链路不投递（验索引页/manifest 用这个）
bash bin/setup.sh                # 装机/换机重探工具路径（换过 node/brew 位置必须重跑）
bash bin/install.sh              # 一键装机；更新用 bin/update.sh
bash bin/check-scripts.sh        # 改脚本后必跑（十项检查）
FACT_CACHE_BASELINE=<跑批前快照目录> bash bin/test/assert-fact-cache.sh
hermes cron list                 # 调度运维；改时间 edit / 停 pause
cat "$STATE/health-daily.json"   # L1 健康（L2 是 health.json，L0 是 health-diag.json）；日志在 $STATE/logs
```

没有单元测试。验收链：`check-scripts.sh` → DRY RUN → 抽查数值对 Firebase 控制台（INSTALL.md §6）。

## 硬约束

每条只写规则和原因。**事故经过（哪天、怎么踩的）在 docs/CLAUDE-失效模式登记.md 末尾「附：CLAUDE.md 硬约束的出处」**——想放宽或改写某条之前，先去那里看它防的是什么。

### 跑批与调试

- ⛔ **本仓有 PreToolUse 钩子** `.claude/hooks/guard.py`，主会话和子 agent 都经过它。它把下面几条 ⛔ 做成了机制：
  - R1 跑批期间改 `bin/**`；
  - R2 用默认信号杀跑批；
  - R3 整跑设短超时；
  - R4 在日报机上做测试（带 /tmp 影子副本也拦）；
  - R5 循环里用 `pgrep -f`。

  被拦下就按提示改写，⛔ 不绕过。改规则后跑 `bin/test/fn-claude-guard.sh`（双向测试，`ps` 用桩）。⚠️ 钩子只拦 Claude，人在终端里不经过它；给人的版本写在 README「必须知道的坑」，两边要同步。

- ⛔ **跑批期间不得改 `bin/**`**——跑批用到的 bash 脚本都整段包在 `{ … exit; }` 里，启动时整个读进内存，运行中的进程不会错位；但跑批中途才启动的子脚本会读到新代码，同一次跑批混用新旧两版逻辑。判据是「有没有进程在跑」，不是「我改的是不是那个文件」
- ⛔ **跑批用到的 bash 脚本必须整段包进 `{ … exit; }`**（新加的也一样）：没包的脚本，bash 按字节偏移边读边执行，跑批中被**原地覆写**（`>` 重定向、原地保存的编辑器）会从错位处继续读，报出与改动无关的错误甚至执行拼接逻辑（`git pull`、`sed -i`、Edit 工具是换新文件，不错位）。清单和断言在 `bin/test/fn-script-buffered.sh`（check-scripts 第 8 项会跑它），新脚本加进那张清单
- ⛔ **终止跑批用 `kill -9`**：默认信号会被 ERR trap 捕获，发一张假故障告警卡
- ⚠️ **整跑要 5 分钟以上，别设短超时**——进程被信号杀掉会触发 ERR trap，把「被杀」当故障告警发进群
- ⚠️ DRY_RUN 打完卡片预览就 exit 0，**跑不到 build_index / manifest**——验索引页用 NO_DELIVER
- ⚠️ `hermes cron run` 手工触发**总打印 `Ran now: failed`**，与成败无关——以 executions.db 与脚本日志为准
- ⚠️ 活数据上 diff 永远不为空——等价性验收用 `CRASH_REPORT_BQ_CACHE` 冻结数据，**生产禁用**
- ⚠️ L2 基线提升在 NO_DELIVER 闸门**之前**——「跑两次对比产物」在 L2 不成立，测试前先备份 `last-snapshot.json`（或用 `bin/test/baseline.sh`，它自动备份还原）
- ⛔ `check-scripts.sh` 是**十项**检查；⚠️ 必须**递归**扫 `bin/**/*.sh`（只扫顶层时 lib/test 完全不受检）
- ⛔ **顶层「先用后定」会被第 7 项拦下**——常量/函数定义晚于使用，报错常被 EXIT trap 吞成 0。⚠️ 函数级测试抽函数出来跑，**原理上看不见顺序**，只能靠静态检查
- ⚠️ **函数级测试必须跑在生产 shell 设置下**（`bin/test/harness.sh`）——夹具少了 `set -e` + ERR trap，「过程中踩了 ERR trap」这类问题测不出来（见 docs/CLAUDE-测试盲区.md）
- ⛔ 全角括号 / `·` 一律先条件赋值再拼接，**禁 `${var:+（...）}`**——bash 把全角字节并进变量名
- ⛔ prompt 与 bash 的重复（`FACT_CACHE_POLICY`）没有工具能检测，唯一检查是产物断言 `assert-fact-cache.sh`
- ⛔ 渲染层拆分与表名参数化是**刻意的 Non-goal**，不是遗漏
- ⛔⛔ **没测完、没确定，就不提交、不部署。** 有任何未验证项时，⛔ 不提交、⛔ 不提议部署、
  ⛔ 不「先上再说」、⛔ 不部署完再补「还没测」清单。未验项只有两条出路：补验，
  或**在提议之前**摆出来由人拍板。⚠️ 判据是人知情同意，不是我的置信度分数；
  ⛔「我判断它非阻塞」不算确定。
- ⛔ **「测完」= 测到这次改动碰到的那一层，每项说得出跟改动的关系**（维护者约定：测的范围 = 这次 diff 碰到的部分）：
  - 改了**取数 / 渲染 / 投递**（卡片、文档、索引页、台账的内容或格式）：三步——`check-scripts.sh` → 整跑 `NO_DELIVER`
    → **实发私聊并 `docs +fetch` 读回产物核**。⛔ 本地全绿不构成证据：夹具和十项检查全绿、整跑 rc=0 时实发，仍挖出过真缺陷。
  - 只改了**某一个子步骤、产物内容不变**（如 `fetch-issue-states.py`）：`check-scripts.sh` + 夹具 + 按生产的调用方式
    （同参数、生产状态只读副本、真实接口）单独跑那一步。⛔ 不为没改的部分整跑。
  - ⚠️ 报扫描量前先想 BigQuery 缓存：同账号 24 小时内跑过的同一条 SQL 不计费，不能拿别的日子的实测扫描量来报。
- ⛔ **验证在部署之前，「部署后核验」不是验证步骤**：tasks / 提议里⛔不得出现以部署为前提的验证项
  （「部署后首跑再看台账怎样」）。「只有生产首跑才看得到」多半不成立——把生产 STATE **只读复制到本机**，
  在本机用新代码跑，先算出首跑产物、与线上逐格 diff。部署后的 morning-verify 是**监控**。
- ⛔⛔ **测试在本地机做，确认无误后才上生产；生产机只做只读查询**（维护者规则）。
  ⛔ 不在日报机上跑新代码、不建临时 cron、不往 `~/.hermes/scripts/` 写东西——带 /tmp 影子副本也不行
  （影子跑会让 claude 在生产 `~/.claude/` 写坏凭据、挂住 MCP 进程）。钩子 R4 拦跑批脚本、`hermes cron run`、写 `~/.hermes/scripts/`；
  建临时 cron（`hermes cron create`）钩子不拦（部署注册 L0 要用它），靠这条规则。
  做法见 `.claude/skills/crash-report-debug/`「用生产数据在本机验证」。
- ⛔ **「投递成功」≠「渲染正确」≠「内容写进去了」**：飞书写指令无权限时返回
  `ok:true`/rc=0/`result:"failed"`（F57），只判退出码会打假 ✅；排版类问题只有读回文档才看得见。
- ⛔ **失败必须非零退出**：四个脚本用完成哨兵（末尾 `RUN_COMPLETED=1`，trap 里没看到就 `exit 1`）。⚠️ bash 3.2 下 `set -u` 失败进 EXIT trap 时 `$?` **已经是 0**，保留 `$?` 的写法修不好；任何合法的提前 `exit 0` 都要先置位

### 跨进程边界（8 个子脚本：`export`+argv 进、文件+退出码出）

- ⚠️ **函数不跨进程**——核心层在每个子脚本里各自 source
- ⚠️ **普通赋值不跨进程，必须 `export`**，⛔ 且子进程有自己的默认值、漏 export 不报错，只会静默走默认值
- ⚠️ **退出码是唯一失败信号**，「成功」判据必须两端一致——判据不一致是静默降级的温床

### 数据口径 → docs/CLAUDE-架构与数据口径.md

37 条口径规则**已全部下沉**到那份文档。改数字、改查询、改渲染前必须读它——走
`.claude/skills/crash-metric-change/`，它第 1 步就强制读「数据口径 / 版本口径 / 阈值与告警」三节。

只留一条在这里，因为它咬的是**不改指标的人**：

- ⛔ **bq 的 CSV 一律走 `csv2tsv`（bin/lib/csv.sh），禁 `awk -F,` / `cut -d,`**——Apple 机型标识符自带逗号（`iPad7,11`），裸切会把 1 个事件渲染成 11 且无告警

### 告警 · 卡片 · 投递 · lark-cli → 各自的 docs

这几块的规则都在 docs 里（比这里更详细）：
阈值与摘要行、缺分析可见、卡片文案与台账同步 → **架构与数据口径**；列宽只能实发验证、
新检查双向测试 → **测试盲区**；失败原因与补救建议、两个渲染定义点（F29 / F30 / F35）
→ **失效模式登记**；单调度器、open_id、`path.env` / `local.env` → **部署与运维**；
lark-cli → **lark-cli勘误**。动手改这四块前，按下表读对应那份。

只留两条在这里，因为它们咬的是每个写 bash 的人：

- ⛔ **允许失败、需要降级的命令替换写成 `"$(trap - ERR; …)"`**：errtrace 下 `$( )` 会继承 ERR trap，外层的 `||` / `if` 都挡不住，失败时子 shell 先发一张假故障卡（F72）
- ⛔ `grep` 无匹配返回 1，放进 `set -e` 路径必须 `|| true`；⚠️ 新增的检查/告警**不得走触发 ERR trap 的路径**，且加完要**双向测试**（违规样本变红 + 全量代码不误报）

### 模型与环境

- **`--allowedTools` 禁止前缀通配，必须逐个列只读工具**——`mcp__firebase` 会放行写操作 `crashlytics_update_issue`，曾误关线上 issue
- **跨仓库 git 反查必须带 `--add-dir`**——否则被权限边界拦下、静默产出未验证的 null
- **L2 根因边界**：崩溃段可出但必须标「未经复核」并区分「✅钻取确认」与「⚠️聚合推断」；**性能段不出根因**；台账只收结论
- **`claude -p` 必须 `< /dev/null`**，`--mcp-config` 显式传
- **`repos/` 只 fetch 不 checkout / reset**（自动探测指向同级工作仓库）
- ⛔ **业务仓库 fetch 一律走 `repo_fetch`（bin/lib/repo.sh），禁写 `fetch --all --tags`**——命令行的 `--tags` 盖掉远端的 `tagOpt`；开发机同时配了 origin（打包机 runner 改写的副本）和 super（dinoclass）时，两边同名 tag 指向不同提交，必然 clobber 失败。`bin/test/fn-repo-fetch.sh` 会拦
- ⚠️ **`fix-release-status.sh` 的成败用 `fix_release_ok` 判**（退出码 + 产物逐条带 `release_check`）：rc=2 也可能是 bash 语法错
- **`unset PYTHONPATH`**（两入口开头）——Hermes 注入的 3.12 包树让 bq/gcloud 导入即崩，报错文案误导为「重装 SDK」
- **超时用 `run_with_timeout`**，`set -e` 下 `|| RC=$?` 捕获 124 才走降级
- **L2 平稳周照常投递**——`send=false` 只由 DRY RUN 产生，与本周有无变化无关

## 规格与台账

OpenSpec 驱动（`openspec/`，schema `spec-driven`）。**动手改脚本前先看对应 change 的 design/tasks**——阈值、卡片结构、staleness 兜底都有记录的理由与取舍。台账由 **L2 独占产出**（change `crash-ledger-l2-ownership`），修复状态由反扫两个业务仓库的 commit message 驱动：⚠️ **两种形式都认**（`[crash:<8位id>]` 与事实上正在用的 `Crashlytics[ issue|-Issue]: <32位id>`，后者含 Android 的 trailer 写法，见 F39），⚠️ 且要扫**整条 message 不是 subject**。⛔ 「Android 无此约定故 `fix_commit` 恒 null」是**已订正的过期结论**——原委见 docs/CLAUDE-架构与数据口径.md。

## 按任务继续阅读

| 任务 | 读 |
| --- | --- |
| 人类开发员接手、第一次了解这个仓库 | README.md |
| 改架构 / 数据口径 / 阈值 / 卡片 / 台账逻辑 | docs/CLAUDE-架构与数据口径.md |
| 改指标口径前的校验流程 | .claude/skills/crash-metric-change/ |
| 调试跑批、验产物（DRY_RUN / NO_DELIVER） | .claude/skills/crash-report-debug/ |
| 零行为重构的等价性验收 | .claude/skills/eqv-check/ |
| 脚本分层 / 消重 / 该不该拆 | docs/CLAUDE-分层与复用.md |
| 改动前扫一眼「哪些错会静默重犯」 | docs/CLAUDE-失效模式登记.md |
| 「我明明测过了为什么还炸」 | docs/CLAUDE-测试盲区.md |
| 部署、调度、装机换机、STATE 布局、check-scripts 十项 | docs/CLAUDE-部署与运维.md |
| 调 lark-cli / 排查同步失败 | docs/CLAUDE-lark-cli勘误.md |
| 部署生产机 / 跑批后核验 | .claude/skills/deploy-prod/ 与 morning-verify/ |
| 飞书固定资源（租户 / 文件夹 token / 固定 URL） | bin/INSTALL.md §12 |
| 设计/审计报告内容（模块 · 指标 · 维度 · 排版） | .claude/skills/crash-report-design/ 与 crash-report-analyst agent |
| 人工深度定位某个崩溃 | firebase-crash-triage skill |
| 生产出问题：日报 / 周报没发、卡片异常、收到失败 / 数据缺失卡、卡片报 L0 停摆 | 派 `crash-oncall` agent（只读排障，处置交回主会话） |
| 上线之后、一批改动之后：文档和代码、日报机现场还对得上吗 | 派 `crash-docs-auditor` agent（**上线后必派**；它按「值」全仓核对，现场优先） |
| 补测试、做双向测试、查「全绿但测不到」的夹具 | 派 `crash-test-engineer` agent（只写 `bin/test/`，不改业务代码） |
| 审 `bin/` 的 diff | 派 `crash-reviewer` agent |
