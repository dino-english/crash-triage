# crash-triage：Dino 崩溃与性能日报 / 周报

每天、每周从 Firebase（BigQuery 导出）和埋点日志里取 Dino iOS / Android 的崩溃与性能数据，生成飞书文档和群卡片，发到飞书群「Dino 崩溃 & 性能日/周报」。

整个仓库是 **bash + `bq` + `jq` + `lark-cli`**，没有应用代码、没有构建步骤。生产环境是一台常驻的 Mac mini（下称「日报机」），由 Hermes 的定时任务调度。

> 这份 README 写给接手维护的开发员。`CLAUDE.md`、`docs/CLAUDE-*.md`、`.claude/` 是给 Claude Code（AI 编码助手）读的工作规则和踩坑记录，人也可以读，但信息密度很高，建议看完本页再按需去查。

---

## 1. 三条链路

| 链路 | 入口脚本 | 什么时候跑 | 产出 |
|---|---|---|---|
| 每小时诊断告警 | `bin/diag-hourly.sh` | 每小时第 5 分钟 | 接口类报错突然变多时发一张告警卡（只给分布，不下结论） |
| 日报 | `bin/crash-daily.sh` | 每天 08:30 | 群卡片 + 日报文档 + 索引页。只看最新 2 个版本 |
| 周报 | `bin/crash-weekly.sh` | 每周一 05:30 | 周报文档 + 群卡片 + 崩溃台账。看近 7 天会话量最大的 2 个版本 |

三条链路互相独立，任何一条坏了不影响另外两条。**它们都只读业务仓库（dino-english-ios / Android），从不 commit、push 或改业务代码**；读业务仓库是为了从 commit message 里反查哪个崩溃已经被修。

## 2. 数据怎么流

```
BigQuery（Firebase 导出）        PostHog Logs（app_diagnostic 埋点）       业务仓库 git log
  crashlytics / sessions /              │                                   │（只读，反查修复提交）
  performance                           │                                   │
        │                               │                                   │
        └──────────────┬────────────────┴───────────────────────────────────┘
                       ▼                  另有 Firebase Crashlytics 接口：用户口径 crash-free、标记、note（取不到只少这几项）
        bin/sql/*.sql  ── bq query ──▶  crash-daily.sh / crash-weekly.sh / diag-hourly.sh
                                          │  取数 → 判定（阈值红绿灯）→ 渲染
                                          ▼
                       $STATE/publish/  （卡片 JSON、文档 XML、投递清单）
                                          │
                                          ▼
                       bin/deliver.sh ── lark-cli ──▶ 飞书：群卡片、文档、索引页、台账
```

周报还有一个可选的「分析层」：用 `claude -p`（Claude Code 命令行）调 Firebase 写根因分析。它失败只会让周报少一段分析，不影响数据部分。

## 3. 目录

| 路径 | 是什么 |
|---|---|
| `bin/crash-daily.sh` `bin/crash-weekly.sh` `bin/diag-hourly.sh` | 三条链路的入口（编排：取数 → 判定 → 渲染 → 投递） |
| `bin/deliver.sh` | 投递：建文档、发卡片、更新索引页和台账（幂等，可重跑） |
| `bin/issue-pages.sh` | 每个 issue 的飞书堆栈页：没有 Firebase 权限也能看堆栈和处理记录。由 `deliver.sh` 调用；评论写回是单独的定时任务 |
| `bin/fetch-*.sh` `bin/fetch-*.py` `bin/scan-fix-commits.sh` 等 | 被入口脚本调用的子步骤，各自是独立进程 |
| `bin/sql/` | 所有 BigQuery 查询，占位符约定见 `bin/sql/README.md` |
| `bin/lib/core/` | 纯函数（格式化、阈值判定、版本挑选），不取数、不投递 |
| `bin/lib/` | 外壳层（bq、lark-cli、PostHog 的封装，卡片拼装等） |
| `bin/test/` | 测试：`core-*.sh` 测纯函数，`fn-*.sh` 测单个函数或子脚本（用桩替代外部服务） |
| `bin/check-scripts.sh` | 提交前自检（语法、bash 3.2 陷阱、定义顺序、全部测试） |
| `bin/INSTALL.md` | 装机手册，含飞书固定资源（文件夹、固定文档 ID）的记录 |
| `notes/` | 人工维护的配置表：模块负责人、崩溃归属规则、版本注记 |
| `openspec/` | 每次功能改动的提案、设计和任务记录（`changes/archive/` 里是历史决策的理由） |

**代码和运行数据分开放**：代码在本仓库；运行数据（快照、历史、日志、投递产物、本机配置）在 `$STATE` = `~/.local/state/crash-triage`。不要把运行数据放进仓库：`git clean -xfd` 会把被忽略的文件一起删掉，而 `last-snapshot.json` 丢了会让周报把所有崩溃都报成「新增」。

## 4. 需要什么才能跑

