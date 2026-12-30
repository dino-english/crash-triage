# crash-perf-attention-tiers Specification

## Purpose
TBD - created by archiving change crash-report-attention-tiers. Update Purpose after archive.

## Requirements

### Requirement: 卡片与文档首屏按三档呈现

日报与周报的卡片、文档首屏 SHALL 用**同一骨架**呈现，由同一处代码生成（`core/fixrelease.sh` 的 `fix_progress_md`、`core/tier.sh` 的 `tally_md`）：

1. 🚨 紧急 · 开发要修：今天谁要动代码；
2. 🔧 修复进度：修复有效率、该关未关个数；复发与已修未发版逐条列出（状态计数只在 📋 一处）；
3. 📋 问题盘点：本期 issue 按状态 × 平台计数（见「首屏呈现问题盘点」）；
4. 周报独有：📌 本周变化、⚖️ 待修净变化；
5. 👀 观察 · 今天（本周）不用动；
6. 📈 健康度（文档首屏到 👀 为止，健康度在正文章节）。

理由：平铺的告警行回答不了「谁今天要动什么」（2026-10-11 生产卡片 4 条 🔴 全是慢性状态，3 个复发与本周第一的崩溃 `8bc4b97e` 都没上卡片）。2026-12-21 维护者看了两张卡片后指出「几份报告没用统一性」，定为同一骨架。

#### Scenario: 🚨 与 👀 互斥

- **WHEN** 一个 issue 同时符合 🚨 与 👀 的条件
- **THEN** MUST 只进 🚨
- **AND** 已修未发版的 issue MUST NOT 进 👀，它在 🔧 的明细里逐条列出
- **AND** 🔧 是状态块不是分档：复发的 issue MAY 同时出现在 🚨 与 🔧 明细里

#### Scenario: 标题、标签与页脚两份相同

- **WHEN** 渲染日报或周报卡片
- **THEN** 标题 MUST 为「📊 崩溃日报 / 崩溃周报 · 月-日 时:分 · 判词」，判词是「N 项需开发处理」、「今日 / 本周无需开发处理」或「数据没取全」
- **AND** 标题下的标签 MUST 为「🚨 紧急 N」「🛠️ 已修未发版 N」「👀 观察 N」，两份报告用词相同
- **AND** 页脚 MUST 为「📄 完整报告 · 🗂 崩溃跟踪索引 · 📁 全部报告」

#### Scenario: 存在紧急项

- **WHEN** 本轮至少有一条 🚨
- **THEN** 卡片标题判词 MUST 写明紧急条数，header 模板 MUST 为红色
- **AND** 🚨 段 MUST 位于卡片正文最前，只有查询失败的提示可以排在它前面

#### Scenario: 无紧急项

- **WHEN** 本轮 🚨 为空，且没有查询失败
- **THEN** 卡片标题判词 MUST 写「今日无需开发处理」（周报「本周无需开发处理」），标签照样给出三项计数
- **AND** header 模板：日报「🛠️ 已修未发版」标签 > 0 为橙（与标签同口径）、周报本周有变化为橙，否则为绿
- **AND** 🚨 段 MUST 写明「本轮无需开发处理的崩溃」，MUST NOT 留空白段落——空段会被读成取数失败

#### Scenario: 每条紧急项自带理由与入口

- **WHEN** 呈现一条 🚨
- **THEN** MUST 写明平台、标题、issue 短 id、一句「为什么紧急」与 24 小时 / 7 天 / 30 天的次数和台数（见「issue 条目给出与 Firebase 同口径的三个时间窗」）
- **AND** 影响量 MUST 写「台」（`installation_uuid` 去重），MUST NOT 写「人」
- **AND** MUST 提供指向该 issue 堆栈页的直达按钮（页面没建成时指向控制台）

#### Scenario: 同一状态只有一个叫法

- **WHEN** 任一报告（卡片、文档、台账）呈现 fixmap 状态值「修了仍在」
- **THEN** MUST 显示为「复发」；没有修复提交的 MUST 显示为「未修」
- **AND** fixmap 里存的状态值 MUST 不变（L1 告警、对账、夹具都按它判）

### Requirement: 周报分档由分析层优先级契约驱动

