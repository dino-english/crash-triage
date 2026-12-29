## 1. 取数与渲染

- [x] 1.1 `bin/sql/crash-issue-windows.sql`：三个窗口的次数、台数、每日次数、集中度 @lead
- [x] 1.2 `bin/lib/core/window.sh`：展示字段、卡片组件、文字版 @lead
- [x] 1.3 `bin/fetch-console-stats.py` + `bin/lib/windows.sh`：用户口径 crash-free、Firebase 标记 @lead
- [x] 1.4 `bin/lib/common.sh`：`allver_crashfree` 从日报搬出 @lead

## 2. 接入

- [x] 2.1 日报：卡片、message.md、md / XML 文档 @lead
- [x] 2.2 周报：卡片、message.md、文档 @lead
- [x] 2.3 `bin/issue-pages.py`：时间窗链接不替换 @lead
- [x] 2.4 台账：`bin/render-ledger.sh` 两张表的次数列，周报取数提前到台账渲染之前 @lead
- [x] 2.5 `bin/md2docx.py`：一层嵌套列表 @lead

## 3. 测试

- [x] 3.1 `core-window.sh`、`fn-windows.sh`、`fn-ledger-windows.sh`、`fn-md2docx-list.sh`；`fn-week-card.sh`、`fn-issue-pages.sh`、`fn-ledger-*.sh` 同步；双向测试 @lead
- [x] 3.2 `check-scripts.sh` @lead
- [x] 3.3 日报、周报用生产 STATE 只读副本在本机整跑 `NO_DELIVER` @lead
- [x] 3.4 卡片实发私聊读回；日报、周报文档与台账表建临时文档读回后删除 @lead
- [x] 3.5 卡片数字与 Firebase 接口逐条对数 @lead
- [x] 3.6 审 `bin/` 的 diff，9 条意见全部处理后重跑 3.2～3.5 @crash-reviewer

## 4. 文档

- [x] 4.1 口径文档、`bin/sql/README.md`、`crash-metric-change` / `eqv-check` skill、agent 说明里的「用户率做不了」订正 @lead
