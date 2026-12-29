## MODIFIED Requirements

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