周报的 🚨 SHALL 取自分析层产物 `priorities.json` 中的 P0 / P1 条目（P2 归 👀）。该产物 MUST 经脚本校验：数组；`issue_id` 为 32 位小写十六进制且出现在本轮 `snapshot.json`；`priority` ∈ {P0, P1, P2}。

P0 / P1 条目的 `issue_id` MUST 同时出现在本轮**数据层**快照（与「本周变化」同一窗口）；只出现在分析层快照中的条目 MUST 降为 P2。

`priorities.json` MUST NOT 成为分析层的成功判据。

#### Scenario: 契约合规

- **WHEN** `priorities.json` 校验通过且非空
- **THEN** 🚨 段 MUST 按 P0 → P1 呈现，每条带一句动作
- **AND** MUST 标注「模型分析 · 未经人工复核」

#### Scenario: 契约失效

- **WHEN** `priorities.json` 缺失、非法，或校验后为空而快照非空
- **THEN** 🚨 MUST 回落为日报分档规则（周口径数据）
- **AND** MUST 在卡片与文档显式标注「分析层优先级不可用（原因）——以下为规则判定」

#### Scenario: 编造的 issue

- **WHEN** 某条目的 `issue_id` 不在本轮快照中
- **THEN** 该条 MUST 被剔除并记日志
- **AND** MUST NOT 呈现

#### Scenario: 本周窗口内无事件的 issue

- **WHEN** 某 P0 / P1 条目的 `issue_id` 只出现在分析层快照、不在数据层快照
- **THEN** 该条 MUST 降为 P2 进 👀，理由 MUST 写明「本周窗口内无事件」及原优先级
- **AND** MUST NOT 进 🚨、MUST NOT @ 负责人
- **AND** 来源注记 MUST 写明降级条数
- **AND** 理由：topIssues 按自然日取窗（≈8 天），比数据层滚动 7×24h 宽；2026-10-26 有 3 条末次事件早于窗口的 issue 被排进 P1 并 @ 人，同卡「本周变化」却标 ✅ 消失

### Requirement: 健康度面板按平台分判

卡片 SHALL 以健康度面板呈现各端判定版本的整体指标，iOS 与 Android 分开。每个数字 MUST 独立判灯，MUST NOT 两端合用一盏灯。只有命中红 / 黄档的数字着色，正常值以裸值呈现。

日报与周报 MUST 用同一版式、同一处代码：先给结论、再给明细。每端一个色底块，依次是全版本 crash-free 的三个时间窗（24 小时 / 7 天 / 30 天）、判定版本的一句结论、超线的指标逐项（数值 + 阈值）；其余数字放进默认收起的「全部指标」面板。

周报 MUST 判近 7 天会话量第一的主力版本，其余主力版本留在健康度下方的「主力版本」表。整张卡超过大小上限时 MUST 先去掉「全部指标」面板并写明去哪看，再减少并排的 🚨 条目。周报文档第二节 MUST 始终带三个时间窗的完整表。

#### Scenario: 全版本与判定版本分开写

- **WHEN** 渲染日报或周报的健康度
- **THEN** 每端 MUST 先给全版本 crash-free（用户口径 + 会话口径），再给判定版本 / 主力版本的指标
- **AND** 全版本的数字 MUST NOT 判灯着色

#### Scenario: 一端红一端正常

- **WHEN** Android 启动 P95 为红档、iOS 为绿档
- **THEN** 只有 Android 的数字着红
- **AND** iOS 的数字 MUST NOT 着色

#### Scenario: 判定版本不是最新版

- **WHEN** 小样本回退使判定版本不同于最新版
- **THEN** 面板 MUST 另起一行呈现最新版的版本号、设备数与小样本提示
- **AND** MUST NOT 让最新版从卡片上消失

#### Scenario: 底色与结论

- **WHEN** 渲染某端的色底块
- **THEN** 有亮红的指标为红底；否则有黄档的为橙底；否则有取不到的、或性能停更的为灰底；全部正常为蓝底
- **AND** 结论 MUST 写明共几项、其中几项亮红 / 偏高
- **AND** 有指标取不到时，结论 MUST 写明缺几项和原因，MUST NOT 被「都正常」盖住

