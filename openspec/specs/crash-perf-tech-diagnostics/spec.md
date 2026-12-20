# crash-perf-tech-diagnostics Specification

## Purpose
定义 App 技术诊断报错（`app_diagnostic`，2026-12-20 起只取 PostHog Logs）的监控契约：签名口径、激增判定、每小时告警的去重与投递，以及在日报、周报中的呈现，让非崩溃类的线上故障在用户反馈之前被看见。

## Requirements

### Requirement: 激增判定是确定性的纯函数

激增判定 MUST 由确定性规则完成，MUST NOT 调用模型。判定输入为某签名在一个时间桶内的受影响设备数与同一时段的历史基线；基线 MUST 取「前 7 天同一小时（或同一日）」的值，而不是全天平均，以免作息高峰被判为激增。命中条件为「受影响设备数 ≥ 下限」且「≥ 基线 × 倍数」，下限与倍数 SHALL 为可配常量，默认值由回测确定并记入 design。

#### Scenario: 11-23 引导 409 被判为激增

- **WHEN** 输入 2026-11-23 17 点（MYT）`/app/v2/onboarding-journey/bootstrap` × `http_409` 的小时数据（13 台设备，前 7 天同小时基线约 2）
- **THEN** 判定为激增

#### Scenario: 每晚作息高峰不判为激增

- **WHEN** 购买接口 `biz_40010` 在 21 点的设备数与前 7 天同一小时相当
- **THEN** 判定为平稳

#### Scenario: 基线不足时不放大

- **WHEN** 某签名前 7 天同小时基线为 0
- **THEN** 倍数比较按基线 1 计算，仍须满足设备数下限才判激增

### Requirement: 每小时激增告警

系统 SHALL 每小时检查一次当天的接口类签名，命中激增即发送一张告警卡片；并 SHALL 用更完整的数据复判上一小时，复判时才达到阈值的签名另发一张「复判补报」卡。卡片 MUST 写明：签名（接口与错误码）、当前小时受影响设备 / 用户数与基线、首次进入激增的时刻（MYT）、按平台 × 版本的分布（PostHog Logs 没有国家，不列国家），以及受影响设备在同一时段拿到的策略配置分布（`config_source_type`、`config_data_id`）。卡片 MUST NOT 给出根因结论。

#### Scenario: 告警附上可定位的分布

- **WHEN** 某签名命中激增且受影响设备大多拿到同一组实验配置
- **THEN** 卡片的策略配置分布中能看到该组 `config_data_id` 及其占比

#### Scenario: 同一签名不重复轰炸

- **WHEN** 同一签名在 6 小时内连续多个小时命中激增
- **THEN** 只在第一次命中时发卡片；之后的小时（含复判）只更新运行数据，不再投递

#### Scenario: 检查失败不冒充平稳

- **WHEN** 查询失败或数据未更新
- **THEN** 本次运行以非零退出码结束并留下失败记录，MUST NOT 当作「没有激增」静默通过

#### Scenario: 晚到事件让上一小时事后达到阈值

- **WHEN** 某签名在整点后 5 分钟判定时未达阈值，下一小时运行时用更完整的数据复判达到阈值，且 6 小时内未报过
- **THEN** 发一张「复判补报」卡，标题写被复判的小时，分布按被复判的小时取
- **AND** 该签名在本小时也激增时只进本小时的卡片，并写明从被复判的小时起持续

### Requirement: 告警投递目标由机器决定

每小时告警的投递目标 SHALL 由运行机器的本地配置决定，与日报群目标分开配置；未配置时 MUST 跳过投递并记录，MUST NOT 回落到日报群。目标由维护者指定，改发其他群也要维护者决定：试运行期间（2026-11-26 ～ 11-27）是只有维护者能看到的「Dino AI 客服测试」群，2026-11-27 起生产机是日报群。

#### Scenario: 首周只发维护者能看到的会话

- **WHEN** 本地配置的诊断告警目标是维护者指定的测试群（试运行期间）或维护者的 `ou_` 私聊（开发机）
- **THEN** 告警只出现在该会话，不出现在「Dino 崩溃 & 性能日/周报」群

#### Scenario: 告警只出现在配置的会话

- **WHEN** 本地配置的诊断告警目标是某个会话（生产机为日报群；开发机为维护者的 `ou_` 私聊）
- **THEN** 告警只出现在该会话；开发机自测不会发进日报群

#### Scenario: 未配置目标

- **WHEN** 本地未配置诊断告警目标
- **THEN** 运行照常完成计算，投递步骤跳过并在日志中写明原因，不发往任何群

### Requirement: L0 停摆在日报卡片上可见

L0 启用后（本机存在 L0 的健康记录），L1 日报 SHALL 检查 L0 的健康记录：超过 3 小时没有运行、最近一次失败、或者健康记录读不出时，卡片摘要 MUST 加一行写明。L0 健康或未启用时，卡片 MUST 与本 change 之前一致。

#### Scenario: 定时任务停了

- **WHEN** L0 的最近一次运行在 3 小时以前
- **THEN** 当天日报卡片写明「L0 已 N 小时没有运行」，不能因为 L0 没发卡就当作没有激增

#### Scenario: L0 未启用

- **WHEN** 本机没有 L0 的健康记录
- **THEN** 日报卡片不加这一行

### Requirement: 日报呈现技术诊断报错

