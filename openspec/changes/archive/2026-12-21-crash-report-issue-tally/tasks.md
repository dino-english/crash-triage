## 1. 纯函数

- [x] 1.1 `bin/lib/core/tier.sh` 新增 `issue_tally`（D3 分桶、D4 待修年龄）与 `tally_md`（表格 + 灰字脚注，卡片 / 群消息 / 文档三处共用） @lead
- [x] 1.2 `bin/lib/core/fixrelease.sh` 新增 `fix_verify_annotate`（D5）；`fix_mark` 加可选第 5 参 `verified`，不传时输出与改前逐字节相同 @lead
- [x] 1.3 `bin/test/core-tally.sh`：12-21 生产形态（周报 iOS 5/3/2/1、Android 6/1/5/0）、边界组合、反扫不可用逐端 / 整体、14 天边界、首见日缺失、新包有事件、`fix_mark` 各分支 @lead

## 2. 周报

- [x] 2.1 已验证：从 `$STATE/runs/*/L[12]/*/fixmap.json` 取首次判成已发版待验的日子，`fix_verify_annotate` 写回本轮 fixmap；失败只降级 @lead
- [x] 2.2 `_chg_rows` / `_fix_rows` / `FIX_PROGRESS` 带上 `verified`；修复进度拆出「🟢 已验证」 @lead
- [x] 2.3 问题盘点（D2 周报范围）、修复有效率（D6）、该关未关（D7）、待修净变化（D8）；卡片 / message.md / 文档首屏三处同步 @lead
- [x] 2.4 「本周复发」改名「本周回归」，有回归时补「不等于修复失效」 @lead

## 3. 日报

- [x] 3.1 问题盘点（D2 日报范围，输入与三档同一份 `TIER_ISS_IN`），位置按 D9 @lead
- [x] 3.2 卡片 / message.md / 日报 md / XML 文档四处同步；XML 用 `xml_csv_table`，脚注取 `tally_md` 输出，不另写文案 @lead

## 4. 台账

- [x] 4.1 `render-ledger.sh` 处置状态列与时间线认 `verified` @lead
- [x] 4.2 `bin/test/fn-ledger-release-status.sh` 补已验证用例；双向测试：换回旧版 render-ledger 新断言变红 @lead

## 4b. 反扫误判（验证中发现，D10）

- [x] 4b.1 `bin/scan-fix-commits.sh`：`git log --no-merges`，跳过 subject 为 `chore(merge)` 的提交 @lead
- [x] 4b.2 `bin/test/fn-fix-scan.sh` 补 ⑪ chore(merge) 搬运、⑫ 合并提交、⑬ 夹具自检；旧代码上 ⑪⑫ 变红，改后 13/13 @lead
- [x] 4b.3 按生产调用方式在 L2 副本上单独跑反扫 + 发版判定：只有 `04deebf6` / `b81cdd71` 变化（代表落回 `fa51c09b` / `60a39f9c`，已发版待验，与生产 05:30 一致），其余 19 条逐字相同 @lead

## 4c. 审查修正（crash-reviewer 2026-12-21）

- [x] 4c.1 有效率分母只收发版判定可得的「修了仍在」；不可得注「未计入」，全部不可得写「未计算」 @lead
- [x] 4c.2 首次判定日按「issue + 修复提交」做键，汇总挪进核心层 `fix_release_first_seen`；补「换提交」用例，双向测试（改回按 issue 做键 → 判成已验证） @lead
- [x] 4c.3 `VERIFY_STATE`：算失败 / 历史不足 14 天时明说，不算有效率 @lead
- [x] 4c.4 修复进度 / 有效率写明范围；净变化「本周修复」限定本期或上期有 FATAL 事件的 issue，定义写进正文（三处共用） @lead
- [x] 4c.5 取数截断：快照加 `fatal_truncated`，日报按版本文件判；总数写「≥N」 @lead
- [x] 4c.6 年龄写「纳入 N 天」；失败文案去掉「见完整报告」；md2docx 给 🟢 上绿色；测试注释订正（4d05f9e7 是 ANR） @lead
- [x] 4c.7 卡片减重：该关未关不再逐条进卡片面板，🔔 行写「明细见完整报告」，明细（`WEEK_VOPEN_MD`）只进群消息与文档（12-21 周报卡片 26.9 KB，飞书上限 30 KB） @lead。**2026-12-21 完成**：同一基线重跑，卡片 26.6 → 22.9 KB。**2026-12-21 订正**：「群消息」说法不对——群里只投卡片，`message.md` 是本地回退视图；明细只进完整报告（文档）。`WEEK_VOPEN_MD` 已由 4d.1 `fix_progress_md` 的 `vopen` / `vlist` 取代

## 4d. 日报与周报同一骨架（维护者 2026-12-21 定，D11）

