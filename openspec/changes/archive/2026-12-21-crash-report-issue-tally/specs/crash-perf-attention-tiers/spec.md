## MODIFIED Requirements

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
- **THEN** 标题 MUST 为「📊 崩溃日报 / 崩溃周报 · 月-日 时:分 · 判词」，判词是「N 项需开发处理」或「今日 / 本周无需开发处理」
- **AND** 标题下的标签 MUST 为「🚨 紧急 N」「🛠️ 已修未发版 N」「👀 观察 N」，两份报告用词相同
- **AND** 页脚 MUST 为「📄 完整报告 · 🗂 崩溃跟踪索引 · 📁 全部报告」

#### Scenario: 存在紧急项

- **WHEN** 本轮至少有一条 🚨
- **THEN** 卡片标题判词 MUST 写明紧急条数，header 模板 MUST 为红色
- **AND** 🚨 段 MUST 位于卡片正文最前

#### Scenario: 无紧急项

- **WHEN** 本轮 🚨 为空
- **THEN** 卡片标题判词 MUST 写「今日无需开发处理」（周报「本周无需开发处理」），标签照样给出三项计数
- **AND** header 模板：日报报告版本集内有已修未发版为橙、周报本周有变化为橙，否则为绿
- **AND** 🚨 段 MUST 写明「本轮无需开发处理的崩溃」，MUST NOT 留空白段落——空段会被读成取数失败

#### Scenario: 每条紧急项自带理由与入口

- **WHEN** 呈现一条 🚨
- **THEN** MUST 写明平台、标题、issue 短 id、一句「为什么紧急」与 7 天影响台数
- **AND** 影响量 MUST 写「台」（`installation_uuid` 去重），MUST NOT 写「人」
- **AND** MUST 提供指向该 issue 控制台的直达按钮

#### Scenario: 同一状态只有一个叫法

- **WHEN** 任一报告（卡片、文档、台账）呈现 fixmap 状态值「修了仍在」
- **THEN** MUST 显示为「复发」；没有修复提交的 MUST 显示为「未修」
- **AND** fixmap 里存的状态值 MUST 不变（L1 告警、对账、夹具都按它判）

### Requirement: 卡片组件按内容选型

卡片组件 MUST 按下表选型。

| 内容 | 组件 |
| --- | --- |
| 🚨 条目 | `column_set` 色底块 + `button` |
| 次要列表（👀、修复进度明细） | `collapsible_panel`（默认收起）内的 markdown 表格语法 |
| 健康度 | 两列 `column_set` |

#### Scenario: 折叠面板内需要表格

- **WHEN** 折叠面板内需要对齐成列的列表
- **THEN** MUST 使用 markdown 块中的表格语法
- **AND** MUST NOT 使用 `{tag:"table"}`——飞书拒发（`ErrCode 200621`，2026-10-11 实测）

#### Scenario: 卡片能力判断的证据

- **WHEN** 判断某组件或写法在卡片上是否可行
- **THEN** 结论 MUST 来自真实发送一张卡片
- **AND** 链接可点性 MUST 在客户端点击确认，MUST NOT 以消息读回内容为准——读回会把 markdown 表格内的链接压平成文本

## ADDED Requirements

### Requirement: 日报按确定性规则分档

日报的分档 MUST 由脚本确定性判定，MUST NOT 调用模型。判定对象 MUST 是报告版本集（最新 2 版 ∪ 告警判定版本）。

🚨 条件（任一）：
1. 修复状态为「修了仍在」（显示为复发），且报告版本集内 7 天影响台数 > 0；
2. 未修，生命周期为新增 / 暴涨 / 回归，且 7 天影响台数 ≥ `TIER_NEW_MIN`；
3. 未修，生命周期为长期，且 7 天影响台数 ≥ `TIER_LONG_MIN`；
4. 告警判定版本的崩溃率或 ANR 率命中红档；
5. 告警判定版本的性能指标相对上一版本退化超过门槛，且两版样本均过现有样本闸门。

已修未发版条件：修复状态为「已修未发版」、发版判定可得、issue 为 OPEN——与现 L1「代码已修但未发版」为同一判定。满足的 issue MUST NOT 进 👀，由 🔧 修复进度逐条列出。

阈值 `TIER_NEW_MIN` / `TIER_LONG_MIN` 与退化门槛 MUST 集中为脚本顶部常量。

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

## REMOVED Requirements

### Requirement: 日报分档为确定性规则

**Reason**: 已修未发版不再单成 ⏳ 档，改由 🔧 修复进度逐条列出（design D11，维护者 2026-12-21 定日报周报同一骨架）；「按影响台数排序」随之取消——🔧 明细覆盖近 90 天的修复，多数条目没有报告版本集内的台数可排。其余判定条件原样保留。

**Migration**: 见本 change ADDED「日报按确定性规则分档」：🚨 条件、阈值常量、发版判定不可得、日报不呈现人工结论原样保留；⏳ 条件改为「已修未发版不进 👀，由 🔧 逐条列出」。