#### Scenario: 整张卡放不下

- **WHEN** 带「全部指标」面板的卡片超过大小上限
- **THEN** MUST 去掉该面板，原位写明「卡片放不下「全部指标」」和完整报告里的位置，两端的色底块 MUST 保留
- **AND** 仍放不下时才减少并排的 🚨 条目，条目 MUST NOT 丢

#### Scenario: 底色只看判灯窗口

- **WHEN** 24 小时或 30 天的值超线、7 天的值未超线
- **THEN** 底色与结论 MUST 按 7 天判定
- **AND** 明细表里超线的那一格 MAY 按同一套阈值着色

#### Scenario: 明细表的时间窗

- **WHEN** 展开日报或周报的「全部指标」面板
- **THEN** 崩溃类 MUST 给 24 小时 / 7 天 / 30 天，性能类 MUST 给最近一个完整日 / 7 天 / 30 天
- **AND** 性能的第一列 MUST 以日期命名，MUST NOT 写「24 小时」——性能表晚约 2 天
- **AND** 判灯窗口那一列的值 MUST 与判灯用的是同一个数，MUST NOT 另查一次

#### Scenario: 某个时间窗没取到

- **WHEN** 某个窗口的查询或接口失败
- **THEN** 该格 MUST 写「没取到」，MUST NOT 写 0
- **AND** 查到了但样本不够的格子 MUST 写「样本不足」，MUST NOT 写成「没取到」
- **AND** 其余窗口与另一端 MUST 照常呈现

#### Scenario: 崩溃表为空或没查到

- **WHEN** 某端崩溃数据的状态不是正常
- **THEN** 明细表三个窗口 MUST 都不给值，MUST NOT 由「0 次崩溃」算出 100%

#### Scenario: 性能数据停更

- **WHEN** 某端性能表已停更，但判灯窗口里还有停更前的数据
- **THEN** 该端 MUST NOT 为蓝底，且 MUST 写明停更几天、截至哪天

#### Scenario: 启动样本不足

- **WHEN** 判灯窗口内启动样本数低于 `PERF_P95_SAMPLE_MIN`
- **THEN** 启动 P95 MUST NOT 判灯，健康度、告警行、下钻一致
- **AND** 健康度 MUST 写明样本数与仅供参考的数值

#### Scenario: 样本不足的格子

- **WHEN** 某窗口的会话数或启动样本数低于各自的小样本阈值
- **THEN** 该格 MUST 标注小样本且 MUST NOT 着色

### Requirement: 慢帧与冻结以平台整体值判灯

慢帧与冻结的判灯值 MUST 为平台整体值（该平台全部 SCREEN_TRACE 的 `slow_frame_ratio` / `frozen_frame_ratio` 平均，与天级平台值同算法），窗口与性能段一致。最差页 MUST 继续取数并呈现，作为下钻线索，MUST NOT 参与判灯。慢帧最差页与冻结最差页 MUST 各自从达到样本下限的全部页面里取，各带各的页面名与样本数。

平台整体的窗口值与天级单日值 MUST 分开存储，MUST NOT 混入同一字段。

#### Scenario: 最差页超标而平台整体未超

- **WHEN** 最差页慢帧 87.8%、平台整体 43.6%（红档 50%）
- **THEN** 慢帧判黄档
- **AND** 最差页以明细下方的灰字呈现且 MUST NOT 着红

#### Scenario: 冻结最差页与慢帧最差页不是同一页

- **WHEN** 慢帧最差的页面冻结率为 0，另一页冻结率 5.79%
- **THEN** 冻结最差页 MUST 呈现后者及其样本数
- **AND** MUST NOT 呈现慢帧最差页的冻结率

#### Scenario: 冻结命中红档的下钻

- **WHEN** 冻结命中红档
- **THEN** 下钻图 MUST 从全部页面按冻结率排序，MUST NOT 只在慢帧最高的若干页里排

### Requirement: 红灯附下钻

健康度中命中红档的指标 SHALL 在卡片附一张下钻图，并配一句结论（哪部分拖的、占比）与一句历史（新问题 / 在改善 / 在恶化）。卡片上的下钻图 MUST NOT 超过 2 张；未命中红档的指标 MUST NOT 出图。

