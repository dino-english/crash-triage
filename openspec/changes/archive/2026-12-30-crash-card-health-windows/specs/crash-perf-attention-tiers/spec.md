## MODIFIED Requirements

### Requirement: 健康度面板按平台分判

卡片 SHALL 以健康度面板呈现各端判定版本的整体指标，iOS 与 Android 分开。每个数字 MUST 独立判灯，MUST NOT 两端合用一盏灯。只有命中红 / 黄档的数字着色，正常值以裸值呈现。

日报 MUST 先给结论、再给明细：每端一个色底块，依次是全版本 crash-free 的三个时间窗（24 小时 / 7 天 / 30 天）、判定版本的一句结论、超线的指标逐项（数值 + 阈值）；其余数字放进默认收起的「全部指标」面板。周报为两端并排的两列。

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

- **WHEN** 渲染日报某端的色底块
- **THEN** 有亮红的指标为红底；否则有黄档的为橙底；否则有取不到的为灰底；全部正常为蓝底
- **AND** 结论 MUST 写明共几项、其中几项亮红 / 偏高
- **AND** 有指标取不到时，结论 MUST 写明缺几项和原因，MUST NOT 被「都正常」盖住

#### Scenario: 底色只看判灯窗口

- **WHEN** 24 小时或 30 天的值超线、7 天的值未超线
- **THEN** 底色与结论 MUST 按 7 天判定
- **AND** 明细表里超线的那一格 MAY 按同一套阈值着色

#### Scenario: 明细表的时间窗

- **WHEN** 展开日报的「全部指标」面板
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
- **AND** 最差页以括注呈现且 MUST NOT 着红

#### Scenario: 冻结最差页与慢帧最差页不是同一页

- **WHEN** 慢帧最差的页面冻结率为 0，另一页冻结率 5.79%
- **THEN** 冻结最差页 MUST 呈现后者及其样本数
- **AND** MUST NOT 呈现慢帧最差页的冻结率

#### Scenario: 冻结命中红档的下钻

- **WHEN** 冻结命中红档
- **THEN** 下钻图 MUST 从全部页面按冻结率排序，MUST NOT 只在慢帧最高的若干页里排

### Requirement: 卡片组件按内容选型

卡片组件 MUST 按下表选型。

| 内容 | 组件 |
| --- | --- |
| 🚨 条目 | `column_set` 色底块，内嵌三列 `column_set`（三个时间窗）+ `button`；第 7 条起只用色底块 + 一行次数 |
| 次要列表（👀、修复进度明细） | `collapsible_panel`（默认收起）内的 markdown 表格语法 |
| 健康度（日报） | 每端一个 `column_set` 色底块，内嵌三列 `column_set`（三个时间窗）；全部指标用 `collapsible_panel`（默认收起）内的 `column_set` 分栏，MUST NOT 占用表格 |
| 健康度（周报） | 两列 `column_set` |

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
