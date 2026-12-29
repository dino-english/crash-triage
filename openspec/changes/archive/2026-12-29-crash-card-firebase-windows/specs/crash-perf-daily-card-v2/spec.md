## MODIFIED Requirements

### Requirement: 受影响安装数并列与小样本提示

卡片 SHALL 为每条 issue 级条目给出影响量：🚨 给 24 小时 / 7 天 / 30 天的次数与台数，👀 给三个时间窗的次数（见 `crash-perf-attention-tiers`「issue 条目给出与 Firebase 同口径的三个时间窗」）。台数 = 受影响安装，沿用 `COUNT(DISTINCT installation_uuid)` 口径；当某平台判定版本或最新版会话数低于阈值时，相关数字 SHALL 追加「⚠️ 样本小」提示。

#### Scenario: 受影响安装数并列

- **WHEN** 卡片呈现一条 🚨
- **THEN** 每个时间窗 MUST 同时给出次数与台数
- **AND** 台数 MUST 沿用既有 `COUNT(DISTINCT installation_uuid)` 口径

#### Scenario: 小样本提示

- **WHEN** 某平台版本当日会话数 < `SAMPLE_SESSION_MIN`（可配）
- **THEN** 该版本相关数字 MUST 追加「⚠️ 样本小」提示
- **AND** 提示 MUST 只标注不省略数据

### Requirement: 卡片并列呈现最新版与全版本的整体健康指标

卡片 MUST 同时呈现最新版本（或判定版本、主力版本）与全版本口径的整体健康指标：前者给 crash-free 会话率，后者给 crash-free 用户率与会话率，每个数字 MUST 各自标注口径。

理由：新版本刚放量时会话量极小，其比率不具统计意义，却是卡片上唯一的健康数字——读者会据此判断整体健康，而那是错的。全版本值才回答「整体健不健康」，也才是与外部控制台数量级可对照的那个。

#### Scenario: 新版本样本极小

- **WHEN** 最新版本的会话数低于小样本阈值
- **THEN** 其比率仍呈现但带小样本提示
- **AND** 全版本比率并列呈现，使读者不会把小样本值当作整体健康

#### Scenario: 两个口径并列

- **WHEN** 卡片同时呈现两个口径
- **THEN** 各自标注是最新版本还是全版本
- **AND** MUST NOT 让读者误以为是同一口径的两个数
