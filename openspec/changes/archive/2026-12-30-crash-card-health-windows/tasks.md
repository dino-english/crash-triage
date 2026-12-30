## 1. 取数

- [x] 1.1 `bin/sql/perf-windows.sql`：一次取回多个窗口 @lead
- [x] 1.2 `bin/fetch-console-stats.py` + `bin/lib/windows.sh`：用户口径支持多个窗口，单个窗口时输出不变 @lead
- [x] 1.3 `bin/sql/perf-screens.sql`：条数上限改占位符；冻结最差页从全部页面里取 @lead
- [x] 1.4 日报：`PERF_DAYS` 7 天，`PERF_STALE_DAYS`、`PERF_REGRESS_DAYS` 各 3 天；三个窗口并进各版本的 `m-*.json` @lead

## 2. 渲染

- [x] 2.1 `health_data`（日报）+ `health_card_defs`（`core/window.sh`）；卡片与 message.md 同一份数据 @lead
- [x] 2.2 冻结下钻用全部页面；口径说明、首周注记 @lead
- [x] 2.3 单端停更不用旧数据判灯；启动 P95 样本不足不判灯；缺数写原因 @lead

## 3. 测试

- [x] 3.1 夹具同步与新增，双向测试 @lead
- [x] 3.2 `check-scripts.sh` @lead
- [x] 3.3 用生产 STATE 只读副本在本机整跑 `NO_DELIVER`，量卡片大小 @lead
- [x] 3.4 整张卡表格不超过 5 张；卡片实发私聊读回；文档建临时文档读回后删除 @lead
- [x] 3.5 卡片数字与 BigQuery、Firebase 接口对数；周报 SQL 渲染前后一致 @lead
- [x] 3.6 审 `bin/` 的 diff，意见处理后重测 @crash-reviewer

## 4. 文档

- [x] 4.1 口径文档、失效模式登记、`bin/sql/README.md`、`crash-report-design` skill @lead