| 红灯 | 下钻维度 |
| --- | --- |
| 启动 P95 | 系统版本分桶 |
| 慢帧 / 冻结 | 页面 |
| 接口错误率 | 接口 |
| 崩溃率 | issue |

#### Scenario: 桶样本不足

- **WHEN** 某分桶样本数 < 20
- **THEN** 该桶 MUST NOT 呈现 P95，改标样本不足

#### Scenario: 不按机型下钻

- **WHEN** 选择性能下钻维度
- **THEN** MUST NOT 使用设备机型——单机型样本过少（实测 4–15），P95 退化为最大值

#### Scenario: 深色模式

- **WHEN** 渲染下钻图
- **THEN** 配色 MUST 使用主题自适应方案（`color_theme`），MUST NOT 写死浅色 / 深色专属色值

### Requirement: 卡片组件按内容选型

卡片组件 MUST 按下表选型。

| 内容 | 组件 |
| --- | --- |
| 🚨 条目 | `column_set` 色底块，内嵌三列 `column_set`（三个时间窗）+ `button`；第 7 条起只用色底块 + 一行次数 |
| 次要列表（👀、修复进度明细） | `collapsible_panel`（默认收起）内的 markdown 表格语法 |
| 健康度（日报、周报） | 每端一个 `column_set` 色底块，内嵌三列 `column_set`（三个时间窗）；全部指标用 `collapsible_panel`（默认收起）内的 `column_set` 分栏，MUST NOT 占用表格 |

#### Scenario: 折叠面板内需要表格

- **WHEN** 折叠面板内需要对齐成列的列表
- **THEN** MUST 使用 markdown 块中的表格语法
- **AND** MUST NOT 使用 `{tag:"table"}`——飞书拒发（`ErrCode 200621`，2026-10-11 实测）

#### Scenario: 卡片能力判断的证据

- **WHEN** 判断某组件或写法在卡片上是否可行
- **THEN** 结论 MUST 来自真实发送一张卡片
- **AND** 链接可点性 MUST 在客户端点击确认，MUST NOT 以消息读回内容为准——读回会把 markdown 表格内的链接压平成文本

#### Scenario: 整张卡的表格张数

- **WHEN** 组好一张卡片
- **THEN** 表格总数（table 组件 + markdown 表格语法）MUST NOT 超过 5 张——飞书超限拒收整张卡（`ErrCode 11310`，2026-12-30 实测）
- **AND** 版式改动 MUST 用整张成品卡真实发送验证，MUST NOT 以单段样卡代替

### Requirement: 日报按确定性规则分档

日报的分档 MUST 由脚本确定性判定，MUST NOT 调用模型。判定对象 MUST 是报告版本集（最新 2 版 ∪ 告警判定版本）。

🚨 条件（任一）：
1. 修复状态为「修了仍在」（显示为复发），且报告版本集内 7 天影响台数 > 0；
2. 未修，生命周期为新增 / 暴涨 / 回归，且 7 天影响台数 ≥ `TIER_NEW_MIN`；
3. 未修，生命周期为长期，且 7 天影响台数 ≥ `TIER_LONG_MIN`；
4. 告警判定版本的崩溃率或 ANR 率命中红档；
5. 告警判定版本的性能指标相对上一版本退化超过门槛，且两版样本均过现有样本闸门。比较窗口为近 3 个完整日，独立于健康度的判灯窗口。

已修未发版条件：修复状态为「已修未发版」、发版判定可得、issue 为 OPEN——与现 L1「代码已修但未发版」为同一判定。满足的 issue MUST NOT 进 👀，由 🔧 修复进度逐条列出。

阈值 `TIER_NEW_MIN` / `TIER_LONG_MIN` MUST 集中为 `bin/lib/common.sh` 的常量，退化门槛 MUST 为 `crash-daily.sh` 顶部常量。

#### Scenario: 复发但近期无事件

- **WHEN** 某 issue 修复状态为「修了仍在」，但报告版本集内 7 天影响台数为 0
- **THEN** MUST NOT 进 🚨
- **AND** 理由：`new_build_events` 是修复提交以来的累计量，单独使用会让早已平息的 issue 长期占据紧急档

