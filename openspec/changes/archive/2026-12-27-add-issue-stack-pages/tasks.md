## 1. 取数与页面

- [x] 1.1 `bin/sql/crash-issue-stacks.sql`：每个 issue 取一个代表事件和影响范围，带日期下界
- [x] 1.2 `bin/issue-pages.py` 渲染：信息、note、堆栈三段；邮箱遮蔽，不写用户标识和 note 的作者账号
- [x] 1.3 建页、设权限（组织内可看可评论、对外关闭）、按段更新，不整份覆盖
- [x] 1.4 用 12-27 生产的 100 个 issue 生成页面，XML 全部合法

## 2. 接进投递

- [x] 2.1 `bin/issue-pages.sh` 入口；`bin/deliver.sh` 发布前换链接、发卡片后更新
- [x] 2.2 台账备注列补最新 note；台账指纹计入堆栈页链接与 note，变了才同步
- [x] 2.3 🚨 按钮改名「堆栈」

## 3. 评论写回

- [x] 3.1 识别「写入note：」、核对格式、写入、回复、不重复写；开关默认关
- [x] 3.2 写入时末尾署上评论人的名字；issue 是否还在改查 issue 本身
- [x] 3.3 `bin/install.sh` 生成评论任务的包装脚本；连续 3 次失败告警一次

## 4. 验证

- [x] 4.1 夹具 `bin/test/fn-issue-pages.sh`（67 项），改坏 9 处全部变红
- [x] 4.2 真飞书 + 本机假 Crashlytics 接口走通评论写回：合格写入、不合格退回、普通讨论不动、重复跑不重写
- [x] 4.3 今天的生产日报走 `deliver.sh` 实发私聊，读回文档：16 个 issue 编号与页面一一对应，没有残留 Firebase 链接
- [x] 4.4 生产台账现状表同步到自测台账并读回
- [x] 4.5 日报、周报各整跑一次 `NO_DELIVER`
- [x] 4.6 `check-scripts.sh` 全绿
- [x] 4.7 代码审查提出的 8 条中高问题全部修掉并补用例；整篇评论、已解决评论、建页换链接在真飞书上重跑通过（note 走本机假接口）

## 5. 上线（要维护者同意，不挡归档）

- [x] 5.1 部署到日报机；`local.env` 加 `CRASH_REPORT_ISSUE_NOTE_WRITE=1`；单独生成 `issue-comments.sh` 并注册定时任务
- [x] 5.2 飞书台账历史时间线的旧链接一次性替换：日报机上 `issue-pages.sh link <父目录 token> <LEDGER.md 的副本>` 补建历史 issue 的页，再跑本目录 `relink-timeline.py <台账 URL> --apply`（12-27 在台账时间线副本上试过：37 处 8 秒，正文不变）
- [ ] 5.3 第一条真实 note 写入后在 Crashlytics 核对