L1 日报文档 SHALL 新增「技术诊断报错」一节，按受影响设备数降序列出日报版本列（最新 2 个版本 ∪ 主力补充列，与日报其他按版本分列的表同一份）的头部签名（两类各自排序），每行给出前一日值与前 7 日均值；接口类另给出签名级是否激增，流程类不判激增（日级阈值只对接口类回测过）。卡片 MUST 只在当日有签名命中日级激增、或本节取数失败时在摘要中加一行；平稳且取数成功时卡片 MUST 与本 change 之前一致。取数失败 MUST NOT 冒充平稳。原有崩溃、性能、放量各段的口径与呈现 MUST NOT 改变。

#### Scenario: 平稳日卡片不变

- **WHEN** 当日没有任何签名命中日级激增
- **THEN** 卡片内容与未启用本能力时相同，文档仍有「技术诊断报错」一节

#### Scenario: 取数失败不冒充平稳

- **WHEN** 本节取数或计算失败
- **THEN** 日报照常产出，文档该节写「取数失败」，卡片摘要加一行写明取数失败；MUST NOT 因此发送故障告警卡

#### Scenario: 激增日卡片加一行

- **WHEN** 前一日某签名命中日级激增
- **THEN** 卡片摘要出现一行，写明签名、受影响设备数与基线，并链接到文档该节

### Requirement: 周报呈现技术诊断报错

L2 周报 SHALL 新增「技术诊断报错」一节，含：本周头部签名及其环比、本周新出现的签名（前 4 周未出现）、连续高位的签名。变化检测 MUST 由确定性计算完成，MUST NOT 依赖模型判断。

#### Scenario: 新签名被单列

- **WHEN** 某签名本周首次出现且受影响设备数达到下限
- **THEN** 它出现在「本周新出现」列表中，并标注首次出现日期

### Requirement: 技术诊断报错签名口径（只取 PostHog）

系统 SHALL 从 App 上报的 `app_diagnostic` 技术诊断取两类报错签名，并按平台 × 版本统计受影响设备数（PostHog 中为 `firebase_id` 去重，与 GA4 的 `user_pseudo_id` 同值）与受影响用户数（PostHog 中为 `uid` 去重，空值不计）。新数据 MUST 只取自 PostHog Logs（只算 `env=production`；App 从 iOS 2.1.2、Android 2.1.1 起改发 PostHog），MUST NOT 再查询 GA4 导出（GA4 自 2026-12-17 的日表起把 `app_diagnostic` 排除在 BigQuery 导出之外）。本地已存的 GA4 历史行 MAY 继续作为基线与「前 N 周未出现」的历史；同一平台 × 版本 × 日两边都有行时 MUST 只取设备数较多的一边，MUST NOT 相加：

1. 接口类：`diagnostic_id='api_result'` 的 `target × code`，排除 2xx 成功码与空 `code`；
2. 流程类：`diagnostic_id × reason`，只取 `result` 为 `tech_fail` 且 `record_type` 为 `outcome` 的事件，排除接口层的三个 `diagnostic_id`。

同一次请求会同时上报 `api_result` 与 `api_request_result`，接口类 MUST 只用 `api_result` 计数，MUST NOT 两类相加当作请求数。

#### Scenario: 一次请求不重复计数

- **WHEN** 某设备的一次被拒请求同时产生 `api_result` 与 `api_request_result` 两条事件
- **THEN** 该签名的受影响设备数计 1、事件数计 1

#### Scenario: 业务正常态不成为流程类签名

- **WHEN** 某流程诊断的 `result` 为 `rejected` 或 `user_abort`（如 `subscription_operation × no_restorable_purchase`）
- **THEN** 该事件不计入任何流程类签名（这两类多为业务正常态：无可恢复购买、不适用、用户取消）

#### Scenario: GA4 恒为 0 不报警

- **WHEN** GA4 导出里 `app_diagnostic` 一条都没有，PostHog 照常有数据
- **THEN** 每小时告警不发「数据缺失」、以退出码 0 结束；日报、周报的这一节照常呈现 PostHog 的数据，不显示「取数失败」；三条链路都不发起 GA4 查询

#### Scenario: 历史 GA4 行仍作基线且不重复计数

- **WHEN** 前 7 天的本地聚合里某版本某天在 GA4 有 2 台、PostHog 有 23 台
- **THEN** 该天该版本只计 PostHog 的 23 台；只有 GA4 行的旧版本那天按 GA4 计入基线

#### Scenario: PostHog 断数照常报

- **WHEN** PostHog 某天没有任何 `app_diagnostic` 事件，而前 7 天每天都有
- **THEN** 日报、周报的这一节显示「取数失败」
- **WHEN** PostHog 某小时与上一小时都没有任何接口结果事件（`diagnostic_id='api_result'`，成功与失败都算），而前 7 天同一小时每天都有
- **THEN** 每小时告警发「数据缺失」并写明是 PostHog

#### Scenario: 没有人报错不算断数

- **WHEN** PostHog 某小时与上一小时接口报错为 0 条，但仍有接口结果事件
- **THEN** 每小时告警不发「数据缺失」，照常以退出码 0 结束

#### Scenario: 一整天没有人报错不算断数

- **WHEN** PostHog 某天接口类与流程类报错都是 0 行，但当天仍有 `app_diagnostic` 事件
- **THEN** 日报、周报的这一节照常呈现，不显示「取数失败」

#### Scenario: PostHog 取数失败不冒充平稳

- **WHEN** PostHog 取数失败（或未配置凭据）
- **THEN** 日报、周报的这一节显示「取数失败」，每小时告警非零退出并发失败告警

#### Scenario: 成功码不成为签名

- **WHEN** `api_result` 的 `code` 为 `http_200` 或为空
- **THEN** 该事件不计入任何接口类签名
