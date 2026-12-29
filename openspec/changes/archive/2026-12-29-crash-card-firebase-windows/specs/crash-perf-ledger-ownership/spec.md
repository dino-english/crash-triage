## ADDED Requirements

### Requirement: 现状表给出三个时间窗的次数

Issue 现状表与 NON_FATAL 现状表 SHALL 用同一列给出每条 issue 最近 24 小时、7 天、30 天的次数，与同一份周报的卡片用同一次取数。列名 MUST 带截止时刻。

理由：台账一周更新一次，不写截止时刻的「24 小时」会被当成现在的 24 小时。只改日报和周报，同一个 issue 在台账里又会对不上。

#### Scenario: 渲染现状表

- **WHEN** 周报渲染台账
- **THEN** 该列 MUST 写「24 小时 / 7 天 / 30 天」三个次数，口径为全部版本
- **AND** 列数与列序 MUST 不变——下一轮靠列序沿用首次纳入、处置状态与备注

#### Scenario: 时间窗没取到

- **WHEN** 某条 issue 没有时间窗数据
- **THEN** 7 天 MUST 用快照里的次数，24 小时与 30 天 MUST 写「—」，MUST NOT 写 0
- **AND** 台账 MUST 照常渲染

#### Scenario: 只有次数变了

- **WHEN** issue 集合与状态都与线上台账相同、只有次数变了
- **THEN** 现状表 MUST 照样替换
