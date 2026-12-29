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

### Requirement: 卡片组件按内容选型

卡片组件 MUST 按下表选型。

| 内容 | 组件 |
| --- | --- |
| 🚨 条目 | `column_set` 色底块，内嵌三列 `column_set`（三个时间窗）+ `button`；第 7 条起只用色底块 + 一行次数 |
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

### Requirement: 健康度面板按平台分判

卡片 SHALL 以健康度面板呈现各端判定版本的整体指标，iOS 与 Android 分列。每个数字 MUST 独立判灯，MUST NOT 两端合用一盏灯。只有命中红 / 黄档的数字着色，正常值以裸值呈现。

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

## ADDED Requirements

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
