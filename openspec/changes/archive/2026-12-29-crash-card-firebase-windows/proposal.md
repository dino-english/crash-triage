## Why

2026-12-29 日报群里有人指出：Android 崩溃 `f4e23ef0` 过去 24 小时有 13 次，日报对不上。核对后数字没有错，差在口径：
Firebase 看板默认按「最近 24 小时 / 7 天 / 30 天」看次数，日报只给「7 天影响台数」，而且按报告版本分列。
同一个 issue 在两边是 13 次、17 次、5 台，读者没法对照，只能怀疑数据。

维护者看过模拟卡（12-29）后定：日报和周报都按模拟卡的版式改；台账也要一起。提出疑问的人随后也要求把崩溃次数显示出来。

| 控制台上能看到 | 卡片原来 | 缺 |
| --- | --- | --- |
| 单个 issue 24 小时 / 7 天 / 30 天的次数与用户数 | 7 天台数（报告版本内） | 次数、另外两个窗口 |
| 每日趋势 | 无 | 突增还是一直有 |
| 机型 / 系统 / 页面 / 前后台占比 | 文档里按版本汇总，不到单个 issue | 单个 issue 集中在哪 |
| 顶部的 Crash-free users | 只有会话口径 | 用户口径；文档还写着「不可得」 |
| issue 标记（关闭后重现、近 7 天首次出现等） | 无 | 标记 |

## What Changes

- **🚨 每条给三个窗口**：24 小时 / 7 天 / 30 天的次数和台数并排，次数可点，打开 Firebase 上同一个 issue、同一段时间。原来的「7 天：<版本> N 台」一行由它取代。
- **🚨 每条补三行**：近 7 天每日走势；最近一个有 3 次以上事件的窗口集中在哪（系统、页面、机型、前后台）；Firebase 自己打的标记（有才显示）。
- **👀 观察表**：日报「7天台数」列换成「次数 24时/7天/30天」，周报加同一列。
- **📈 健康度**：两份报告都给全版本 crash-free 的用户口径（= Firebase 看板顶部那个数）和会话口径。
- **台账**：两张现状表的次数列（原「事件量趋势」「事件」，实际只有一个 7 天次数）换成三个窗口的次数，列名带截止时刻；列数和位置不变。
- 群消息（message.md）和文档首屏同步，两份报告用同一处代码。
- 订正「用户率不可得」：BigQuery 算不出，Crashlytics 接口给得出。

**不变**：分档判定、阈值、告警。紧急不紧急仍只看报告版本内的 7 天台数。

## Capabilities

### New Capabilities

（无）

### Modified Capabilities

- `crash-perf-attention-tiers`：🚨 条目的内容、组件选型、健康度面板。
- `crash-perf-crash-free-rate`：用户口径从「不可得」改为「全版本可得，来自 Firebase」。
- `crash-perf-daily-monitoring`、`crash-perf-impact-summary`：同一条过期结论的另外两处。
- `crash-perf-daily-card-v2`：issue 级影响量、全版本健康指标。
- `crash-issue-stack-pages`：时间窗链接不换成堆栈页。
- `crash-perf-ledger-ownership`：现状表的次数列。

## Impact

- 新增：`bin/sql/crash-issue-windows.sql`、`bin/lib/core/window.sh`（渲染，纯函数）、`bin/lib/windows.sh`（取数）、`bin/fetch-console-stats.py`（Crashlytics 接口）。
- 修改：`bin/crash-daily.sh`、`bin/crash-weekly.sh`、`bin/render-ledger.sh`（次数列）、`bin/lib/common.sh`（`allver_crashfree` 从日报搬出，两份共用）、`bin/issue-pages.py`（时间窗链接不替换）、`bin/md2docx.py`（支持一层嵌套列表，周报 🚨 每条下面要挂几行）。
- 查询：日报、周报每次各多 2 条窗口查询，周报另多 2 条全版本会话查询；单条扫描量不到 0.01 GiB。Crashlytics 接口每次 2 + 紧急条数次调用。
- 新的失败点都只降级：取不到的那一项写「没取到」，不影响出报告。