#### Scenario: 发版判定不可得

- **WHEN** 某 issue 的 `release_check` 不为 `ok`
- **THEN** MUST NOT 依据修复状态把它判入 🚨，也 MUST NOT 当作已修未发版
- **AND** MUST 沿用既有「修复发版判定不可得（N 条）」注记，MUST NOT 退回只比时间的判定

#### Scenario: 修复进度逐条列出

- **WHEN** 呈现 🔧 修复进度
- **THEN** 复发与已修未发版 MUST 逐条列出平台、issue id（带控制台链接）、状态与修复提交标题首行，复发在前
- **AND** MUST NOT 只给计数
- **AND** 已关闭、已静音的 MUST NOT 列入（人已了结或决定不处理）

#### Scenario: 日报不呈现人工结论

- **WHEN** 渲染日报任一档
- **THEN** MUST NOT 呈现人工处置结论或周报的 P0/P1 标签
- **AND** 修复提交标题属反扫得到的机器事实，MAY 呈现

### Requirement: 首屏呈现问题盘点

日报与周报的卡片、文档首屏 MUST 呈现「📋 问题盘点」：一张「状态 × 平台」竖表，是两份报告里**唯一一处**状态计数。行依次为本期 issue、待修（└ 🔴 未修、└ ⚠️ 复发）、已修（└ 🛠️ 已修未发版、└ 📦 已发版待验、└ 🟢 已验证、└ ❔ 发版判定不可得）与 🔕 已静音；❔、🔕 只在有值时出现。

已修 = 有修复提交且没有复发；待修 = 未修 + 复发；复发 = fixmap 状态「修了仍在」且发版判定可得。

理由：三档回答「谁今天要动什么」，回答不了「这期一共多少、修了多少、还剩多少」（维护者 2026-12-21 要求）。

#### Scenario: 本期范围

- **WHEN** 计算本期 issue
- **THEN** MUST 只数本期有 FATAL 事件的 issue：日报取报告版本集（最新 2 版 ∪ 告警判定版本）近 7 天，周报取近 7 天全版本

#### Scenario: 每列守恒

- **WHEN** 某端反扫可用且没有截断
- **THEN** 该列 MUST 满足 待修 + 已修 + 已静音 = 本期 issue
- **AND** 已静音（MUTED）MUST 计入本期 issue、MUST NOT 计入已修或待修

#### Scenario: 不新增查询

- **WHEN** 计算盘点
- **THEN** MUST 只用本轮已取得的快照、fixmap、issue 开关状态与 `issue-seen.json`，MUST NOT 新增 BigQuery 查询

#### Scenario: 盘点位置

- **WHEN** 渲染日报或周报的卡片、文档首屏
- **THEN** 盘点 MUST 紧跟 🔧 修复进度，位于 👀 段之前
- **AND** MUST NOT 位于 🚨 段之前（🚨 段 MUST 位于正文最前）

#### Scenario: 某端修复反扫不可用

- **WHEN** 某端的修复反扫不可用（fixmap 缺失或该端在 `platform_unavailable`）
- **THEN** 该端除本期 issue 外各格 MUST 写「—」，脚注 MUST 写明反扫不可用
- **AND** MUST NOT 写成 0 或把全部 issue 算进待修——「没修」与「算不出」必须可区分

#### Scenario: 发版判定不可得

- **WHEN** 某 issue 有修复提交但 `release_check` 不是 ok
- **THEN** MUST 计入已修下的「❔ 发版判定不可得」行，脚注 MUST 写明「复发未判」

#### Scenario: 两端本期都没有 issue

- **WHEN** 本期两端都没有有事件的 issue
- **THEN** MUST 照样出表，各格为 0——空表会被读成取数失败

#### Scenario: 盘点算不出来

- **WHEN** 盘点计算本身失败
- **THEN** MUST 写「本轮计算失败（不是「没有问题」）」，跑批 MUST NOT 因此失败

#### Scenario: 待修年龄

- **WHEN** 待修 issue 的首次纳入日（`issue-seen.json` 的 `first`）距今 ≥ 30 天
- **THEN** 脚注 MUST 列出个数，并列出 id 与天数，按天数降序
- **AND** 措辞 MUST 是「待修 ≥30 天」、每条「纳入 N 天」，MUST NOT 写成「存在 N 天」——首次纳入日晚于 Crashlytics 首次发生

