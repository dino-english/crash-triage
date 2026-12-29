## MODIFIED Requirements

### Requirement: 数据层不依赖模型

L2 的崩溃快照 `snapshot.json` MUST 由纯脚本产出，取数过程 MUST NOT 调用任何大模型或 MCP。

数据层 MUST 产出与模型路径一致的结构 `{"ios":[...],"android":[...]}`，每条至少含 `id` / `title` / `events` / `users` / `fix_commit` / `fix_branches`，使下游（变化检测、台账渲染、卡片）无需感知数据来源。

#### Scenario: 模型完全不可用时数据层照常产出

- **WHEN** 模型额度耗尽（HTTP 429）、模型服务不可达，或显式设置 `CRASH_REPORT_SKIP_ANALYSIS=1`
- **THEN** 数据层 MUST 正常产出 `snapshot.json`
- **AND** 变化检测、修复状态反扫、台账现状表与变更时间线 MUST 正常产出
- **AND** `crash-weekly.sh` MUST 以退出码 0 结束并产出完整投递清单

#### Scenario: 数据层取数失败必须显式失败

- **WHEN** 任何一条取 issue 的查询失败或超时，或 iOS 与 Android 两端均未返回任何 issue
- **THEN** 数据层 MUST 以非零退出码中止，日志写明是哪一条查询
- **AND** 周报 MUST 发故障卡写明原因，MUST NOT 更新台账和对比基线——把没取到的一端当成空列表，会把那一端的旧 issue 全部写成「消失」
- **AND** MUST NOT 产出「本周零崩溃」这类看起来正常的报告——把取数故障渲染成业务结论是最坏的错误报告
