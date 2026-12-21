## MODIFIED Requirements

### Requirement: 标识匹配须避免误判

短标识匹配 MUST 限定在约定格式内， MUST NOT 因提交 message 中出现相似字符串而误判。

只搬运提交信息、本身不修代码的提交 MUST NOT 被当成修复提交：合并提交（两个及以上父提交）与 subject 为 `chore(merge)` 的长期分支同步提交。被它们带过来的原修复提交仍在反扫范围内，代表提交 MUST 落回原修复提交。

理由：2026-12-21 iOS `9a4f2bd3a` / `edb356077` 把 main 同步进 dev-2.4.0，squash 正文搬运了「关联 Crashlytics <id>」；它们比原修复新，被当成「最新一次修复」，已随 2.3.0 上线的 `04deebf6` / `b81cdd71` 被翻回「已修未发版」。

#### Scenario: message 含相似但非标记的字符串

- **WHEN** 提交 message 含 8 位十六进制但不在 `[crash:...]` 格式内
- **THEN** 不被识别为修复提交

#### Scenario: 短标识对应多个 issue

- **WHEN** 某 8 位短标识在当前 issue 集合中匹配到多于一个
- **THEN** 不自动更新任何一个
- **AND** 在产出中标明该歧义待人工确认

#### Scenario: 同步提交搬运了修复提交的标识

- **WHEN** 一个 subject 为 `chore(merge)` 的提交或合并提交的 message 带有 Crashlytics 标识
- **THEN** MUST NOT 识别为修复提交
- **AND** 其他 `chore` 提交（如 `chore(deps)` 依赖升级修崩溃）MUST 仍被识别

## ADDED Requirements

### Requirement: 已验证是呈现层标注，不改四态判定

已发版待验的条目同时满足下列条件时，日报、周报与台账 MUST 把它呈现为「🟢 已验证」：

- `release_check` 为 ok；
- 含修复的包上 0 事件（`new_build_events` = 0）；
- 同一修复提交首次判成「已发版待验」的日子距今 ≥ 14 天。首次判定日 MUST 取 `$STATE/runs/` 里保留的历史 fixmap 中、**同一 issue 同一修复提交**最早的一天，MUST NOT 为此新增 BigQuery 查询。

`verified` 是附加字段，`status` MUST 保持四态之一：L1 告警与对账仍按四态判。

理由：「已发版待验」无论上线 1 天还是 60 天都长得一样，读者分不出「还没人用新包」与「新包确实不崩了」。

#### Scenario: 上线不满 14 天

- **WHEN** 条目已发版待验、新包 0 事件，但首次判定日距今不足 14 天
- **THEN** MUST 仍呈现为「已发版待验」

#### Scenario: 历史 fixmap 里找不到首次判定日

- **WHEN** `$STATE/runs/` 里没有该条判成「已发版待验」的记录（新上线，或 runs/ 被清空）
- **THEN** MUST NOT 标为已验证

#### Scenario: 换了修复提交

- **WHEN** 同一 issue 的修复提交换成了更新的一次（第二次修复、cherry-pick），新提交首次判成已上线不足 14 天
- **THEN** MUST NOT 标为已验证，MUST NOT 继承旧提交的首次判定日

#### Scenario: 已验证算不出来

- **WHEN** 首次判定日的汇总或标注失败，或 `$STATE/runs/` 最早一天距今不足 14 天
- **THEN** 日报与周报 MUST 明说「已验证本轮计算失败（不是「修复没生效」）」或「发版判定历史不足 14 天」，且 MUST NOT 计算修复有效率

#### Scenario: 新包上有事件

- **WHEN** 含修复的包上有事件
- **THEN** MUST NOT 标为已验证（四态判定此时为「修了仍在」，显示为复发）

#### Scenario: 台账

- **WHEN** 台账渲染已验证的条目
- **THEN** 处置状态列与时间线 MUST 写「已验证」，其余（如「旧包仍崩 N 次」）照旧附在后面
- **AND** 没有 `verified` 字段的旧 fixmap MUST 与改前渲染相同

### Requirement: 修复进度呈现修复有效率