- macOS 自带的 `/bin/bash`（3.2）。生产就是用它跑的，脚本按 3.2 写，别用 bash 4+ 的语法。
- `jq`、`git`、`python3`、`node`；`bq`（Google Cloud SDK）；`lark-cli`（`npm -g` 安装）；`claude`（只有周报分析层和日报的一个对照步骤用到，没有也能跑，那一步会降级）。
- **BigQuery 读权限**：项目 `dino-english-497507` 里 Firebase 导出的数据集。`gcloud auth login` 用自己的账号。
- **Crashlytics 读权限**：同一个 gcloud 账号还要能在 Firebase 控制台看这个项目的 Crashlytics，日报、周报用它取全版本用户口径的 crash-free。没有的话那一栏一直写「本轮没取到」，Firebase 标记、堆栈页的 note 和评论写回也会缺，其他内容不受影响。
- **飞书机器人身份**：`lark-cli` 的 `crash-triage` profile（应用信息见 `bin/INSTALL.md` §12），用来建文档、发卡片。
- 本机配置 `$STATE/local.env`（不入库，手写）：至少写 `export CRASH_REPORT_CHAT_ID="ou_…"`，**开发机填你自己的私聊 open_id，只有日报机填正式群**。模板见 `bin/local.env.example`。

开发机的业务仓库如果同时配了 `origin` 和 `super`（dinoclass）两个远端，给 origin 设 `git config remote.origin.tagOpt --no-tags`。origin 是打包机同步 runner 改写出来的副本，两边同名 tag 指向不同提交，不设的话跑批的「同步仓库」一步会因 tag 冲突失败。日报机只有一个远端，不用设。

装机：`bash bin/install.sh`（第一次）或 `bash bin/setup.sh`（换了 node / brew 路径后重新探测工具）。

## 5. 本地跑

```bash
CRASH_REPORT_DRY_RUN=1 bash bin/crash-daily.sh      # 取数 + 渲染，打印卡片预览后退出，不投递
CRASH_REPORT_NO_DELIVER=1 bash bin/crash-daily.sh   # 完整跑一遍（含索引页、投递清单），只是不发
bash bin/check-scripts.sh                           # 改完脚本必跑，全绿才算过
```

- 整跑要 5 分钟以上。
- 产物在 `$STATE/publish/`，日志在 `$STATE/logs/`，健康状态在 `$STATE/health-daily.json`（周报 `health.json`，诊断 `health-diag.json`）。
- 周报的 `NO_DELIVER` 也会改写「上周快照」，跑之前先备份 `$STATE/last-snapshot.json`，或者用 `bin/test/baseline.sh`（它会自动备份和还原）。

## 6. 想改 X，去哪里

| 想改的 | 位置 | 改之前先读 |
|---|---|---|
| 告警阈值（崩溃率、ANR 率、慢帧等红黄线） | 红黄线和样本下限都在 `bin/lib/common.sh`（日报周报共用）；「性能比上一版变差」的门槛在 `crash-daily.sh` 的 `# ── 阈值红绿灯` 一节 | `docs/CLAUDE-架构与数据口径.md`「阈值与告警」 |
| 某个数字怎么算（SQL） | `bin/sql/*.sql` | 同上「数据口径」「版本口径」两节 |
| 日报卡片的样子 | `crash-daily.sh` 的 `# ── 卡片：` 几节；📈 健康度日报周报共用，取数和判灯在 `bin/lib/health.sh`，版式在 `bin/lib/core/window.sh` | 卡片列宽只有真发出去才看得出，见第 7 节 |
| 日报文档 / 索引页 | `crash-daily.sh` 的 `# ── DocxXML 渲染`、`# ── 索引页`、`# ── 日报 XML 文档` | — |
| 周报、台账 | `bin/crash-weekly.sh`、`bin/render-ledger.sh` | `docs/CLAUDE-架构与数据口径.md`「台账口径」 |
| 投递（发到哪、怎么重试） | `bin/deliver.sh`、`bin/lib/lark.sh` | `docs/CLAUDE-lark-cli勘误.md` |
| 崩溃该 @ 谁 | `notes/owners.tsv`、`notes/module-rules.tsv` | 文件头部注释 |
| 每小时诊断告警的阈值 | `bin/diag-hourly.sh` 顶部、`bin/lib/diag.sh` | 同上「技术诊断报错」 |
| 定时、部署 | 日报机上的 `hermes cron` | `docs/CLAUDE-部署与运维.md` |

`crash-daily.sh` 有约 3500 行，用分节标题（以 `# ── ` 开头的行）定位比翻行号快：`grep -n '^# ── ' bin/crash-daily.sh`。

## 7. 改完怎么算验证过

按改动碰到的那一层验，不多也不少：

1. **改了取数、渲染或投递**（卡片、文档、索引页、台账的内容或格式）：`check-scripts.sh` 全绿 → `NO_DELIVER` 整跑成功 → **真发到自己的私聊**，打开文档和卡片看一遍。本地全绿不算数，排版和列宽问题只有真发出来才看得到。
2. **只改了一个子步骤、产物内容不变**：`check-scripts.sh` + 对应的 `bin/test/fn-*.sh` + 用生产的调用方式单独跑那一步。
3. **声称「行为没变」的重构**：按 `.claude/skills/eqv-check/SKILL.md` 做冻结缓存的等价性对比（改前改后同一份 BigQuery 结果，产物 diff 必须为空）。

