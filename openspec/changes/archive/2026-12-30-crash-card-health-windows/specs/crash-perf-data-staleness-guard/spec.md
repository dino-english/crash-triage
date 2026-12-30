## MODIFIED Requirements

### Requirement: 性能窗口容忍每日批量同步滞后

性能段查询窗口 SHALL 放宽到能覆盖 firebase_performance 约 2 天的每日批量同步滞后（默认近 7 个完整日），避免窗口过窄导致的空表。「数据停更」的判据（默认 3 天）MUST 独立于该窗口，MUST NOT 随窗口放宽而变晚。

#### Scenario: 每日批量同步滞后 2 天

- **WHEN** firebase_performance 表最新数据滞后约 2 天
- **THEN** 性能段仍能在窗口内查到数据并展示
- **AND** 若窗口内仍无数据，触发「数据未同步显式告警」requirement

#### Scenario: 窗口放宽不推迟停更告警

- **WHEN** 性能段窗口为 7 天，性能表已停更超过停更判据的天数
- **THEN** MUST 触发停更提示
- **AND** MUST NOT 等到停更时间超过窗口长度才提示

#### Scenario: 只有一端停更

- **WHEN** 一端停更、另一端正常，窗口终点取两端较新的完整日，停更端近 3 个完整日一天数据都没有
- **THEN** 停更端 MUST 按「停更」呈现，MUST NOT 用窗口里剩下的旧数据判灯
