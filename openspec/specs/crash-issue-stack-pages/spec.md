# crash-issue-stack-pages Specification

## Purpose
规定 issue 堆栈页的内容、权限、更新方式和评论写回：让没有 Firebase 权限的同事看得到堆栈和处理记录，也能补记录，而且任何失败都不影响日报、周报投递。

## Requirements

### Requirement: 每个 issue 有一份不需要 Firebase 权限的堆栈页

日报、周报、台账里出现的每个 issue SHALL 有一份飞书堆栈页，内容依次为：基本信息、处理记录（Crashlytics note）、最新版本的堆栈、Firebase 链接。

页面 MUST NOT 含用户标识（用户 ID、设备 ID、安装 ID）、操作轨迹和 note 的作者账号；正文里的邮箱 MUST 遮蔽。
页面 MUST 组织内可看、可评论，MUST NOT 允许组织外访问。

#### Scenario: 没有 Firebase 权限的同事点开 issue

- **WHEN** 同事在日报、周报或台账里点 issue 编号
- **THEN** 打开的是该 issue 的堆栈页，看得到堆栈和处理记录

#### Scenario: 事件没带堆栈

- **WHEN** 该 issue 的事件都没有堆栈
- **THEN** 页面 MUST 写明没有堆栈，MUST NOT 留空

#### Scenario: 处理记录取不到

- **WHEN** note 接口失败
- **THEN** 页面 MUST 写明这次没取到，MUST NOT 写成「没有记录」

### Requirement: 投递前把 issue 链接换成堆栈页

`deliver.sh` SHALL 在发布卡片、文档、台账之前，把产物里的 Firebase issue 链接整条换成对应的堆栈页链接。其他 spec 所说的「控制台链接」指产物生成时的链接，投递时按本条替换。

#### Scenario: 带起止时刻的链接保留

- **WHEN** 链接带 `?&time=<起毫秒>:<止毫秒>`（卡片上点次数用的）
- **THEN** MUST 原样保留 Firebase 链接——换成堆栈页就看不到那段时间的数据
- **AND** 同一条目 MUST 另有指向堆栈页的按钮，没有 Firebase 权限的人也能看堆栈

#### Scenario: 页面没建成

- **WHEN** 某个 issue 的堆栈页没建成（查询失败、飞书失败、超时、别的任务占着锁、状态文件读不出来）
- **THEN** 该 issue MUST 保留 Firebase 链接
- **AND** 卡片 MUST 注明有几个没建成
- **AND** 投递 MUST 照常完成，退出码不受影响
- **AND** 发卡片之前的每个外部调用 MUST 有时间上限

#### Scenario: 台账带上最新的处理记录

- **WHEN** 台账里的 issue 有 note
- **THEN** 备注列 MUST 补上条数、最新一条的日期和开头部分

### Requirement: 更新页面不丢评论

更新已有页面 MUST 只替换有变化的那一段，MUST NOT 整份覆盖，MUST NOT 替换供评论的那一行。

#### Scenario: 出现更高版本的事件

- **WHEN** 该 issue 在更高版本上有新事件
- **THEN** 换掉基本信息和堆栈两段

#### Scenario: 同一版本有新事件

- **WHEN** 新事件的版本不高于页面上的堆栈
- **THEN** 只换基本信息，堆栈不动

### Requirement: 评论只在明确指定时写回 Crashlytics

系统 SHALL 只把以「写入note：」开头且符合现有 note 格式的评论写进 Crashlytics。写回 MUST 只新增，MUST NOT 修改或删除已有 note。开关没有打开时 MUST NOT 写。写入的 note MUST 在末尾署名「（<评论人在日报群的名字> 写）」，查不到名字时写「（飞书评论 写）」；和已有 note 只差署名的算重复，MUST NOT 再写。

#### Scenario: issue 已被 Firebase 删除

- **WHEN** 评论所在页面的 issue 在 Crashlytics 上已经不存在
- **THEN** MUST NOT 写入，并回复原因；是否存在 MUST 查 issue 本身，note 接口对不存在的 issue 也回成功

#### Scenario: 普通讨论

- **WHEN** 评论不以「写入note：」开头
- **THEN** MUST NOT 处理，也不回复

#### Scenario: 格式不对

- **WHEN** 评论以「写入note：」开头，内容不符合格式
- **THEN** MUST NOT 写入，并回复正确写法和例子

#### Scenario: 重复执行

- **WHEN** 任务再次读到已处理过的评论
- **THEN** MUST NOT 重复写入

#### Scenario: 写入成功但读回对不上

- **WHEN** 接口返回写入成功，读回却找不到这条 note
- **THEN** 回复同事「没能核对是否写成」并记为失败
- **AND** MUST NOT 再写第二遍

#### Scenario: 评论里 @ 了同事

- **WHEN** 以「写入note：」开头的评论带有 @ 或其他不是文字、链接的内容
- **THEN** MUST NOT 写入，并回复原因

#### Scenario: 评论不接受回复

- **WHEN** 要回复的是整篇评论或已解决的评论
- **THEN** 另发一条整篇评论说明结果

#### Scenario: 连续失败

- **WHEN** 评论任务连续 3 次没处理完
- **THEN** 告警一次，恢复前约每天再提醒一次
- **AND** 单条评论回复失败、单页数据异常 MUST NOT 挡住其他页
