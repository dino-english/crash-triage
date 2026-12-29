## MODIFIED Requirements

### Requirement: 受影响安装数口径

崩溃统计 SHALL 新增「受影响安装数」指标，口径为 `COUNT(DISTINCT installation_uuid)`，与现有「事件数 / 会话数」并列展示。

#### Scenario: 口径计算

- **WHEN** 计算某平台崩溃的受影响安装数
- **THEN** MUST 统计 crashlytics 表中 `is_fatal = TRUE` 且时间在报告窗口内的 `COUNT(DISTINCT installation_uuid)`
- **AND** MUST 与崩溃率分子同表同窗口，保证口径一致

#### Scenario: 与事件数会话数并列

- **WHEN** 展示崩溃统计
- **THEN** 受影响安装数 MUST 与「事件数 / 会话数」并列呈现（如 `受影响安装 iOS N / Android M`）
- **AND** MUST NOT 用 `session_id` 或 `user.id` 冒充安装数（Android 无 `user.id`，session 与 installation 是两套 ID）

#### Scenario: 不做 crash-free 用户率

- **WHEN** 需要表达用户维度的崩溃率
- **THEN** MUST 直接取 Firebase 给的全版本 crash-free 用户率，MUST NOT 用 BigQuery 自己算
- **AND** 理由：BigQuery 里缺乏可靠的「总用户数」分母（sessions.`instance_id` 与 crashlytics.`installation_uuid` 是两套 ID，对不上）