日报与周报的 🔧 修复进度 MUST 由同一函数（`core/fixrelease.sh` 的 `fix_progress_md`）生成，并呈现**修复有效率** = 已验证 ÷（已验证 + 复发）。MUST 以分数呈现，MUST NOT 单独呈现百分比；分母不含还没结论的「已发版待验（未满 14 天）」与「已修未发版」；复发 MUST 只算发版判定可得的；有效率 MUST NOT 看 Crashlytics 开关状态。

理由：分母目前是个位数到十几，百分比是伪精度；已验证但没关的 issue，修复同样有效。

#### Scenario: 写明范围

- **WHEN** 呈现修复进度
- **THEN** MUST 写明范围「近 90 天有修复提交的 issue（含 ANR，不限本期）」——它与问题盘点（本期 FATAL）不是同一批 issue
- **AND** MUST NOT 再给一行四态计数：状态计数只在问题盘点一处

#### Scenario: 没有已有结论的条目

- **WHEN** 已验证与修了仍在都是 0
- **THEN** MUST 写明「暂无结果已知的修复」，MUST NOT 写成 `0 / 0` 或 0%——读者要能看出是「还没有结论」而不是「全部失败」

#### Scenario: 发版判定不可得的条目

- **WHEN** 某条修复的 `release_check` 不是 ok
- **THEN** MUST NOT 列进复发 / 已修未发版明细，MUST NOT 计入「🛠️ 已修未发版」标签
- **AND** 有效率一行 MUST 注明「另有 N 条发版判定不可得，未计入」

#### Scenario: 修复反扫失败

- **WHEN** fixmap 缺失、不是 `{mapped: {…}}`，或两端都在 `platform_unavailable`
- **THEN** 🔧 修复进度 MUST 整块写明原因并注明「不是「没有修复」」，MUST NOT 显示成「暂无结果已知的修复」
- **AND** 标题标签 MUST 写「🛠️ 已修未发版 —」，MUST NOT 写 0

#### Scenario: 一端修复反扫不可用

- **WHEN** 只有一端在 `platform_unavailable`
- **THEN** 🔧 第一行 MUST 写明该端反扫不可用、以下只含另一端

### Requirement: 修复进度给出该关未关与修复明细

🔧 修复进度 MUST 给出**该关未关** = 已验证且 Crashlytics 仍是 OPEN 的 issue 数，并逐条列出复发与已修未发版。流水线 MUST NOT 替人关闭 issue。

#### Scenario: 该关未关的明细

- **WHEN** 该关未关 > 0
- **THEN** 卡片 MUST 只给个数并写「明细见完整报告」，明细（逐条 issue 与控制台链接）MUST 只放进完整报告（文档）
- **AND** 理由：飞书卡片请求体上限 30 KB，超限整张发不出去；群里只投递卡片，没有另发的群消息

#### Scenario: 复发与已修未发版明细

- **WHEN** 呈现明细
- **THEN** MUST 只列发版判定可得的复发与已修未发版，复发在前；已关闭、已静音 MUST NOT 列入
- **AND** 标题标签「🛠️ 已修未发版 N」MUST 与明细同一口径

### Requirement: 周报呈现待修净变化

非基线轮的周报 MUST 按端呈现：本周新增数、本周修复数、净变化（新增 − 本周修复）。基线轮 MUST NOT 呈现（没有新增口径）。

本周修复 MUST 只数修复提交落在本轮窗口内、且本期或上期快照有 FATAL 事件的 issue——与「新增」（只算 FATAL）是同一批 issue，ANR 的修复 MUST NOT 拿去抵 FATAL 的新增。

#### Scenario: 基线轮

- **WHEN** 本轮是生命周期基线轮
- **THEN** MUST NOT 呈现待修净变化

#### Scenario: 非基线轮

- **WHEN** 本轮不是基线轮
- **THEN** 每端 MUST 呈现新增数、本周修复数与带正负号的净变化
- **AND** 卡片与文档 MUST 都说明「本周修复」的定义与「净 > 0 表示新增比修得快」

#### Scenario: 某端修复反扫不可用

- **WHEN** 某端修复反扫不可用（fixmap 坏了算两端）
- **THEN** 该端 MUST 写「本周修复未计算（修复反扫不可用）」，MUST NOT 写成本周修复 0 与净 +N