修 bug 时先在 `bin/test/` 写一个在旧代码上失败的用例，修完它变绿。函数级测试要用 `bin/test/harness.sh`，它会按生产的 shell 设置（`set -e` + ERR trap）跑被测函数。

## 8. 必须知道的坑

这些都真实发生过。前四条在 Claude Code 里有钩子（`.claude/hooks/guard.py`）拦，**人在终端里操作不经过钩子，只能靠自己记住**。

1. **不要在日报机上手工跑跑批脚本做测试。** 日报机的 `local.env` 指向正式群，手工一跑，测试报告就发进了正式群。测试一律在自己的机器上做；要用生产数据，就把日报机的 `$STATE` 只读复制到本机再跑。日报机上只做只读查询和 `bin/update.sh` 部署。
2. **终止跑批用 `kill -9`。** 默认的 `kill`（TERM）会被脚本的错误处理接住，往群里发一张「执行失败」的告警卡。
3. **不要在跑批期间部署或改 `bin/`。** 跑批用到的脚本都整段包在 `{ … exit; }` 里，启动时整个读进内存，原地覆写文件（`>` 重定向、原地保存的编辑器）也不会让正在跑的进程错位；但跑批中途才启动的子脚本、才 source 的库文件会读到新代码，同一次跑批会混着新旧两版逻辑。部署前先 `ps -ax | grep -E 'bin/(crash|diag)'` 看一眼。新加的跑批脚本也要这样包，`bin/test/fn-script-buffered.sh` 会检查。
4. **整跑不要设短超时。** 被超时杀掉同样会发假告警卡。
5. **bq 返回的 CSV 只能用 `csv2tsv`（`bin/lib/csv.sh`）解析，不能 `awk -F,` / `cut -d,`。** Apple 机型名自带逗号（`iPad7,11`），裸切会把 1 个事件算成 11 个，而且不报错。
6. **允许失败的命令替换写成 `"$(trap - ERR; …)"`。** 脚本开了 `errtrace`，`$( )` 里的失败会先触发 ERR trap 发告警卡，外面的 `||` / `if` 接不住。
7. **全角字符（括号、`·`、中文）不能紧跟在 `$VAR` 后面**，要写成 `${VAR}（`。bash 3.2 会把全角字符的首字节并进变量名，报 `unbound variable`。`check-scripts.sh` 第 2 项会查。
8. **`grep` 没匹配时返回 1**，在 `set -e` 的路径上要加 `|| true`，否则会触发告警。
9. **「投递成功」不等于「内容写进去了」。** 飞书写接口没权限时也会返回 `ok:true`、退出码 0，只是结果里写着失败。判断投递成败要看返回内容，排版对不对要打开文档看。
10. **`claude -p` 的 `--allowedTools` 必须逐个列只读工具，不能用前缀通配。** `mcp__firebase` 这种写法会连写操作一起放行，曾经因此误关过线上的 crashlytics issue。

更多：`docs/CLAUDE-失效模式登记.md`（每类已发生过的故障，以及下次靠什么发现）、`docs/CLAUDE-测试盲区.md`（为什么全绿还会炸）。

## 9. 部署和值班

- **部署**：本地合进 `main` 并推送 → ssh 到日报机，在仓库目录跑 `bash bin/update.sh`，读完整输出 → 核对 `git rev-parse --short HEAD` 和 `hermes cron list`。完整步骤和已知的「看着像故障其实不是」见 `.claude/skills/deploy-prod/SKILL.md`。
- **部署后第一次跑批**：按 `.claude/skills/morning-verify/SKILL.md` 核对执行记录、健康文件和台账同步。
- **报告没发 / 收到失败卡**：先看日报机上的 `$STATE/health-*.json` 和 `$STATE/logs/`，再对照 `docs/CLAUDE-失效模式登记.md`。`hermes cron run` 手工触发时可能打印 `Ran now: failed`，与实际成败无关，以日志为准。

## 10. 文档地图

| 文档 | 内容 |
|---|---|
| `docs/CLAUDE-架构与数据口径.md` | 每个数字的口径、版本怎么挑、阈值和告警规则、台账怎么生成 |
| `docs/CLAUDE-部署与运维.md` | 调度表、STATE 目录布局、装机换机、`check-scripts` 十项检查 |
| `docs/CLAUDE-失效模式登记.md` | 已发生过的故障模式 |
| `docs/CLAUDE-测试盲区.md` | 现有测试测不到什么 |
| `docs/CLAUDE-分层与复用.md` | 脚本分层现状和拆分的取舍 |
| `docs/CLAUDE-lark-cli勘误.md` | lark-cli 文档与实际行为不符的地方 |
| `openspec/changes/archive/` | 每次改动的设计理由（想知道「为什么是这样」时搜这里） |
| `CLAUDE.md` | 给 Claude Code 的工作规则（硬约束集中在这里） |