#### Scenario: 已验证算不出来

- **WHEN** 已验证本轮计算失败（`VERIFY_STATE` = failed）
- **THEN** 「└ 🟢 已验证」行 MUST 写「—」，脚注 MUST 说明这些修复计在已发版待验里、不是「修复没生效」
- **AND** 发版判定历史不足 14 天时 MUST 照常给数并注明会少判

#### Scenario: 取数被截断

- **WHEN** 某端本期 issue 行数达到取数 SQL 的上限
- **THEN** 该端总数 MUST 写成「≥N」，脚注 MUST 说明表中各数都是下限

### Requirement: issue 条目给出与 Firebase 同口径的三个时间窗

日报与周报的 🚨、👀 条目 SHALL 给出该 issue 最近 24 小时、7 天、30 天的次数；🚨 另给台数、近 7 天每日走势、集中度与 Firebase 标记。口径 MUST 与 Firebase 控制台的 issue 页一致：全部版本、次数 = 事件数、台数 = `installation_uuid` 去重。

理由：2026-12-29 群里拿 Firebase 的「24 小时 13 次」对日报的「7 天 5 台」，判定数据对不上。两边都没错，差在时间窗、版本范围和单位三处。

#### Scenario: 🚨 条目

- **WHEN** 呈现一条 🚨 且取到了时间窗数据
- **THEN** 卡片 MUST 把三个时间窗并排，次数 MUST 可点，打开 Firebase 上同一个 issue、同一段起止时间
- **AND** 第 7 条起，或整张卡片超出大小预算时靠后的条目，MAY 只给一行文字，次数与台数 MUST 一样给全
- **AND** MUST NOT 因为紧急条目多而超出飞书请求体上限
- **AND** 群消息与文档首屏 MUST 给出同样的数字

#### Scenario: 👀 条目

- **WHEN** 呈现一条 👀
- **THEN** MUST 给出三个时间窗的次数

#### Scenario: 分档不受影响

- **WHEN** 判定一个 issue 属于哪一档
- **THEN** MUST 仍按报告版本集内的 7 天台数判，MUST NOT 使用三个时间窗的数字
- **AND** 口径说明 MUST 写明两者不同

#### Scenario: 没取到

- **WHEN** 时间窗查询失败
- **THEN** MUST 写「本轮没取到」或「—」，MUST NOT 写 0
- **AND** 报告 MUST 照常产出

#### Scenario: 集中度

- **WHEN** 呈现一条 🚨 的集中度
- **THEN** MUST 取最近的、至少 3 次事件的时间窗，并写明是哪个窗；都不足 3 次则不出这一行
- **AND** 某个值占该窗次数不到 40% 时 MUST 写「分散」，MUST NOT 点名
- **AND** 该窗内只有 1 台设备时 MUST 写明「只有 1 台设备」，MUST NOT 给百分比

### Requirement: 查询失败必须在报告里写明

数据查询失败而报告照常发出时，日报和周报 MUST 写明本轮有几条查询失败，以及受影响的数字可能显示成 0 或「—」。

#### Scenario: 有查询失败

- **WHEN** 本轮至少一条数据查询失败或超时，报告仍能产出
- **THEN** 卡片和文档 MUST 在正文最前面写明失败的条数，并说明不代表没有问题
- **AND** 条数 MUST 在全部取数之后统计；例外是日报文档末尾「版本放量」表的查询，它失败时只在表内写「数据未同步」，不计入条数
- **AND** MUST NOT 写「指标全部在阈值内」
- **AND** 没有紧急项时标题判词 MUST 写「数据没取全」、header 为橙色，标题和 🚨 段 MUST NOT 写「无需开发处理」
- **AND** MUST NOT 另发执行失败的故障卡

#### Scenario: 没有查询失败

- **WHEN** 本轮查询全部成功
- **THEN** 卡片和文档 MUST NOT 出现这一行

#### Scenario: 数据源整体不可用

- **WHEN** 日报开头的探活查询失败
- **THEN** MUST 中止并发故障卡，卡上写具体原因
