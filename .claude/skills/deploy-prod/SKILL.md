---
name: deploy-prod
description: 部署到生产机 Mac mini——合入 main、ssh 执行 update.sh、核验清单，含两个已证实的假故障。
---

# 生产部署（Mac mini）

1. 本地：工作区干净 → `git checkout main && git merge --ff-only <branch> && git push origin main`
   （合完切回工作分支；若分叉先查 `git log main ^branch` 弄清哪个提交落错了支）。
2. 远端：`ssh dino911@dino911s-mac-mini`，clone 在 `/Users/dino911/gitWorkspace/crash-triage`，
   **远端名是 `github` 不是 `origin`**。执行 `bash bin/update.sh` 并**读完整输出**——
   自检的 ❌ 行就靠这里兜底（2026-08-23 实例：本地漏看的 lint 违规在这里拉响）。
3. 核验清单：
   - `git rev-parse --short HEAD` = 预期 sha；`/bin/bash bin/check-scripts.sh` 全绿
   - `path.env`：跑 `update.sh` 前先加载过 PATH，它会被重新探测并覆写，照下一条核；没加载时 setup.sh 缺工具先退出，mtime 不变
   - 工具可达：`. ~/.local/state/crash-triage/path.env; export PATH="$PATH:$HOME/.local/bin"`（`hermes` 在后一个目录，`path.env` 不含它）后逐个 `command -v node claude npx bq lark-cli jq`
   - cron 在位：同上 PATH 后 `hermes cron list`（**别 head 截断**，crash 四个 job——crash-daily / crash-weekly / diag-hourly / issue-comments——在列表后面）

## 首次启用 L0 / 技术诊断（change `crash-tech-diagnostics`，⛔ 每一步先问维护者）

在上面第 2 步 `update.sh` 之后做。下面每条都是对外或花钱的动作，逐条征得同意再执行：

1. **一次性回填日聚合**（维护者 2026-11-26 批准 35 天）：`bash bin/diag-backfill.sh 35`。12-20 起只补 PostHog、不计费，不用再报字节数（当时含 GA4，先 `--dry-run` 报字节数；这个参数已删）。
   - 不跑这一步，L1 第一次跑补 7 天、L2 补 34 天；补了，第一份周报的「前 4 周未出现」才完整。
2. **写投递目标**：在 `$STATE/local.env` 里写 `export CRASH_REPORT_DIAG_ALERT_CHAT_ID="oc_655033f1f85fa04f9eac25d56f056fc9"`（日报群，维护者 2026-11-27 定）。✅ 已写：11-26 先写的是测试群 `oc_706585…`（备份 `local.env.bak-20261126`），11-27 14:25 改成日报群（备份 `local.env.bak-20261127-pm`）。改之前先确认 cron 那个应用（hermes 上下文 `cli_aaf7d7fc…`）能访问目标群：`HERMES_HOME=~/.hermes lark-cli api GET /open-apis/im/v1/chats/<oc_…> --as bot` 回 `ok:true`。
   - 以后要改发私聊，得用维护者在日报机应用下的 open_id。⚠️ open_id 按应用隔离，开发机上的那个不能直接用；做法是日报机上 `HERMES_HOME=~/.hermes lark-cli im +chat-members-list --chat-id <群> --as bot`，在 users 列表里找本人。
3. **生成包装脚本**：⛔ **不要整体跑 `install.sh`**。生产机现有的 crash-daily / crash-weekly 包装没有 `export HERMES_HOME`，模板里有，整体跑会把它补进去，日报 / 周报发卡的应用身份可能跟着变（2026-11-26 上线时发现，未核实前不动）。
   - 正确做法：先 `cp -Rp ~/.hermes/scripts ~/.hermes/scripts.bak-<日期>`，再用 python 从 `bin/install.sh` 截出 `w="$HERMES_SCRIPTS/diag-hourly.sh"` 到 `ok "wrapper $w"` 之间那一段，设好 `ROOT` / `STATE` / `PROFILE` / `HERMES_SCRIPTS` 后执行。
   - 执行完 `cmp` 两份旧包装，必须未变。✅ 2026-11-26 按这个做法装好。
