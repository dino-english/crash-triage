## Why

日报、周报、台账里的每条 issue 都链接到 Firebase Crashlytics 控制台。多数开发没有 Firebase 登录权限，点开只有登录页，看不到堆栈，也看不到同事写的处理记录（Crashlytics note）。

维护者 2026-12-27 定：issue 链接改指飞书堆栈页，Firebase 链接留作备用；note 要能看、能写回 Crashlytics，「需要有明确的指定才写入」，格式和现有 note 一致。

## What Changes

- **每个 issue 一份飞书「堆栈页」**：基本信息、处理记录（note）、最新版本的完整堆栈、Firebase 链接。收在父目录的「Issue 堆栈」子目录，组织内可看、可评论。
- **日报、周报、台账的 issue 链接改指堆栈页**：`deliver.sh` 发布前统一替换，各处生成 Firebase 链接的代码不动。页面没建成的保留 Firebase 链接，卡片页脚前注明有几个。
- **台账备注列**补最新一条 note 的日期和前 60 字。
- **评论写回**：同事在堆栈页评论 `写入note：<内容>`，每小时的任务核对格式后写进 Crashlytics，并回复结果。普通评论不处理。默认关，由 `CRASH_REPORT_ISSUE_NOTE_WRITE=1` 打开。
- 🚨 卡片按钮「控制台」改名「堆栈」。

## Capabilities

### New Capabilities

- `crash-issue-stack-pages`：堆栈页的内容、权限、更新方式、链接替换与评论写回。

### Modified Capabilities

- `crash-perf-daily-weekly-report`：issue 条目的直达入口改为堆栈页，建不出页时退回控制台。
- `crash-perf-attention-tiers`：🚨 条目的按钮指向堆栈页。

## Impact

- 新增 `bin/issue-pages.sh`、`bin/issue-pages.py`、`bin/sql/crash-issue-stacks.sql`；夹具 `bin/test/fn-issue-pages.sh`、`fake-lark.py`、`fake-notes-api.py`。
- 改 `bin/deliver.sh`（三处调用、台账指纹多一段）、`bin/crash-daily.sh` 与 `bin/crash-weekly.sh`（按钮文案）、`bin/install.sh`（评论任务的包装脚本）。
- 状态文件：`$STATE/issue-pages.json`（丢了会重建一套页面，旧页链接仍能打开但不再更新）、`$STATE/.issue-comments-fails`。
- BigQuery：首次回看一年约 0.3 GB，之后每次更新查 8 天约 14 MB。
- 新增一个定时任务 `issue-comments`（09:20～21:20 每小时），上线时单独注册。
- 回退：`git revert` 后重新部署，链接回到 Firebase；已建的页留着无害。只停写回：删掉 `CRASH_REPORT_ISSUE_NOTE_WRITE` 或 `hermes cron pause`。