- [x] 4d.1 核心层 `fix_progress_md`（🔧 块：范围、有效率、该关未关、复发 / 已修未发版明细）；`lib/common.sh` 新增 `fix_verify_apply`（从周报搬出）与 `fix_progress_build`，L1 / L2 共用 @lead
- [x] 4d.2 日报：⏳ 段换成 🔧，盘点紧跟 🔧；标题、标签、页脚、健康度标题与周报统一；message.md、md、XML 文档同顺序；日报也判已验证 @lead
- [x] 4d.3 周报：🔧 改用 `fix_progress_md`，去掉 90 天四态计数行；🚨 标题与日报同名；「N 人」→「N 台」；页脚补崩溃跟踪索引（`deliver.sh` 填 `__INDEX_URL__`）；🚨 条目排版与日报相同（标签 `tagof` 同一定义，规则判定条目不再逐条标「规则判定」） @lead
- [x] 4d.4 盘点改「状态 × 平台」竖表，唯一一处状态计数 @lead
- [x] 4d.5 显示名：「修了仍在」→「复发」、「未处理 / 未修复」→「未修」（`fix_mark` 含发版判定不可得分支、`tier_classify` 理由、台账处置状态与时间线、沿用旧值映射）；fixmap 状态值不变；🔧 明细与「已修未发版」标签只收发版判定可得的 @lead。**2026-12-21 完成**：双向测试——去掉明细的发版判定过滤，`core-tally.sh` 对应断言变红
- [x] 4d.6 测试：`core-tally.sh` 竖表与 `fix_progress_md`、`core-tier.sh`、`fn-fixed-pending.sh`、`fn-ledger-anr.sh`、`fn-ledger-prev-carry.sh` 更新；双向测试 @lead。**2026-12-21 完成**：纯函数断言 285 条、相关夹具全过；`check-scripts.sh` rc=0（拦下并修了 1 处全角字符紧贴变量）；去掉 MUTED 排除 / 改回旧显示名 / 去掉旧写法映射，各自对应断言变红
- [x] 4d.7 验证：`check-scripts.sh`；两份整跑 `NO_DELIVER`（生产 STATE 只读副本）；卡片实发私聊读回；文档建 bot 临时文档读回后删除 @lead。**2026-12-21 完成**：`check-scripts.sh` rc=0（纯函数断言 296 条，ShellCheck 74 处与改前相同）；日报整跑 rc=0，卡片 15.3 KB，顺序 🚨 → 🔧 → 📋 → 👀 → 📈，盘点 iOS 1 = 待修 1（复发 1）、Android 6 = 待修 4 + 已修 2；周报整跑首次 rc=1（新写的 jq `rwhy` 先取 `.why` 再读 `.priority`，失败卡发到了本机私聊），修后重跑 rc=0，卡片 22.8 KB，盘点 iOS 5 = 2 + 3、Android 6 = 4 + 2；两张卡片读回逐行比对，只有表头行因读回拆成单元格比不上，单元格逐个核到；旧词（修了仍在 / 未处理 / 等发版 / ⏳ / 未修复 / 必修）0 处；两份临时文档读回首屏顺序正确，旧词只剩周报引用的一条人工结论原文，核完删除，fetch 均返回 3380003
- [x] 4d.8 审 `bin/` 的 diff @crash-reviewer。**2026-12-21 完成**：未发现非法卡片 / 假故障卡 / 全角紧贴变量；中 3、低 7（2 条为本轮之前就有），lead 逐条核实（实跑复现第 1、2、4 条，SQL 核实「人」应为「台」）
- [x] 4d.9 按审查修：反扫不可用时 🔧 / 标签 / ⚖️ 写「算不出」；索引页传 `verified`；规则判定条目台数不重复；已验证算失败时盘点 🟢 写「—」；日报 🔧 兜底原因按实际；标题颜色与标签同口径；周报 message.md 补齐骨架；判定不可得的「已修待验」显示成「已修」；「人」→「台」；周报版本备注挪到健康度之后。补断言 11 条，双向测试变红 @lead

## 5. 验证（本机，生产 STATE 只读副本）

- [x] 5.1 `bin/test/run.sh` 全过；`bin/check-scripts.sh` rc=0；ShellCheck 计数与改前逐文件相同 @lead
- [x] 5.2 周报整跑 `NO_DELIVER` + `SKIP_ANALYSIS`（基线还原到 12-21 05:30 之前），核卡片 JSON、message.md、文档、台账、fixmap `verified` @lead
- [x] 5.3 日报整跑 `NO_DELIVER`（约 78 GiB，超 20 GB 报备线，先报维护者），核同上 @lead。**2026-12-21 完成**：维护者批准后开本地缓存跑，rc=0；实际计费约 0.9 GiB（BigQuery 24 小时缓存命中）；盘点 iOS 1/0/1/1、Android 6/2/4/0，卡片顺序 🚨 → ⏳ → 👀 → 📋 → 健康度
- [x] 5.4 两张卡片实发本机私聊，`raw_card_content` 读回核排版；文档建 bot 临时文档 `docs +fetch` 读回核表格与脚注，核完删除 @lead。**2026-12-21 完成**：日报、周报（减重后）卡片读回字段齐全；两份临时文档读回后删除，fetch 均返回 3380003
- [x] 5.5 审 `bin/` 的 diff（bash 3.2、跨进程边界、口径标注三类镜头） @crash-reviewer。**2026-12-21 完成**：高 1 / 中高 1 / 中 2 / 低 4 / 小 3，lead 逐条抽查原文后全部按 4c 修正

## 6. 文档同步

- [x] 6.1 `docs/CLAUDE-架构与数据口径.md`：复发 / 回归口径、已验证、问题盘点 @lead
- [x] 6.2 `.claude/skills/crash-report-design/SKILL.md`：「复发率」建议改成已落地的口径 @lead