4. **注册 cron**：`hermes cron create '5 * * * *' --name diag-hourly --no-agent --script diag-hourly.sh`，然后把 job id 补进 docs/CLAUDE-部署与运维.md 的调度表。✅ 2026-11-26 已注册，job id `01c4ed7d509e`。注册前先 `env -i HOME=$HOME /bin/bash ~/.hermes/scripts/diag-hourly.sh` 手动跑一次首跑，有问题当场就能看到。
5. **首跑核验**：看 `cat $STATE/health-diag.json`。首跑会自动从 PostHog 回填 L0 前 7 天（不计费）。
6. **观察项**：2026-12-04 汇总 `diag/hits.jsonl` 与 `diag/evals.jsonl`，再从 `INFORMATION_SCHEMA.JOBS_BY_USER` 取实际费用，一起报维护者。⚠️ 2026-11-27 上线复判后，同一小时有实时行和 `recheck:true` 行两组：数命中次数先筛 `.recheck != true`（旧行没有这个字段，⛔ 不能写 `.recheck == false`）；补报次数 = `recheck:true` 且 `sent:true`；同一小时实时与复判的设备数对比，就是晚到事件的实测。`sent` 在投递前写入，表示「计划发送」，投递失败那一轮也是 true，要和日志里的 📣 对照。

## 启用技术诊断的 PostHog 一侧（2026-11-27 增补，design 决策 8，⛔ 每一步先问维护者）

⚠️ 12-20 起 PostHog 是唯一数据源（change `crash-diag-posthog-only`，F79）：key 不能删，删了 L0 每小时失败、日报周报这一节「取数失败」。第 4 步的回退已不适用。

在 `update.sh` 到包含 `bin/lib/posthog.sh` 的版本**之后、下一次 L0 整点运行（hh:05）之前**做完第 1 步（⛔ 普通赋值、不 export：只有主进程用它）。代码一上去，L0 每小时都会查 PostHog，没有 key 就每小时失败（失败卡只发一次，发到诊断告警目标）。

1. **写 key**：把 support profile 那把只读 key 追加进 `$STATE/local.env`，先备份。⛔ key 不进命令行、不打印：
   `cp -p $S/local.env $S/local.env.bak-<日期>; printf 'CRASH_REPORT_POSTHOG_API_KEY="%s"\n' "$(grep '^POSTHOG_CLI_API_KEY=' ~/.hermes/profiles/support/.env | cut -d= -f2- | tr -d "\"'")" >> $S/local.env; chmod 600 $S/local.env; grep -c POSTHOG_API_KEY $S/local.env`
2. **补 PostHog 历史 35 天**（不计费）：`bash bin/diag-backfill.sh 35`（12-20 起只补 PostHog，不再有 `--posthog-only`）。不补也行：L1 第一次跑会补 7 天，L2 补 34 天；补了，周一第一份周报的「前 4 周未出现」才完整。
3. **核验**：下一个 hh:05 之后看 `jq -c . $S/health-diag.json` 是 `ok:true`，`$S/diag/coverage-posthog.json` 有 8 个 UTC 日；次日 08:30 L1 审计 `type=diag` 为 ok，文档「五、技术诊断报错」的说明框写着「PostHog Logs（只算 env=production；App 从 iOS 2.1.2、Android 2.1.1 起改发 PostHog）。更早的旧版本只发 GA4，GA4 自 2026-12-17 起不再导出这个事件，不在统计内」（`bin/lib/posthog.sh` 的 `diag_ph_note`）。
4. **回退**（顺序不能反：先删 key 而代码还在，hh:05 的 L0 就会失败发卡；⛔ 不在日报机上 `git revert`，本地提交会让以后 `update.sh` 的 `git pull --ff-only` 失败）：开发机 revert 这批提交并推送 → 日报机 `update.sh` → 删 `local.env` 里 key 那几行（或用 `local.env.bak-20261127` 还原并 `chmod 600`）。PostHog 一侧只多了 `coverage-posthog.json`、`daily-coverage-posthog.json` 和 `daily.jsonl` 里 `src=posthog` 的行，留着无害。

## 假故障（别追）

- 非交互 ssh 里 `setup.sh 失败 / 缺工具`：ssh 无 brew PATH 的假象，按上面核验 path.env 即可。
- `update.sh` 报「无 hermes cron 任务」：同因。
- ⚠️ 不要在 mini 上手工跑 crash-daily/weekly 验证——它的 local.env 指向**正式群**。
