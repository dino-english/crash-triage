## REMOVED Requirements

### Requirement: 技术诊断报错签名口径

**Reason**: GA4 自 2026-12-17 的日表起把 `app_diagnostic` 排除在 BigQuery 导出之外，「GA4 与 PostHog Logs 两处取、按来源各判断数」不再成立：GA4 一侧恒为 0，被当成断数反复报（失效模式 F79）。

**Migration**: 由「技术诊断报错签名口径（只取 PostHog）」取代：新数据只取 PostHog Logs，本地 GA4 历史行仍按平台 × 版本 × 天二选一作基线，断数只判 PostHog。iOS 2.1.2、Android 2.1.1 之前的旧版本 12-17 起不在统计内。

## ADDED Requirements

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

## MODIFIED Requirements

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
