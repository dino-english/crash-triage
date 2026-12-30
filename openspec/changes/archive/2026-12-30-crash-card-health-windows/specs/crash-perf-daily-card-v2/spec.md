## MODIFIED Requirements

### Requirement: 单元格红绿灯分级

崩溃率、慢帧占比、冻结率、启动 P95、接口错误率五个指标 SHALL 按阈值红/黄/绿三级着色，红色超阈值、黄色临近、正常不标注。着色载体为健康度面板中的各端数字，含结论下逐项列出的超线指标与明细表的格子。

判灯 MUST 按平台逐个数字独立进行，MUST NOT 两端合用一盏灯。慢帧与冻结的判灯值 MUST 为平台整体值，最差页不参与判灯。

#### Scenario: 红档超阈值着色

- **WHEN** 某指标某端值超过红档阈值（崩溃率>1%、慢帧>50%、冻结率>1%、启动 P95>2000ms、接口错误率>1%）
- **THEN** 该端该数字 MUST 用 `<font color=red>…</font>` 包红
- **AND** 另一端 MUST 按其自身值判定，MUST NOT 被连带着色

#### Scenario: 黄档临近着色

- **WHEN** 某指标某端值落在黄档（红档阈值 ≥ 值 > 黄档阈值，黄档初值采用脚本现值：崩溃率 0.5%、慢帧 30%、冻结 0.5%、启动 P95 1500ms、接口错误率 0.5%）
- **THEN** 该数字 MUST 用 `<font color=orange>…</font>` 包黄
- **AND** 黄档阈值常量与注释 MUST 显式标注「待对齐」

#### Scenario: 正常不标注

- **WHEN** 某指标某端值 ≤ 黄档阈值
- **THEN** 该数字 MUST 以裸值展示（主题自适应 default 色）
- **AND** MUST NOT 包裹任何 `<font color>` 标签

#### Scenario: 阈值集中可配

- **WHEN** 需要调整某指标红/黄档阈值
- **THEN** 只须改脚本顶部一处常量（如 `CRASH_RATE_RED`、`NET_ERR_RED`）
- **AND** 着色判定 MUST 读取常量而非散落硬编码

#### Scenario: 空值不误判

- **WHEN** 某指标某端值缺失或为「无法计算」
- **THEN** 该数字 MUST NOT 被着色判为红/黄/绿任何一档
- **AND** MUST NOT 因空值误触发分档

#### Scenario: 最差页不判灯

- **WHEN** 呈现慢帧或冻结的最差页
- **THEN** 最差页值与页面名、样本数一起，在明细表下方以灰字呈现
- **AND** MUST NOT 着红或着黄
