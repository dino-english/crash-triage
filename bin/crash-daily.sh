#!/usr/bin/env bash
# L1 每日数据日报：BigQuery 性能 + BigQuery 崩溃 → 飞书文档 + 群卡片。
#
# 口径（2026-08-18 起，change crash-perf-latest-2-versions）：
#   崩溃 / 性能 / 放量三段**全量按版本过滤**，只统计「最新 VERSION_COUNT 个版本」，
#   每个数字按版本分列，不出跨版本合计值（合计会引入第三套口径）。
#   版本清单唯一源 = firebase_sessions 活表（线上正在跑什么版本），按版本号 sort -V 取最新 N 个。
#   若「会话量 top2」有版本不在最新 N 版内，追加为「主力」补充列（上限 4 列，见 design D11）。
#
# 数据源现状：
#   性能   → BigQuery firebase_performance   （每日批量同步，滞后 ~2 天）
#   崩溃   → BigQuery firebase_crashlytics    （REALTIME 事件级，含已关闭 issue）
#   崩溃率 → firebase_crashlytics / firebase_sessions（事件数/会话数，非 crash-free）
#
# ⚠️ 最新版在性能段常态无数据（批量表滞后），必须显示「该版本无数据」而非「数据未同步」——
#    后者是数据源故障语义，天天误报会让人不再看告警。判定序见 data_state()。
{ # 整段读入内存再执行：跑批中原地覆写本文件不会让运行中的进程错位（CLAUDE.md「跑批期间不得改 bin/**」）
set -euo pipefail

# Hermes cron 继承 PYTHONPATH=<hermes-agent>，会让 bq 的 `from utils import bq_error`
# 误抓 hermes-agent/utils.py 而崩（2026-08-14 实测）。bq/jq/git/claude 均不需要 PYTHONPATH，先清掉。
unset PYTHONPATH

# 运行根 = 本脚本所在 bin/ 的上级目录（即本仓库根）。**不写死任何绝对路径**：
# 仓库 clone 到哪儿都能跑，换机器 / 换用户名 / 换工作区都不用改脚本。
# cron / plist 里显式设的 CRASH_REPORT_ROOT 仍然优先。
SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export CRASH_REPORT_ROOT="${CRASH_REPORT_ROOT:-$(dirname "$SELF_DIR")}"
ROOT="$CRASH_REPORT_ROOT"
# 业务仓库：优先用运行根的**同级工作区**（两个仓库通常和本仓库并排 clone，只读 fetch），
# 没有才落到 $ROOT/repos 的隔离 clone——避免同一份仓库在磁盘上存两份（旧安装实测重复占 175M）。
if [ -z "${REPOS_ROOT:-}" ]; then
  if [ -d "$(dirname "$ROOT")/dino-english-ios/.git" ]; then
    REPOS_ROOT="$(dirname "$ROOT")"
  else
    REPOS_ROOT="$ROOT/repos"
  fi
fi
export REPOS_ROOT   # fetch-snapshot.sh 是子进程，不 export 它会退回自己的默认值

# ── 代码与状态分离 ────────────────────────────────────
# ${ROOT}（仓库）只放代码：bin/ · sql/。运行产物一律落 ${STATE}（归档 2026-08-20 起也移了过去）。
# $STATE 放可变运行数据：logs/ · 每日生成的报告 · 快照 · 历史 · 投递中间产物 · 本机 path.env / local.env。
# 分开的理由不是洁癖：`git clean -xfd` / 重新 clone 会连同被忽略的文件一起抹掉，
# 而 last-snapshot.json 丢了会把下周所有 issue 报成新增（2026-08-07 那类事故）。
# 默认走 XDG 约定；cron / plist 可用 CRASH_REPORT_STATE_DIR 指到别处。
STATE="${CRASH_REPORT_STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/crash-triage}"

# PATH 由 setup.sh 探测后写入 path.env——launchd / cron 只给最小 env，硬编码路径在别的机器上必挂。
if [ -f "$STATE/path.env" ]; then
  # shellcheck disable=SC1091
  . "$STATE/path.env"
else
  PATH="/opt/homebrew/bin:/opt/homebrew/share/google-cloud-sdk/bin:/usr/local/bin:$HOME/.npm-global/bin:/usr/bin:/bin:/usr/sbin:/sbin"
fi

# 机器本地配置（CRASH_REPORT_CHAT_ID 等）。与 path.env 分家的理由：setup.sh 每次重跑都用 `>`
# 整个覆写 path.env（只留探测出的 PATH 一行），配置写那儿会被 install.sh / update.sh 抹掉。
# local.env 由人手写、setup.sh 永不触碰，且**在此处 source 会盖掉命令行传入的同名环境变量**——
# 这正是要的：本机身份由机器决定，不由手打的命令决定（2026-08-20 测试差点把卡片发进正式群）。
# shellcheck disable=SC1091
[ -f "$STATE/local.env" ] && . "$STATE/local.env"
# 必须 export：alert.sh / deliver.sh 是**子进程**，local.env 里的普通赋值它们看不见。
# 2026-08-20 实测：只靠 local.env 的机器，失败告警被 alert.sh 当成「未设置 CHAT_ID」静默跳过。
# （生产机因 wrapper 里已 export、普通赋值保留 export 属性而侥幸没中招。）
export CRASH_REPORT_CHAT_ID
export PATH
# 投递分流口子：必须在 local.env **之后**，否则会被它盖掉（见 bin/lib/divert.sh 头部）。
# shellcheck disable=SC1091
. "$ROOT/bin/lib/divert.sh"
apply_chat_divert || exit 2

TS="$(date +%Y%m%d-%H%M%S)"
# 文档标题带时分：同日多次跑批会覆盖 docs.json 里同一份文档（键 daily-<日期>），
# 但飞书文档列表里只看标题分不清是哪一次的产物，排障时尤其难受（2026-08-20 Sir 反馈）。
# 键保持 daily-<日期> 不变——覆盖语义是对的，改的只是标题可读性。
TS_HM="$(date +%H:%M)"
DAY="$(date +%Y-%m-%d)"
LOG="$STATE/logs/daily-$TS.log"
RUN_ID="$TS"
# 审计事件流（change crash-perf-execution-audit-log）：每 run 一个 JSONL，
# 只记录不 gating。文件名带 daily-/weekly- 前缀（同 logs/ 命名）——两条链路共用
# audit/ 目录，不带前缀会让同日重复 run 检测把对方误判成重复。
AUDIT_DIR="$STATE/audit"
AUDIT_FILE="$AUDIT_DIR/daily-$RUN_ID.events.jsonl"
mkdir -p "$AUDIT_DIR"
SQL_DIR="${SQL_DIR:-$ROOT/bin/sql}"
PROJECT="dino-english-497507"

CHAT_ID="${CRASH_REPORT_CHAT_ID:?未设置 CRASH_REPORT_CHAT_ID}"
DOC_DAILY_ID="${DOC_DAILY_ID:-}"        # 日报文档；固定一份每天 overwrite
DOC_INDEX_ID="${DOC_INDEX_ID:-}"        # 索引页
# 台账移交 L2 独占产出（change crash-ledger-l2-ownership D1），L1 不再持有 LEDGER_SRC / DOC_LEDGER_ID，
# 索引页台账入口改为固定 URL 直链，见 build_index() 与下方 CLAUDE.md 固定文档表。
LEDGER_URL="${LEDGER_URL:-https://qjphu5vphyf4.jp.larksuite.com/docx/TtpwdhgKroMH1DxJumojTflrppz}"
# 报告归档（日报 + 周报统一一份）：deliver.sh 在文档建成后追加 {type,day,url,...}。
# 落 $STATE 而不是仓库：它由无人值守的生产机追加，而那台机器推不了 git（无凭证），
# 条目只会永远躺在工作区——一次 git clean / 重新 clone 就没了，还会让 update.sh 的
# git pull --ff-only 卡住、两台机器各写各的必然分叉（2026-08-20 三样全踩到）。
# 现与 docs.json / last-snapshot.json 同级：同样不可再生，同样靠"别删 $STATE"保底。
# 仓库里的 reports/report-index.jsonl 保留为历史存档，运行时不再写入。
ARCHIVE_FILE="${CRASH_REPORT_ARCHIVE:-$STATE/report-index.jsonl}"
ARCHIVE_DAILY_KEEP="${CRASH_REPORT_ARCHIVE_DAILY_KEEP:-30}"   # 索引页里日报归档表渲染多少行（文件本身不截断）
DRY_RUN="${CRASH_REPORT_DRY_RUN:-0}"
DAYS="${CRASH_REPORT_DAYS:-1}"
# 性能窗口：firebase_performance 每日批量同步滞后约 2 天，DAYS=1 在每天 07:00 跑必然空表，故独立于 DAYS。
# 2026-12-30 起 3 天 → 7 天（change crash-card-health-windows）：与崩溃同窗，判灯、下钻、文档对照表都是这一个窗口。
PERF_DAYS="${CRASH_REPORT_PERF_DAYS:-7}"
# ⛔ 下面两个判断**不跟着 PERF_DAYS 走**，各自保持 3 天：
#   停更：最新数据离跑批超过这么多天才算停更——跟着变 7 天，导出断一周才报；
#   版本退化：判定版本比上一版变差的比较窗——7 天没有回测过。
PERF_STALE_DAYS="${CRASH_REPORT_PERF_STALE_DAYS:-3}"
PERF_REGRESS_DAYS="${CRASH_REPORT_PERF_REGRESS_DAYS:-3}"
# 性能表回看窗：只用来回答「该版本在表里最后一次有行是哪天」（F49），⛔ 不参与任何取数口径。
# ⚠️ 2026-12-21 起回看窗**不再免费**：表按导入日分区（`type: DAY` 无 `field`），14ad924 给 perf_version_scan
# 加了 `_PARTITIONDATE` 下界，扫描量随回看天数走（30 天 dry-run 约 0.35–0.39 GiB/条，改前全表 0.6–0.75）。
# 2026-09-15 那句「3 天与 30 天字节相同、拉长回看免费」只在没有分区下界时成立。
PERF_LOOKBACK_DAYS="${CRASH_REPORT_PERF_LOOKBACK_DAYS:-30}"
# 启动 trace 的样本量下限（2026-09-16，F50）。⛔ 与 SAMPLE_SESSION_MIN **不是一回事**：
# 那个判会话数、且只用于告警判定对象回退；这个判 `_app_start` 的样本数。实测 iOS 1.7.0
# 当天会话很多、样本只有 1 个——会话门槛对性能单元格**结构上就拦不住**。
# ⚠️ 两个阈值分开：**P95 在 n<20 时退化成最大值**，比 P50 更早失真。
# 实测选值（2026-09-16，最近 4 个 3 天窗口）：主力版本 iOS 1.6.0 = 1681/1432/1386/673、
# Android 1.6.0 = 2769/2035/2187/398，**从不触发**；噪音列（1~13 个样本）全部触发。
PERF_P50_SAMPLE_MIN="${CRASH_REPORT_PERF_P50_SAMPLE_MIN:-10}"
PERF_P95_SAMPLE_MIN="${CRASH_REPORT_PERF_P95_SAMPLE_MIN:-20}"
# 崩溃窗口与 MCP topIssues 的 Firebase 默认 7 天窗一致；日窗口太窄（iOS 样本极少）会误读为「无崩溃」。
CRASH_DAYS="${CRASH_REPORT_CRASH_DAYS:-7}"
# 前后台摘要行的出现条件（change crash-fg-bg-split）：样本 >= N 且后台占比 >= P%。
# ⚠️ 这两个值只控制「要不要多说一句」，**不参与任何红黄绿判定**——后台占比高不是告警。
FGBG_MIN_EVENTS="${CRASH_REPORT_FGBG_MIN_EVENTS:-20}"
FGBG_BG_NOTE_PCT="${CRASH_REPORT_FGBG_BG_NOTE_PCT:-80}"

# ── 版本口径（change crash-perf-latest-2-versions）───────────────────
VERSION_COUNT="${CRASH_REPORT_VERSION_COUNT:-2}"   # 日报统计的最新版本个数
# ⚠️ 版本候选门槛**已废弃**（2026-08-22）：`latest-versions.sql` 不再按会话数过滤——
# 门槛会把刚放量或已被叫停的新版静默剔除，而那是最该盯的时刻。小样本改由
# SAMPLE_SESSION_MIN 在单元格上打「⚠️」标出来。此常量仅为兼容占位符替换而保留。
MIN_SESSIONS="${CRASH_REPORT_MIN_SESSIONS:-1}"
MAX_VERSION_COLS="${CRASH_REPORT_MAX_VERSION_COLS:-4}"  # 最新 N 版 ∪ 主力 2 版后的列数上限
# 卡片列上限（change crash-data-completeness B 组）：卡片列集合 = 最新 N 版 ∪ 性能可得 2 版，
# ⚠️ **不含主力补充列**（那是文档的事，卡片一向只放 V1/V2）。
# ⚠️ 3 是版面上限不是口径：CardKit 表格列宽由内容撑开，列多了桌面端会截断
#    （实测长文案已经被截成「⚠️ 数据未同步（截至...」），故单元格一律走 CELL_BREVITY 短文案。
CARD_VERSION_COLS="${CRASH_REPORT_CARD_VERSION_COLS:-3}"

# ── 阈值红绿灯（R3 / D5）：脚本顶部集中可配常量 ────────────────────────
# 红档 = 已拍板；黄/绿 = explore 建议值落地，全部显式标注「待对齐」。
# 判定统一走 traffic_light()（>红=🔴；>黄=🟡；否则🟢），命中红档才出告警，黄档仅注释待对齐。
# 判定对象 = **最新版**（上一版与主力补充列只展示不告警，design D8）。
# CRASH_RATE_RED / CRASH_RATE_YELLOW 已上移到 bin/lib/common.sh（L1 / L2 共用，⛔ 只定义一处）
# ANR 率（仅 Android；iOS 系统层无此概念，数据源不产出该 error_type）。
# ⚠️ 0.47 参考 Google Play 的 Bad Behaviour 门槛，但**口径不同**：
#    Play 用「用户感知 ANR 率」（日活用户分母），我们用「ANR 事件数 / 会话数」。
#    取此值只因没有更好的锚且宁可偏严，**不是对齐后的数值**——报告上必须标注不可直接对照。
ANR_RATE_RED=0.47
ANR_RATE_YELLOW=0.24
# crash-free 会话率：**方向与其它指标相反，越大越好**。
# ⚠️ `traffic_light()` 的语义是「大于红线 → red」，直接套用会把 100% 判成红档且**不会报错**，
#    只会安静地把最健康的版本标红。因此判定时用「崩溃会话率」（100 − crash-free）这个坏方向值，
#    与其余指标保持同一套判定语义；展示时才换回 crash-free。
CRASH_FREE_RED=99.0       # 低于此 → 红（等价：崩溃会话率 > 1.0%）
CRASH_FREE_YELLOW=99.5    # 低于此 → 黄（等价：崩溃会话率 > 0.5%）
NET_ERR_RED=1.0           # 接口错误率 红 >1%（需求对齐）；黄 0.5–1%、绿 <0.5%（待对齐）
NET_ERR_YELLOW=0.5
SLOW_FRAME_RED=50         # 慢帧占比 红 >50%（拍板）；黄 30–50%、绿 ≤30%（待对齐）
SLOW_FRAME_YELLOW=30
FROZEN_RED=1.0            # 冻结率 红 >1%（拍板）；黄 0.5–1%、绿 <0.5%（待对齐）
FROZEN_YELLOW=0.5
START_P95_RED=2000        # 启动 P95 红 >2000ms（拍板）；黄 1500–2000、绿 ≤1500（待对齐）
START_P95_YELLOW=1500
# 三档分档阈值 TIER_NEW_MIN / TIER_LONG_MIN 在 bin/lib/common.sh（L1 / L2 共用）。
# 性能版本退化进 🚨 的门槛（design Q3）：判定版本比上一版差 ≥ 此百分比，且判定版本已达黄档、两版样本过闸门。
# ⛔ 慢性超标（每天都红）不进 🚨——那不是今天要开发动手的事，进健康度面板着红 + 下钻。
PERF_REGRESS_PCT="${CRASH_REPORT_PERF_REGRESS_PCT:-20}"
# 慢帧 / 冻结的平台整体值样本下限（SCREEN_TRACE 条数）。与 perf-screens.sql 的单页 HAVING 20 同量级，
# 平台整体动辄上万条，这条只挡「新版刚放量只有几条」的情形。
PERF_FRAMES_SAMPLE_MIN="${CRASH_REPORT_PERF_FRAMES_SAMPLE_MIN:-20}"
CARD_DRILL_MAX=2          # 卡片上下钻图上限（spec：MUST NOT 超过 2 张）
# 小样本会话数阈值：**版本级**会话数低于此值 → 单元格追加「⚠️」，
# 且**告警判定回退到会话量最大的版本**（change crash-alert-sample-fallback）。
# 改为可配是为了能验证「稳态等价性」——调低它即可模拟「最新版样本充足」的常态。
#
# ⛔ **213 不是拍脑袋，是从最严的比率阈值推出来的**（2026-09-05，原值 30 是拍板的）：
#    一个比率指标要能回答「有没有超过阈值 t」，样本量至少得让**单个事件**落在 t 附近，
#    即 n ≥ 1/t。当前最严的是 ANR_RATE_RED = 0.47% → n ≥ 100/0.47 ≈ 213。
#    2026-09-04 实测反例：Android 1.6.0 有 45 个会话，1 个 ANR 就是 2.22%——是阈值的 4.7 倍。
#    **该样本量下这个指标只能读出 0% 或 ≥2.2%，无法表达「刚好在阈值上」**，
#    于是它恒为 0.00% 而看起来「健康」，把真正超标的 1.5.6（0.77%）挤出了判定。
# ⚠️ 对崩溃率（红线 1.0% → 只需 100）而言 213 偏严。**刻意用单一常量**：
#    design D1 已否决「每个指标各用自己的判据」（会引入 6 套判据），而偏严的方向是安全的
#    ——它只会让判定对象从「几乎没人用的新版」挪到「用户实际在跑的版本」。
SAMPLE_SESSION_MIN="${CRASH_REPORT_SAMPLE_SESSION_MIN:-213}"
# 维度级样本门槛：**只用于决定要不要显示率**，不用于过滤行（过滤掉就看不见影响面了）。
# ⚠️ Android 机型碎片化到无法给率：实测某版本 7 天内最大机型桶只有 75 个会话，
#    门槛设 50 只剩 1 行、设 100 一行不剩。故机型维度一律不显示率，只有系统版本维度显示。
DIM_MIN_SESSIONS="${CRASH_REPORT_DIM_MIN_SESSIONS:-200}"
DIM_TOP="${CRASH_REPORT_DIM_TOP:-3}"       # 每维度每版本取前 N（拆版本后条目翻倍，收紧到 3）

mkdir -p "$STATE"/{logs,reports}
exec > >(tee -a "$LOG") 2>&1
echo "=== 崩溃 & 性能日报 ${TS}（最新 $VERSION_COUNT 个版本口径）==="

# ── 故障告警：失败要发出去，不能死在日志里 ─────────────────
# 两条通路：fail() 覆盖已知失败，ERR trap 兜住未预期的非零退出（set -e 直接杀进程那种）。
# ALERTED 防重复：fail() 已发过就不再由 trap 补发。
# ⚠️ ALERTED 只在主进程有效：命令替换 / 管道都在子 shell 里跑，那里的 ALERTED=1 传不回来。
# 2026-08-21 实测一次 grep 无匹配就在群里连发 8 张卡。去重改用文件标记，跑批开始时清一次。
# 五个共享函数（step / alert_once / err_stack / on_err / fail）已收口到 bin/lib/common.sh。
# 两条链路仅有的差异用下面四个变量表达——此前为这三处不同，整整 5 个函数各存了一份。
ALERT_FLAG="$STATE/.alerted-daily"
ALERT_SOURCE="daily"
ALERT_RUN_ID="$RUN_ID"
HEALTH_FILE="$STATE/health-daily.json"
rm -f "$ALERT_FLAG"
if [ -f "$ROOT/bin/lib/common.sh" ]; then
  # shellcheck disable=SC1091
  . "$ROOT/bin/lib/common.sh"
  . "$ROOT/bin/lib/card.sh"
else
  # 与 lib.sh 同样的回落：文件缺失不阻塞主流程，退化成最小实现
  ALERTED=0; CURRENT_STEP="启动"
  step() { CURRENT_STEP="$1"; echo "--- $1 ---"; }
  alert_once() { :; }
  err_stack() { printf 'main()'; }
  on_err() { :; }
  fail() { echo "❌ $*"; exit 1; }
fi
set -o errtrace
trap 'on_err' ERR   # 不传 ${LINENO}：bash 3.2 下它不准，位置改由 err_stack 的函数链给

# ── bq 超时护栏（2026-08-19 事故修复）─────────────────
# 事故：07:00 那次 L1 卡在「逐版本取数」，日志 07:06 起再无输出，3600s 后被 cron 判超时，
# 群里当天没有收到日报。当时 8 处 bq 调用一处都没有超时保护——一条查询挂住就吊死整个 job。
#
# ⚠️ 三条铁律（都是实测踩出来的）：
# ① **SQL 不能作为位置参数传给 bq**。SQL 文件以 `--` 注释开头，bq 的 flag 解析器会把它当
#    命令行开关，直接 `FATAL Flags parsing error`；`--` 分隔符与 `--query=` 都无效。只能走 stdin。
# ② **重定向必须写在子 shell 内部**。run_with_timeout 以 `&` 起后台任务，POSIX 规定异步列表的
#    stdin 在显式重定向之前被指定为 /dev/null——`run_with_timeout N bq ... < f` 会读到空。
#    故包一层 `bash -c 'exec bq ... < "$1"'`，让重定向在子进程里生效。
# ③ **stderr 不能丢给 /dev/null**。今早正是因为 `2>/dev/null` 连 bq 报错一起吞了，
#    事后无法回溯「哪条查询卡住」。改为落盘到 ${BQ_ERRLOG}，超时另打一行可见提示。
. "$ROOT/bin/lib/csv.sh"   # bq CSV 解析唯一入口（csv2tsv / csv_field1），L1/L2 共用
. "$ROOT/bin/lib/query.sh" # SQL 占位符替换唯一入口（q_render），漏传占位符当场失败
if [ -f "$ROOT/bin/lib.sh" ]; then
  # shellcheck disable=SC1091
  . "$ROOT/bin/lib.sh"
else
  run_with_timeout() { local s="$1"; shift; "$@"; }   # 无 lib.sh 时退化为直接执行
  cleanup_old_runs() { :; }                            # 无 lib.sh 时跳过清理，不阻塞主流程
  day_ago() { date -v-"${1:-0}"d +%Y-%m-%d 2>/dev/null; }   # 同上：保留期清理要用，缺了会整跑失败
fi
# shellcheck disable=SC1091
. "$ROOT/bin/lib/repo.sh" || { echo "❌ 外壳层缺失：bin/lib/repo.sh" >&2; exit 1; }   # repo_fetch / fix_release_ok：⛔ 不退化（缺了发版判定会全被改写成不可得）
# 核心层（纯函数）。不依赖任何全局，加载顺序任意；缺失则整跑失败——
# 这些是阈值判定与格式化的唯一实现，退化版本会静默产出错误数字，比直接失败危险得多。
for _c in format verdict version cache fixrelease tier owner diag window; do
  # shellcheck disable=SC1090
  . "$ROOT/bin/lib/core/${_c}.sh" || { echo "❌ 核心层缺失：bin/lib/core/${_c}.sh" >&2; exit 1; }
done

# bq 查询唯一通道已收口到 bin/lib/bq.sh（findings F1/F5：直连绕过等价性缓存，
# 冻结面出洞）。缓存与超时的说明见该文件顶部。缺失直接失败不退化——
# bqq 是取数唯一通道，退化实现会静默丢掉超时与缓存。
# shellcheck disable=SC1091
. "$ROOT/bin/lib/bq.sh" || { echo "❌ 外壳层缺失：bin/lib/bq.sh" >&2; exit 1; }
# 负责人 @ 的取信号与读内容文件（change crash-owner-mention），L1 / L2 共用一份
. "$ROOT/bin/lib/owner.sh" || { echo "❌ 外壳层缺失：bin/lib/owner.sh" >&2; exit 1; }
# issue 三个时间窗与 Firebase 控制台数据（change crash-card-firebase-windows），L1 / L2 共用一份
. "$ROOT/bin/lib/windows.sh" || { echo "❌ 外壳层缺失：bin/lib/windows.sh" >&2; exit 1; }
# 技术诊断日聚合的取数与本地存储（change crash-tech-diagnostics），L1 / L2 共用一份
. "$ROOT/bin/lib/diag.sh" || { echo "❌ 外壳层缺失：bin/lib/diag.sh" >&2; exit 1; }
bq_init
# ⛔ EXIT trap 用**完成哨兵**判定成败，⚠️ 不能靠 `$?`——bash 3.2 在 `set -u` 未定义变量
#    这条致命路径上，**进 trap 时 `$?` 已经是 0**（实测；普通命令失败时才是 1）。
#    而 unbound variable 恰是本仓库最常见的失败模式（多字节首字节被并进变量名）。
#    不修则三重静默：退出码 0 + ERR trap 不触发（shell 错误不是命令失败）+ health
#    停在上一轮的 ok:true——cron 看到成功、无告警、群里却收不到报告（2026-08-24 实测）。
#    ⚠️ 任何提前 `exit 0` 的合法路径都必须先置 RUN_COMPLETED=1。
trap 'rm -f "$BQ_SQLTMP"; [ "${RUN_COMPLETED:-0}" = 1 ] || exit 1' EXIT

# run.start 与同日重复 run 检测（design D5：只记录不中止——同日重跑常是人工补救）
audit run.start "" "$(jq -cn --arg day "$DAY" --arg sha "$(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null || echo '?')" '{day:$day,git:$sha}')"
_PRIOR_RUNS="$(find "$AUDIT_DIR" -maxdepth 1 -name "daily-${RUN_ID%%-*}-*.events.jsonl" ! -name "daily-${RUN_ID}.events.jsonl" 2>/dev/null | sed 's|.*/||; s|\.events\.jsonl$||' | sort | paste -sd, - || true)"
[ -z "$_PRIOR_RUNS" ] || audit duplicate_run "" "$(jq -cn --arg p "$_PRIOR_RUNS" '{prior_runs:$p}')"

# ── 探活 ──────────────────────────────────────────────
# 飞书投递已改由 Hermes agent 经 lark-mcp 完成（脚本只产出内容、不再直连飞书），此处只探数据源。
bqq csv 'SELECT 1' >/dev/null 2>&1 \
  || fail "bq 不可用或超时，检查 gcloud auth 与项目设置"

TMP="$STATE/runs/$DAY/L1/$TS"
mkdir -p "$TMP"

# ── 查询助手（全部带版本过滤；{{VERSIONS}} 的值是带引号的逗号列表，谓词写在 SQL 文件里）──
vlist() { printf '"%s"' "$1"; }   # 单版本 → "1.5.4"（多版本形式保留给未来 N>1 的合并查询）

# ⚠️ q() 只服务性能三查（perf-traces / perf-screens / perf-network），窗口一律是**完整日闭区间**——
#    故直接收两端日期，不再收「天数」。⛔ 起止由调用方显式算好传入，本函数不设默认值：
#    共享层一旦有默认窗口，漏传时会静默用错窗口（bin/lib/query.sh 顶部同一条纪律）。
PERF_SCREENS_MAX=1000   # 只有 perf-screens.sql 用：取全部页面（样本 ≥20），慢帧最差与冻结最差各排各的
q() { # $1=sql文件 $2=表名 $3=起日 $4=止日 $5=版本 → CSV（无表头）
  local _t0=$SECONDS _rc=0 _out
  [ -n "$3" ] && [ -n "$4" ] || { echo "" ; return 0; }
  _out="$(trap - ERR; bqq csv "$(q_render "$1" TABLE="$2" LCD_START="$3" LCD_END="$4" VERSIONS="$(vlist "$5")" LIMIT="$PERF_SCREENS_MAX")" \
    | tail -n +2)" || _rc=$?
  audit query q "$(jq -cn --arg sql "$1" --arg tbl "$2" --arg from "$3" --arg to "$4" --arg ver "$5" \
    --argjson rows "$(printf '%s' "$_out" | grep -c . || true)" --argjson secs "$((SECONDS - _t0))" --argjson rc "$_rc" \
    '{fn:"q",sql:$sql,table:$tbl,from:$from,to:$to,version:$ver,rows:$rows,secs:$secs,rc:$rc}')"
  [ -n "$_out" ] && printf '%s\n' "$_out"
  return 0
}
qc() { # $1=sql文件 $2=crashlytics表 $3=sessions表 $4=窗口天数 $5=版本 → JSON
  # 崩溃查询用 --format=json + jq 渲染：issue 标题是自由文本可能含逗号，CSV+awk 会错列。
  local _t0=$SECONDS _rc=0 _out
  # ⚠️ VER_FILTER 是**整条谓词**（crash-nonfatal-issues.sql 用它）：日报按版本分列故传完整过滤；
  #    台账跨版本追踪传空串。⛔ 多传占位符不是异常——qc 是通用包装，某份 SQL 用不到几个是设计如此。
  _out="$(trap - ERR; bqq json "$(q_render "$1" TABLE="$2" SESSIONS_TABLE="$3" DAYS="$4" \
                  VERSIONS="$(vlist "$5")" VER_FILTER="AND application.display_version IN ($(vlist "$5"))" \
                  LIMIT="${ISSUE_LIMIT:-20}" FG_NORM="${SQL_FG_NORM}")")" || _rc=$?
  audit query qc "$(jq -cn --arg sql "$1" --arg tbl "$2" --arg days "$4" --arg ver "$5" \
    --argjson rows "$(printf '%s' "${_out:-[]}" | jq 'length' 2>/dev/null || echo -1)" --argjson secs "$((SECONDS - _t0))" --argjson rc "$_rc" \
    '{fn:"qc",sql:$sql,table:$tbl,days:$days,version:$ver,rows:$rows,secs:$secs,rc:$rc}')"
  [ -n "$_out" ] && printf '%s\n' "$_out"
  return 0
}
# 维度查询：crash-dimensions.sql 需要额外的 {{DIM}} / {{SESS_DIM}} / {{SESSIONS_TABLE}} / {{MIN_SESSIONS}}，
# 与 q()/qc() 的占位符集合不同，单独一个助手，不把 q() 撑成万能函数。
qdim() { # $1=crash表 $2=sessions表 $3=版本 $4=维度表达式 $5=取几条 → CSV（无表头）
  local _t0=$SECONDS _rc=0 _out
  _out="$(trap - ERR; bqq csv "$(q_render crash-dimensions.sql TABLE="$1" SESSIONS_TABLE="$2" DAYS="$CRASH_DAYS" \
                 VERSIONS="$(vlist "$3")" DIM="$4" SESS_DIM="$4" LIMIT="$5" MIN_SESSIONS="$DIM_MIN_SESSIONS")" \
                 | tail -n +2)" || _rc=$?
  audit query qdim "$(jq -cn --arg tbl "$1" --arg ver "$3" --arg dim "$4" \
    --argjson rows "$(printf '%s' "$_out" | grep -c . || true)" --argjson secs "$((SECONDS - _t0))" --argjson rc "$_rc" \
    '{fn:"qdim",sql:"crash-dimensions.sql",table:$tbl,version:$ver,dim:$dim,rows:$rows,secs:$secs,rc:$rc}')"
  [ -n "$_out" ] && printf '%s\n' "$_out"
  return 0
}
# 无分母维度取数（change crash-screen-dimension）。
# ⚠️ 与 qdim 的三点不同，任一处套错都不报错只出坏数：
#   ① 不 JOIN sessions、**没有率**（sessions 表无 screen 字段，页面级会话分母不存在）
#   ② **列序不同**：本份第 4 列是集中度，qdim 那份第 4/5 列是 sessions / rate_pct
#   ③ 错误类型由调用方给——iOS 须传 'NON_FATAL'（实测 iOS 60 天仅 5 次致命崩溃，
#      按致命口径出来是空表，而「表里只有一行」与「iOS 很健康」在版面上长得一样）
qdim_nd() { # $1=crash表 $2=版本 $3=维度表达式 $4=取几条 $5=错误类型白名单 → CSV（无表头）
  local _t0=$SECONDS _rc=0 _out
  _out="$(trap - ERR; bqq csv "$(q_render crash-dimensions-nodenom.sql TABLE="$1" DAYS="$CRASH_DAYS" \
                 VERSIONS="$(vlist "$2")" DIM="$3" LIMIT="$4" ERROR_TYPES="$5")" | tail -n +2)" || _rc=$?
  audit query qdim_nd "$(jq -cn --arg tbl "$1" --arg ver "$2" --arg dim "$3" --arg et "$5" \
    --argjson rows "$(printf '%s' "$_out" | grep -c . || true)" --argjson secs "$((SECONDS - _t0))" --argjson rc "$_rc" \
    '{fn:"qdim_nd",sql:"crash-dimensions-nodenom.sql",table:$tbl,version:$ver,dim:$dim,error_types:$et,rows:$rows,secs:$secs,rc:$rc}')"
  [ -n "$_out" ] && printf '%s\n' "$_out"
  return 0
}
qhours() { # $1=crash表 $2=版本 → CSV（无表头）
  local _t0=$SECONDS _rc=0 _out
  _out="$(trap - ERR; bqq csv "$(q_render crash-hours.sql TABLE="$1" DAYS="$CRASH_DAYS" \
                 VERSIONS="$(vlist "$2")")" | tail -n +2)" || _rc=$?
  audit query qhours "$(jq -cn --arg tbl "$1" --arg ver "$2" \
    --argjson rows "$(printf '%s' "$_out" | grep -c . || true)" --argjson secs "$((SECONDS - _t0))" --argjson rc "$_rc" \
    '{fn:"qhours",sql:"crash-hours.sql",table:$tbl,version:$ver,rows:$rows,secs:$secs,rc:$rc}')"
  [ -n "$_out" ] && printf '%s\n' "$_out"
  return 0
}
# ⚠️ 第三参是「窗口参数」不是固定语义：daily-crash-1d / daily-sessions-1d 用 {{DAYS}}（距今天数），
#    daily-perf-1d 用 {{DAY}}（完整日日期 YYYY-MM-DD）。两个占位符都喂进去，各 SQL 各取所需——
#    q_render 对**多传**不报错（那是通用包装的常态），只对漏传当场失败。
q1d() { # $1=sql文件 $2=表名 $3=窗口参数（天数 或 YYYY-MM-DD）$4=版本 → 单行 JSON 对象（无数据/超时 → {}）
  local _t0=$SECONDS _rc=0 _out
  _out="$(trap - ERR; bqq json "$(q_render "$1" TABLE="$2" DAYS="$3" DAY="$3" VERSIONS="$(vlist "$4")")" \
    | jq -c '.[0] // {}' 2>/dev/null)" || _rc=$?
  [ -n "$_out" ] || _out='{}'
  audit query q1d "$(jq -cn --arg sql "$1" --arg tbl "$2" --arg days "$3" --arg ver "$4" \
    --argjson empty "$([ "$_out" = "{}" ] && echo true || echo false)" --argjson secs "$((SECONDS - _t0))" --argjson rc "$_rc" \
    '{fn:"q1d",sql:$sql,table:$tbl,days:$days,version:$ver,empty:$empty,secs:$secs,rc:$rc}')"
  printf '%s\n' "$_out"
  return 0
}
m1() { printf '%s' "${1:-}" | jq -r --arg k "$2" '.[$k] // empty' 2>/dev/null || echo ""; }

# bq show 要 project:dataset.table（冒号），查询里用的是 project.dataset.table（全点号）——
# 只替换第一个点为冒号。踩过：直接传点号格式会永远返回「表不存在」。
# 存在性探测只认 bq 明确返回的「not found」为「不存在」；429/5xx/网络/超时等瞬时错误
# 有界重试（3 次、线性退避 2s/4s），重试耗尽仍未确证「不存在」→ 按「存在」处理（返回真），
# 让后续查询自行失败并触发既有「数据未同步」告警，而不是误回退到停更批量表。
# 注意：bq show 的「Not found」错误信息写 stdout 而非 stderr（实测），须 2>&1 合并捕获，不能只捕 stderr。
table_exists() { # $1=project.dataset.table → 0=存在 / 1=确证不存在
  local tbl="${1/./:}" attempt out rc
  for attempt in 1 2 3; do
    rc=0
    out="$(run_with_timeout "$BQ_TIMEOUT" bq show --format=none "$tbl" 2>&1)" || rc=$?
    if [ "$rc" -eq 0 ]; then
      audit query table_exists "$(jq -cn --arg t "$1" --argjson a "$attempt" '{fn:"table_exists",table:$t,attempt:$a,verdict:"exists"}')"
      return 0
    fi
    if grep -qi 'not found' <<< "$out"; then
      audit query table_exists "$(jq -cn --arg t "$1" --argjson a "$attempt" '{fn:"table_exists",table:$t,attempt:$a,verdict:"not_found"}')"
      return 1
    fi
    audit query table_exists "$(jq -cn --arg t "$1" --argjson a "$attempt" --argjson rc "$rc" '{fn:"table_exists",table:$t,attempt:$a,rc:$rc,verdict:"transient_retry"}')"
    if [ "$attempt" -lt 3 ]; then sleep "$((attempt * 2))"; fi
  done
  audit query table_exists "$(jq -cn --arg t "$1" '{fn:"table_exists",table:$t,verdict:"assumed_exists"}')"
  return 0
}
# 表最新 event_timestamp。**刻意不带版本过滤**：它服务于「表整体是否停更」的判定（data_state 第 2 态），
# 带上版本过滤会把「新版还没产生数据」误判成「数据源故障」，天天误报（design D6）。
table_max() { [ -n "$1" ] || { echo ""; return 0; }
  local _t0=$SECONDS _rc=0 _out
  _out="$(trap - ERR; bqq csv "SELECT FORMAT_TIMESTAMP('%Y-%m-%d %H:%M UTC', MAX(event_timestamp)) AS ts FROM \`$1\`" \
    | tail -n +2 | tail -1)" || _rc=$?
  audit query table_max "$(jq -cn --arg tbl "$1" --arg max "$_out" --argjson secs "$((SECONDS - _t0))" --argjson rc "$_rc" \
    '{fn:"table_max",table:$tbl,max:$max,secs:$secs,rc:$rc}')"
  [ -n "$_out" ] && printf '%s\n' "$_out"
  return 0; }
# 性能表在完整日窗口内**有数据的版本清单**（change crash-data-completeness B 组）。
# ⛔ 判据只有一条：该版本在窗口内有没有行。**MUST NOT 引入任何会话量门槛**——
#    `MIN_SESSIONS` 由 5 中和为 1 是 2026-08-22 的实测决定（Android 1.5.4 被叫停后从卡片上完全消失），
#    用「性能数据有没有」绕回一个等价的会话量门槛同样是禁止的（Non-goal）。
# ⚠️ tasks 2.2 原文是「逐个查该版本有没有值」（每候选一条，最多 4 条 × 2 端）。
#    改为**一次 DISTINCT 查全窗口**：判据完全相同，查询数从最多 8 条降到 2 条。
# ⚠️ 同一条查询顺带把**残日**（> LCD，即那 7 小时未完整的尾巴）也数出来：
#    某版本「窗口内 0 行、残日有行」⇒ 明天 LCD 推进一天它就有数据了，第 3 态细分据此说出
#    「预计 X 到位」而不是空口承诺（change crash-data-completeness C 组）。多一列不多一条查询。
# ⚠️ 第 4 列 last_day（2026-09-15，F49）：该版本在**回看窗内**最后一次有行的日期。
#    只把 WHERE 下界从窗口起日放宽到 $4，in_win / in_tail 仍按 $2/$3 算——⛔ 两列的值一个不变
#    （2026-09-15 实测：两端前 3 列逐字节一致）。⛔ 回看窗内一行都没有的版本**不出现在结果里**，
#    正是第 4 态需要的判据：查不到 = 它真的从不上报。
# ⚠️ _PARTITIONDATE 下界：性能表按导入日分区，DATE(event_timestamp) 裁不掉分区（docs/CLAUDE-架构与数据口径.md「性能表分区裁剪」）。
perf_version_scan() { # $1=perf表 $2=起日 $3=止日(LCD) $4=回看起日 → TSV「版本 窗口内 残日 表内末次有行日」
  [ -n "$1" ] && [ -n "$2" ] && [ -n "$3" ] && [ -n "$4" ] || { echo ""; return 0; }
  local _t0=$SECONDS _rc=0 _out
  _out="$(trap - ERR; bqq csv "SELECT app_display_version AS v,
      COUNTIF(DATE(event_timestamp) BETWEEN '$2' AND '$3') AS in_win,
      COUNTIF(DATE(event_timestamp) > '$3') AS in_tail,
      MAX(DATE(event_timestamp)) AS last_day
    FROM \`$1\` WHERE DATE(event_timestamp) >= '$4'
      AND _PARTITIONDATE >= DATE_SUB(DATE '$4', INTERVAL 2 DAY) GROUP BY v" \
    | tail -n +2 | grep -v '^$' | csv2tsv || true)" || _rc=$?
  audit query perf_version_scan "$(jq -cn --arg tbl "$1" --arg from "$2" --arg to "$3" --arg look "$4" \
    --argjson n "$(printf '%s' "$_out" | grep -c . || true)" --argjson secs "$((SECONDS - _t0))" --argjson rc "$_rc" \
    '{fn:"perf_version_scan",table:$tbl,from:$from,to:$to,lookback_from:$look,versions:$n,secs:$secs,rc:$rc}')"
  [ -n "$_out" ] && printf '%s\n' "$_out"
  return 0
}
# 从 perf_version_scan 的 TSV 里取某一列非零的版本清单。⛔ 走 csv2tsv 的产物按制表符切，
#    不裸 cut -d,（版本号不含逗号，但这条纪律不因「这次碰巧安全」而破例）。
scan_vers() { # $1=scan TSV $2=列号(2=窗口内 3=残日；4=末次有行日，不走本函数) → 该列 > 0 的版本
  printf '%s\n' "$1" | awk -F'\t' -v c="$2" 'NF>=3 && $c+0 > 0 {print $1}' || true
}

# ── 三态数据判定（design D6，顺序不可颠倒）────────────────────────
# 1 表不存在 → table_missing；2 表整体窗口内无数据 → stale；3 表有数据但该版本 0 行 → no_version
data_state() { # $1=表 $2=该版本查询是否有行(非空且非0即有) $3=表整体 MAX 时间戳 $4=停更天数（空=未停更）
  if [ -z "$1" ]; then echo table_missing; return 0; fi
  if [ -n "$2" ] && [ "$2" != "0" ]; then echo ok; return 0; fi
  # 第 2 态不能只判「MAX 为空」：表里存着 08-17 的数据、导出却已断更 4 天时，MAX 非空，
  # 判定就会掉进第 3 态「该版本无数据」——那是「新版刚发」的常态噪音，没人会追。
  # 2026-08-21 实测：firebase_performance 断更 4 天，日报每天照出，没有任何信号（stale_days()）。
  if [ -z "$3" ] || [ -n "${4:-}" ]; then echo stale; return 0; fi
  echo no_version
}
# 崩溃段单独判定：有会话就有分母，「0 条致命事件」是结论本身（0 崩溃），不是缺数。
# 渲染成「该版本无数据」会让「这版没崩过」这个最该被看见的好消息消失。
crash_state() { # $1=crashlytics表 $2=表整体 MAX 时间戳
  [ -n "$1" ] || { echo table_missing; return 0; }
  [ -n "$2" ] && echo ok || echo stale
  return 0
}
# CELL_BREVITY=1 时用短文案（卡片用）。
# ⚠️ 起因：性能停更时，「⚠️ 数据未同步（截至 2026-08-18 06:59 UTC）」这一句会在
# 8 个格子里各重复一遍，把 CardKit 表格的列宽整个撑爆——实测桌面端就已经截断成
# 「⚠️ 数据未同步（截至...」，信息量归零。而**截止时刻在卡片顶部的黄色摘要行里已经说过了**，
# 格子里重复 8 遍纯属浪费。文档不受此限（有的是宽度），仍给完整文案。
CELL_BREVITY=0
state_text() { # $1=state $2=表整体最新时间戳 → 单元格文案
  case "$1" in
    ok)            printf '';;
    table_missing) [ "$CELL_BREVITY" = 1 ] && printf '表未同步' || printf '表未同步';;
    stale)         if [ "$CELL_BREVITY" = 1 ]; then printf '⚠️ 停更'
                   else printf '⚠️ 数据未同步（截至 %s）' "${2:-—}"; fi;;
    no_version)    [ "$CELL_BREVITY" = 1 ] && printf -- '— 无数据' || printf -- '— 该版本无数据';;
  esac
}

# ── 数值格式化 ────────────────────────────────────────
csv() { csv_field1 "$1" "$2"; }   # bq CSV 取列一律走 bin/lib/csv.sh，⛔ 不得裸 cut -d,
daily_rate() { rate_pct "$1" "$2"; }

# ── 取数区间（双时区）─────────────────────────────────
# 窗口起点 = 本次跑批时刻 − N 天，因为所有滚动窗口 SQL 写的都是
#   WHERE event_timestamp >= TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL {{DAYS}} DAY)
# 即下界锚在**跑批时刻**而非数据最新时刻——直接由 shell 算出，不额外查 BigQuery。
# 终点用各表的 table_max()（实际取到的最新数据），与起点的差 = 数据滞后，缺口本身就是要看见的信息。
# 注意起点是「查询下界」不是「首条数据时间」，故措辞一律用「窗口」不用「数据自」。
RUN_EPOCH="$(date +%s)"
TZ_LABEL="$(date '+%z')"

# 告警行：只由**最新版**触发（design D8）。$1=指标名 $2=iOS最新版值 $3=Android最新版值 $4=红 $5=黄 $6=单位
#
# 摘要行必须标版本、且区分「没超阈值」与「没算出来」：
# 卡片表格里缺数有三态（样本不足 / 该版本无数据 / 表未同步），压进摘要行就只剩一个「—」，
# 看起来像故障；再顶着 🔴 更糟——**没有数据不该告警**（2026-08-18 Sir 指出：
# 「🔴 慢帧最差页 iOS — · Android 94.6%」里 iOS 的 — 是新版样本不足，不是出事）。
# 故：有值的端标 `<版本> <值>`，无值的端降级成灰字括注，不参与红黄判定。
alert_side() { # $1=平台名 $2=版本 $3=值 $4=单位 → "iOS 1.5.4 425ms" 或 ""
  [ -n "$3" ] && [ "$3" != "无法计算" ] || { printf ''; return 0; }
  printf '%s %s %s%s' "$1" "${2:-—}" "$3" "$4"
}
# 灯按平台分判（change crash-report-attention-tiers D3）：**只列出各自超阈值的那一端**。
# ⛔ 原写法一端红就把两端都写进同一条 🔴——实测 2026-10-11「🔴 慢帧最差页 iOS 1.8.2 45.1% · Android 87.8%」，
#    iOS 45.1% 只是黄档却被陪着标红。没值的端不出现（没有数据不告警）。
# ⛔ 全角 / `·` 一律先条件赋值再拼接，不写 ${var:+…}（CLAUDE.md 硬约束）。
_lit_sides() { # $1=要的档(red|yellow) $2=iOS值 $3=And值 $4=红 $5=黄 $6=单位 → "iOS 1.8.2 809ms · Android …" 或空
  local out="" s="" sep=""
  if [ "$(traffic_light "$2" "$4" "$5")" = "$1" ]; then out="$(alert_side iOS "${IOS_ALERT_VER:-—}" "$2" "$6")"; fi
  if [ "$(traffic_light "$3" "$4" "$5")" = "$1" ]; then
    s="$(alert_side Android "${AND_ALERT_VER:-—}" "$3" "$6")"
    [ -n "$out" ] && sep=" · "
    out="${out}${sep}${s}"
  fi
  printf '%s' "$out"
}
red_line() {
  local b; b="$(_lit_sides red "$2" "$3" "$4" "$5" "$6")"
  [ -n "$b" ] && printf '🔴 %s %s' "$1" "$b"
  return 0
}
yellow_line() {
  local b; b="$(_lit_sides yellow "$2" "$3" "$4" "$5" "$6")"
  [ -n "$b" ] && printf '🟡 %s %s' "$1" "$b"
  return 0
}
# 单端摘要行：某指标只在一端存在时用它，**不给另一端补占位值**。
# ANR 属于这种：iOS 系统层无此概念，旧的双端摘要会渲染成「（iOS 1.5.4 无数据）」——
# 而「无数据」的语义是「该取到却没取到」，与「这类事件不存在」是两回事，混用会误导。
red_line_one() { # $1=指标名 $2=平台名 $3=版本 $4=值 $5=红 $6=黄 $7=单位
  [ "$(traffic_light "$4" "$5" "$6")" = "red" ] || return 0
  printf '🔴 %s %s' "$1" "$(alert_side "$2" "$3" "$4" "$7")"
}
yellow_line_one() { # 同上；红档已出则不重复出黄档
  [ "$(traffic_light "$4" "$5" "$6")" = "yellow" ] || return 0
  printf '🟡 %s %s' "$1" "$(alert_side "$2" "$3" "$4" "$7")"
}
# 非空才追加（避免空行）；恒返回 0（否则 set -e 在空输入时误炸）
ALERTS=""
add_alert() { [ -n "$1" ] && ALERTS="${ALERTS:+$ALERTS
}$1"; return 0; }


# 环比 DoD/WoW（同版本，进日报文档；卡片只出版本间对比，见 design D7）
_dod_wow() { # $1=今日值 $2=昨日值 $3=D-7值 $4=单位(pp|ms) $5=日期标注(可空)
  local d="" w="" lbl="${5:-}"
  [ -n "$1" ] || { echo ""; return; }
  if [ -n "$2" ]; then
    d="DoD $(awk -v c="$1" -v o="$2" -v m="$4" 'BEGIN{d=c-o; a=(d>0)?"↑":(d<0)?"↓":""; s=(a=="")?"":" "; sign=(d>0)?"+":""; if(m=="ms") printf "%s%dms%s%s", sign, d, s, a; else printf "%s%.2fpp%s%s", sign, d, s, a}')${lbl}"
  else d="DoD 无基准"; fi
  if [ -n "$3" ]; then
    w="WoW $(awk -v c="$1" -v o="$3" -v m="$4" 'BEGIN{d=c-o; a=(d>0)?"↑":(d<0)?"↓":""; s=(a=="")?"":" "; sign=(d>0)?"+":""; if(m=="ms") printf "%s%dms%s%s", sign, d, s, a; else printf "%s%.2fpp%s%s", sign, d, s, a}')"
  else w="WoW 无基准"; fi
  if [ -z "$2" ] && [ -z "$3" ]; then echo ""; else printf '%s · %s' "$d" "$w"; fi
}
# 两端都无基准时 _dod_wow 返回空串（既有约定：不硬算）；文档里要落成「无基准」而不是空行。
dod_wow_pct() { local r; r="$(_dod_wow "$1" "$2" "$3" pp "${4:-}")"; printf '%s' "${r:-无基准}"; }
dod_wow_ms()  { local r; r="$(_dod_wow "$1" "$2" "$3" ms "${4:-}")"; printf '%s' "${r:-无基准}"; }

# 7 日 sparkline：min-max 归一化映射 ▁▂▃▄▅▆▇█（全相等渲染平线 ▄）。
# 冷启动/版本首次出现时历史不足按已有天数渲染，不空值补齐。
sparkline() {
  local seq="$1" out="" idx ch
  [ -n "$seq" ] || { echo ""; return; }
  while IFS= read -r idx; do
    [ -n "$idx" ] || continue
    case "$idx" in 1) ch="▁";; 2) ch="▂";; 3) ch="▃";; 4) ch="▄";; 5) ch="▅";; 6) ch="▆";; 7) ch="▇";; 8) ch="█";; *) ch="";; esac
    out="$out$ch"
  done < <(printf '%s\n' "$seq" | awk '
    { v[NR]=$1 }
    END {
      n=NR; if(n==0) exit
      min=v[1]; max=v[1]
      for(i=1;i<=n;i++){ if(v[i]<min)min=v[i]; if(v[i]>max)max=v[i] }
      for(i=1;i<=n;i++){
        if(max==min) idx=4
        else idx=int((v[i]-min)/(max-min)*7)+1
        if(idx<1)idx=1; if(idx>8)idx=8
        print idx
      }
    }')
  printf '%s' "$out"
}

# ── 数据源表选择 ──────────────────────────────────────
IOS_PERF_TBL="$PROJECT.firebase_performance.com_prime_dino_english_IOS"
AND_PERF_TBL="$PROJECT.firebase_performance.com_prime_dino_english_ANDROID"
IOS_CRASH_TBL="$PROJECT.firebase_crashlytics.com_prime_dino_english_IOS_REALTIME"
AND_CRASH_TBL="$PROJECT.firebase_crashlytics.com_prime_dino_english_ANDROID_REALTIME"
# sessions 优先 REALTIME 活表（批量表 2026-08-11 起停更，REALTIME 才是活源，schema 一致）；缺失回退批量表并标注（D1）。
SESS_IOS_RT="$PROJECT.firebase_sessions.com_prime_dino_english_IOS_REALTIME"
SESS_IOS_BATCH="$PROJECT.firebase_sessions.com_prime_dino_english_IOS"
SESS_AND_RT="$PROJECT.firebase_sessions.com_prime_dino_english_ANDROID_REALTIME"
SESS_AND_BATCH="$PROJECT.firebase_sessions.com_prime_dino_english_ANDROID"

step "选表"
SESS_IOS_FALLBACK=0
if table_exists "$SESS_IOS_RT"; then SESS_IOS="$SESS_IOS_RT";
elif table_exists "$SESS_IOS_BATCH"; then SESS_IOS="$SESS_IOS_BATCH"; SESS_IOS_FALLBACK=1;
else SESS_IOS=""; fi
SESS_AND_FALLBACK=0
if table_exists "$SESS_AND_RT"; then SESS_AND="$SESS_AND_RT";
elif table_exists "$SESS_AND_BATCH"; then SESS_AND="$SESS_AND_BATCH"; SESS_AND_FALLBACK=1;
else SESS_AND=""; fi
table_exists "$IOS_CRASH_TBL" || IOS_CRASH_TBL=""
table_exists "$AND_CRASH_TBL" || AND_CRASH_TBL=""
table_exists "$IOS_PERF_TBL"  || IOS_PERF_TBL=""
table_exists "$AND_PERF_TBL"  || AND_PERF_TBL=""

# 表整体最新时间戳（不带版本过滤）：data_state 第 2 态判定 + 各段截止时间戳，每表只查一次
IOS_CRASH_MAX="$(table_max "$IOS_CRASH_TBL")"; AND_CRASH_MAX="$(table_max "$AND_CRASH_TBL")"
IOS_PERF_MAX="$(table_max "$IOS_PERF_TBL")";   AND_PERF_MAX="$(table_max "$AND_PERF_TBL")"
IOS_SESS_MAX="$(table_max "$SESS_IOS")";       AND_SESS_MAX="$(table_max "$SESS_AND")"
IOS_PERF_STALE="$(stale_days "$RUN_EPOCH" "$IOS_PERF_MAX" "$PERF_STALE_DAYS")"
AND_PERF_STALE="$(stale_days "$RUN_EPOCH" "$AND_PERF_MAX" "$PERF_STALE_DAYS")"
perf_stale_of() { [ "$1" = ios ] && printf '%s' "$IOS_PERF_STALE" || printf '%s' "$AND_PERF_STALE"; }
perf_max_of()   { [ "$1" = ios ] && printf '%s' "$IOS_PERF_MAX"   || printf '%s' "$AND_PERF_MAX"; }
newest_ts() { printf '%s\n%s\n' "$1" "$2" | grep -v '^$' | sort -r | head -1 || true; }
CRASH_UNTIL="$(newest_ts "$IOS_CRASH_MAX" "$AND_CRASH_MAX")"; [ -n "$CRASH_UNTIL" ] || CRASH_UNTIL="—"
DATA_UNTIL="$(newest_ts "$IOS_PERF_MAX" "$AND_PERF_MAX")";    [ -n "$DATA_UNTIL" ]  || DATA_UNTIL="—"
ADOPTION_UNTIL="$(newest_ts "$IOS_SESS_MAX" "$AND_SESS_MAX")"; [ -n "$ADOPTION_UNTIL" ] || ADOPTION_UNTIL="—"

# ── 性能窗口：完整日（change crash-data-completeness，design D1/D2）──────
# LCD = DATE(DATA_UNTIL) − 1，性能段取整日闭区间 [LCD−(PERF_DAYS−1), LCD]，DoD 取 LCD vs LCD−1。
# ⚠️ **只动性能段**：崩溃段（crashlytics 当日可见）与放量段（sessions 走 REALTIME 活表）
#    数据源新鲜度不同，完整日切分对它们没必要且平白损失新鲜度（Non-goal）。
# ⚠️ LCD 取**两端合并后**的 DATA_UNTIL（与既有各段截止标注同源，全报告一个窗口）；
#    某端滞后更多时，它在窗口尾部自然没有行——那由既有的 per-platform stale_days() 告警负责，
#    ⛔ 不在这里按端各算一个窗口（两端两套日期会让同一张表的两列不可比）。
PERF_LCD="$(last_complete_day "$DATA_UNTIL")"
PERF_WIN_START="$(day_shift "$PERF_LCD" "-$((PERF_DAYS - 1))")"
PERF_PREV_DAY="$(day_shift "$PERF_LCD" -1)"
if [ -n "$PERF_LCD" ]; then
  echo "  性能完整日窗口：${PERF_WIN_START} ~ ${PERF_LCD}（DoD ${PERF_LCD} vs ${PERF_PREV_DAY}）"
else
  echo "  ⚠️ 性能表无最新时间戳，完整日窗口无法确定——性能段走既有缺数三态第 2 态"
fi

# ── 版本解析（唯一源 = sessions 活表，design D1）────────────────────
step "解析版本清单"
resolve_versions() { # $1=sessions表 $2=窗口天数 → CSV「version,sessions,devices,devs_perf_on,max_build_tail3」（无表头，未排序）
  # ⚠️ 2026-09-17 起多两列（内部构建判据）。既有消费者只取第 1~3 列，⛔ 形态兼容。
  [ -n "$1" ] || return 0
  bqq csv "$(q_render latest-versions.sql TABLE="$1" DAYS="$2" MIN_SESSIONS="$MIN_SESSIONS")" \
    | tail -n +2 || true
}

IOS_VER_CSV="$(resolve_versions "$SESS_IOS" "$DAYS")"
AND_VER_CSV="$(resolve_versions "$SESS_AND" "$DAYS")"
IOS_NEWEST="$(pick_newest "$IOS_VER_CSV" "$VERSION_COUNT")"
AND_NEWEST="$(pick_newest "$AND_VER_CSV" "$VERSION_COUNT")"
IOS_TOPSESS="$(pick_top_sessions "$IOS_VER_CSV")"
AND_TOPSESS="$(pick_top_sessions "$AND_VER_CSV")"
# 性能段分域选版（B 组）：候选 = 该端最新 4 版（想要 2 + 回溯上限 2，design D4）
PERF_LOOKBACK_START="$(day_shift "$PERF_LCD" "-$((PERF_LOOKBACK_DAYS - 1))")"
IOS_PERF_SCAN="$(perf_version_scan "$IOS_PERF_TBL" "$PERF_WIN_START" "$PERF_LCD" "$PERF_LOOKBACK_START")"
AND_PERF_SCAN="$(perf_version_scan "$AND_PERF_TBL" "$PERF_WIN_START" "$PERF_LCD" "$PERF_LOOKBACK_START")"
IOS_PERF_AVAIL="$(scan_vers "$IOS_PERF_SCAN" 2)"; IOS_PERF_TAIL="$(scan_vers "$IOS_PERF_SCAN" 3)"
AND_PERF_AVAIL="$(scan_vers "$AND_PERF_SCAN" 2)"; AND_PERF_TAIL="$(scan_vers "$AND_PERF_SCAN" 3)"
IOS_PERF_VERS="$(pick_versions_perf "$(pick_newest "$IOS_VER_CSV" $((VERSION_COUNT + 2)))" "$IOS_PERF_AVAIL" "$VERSION_COUNT" 2)"
AND_PERF_VERS="$(pick_versions_perf "$(pick_newest "$AND_VER_CSV" $((VERSION_COUNT + 2)))" "$AND_PERF_AVAIL" "$VERSION_COUNT" 2)"
# ⚠️ 4 个候选全无性能数据、而性能表本身有行 → 不是「新版还没同步」而是导出退化，必须说出来
#    （design D4：不继续往下翻，转既有「数据未同步」口径的告警文案）。
PERF_VER_WARN=""
for _pv in "iOS:$IOS_PERF_VERS:$IOS_PERF_AVAIL" "Android:$AND_PERF_VERS:$AND_PERF_AVAIL"; do
  _pn="${_pv%%:*}"; _rest="${_pv#*:}"; _sel="${_rest%%:*}"; _av="${_rest#*:}"
  if [ -z "$_sel" ] && [ -n "$_av" ]; then
    PERF_VER_WARN="${PERF_VER_WARN}${PERF_VER_WARN:+；}${_pn} 最新 $((VERSION_COUNT + 2)) 版在性能窗口内均无数据"
  fi
done
[ -n "$PERF_VER_WARN" ] && echo "  ⚠️ 数据未同步：${PERF_VER_WARN}——性能表有行但都不属于这些版本，疑似导出退化"
# 文档列集合 = 最新 N 版 ∪ 主力 2 版 ∪ 性能可得 2 版（上限 MAX_VERSION_COLS）
IOS_COLS="$(union_versions "$(printf '%s\n%s\n' "$IOS_NEWEST" "$IOS_PERF_VERS")" "$IOS_TOPSESS" "$MAX_VERSION_COLS")"
AND_COLS="$(union_versions "$(printf '%s\n%s\n' "$AND_NEWEST" "$AND_PERF_VERS")" "$AND_TOPSESS" "$MAX_VERSION_COLS")"
# 卡片列集合：最新 N 版 ∪ 性能可得 2 版（不含主力）
IOS_CARD_COLS="$(union_versions "$IOS_NEWEST" "$IOS_PERF_VERS" "$CARD_VERSION_COLS")"
AND_CARD_COLS="$(union_versions "$AND_NEWEST" "$AND_PERF_VERS" "$CARD_VERSION_COLS")"
ver_newest_of() { [ "$1" = ios ] && printf '%s' "$IOS_NEWEST" || printf '%s' "$AND_NEWEST"; }
# 该版本列是不是「只因为性能才进来的」——卡片与文档表头都要解释一个旧版本为什么占着一列。
# ⚠️ 只标这一种：最新 N 版里的列本来就该在，标了反而每列都是噪音。
# ⚠️ 卡片用短角标：6 列下表头也吃宽度，实发验证「iOS 1.5.3 性能兜底」这种长表头会被截。
#    ⛔ 短到只剩「·性能」是有代价的——它不再自解释，故卡片说明段必须留着那句完整解释。
perf_only_tag() { # $1=plat $2=版本 → 角标或空
  if grep -qx -- "$2" <<< "$(ver_newest_of "$1")"; then printf ''; return 0; fi
  if [ "$CELL_BREVITY" = 1 ]; then printf -- '·性能'; else printf ' 性能兜底'; fi
}
# 该版本是不是**内部构建**（未上架）。⛔ 两端判据不同，**不可互换**：
#  · iOS：该版本所有设备的 Performance 采集都关着（`devs_perf_on = 0`）。实测 30 天双向干净——
#    1.8.0(0/39)、1.5.6(0/28) 被标；1.7.0(501/536)、1.6.0(2024/2081)、1.7.1(13/15) 不标。
#  · Android：⛔ 上面那个字段在 Android 恒 false，**用了就是全版本误标**。改用
#    `max_build_tail3 = 0`（该版本所有 build 都未过 CI）。实测 30 天只命中 1.8.0。
# ⚠️ 判据只够**标注**，⛔ 不够用来过滤版本：Android 上架首日只有 4~7 台设备，与内部包重叠，
#    任何门槛都会让新版上架第一天从报告里消失（2026-09-17 实测 170012 首日 7 台 → 次日 529 台）。
internal_build() { # $1=plat $2=版本 → 1 或空
  local csv v4 v5
  [ "$1" = ios ] && csv="$IOS_VER_CSV" || csv="$AND_VER_CSV"
  v4="$(ver_field "$csv" "$2" 4)"; v5="$(ver_field "$csv" "$2" 5)"
  if [ "$1" = ios ]; then [ "$v4" = "0" ] && printf 1
  else [ "$v5" = "0" ] && printf 1; fi
  return 0
}
# 本轮出现在报告里的内部构建清单 → 摘要行用（⛔ 放摘要行不放表头：表头有 5 个定义点，
# 改部分不改全部正是 F35；且表头宽度已实发验证过会被截，见 perf_only_tag 的注释）。
internal_note() { # → 摘要行文案或空
  local out="" v
  for v in $IOS_COLS; do [ -n "$(internal_build ios "$v")" ] && out="${out:+$out · }iOS $v"; done
  for v in $AND_COLS; do [ -n "$(internal_build and "$v")" ] && out="${out:+$out · }Android $v"; done
  [ -n "$out" ] || { printf ''; return 0; }
  printf 'ℹ️ 内部构建（未上架，性能数字仅供参考）：%s' "$out"
}
# 最新版 / 上一版（告警与版本间对比的两端）
IOS_V1="$(printf '%s\n' "$IOS_NEWEST" | sed -n 1p)"; IOS_V2="$(printf '%s\n' "$IOS_NEWEST" | sed -n 2p)"
AND_V1="$(printf '%s\n' "$AND_NEWEST" | sed -n 1p)"; AND_V2="$(printf '%s\n' "$AND_NEWEST" | sed -n 2p)"
echo "  iOS     最新 $VERSION_COUNT 版：$(printf '%s' "$IOS_NEWEST" | tr '\n' ' ')· 主力：$(printf '%s' "$IOS_TOPSESS" | tr '\n' ' ')· 性能可得：$(printf '%s' "$IOS_PERF_VERS" | tr '\n' ' ')· 文档列：$(printf '%s' "$IOS_COLS" | tr '\n' ' ')· 卡片列：$(printf '%s' "$IOS_CARD_COLS" | tr '\n' ' ')"
echo "  Android 最新 $VERSION_COUNT 版：$(printf '%s' "$AND_NEWEST" | tr '\n' ' ')· 主力：$(printf '%s' "$AND_TOPSESS" | tr '\n' ' ')· 性能可得：$(printf '%s' "$AND_PERF_VERS" | tr '\n' ' ')· 文档列：$(printf '%s' "$AND_COLS" | tr '\n' ' ')· 卡片列：$(printf '%s' "$AND_CARD_COLS" | tr '\n' ' ')"
# 版本解析失败不静默回退全版本（那等于偷偷改口径）：显式标记，各段渲染成「版本解析失败」。
IOS_VER_OK=1; [ -n "$IOS_V1" ] || IOS_VER_OK=0
AND_VER_OK=1; [ -n "$AND_V1" ] || AND_VER_OK=0
[ "$IOS_VER_OK" = 1 ] || echo "  ⚠️ iOS 版本解析失败（sessions 表窗口内无任何版本）"
[ "$AND_VER_OK" = 1 ] || echo "  ⚠️ Android 版本解析失败（sessions 表窗口内无任何版本）"

# ── 逐版本取数（design D5：每版本各跑一次查询，不做 GROUP BY version）──
# 产出 $TMP/m-<plat>-<ver>.json（卡片/文档共用）与三份明细 CSV（文档明细段用）。
# 只有一端停更时，窗口终点跟着另一端走，停更端在 7 天窗口里还剩几天旧数据——会被判成「都正常」。
# 近 PERF_STALE_DAYS 个完整日一天都没有的，不取数，走「停更」那一态（窗口还是 3 天时，它自然是空的）。
perf_lagging() { # $1=这一端表的最新时间戳 → 1 或空
  [ -n "$1" ] && [ -n "$PERF_LCD" ] || return 0
  if [[ "$(day_shift "${1:0:10}" -1)" < "$(day_shift "$PERF_LCD" "-$((PERF_STALE_DAYS - 1))")" ]]; then printf 1; fi
}
collect_window() { # $1=plat键 $2=版本 $3=crash表 $4=sess表 $5=perf表 $6=crashMax $7=perfMax $8=版本CSV $9=perf停更天数
  local p="$1" v="$2" key="$1-$2"
  local issues='[]' rate='[]' n=0 ev=0 latest="" cev="" sess="" aff="" rp="" rfrac="" cstate
  local traces="$TMP/traces-$key.csv" screens="$TMP/screens-$key.csv" net="$TMP/net-$key.csv"
  local p50="" p95="" p_n="" wscreen="" wslow="" frozen="" neterr="" pstate prows=0
  local wsamples="" wnet="" wnet_pct=""
  local frames="$TMP/frames-$key.csv" slow_all="" frozen_all="" frames_n=""
  local allscr="$TMP/screens-all-$key.csv" fzrow="" fzscreen="" fzsamples=""
  local vsess vdev
  # ANR 与 NON_FATAL：两者的 is_fatal 均为 FALSE，**不能复用上面的崩溃查询**
  local etypes='[]' nf='[]' anr_ev="" anr_inst="" nf_ev="" nf_inst="" anr_rp="" anr_rfrac=""
  local aff_users=""   # 受影响用户数（仅 iOS 有值，见 crash-rate.sql 注释）
  # 前后台（change crash-fg-bg-split）：三类各三个数，未知单独一列——
  # `0 前台` 是结论（确实没有前台事件），`未知` 是缺数，⛔ 两者不可合并。
  local fat_fg="" fat_bg="" fat_unk="" anr_fg="" anr_bg="" anr_unk="" nf_fg="" nf_bg="" nf_unk=""
  local csess_crash="" cfree="" cfree_bad="" cfree_frac=""

  # 崩溃
  if [ -n "$3" ]; then
    issues="$(qc crash-issues.sql "$3" "" "$CRASH_DAYS" "$v")" || issues='[]'
    [ -n "$issues" ] || issues='[]'
    rate="$(qc crash-rate.sql "$3" "$4" "$CRASH_DAYS" "$v")" || rate='[]'
    [ -n "$rate" ] || rate='[]'
    etypes="$(qc crash-error-types.sql "$3" "" "$CRASH_DAYS" "$v")" || etypes='[]'
    [ -n "$etypes" ] || etypes='[]'
    nf="$(qc crash-nonfatal-issues.sql "$3" "" "$CRASH_DAYS" "$v")" || nf='[]'
    [ -n "$nf" ] || nf='[]'
  fi
  printf '%s' "$nf" > "$TMP/nonfatal-$key.json"
  printf '%s' "$issues" > "$TMP/issues-$key.json"
  n="$(printf '%s' "$issues"  | jq 'length' 2>/dev/null || echo 0)"
  ev="$(printf '%s' "$issues" | jq '[.[].n | tonumber] | add // 0' 2>/dev/null || echo 0)"
  latest="$(printf '%s' "$issues" | jq -r '[.[].latest] | max // ""' 2>/dev/null || echo "")"
  cev="$(printf '%s' "$rate" | jq -r '(.[0].crash_events // empty) | tostring' 2>/dev/null || echo "")"
  sess="$(printf '%s' "$rate" | jq -r '(.[0].sessions // empty) | tostring' 2>/dev/null || echo "")"
  aff="$(printf '%s' "$rate" | jq -r '(.[0].affected_installs // empty) | tostring' 2>/dev/null || echo "")"
  rp="$(rate_pct "$cev" "$sess")"
  [ -n "$rp" ] && rfrac="$cev/$sess"
  cstate="$(crash_state "$3" "$6")"
  anr_ev="$(printf '%s' "$etypes"   | jq -r '(.[0].anr_events // empty) | tostring'       2>/dev/null || echo "")"
  anr_inst="$(printf '%s' "$etypes" | jq -r '(.[0].anr_installs // empty) | tostring'     2>/dev/null || echo "")"
  nf_ev="$(printf '%s' "$etypes"    | jq -r '(.[0].nonfatal_events // empty) | tostring'  2>/dev/null || echo "")"
  nf_inst="$(printf '%s' "$etypes"  | jq -r '(.[0].nonfatal_installs // empty) | tostring' 2>/dev/null || echo "")"
  for _fld in fatal_fg fatal_bg fatal_unknown anr_fg anr_bg anr_unknown nonfatal_fg nonfatal_bg nonfatal_unknown; do
    _v="$(printf '%s' "$etypes" | jq -r --arg f "$_fld" '(.[0][$f] // empty) | tostring' 2>/dev/null || echo "")"
    case "$_fld" in
      (fatal_fg) fat_fg="$_v";; (fatal_bg) fat_bg="$_v";; (fatal_unknown) fat_unk="$_v";;
      (anr_fg) anr_fg="$_v";;   (anr_bg) anr_bg="$_v";;   (anr_unknown) anr_unk="$_v";;
      (nonfatal_fg) nf_fg="$_v";; (nonfatal_bg) nf_bg="$_v";; (nonfatal_unknown) nf_unk="$_v";;
    esac
  done
  # ANR 率与崩溃率同分母（会话数），两者内部可比；与 Play 的日活口径不可比，标注在口径段。
  anr_rp="$(rate_pct "$anr_ev" "$sess")"
  [ -n "$anr_rp" ] && anr_rfrac="$anr_ev/$sess"
  # crash-free 会话率 = 1 − 崩溃会话数 / 会话数。分母为 0 时两个值都留空 →
  # 渲染成「无法计算」，⛔ **绝不能渲染成 100%**（零崩溃除以零会话不是「完全干净」）。
  csess_crash="$(printf '%s' "$rate" | jq -r '(.[0].crash_sessions // empty) | tostring' 2>/dev/null || echo "")"
  aff_users="$(printf '%s' "$rate" | jq -r '(.[0].affected_users // empty) | tostring' 2>/dev/null || echo "")"
  cfree_bad="$(rate_pct "$csess_crash" "$sess")"        # 崩溃会话率（判定用，坏方向）
  if [ -n "$cfree_bad" ]; then
    cfree="$(awk -v b="$cfree_bad" 'BEGIN{printf "%.2f", 100 - b}')"
    cfree_frac="$csess_crash/$sess"
  fi

  # 性能
  : > "$traces"; : > "$screens"; : > "$net"; : > "$frames"; : > "$allscr"
  if [ -n "$5" ] && ! { [ -n "${9:-}" ] && [ -n "$(perf_lagging "$7")" ]; }; then
    q perf-traces.sql  "$5" "$PERF_WIN_START" "$PERF_LCD" "$v" > "$traces"  || true
    # ⚠️ BQ_MAX_ROWS 必须给：bq 默认只回 100 行且不报错。$screens 仍是慢帧前 10（文档明细表用），$allscr 是全部页面
    BQ_MAX_ROWS="$PERF_SCREENS_MAX" q perf-screens.sql "$5" "$PERF_WIN_START" "$PERF_LCD" "$v" > "$allscr" || true
    sed -n 1,10p "$allscr" > "$screens"
    q perf-network.sql "$5" "$PERF_WIN_START" "$PERF_LCD" "$v" > "$net"     || true
    # 慢帧 / 冻结的平台整体窗口值（判灯用，change crash-report-attention-tiers D3）。
    # ⛔ 不计入 prows：它与 screens 同源（SCREEN_TRACE），screens 为空时它也为空，计两次会掩盖缺数三态。
    q perf-platform-frames.sql "$5" "$PERF_WIN_START" "$PERF_LCD" "$v" > "$frames" || true
  fi
  prows=$(( $(wc -l < "$traces") + $(wc -l < "$screens") + $(wc -l < "$net") ))
  # `|| true` 不是防御性冗余：性能表停更时 traces 为空，grep 无匹配返回 1，pipefail 把整条
  # 管道判成失败；命令替换的子 shell 继承 set -e + errtrace，于是良性的「没这行」被 ERR trap
  # 当成故障告警发出去（2026-08-21 07:00：4 个版本 × 2 处 = 群里连发 8 张误报卡）。
  p50="$(int "$(grep '^_app_start,' "$traces" 2>/dev/null | cut -d, -f3 | head -1 || true)")"
  p95="$(int "$(grep '^_app_start,' "$traces" 2>/dev/null | cut -d, -f4 | head -1 || true)")"
  # ⚠️ 第 2 列是 `COUNT(*) AS n`（perf-traces.sql），2026-09-16 前一直没被读——
  #    于是 1 个样本也照样渲染成 P50/P95 数字发出去（F50）。⛔ 同一条 grep，不多一次取数。
  p_n="$(int "$(grep '^_app_start,' "$traces" 2>/dev/null | cut -d, -f2 | head -1 || true)")"
  wscreen="$(csv "$screens" 1)"
  wslow="$(pct "$(csv "$screens" 3)")"
  # 冻结最差页 = 全部页面里冻结率最高的那个。⛔ 不取慢帧最差页那一行：2026-12-30 实测 Android 报 0%，真正最差的是 5.79%。
  # ⛔ 不走 pct()：1 位小数会把 0.09 写成 0.1（与 frozen_all 同一条理由）
  fzrow="$(csv2tsv < "$allscr" | sort -t$'\t' -k4,4 -gr | sed -n 1p)"
  fzscreen="$(printf '%s' "$fzrow" | cut -f1)"; fzsamples="$(printf '%s' "$fzrow" | cut -f2)"; frozen="$(printf '%s' "$fzrow" | cut -f4)"
  neterr="$([ -s "$net" ] && csv2tsv < "$net" | awk -F'\t' '{e+=$5; n+=$2} END{if(n>0) printf "%.2f", e/n*100}' || echo "")"
  neterr="$(pct "$neterr")"
  # 最差页的样本量：94% 慢帧率在 3 次打开和 3000 次打开上是完全不同的结论（决策 D5）
  wsamples="$(csv "$screens" 2)"
  # 最差接口 = 错误率最高的那条。崩溃给了最差 issue、慢帧给了最差页面，接口只给总数，三者不对称（决策 D7）
  if [ -s "$net" ]; then
    wnet="$(csv2tsv < "$net" | awk -F'\t' 'NF>=6 && $6+0 > mx {mx=$6+0; n=$1} END{print n}')"
    wnet_pct="$(pct "$(csv2tsv < "$net" | awk -F'\t' 'NF>=6 && $6+0 > mx {mx=$6+0} END{if(mx>0) print mx}')")"
  fi
  pstate="$(data_state "$5" "$prows" "$7" "${9:-}")"
  frames_n="$(csv "$frames" 1)"
  # 样本不足不给值（空 → 「— 样本不足」、不判灯），与启动 P95 的样本闸门同一纪律
  if [ -n "$frames_n" ] && [ "$(awk -v a="$frames_n" -v b="$PERF_FRAMES_SAMPLE_MIN" 'BEGIN{print (a>=b)}')" = "1" ]; then
    # ⛔ 冻结不走 pct()：它格式化到 1 位小数，0.51 → 0.5 正好压在黄线上被判绿（2026-10-11 实算 Android 1.8.2 = 0.51）
    slow_all="$(pct "$(csv "$frames" 2)")"; frozen_all="$(csv "$frames" 3)"
  fi

  vsess="$(ver_field "$8" "$v" 2)"
  vdev="$(ver_field "$8" "$v" 3)"

  jq -n --arg v "$v" --arg cstate "$cstate" --arg pstate "$pstate" \
    --arg n "$n" --arg ev "$ev" --arg latest "$latest" --arg aff "$aff" \
    --arg cev "$cev" --arg csess "$sess" --arg rp "$rp" --arg rfrac "$rfrac" \
    --arg p50 "$p50" --arg p95 "$p95" --arg pn "$p_n" --arg wscreen "$wscreen" --arg wslow "$wslow" \
    --arg frozen "$frozen" --arg fzscreen "$fzscreen" --arg fzsamp "$fzsamples" --arg neterr "$neterr" --arg vsess "$vsess" --arg vdev "$vdev" \
    --arg wsamp "$wsamples" --arg wnet "$wnet" --arg wnetp "$wnet_pct" \
    --arg anrev "$anr_ev" --arg anrinst "$anr_inst" --arg anrrp "$anr_rp" --arg anrfrac "$anr_rfrac" \
    --arg nfev "$nf_ev" --arg nfinst "$nf_inst" \
    --arg fatfg "$fat_fg" --arg fatbg "$fat_bg" --arg fatunk "$fat_unk" \
    --arg anrfg "$anr_fg" --arg anrbg "$anr_bg" --arg anrunk "$anr_unk" \
    --arg nffg "$nf_fg" --arg nfbg "$nf_bg" --arg nfunk "$nf_unk" \
    --arg cfree "$cfree" --arg cfreebad "$cfree_bad" --arg cfreefrac "$cfree_frac" \
    --arg affu "$aff_users" \
    --arg slowall "$slow_all" --arg frozenall "$frozen_all" --arg framesn "$frames_n" \
    '{version:$v,
      crash:{state:$cstate, n:$n, events:$ev, latest:$latest, affected:$aff,
             crash_events:$cev, sessions:$csess, rate_pct:$rp, rate_frac:$rfrac,
             crash_free_pct:$cfree, crash_free_bad:$cfreebad, crash_free_frac:$cfreefrac,
             affected_users:$affu},
      perf:{state:$pstate, p50:$p50, p95:$p95, start_samples:$pn, worst_screen:$wscreen, worst_slow:$wslow,
            frozen:$frozen, frozen_screen:$fzscreen, frozen_samples:$fzsamp, net_err:$neterr,
            worst_samples:$wsamp, worst_net:$wnet, worst_net_pct:$wnetp,
            slow_all:$slowall, frozen_all:$frozenall, frames_n:$framesn},
      errtype:{anr_events:$anrev, anr_installs:$anrinst, anr_rate_pct:$anrrp, anr_rate_frac:$anrfrac,
               nonfatal_events:$nfev, nonfatal_installs:$nfinst,
               fatal_fg:$fatfg, fatal_bg:$fatbg, fatal_unknown:$fatunk,
               anr_fg:$anrfg, anr_bg:$anrbg, anr_unknown:$anrunk,
               nonfatal_fg:$nffg, nonfatal_bg:$nfbg, nonfatal_unknown:$nfunk},
      adopt:{sessions:$vsess, devices:$vdev}}' > "$TMP/m-$key.json"
}

# 取值助手：$1=plat $2=版本 $3=jq 路径（如 crash.rate_pct）
mv_() { local f="$TMP/m-$1-$2.json"; [ -s "$f" ] || { echo ""; return 0; }
  jq -r --arg p "$3" 'getpath($p | split(".")) // "" | tostring' "$f" 2>/dev/null || echo ""; }

# 影响面维度（汇总段用）。**按版本拆**（已拍板）：同一维度两版并排才能看出
# 「新版是否引入了新机型问题」——四段平铺就丢掉了这个唯一价值。
DIM_MODEL_EXPR="CONCAT(device.manufacturer,' ',device.model)"
DIM_OS_EXPR="operating_system.display_version"
# 页面：custom_keys 是 REPEATED RECORD，取值必须走标量子查询（不能当普通字段路径）
DIM_SCREEN_EXPR="(SELECT value FROM UNNEST(custom_keys) WHERE key = 'current_screen' LIMIT 1)"
collect_dims() { # $1=plat键 $2=版本 $3=crash表 $4=sess表
  local key="$1-$2"
  : > "$TMP/dim-model-$key.csv"; : > "$TMP/dim-os-$key.csv"; : > "$TMP/hours-$key.csv"
  : > "$TMP/dim-screen-$key.csv"
  [ -n "$3" ] && [ -n "$4" ] || return 0
  qdim "$3" "$4" "$2" "$DIM_MODEL_EXPR" "$DIM_TOP" > "$TMP/dim-model-$key.csv" || true
  qdim "$3" "$4" "$2" "$DIM_OS_EXPR"    "$DIM_TOP" > "$TMP/dim-os-$key.csv"    || true
  # 页面维度的错误类型口径按端分叉（见 qdim_nd 注释 ③）
  local _screen_et="'FATAL','ANR'"
  [ "$1" = ios ] && _screen_et="'NON_FATAL'"
  qdim_nd "$3" "$2" "$DIM_SCREEN_EXPR" "$DIM_TOP" "$_screen_et" > "$TMP/dim-screen-$key.csv" || true
  qhours "$3" "$2" > "$TMP/hours-$key.csv" || true
  bqq csv "$(q_render crash-blame.sql TABLE="$3" DAYS="$CRASH_DAYS" \
                 VERSIONS="$(vlist "$2")" LIMIT="$DIM_TOP")" | tail -n +2 > "$TMP/blame-$key.csv" || true
  return 0
}

step "逐版本取数（窗口值）"
for v in $IOS_COLS; do
  echo "  iOS $v"
  collect_window ios "$v" "$IOS_CRASH_TBL" "$SESS_IOS" "$IOS_PERF_TBL" "$IOS_CRASH_MAX" "$IOS_PERF_MAX" "$IOS_VER_CSV" "$IOS_PERF_STALE"
done
for v in $AND_COLS; do
  echo "  Android $v"
  collect_window and "$v" "$AND_CRASH_TBL" "$SESS_AND" "$AND_PERF_TBL" "$AND_CRASH_MAX" "$AND_PERF_MAX" "$AND_VER_CSV" "$AND_PERF_STALE"
done

# 影响面维度：**只对最新 N 版取**（主力补充列不下钻）。与 1d 同一条成本控制思路——
# 每版本每端 3 次额外查询，全列铺开会让整跑时间显著上升，而旧版的维度分布变化慢。

step "影响面维度（机型 / 系统版本 / 时段，仅最新 $VERSION_COUNT 版）"
for v in $IOS_NEWEST; do collect_dims ios "$v" "$IOS_CRASH_TBL" "$SESS_IOS"; done
for v in $AND_NEWEST; do collect_dims and "$v" "$AND_CRASH_TBL" "$SESS_AND"; done
IFS=$'\t' read -r IOS_CF_ALL IOS_FATAL_ALL <<< "$(allver_crashfree "$IOS_CRASH_TBL" "$SESS_IOS" "$CRASH_DAYS")"
IFS=$'\t' read -r AND_CF_ALL AND_FATAL_ALL <<< "$(allver_crashfree "$AND_CRASH_TBL" "$SESS_AND" "$CRASH_DAYS")"
echo "  全版本 crash-free：iOS ${IOS_CF_ALL:-—}% · Android ${AND_CF_ALL:-—}%"

# ── 天级单日值：只跟踪最新 N 版（主力补充列不进 1d/历史，design D11 成本控制）──
step "天级单日值（DoD/WoW 基准，仅最新 $VERSION_COUNT 版）"
collect_1d() { # $1=plat键 $2=版本 $3=crash表 $4=sess表 $5=perf表
  local p="$1" v="$2" key="$1-$2" c1d='{}' s1d='{}' pf='{}' pfp='{}' pday pprev
  [ -n "$3" ] && c1d="$(q1d daily-crash-1d.sql    "$3" 1 "$v")" || true
  [ -n "$4" ] && s1d="$(q1d daily-sessions-1d.sql "$4" 1 "$v")" || true
  # DoD 两端都取**完整日**：LCD vs LCD−1（change crash-data-completeness）。
  # ⛔ 不再按「该版本最新可用单日」取（原 perf_day_offset）——表的最后一个日历日恒为 7 小时残日，
  #    MAX(DATE(...)) 正好取中它，于是「今日」是 7 小时切片、「昨日」是完整天，环比两边口径不同，
  #    差值无意义（2026-08-27 实测 iOS 1.5.4：残日 08-26 仅 29 样本 P95 548ms，完整日 08-25 192 样本 P95 1044ms，
  #    照旧口径会渲染成「启动 P95 −496ms ↓」的假改善）。
  # ⚠️ 全平台共用一个 LCD：某版本在 LCD 当天没有行时两端都为 null，走既有缺数渲染，不回退到别的日期。
  if [ -n "$5" ] && [ -n "$PERF_LCD" ]; then
    pf="$(q1d  daily-perf-1d.sql "$5" "$PERF_LCD" "$v")" || true
    pfp="$(q1d daily-perf-1d.sql "$5" "$PERF_PREV_DAY" "$v")" || true
  fi
  pday="$PERF_LCD"; pprev="$PERF_PREV_DAY"
  [ -n "$c1d" ] || c1d='{}'; [ -n "$s1d" ] || s1d='{}'
  [ -n "$pf" ]  || pf='{}';  [ -n "$pfp" ] || pfp='{}'
  jq -n --argjson c "$c1d" --argjson s "$s1d" \
        --argjson p "$pf" --argjson pp "$pfp" \
        --arg pday "$pday" --arg pprev "$pprev" \
    '{crash_events_1d:($c.crash_events_1d // null), affected_installs_1d:($c.affected_installs_1d // null),
      anr_events_1d:($c.anr_events_1d // null), anr_installs_1d:($c.anr_installs_1d // null),
      nonfatal_events_1d:($c.nonfatal_events_1d // null),
      crash_sessions_1d:($c.crash_sessions_1d // null),
      sessions_1d:($s.sessions_1d // null),
      start_p50_1d:($p.start_p50_1d // null), start_p95_1d:($p.start_p95_1d // null),
      slow_pct_1d:($p.slow_pct_1d // null), frozen_pct_1d:($p.frozen_pct_1d // null),
      net_err_pct_1d:($p.net_err_pct_1d // null),
      prev:{start_p50_1d:($pp.start_p50_1d // null), start_p95_1d:($pp.start_p95_1d // null),
            slow_pct_1d:($pp.slow_pct_1d // null), frozen_pct_1d:($pp.frozen_pct_1d // null),
            net_err_pct_1d:($pp.net_err_pct_1d // null)},
      perf_day:$pday, perf_prev_day:$pprev}' > "$TMP/d-$key.json"
}
for v in $IOS_NEWEST; do collect_1d ios "$v" "$IOS_CRASH_TBL" "$SESS_IOS" "$IOS_PERF_TBL"; done
for v in $AND_NEWEST; do collect_1d and "$v" "$AND_CRASH_TBL" "$SESS_AND" "$AND_PERF_TBL"; done
dv_() { local f="$TMP/d-$1-$2.json"; [ -s "$f" ] || { echo ""; return 0; }
  jq -r --arg p "$3" '(getpath($p | split(".")) // "") | tostring | select(. != "null")' "$f" 2>/dev/null || echo ""
}

# ── 历史基准（按版本存储；旧口径行自愈丢弃，design D9）──────────────
HISTORY="$STATE/metrics-history.jsonl"
# 保留 90 天而非 7 天：环比只需要昨日与 D-7，但月度回顾、拉长 sparkline 都需要更长的序列，
# 而 90 行 JSONL 也就 25KB——为省这点体积把历史砍掉不划算。
HISTORY_KEEP="${CRASH_REPORT_HISTORY_KEEP:-90}"
# 本轮写进历史的性能窗口口径。⚠️ 只有真的取到了完整日窗口才算 complete_day——
# LCD 为空时性能段整段走缺数，标成 complete_day 会让明天的 WoW 以为两边可比。
HISTORY_WINDOW_MODE=legacy
if [ -n "$PERF_LCD" ]; then HISTORY_WINDOW_MODE=complete_day; fi
SPARK_DAYS="${CRASH_REPORT_SPARK_DAYS:-7}"   # sparkline 只取最近 N 天，别把 90 个方块画出来
YESTERDAY="$(day_ago 1)"; D7="$(day_ago 7)"
# 性能 WoW 的基准日：⚠️ 锚在 LCD 而不是跑批日——性能段两端都必须是完整日（LCD vs LCD−7）。
PERF_D7="$(day_shift "$PERF_LCD" -7)"
HIST_ARR='[]'
if [ -f "$HISTORY" ]; then
  TOTAL_LINES=$(grep -c '' "$HISTORY" 2>/dev/null || echo 0)
  HIST_ARR="$(jq -s '[.[] | select(has("versions"))]' "$HISTORY" 2>/dev/null || echo '[]')"
  KEPT="$(printf '%s' "$HIST_ARR" | jq 'length' 2>/dev/null || echo 0)"
  if [ "$TOTAL_LINES" -gt "$KEPT" ]; then
    echo "  ⚠️ 丢弃 $((TOTAL_LINES - KEPT)) 行旧口径历史（全版本 → 版本级），环比基准重建中"
  fi
fi
# 同版本同指标取历史值：$1=日期 $2=plat $3=版本 $4=字段
hist_val() { jq -r --arg d "$1" --arg p "$2" --arg v "$3" --arg k "$4" \
  '.[] | select(.day == $d) | .[$p][$v][$k] // empty' <<<"$HIST_ARR" 2>/dev/null | head -1 || true; }
# 性能 WoW 专用：按**记录里的 perf_day** 取，⛔ 不按跑批日 `.day` 取（change crash-data-completeness）。
# 起因：旧口径每个版本各按自己的「最新可用单日」取值，同一次跑批里 perf_day 能差出 5 天
#（实测 2026-08-22 那轮：iOS 1.5.4 记的是 08-17、1.5.3 记的是 08-18）。
# 按 `.day == 今天−7` 取到的那条，它的 perf_day 与本轮 LCD 相差多少**完全不确定**——
# ⚠️ 「WoW」这个名字会让人以为两边隔 7 天，实际隔几天没人知道，差值不可解释。
# 取最后一条：同一 perf_day 可能有多轮跑批（当天重跑），最后一条是最完整的那次。
hist_val_perfday() { jq -r --arg d "$1" --arg p "$2" --arg v "$3" --arg k "$4" \
  '.[] | select(.[$p][$v].perf_day == $d) | .[$p][$v][$k] // empty' <<<"$HIST_ARR" 2>/dev/null | tail -1 || true; }
# 跨口径标注（design D8 / 5.3）：WoW 基准那一行是旧口径时必须说出来。
# ⚠️ 缺 `window_mode` 的旧行一律读作 legacy——⛔ 不能默认成 complete_day，
#    那等于把「含 7 小时残日的值」和完整天值悄悄放在一起比。
hist_mode_perfday() { # $1=perf_day $2=plat $3=版本 → window_mode；查不到该行 → 空
  jq -r --arg d "$1" --arg p "$2" --arg v "$3" \
    '[.[] | select(.[$p][$v].perf_day == $d) | (.window_mode // "legacy")] | last // ""' \
    <<<"$HIST_ARR" 2>/dev/null || true
}
# 口径切换日 = 历史里第一条 complete_day 记录的日期；一条都没有说明本轮就是切换日。
# ⚠️ 切满 7 天后 LCD-7 自然落在 complete_day 区间里，标注**自动消失**，不需要人工摘。
WINDOW_SWITCH_DAY="$(jq -r '[.[] | select((.window_mode // "legacy") == "complete_day") | .day] | first // ""' <<<"$HIST_ARR" 2>/dev/null || true)"
[ -n "$WINDOW_SWITCH_DAY" ] || WINDOW_SWITCH_DAY="$DAY"
# sparkline 序列（按文件顺序旧→新，同版本）
# ── 第 3 态细分（change crash-data-completeness C 组，design D5/D6/D7）────
# ⛔ **这不是第 4 态**：既有缺数三态的判据、顺序、文案一律不动
#    （表未同步 → ⚠️ 数据未同步（探测不带版本过滤）→ 该版本无数据）。
#    本段只在**第 3 态内部**分两种，且发生在前两态判定之后。文档与注释统一称「第 3 态细分」。
#
# 两种子情况的处置完全不同，旧渲染把它们压成同一句「— 该版本无数据」：
#   ① 尚无数据——这版从来没在性能表里出现过。正常滞后，明天就有，不用查。
#   ② 本轮未取到——历史有值、这轮没有。取数故障或导出退化，**要查**。
#
# ⛔ **只给日期不给数值**（偏离 design D7 的「253ms（沿用 08-25）」写法）：五个性能格子
#    没有一个能搬历史值——启动 P50/P95 格子是 ${PERF_DAYS} 天滚动窗、历史是单日；慢帧最差页/冻结是
#    「最差页单页」、历史是「平台级聚合」；接口错误率格子是窗口 top10 端点、历史是全量
#    （daily-perf-1d.sql 顶部自己写着「两套取数人群不同，不可直接混比」）。
#    把历史值放进标着滚动窗的格子，正是 crash-metric-change 核心事实 2 禁的事。
#    ⚠️ 判据仍然读历史——「这版以前有没有产出过性能数据」是个布尔，与口径无关。
# ⚠️ 日期必须给（design D7）：不带日期的「本轮未取到」在连续多轮失败时会一直显示同一句话，
#    看不出已经僵住——latest_event 冻结在历史峰值那天就是这么来的，同一个坑不再踩第二次。
PERF_HIST_KEYS='["start_p50_1d","start_p95_1d","slow_pct_1d","frozen_pct_1d","net_err_pct_1d"]'
# ⛔ 判据必须显式判 `!= null`，**MUST NOT 用真值性判断**：慢帧 / 冻结 / 接口错误率的 `0`
#    是合法且常见的值（2026-08-27 实测 Android 1.5.4 冻结 0.0%），当成缺失就会把
#    「今天确实取到了 0」渲染成「本轮未取到」——把好消息读成故障。
hist_lookup() { # $1=plat $2=版本 $3=指标key → "值<TAB>日期"，历史里全为 null → 空
  jq -r --arg p "$1" --arg v "$2" --arg k "$3" \
    '[.[] | select((.[$p][$v][$k] // null) != null) | "\(.[$p][$v][$k])\t\(.day)"] | last // ""' \
    <<<"$HIST_ARR" 2>/dev/null || true
}
# 该版本最后一次产出**任何**性能值的日期（判据用，不取值）
hist_perf_last_day() { # $1=plat $2=版本 → YYYY-MM-DD 或空
  jq -r --arg p "$1" --arg v "$2" --argjson ks "$PERF_HIST_KEYS" \
    '[.[] | select([.[$p][$v][$ks[]] // null] | map(. != null) | any) | .day] | last // ""' \
    <<<"$HIST_ARR" 2>/dev/null || true
}
# 预计到位日：该版本在**残日**里已有行 ⇒ 明天 LCD 推进一天它就进窗口了。
# ⛔ 残日里也没有就不给日期——空口承诺「明天就有」比不说更糟。
perf_eta_of() { # $1=plat $2=版本 → YYYY-MM-DD 或空
  local tail; [ "$1" = ios ] && tail="$IOS_PERF_TAIL" || tail="$AND_PERF_TAIL"
  if grep -qx -- "$2" <<< "$tail"; then day_shift "$DAY" 1; else printf ''; fi
}
# 该版本在性能表回看窗内最后一次有行的日期（F49）。⛔ 与 hist_perf_last_day() 的区别是命门所在：
# 那个读 metrics-history.jsonl，即**流水线自己写过的历史**——版本首次进报告时它必然为空，
# 于是「上报过、只是停了」会被误判成「从不上报」。本函数问的是**表**，不受流水线见闻限制。
# ⚠️ 读全局 scan 与 perf_eta_of 同族（夹具照样可替换），⛔ 不读 ${TMP}。
perf_last_day_of() { # $1=plat $2=版本 → YYYY-MM-DD 或空
  local scan; [ "$1" = ios ] && scan="$IOS_PERF_SCAN" || scan="$AND_PERF_SCAN"
  printf '%s\n' "$scan" | awk -F'\t' -v v="$2" 'NF>=4 && $1==v {print $4; exit}' || true
}
# 第 3 态细分后的性能单元格文案。前两态原样委托给 state_text()，⛔ 一字不改。
state_text_perf() { # $1=state $2=plat $3=版本 $4=表整体最新时间戳 $5=该版本会话数（可空）
  # ⛔ 会话数**由调用方传入**，不在函数里读 ${TMP}：那会把文件依赖塞进一个本可纯测的函数，
  #    夹具里 $TMP 未设时 set -u 直接触发 ERR trap（2026-09-12 当场踩到）。
  local d eta sess="${5:-}"
  if [ "$1" != no_version ]; then state_text "$1" "$4"; return 0; fi
  d="$(hist_perf_last_day "$2" "$3")"
  if [ -n "$d" ]; then
    # ⚠️ 短文案也**必须保留日期**：日期才是「僵了多久」的唯一线索，措辞可以砍
    if [ "$CELL_BREVITY" = 1 ]; then printf '⚠️ 未取到 %s' "${d:5}"
    else printf '⚠️ 本轮未取到（上次有值 %s）' "$d"; fi
    return 0
  fi
  eta="$(perf_eta_of "$2" "$3")"
  if [ -n "$eta" ]; then
    if [ "$CELL_BREVITY" = 1 ]; then printf -- '— 预计 %s' "${eta:5}"
    else printf -- '— 尚无数据（预计 %s 到位）' "$eta"; fi
    return 0
  fi
  # ⚠️ 问表（2026-09-15，F49）：流水线自己没见过这个版本 ≠ 表里没有过。
  #    ⛔ 必须排在残日分支**之后**——残日有行时「预计 X 到位」比「上次有值」更有用，不能被抢走。
  #    命中则走与第 2 态**完全相同**的文案：它本就是同一件事（历史有值、本轮没有）。
  d="$(perf_last_day_of "$2" "$3")"
  if [ -n "$d" ]; then
    if [ "$CELL_BREVITY" = 1 ]; then printf '⚠️ 未取到 %s' "${d:5}"
    else printf '⚠️ 本轮未取到（上次有值 %s）' "$d"; fi
    return 0
  fi
  # ⚠️ 第 4 态（2026-09-12）：**有会话却没有性能数据**。与「该版本无数据」不是一回事——
  #    前者说明这个版本线上有人在跑、但它不上报性能；后者可能只是还没放量。
  #    2026-09-11 实测 iOS 1.7.0（24 设备 / 207 会话 7d）性能表 30 天零行，而同量级的
  #    1.5.2（225 会话）有 591 条——低流量解释不了，读者却只看到一个「— 无数据」。
  # ⛔ **只陈述事实，不写原因**：流水线从 BigQuery 分辨不出这是不是内部 Debug 包，
  #    那是推断。原因见 docs/CLAUDE-失效模式登记.md **F47**，⚠️ 写进单元格就成了断言。
  if [ -n "$sess" ] && [ "$sess" != "0" ] && [ "$sess" != "null" ]; then
    if [ "$CELL_BREVITY" = 1 ]; then printf -- '— 有会话无性能'
    else printf -- '— 有会话（%s）但无性能数据' "$sess"; fi
    return 0
  fi
  state_text no_version "$4"
}

spark_hist() { jq -r --arg p "$1" --arg v "$2" --arg k "$3" --argjson n "$SPARK_DAYS" \
  '.[-$n:][] | .[$p][$v][$k] // empty' <<<"$HIST_ARR" 2>/dev/null || true; }
spark_rate() { jq -r --arg p "$1" --arg v "$2" --argjson n "$SPARK_DAYS" \
  '.[-$n:][] | [.[$p][$v].crash_events_1d // "", .[$p][$v].sessions_1d // ""] | @tsv' <<<"$HIST_ARR" 2>/dev/null \
  | awk -F'\t' '{ if($1!="" && $2!="" && $2!=0) printf "%.2f\n", $1/$2*100 }' || true; }

# 本轮出现的全部 issue id（跨版本并集，来自 BigQuery）。
# ⚠️ 2026-09-05 由生命周期段上移至此：MCP 空快照判定要拿它做交叉印证，而那段在本行之前。
# ⛔ 只移动位置，表达式与时序语义未变——输入 $TMP/issues-*.json 在逐版本取数时就已落盘。
CUR_IDS="$(cat "$TMP"/issues-*.json 2>/dev/null | jq -rs '[.[][]?.issue_id] | unique | .[]' 2>/dev/null || true)"

# ── MCP 对照/回退（全版本口径，与卡片不可比）─────────
# fetch-snapshot.sh light 模式抓 MCP topIssues（OPEN FATAL）+ git 反查，产出 snapshot.json。
# 它不驱动卡片任何数字（已由 BigQuery 版本级接管），只用于：
#   ① 索引页「跟踪中的 issue」与 fix_commit 修复状态反查；② 新增/已修待验告警（全版本口径，已在文案标注）。
step "抓取 MCP 崩溃对照数据（全版本口径）"
CRASH_DIR="$TMP"
CRASH_JSON="$CRASH_DIR/snapshot.json"
# lib.sh 已在脚本开头（bq 超时护栏处）source，run_with_timeout 此处可直接用。
FETCH_TIMEOUT="${FETCH_TIMEOUT:-600}"   # light 模式只取数，10 分钟足够
MCP_OK=0
if [ -x "$ROOT/bin/fetch-snapshot.sh" ] \
   && run_with_timeout "$FETCH_TIMEOUT" "$ROOT/bin/fetch-snapshot.sh" "$CRASH_DIR" 2>/dev/null \
   && [ -s "$CRASH_JSON" ]; then
  MCP_OK=1
  echo "  MCP 对照（OPEN FATAL · 全版本）：iOS $(jq -r '(.ios//[])|length' "$CRASH_JSON") 类 $(jq -r '[(.ios//[])[].events]|add//0' "$CRASH_JSON") 次 · Android $(jq -r '(.android//[])|length' "$CRASH_JSON") 类 $(jq -r '[(.android//[])[].events]|add//0' "$CRASH_JSON") 次"
else
  echo "  ⚠️ MCP 对照数据抓取失败（不影响卡片主口径；索引页「跟踪中的 issue」本轮缺失）"
fi

# ── 空快照判定：⛔「返回 0 个 issue」不等于「成功」──────────────────────
# MCP_OK 只判文件非空，而 {"ios":[],"android":[]} 是 23 字节的合法 JSON，照样算成功。
# 2026-09-05 实测：模型自称 `OK` 却同时报「失败 2 个」，产出空快照——索引页
# 「跟踪中的 issue」两张表当天全空、前一天的「新增 N 个 issue」告警全部消失，**无人知晓**。
# ⛔ 但**空本身是合法的**（真的没有 OPEN issue 时就该是空），不能一空就告警——
#    假阳性会训练人忽略整个检查。故用 BigQuery 侧交叉印证来分辨：
#    BigQuery 是纯脚本取数、不经模型，它说有就是有。
# ⚠️ 不airtight：BigQuery 含已关闭 issue，而 MCP 只返回 OPEN，理论上「全被关掉」也会
#    造成这个组合。故文案说「大概率」并给出两种可能，⛔ 不断言是故障。
MCP_EMPTY_MSG=""
if [ "$MCP_OK" = 1 ]; then
  _mcp_n="$(jq -r '((.ios // []) | length) + ((.android // []) | length)' "$CRASH_JSON" 2>/dev/null || echo 0)"
  if [ "${_mcp_n:-0}" = 0 ]; then
    # ⛔ grep -c 无匹配返回 1，`|| true` 不可省（F31）。空串经 printf 后是一个空行，故用 `grep -c .`
    _bq_n="$(printf '%s\n' "$CUR_IDS" | grep -c . || true)"
    if [ "${_bq_n:-0}" -gt 0 ] 2>/dev/null; then
      MCP_EMPTY_MSG="⚠️ MCP 对照本轮返回 0 个 issue，而 BigQuery 同窗口查到 ${_bq_n} 个——大概率是抓取失败（也可能这些 issue 已全部关闭）；索引页「跟踪中的 issue」本轮为空，修复状态反查与新增判定失效，卡片数字不受影响"
      echo "  ⚠️ MCP 对照返回空，但 BigQuery 同窗口有 ${_bq_n} 个 issue——大概率抓取失败"
    else
      # 两侧都是 0 ⇒ 互相印证，是真的安静，⛔ 不告警。
      echo "  ℹ️ MCP 对照与 BigQuery 双侧均为 0 个 issue，互相印证（真无 OPEN issue，非故障）"
    fi
  fi
fi

# ── 事实层缓存新鲜度断言（bin/test/assert-fact-cache.sh）───────────────────
# 事实层由**模型按自然语言策略**（fetch-snapshot.sh 的 FACT_CACHE_POLICY）维护，而
# fetch-snapshot.sh 的 artifacts_ok() 只看 snapshot.json——模型没照做时整跑照样 rc=0、
# health-daily.json 照写 ok:true。2026-09-04 实测连坏两天无人发现：
#   09-03 把「线上 9 > 缓存 7」误判成命中·跳过；09-04 谎报「权限被拒」——实测 Write 到
#   $STATE 通畅、permission_denials 为空，是模型把某个错误归因成了权限（同机复现：模型
#   收到 EROFS 也回报 DENIED:Write）。**模型不可信，只能对落盘产物断言**。
# 断言脚本本来就存在（change crash-fact-cache-freshness D6，失效模式 F13），只是从没挂进
# 任何一条链路，一直当手工命令用——这次只是把它挂上，断言内容一字未改。
# ⛔ **只告警不失败**：事实层不参与日报任何数字（全部走 BigQuery），为它让整跑非零退出会把
#    次要降级升级成主要故障；但必须在卡片可见——与「缺分析必须在卡片可见」同一条。
# ⛔ 断言**必须放在 `if` 条件位**，不能写成 `_out="$(断言)" || _rc=$?`：`set -o errtrace` 会把
#    ERR trap 传进命令替换的子 shell，断言的 `exit 1` 在那个子 shell 里就是最后一条命令，
#    **外层的 `||` 根本来不及兜**——2026-09-04 实测该写法每次断言失败都触发一次 ERR trap，
#    也就是每次都发一张假故障告警卡。条件位上的命令则豁免于 set -e 与 ERR trap。
# ⚠️ 同理 grep 无匹配返回 1，命令替换里的 `|| true` 不可省（F31）。
# ⚠️ MCP 段失败时**不叠第二条**：那条路径已有自己的告警，重复只会稀释。
FACT_CACHE_MSG=""
_fc_log="$CRASH_DIR/fact-cache-assert.log"
if [ "$MCP_OK" = 1 ] && [ -x "$ROOT/bin/test/assert-fact-cache.sh" ] \
   && ! "$ROOT/bin/test/assert-fact-cache.sh" "$CRASH_JSON" > "$_fc_log" 2>&1; then
  # ⛔ **「无法判定」不是「判定为陈旧」**。断言脚本有两种非零退出：
  #    ① 逐 issue 的 `❌ <8位id> …`——真的判定失败；
  #    ② 护栏 `❌ 找不到 snapshot.json` / `❌ 快照里没有 issue，无法断言`——**根本没得判**。
  #    2026-09-05 实测：上游对照数据为空（快照 0 个 issue）时走的是 ②，而当时的代码把那行
  #    当成一条失败记录去数，在生产群卡片上发出「事实层缓存未刷新：1 个 issue 的 last_synced
  #    不是本轮」——那 1 个 issue 不存在，缓存也从没被判定过。**假告警比漏报更贵**。
  # ⚠️ 判别依据是「有没有逐 issue 行」，不靠 stdout/stderr 分流（脚本两种都写 ❌，易变）。
  # ⚠️ 数**去重后的 issue 个数**，不是 ❌ 行数：一个 issue 可同时踩多条断言（last_synced +
  #    window_days），按行数会把 6 个 issue 报成 7 个——在一条讲数据准确性的告警里尤其不能错。
  # ⚠️ `grep -oE` 无匹配返回 1，pipefail 下会让整条命令替换失败；先取串再判空，避开该路径。
  _fc_ids="$(grep -oE '^❌ [0-9a-f]{8} ' "$_fc_log" 2>/dev/null | sort -u || true)"
  _fc_n=0
  [ -n "$_fc_ids" ] && _fc_n="$(printf '%s\n' "$_fc_ids" | wc -l | tr -d ' ')"
  if [ "$_fc_n" -gt 0 ]; then
    _fc_day="$(grep -oE 'last_synced=[0-9]{4}-[0-9]{2}-[0-9]{2}' "$_fc_log" | sort | head -1 | cut -d= -f2 || true)"
    # ⛔ 全角标点先条件赋值再拼接，禁 ${var:+（…）}——bash 会把全角字节并进变量名。
    _fc_since=""
    [ -n "$_fc_day" ] && _fc_since="，最早停在 ${_fc_day}"
    # ⛔ 补救建议由产生原因的这个分支一并赋值，不得在渲染处写死。
    FACT_CACHE_MSG="⚠️ 事实层缓存未刷新：${_fc_n} 个 issue 的 last_synced 不是本轮${_fc_since}——日报数字不受影响，滞后的是 L2 台账的事件明细；用 CRASH_REPORT_FORCE_REFETCH=1 重跑可补齐"
    echo "  ⚠️ 事实层缓存断言未通过（${_fc_n} 个 issue），详情："
  else
    # ⛔ 原因照抄断言脚本自己的说法，不猜——它已经写清楚是哪种护栏拦下的。
    _fc_why="$(sed -n '1s/^❌ *//p' "$_fc_log")"
    [ -n "$_fc_why" ] || _fc_why="断言未产出可识别的原因"
    # ⛔ 不把绝对路径塞进卡片：看卡片的人访问不了生产机文件系统，只是噪音。路径在跑批日志里。
    FACT_CACHE_MSG="⚠️ 事实层本轮未校验：${_fc_why}——⛔ 这是「没查成」不是「已确认陈旧」，缓存新鲜度未知；常见于上游对照数据为空"
    echo "  ⚠️ 事实层断言无法执行：${_fc_why}"
  fi
  sed 's/^/    /' "$_fc_log"
fi

# 事件数对照是**非判定项**，断言通过时也必须看得见——否则它只在失败日志里露面，
# 而「观测字段新鲜但内容为空」恰恰是断言通过的那种状态。
if [ -s "$_fc_log" ]; then
  _fc_cov="$(grep -m1 '事件数对照' "$_fc_log" 2>/dev/null || true)"
  if [ -n "$_fc_cov" ]; then echo "  ${_fc_cov}"; fi
fi

# ── 异常判定：告警判定版本（change crash-alert-sample-fallback）────────
# 默认最新版；**最新版会话数低于小样本阈值时回退为该端会话量最大的版本**。
#
# 固定判定最新版的前提是「最新版代表线上」。新版刚放量时这个前提不成立——
# 实测同一次跑批：Android 1.5.4（1 个会话）的崩溃率 8.33%(3/36) 触发了红档误报，
# 而 6600 个会话的 1.5.3 真实超标的 ANR 0.71% 却沉默。**同一条规则，两个方向都错。**
#
# ⚠️ 只影响告警与摘要行的**判定对象**，不改表格呈现——各版本列一列不少。
# ⛔ **回退判据是「这一版能不能回答问题」，不只是「会话数够不够」**（2026-09-05 扩充）。
#    2026-09-04 实测漏报：Android 最新版 1.6.0 有 45 个会话，**刚过旧门槛 30 故不回退**，
#    但它在性能表里一行都没有（批量表滞后 ~2 天，新版常年零行）。结果承载 5347 会话的
#    1.5.6 的慢帧 95.7%、ANR 0.77%（红线 0.47）**全部沉默**，摘要行只写「Android 1.6.0 无数据」。
#    原 design D1 的理由是「新版会话少则性能样本也少，值为空则 red_line 本就不告警，方向正确」——
#    ⛔ 那个假设在**性能表滞后**面前不成立：值为空不是因为样本小，是因为表还没同步，
#    而「不告警」在这里等于**整个指标无人监控**，不是「保守」。
#
# 两个回退条件，任一成立即回退（都指向同一个替代对象：该端会话量最大的版本）：
#   ① 样本量撑不起阈值 —— 见 SAMPLE_SESSION_MIN 的推导
#   ② 该版本没有性能数据 —— 6 个告警指标里有 4 个（慢帧/冻结/启动 P95/接口错误率）直接无解
alert_ver() { # $1=plat键 → "判定版本<TAB>回退原因"（未回退时原因为空）
  local v1 s1 top pst
  if [ "$1" = ios ]; then v1="$IOS_V1"; top="$(printf '%s\n' "$IOS_TOPSESS" | sed -n 1p)"
  else v1="$AND_V1"; top="$(printf '%s\n' "$AND_TOPSESS" | sed -n 1p)"; fi
  [ -n "$v1" ] || { printf '\t'; return 0; }
  # 没有可替代对象时一律不回退
  if [ -z "$top" ] || [ "$top" = "$v1" ]; then printf '%s\t' "$v1"; return 0; fi
  s1="$(mv_ "$1" "$v1" adopt.sessions)"
  # ⚠️ 会话数取不到时不按条件①回退（宁可维持既有行为，也不因取数失败静默换判定对象）
  if [ -n "$s1" ] && [ "$(awk -v a="$s1" -v b="$SAMPLE_SESSION_MIN" 'BEGIN{print (a<b)}')" = "1" ]; then
    printf '%s\t最新版 %s 会话数 %s < %s，比率无法分辨阈值' "$top" "$v1" "$s1" "$SAMPLE_SESSION_MIN"; return 0
  fi
  pst="$(mv_ "$1" "$v1" perf.state)"
  # ⚠️ 同理，perf.state 取不到（空）时不回退——只在**明确不是 ok** 时才判定为无性能数据。
  if [ -n "$pst" ] && [ "$pst" != "ok" ]; then
    printf '%s\t最新版 %s 无性能数据，4 个性能指标无解' "$top" "$v1"; return 0
  fi
  printf '%s\t' "$v1"
}
# ⚠️ 命令替换是子 shell，函数里设的全局传不回来（与 crash-weekly.sh 的 ALERTED 同源），
#    故用「版本<TAB>原因」一次带出，外层拆。
_av_i="$(alert_ver ios)"; IOS_ALERT_VER="$(printf '%s' "$_av_i" | cut -f1)"; IOS_ALERT_WHY="$(printf '%s' "$_av_i" | cut -f2)"
_av_a="$(alert_ver and)"; AND_ALERT_VER="$(printf '%s' "$_av_a" | cut -f1)"; AND_ALERT_WHY="$(printf '%s' "$_av_a" | cut -f2)"
IOS_ALERT_FALLBACK=0; [ -n "$IOS_ALERT_VER" ] && [ "$IOS_ALERT_VER" != "$IOS_V1" ] && IOS_ALERT_FALLBACK=1
AND_ALERT_FALLBACK=0; [ -n "$AND_ALERT_VER" ] && [ "$AND_ALERT_VER" != "$AND_V1" ] && AND_ALERT_FALLBACK=1
# ⛔ 只列**真的回退了**的那一端，并带上各自的原因。旧写法两端都打印、原因一律写
#    「最新版会话数 < N」——2026-09-04 实测：Android 并未回退（45 ≥ 30）却也被列进去，
#    且回退原因未必是会话数。判据变了却沿用旧文案，比不打印更误导。
[ "$IOS_ALERT_FALLBACK" = 1 ] && echo "  ℹ️ 告警判定回退：iOS→${IOS_ALERT_VER}（${IOS_ALERT_WHY}）"
[ "$AND_ALERT_FALLBACK" = 1 ] && echo "  ℹ️ 告警判定回退：Android→${AND_ALERT_VER}（${AND_ALERT_WHY}）"
: # ⚠️ 上面两条是 `[ ] && cmd` 形式，末尾必须有恒真语句兜住退出码，否则整段返回 1

# ── 异常判定 ──────────────
SNAP="$STATE/daily-snapshot.json"

# ── issue 生命周期（change crash-actionable-signals）──────────────────
# 基准结构 issue_seen: {"<32位id>": "<末次出现日期>"}，保留 90 天。
# ⚠️ 本基准用 **BigQuery issue id**（最新 2 版口径），驱动正文表的三态。
# ⛔ **已订正的过期结论**（2026-09-07）：原注释称 ios_ids/android_ids 长期为空数组、L1 的新增判定实际已经死了。
#    生产 daily-snapshot.json 实测 android_ids **8 条**，摘要行当天就报出了「新增 1 个」——它一直活着。
#    真实缺陷不是它死了，而是它**只有两态**：把回归当成新增报。见下方 mcp_seen。
#    真实问题不是它死了，是它**只有两态**：把回归当成新增报。见下方 mcp_seen。
SEEN_JSON='{}'; SEEN_PREV_DAY=""; LIFECYCLE_OK=0
if [ -s "$SNAP" ]; then
  SEEN_JSON="$(jq -c '.issue_seen // {}' "$SNAP" 2>/dev/null || echo '{}')"
  # 「上一轮」取基准里的**最大日期**，不是「昨天」——跑批漏跑一天时，
  # 按「昨天」判定会把所有 issue 误判成回归（design 风险表）。
  SEEN_PREV_DAY="$(printf '%s' "$SEEN_JSON" | jq -r '[.[]] | max // ""' 2>/dev/null || echo "")"
  [ "$(printf '%s' "$SEEN_JSON" | jq 'length' 2>/dev/null || echo 0)" -gt 0 ] && LIFECYCLE_OK=1
fi
[ "$LIFECYCLE_OK" = 1 ] || echo "  ℹ️ issue 生命周期：基准为空，本轮只建基线不标新增（首轮刷一屏「新增」与该词要传达的信息相反）"

# ── 摘要行的 MCP 空间基准（2026-09-07）────────────────────────────
# ⛔ **不借用上面的 issue_seen**：它是 BigQuery 最新 2 版口径，而摘要行走 MCP OPEN 全版本，
#    两个 id 空间不同——借来就是跨口径给数（本仓库的红线），判出来的「回归」谁也解释不了。
# ⛔ 也**不新建第三个文件**：daily-snapshot.json 里本来就存着 MCP 空间的 ios_ids/android_ids，
#    基准作为同一份文件的第三个字段落进去，保留期与清理**复用它现成的那一套**，
#    不重开「保留期 / 清理 / 上一轮基准日」这三个已经踩过的坑。
# ⚠️ 「上一轮」不假设为昨天：判据是上一份快照里的 *_ids（不论它是哪天写的），
#    而 mcp_seen 是日期映射、不需要推断基准日，故第三个坑在结构上就不存在。
MCP_SEEN_JSON='{}'; MCP_LIFECYCLE_OK=0
if [ -s "$SNAP" ]; then
  MCP_SEEN_JSON="$(jq -c '.mcp_seen // {}' "$SNAP" 2>/dev/null || echo '{}')"
  [ "$(printf '%s' "$MCP_SEEN_JSON" | jq 'length' 2>/dev/null || echo 0)" -gt 0 ] && MCP_LIFECYCLE_OK=1
fi

# 摘要行三态拆分：「不在上一轮 OPEN 列表里」有两种情形，⛔ 不得挤进同一个「新增」——
# 回归意味着修复失效或场景重现，与全新问题的处置方式不同（spec crash-perf-issue-lifecycle）。
# 全部走参数、不读全局，便于夹具直接抽出来跑。
# ⛔ **上一轮为空时必须整体弃权**（2026-09-11 实测订正）。
#    2026-09-05 那轮 MCP 取数全空（iOS 0 类 · Android 0 类），于是 09-06 的摘要行把
#    一整批老 issue 报成「🔴 Android 新增 7 个」——对照 09-04 的快照，62f88f39 / efa47ac9
#    那天就在。⚠️ 「上一轮没数据」与「上一轮确实没有这些 issue」是两件事，
#    用同一套判据处理就会把取数故障渲染成一批假新增。假告警比漏报更贵。
#    返回 `-1\t-1` 表示「判不了」，由调用方改打说明文案，⛔ 不得当成 0。
_mcp_split() { # $1=平台键(ios|android) $2=本轮 MCP json $3=上一轮快照 $4=基准 json → "新增数<TAB>回归数"（-1 = 判不了）
  jq -rn --slurpfile c "$2" --slurpfile s "$3" --argjson seen "$4" --arg k "$1" '
    ($s[0][($k + "_ids")] // []) as $prev
    | if ($prev | length) == 0 and ((($s[0].mcp_ok // {})[$k]) != true) then "-1\t-1"
      else
        [ ($c[0][$k] // [])[] | select(.id as $i | $prev | index($i) | not) ] as $gone
        | "\(([$gone[] | select($seen[.id] == null)] | length))\t\(([$gone[] | select($seen[.id] != null)] | length))"
      end
  ' 2>/dev/null || printf '0\t0'
}

# ⛔ 链接版不加反引号：md2docx.py 的链接正则不处理嵌套行内代码。
# ⚠️ 展示 8 位、href 用完整 32 位；取不到 URL 时回落纯短 id，不出半个链接。
_id_link() { # $1=平台键(ios/android) $2=完整 issue id → markdown 链接或纯文本
  local _u; _u="$(issue_url "$1" "$2")"
  if [ -n "$_u" ]; then printf '[%s](%s)' "${2:0:8}" "$_u"; else printf '%s' "${2:0:8}"; fi
}

# Crashlytics 开关状态映射 {完整id: OPEN|CLOSED|MUTED}（change crash-issue-state-visibility）。
# 默认空表：状态取不到时明细表渲染「？未取到」，⛔ 不阻塞跑批——它是标注列，不参与任何数字。
ISSUE_STATES_JSON='{}'
# ⛔ 与 life_tag **正交**：那是流水线自己的历史快照判定（新增/回归/长期），
#    这是 Firebase 侧的开关。一个 CLOSED 的 issue 完全可以同时是「长期」。
# ⛔ 四态一个都不能合并：OPEN 渲染成空就与「取不到」无法区分；把未知当 OPEN 会把
#    已关掉的问题重新推给人跟进，当 CLOSED 会让 issue 凭空消失（失效模式 R4 原话）。
# ⚠️ 未知取值**原样透传**——Firebase 日后加新状态时，宁可渲染出一个看不懂的词，
#    也不要静默吞成已知三态之一。
issue_state_cell() { # $1=完整 issue id → 开关列单元格
  local st
  st="$(printf '%s' "$ISSUE_STATES_JSON" | jq -r --arg i "$1" '.[$i] // ""' 2>/dev/null || echo "")"
  case "$st" in
    OPEN)   printf '开启';;
    CLOSED) printf '✅已关闭';;
    MUTED)  printf '🔕已静音';;
    "")     printf '？未取到';;
    *)      printf '%s' "$st";;
  esac
}

life_tag() { # $1=完整 issue id → 🆕新增 / 🔁回归 / 长期 / 空（基线轮）
  [ "$LIFECYCLE_OK" = 1 ] || { printf ''; return 0; }
  local last
  last="$(printf '%s' "$SEEN_JSON" | jq -r --arg i "$1" '.[$i] // ""' 2>/dev/null || echo "")"
  if [ -z "$last" ]; then printf '🆕新增'
  elif [ -n "$SEEN_PREV_DAY" ] && [ "$last" = "$SEEN_PREV_DAY" ]; then printf '长期'
  else printf '🔁回归'; fi
}

IOS_RATE_PCT="$(mv_ ios "$IOS_ALERT_VER" crash.rate_pct)"; AND_RATE_PCT="$(mv_ and "$AND_ALERT_VER" crash.rate_pct)"
# ⛔ 慢帧 / 冻结判灯用**平台整体值**，不再用最差页（change crash-report-attention-tiers D3）：
#    单页长期超标会让灯天天红——2026-10-11 Android Splash 87.8% / 冻结 5.2%，平台整体 43.6% / 0.51%。
IOS_SLOW_V1="$(mv_ ios "$IOS_ALERT_VER" perf.slow_all)";     AND_SLOW_V1="$(mv_ and "$AND_ALERT_VER" perf.slow_all)"
IOS_FROZEN_V1="$(mv_ ios "$IOS_ALERT_VER" perf.frozen_all)"; AND_FROZEN_V1="$(mv_ and "$AND_ALERT_VER" perf.frozen_all)"
# 启动 P95 的判定值：样本不足 PERF_P95_SAMPLE_MIN 不判（空）。告警行、健康度、下钻都从这里取，⛔ 不各自读 perf.p95
p95_judged() { # $1=plat $2=版本
  local n; n="$(mv_ "$1" "$2" perf.start_samples)"
  if [ -n "$n" ] && [ "$n" -ge "$PERF_P95_SAMPLE_MIN" ] 2>/dev/null; then mv_ "$1" "$2" perf.p95; fi
}
IOS_P95_V1="$(p95_judged ios "$IOS_ALERT_VER")";           AND_P95_V1="$(p95_judged and "$AND_ALERT_VER")"
IOS_NETERR_V1="$(mv_ ios "$IOS_ALERT_VER" perf.net_err)";  AND_NETERR_V1="$(mv_ and "$AND_ALERT_VER" perf.net_err)"
AND_ANR_RATE="$(mv_ and "$AND_ALERT_VER" errtype.anr_rate_pct)"   # iOS 无 ANR，故无对应变量

if [ "$MCP_OK" = 1 ] && [ -f "$SNAP" ]; then
  IFS=$'\t' read -r NEW_IOS REGR_IOS <<< "$(_mcp_split ios     "$CRASH_JSON" "$SNAP" "$MCP_SEEN_JSON")"
  IFS=$'\t' read -r NEW_AND REGR_AND <<< "$(_mcp_split android "$CRASH_JSON" "$SNAP" "$MCP_SEEN_JSON")"
  # ⛔ 「判不了」**按端**弃权（2026-10-21 订正）：原写法任一端为 -1 就两端一起不分列，
  #    且文案断言「多半是 MCP 取数失败、新增全是假的」。09-26 / 10-10 生产日志实测 MCP 都成功，
  #    只是 iOS 真的没有 OPEN FATAL——次日卡片把 BigQuery 已核实的真新增（3c8c9ac8 等）一并说成假的。
  #    -1 现在只在「上一轮该端为空且未经 BigQuery 印证」时出现（见快照写入处 mcp_ok）。
  _abst=""
  if [ "${NEW_IOS:-0}" = "-1" ]; then _abst="iOS"; NEW_IOS=0; REGR_IOS=0; fi
  if [ "${NEW_AND:-0}" = "-1" ]; then
    if [ -n "$_abst" ]; then _abst="iOS 与 Android"; else _abst="Android"; fi
    NEW_AND=0; REGR_AND=0
  fi
  [ -n "$_abst" ] && add_alert "ℹ️ ${_abst} 本轮不分列 MCP 口径的新增/回归：上一轮该端 MCP 列表为空、且 BigQuery 印证不了是真的没有（可能是那轮取数失败）——「本轮 issue 变化」一行走 BigQuery 基准，不受影响"
  if [ "$MCP_LIFECYCLE_OK" != 1 ]; then
    # ⛔ 基准未建立时**不得分列**：此时「不在基准里」对所有 issue 都成立，分列出来的
    #    「新增」是伪判定。按 L2 同一套做法，本轮只报合计并说明分不了（1789add 那条原则：
    #    判定对象要看「答不答得了」）。下一轮起基准就有了。
    # ⛔ 不用 `set -- $_p` 这类循环：那会覆盖脚本自身的位置参数。两行写清楚更便宜。
    _TOT_IOS=$(( ${NEW_IOS:-0} + ${REGR_IOS:-0} )); _TOT_AND=$(( ${NEW_AND:-0} + ${REGR_AND:-0} ))
    [ "$_TOT_IOS" -gt 0 ] 2>/dev/null \
      && add_alert "🔴 iOS 新出现 ${_TOT_IOS} 个 issue（全版本口径 · ⚠️ 本轮建立基准，未区分新增与回归）"
    [ "$_TOT_AND" -gt 0 ] 2>/dev/null \
      && add_alert "🔴 Android 新出现 ${_TOT_AND} 个 issue（全版本口径 · ⚠️ 本轮建立基准，未区分新增与回归）"
  else
    [ "${NEW_IOS:-0}"  -gt 0 ] 2>/dev/null && add_alert "🔴 iOS 新增 ${NEW_IOS} 个 issue（全版本口径）"
    [ "${REGR_IOS:-0}" -gt 0 ] 2>/dev/null && add_alert "🔁 iOS 回归 ${REGR_IOS} 个 issue（全版本口径 · 曾消失又重现，修复可能失效）"
    [ "${NEW_AND:-0}"  -gt 0 ] 2>/dev/null && add_alert "🔴 Android 新增 ${NEW_AND} 个 issue（全版本口径）"
    [ "${REGR_AND:-0}" -gt 0 ] 2>/dev/null && add_alert "🔁 Android 回归 ${REGR_AND} 个 issue（全版本口径 · 曾消失又重现，修复可能失效）"
  fi
fi
# 代码已修但未发版：最容易被遗忘的状态，必须顶到卡片上。
# ⛔ 原为「只统计 iOS：Android 无 issue ID 约定，fix_commit 恒 null」——**已订正的过期结论**
#    （2026-09-05 在生产机业务仓复核：Android 近 90 天 4 条带 issue id 的修复提交）。
# ⚠️ 双端都统计是安全的：**非 null 在两端都无歧义**（提交信息里确实引用了这个 issue），
#    有歧义的是 null——而 null 本来就不进这个计数。渲染侧对 null 的两端差异另有处理。
if [ "$MCP_OK" = 1 ]; then
  # ⛔ **不再信模型的 fix_commit**（2026-09-11 订正）。L1 的 prompt 让模型用
  #    `git log --grep="完整id"` 反查，那只认 **32 位**写法；而团队实际还在用
  #    `Crashlytics <8位>`（Android a4a7ce99）这种形式——于是「代码已修但未发版」常年为 0。
  #    改走确定性反扫（纯 git、不调模型、不走网络），与 L2 台账同一个数据源。
  # ⛔ **并且必须按 issue 的开关状态过滤**（失效模式 R4）：反扫的输入是事实层缓存，
  #    而缓存「永久保留不清理」——2026-09-11 实测 24 条里 14 条已 CLOSED，
  #    其中 6 条被报成「已修待验」。状态由 fetch-issue-states.py 逐个取回（纯确定性，不经模型）。
  # ⚠️ 状态同步失败时**保持缓存里的原值**，⛔ 不把未知当成 CLOSED——那会让 issue 凭空消失。
  if [ -f "$ROOT/bin/fetch-issue-states.py" ]; then
    # 明细表要标开关状态，而它渲染的 issue 未必都在事实层里——事实层由 L2 周报写入，
    # 周中新出现的 issue 一条没有（2026-09-22 实测：当天事件量最大的两条都不在缓存里）。
    # ⚠️ 平台键在这里必须换成 ios/android，⛔ 不是 L1 内部用的 ios/and（失效模式 F43）。
    _st_ids="$CRASH_DIR/issue-state-ids.tsv"
    : > "$_st_ids"
    for _st_f in "$TMP"/issues-*.json; do
      [ -s "$_st_f" ] || continue
      _st_b="${_st_f##*/issues-}"; _st_p="${_st_b%%-*}"
      [ "$_st_p" = and ] && _st_p=android
      jq -r --arg p "$_st_p" '.[]? | select(.issue_id) | "\($p)\t\(.issue_id)"' "$_st_f" 2>/dev/null >> "$_st_ids" || true
    done
    sort -u "$_st_ids" -o "$_st_ids" 2>/dev/null || true
    python3 "$ROOT/bin/fetch-issue-states.py" "$STATE" \
      --extra-ids "$_st_ids" --emit-map "$CRASH_DIR/issue-states.json" >&2 \
      || echo "  ⚠️ issue 状态同步失败，沿用缓存里的既有 state" >&2
  fi
  FIXMAP_L1="$CRASH_DIR/fixmap.json"
  # 发版判定要看 Android 的 main / V* tag，而 L1 原本从不 fetch（只有 L2 周一 fetch）——
  # 周二合进 main 的修复，日报会连报 6 天「未发版」（change crash-fix-release-status，design D5）。
  # 照抄 L2 同一条命令：只 fetch，⛔ 不 checkout / reset（REPOS_ROOT 可能是有人正在用的工作仓库）。
  # ⚠️ 失败不中断日报，但判定基于旧 refs，必须在卡片上说出来。
  REPOS_SYNCED=1
  for _fr_r in dino-english-ios dino-english-android; do
    run_with_timeout 120 repo_fetch "$REPOS_ROOT/$_fr_r" >/dev/null 2>&1 \
      || { REPOS_SYNCED=0; echo "  ⚠️ ${_fr_r} fetch 失败，发版判定基于上次同步的提交与标签" >&2; }
  done
  FIXED_PENDING=0
  if [ -x "$ROOT/bin/scan-fix-commits.sh" ] \
     && "$ROOT/bin/scan-fix-commits.sh" "$STATE" "$REPOS_ROOT/dino-english-ios" \
        "$REPOS_ROOT/dino-english-android" "${CRASH_REPORT_FIX_SCAN_DAYS:-90}" \
        > "$CRASH_DIR/fixmap-scan.json" 2>"$CRASH_DIR/fixmap-scan.log"; then
    _frs_rc=0
    # ⚠️ AUDIT_FILE / RUN_ID 只对这个子进程传：L1 不全局 export 它们（L2 export 了），
    #    不传则子脚本的 bq 调用不进 L1 审计时间线（tasks 4.4）；全局 export 会改变其他子进程的行为。
    AUDIT_FILE="$AUDIT_FILE" RUN_ID="$RUN_ID" CRASH_REPORT_REPOS_SYNCED="$REPOS_SYNCED" \
      "$ROOT/bin/fix-release-status.sh" \
      "$CRASH_DIR/fixmap-scan.json" "$FIXMAP_L1" || _frs_rc=$?
    if ! fix_release_ok "$_frs_rc" "$FIXMAP_L1"; then   # rc=2 也可能是 bash 语法错，见 lib/repo.sh
      jq '.mapped |= map_values(. + {release_check: "unavailable"})' "$CRASH_DIR/fixmap-scan.json" > "$FIXMAP_L1"
    fi
    # 只数「已修未发版 且 发版判定可得 且 当前仍 OPEN」的。
    # ⛔ 原判据是「已修待验」（提交后无新事件）——它包含**已发版且生效**的修复，把好消息报成了告警
    #    （spec crash-perf-daily-weekly-report「已修未发版」场景早已写明「含修复的版本尚未上线」）。
    # ⛔ 判定不可得的不计：那是只比时间的回退值，正是本 change 要消除的错（design D6）。
    # ⚠️ 缓存里没有 state 字段的（同步失败/首轮）按**保守**处理：不计入——宁可少报，也不要让人去处理已经关掉的问题。
    while IFS= read -r _fp_id; do
      [ -n "$_fp_id" ] || continue
      _fp_state="$(jq -r '.state // ""' "$STATE/issues/$_fp_id.json" 2>/dev/null || true)"
      if [ "$_fp_state" = "OPEN" ]; then FIXED_PENDING=$((FIXED_PENDING + 1)); fi
    done < <(jq -r '(.mapped // {}) | to_entries[]
                    | select(.value.status == "已修未发版" and .value.release_check == "ok") | .key' "$FIXMAP_L1" 2>/dev/null || true)
    _fr_un="$(jq '[(.mapped // {})[] | select(.release_check != "ok")] | length' "$FIXMAP_L1" 2>/dev/null || echo 0)"
    if [ "${_fr_un:-0}" -gt 0 ] 2>/dev/null; then
      FIX_RELEASE_NOTE="⚠️ 修复发版判定不可得（${_fr_un} 条），本轮「🛠️ 已修未发版」未计入这些条目"
    elif [ "$REPOS_SYNCED" = 0 ]; then
      FIX_RELEASE_NOTE="⚠️ 业务仓库未同步，修复发版判定基于上次同步的提交与标签，可能滞后"
    fi
  else
    # ⛔ 原先回落到模型给的 fix_commit 计数——那正是「找到修复提交就报未发版」，不判发版。
    #    反扫失败时宁可不报，并在卡片上说出来（spec「发版判定不可得」场景）。
    echo "  ⚠️ 修复状态反扫失败，本轮不判「已修未发版」（详见 fixmap-scan.log）" >&2
    FIX_RELEASE_NOTE="⚠️ 修复状态反扫失败，本轮未判定「🛠️ 已修未发版」"
  fi

  # ⛔ 「代码已修但未发版」不再进 🔴 摘要行（change crash-report-attention-tiers）：它在 🔧 修复进度里**逐条列 id**（2026-12-21 前是 ⏳ 档）。
  #    原来只给一个计数——2026-10-11 本周第一的崩溃 8bc4b97e 就在这 7 个里，卡片上却没有它的名字。
  :
fi
# 开关状态映射：**缓存态打底**（同步整个失败时仍可用），本轮补查结果覆盖/补充。
# ⛔ 顺序不可颠倒：emit-map 只含本轮成功取到的，拿它当全集会把同步失败的那几条
#    从「已关闭」打回「未取到」——那是把已有信息丢掉。
ISSUE_STATES_JSON="$(jq -sc 'map(select(.id != null and .state != null) | {key: .id, value: .state}) | from_entries' \
  "$STATE"/issues/*.json 2>/dev/null || echo '{}')"
if [ -s "$CRASH_DIR/issue-states.json" ]; then
  ISSUE_STATES_JSON="$(jq -cn --argjson a "$ISSUE_STATES_JSON" \
    --slurpfile b "$CRASH_DIR/issue-states.json" '$a * ($b[0] // {})' 2>/dev/null \
    || printf '%s' "$ISSUE_STATES_JSON")"
fi
add_alert "$(red_line "崩溃率" "$IOS_RATE_PCT" "$AND_RATE_PCT" "$CRASH_RATE_RED" "$CRASH_RATE_YELLOW" "%")"
add_alert "$(red_line "慢帧" "$IOS_SLOW_V1" "$AND_SLOW_V1" "$SLOW_FRAME_RED" "$SLOW_FRAME_YELLOW" "%")"
add_alert "$(red_line "冻结率" "$IOS_FROZEN_V1" "$AND_FROZEN_V1" "$FROZEN_RED" "$FROZEN_YELLOW" "%")"
add_alert "$(red_line "启动 P95" "$IOS_P95_V1" "$AND_P95_V1" "$START_P95_RED" "$START_P95_YELLOW" "ms")"
add_alert "$(red_line "接口错误率" "$IOS_NETERR_V1" "$AND_NETERR_V1" "$NET_ERR_RED" "$NET_ERR_YELLOW" "%")"
add_alert "$(red_line_one "ANR 率" Android "${AND_ALERT_VER:-—}" "$AND_ANR_RATE" "$ANR_RATE_RED" "$ANR_RATE_YELLOW" "%")"

# ⛔ 回退必须可见：换了判定对象却不说，比漏报更难排查——数字对得上、版本对不上。
# 读者看到的是「最新版是 1.5.4，为什么在报 1.5.3」，必须当场解释。
# ⛔ 原因**逐端照抄各自的判定结果**，不再写死「会话数不足」——回退现在有两种触发条件
#    （样本量撑不起阈值 / 该版本无性能数据），写死一种会把另一种说成假原因（2026-09-04 同源）。
_fb=""
[ "$IOS_ALERT_FALLBACK" = 1 ] && _fb="iOS ${IOS_ALERT_VER}（${IOS_ALERT_WHY}）"
[ "$AND_ALERT_FALLBACK" = 1 ] && _fb="${_fb:+$_fb · }Android ${AND_ALERT_VER}（${AND_ALERT_WHY}）"
[ -n "$_fb" ] && add_alert "ℹ️ 告警判定对象：${_fb}——最新版答不了这个问题，故改判会话量最大的版本（表格仍按最新版分列，一列不少）"
# 内部构建标注（2026-09-17）。⛔ **只标不过滤**：Android 上架首日 4~7 台设备与内部包重叠，
# 任何过滤都会让新版上架第一天整列消失——而那恰恰是最该盯的一天。
add_alert "$(internal_note)"

# ⚠️ 排在最后加：摘要按加入顺序渲染，🔴 崩溃/性能必须在前——流水线自身的降级不该压过线上问题。
# add_alert 对空串是 no-op，断言通过时这行不产生任何输出。
add_alert "$MCP_EMPTY_MSG"
add_alert "$FACT_CACHE_MSG"

# ── 三档分档（change crash-report-attention-tiers，design D1）──────────────────
# 🚨 开发要修 / 已修未发版（内部档名 release，由 🔧 修复进度逐条列出）/ 👀 今天不用动。判定全部确定性、不调模型（spec：日报分档为确定性规则）。
# 报告版本集 = 最新 N 版 ∪ 告警判定版本。⛔ 不含「性能兜底」列——那是旧版本，只为性能段而来。
tier_versions() { # $1=plat键 → 一行一个版本（新→旧）
  if [ "$1" = ios ]; then printf '%s\n%s\n' "$IOS_NEWEST" "$IOS_ALERT_VER"
  else printf '%s\n%s\n' "$AND_NEWEST" "$AND_ALERT_VER"; fi | tr ' ' '\n' | grep -v '^$' | sort -rV -u || true
}
# issue 输入：报告版本集内有 FATAL 事件的 issue，台数跨版本相加（同一台设备升级前后各崩一次会计两次——上界，
# 判阈值时偏严是安全方向）；by_ver 逐版写明，读者能看到台数从哪来。
TIER_ISS_IN="$( {
  for _tp in ios:ios and:android; do
    for _tv in $(tier_versions "${_tp%%:*}"); do
      _tf="$TMP/issues-${_tp%%:*}-$_tv.json"
      [ -s "$_tf" ] || continue
      jq -c --arg p "${_tp#*:}" --arg v "$_tv" \
        '.[]? | select(.issue_id) | {plat:$p, id:.issue_id, title:(.title // ""), v:$v, u:((.users // 0) | tonumber)}' "$_tf" 2>/dev/null || true
    done
  done
} | jq -cs 'group_by(.id) | map({plat:.[0].plat, id:.[0].id,
      title:([.[].title | select(. != "")][0] // ""), users:(map(.u) | add),
      by_ver:(map("\(.v) \(.u) 台") | join(" · "))})' 2>/dev/null || echo '[]')"
# 生命周期复用 life_tag()（⛔ 不在 jq 里另写一份：两份判据会漂）
_tier_life='{}'
while IFS= read -r _tid; do
  [ -n "$_tid" ] || continue
  _tier_life="$(printf '%s' "$_tier_life" | jq -c --arg i "$_tid" --arg l "$(life_tag "$_tid")" '. + {($i): $l}')"
done < <(printf '%s' "$TIER_ISS_IN" | jq -r '.[].id' 2>/dev/null || true)
TIER_ISS_IN="$(printf '%s' "$TIER_ISS_IN" | jq -c --argjson l "$_tier_life" 'map(. + {life:($l[.id] // "")})')"
# 已验证（change crash-report-issue-tally，用户 2026-12-21「日报周报同一骨架」）：与周报同一函数（lib/common.sh），
# 读 $STATE/runs 历史，⛔ 不新增 BigQuery 查询。只加 verified 字段，status 不动——分档与告警照旧按四态。
VERIFY_STATE=failed; VERIFY_FIRST=""
if [ -n "${FIXMAP_L1:-}" ] && [ -s "${FIXMAP_L1:-/dev/null}" ]; then fix_verify_apply "$FIXMAP_L1" "$DAY"; fi
# fixmap 不可用（MCP 失败 / 反扫失败）时传 {}：此时修复状态不参与判档，🔧 修复进度写明反扫失败
_tier_fm='{}'
[ -n "${FIXMAP_L1:-}" ] && [ -s "${FIXMAP_L1:-/dev/null}" ] && _tier_fm="$(jq -c '.' "$FIXMAP_L1" 2>/dev/null || echo '{}')"
TIERS_JSON="$(tier_classify "$TIER_ISS_IN" "$_tier_fm" "$ISSUE_STATES_JSON" "$TIER_NEW_MIN" "$TIER_LONG_MIN" 2>/dev/null || echo '[]')"
[ -n "$TIERS_JSON" ] || TIERS_JSON='[]'

# ── 问题盘点（change crash-report-issue-tally，用户 2026-12-21 定）──────────────
# 总数 = 报告版本集近 CRASH_DAYS 天有 FATAL 事件的 issue（= TIER_ISS_IN，⛔ 不含 ⏳ 补齐的无事件条目）；
# 已修 / 待修 / 复发按 fixmap 分桶，复发 = 修复上线后新包仍崩。判定在 core/tier.sh issue_tally，⛔ 不在这里另判。
# 年龄读 L2 维护的生命周期基准 issue-seen.json（只读）。⛔ 不新增 BigQuery 查询。
TALLY_AGE_DAYS=30   # 待修年龄门槛：首次纳入距今 ≥ 此天数的待修 issue 单独点名
# 取数截断：某版本的 issue 行数达到 SQL 的 LIMIT（与取数同一个 ${ISSUE_LIMIT:-20}）→ 该端总数只是下限，表里写「≥」。
_tally_cap="$(trap - ERR; for _tp in ios:ios and:android; do
    for _tv in $(tier_versions "${_tp%%:*}"); do
      _tf="$TMP/issues-${_tp%%:*}-$_tv.json"
      [ -s "$_tf" ] || continue
      jq -r --arg p "${_tp#*:}" --argjson l "${ISSUE_LIMIT:-20}" 'if (length >= $l) then $p else empty end' "$_tf" 2>/dev/null || true
    done
  done | jq -Rcs 'split("\n") | map(select(. != "")) | unique' 2>/dev/null)" || _tally_cap=""
[ -n "$_tally_cap" ] || _tally_cap='[]'
DAILY_TALLY="$(trap - ERR; issue_tally "$TIER_ISS_IN" "$_tier_fm" "$ISSUE_STATES_JSON" \
  "$(jq -c . "$STATE/issue-seen.json" 2>/dev/null || echo '{}')" "$DAY" "$TALLY_AGE_DAYS" "$_tally_cap" 2>/dev/null)" || DAILY_TALLY=""
TALLY_SCOPE="iOS $(tier_versions ios | tr '\n' '/' | sed 's#/$##') · Android $(tier_versions and | tr '\n' '/' | sed 's#/$##') · 近 ${CRASH_DAYS} 天有 FATAL 事件的 issue"
TALLY_MD=""
if [ -n "$DAILY_TALLY" ]; then
  TALLY_MD="$(trap - ERR; tally_md "$DAILY_TALLY" "$TALLY_SCOPE" "$TALLY_AGE_DAYS" 1 "$VERIFY_STATE" 2>/dev/null)" || TALLY_MD=""
fi
# ⛔ 算不出来要明说，不能整块消失——消失会被读成「没有问题」
[ -n "$TALLY_MD" ] || TALLY_MD="**📋 问题盘点**　⚠️ 本轮计算失败（不是「没有问题」）"
TALLY_PLAIN="$(printf '%s\n' "$TALLY_MD" | sed -e "s|<font color='grey'>||g" -e 's|</font>||g')"
# 🔧 修复进度（与周报同一段：core fix_progress_md）。fixmap 不可用时整块写明原因，⛔ 不显示成「没有修复」。
FIX_PROGRESS='[]'; FIX_BLOCK=""
if [ "$_tier_fm" != '{}' ]; then
  FIX_PROGRESS="$(trap - ERR; fix_progress_build "$FIXMAP_L1" "$ISSUE_STATES_JSON" 2>/dev/null)" || FIX_PROGRESS=""
  if [ -n "$FIX_PROGRESS" ]; then
    FIX_BLOCK="$(trap - ERR; fix_progress_md "$FIX_PROGRESS" "$VERIFY_STATE" "$VERIFY_FIRST" "$FIX_VERIFY_DAYS" \
      "近 ${CRASH_REPORT_FIX_SCAN_DAYS:-90} 天有修复提交的 issue（含 ANR，不限本期）" \
      "$(jq -c '.platform_unavailable // []' "$FIXMAP_L1" 2>/dev/null || echo '[]')" 2>/dev/null)" || FIX_BLOCK=""
  fi
fi
if [ -z "$FIX_BLOCK" ]; then
  if [ "$_tier_fm" != '{}' ]; then _fb_why="⚠️ 修复进度本轮计算失败"
  else
    case "${FIX_RELEASE_NOTE:-}" in
      *反扫失败*) _fb_why="$FIX_RELEASE_NOTE" ;;
      *)          _fb_why="⚠️ 修复状态反扫本轮没有执行" ;;
    esac
  fi
  FIX_BLOCK="$(jq -cn --arg w "${_fb_why}（不是「没有修复」）" '{scope:"", lines:[{t:$w, k:"warn"}], prows:[], ptable:"", vlist:[], vopen:"", n_pend:0, n_recur:0}')"
fi
FIX_BLOCK_PLAIN="$(printf '%s' "$FIX_BLOCK" | jq -r '"**🔧 修复进度**" + (if .scope != "" then "　" + .scope else "" end) + "\n"
  + ([.lines[].t] | join("\n")) + (if .vopen != "" then "\n" + .vopen else "" end)
  + (if .ptable != "" then "\n\n" + .ptable else "" end)')"
FIX_N_PEND="$(printf '%s' "$FIX_BLOCK" | jq -r '.pend_tag // "\(.n_pend // 0)"')"   # 标签文本：反扫两端不可用时是「—」
FIX_N_PEND_NUM="$(printf '%s' "$FIX_BLOCK" | jq '.n_pend // 0')"
echo "  问题盘点：$(trap - ERR; printf '%s' "$DAILY_TALLY" | jq -r '[("ios","android") as $k | "\($k) \(.[$k].total)/\(.[$k].fixed)/\(.[$k].todo)/\(.[$k].recur)"] | join(" · ")' 2>/dev/null || echo 计算失败)（总数/已修/待修/复发）"

# 指标级紧急项（design D1 ④⑤）：{plat, title, tag, why}
TIER_METRIC='[]'
_tier_metric_add() { # $1=plat(ios|android) $2=标题 $3=标签 $4=理由
  TIER_METRIC="$(printf '%s' "$TIER_METRIC" | jq -c --arg p "$1" --arg t "$2" --arg g "$3" --arg w "$4" '. + [{plat:$p, title:$t, tag:$g, why:$w}]')"
}
# ④ 判定版本崩溃率 / ANR 率红档（与摘要行同一判据；crash-free 不单列——被崩溃率覆盖，口径文档有记录）
[ "$(traffic_light "$IOS_RATE_PCT" "$CRASH_RATE_RED" "$CRASH_RATE_YELLOW")" = red ] \
  && _tier_metric_add ios "iOS ${IOS_ALERT_VER} 崩溃率 ${IOS_RATE_PCT}%" "崩溃率超标" "超红线 ${CRASH_RATE_RED}%（近 ${CRASH_DAYS} 天）"
[ "$(traffic_light "$AND_RATE_PCT" "$CRASH_RATE_RED" "$CRASH_RATE_YELLOW")" = red ] \
  && _tier_metric_add android "Android ${AND_ALERT_VER} 崩溃率 ${AND_RATE_PCT}%" "崩溃率超标" "超红线 ${CRASH_RATE_RED}%（近 ${CRASH_DAYS} 天）"
[ "$(traffic_light "$AND_ANR_RATE" "$ANR_RATE_RED" "$ANR_RATE_YELLOW")" = red ] \
  && _tier_metric_add android "Android ${AND_ALERT_VER} ANR 率 ${AND_ANR_RATE}%" "ANR 超标" "超红线 ${ANR_RATE_RED}%（近 ${CRASH_DAYS} 天 · ⛔ 与 Play 口径不同）"
# ⑤ 性能版本退化：判定版本 vs 报告列里比它旧的最近一版。⛔ 慢性超标不进这里（见 PERF_REGRESS_PCT 注释）。
prev_ver_of() { # $1=plat键 $2=版本 → 列集合里比它旧的最近一版（无则空）
  local cols; [ "$1" = ios ] && cols="$IOS_COLS" || cols="$AND_COLS"
  printf '%s\n' $cols | grep -v '^$' | sort -rV -u | awk -v v="$2" 'f{print; exit} $0==v{f=1}' || true
}
# 可比的上一版：除了「列集合里比它旧的最近一版」，**两版的日会话数都要 ≥ SAMPLE_SESSION_MIN**（与告警判定对象的
# 小样本回退同一门槛）——否则不比，返回空。
# ⛔ 2026-10-12 生产首轮实证：Android 1.8.1 正在退场（日会话 30，1.8.2 为 804），慢帧 30.1%（前一窗口 46%）、
#    接口错误率 0.4%（2814 请求里 13 个错误），被拿去比出两条「性能退化」进了 🚨——都是误报。
#    帧数闸门（PERF_FRAMES_SAMPLE_MIN）挡不住：991 帧早过了 20，问题不是帧少，是**剩下的那批用户不代表大盘**。
cmp_prev_ver_of() { # $1=plat键 $2=版本 → 可比的上一版（无则空）
  local pv s1 s2
  pv="$(prev_ver_of "$1" "$2")"; [ -n "$pv" ] || { printf ''; return 0; }
  s1="$(mv_ "$1" "$2" adopt.sessions)"; s2="$(mv_ "$1" "$pv" adopt.sessions)"
  if [ "${s1:-0}" -ge "$SAMPLE_SESSION_MIN" ] 2>/dev/null && [ "${s2:-0}" -ge "$SAMPLE_SESSION_MIN" ] 2>/dev/null; then
    printf '%s' "$pv"
  fi
  return 0
}
_tier_regress() { # $1=plat键 $2=平台名 $3=判定版本
  local pv c p n1 n2 lbl w="perfw.${PERF_REGRESS_DAYS}"   # ⛔ 不用 perf.*：那是 7 天的判灯窗口
  [ -n "$3" ] || return 0
  pv="$(cmp_prev_ver_of "$1" "$3")"; [ -n "$pv" ] || return 0
  # 启动 P95：两版样本都过 P95 闸门才比（P95 在 n<20 时退化成最大值）
  n1="$(mv_ "$1" "$3" "$w.start_samples")"; n2="$(mv_ "$1" "$pv" "$w.start_samples")"
  if [ "${n1:-0}" -ge "$PERF_P95_SAMPLE_MIN" ] 2>/dev/null && [ "${n2:-0}" -ge "$PERF_P95_SAMPLE_MIN" ] 2>/dev/null; then
    c="$(mv_ "$1" "$3" "$w.p95")"; p="$(mv_ "$1" "$pv" "$w.p95")"
    [ -n "$(perf_regressed "$c" "$p" "$START_P95_YELLOW" "$PERF_REGRESS_PCT")" ] \
      && _tier_metric_add "$([ "$1" = ios ] && echo ios || echo android)" "$2 $3 启动 P95 ${c}ms" "性能退化" "近 ${PERF_REGRESS_DAYS} 天比上一版 ${pv}（${p}ms）慢 $(awk -v c="$c" -v p="$p" 'BEGIN{printf "%.0f", (c-p)/p*100}')%"
  fi
  # 慢帧 / 冻结：平台整体值在采集时已过样本闸门（不足则为空，perf_regressed 不判）
  for lbl in "slow_all:慢帧:$SLOW_FRAME_YELLOW" "frozen_all:冻结率:$FROZEN_YELLOW" "net_err:接口错误率:$NET_ERR_YELLOW"; do
    c="$(mv_ "$1" "$3" "$w.${lbl%%:*}")"; p="$(mv_ "$1" "$pv" "$w.${lbl%%:*}")"
    [ -n "$(perf_regressed "$c" "$p" "${lbl##*:}" "$PERF_REGRESS_PCT")" ] || continue
    _tier_metric_add "$([ "$1" = ios ] && echo ios || echo android)" "$2 $3 $(printf '%s' "$lbl" | cut -d: -f2) ${c}%" "性能退化" "近 ${PERF_REGRESS_DAYS} 天，上一版 $pv 为 ${p}%"
  done
  return 0
}
# ── 健康度的三个时间窗 + 退化比较的 3 天值（change crash-card-health-windows）────────
# 结果并进各版本的 m-*.json：.crashw / .perfw 以窗口天数为键，mv_ 直接按路径取（perfw.3.p95）。
# ⛔ 判灯窗口（崩溃 CRASH_DAYS、性能 PERF_DAYS）的值照抄 .crash / .perf，不重算——同一个数只能有一个来源。
# ⛔ 取不到就没有那个键，渲染写「没取到」；不写 0，不中断跑批。
health_merge() { # $1=plat $2=版本 $3=jq 程序 $4=数据 JSON → 就地并进 m-*.json；数据坏了就不动
  local f="$TMP/m-$1-$2.json" out=""
  [ -s "$f" ] || return 0
  out="$(trap - ERR; jq -c --argjson d "$4" --arg cd "$CRASH_DAYS" --arg pd "$PERF_DAYS" --argjson fmin "$PERF_FRAMES_SAMPLE_MIN" "$3" "$f" 2>/dev/null)" || out=""
  if [ -n "$out" ]; then printf '%s\n' "$out" > "$f"; fi
  return 0
}
perf_windows_fetch() { # $1=plat $2=版本 $3=perf表 $4=窗口天数清单（逗号分隔，⚠️ 升序：最后一个最长）
  local rows="" rc=0 t0=$SECONDS from
  [ -n "$2" ] && [ -n "$3" ] && [ -n "$PERF_LCD" ] || return 0
  from="$(day_shift "$PERF_LCD" "-$((${4##*,} - 1))")"
  rows="$(trap - ERR; bqq json "$(q_render perf-windows.sql TABLE="$3" WINS="$4" LCD_START="$from" LCD_END="$PERF_LCD" VERSIONS="$(vlist "$2")")")" || rc=$?
  audit query perf_windows "$(jq -cn --arg tbl "$3" --arg wins "$4" --arg from "$from" --arg to "$PERF_LCD" --arg ver "$2" \
    --argjson secs "$((SECONDS - t0))" --argjson rc "$rc" \
    '{fn:"perf_windows",sql:"perf-windows.sql",table:$tbl,wins:$wins,from:$from,to:$to,version:$ver,secs:$secs,rc:$rc}')"
  # 小数位与样本闸门同 collect_window：慢帧 / 接口错误 1 位，冻结保留 2 位；SCREEN_TRACE 不够就不给慢帧 / 冻结
  health_merge "$1" "$2" '
    def s(f): if . == null then "" else (tonumber | f | tostring) end;
    .perf as $p | .perfw = ([ $d[]? | (.frames_n | tonumber) as $fn | {key:.win, value:{
        start_samples:(.start_n | s(.)), p95:(.p95_ms | s(round)), frames_n:(.frames_n | s(.)),
        slow_all:(if $fn < $fmin then "" else (.slow_pct | s(. * 10 | round / 10)) end),
        frozen_all:(if $fn < $fmin then "" else (.frozen_pct | s(.)) end),
        net_err:(.net_err_pct | s(. * 10 | round / 10))}} ] | from_entries)
    | .perfw[$pd] = ($p | {start_samples, p95, frames_n, slow_all, frozen_all, net_err})
    # 30 天的样本数和判灯窗口一样多 = 同一批数据，P95 沿用判灯窗口的（APPROX_QUANTILES 重算会差几毫秒）
    | if .perfw["30"] != null and .perfw["30"].start_samples == $p.start_samples then .perfw["30"].p95 = $p.p95 else . end' "${rows:-[]}"
}
crash_windows_fetch() { # $1=plat $2=版本 $3=crash表 $4=sess表
  local d rate et="" cev sess cs anr bad cf acc='{}' csv7="" csv30=""
  [ -n "$2" ] && [ -n "$3" ] && [ -n "$4" ] || return 0
  for d in 1 30; do
    # 崩溃表是空的或没查到：分子恒为 0，会算出 100%，所以一个窗口都不算
    [ "$(mv_ "$1" "$2" crash.state)" = ok ] || break
    rate="$(qc crash-rate.sql "$3" "$4" "$d" "$2")" || rate=""
    IFS=$'\t' read -r cev sess cs <<< "$(printf '%s' "${rate:-[]}" | jq -r '.[0] // {} | [.crash_events // "-", .sessions // "-", .crash_sessions // "-"] | @tsv' 2>/dev/null || true)"
    [ "${sess:--}" != "-" ] || continue
    anr=""
    if [ "$1" = and ]; then
      et="$(qc crash-error-types.sql "$3" "" "$d" "$2")" || et=""
      anr="$(printf '%s' "${et:-[]}" | jq -r '.[0].anr_events // empty' 2>/dev/null || true)"
    fi
    bad="$(rate_pct "$cs" "$sess")"; cf=""
    if [ -n "$bad" ]; then cf="$(awk -v b="$bad" 'BEGIN{printf "%.2f", 100 - b}')"; fi
    acc="$(printf '%s' "$acc" | jq -c --arg d "$d" --arg cf "$cf" --arg bad "$bad" --arg rp "$(rate_pct "$cev" "$sess")" --arg ar "$(rate_pct "$anr" "$sess")" --arg s "$sess" \
      '. + {($d): {crash_free_pct:$cf, crash_free_bad:$bad, rate_pct:$rp, anr_rate_pct:$ar, sessions:$s}}')"
  done
  csv7="$(resolve_versions "$4" "$CRASH_DAYS")"; csv30="$(resolve_versions "$4" 30)"
  health_merge "$1" "$2" '
    . as $m | .crashw = $d.w
    | .crashw[$cd] = if $m.crash.state != "ok" then {} else {crash_free_pct:$m.crash.crash_free_pct, crash_free_bad:$m.crash.crash_free_bad, rate_pct:$m.crash.rate_pct,
                      anr_rate_pct:$m.errtype.anr_rate_pct, sessions:$m.crash.sessions} end
    | .crashw["1"].devices = $m.adopt.devices | .crashw[$cd].devices = $d.d7 | .crashw["30"].devices = $d.d30' \
    "$(jq -cn --argjson w "$acc" --arg d7 "$(ver_field "$csv7" "$2" 3)" --arg d30 "$(ver_field "$csv30" "$2" 3)" '{w:$w, d7:$d7, d30:$d30}')"
}
step "健康度的三个时间窗（24 小时 / ${CRASH_DAYS} 天 / 30 天）与版本退化比较（${PERF_REGRESS_DAYS} 天）"
HEALTH_CF_ALL='{}'   # 全版本会话 crash-free：{"ios":{"1":"99.91","7":…,"30":…},"and":{…}}，没取到是空串
for _hp in ios and; do
  if [ "$_hp" = ios ]; then _hv="$IOS_ALERT_VER"; _hpt="$IOS_PERF_TBL"; _hct="$IOS_CRASH_TBL"; _hst="$SESS_IOS"; _h7="${IOS_CF_ALL:-}"
  else _hv="$AND_ALERT_VER"; _hpt="$AND_PERF_TBL"; _hct="$AND_CRASH_TBL"; _hst="$SESS_AND"; _h7="${AND_CF_ALL:-}"; fi
  perf_windows_fetch "$_hp" "$_hv" "$_hpt" "1,${PERF_REGRESS_DAYS},30"
  perf_windows_fetch "$_hp" "$(cmp_prev_ver_of "$_hp" "$_hv")" "$_hpt" "$PERF_REGRESS_DAYS"
  crash_windows_fetch "$_hp" "$_hv" "$_hct" "$_hst"
  IFS=$'\t' read -r _h1 _ <<< "$(allver_crashfree "$_hct" "$_hst" 1)"
  IFS=$'\t' read -r _h30 _ <<< "$(allver_crashfree "$_hct" "$_hst" 30)"
  HEALTH_CF_ALL="$(printf '%s' "$HEALTH_CF_ALL" | jq -c --arg p "$_hp" --arg cd "$CRASH_DAYS" --arg a "${_h1:-}" --arg b "$_h7" --arg c "${_h30:-}" \
    '. + {($p): ({"1":$a, "30":$c} + {($cd):$b})}')"
done
echo "  全版本会话 crash-free：$(printf '%s' "$HEALTH_CF_ALL" | jq -r --arg cd "$CRASH_DAYS" 'to_entries | map("\(.key) " + ([.value["1", $cd, "30"] | if . == "" then "没取到" else . + "%" end] | join(" / "))) | join(" · ")')"
_tier_regress ios iOS "$IOS_ALERT_VER"
_tier_regress and Android "$AND_ALERT_VER"
IFS=$'\t' read -r TIER_N_URGENT TIER_N_RELEASE TIER_N_WATCH <<< "$(tier_counts "$TIERS_JSON")"
TIER_N_URGENT=$(( ${TIER_N_URGENT:-0} + $(printf '%s' "$TIER_METRIC" | jq 'length') ))
echo "  三档：🚨 ${TIER_N_URGENT} · 🛠️已修未发版 ${TIER_N_RELEASE:-0} · 👀 ${TIER_N_WATCH:-0}"

# ── 技术诊断报错（change crash-tech-diagnostics）─────────────────────────
# 前一完整 MYT 日的 app_diagnostic 签名聚合（2026-12-20 起只取 PostHog；本地 GA4 历史行仍作基线，每个平台 × 版本 × 天取设备多的一边）；只进文档「五、技术诊断报错」与（激增日 / 取数失败时）卡片一行。
# ⛔ 取数失败不得让日报失败（`|| _drc=$?`，不走 fail），也不得冒充「无报错」：DIAG_OK=0 时文档与卡片都写「取数失败」。
# ⛔ 原有崩溃 / 性能 / 放量各段零改动：本节的数据只从这里流向它自己的渲染点。
step "技术诊断报错"
DIAG_DAY="${CRASH_REPORT_DIAG_DAY:-$(TZ=Asia/Kuala_Lumpur date -v-1d +%Y-%m-%d)}"   # 覆盖只供回放测试
DIAG_OK=0; DIAG_EV='[]'; DIAG_SPIKES='[]'
# ⚠️ 当日 + 前 7 天的行写文件、走 stdin 喂核心层：约 0.7 MB，作参数传会撞 ARG_MAX（见 core/diag.sh）
DIAG_ROWS_FILE="$TMP/diag-rows.json"
_drc=0
diag_daily_ensure "$DIAG_DAY" 7 || _drc=$?
# PostHog 当天 0 条诊断事件（心跳，daily-beat.jsonl）、而前 7 天每天都有 = 断数（摄入中断时接口照样回 200 + 空结果），⛔ 不冒充「无报错」（design 决策 8）
if [ "$_drc" -eq 0 ]; then
  _dgap="$(trap - ERR; diag_daily_gaps "$DIAG_DAY" "$DIAG_DAY")" || _drc=$?
  if [ -n "${_dgap:-}" ]; then echo "  ⚠️ 技术诊断：疑似断数（某来源当天 0 条诊断事件而前 7 天每天都有）：${_dgap}"; _drc=3; fi
fi
# 本节版本集 = 日报其他按版本分列的表同一份列集合（最新 N 版 ∪ 性能可得版 ∪ 主力补充列，IOS_COLS / AND_COLS）。
# ⚠️ 只用最新 N 版时，iOS 最新两版常是内部包（11-26：2.2.0 只有 4 个会话；2.1.2 那时只查 GA4，诊断为 0——它改发 PostHog 了），
#    这一节 iOS 整段为空——读者会读成「iOS 无报错」，而用户实际都在主力版 2.1.1 上。
DIAG_VERS="$(trap - ERR; jq -cn --arg i "$IOS_COLS" --arg a "$AND_COLS" \
  '{IOS: [$i | splits("\\s+") | select(. != "")], ANDROID: [$a | splits("\\s+") | select(. != "")]}')" || DIAG_VERS='{}'
DIAG_TOP_N="${CRASH_REPORT_DIAG_TOP_N:-15}"
: > "$TMP/diag-api.csv"; : > "$TMP/diag-flow.csv"
# ⛔ 判定与两张表**在这里一起算完**再定 DIAG_OK：卡片那一行、文档那一节、审计事件三处必须同一个结论
#    （审查 G4：表格渲染曾放在卡片之后，渲染失败时卡片像平稳、文档却写取数失败）。
# ⛔ 每个 `$( )` 内先 `trap - ERR`：errtrace 下子 shell 继承 ERR trap，外层 if / || 接不住（审查 S1）。
if [ "$_drc" -eq 0 ] \
   && diag_daily_rows "$(_diag_day_add "$DIAG_DAY" -7)" "$DIAG_DAY" > "$DIAG_ROWS_FILE" \
   && DIAG_EV="$(trap - ERR; diag_evaluate_days "$DIAG_DAY" "$DIAG_DAILY_MIN" "$DIAG_DAILY_MULT" < "$DIAG_ROWS_FILE")" \
   && DIAG_SPIKES="$(trap - ERR; jq -c '[ .[] | select(.verdict == "spike") ]' <<<"$DIAG_EV")" \
   && diag_daily_table "$DIAG_DAY" api "$DIAG_VERS" "$DIAG_TOP_N" "$DIAG_EV" < "$DIAG_ROWS_FILE" > "$TMP/diag-api.csv" \
   && diag_daily_table "$DIAG_DAY" flow "$DIAG_VERS" "$DIAG_TOP_N" "$DIAG_EV" < "$DIAG_ROWS_FILE" > "$TMP/diag-flow.csv"; then
  DIAG_OK=1
  echo "  技术诊断 ${DIAG_DAY}：签名 $(jq length <<<"$DIAG_EV") 个，日级激增 $(jq length <<<"$DIAG_SPIKES") 个"
else
  DIAG_EV='[]'; DIAG_SPIKES='[]'; : > "$TMP/diag-api.csv"; : > "$TMP/diag-flow.csv"
  echo "  ⚠️ 技术诊断 ${DIAG_DAY} 取数或计算失败（取数 rc=${_drc}），本节降级为「取数失败」"
fi
audit diag "技术诊断报错" "$(jq -cn --arg d "$DIAG_DAY" --argjson ok "$DIAG_OK" --argjson sp "$(jq length <<<"$DIAG_SPIKES")" '{day:$d,ok:($ok==1),spikes:$sp}')"

SUMMARY_MD="$ALERTS"
add_summary() { [ -n "$1" ] && SUMMARY_MD="${SUMMARY_MD:+$SUMMARY_MD
}$1"; return 0; }
# 发版判定的降级说明（change crash-fix-release-status，design D5/D6）：不是线上问题，只进摘要行（黄）
add_summary "${FIX_RELEASE_NOTE:-}"
add_summary "$(yellow_line "崩溃率" "$IOS_RATE_PCT" "$AND_RATE_PCT" "$CRASH_RATE_RED" "$CRASH_RATE_YELLOW" "%")"
add_summary "$(yellow_line "慢帧" "$IOS_SLOW_V1" "$AND_SLOW_V1" "$SLOW_FRAME_RED" "$SLOW_FRAME_YELLOW" "%")"
add_summary "$(yellow_line "冻结率" "$IOS_FROZEN_V1" "$AND_FROZEN_V1" "$FROZEN_RED" "$FROZEN_YELLOW" "%")"
add_summary "$(yellow_line "启动 P95" "$IOS_P95_V1" "$AND_P95_V1" "$START_P95_RED" "$START_P95_YELLOW" "ms")"
add_summary "$(yellow_line "接口错误率" "$IOS_NETERR_V1" "$AND_NETERR_V1" "$NET_ERR_RED" "$NET_ERR_YELLOW" "%")"
add_summary "$(yellow_line_one "ANR 率" Android "${AND_ALERT_VER:-—}" "$AND_ANR_RATE" "$ANR_RATE_RED" "$ANR_RATE_YELLOW" "%")"
# 数据源停更要顶到卡片上，但它不是执行失败——只进摘要行（黄），不进 ALERTS、不发故障卡。
perf_stale_line() {
  local d="" src=""
  if [ -n "$IOS_PERF_STALE" ] && [ -n "$AND_PERF_STALE" ]; then
    d="$IOS_PERF_STALE"; [ "$AND_PERF_STALE" -gt "$d" ] && d="$AND_PERF_STALE"
    src="iOS 截至 $IOS_PERF_MAX · Android 截至 $AND_PERF_MAX"
  elif [ -n "$IOS_PERF_STALE" ]; then d="$IOS_PERF_STALE"; src="iOS 截至 $IOS_PERF_MAX"
  elif [ -n "$AND_PERF_STALE" ]; then d="$AND_PERF_STALE"; src="Android 截至 $AND_PERF_MAX"
  else return 0; fi
  printf '🟡 性能数据已停更 %s 天 · %s — Firebase→BigQuery 导出未产出，非流水线故障' "$d" "$src"
}
add_summary "$(perf_stale_line)"
STATUS_MD="$SUMMARY_MD"; [ -z "$STATUS_MD" ] && STATUS_MD="✅ 无异常"

# 版本注记：函数在 bin/lib/card.sh（L1/L2 共用；⚠️ 函数不跨进程，写在本文件里 L2 看不见）。
# ⚠️ 日报传的是**本报告呈现的版本集**；L2 传主力版本，两者不同是设计如此（design D3）。
VERSION_NOTES_MD="$(version_notes_md "$IOS_COLS" "$AND_COLS")"

# ── 单元格渲染 ────────────────────────────────────────
# 版本列头角标：最新 N 版标「最新」，会话量 top2 标「主力」，两者兼具标「最新·主力」
# 角标只在「最新 N 版」与「会话量 top2」不重合时才有意义——重合时每列都标「最新」纯属噪音。
ver_tag() { # $1=版本 $2=最新版本列表 $3=主力版本列表
  local isnew=0 istop=0
  # 两个集合完全一致 → 不标
  [ "$(printf '%s\n' "$2" | sort)" = "$(printf '%s\n' "$3" | sort)" ] && { printf ''; return 0; }
  grep -qx "$1" <<< "$2" && isnew=1
  grep -qx "$1" <<< "$3" && istop=1
  if [ "$isnew" = 1 ] && [ "$istop" = 1 ]; then printf '最新·主力'
  elif [ "$isnew" = 1 ]; then printf '最新'
  elif [ "$istop" = 1 ]; then printf '主力'
  fi
}
# 小样本提示（版本级，取代原平台级口径）
sample_note() { # $1=plat $2=版本
  local s; s="$(mv_ "$1" "$2" adopt.sessions)"
  [ -n "$s" ] || { printf ''; return 0; }
  if [ "$(awk -v a="$s" -v b="$SAMPLE_SESSION_MIN" 'BEGIN{print (a<b)}')" = "1" ]; then
    # 卡片里只留一个警告符号——「样本小」三个字在窄列里会把整格挤到截断
    [ "$CELL_BREVITY" = 1 ] && printf ' ⚠️' || printf ' ⚠️ 样本小'
  fi
  return 0
}
# 性能样本提示（trace 级）。⛔ 与 sample_note **不是一回事**——那个判会话数，这个判性能样本数。
# 2026-09-16 实测：iOS 1.7.0 当天会话很多、`_app_start` 样本只有 1 个（P50=P95=178ms
# 正是单样本的指纹），会话门槛结构上拦不住（F50）。
# ⛔ **标出来而不是藏起来**：与 MIN_SESSIONS 同源纪律——门槛会把刚放量的新版静默剔除，
#    而「新版只有 1 个样本」本身就是要看见的事。⚠️ 同 slow_worst 附样本量的既有决策 D5。
perf_sample_note() { # $1=样本数（可空）$2=阈值
  [ -n "$1" ] || { printf ''; return 0; }
  if [ "$(awk -v a="$1" -v b="$2" 'BEGIN{print (a<b)}')" = "1" ]; then
    # 卡片窄列只留符号+数字，文档写全（与 sample_note 同规格）
    [ "$CELL_BREVITY" = 1 ] && printf ' ⚠️%s' "$1" || printf ' ⚠️ 样本 %s' "$1"
  fi
  return 0
}
# 版本间对比的样本量守卫（F50 延伸，2026-09-17 生产卡实抓）。
# ⛔ 单元格标了、对比列没标 = 只修了一半：2026-09-17 的卡上 iOS「1505ms ⚠️ 样本 3」与
# 「759ms ⚠️ 样本 2」两格都标了，它们的差却渲染成醒目的红色 `+746ms ↑`，一个警告都没有。
# ⚠️ 一个不带任何限定的 `+746ms ↑` 读者会当成真实劣化，而它是 3 个样本与 2 个样本的差。
# 修法：补 `⚠️ 样本 N`（取两侧较小值）。⛔ 不藏数字——藏起来会把「新版刚放量」一并藏掉
# （MIN_SESSIONS 纪律）。
# ⛔ **订正一处过度声称**（2026-09-17 查产物）：原注释写「不再染红断言变差」，但实测
#    **那个差值从来就不是红的**——文档路径剥掉全部 font 标记（整份 md 零个），而卡片
#    **压根没有对比列**。⇒ 这里退回 `neutral` 在当前两种产物里**没有可观察效果**，
#    保留它只是语义正确（样本不足就不该判好坏），⚠️ 别把它当成修好了什么。
#    ⚠️ 顺带：`delta_cell` 的红绿判定对**所有**调用者都落不到产物上，是另一件事，未处理。
perf_delta_cell() { # $1=plat $2=最新版 $3=上一版 $4=perf 字段 $5=阈值
  local v1 v2 n1 n2 nmin
  v1="$(mv_ "$1" "$2" "$4")"; v2="$(mv_ "$1" "$3" "$4")"
  # ⚠️ 任一侧没值时原样委托——delta_cell 自己会渲染「—」，⛔ 别在「—」后面挂警告
  { [ -n "$v1" ] && [ -n "$v2" ]; } || { delta_cell "$v1" "$v2" ms lower_better; return 0; }
  n1="$(mv_ "$1" "$2" perf.start_samples)"; n2="$(mv_ "$1" "$3" perf.start_samples)"
  nmin="$(awk -v a="${n1:-0}" -v b="${n2:-0}" 'BEGIN{print (a<b)?a:b}')"
  if [ "$(awk -v a="$nmin" -v b="$5" 'BEGIN{print (a<b)}')" = "1" ]; then
    printf '%s%s' "$(delta_cell "$v1" "$v2" ms neutral)" "$(perf_sample_note "$nmin" "$5")"
    return 0
  fi
  delta_cell "$v1" "$v2" ms lower_better
}
cell() { # $1=plat $2=版本 $3=行键
  local st val samp lbl wn wp wscr
  case "$3" in
    anr_brief) [ "$1" = ios ] && st=ok || st="$(mv_ "$1" "$2" crash.state)";;   # iOS 用 perf 数据，状态在分支内自行判定
    crash_free|crash_count|crash_rate|crash_affected|anr_count|anr_rate|nonfatal_count|crash_brief) st="$(mv_ "$1" "$2" crash.state)";;
    sessions) st=ok;;
    *) st="$(mv_ "$1" "$2" perf.state)";;
  esac
  if [ "$st" != "ok" ]; then
    case "$3" in
      crash_free|crash_count|crash_rate|crash_affected|anr_count|anr_rate|nonfatal_count|crash_brief|anr_brief) printf '%s' "$(state_text "$st" "$([ "$1" = ios ] && echo "$IOS_CRASH_MAX" || echo "$AND_CRASH_MAX")")";;
      sessions) printf '—';;
      # ⚠️ 只有性能各行走细分（C 组）；上面崩溃各行仍走原 state_text，判据与文案一字未动
      *) printf '%s' "$(state_text_perf "$st" "$1" "$2" "$([ "$1" = ios ] && echo "$IOS_PERF_MAX" || echo "$AND_PERF_MAX")" "$(mv_ "$1" "$2" adopt.sessions)")";;
    esac
    return 0
  fi
  case "$3" in
    crash_free)     val="$(mv_ "$1" "$2" crash.crash_free_pct)"
                    # 分母为 0 → 「无法计算」并说明原因。⛔ 不得渲染成 100%
                    if [ -z "$val" ]; then printf '无法计算（该版本窗口内无会话）'
                    else
                      # 判定用坏方向值（崩溃会话率），阈值取 100 − crash-free 阈值，
                      # 这样 traffic_light 的「大于红线 → red」语义无需改动
                      printf '%s%s' "$(cell_color "$(mv_ "$1" "$2" crash.crash_free_bad)" \
                        "$(awk -v r="$CRASH_FREE_RED" 'BEGIN{printf "%.2f", 100-r}')" \
                        "$(awk -v y="$CRASH_FREE_YELLOW" 'BEGIN{printf "%.2f", 100-y}')" \
                        "$val% ($(mv_ "$1" "$2" crash.crash_free_frac))")" "$(sample_note "$1" "$2")"
                    fi;;
    crash_count)    printf '%s 类 %s 次' "$(mv_ "$1" "$2" crash.n)" "$(mv_ "$1" "$2" crash.events)";;
    crash_rate)     val="$(mv_ "$1" "$2" crash.rate_pct)"
                    if [ -z "$val" ]; then printf '无法计算'
                    else printf '%s%s' "$(cell_color "$val" "$CRASH_RATE_RED" "$CRASH_RATE_YELLOW" "$val% ($(mv_ "$1" "$2" crash.rate_frac))")" "$(sample_note "$1" "$2")"; fi;;
    crash_affected) printf '%s' "$(mv_ "$1" "$2" crash.affected)";;
    # iOS 无 ANR 概念：不留空、不填 0。前者被读成「数据没取到」，后者被读成「iOS 没有卡死问题」。
    # 指向本流水线已有的近似信号（冻结率 / 慢帧），让读者知道去哪里看。
    anr_count)      if [ "$1" = ios ]; then printf -- '— 无此概念（见冻结率）'
                    else val="$(mv_ "$1" "$2" errtype.anr_events)"
                      # 取数失败但 crash.state 仍是 ok 的边缘情形：空值要渲染成「—」，
                      # 否则会打出「 次 /  台」这种看着像渲染坏了的东西
                      [ -n "$val" ] && printf '%s 次 / %s 台' "$val" "$(mv_ "$1" "$2" errtype.anr_installs)" || printf -- '—'
                    fi;;
    anr_rate)       if [ "$1" = ios ]; then printf -- '— 无此概念'
                    else val="$(mv_ "$1" "$2" errtype.anr_rate_pct)"
                      if [ -z "$val" ]; then printf '无法计算'
                      else printf '%s%s' "$(cell_color "$val" "$ANR_RATE_RED" "$ANR_RATE_YELLOW" "$val% ($(mv_ "$1" "$2" errtype.anr_rate_frac))")" "$(sample_note "$1" "$2")"; fi
                    fi;;
    # 卡片专用紧凑行：草图承诺的是「20 次 / 10 人」与「48 次 0.74%」，
    # 而 crash_count / anr_rate 各自只给一半。文档保留原来的分行形态。
    crash_brief)    val="$(mv_ "$1" "$2" crash.events)"
                    [ -n "$val" ] && printf '%s 次 / %s 台' "$val" "$(mv_ "$1" "$2" crash.affected)" || printf -- '—';;
    # 「卡死信号」行：双端指标不同但语义同源——Android 是 ANR（系统判定主线程无响应），
    # iOS 系统层无 ANR 概念，其可得的近似物是**冻结帧率**（>700ms 单帧，用户直接可感知的卡死）。
    # ⚠️ 旧写法是「— 无此概念（见冻结率）」——**指针指向一个卡片上不存在的行**（冻结率在精简时被砍掉了），
    #    而且对 iOS 是零信息量的占位文字。改为这行直接装 iOS 自己的信号。
    # ⚠️ 两端指标不同，单元格内各自标注窗口；口径注声明两者不可比。
    anr_brief)      if [ "$1" = ios ]; then
                      if [ "$(mv_ "$1" "$2" perf.state)" != "ok" ]; then
                        # iOS 的「卡死信号」装的是冻结帧率，属性能数据，同样走第 3 态细分
                        printf '%s' "$(state_text_perf "$(mv_ "$1" "$2" perf.state)" "$1" "$2" "$IOS_PERF_MAX" "$(mv_ "$1" "$2" adopt.sessions)")"
                      else
                        val="$(mv_ "$1" "$2" perf.frozen)"
                        if [ -z "$val" ]; then printf -- '— 样本不足'
                        else printf '%s' "$(cell_color "$val" "$FROZEN_RED" "$FROZEN_YELLOW" "冻结帧 ${val}%（${PERF_DAYS}d·最差页）")"; fi
                      fi
                    else val="$(mv_ "$1" "$2" errtype.anr_events)"
                      if [ -z "$val" ]; then printf -- '—'
                      else
                        wp="$(mv_ "$1" "$2" errtype.anr_rate_pct)"
                        lbl="${val} 次"; [ -n "$wp" ] && lbl="${lbl} ${wp}%（${CRASH_DAYS}d）"
                        printf '%s%s' "$(cell_color "${wp:-}" "$ANR_RATE_RED" "$ANR_RATE_YELLOW" "$lbl")" "$(sample_note "$1" "$2")"
                      fi
                    fi;;
    nonfatal_count) val="$(mv_ "$1" "$2" errtype.nonfatal_events)"
                    [ -n "$val" ] && printf '%s 次 / %s 台' "$val" "$(mv_ "$1" "$2" errtype.nonfatal_installs)" || printf -- '—';;
    start_p50)      val="$(mv_ "$1" "$2" perf.p50)"
                    [ -n "$val" ] && printf '%sms%s' "$val" "$(perf_sample_note "$(mv_ "$1" "$2" perf.start_samples)" "$PERF_P50_SAMPLE_MIN")" || printf -- '— 样本不足';;
    start_p95)      val="$(mv_ "$1" "$2" perf.p95)"
                    # ⚠️ 阈值与 P50 不同：P95 在 n<20 时退化成最大值，比 P50 更早失真
                    [ -n "$val" ] && printf '%s%s' "$(cell_color "$val" "$START_P95_RED" "$START_P95_YELLOW" "${val}ms")" "$(perf_sample_note "$(mv_ "$1" "$2" perf.start_samples)" "$PERF_P95_SAMPLE_MIN")" || printf -- '— 样本不足';;
    slow_worst)     val="$(mv_ "$1" "$2" perf.worst_slow)"
                    # 附样本量（决策 D5）：94% 在 3 次打开和 3000 次打开上是完全不同的结论
                    if [ -n "$val" ]; then
                      samp="$(mv_ "$1" "$2" perf.worst_samples)"
                      # ⚠️ 卡片砍页面名、文档保留完整（6 列下实发验证被截断，见 screen_brief 注释）。
                      # ⛔ 样本量那个括注不能砍：94% 在 3 次打开和 3000 次打开上是完全不同的结论（决策 D5）。
                      wscr="$(mv_ "$1" "$2" perf.worst_screen)"
                      [ "$CELL_BREVITY" = 1 ] && wscr="$(screen_brief "$wscr")"
                      lbl="${wscr} ${val}%"
                      [ -n "$samp" ] && lbl="${lbl}（${samp} 次）"
                      # ⛔ 最差页不着色（change crash-report-attention-tiers D3）：它是下钻线索、不是判灯值——
                      #    单页长期超标会让这一格天天红（Android Splash 87.8% vs 平台整体 43.6%）。判灯看 slow_all。
                      printf '%s' "$lbl"
                    else printf -- '— 样本不足'; fi;;
    frozen)         val="$(mv_ "$1" "$2" perf.frozen)"
                    # ⛔ 同上：最差页的冻结率不着色，判灯看 frozen_all。它与慢帧最差页多半不是同一页，要写出是哪一页
                    if [ -n "$val" ]; then
                      wscr="$(mv_ "$1" "$2" perf.frozen_screen)"
                      [ "$CELL_BREVITY" = 1 ] && wscr="$(screen_brief "$wscr")"
                      printf '%s %s%%（%s 次）' "$wscr" "$val" "$(mv_ "$1" "$2" perf.frozen_samples)"
                    else printf -- '— 样本不足'; fi;;
    # 平台整体值（判灯用）：该平台全部 SCREEN_TRACE 的比率均值，与天级 slow_pct_1d 同算法、窗口不同
    slow_all)       val="$(mv_ "$1" "$2" perf.slow_all)"
                    [ -n "$val" ] && cell_color "$val" "$SLOW_FRAME_RED" "$SLOW_FRAME_YELLOW" "${val}%" || printf -- '— 样本不足';;
    frozen_all)     val="$(mv_ "$1" "$2" perf.frozen_all)"
                    [ -n "$val" ] && cell_color "$val" "$FROZEN_RED" "$FROZEN_YELLOW" "${val}%" || printf -- '— 样本不足';;
    net_err)        val="$(mv_ "$1" "$2" perf.net_err)"
                    # 指名最差接口（决策 D7）：崩溃给最差 issue、慢帧给最差页面，接口只给总数则三者不对称
                    if [ -n "$val" ]; then
                      wn="$(mv_ "$1" "$2" perf.worst_net)"; wp="$(mv_ "$1" "$2" perf.worst_net_pct)"
                      lbl="${val}%"
                      { [ -n "$wn" ] && [ -n "$wp" ]; } && lbl="${lbl}（最差 ${wn} ${wp}%）"
                      cell_color "$val" "$NET_ERR_RED" "$NET_ERR_YELLOW" "$lbl"
                    else printf -- '— 样本不足'; fi;;
    sessions)       val="$(mv_ "$1" "$2" adopt.sessions)"
                    [ -n "$val" ] && printf '%s（%s 设备）' "$val" "$(mv_ "$1" "$2" adopt.devices)" || printf '—';;
  esac
  return 0
}
# 版本间对比列：最新版 vs 上一版
delta_of() { # $1=plat $2=V1 $3=V2 $4=行键
  local s1 s2
  [ -n "$3" ] || { printf '—'; return 0; }
  case "$4" in
    crash_free) delta_cell "$(mv_ "$1" "$2" crash.crash_free_pct)" "$(mv_ "$1" "$3" crash.crash_free_pct)" pp higher_better;;
    crash_count)    delta_cell "$(mv_ "$1" "$2" crash.events)"   "$(mv_ "$1" "$3" crash.events)"   n  lower_better;;
    crash_rate)     delta_cell "$(mv_ "$1" "$2" crash.rate_pct)" "$(mv_ "$1" "$3" crash.rate_pct)" pp lower_better;;
    crash_affected) delta_cell "$(mv_ "$1" "$2" crash.affected)" "$(mv_ "$1" "$3" crash.affected)" n  lower_better;;
    anr_count)      if [ "$1" = ios ]; then printf -- '—'
                    else delta_cell "$(mv_ "$1" "$2" errtype.anr_events)" "$(mv_ "$1" "$3" errtype.anr_events)" n lower_better; fi;;
    anr_rate)       if [ "$1" = ios ]; then printf -- '—'
                    else delta_cell "$(mv_ "$1" "$2" errtype.anr_rate_pct)" "$(mv_ "$1" "$3" errtype.anr_rate_pct)" pp lower_better; fi;;
    crash_brief)    delta_cell "$(mv_ "$1" "$2" crash.events)" "$(mv_ "$1" "$3" crash.events)" n lower_better;;
    anr_brief)      if [ "$1" = ios ]; then delta_cell "$(mv_ "$1" "$2" perf.frozen)" "$(mv_ "$1" "$3" perf.frozen)" pp lower_better
                    else delta_cell "$(mv_ "$1" "$2" errtype.anr_rate_pct)" "$(mv_ "$1" "$3" errtype.anr_rate_pct)" pp lower_better; fi;;
    nonfatal_count) delta_cell "$(mv_ "$1" "$2" errtype.nonfatal_events)" "$(mv_ "$1" "$3" errtype.nonfatal_events)" n lower_better;;
    start_p50)      perf_delta_cell "$1" "$2" "$3" perf.p50 "$PERF_P50_SAMPLE_MIN";;
    start_p95)      perf_delta_cell "$1" "$2" "$3" perf.p95 "$PERF_P95_SAMPLE_MIN";;
    slow_worst)     # 两版「最差页」未必是同一个页面，直接比百分比会误导，标出来
                    s1="$(mv_ "$1" "$2" perf.worst_screen)"; s2="$(mv_ "$1" "$3" perf.worst_screen)"
                    printf '%s' "$(delta_cell "$(mv_ "$1" "$2" perf.worst_slow)" "$(mv_ "$1" "$3" perf.worst_slow)" pp lower_better)"
                    { [ -n "$s1" ] && [ -n "$s2" ] && [ "$s1" != "$s2" ]; } && printf '（页不同）'
                    ;;
    frozen)         s1="$(mv_ "$1" "$2" perf.frozen_screen)"; s2="$(mv_ "$1" "$3" perf.frozen_screen)"
                    printf '%s' "$(delta_cell "$(mv_ "$1" "$2" perf.frozen)" "$(mv_ "$1" "$3" perf.frozen)" pp lower_better)"
                    { [ -n "$s1" ] && [ -n "$s2" ] && [ "$s1" != "$s2" ]; } && printf '（页不同）'
                    ;;
    slow_all)       delta_cell "$(mv_ "$1" "$2" perf.slow_all)"  "$(mv_ "$1" "$3" perf.slow_all)"  pp lower_better;;
    frozen_all)     delta_cell "$(mv_ "$1" "$2" perf.frozen_all)" "$(mv_ "$1" "$3" perf.frozen_all)" pp lower_better;;
    net_err)        delta_cell "$(mv_ "$1" "$2" perf.net_err)"   "$(mv_ "$1" "$3" perf.net_err)"   pp lower_better;;
    sessions)       delta_cell "$(mv_ "$1" "$2" adopt.sessions)" "$(mv_ "$1" "$3" adopt.sessions)" n  neutral;;
  esac
  return 0
}

# ── 卡片：每端一张表，列 = 指标 | 版本列(2–4) | 对比 ──────────────
# 为什么不是原先的「崩溃表 + 性能表（列=iOS/Android）」：版本维度进来后那种排法要么列数翻倍，
# 要么把两端两版塞进一格。改成「每端一表」后，一屏内就能回答「这版比上版好还是差」。
# 行标签带窗口天数：崩溃 7d 与会话数 1d 并排出现时，不标窗口必被读成同一口径。
# ⚠️ **卡片与文档的行集合必须分开**（change crash-card-brief D3）：
# 卡片回答「今天要不要管」、文档回答「具体是什么」，两者的完备性要求不同。
# ⚠️ 卡片自 change crash-report-attention-tiers 起不再用行定义表（改为三档 + 健康度），
#    ROW_DEFS_CARD 已删除；ROW_DEFS_DOC 仍是文档版本对照表的唯一行定义。
# 直接改 ROW_DEFS_DOC 会把文档一起砍掉——而文档的完备性正是卡片敢砍的前提。
# 版本分列布局的行集合：crash-free 用单值版（全版本值移到下方 markdown 行），
# 对比不占列——四个版本并排，变化直接横向读得出来。
ROW_DEFS_DOC="crash_free|Crash-free 会话 ${CRASH_DAYS}d
crash_count|崩溃次数 ${CRASH_DAYS}d
crash_rate|崩溃率 ${CRASH_DAYS}d
crash_affected|受影响安装 ${CRASH_DAYS}d
anr_count|ANR ${CRASH_DAYS}d
anr_rate|ANR 率 ${CRASH_DAYS}d
nonfatal_count|非致命 ${CRASH_DAYS}d
start_p50|启动 P50 ${PERF_DAYS}d
start_p95|启动 P95 ${PERF_DAYS}d
slow_all|慢帧（平台整体）${PERF_DAYS}d
slow_worst|慢帧最差页 ${PERF_DAYS}d
frozen_all|冻结率（平台整体）${PERF_DAYS}d
frozen|冻结率（最差页）${PERF_DAYS}d
net_err|接口错误率 ${PERF_DAYS}d
sessions|会话数 ${DAYS}d"
ROW_DEFS="$ROW_DEFS_DOC"   # 兼容：verdict_line 等按全量行集合遍历

blame_top() { # $1=plat $2=版本 → 「自家代码 12 台 · 三方 SDK 8 台」（卡片用，仅 owner 汇总；installation_uuid 去重 = 台）
  local f="$TMP/blame-$1-$2.csv"
  [ -s "$f" ] || { printf ''; return 0; }
  csv2tsv < "$f" | awk -F'\t' 'NF>=4 { o=$1
      if (o=="DEVELOPER") o="自家"; else if (o=="THIRD_PARTY") o="三方"; else if (o=="SYSTEM") o="系统"
      u[o]+=$4 }
    END { n=0; for (k in u) { printf "%s%s %s 台", (n++?" · ":""), k, u[k] } }'
}

# 影响集中行：top 3 机型 + 各自受影响人数。突发状况的第一落点，做成表会再加 4 行。
# 数据取自 crash-dimensions.sql（change crash-impact-summary），此处只取一行摘要——
# 汇总段本身仍不进卡片，取一行与搬整段是两回事。
card_focus_line() { # → markdown 若干行（无事件则空）
  local out="" pk pn vers v f seg best bestn n osf osseg bl nnew nreg fid adopt rest pv
  for pp in "ios:iOS:$IOS_NEWEST" "and:Android:$AND_NEWEST"; do
    pk="${pp%%:*}"; rest="${pp#*:}"; pn="${rest%%:*}"; vers="${rest#*:}"
    # 取**事件最多的那个版本**，不是固定取最新版：新版刚放量时事件常是个位数
    # （实测 1.5.4 只有 2 次 → 这行只出得来 1 个机型），而真正有量的是上一版。
    best=""; bestn=0
    for v in $vers; do
      n="$(mv_ "$pk" "$v" crash.events | grep -E '^[0-9]+$' || echo 0)"
      [ "$n" -gt "$bestn" ] 2>/dev/null && { bestn="$n"; best="$v"; }
    done
    [ -n "$best" ] || continue
    f="$TMP/dim-model-$pk-$best.csv"
    [ -s "$f" ] || continue
    seg="$(csv2tsv < "$f" | awk -F'\t' 'NF>=6{printf "%s%s %s 台", (n++?" · ":""), $1, $3}')"
    [ -n "$seg" ] && out="${out:+$out
}🎯 影响集中 ${pn} ${best}：$seg"
    # 系统版本：只给**崩溃率最高**的那个。⚠️ 该维度会话桶足够大（实测 2657/1221/715），率可靠；
    # 机型维度最大桶只有 75 会话，率不可靠——所以上面那行只给人数、这行才给率（design D5）。
    osf="$TMP/dim-os-$pk-$best.csv"
    if [ -s "$osf" ]; then
      osseg="$(csv2tsv < "$osf" | awk -F'\t' 'NF>=6 && $5 != "" && $5+0 > mx {mx=$5+0; d=$1; u=$3} END{if(d!="") printf "%s %s%%（%s 台）", d, mx, u}')"
      [ -n "$osseg" ] && out="${out}
🧩 系统版本最差 ${pn}：${osseg}"
    fi
    # 归因：只给 owner 汇总。⛔ 完整的 owner+library 组合在文档汇总段——
    # 卡片压成一行会丢掉 library，而「系统帧 + 自家包名」那种组合正是靠 library 才看得出来。
    bl="$(blame_top "$pk" "$best")"
    [ -n "$bl" ] && out="${out}
🧭 归因 ${pn}（责任帧归属，非触发者）：${bl}"
  done
  # 版本分列布局下，放量规模从表头挪到这里：表头是整张表最吃宽度的地方，
  # 挂上「(1229/888)」会被 CardKit 截断成「(1236/...」（实测），信息量归零。
  if true; then
    adopt=""
    for pv in "ios:iOS:$IOS_V1" "ios:iOS:$IOS_V2" "and:Android:$AND_V1" "and:Android:$AND_V2"; do
      pk="${pv%%:*}"; rest="${pv#*:}"; pn="${rest%%:*}"; v="${rest#*:}"
      [ -n "$v" ] || continue
      adopt="${adopt:+$adopt · }${pn} ${v} $(mv_ "$pk" "$v" adopt.sessions) 会话/$(mv_ "$pk" "$v" adopt.devices) 设备"
    done
    [ -n "$adopt" ] && out="${out:+$out
}📊 放量（${DAYS}d）：${adopt}"
  fi
  # 前后台摘要（change crash-fg-bg-split）：只在某端后台占比 >= 阈值时出一行。
  # ⚠️ 这一行改写严重度判断——实测 iOS 1.5.3 非致命 981 次里 967 次（98.6%）发生在后台，
  #    用户完全无感；不拆开就会把「iOS 非致命上千条」读成「iOS 问题比 Android 多」。
  # ⛔ 后台崩溃不等于可以不修（会中断上传/推送/预加载），文案只说「用户无感」不说「无需处理」。
  # ⛔ 只给绝对数与占比，**不给率**——sessions 表无 process_state，前后台的会话分母不存在。
  # ⛔ **取事件最多的版本，不是固定取最新版**——与本函数上方维度块同一条教训：
  #    实测 IOS_V1=1.5.4 非致命只有 14 条（低于阈值直接跳过），真正的 981 条在 1.5.3。
  #    2026-08-24 首版就是写死 V1 才没渲染出来。
  if true; then
    local _fgpk _fgpn _fgt _fgv _bestv _bestt _fg _bg _unk _tot _pct _lbl _unknote
    for pv in "ios:iOS:$IOS_V1 $IOS_V2" "and:Android:$AND_V1 $AND_V2"; do
      _fgpk="${pv%%:*}"; rest="${pv#*:}"; _fgpn="${rest%%:*}"; vers="${rest#*:}"
      for _fgt in nonfatal fatal anr; do
        _bestv=""; _bestt=0
        for _fgv in $vers; do
          [ -n "$_fgv" ] || continue
          _fg="$(mv_ "$_fgpk" "$_fgv" "errtype.${_fgt}_fg")"
          _bg="$(mv_ "$_fgpk" "$_fgv" "errtype.${_fgt}_bg")"
          _unk="$(mv_ "$_fgpk" "$_fgv" "errtype.${_fgt}_unknown")"
          [ -n "$_fg" ] && [ -n "$_bg" ] || continue
          _tot=$(( _fg + _bg + ${_unk:-0} ))
          [ "$_tot" -gt "$_bestt" ] && { _bestt=$_tot; _bestv="$_fgv"; }
        done
        [ -n "$_bestv" ] && [ "$_bestt" -ge "$FGBG_MIN_EVENTS" ] || continue
        _fg="$(mv_ "$_fgpk" "$_bestv" "errtype.${_fgt}_fg")"
        _bg="$(mv_ "$_fgpk" "$_bestv" "errtype.${_fgt}_bg")"
        _unk="$(mv_ "$_fgpk" "$_bestv" "errtype.${_fgt}_unknown")"
        _pct="$(awk -v b="$_bg" -v t="$_bestt" 'BEGIN{printf "%.1f", b/t*100}')"
        awk -v p="$_pct" -v th="$FGBG_BG_NOTE_PCT" 'BEGIN{exit !(p+0 >= th+0)}' || continue
        case "$_fgt" in (fatal) _lbl=崩溃;; (anr) _lbl=ANR;; (nonfatal) _lbl=非致命;; (*) _lbl="$_fgt";; esac
        # ⛔ 全角括号必须**先条件赋值再拼接**，禁 `${var:+（…）}`（CLAUDE.md 硬约束，
        #    bash 3.2 会把全角字节并进变量名）。⚠️ check-scripts 的多字节 lint 只查 `$VAR`
        #    紧邻全角，`${VAR:+（…）}` 这个形式它抓不到——2026-08-24 首版就是这么写的。
        # ⚠️ 判空不能用 `:+`：未知数为字符串 "0" 时它非空，会渲染出「（未知 0）」。
        _unknote=""
        [ -n "$_unk" ] && [ "$_unk" != "0" ] && _unknote="（未知 ${_unk}）"
        out="${out:+$out
}ℹ️ ${_fgpn} ${_bestv} ${_lbl} ${_bestt} 次中 ${_bg} 次在后台（${_pct}%），用户无感；前台仅 ${_fg} 次${_unknote}"
      done
    done
  fi
  # 全版本 crash-free 在表里没有归属列（它不是某个版本），放这里
  if true; then
    { [ -n "${IOS_CF_ALL:-}" ] || [ -n "${AND_CF_ALL:-}" ]; } && out="${out:+$out
}💚 全版本 Crash-free：iOS ${IOS_CF_ALL:-—}% · Android ${AND_CF_ALL:-—}%"
  fi
  # 生命周期摘要：本轮有新增或回归才出，平稳时不占版面
  if [ "${LIFECYCLE_OK:-0}" = 1 ] && [ -n "${CUR_IDS:-}" ]; then
    nnew=0; nreg=0
    while IFS= read -r fid; do
      [ -n "$fid" ] || continue
      case "$(life_tag "$fid")" in *新增*) nnew=$((nnew+1));; *回归*) nreg=$((nreg+1));; esac
    done <<< "$CUR_IDS"
    { [ "$nnew" -gt 0 ] || [ "$nreg" -gt 0 ]; } && out="${out:+$out
}🆕 本轮 issue 变化：新增 ${nnew} 个 · 回归 ${nreg} 个"
  fi
  printf '%s' "$out"
}

build_table() { # $1=plat $2=版本列 $3=V1 $4=V2 $5=最新版列表 $6=主力版列表 → table 组件 JSON
  local cols rows i v tag dn key label rowj
  cols='[{"name":"metric","display_name":"指标","data_type":"text","width":"auto","horizontal_align":"left"}]'
  i=0
  for v in $2; do
    i=$((i + 1)); tag="$(ver_tag "$v" "$5" "$6")"; dn="$v"; [ -n "$tag" ] && dn="$v $tag"
    cols="$(printf '%s' "$cols" | jq -c --arg n "v$i" --arg d "$dn" \
      '. + [{name:$n,display_name:$d,data_type:"lark_md",width:"auto",horizontal_align:"left"}]')"
  done
  [ -n "$4" ] && cols="$(printf '%s' "$cols" | jq -c \
    '. + [{name:"delta",display_name:"对比 (新↔上版)",data_type:"lark_md",width:"auto",horizontal_align:"left"}]')"
  rows='[]'
  while IFS='|' read -r key label; do
    [ -n "$key" ] || continue
    rowj="$(jq -cn --arg m "$label" '{metric:$m}')"
    i=0
    for v in $2; do
      i=$((i + 1))
      rowj="$(printf '%s' "$rowj" | jq -c --arg k "v$i" --arg val "$(cell "$1" "$v" "$key")" '. + {($k):$val}')"
    done
    [ -n "$4" ] && rowj="$(printf '%s' "$rowj" | jq -c --arg d "$(delta_of "$1" "$3" "$4" "$key")" '. + {delta:$d}')"
    rows="$(printf '%s' "$rows" | jq -c --argjson r "$rowj" '. + [$r]')"
  done <<< "$ROW_DEFS"
  jq -cn --argjson c "$cols" --argjson r "$rows" \
    '{tag:"table",page_size:10,row_height:"low",
      header_style:{text_align:"left",text_size:"normal",background_style:"grey",text_color:"default",bold:true,lines:1},
      columns:$c,rows:$r}'
}

# ⛔ 补充列必须**逐个说明它为什么在这**：原来一律写「+主力」，而 change crash-data-completeness
#    之后补充列还可能是「性能兜底」（那一版会话量可能很小，说成主力是睁眼说瞎话）。
ver_summary() { # $1=最新版 $2=上一版 $3=版本列 $4=主力版列表 $5=性能可得版列表
  local v lbl out=""
  [ -n "$1" ] || { printf '版本解析失败'; return 0; }
  printf '%s' "$1"
  [ -n "$2" ] && printf ' vs %s' "$2"
  for v in $3; do
    if [ "$v" = "$1" ]; then continue; fi
    if [ -n "$2" ] && [ "$v" = "$2" ]; then continue; fi
    # 主力优先：它在会话量上本来就该有一列，性能只是顺带；反过来标会丢掉更重要的那个理由
    if grep -qx -- "$v" <<< "${4:-}"; then lbl="主力"
    elif grep -qx -- "$v" <<< "${5:-}"; then lbl="性能兜底"
    else lbl="补充"; fi
    out="${out}${out:+ · }+${lbl} ${v}"
  done
  [ -n "$out" ] && printf '（%s）' "$out"
  return 0
}
# 会话量 top2（主力版本）说明：重合时也要明说，否则读者分不清是「重合」还是「没做这件事」
topsess_note() { # $1=主力版本列表 $2=最新版本列表 → 一句话
  local extra t
  [ -n "$1" ] || { printf '会话量 top2：数据不可得'; return 0; }
  extra="$(printf '%s\n' "$1" | while read -r t; do grep -qx "$t" <<< "$2" || printf '%s ' "$t"; done)"
  printf '会话量 top2：%s' "$(printf '%s' "$1" | tr '\n' ' ' | sed 's/ *$//')"
  if [ -n "$extra" ]; then printf '（其中 %s不在最新版内，已补列）' "$extra"
  else printf '（与最新 %s 版重合，无需补列）' "$VERSION_COUNT"; fi
  return 0
}
IOS_TOP_NOTE="$(topsess_note "$IOS_TOPSESS" "$IOS_NEWEST")"
AND_TOP_NOTE="$(topsess_note "$AND_TOPSESS" "$AND_NEWEST")"
IOS_VER_SUM="$(ver_summary "$IOS_V1" "$IOS_V2" "$IOS_COLS" "$IOS_TOPSESS" "$IOS_PERF_VERS")"
AND_VER_SUM="$(ver_summary "$AND_V1" "$AND_V2" "$AND_COLS" "$AND_TOPSESS" "$AND_PERF_VERS")"

step "组装卡片"
# ── 卡片：三档 + 健康度（change crash-report-attention-tiers，取代 2026-08-22 的「单表、列 = 平台 × 版本」）──
# 单表回答「各指标是多少」，回答不了「谁今天要动什么」：2026-10-11 卡片 4 条 🔴 全是慢性状态，
# 「修了仍在」与本周第一的崩溃都没出现。⛔ 单表的初衷「最新版必须被看见」由健康度面板的「最新版」行承担。
# 组件选型（2026-10-11 实发验证，spec crash-perf-attention-tiers「卡片组件按内容选型」）：
#   🚨 column_set 色底块 + 按钮（要一句「为什么」+ 一键控制台）；次要列表进 collapsible_panel，
#   面板内用 **markdown 表格语法**——⛔ `{tag:"table"}` 进不了折叠面板（ErrCode 200621）、单元格也不渲染链接。
# ⛔ 一切颜色走主题自适应枚举（template / text_tag color / column_set background_style / chart color_theme），
#    不写死 hex（spec「保留项·深色风格主题自适应」）。
CARD_FOCUS="$(card_focus_line)"

# 健康度：每端一份数据，**每个数字独立判灯**（design D3/D4），摆放在 core/window.sh 的 health_card_defs。
_hitem() { # $1=名称 $2=判定值 $3=红 $4=黄 $5=显示值 $6=阈值说明 $7=没有数据的原因 → TSV 一行
  local s; s="$(traffic_light "$2" "$3" "$4")"
  printf '%s\t%s\t%s\t%s\t%s\n' "$1" "${s:-miss}" "$5" "$6" "$7"
}
_hcell() { # $1=判定值 $2=红 $3=黄 $4=单位 $5=样本数 $6=样本下限 $7=显示值（空=同判定值）→ 表格一格；样本不够只标 ⚠️、不上色；没有值写调用方的 $miss
  if [ -z "$1" ]; then printf '%s' "${miss:-没取到}"
  elif [ -n "${6:-}" ] && [ "${5:-0}" -lt "$6" ] 2>/dev/null; then printf '%s%s ⚠️' "${7:-$1}" "$4"
  else cell_color "$1" "$2" "$3" "${7:-$1}$4"; fi
}
health_data() { # $1=plat键 $2=平台名 $3=控制台数据里的平台键 → JSON 对象；没有判定版本、全版本也没数时输出空
  local v nv d u s miss="" stale="" wins='[]' any="" items="" crows="" prows="" worst="" cst cwhy pwhy cfr cfy key lab row ib="" newest="" pmax same=false
  if [ "$1" = ios ]; then v="$IOS_ALERT_VER"; nv="$IOS_V1"; pmax="$IOS_PERF_MAX"; else v="$AND_ALERT_VER"; nv="$AND_V1"; pmax="$AND_PERF_MAX"; fi
  for d in 1 "$CRASH_DAYS" 30; do
    u="$(console_users_pct "$CONSOLE_JSON" "$3" "$d")"; s="$(printf '%s' "$HEALTH_CF_ALL" | jq -r --arg p "$1" --arg d "$d" '.[$p][$d] // ""')"
    any="${any}${u}${s}"
    wins="$(printf '%s' "$wins" | jq -c --arg k "$([ "$d" = 1 ] && echo "24 小时" || echo "$d 天")" --arg u "$u" --arg s "$s" '. + [{k:$k, u:$u, s:$s}]')"
  done
  if [ -z "$v" ]; then
    if [ -n "$any" ]; then jq -cn --arg n "$2" --argjson w "$wins" '{name:$n, ver:"", wins:$w}'; fi
    return 0
  fi
  CELL_BREVITY=1
  # ── 判灯：值与告警行同一来源（.crash / .errtype / .perf）
  cst="$(mv_ "$1" "$v" crash.state)"; cwhy="没取到"
  if [ "$cst" != ok ]; then cwhy="$(state_text "$cst" "")"; elif [ "$(mv_ "$1" "$v" crash.sessions)" = 0 ]; then cwhy="没有会话，算不出"; fi
  pwhy="样本不足"
  if [ "$(mv_ "$1" "$v" perf.state)" != ok ]; then pwhy="$(state_text_perf "$(mv_ "$1" "$v" perf.state)" "$1" "$v" "$pmax" "$(mv_ "$1" "$v" adopt.sessions)")"; fi
  cfr="$(awk -v r="$CRASH_FREE_RED" 'BEGIN{printf "%.2f", 100-r}')"; cfy="$(awk -v y="$CRASH_FREE_YELLOW" 'BEGIN{printf "%.2f", 100-y}')"
  u="$(mv_ "$1" "$v" crash.crash_free_bad)"; s="$(mv_ "$1" "$v" crash.rate_pct)"
  if [ "$cst" != ok ]; then u=""; s=""; fi
  items="$(_hitem "crash-free 会话" "$u" "$cfr" "$cfy" "$(mv_ "$1" "$v" crash.crash_free_pct)%" "低于 ${CRASH_FREE_YELLOW}% 偏低，低于 ${CRASH_FREE_RED}% 亮红" "$cwhy")
$(_hitem "崩溃率" "$s" "$CRASH_RATE_RED" "$CRASH_RATE_YELLOW" "${s}%" "超 ${CRASH_RATE_YELLOW}% 偏高，超 ${CRASH_RATE_RED}% 亮红" "$cwhy")"
  if [ "$1" = and ]; then
    s="$(mv_ "$1" "$v" errtype.anr_rate_pct)"; [ "$cst" = ok ] || s=""
    items="${items}
$(_hitem "ANR 率" "$s" "$ANR_RATE_RED" "$ANR_RATE_YELLOW" "${s}%" "超 ${ANR_RATE_YELLOW}% 偏高，超 ${ANR_RATE_RED}% 亮红" "$cwhy")"
  fi
  s="$(p95_judged "$1" "$v")"; u="$(mv_ "$1" "$v" perf.p95)"
  if [ -n "$u" ]; then u="只有 $(mv_ "$1" "$v" perf.start_samples) 个启动样本，${u}ms 仅供参考"; fi
  items="${items}
$(_hitem "启动 P95" "$s" "$START_P95_RED" "$START_P95_YELLOW" "${s}ms" "超 ${START_P95_YELLOW} 偏高，超 ${START_P95_RED} 亮红" "${u:-$pwhy}")"
  s="$(mv_ "$1" "$v" perf.slow_all)"
  items="${items}
$(_hitem "慢帧" "$s" "$SLOW_FRAME_RED" "$SLOW_FRAME_YELLOW" "${s}%" "超 ${SLOW_FRAME_YELLOW}% 偏高，超 ${SLOW_FRAME_RED}% 亮红" "$pwhy")"
  s="$(mv_ "$1" "$v" perf.frozen_all)"
  items="${items}
$(_hitem "冻结" "$s" "$FROZEN_RED" "$FROZEN_YELLOW" "${s}%" "超 ${FROZEN_YELLOW}% 偏高，超 ${FROZEN_RED}% 亮红" "$pwhy")"
  s="$(mv_ "$1" "$v" perf.net_err)"
  items="${items}
$(_hitem "接口错误" "$s" "$NET_ERR_RED" "$NET_ERR_YELLOW" "${s}%" "超 ${NET_ERR_YELLOW}% 偏高，超 ${NET_ERR_RED}% 亮红" "$pwhy")"
  # ── 全部指标：崩溃三窗（24 小时 / 7 天 / 30 天）、性能三窗（最近完整日 / 7 天 / 30 天）
  for key in crash_free_pct rate_pct anr_rate_pct devices; do
    [ "$key" != anr_rate_pct ] || [ "$1" = and ] || continue
    case "$key" in (crash_free_pct) lab="crash-free 会话";; (rate_pct) lab="崩溃率";; (anr_rate_pct) lab="ANR 率";; (*) lab="设备数";; esac
    row="$lab"; miss="没取到"
    if [ "$cwhy" != 没取到 ]; then miss="没有数据"; fi   # 原因写在上面的结论里，格子里只放短词（长了会折行、对不齐）
    for d in 1 "$CRASH_DAYS" 30; do
      s="$(mv_ "$1" "$v" "crashw.$d.$key")"; u="$(mv_ "$1" "$v" "crashw.$d.sessions")"
      case "$key" in
        (crash_free_pct) row="$row	$(_hcell "$(mv_ "$1" "$v" "crashw.$d.crash_free_bad")" "$cfr" "$cfy" "%" "$u" "$SAMPLE_SESSION_MIN" "$s")";;
        (rate_pct)       row="$row	$(_hcell "$s" "$CRASH_RATE_RED" "$CRASH_RATE_YELLOW" "%" "$u" "$SAMPLE_SESSION_MIN")";;
        (anr_rate_pct)   row="$row	$(_hcell "$s" "$ANR_RATE_RED" "$ANR_RATE_YELLOW" "%" "$u" "$SAMPLE_SESSION_MIN")";;
        (*)              row="$row	${s:-没取到}";;
      esac
    done
    crows="${crows}${row}
"
  done
  for key in p95 slow_all frozen_all net_err; do
    case "$key" in (p95) lab="启动 P95";; (slow_all) lab="慢帧";; (frozen_all) lab="冻结";; (*) lab="接口错误";; esac
    row="$lab"
    for d in 1 "$PERF_DAYS" 30; do
      s="$(mv_ "$1" "$v" "perfw.$d.$key")"
      # 三种缺法分开写：这一端没有数据（停更等，原因在结论里）/ 查到了但样本不够 / 查询没成
      if [ "$d" = "$PERF_DAYS" ]; then miss="$([ "$pwhy" = 样本不足 ] && echo 样本不足 || echo 没有数据)"
      elif [ -n "$(mv_ "$1" "$v" "perfw.$d.start_samples")" ]; then miss="样本不足"; else miss=""; fi
      case "$key" in
        (p95)        row="$row	$(_hcell "$s" "$START_P95_RED" "$START_P95_YELLOW" "ms" "$(mv_ "$1" "$v" "perfw.$d.start_samples")" "$PERF_P95_SAMPLE_MIN")";;
        (slow_all)   row="$row	$(_hcell "$s" "$SLOW_FRAME_RED" "$SLOW_FRAME_YELLOW" "%")";;
        (frozen_all) row="$row	$(_hcell "$s" "$FROZEN_RED" "$FROZEN_YELLOW" "%")";;
        (*)          row="$row	$(_hcell "$s" "$NET_ERR_RED" "$NET_ERR_YELLOW" "%")";;
      esac
    done
    prows="${prows}${row}
"
  done
  # 最差页只作线索、⛔ 不着色；次数必须带（94% 在 3 次打开和 3000 次打开上不是一回事）
  s="$(mv_ "$1" "$v" perf.worst_slow)"
  if [ -n "$s" ]; then worst="慢帧最差页 $(screen_brief "$(mv_ "$1" "$v" perf.worst_screen)") ${s}%（$(mv_ "$1" "$v" perf.worst_samples) 次）"; fi
  s="$(mv_ "$1" "$v" perf.frozen)"
  if [ -n "$s" ]; then worst="${worst} · 冻结最差页 $(screen_brief "$(mv_ "$1" "$v" perf.frozen_screen)") ${s}%（$(mv_ "$1" "$v" perf.frozen_samples) 次）"; fi
  s="$(mv_ "$1" "$v" perfw.30.start_samples)"
  if [ -n "$s" ] && [ "$s" != 0 ] && [ "$s" = "$(mv_ "$1" "$v" perf.start_samples)" ]; then same=true; fi
  # ⛔ 最新版必须可见（版本口径「让新版本被看见」）：判定版本因小样本回退时，最新版另起一行
  if [ -n "$nv" ] && [ "$nv" != "$v" ]; then
    if [ -n "$(internal_build "$1" "$nv")" ]; then ib=" · 内部构建"; fi
    newest="最新版 ${nv} · $(mv_ "$1" "$nv" adopt.devices) 设备$(sample_note "$1" "$nv")${ib}"
  fi
  s="$(perf_stale_of "$1")"
  if [ -n "$s" ]; then u="$(perf_max_of "$1")"; stale="性能数据停更 ${s} 天，截至 ${u:5:5}"; fi
  s="$(sample_note "$1" "$v")"
  CELL_BREVITY=0
  jq -cn --arg n "$2" --arg v "$v" --arg note "$s" --arg nw "$newest" --argjson w "$wins" --arg it "$items" --arg cr "$crows" --arg pr "$prows" \
    --arg worst "$worst" --arg stale "$stale" --argjson same "$same" --arg cd "$CRASH_DAYS 天" --arg pd "$PERF_DAYS 天" --arg lcd "${PERF_LCD:5}" '
    def lines($s): $s | split("\n") | map(select(. != "") | split("\t"));
    {name:$n, ver:$v, note:$note, newest:$nw, wins:$w, worst:$worst, stale:$stale, same30:$same,
     items:(lines($it) | map({name:.[0], st:.[1], val:.[2], hint:.[3], why:.[4]})),
     crash:{head:["崩溃", "24 小时", $cd, "30 天"], rows:lines($cr)},
     perf:{head:["性能", (if $lcd == "" then "最近一天" else $lcd end), $pd, "30 天"], rows:lines($pr)}}'
}

# ── 红灯下钻（design D5）：亮红才出，全卡最多 CARD_DRILL_MAX 张图 ──
# 每块 = 标题 + 横向条形图 + 一句结论 + 一句「对比上一版」。⛔ 不按机型下钻（单机型样本 4–15，P95≈最大值）。
qdrill_startup() { # $1=perf表 $2=版本 → TSV「os_major n p95 slow」（无表头）
  local _t0=$SECONDS _rc=0 _out
  [ -n "$1" ] && [ -n "$PERF_WIN_START" ] && [ -n "$PERF_LCD" ] || { printf ''; return 0; }
  _out="$(trap - ERR; bqq csv "$(q_render perf-startup-by-os.sql TABLE="$1" LCD_START="$PERF_WIN_START" LCD_END="$PERF_LCD" \
            VERSIONS="$(vlist "$2")" SLOW_MS="$START_P95_RED")" | tail -n +2)" || _rc=$?
  audit query qdrill "$(jq -cn --arg tbl "$1" --arg ver "$2" \
    --argjson rows "$(printf '%s' "$_out" | grep -c . || true)" --argjson secs "$((SECONDS - _t0))" --argjson rc "$_rc" \
    '{fn:"qdrill",sql:"perf-startup-by-os.sql",table:$tbl,version:$ver,rows:$rows,secs:$secs,rc:$rc}')"
  [ -n "$_out" ] && printf '%s\n' "$_out" | csv2tsv
  return 0
}
_drill_trend() { # $1=本版值 $2=上一版值 $3=上一版 $4=单位 → 「近 7 天对比上一版 1.8.1：2369ms → 本版 2231ms（在改善）」
  { [ -n "$1" ] && [ -n "$2" ] && [ -n "$3" ]; } || { printf ''; return 0; }
  printf '近 %s 天对比上一版 %s：%s%s → 本版 %s%s（%s）' "$PERF_DAYS" "$3" "$2" "$4" "$1" "$4" \
    "$(awk -v c="$1" -v p="$2" 'BEGIN{ if (p+0==0) print "无可比"; else if ((c-p)/p > 0.05) print "在变差"; else if ((p-c)/p > 0.05) print "在改善，属老问题"; else print "持平，属老问题" }')"
}
_chart() { # $1=values JSON [{k,v}] $2=红线（可空）$3=红线标签 → chart 元素 JSON
  # ⚠️ 高度按柱数给固定 px，⛔ 不用 height:"auto"：auto 按宽高比算高，手机默认 1:1，3 根柱子会撑满一个正方形（官方图表组件文档）
  jq -cn --argjson vals "$1" --arg red "$2" --arg rl "$3" '
    {tag:"chart", color_theme:"brand", height:((($vals | length) * 32 + 72 | tostring) + "px"),
     chart_spec:({type:"bar", direction:"horizontal", data:{values:$vals}, xField:"v", yField:"k",
                  label:{visible:true, position:"outside"}, tooltip:{visible:true},
                  axes:[{orient:"bottom", visible:true}, {orient:"left", visible:true, domainLine:{visible:false}}]}
                 + (if $red != "" then {markLine:[{x:($red|tonumber), label:{visible:true, text:$rl, position:"insideEndTop"},
                                                   endSymbol:{visible:false}}]} else {} end))}'
}
DRILL_ELEMS='[]'; DRILL_N=0; DRILL_MD=""
_drill_add() { # $1=标题 $2=chart JSON $3=结论 $4=对比
  local body="$3"
  [ -n "$4" ] && body="${body:+$body
}<font color='grey'>$4</font>"
  DRILL_ELEMS="$(printf '%s' "$DRILL_ELEMS" | jq -c --arg t "$1" --argjson c "$2" --arg b "$body" \
    '. + [{tag:"markdown", content:("**🔍 " + $t + "**"), margin:"10px 0px 0px 0px"}, $c]
       + (if $b != "" then [{tag:"markdown", content:$b}] else [] end)')"
  DRILL_MD="${DRILL_MD:+$DRILL_MD
}🔍 $1
$3${4:+
$4}"
  DRILL_N=$((DRILL_N + 1))
}
drill_platform() { # $1=plat键 $2=平台名
  local v pv tbl c p tsv vals sm lst lab f
  if [ "$1" = ios ]; then v="$IOS_ALERT_VER"; tbl="$IOS_PERF_TBL"; else v="$AND_ALERT_VER"; tbl="$AND_PERF_TBL"; fi
  [ -n "$v" ] || return 0
  [ "$(mv_ "$1" "$v" perf.state)" = ok ] || return 0
  # 「对比上一版」那句与退化判定同一门槛：上一版样本撑不住就不给对比（不给比给错强）
  pv="$(cmp_prev_ver_of "$1" "$v")"
  # 启动 P95 → 系统版本分桶
  c="$(p95_judged "$1" "$v")"
  if [ "$DRILL_N" -lt "$CARD_DRILL_MAX" ] && [ "$(traffic_light "$c" "$START_P95_RED" "$START_P95_YELLOW")" = red ]; then
    tsv="$(qdrill_startup "$tbl" "$v")"
    if [ -n "$tsv" ]; then
      vals='[]'
      while IFS=$'\t' read -r _om _n _p95 _sl; do
        [ -n "$_om" ] && [ "${_n:-0}" -ge "$PERF_P95_SAMPLE_MIN" ] 2>/dev/null || continue
        vals="$(printf '%s' "$vals" | jq -c --arg k "$(os_label "$1" "$_om") · ${_n} 次" --arg v "$_p95" '. + [{k:$k, v:($v|tonumber)}]')"
      done <<< "$tsv"
      # ⚠️ 上限 8 不是 6：按版本号降序截 6 会正好切掉最老、最慢的那一桶（10-11 实跑：Android 10 P95 5787ms 被截掉）
      vals="$(printf '%s' "$vals" | jq -c '.[0:8]')"
      sm="$(startup_drill_summary "$tsv" "$START_P95_RED" "$PERF_P95_SAMPLE_MIN")"
      if [ -n "$sm" ]; then
        lst=""
        for _om in $(printf '%s' "$sm" | cut -f1); do
          lab="$(os_label "$1" "$_om")"; [ -n "$lst" ] && lst="${lst}、"; lst="${lst}${lab}"
        done
        sm="拖慢 P95 的是 **${lst}**：只占 $(printf '%s' "$sm" | cut -f2)% 的启动，却贡献了 **$(printf '%s' "$sm" | cut -f3)%** 的慢启动（>${START_P95_RED}ms，$(printf '%s' "$sm" | cut -f4)/$(printf '%s' "$sm" | cut -f5)）"
      else sm="没有样本足够且超红线的单个系统版本——慢启动分散，详见文档性能段"; fi
      p=""; [ -n "$pv" ] && [ "$(mv_ "$1" "$pv" perf.start_samples)" -ge "$PERF_P95_SAMPLE_MIN" ] 2>/dev/null && p="$(mv_ "$1" "$pv" perf.p95)"
      [ "$(printf '%s' "$vals" | jq 'length')" -gt 0 ] \
        && _drill_add "$2 $v 启动 P95 ${c}ms 为什么红 · 按系统版本" "$(_chart "$vals" "$START_P95_RED" "红线 ${START_P95_RED}ms")" "$sm" "$(_drill_trend "$c" "$p" "$pv" ms)"
    fi
  fi
  # 慢帧 / 冻结 → 页面（perf-screens.sql 已取：screen,samples,slow_pct,frozen_pct,p50）
  # ⛔ 用全部页面那份：screens-*.csv 只有慢帧前 10，冻结最差的页面多半不在里面
  f="$TMP/screens-all-$1-$v.csv"
  for _m in "slow_all:慢帧:3:$SLOW_FRAME_RED:$SLOW_FRAME_YELLOW" "frozen_all:冻结率:4:$FROZEN_RED:$FROZEN_YELLOW"; do
    [ "$DRILL_N" -lt "$CARD_DRILL_MAX" ] || break
    IFS=: read -r _k _lbl _col _r _y <<< "$_m"
    c="$(mv_ "$1" "$v" "perf.$_k")"
    [ "$(traffic_light "$c" "$_r" "$_y")" = red ] && [ -s "$f" ] || continue
    # ⚠️ 赋值里的命令替换失败会触发 ERR trap（发假故障卡）——jq 解析不了就兜成空数组
    vals="$(csv2tsv < "$f" | sort -t$'\t' -k"$_col","$_col" -gr | sed -n 1,3p \
      | jq -Rc --argjson col "$_col" 'split("\t") | select(length >= $col and (.[$col-1] | test("^[0-9.]+$")))
          | {k:((.[0] | .[0:24]) + " · " + .[1] + " 次"), v:(.[$col-1] | tonumber)}' | jq -cs '.')" || vals='[]'
    [ "$(printf '%s' "$vals" | jq 'length' 2>/dev/null || echo 0)" -gt 0 ] || continue
    sm="最差页：$(printf '%s' "$vals" | jq -r '.[0] | "\(.k | split(" · ")[0]) \(.v)%"')（平台整体 ${c}%）"
    p=""; [ -n "$pv" ] && p="$(mv_ "$1" "$pv" "perf.$_k")"
    _drill_add "$2 $v ${_lbl} ${c}% 为什么红 · 最差页面" "$(_chart "$vals" "$_r" "红线 ${_r}%")" "$sm" "$(_drill_trend "$c" "$p" "$pv" %)"
  done
  # 接口错误率 → 接口（perf-network.sql 已取：endpoint,n,p50,p95,errors,err_pct）
  f="$TMP/net-$1-$v.csv"; c="$(mv_ "$1" "$v" perf.net_err)"
  if [ "$DRILL_N" -lt "$CARD_DRILL_MAX" ] && [ "$(traffic_light "$c" "$NET_ERR_RED" "$NET_ERR_YELLOW")" = red ] && [ -s "$f" ]; then
    vals="$(csv2tsv < "$f" | sort -t$'\t' -k6,6 -gr | sed -n 1,3p \
      | jq -Rc 'split("\t") | select(length >= 6 and (.[5] | test("^[0-9.]+$")))
          | {k:((.[0] | sub("^[^/]*dinoenglish\\.ai"; "") | .[0:28]) + " · " + .[1] + " 次"), v:(.[5] | tonumber)}' | jq -cs '.')" || vals='[]'
    if [ "$(printf '%s' "$vals" | jq 'length' 2>/dev/null || echo 0)" -gt 0 ]; then
    sm="错误率最高：$(printf '%s' "$vals" | jq -r '.[0] | "\(.k | split(" · ")[0]) \(.v)%"')"
    p=""; [ -n "$pv" ] && p="$(mv_ "$1" "$pv" perf.net_err)"
    _drill_add "$2 $v 接口错误率 ${c}% 为什么红 · 接口" "$(_chart "$vals" "$NET_ERR_RED" "红线 ${NET_ERR_RED}%")" "$sm" "$(_drill_trend "$c" "$p" "$pv" %)"
    fi
  fi
  return 0
}
drill_platform and Android
drill_platform ios iOS
echo "  红灯下钻：${DRILL_N} 张图"

# 控制台链接补进分档结果（URL 由 common.sh 的 issue_url 构造，⛔ 不在 jq 里拼前缀——两处构造会漂）
_tier_urls='{}'
while IFS=$'\t' read -r _up _ui; do
  [ -n "$_ui" ] || continue
  _tier_urls="$(printf '%s' "$_tier_urls" | jq -c --arg i "$_ui" --arg u "$(issue_url "$_up" "$_ui")" '. + {($i): $u}')"
done < <(printf '%s' "$TIERS_JSON" | jq -r '.[] | [.plat, .id] | @tsv' 2>/dev/null || true)
TIERS_JSON="$(printf '%s' "$TIERS_JSON" | jq -c --argjson u "$_tier_urls" 'map(. + {url:($u[.id] // "")})')"

# 负责人 @（change crash-owner-mention）：⛔ 只给 🚨 补——⏳ / 👀 不 @（design D4，每天 @ 一串人等于没人看）。
# 条目自带 fix_subject（tier_classify 已取），故 fixmap 传 {}。失败时 owner_enrich 原样返回，不出 @。
_own_urg="$(printf '%s' "$TIERS_JSON" | jq -c '[.[] | select(.tier == "urgent")]')"
if [ "$(printf '%s' "$_own_urg" | jq 'length')" -gt 0 ]; then
  _own_urg="$(owner_enrich "$_own_urg" '{}' "$IOS_CRASH_TBL" "$AND_CRASH_TBL")"
  TIERS_JSON="$(printf '%s' "$TIERS_JSON" | jq -c --argjson o "$_own_urg" \
    '($o | map({key:.id, value:.}) | from_entries) as $m | map(if .tier == "urgent" then ($m[.id] // .) else . end)')"
  echo "  负责人：$(printf '%s' "$_own_urg" | jq -r '[.[] | "\(.id[0:8])→\(.owner_mod // "—")（\(.owner_src // "未判")）"] | join(" · ")')"
fi

# 三个时间窗的次数 / 走势 / 集中度，Firebase 看板的用户口径与标记（change crash-card-firebase-windows）。
# ⛔ 只加展示字段，不参与分档——档位在上面已经定了。标记只查 🚨（每条一次接口调用）。
CONSOLE_JSON="$(console_stats_fetch "$RUN_EPOCH" "$CRASH_DAYS,1,30" "$_own_urg")"
CF_ALL_LINE="$(allver_cf_line "$CRASH_DAYS" "$(console_users_pct "$CONSOLE_JSON" ios)" "${IOS_CF_ALL:-}" "$(console_users_pct "$CONSOLE_JSON" android)" "${AND_CF_ALL:-}")"
if [ "$(printf '%s' "$TIERS_JSON" | jq 'length')" -gt 0 ]; then
  TIERS_JSON="$(issue_win_apply "$TIERS_JSON" "$(issue_win_rows "$TIERS_JSON" "$IOS_CRASH_TBL" "$AND_CRASH_TBL")" "$CONSOLE_JSON")"
  # 理由里的台数只算报告版本（判档用），三个窗口算全部版本：并排出现时要写明，否则同是「7 天」两个数对不上
  TIERS_JSON="$(printf '%s' "$TIERS_JSON" | jq -c 'map(if .win != null then .why |= sub("7 天 (?<n>[0-9]+) 台"; "报告版本 7 天 \(.n) 台") else . end)')"
  echo "  24 小时 / 7 天 / 30 天次数：$(printf '%s' "$TIERS_JSON" | jq -r '[.[] | "\(.id[0:8]) \(.win.brief // "没取到")"] | join(" · ")')"
fi

# 查询失败的提示：卡片、文档的第一行。⛔ 必须在所有取数之后数（后面只剩「各版本会话量」一条，它自带未同步提示）
QFAIL_NOTE="$(bq_fail_note)"

# 卡片上的流水线说明：摘要里**除指标灯行之外**的全部（判定回退 / 内部构建 / MCP 与事实层降级 /
# 发版判定不可得 / 性能停更 / 全版本口径的 issue 变化）。指标灯已在健康度面板逐格着色，⛔ 不再重复成行。
CARD_NOTES="$(printf '%s\n' "$SUMMARY_MD" | grep -v '^$' \
  | grep -vE '^(🔴|🟡) (崩溃率|慢帧|冻结率|启动 P95|接口错误率|ANR 率) ' \
  | sed -e 's/^🔴 \(.*全版本口径\)/ℹ️ \1/' -e 's/^🔁 \(.*全版本口径\)/ℹ️ \1/' || true)"
# ⚠️ 上面的 sed：全版本口径的「新增 / 回归 N 个」是 MCP 全版本的计数说明，⛔ 不是紧急项——
#    卡片上带 🔴 会与 🚨 档混读（10-11 DRY RUN 实见）。具体哪些 issue 要动手，看 🚨 段。
[ -n "$VERSION_NOTES_MD" ] && CARD_NOTES="${VERSION_NOTES_MD}${CARD_NOTES:+
$CARD_NOTES}"
# 判灯口径变更的首周注记：性能判灯从看 3 天改成看 7 天（change crash-card-health-windows），灯的变化可能来自口径，
# ⛔ 不能让人读成性能变好或变差。截止日到了自动不再出现。
JUDGE_CHANGE_NOTE_UNTIL="${CRASH_REPORT_JUDGE_CHANGE_NOTE_UNTIL:-2027-01-06}"
if [[ "$DAY" < "$JUDGE_CHANGE_NOTE_UNTIL" ]] || [ "$DAY" = "$JUDGE_CHANGE_NOTE_UNTIL" ]; then
  _jcn="ℹ️ 性能指标改看近 ${PERF_DAYS} 天（原来看 3 天），这几天灯有变化可能是口径不同，不一定是性能变了"
  CARD_NOTES="${CARD_NOTES:+$CARD_NOTES
}${_jcn}"
fi

# 技术诊断报错（change crash-tech-diagnostics）：⛔ 只在日级激增或取数失败时加一行，平稳日卡片与改前逐字节一致。
DIAG_CARD_LINE=""
if [ "$DIAG_OK" != 1 ]; then
  DIAG_CARD_LINE="⚠️ 技术诊断报错 ${DIAG_DAY:5} 取数失败——不是「无报错」，见 [日报](__DETAIL_URL__)「五、技术诊断报错」"
elif [ "$(jq length <<<"$DIAG_SPIKES")" -gt 0 ]; then
  DIAG_CARD_LINE="$(trap - ERR; jq -r --arg d "${DIAG_DAY:5}" '
    "🚨 技术诊断报错激增（" + $d + "）：" + (.[0].sig | gsub("<"; "＜")) + " 全版本 " + (.[0].devices | tostring) + " 台（前 7 日均值 "
    + (.[0].baseline | tostring) + "）" + (if length > 1 then "，另有 " + ((length - 1) | tostring) + " 个签名" else "" end)
    + " · 见 [日报](__DETAIL_URL__)「五、技术诊断报错」"' <<<"$DIAG_SPIKES")" \
    || DIAG_CARD_LINE="⚠️ 技术诊断报错 ${DIAG_DAY:5} 有日级激增但卡片行渲染失败，见 [日报](__DETAIL_URL__)「五、技术诊断报错」"
fi
[ -n "$DIAG_CARD_LINE" ] && CARD_NOTES="${CARD_NOTES:+$CARD_NOTES
}${DIAG_CARD_LINE}"
# L0 停摆可见（change crash-tech-diagnostics）：L0 启用后（health-diag.json 存在）超过 3 小时没跑或最近一次失败 → 卡片一行。
# ⚠️ last_run 是 L0 按本机时区写的 TS（YYYYmmdd-HHMMSS），这里同样按本机时区解析——两边同一台机器，时区一致。
DIAG_L0_LINE=""
if [ -s "$STATE/health-diag.json" ]; then
  _l0_ok="$(trap - ERR; jq -r '.ok | tostring' "$STATE/health-diag.json" 2>/dev/null)" || _l0_ok=""
  _l0_err="$(trap - ERR; jq -r '.error // ""' "$STATE/health-diag.json" 2>/dev/null)" || _l0_err=""
  _l0_last="$(trap - ERR; date -j -f '%Y%m%d-%H%M%S' "$(jq -r '.last_run // ""' "$STATE/health-diag.json" 2>/dev/null)" +%s 2>/dev/null)" || _l0_last=""
  # 读不出（损坏 / 字段缺失）按失败报，⛔ 不按 0 秒算出「已 49 万小时没跑」这种误导数字
  if [ -z "$_l0_ok" ] || [ -z "$_l0_last" ]; then
    _l0_ok=false; _l0_err="health-diag.json 读不出或缺字段"; _l0_last="$(date +%s)"
  fi
  DIAG_L0_LINE="$(diag_l0_line "$_l0_ok" "$_l0_err" "$_l0_last" "$(date +%s)" 10800)"
fi
if [ -n "$DIAG_L0_LINE" ]; then CARD_NOTES="${CARD_NOTES:+$CARD_NOTES
}${DIAG_L0_LINE}"; fi

if [ "${TIER_N_URGENT:-0}" -gt 0 ]; then HEADER_COLOR="red"; HEADER_VERDICT="${TIER_N_URGENT} 项需开发处理"
# ⛔ 有查询失败时不写「无需开发处理」：群列表里只看得到标题，崩溃没取到会被读成没有崩溃
elif [ -n "$QFAIL_NOTE" ]; then HEADER_COLOR="orange"; HEADER_VERDICT="数据没取全"
elif [ "${FIX_N_PEND_NUM:-0}" -gt 0 ]; then HEADER_COLOR="orange"; HEADER_VERDICT="今日无需开发处理"
else HEADER_COLOR="green"; HEADER_VERDICT="今日无需开发处理"; fi
NO_URGENT="✅ 今日无需开发处理的崩溃"; [ -z "$QFAIL_NOTE" ] || NO_URGENT="⚠️ 取到的数据里没有要处理的崩溃"
HEADER_TITLE="📊 崩溃日报 · ${DAY:5} $TS_HM · ${HEADER_VERDICT}"   # 与周报同一格式（用户 2026-12-21）
HEADER_SUB="判定版本 iOS ${IOS_ALERT_VER:-—} · Android ${AND_ALERT_VER:-—}"
SESS_FALLBACK_NOTE=""
{ [ "$SESS_IOS_FALLBACK" = 1 ] || [ "$SESS_AND_FALLBACK" = 1 ]; } && SESS_FALLBACK_NOTE="；⚠️ 放量回退批量表（可能停更）"
HEALTH_JSON="$(printf '%s\n%s' "$(health_data ios iOS ios)" "$(health_data and Android android)" | jq -cs '.')"
HEALTH_HEAD="大字 = 全部版本的用户 crash-free，和 Firebase 看板同一个算法"
HEALTH_FOOT="底色：蓝 = 都正常，橙 = 有偏高，红 = 有亮红，灰 = 有数据没取到 · 底色和超线告警都看 ${CRASH_DAYS} 天"
NOTE_MD="$(printf '只统计最新 %s 个版本 + 告警判定版本；跨版本合计值不输出。分档：🚨 = 复发且近 %s 天仍有事件 / 新增·回归 ≥%s 台 / 长期 ≥%s 台 / 崩溃率·ANR 红档 / 性能近 %s 天比上一版差 ≥%s%%；🔧 = 有修复提交的 issue（复发、已修未发版逐条列出）；其余 👀。台数 = 报告版本内 FATAL 受影响安装。\n取数区间 性能 %sd：%s\n取数区间 放量 %sd：%s\n取数区间 崩溃 %sd：%s%s\n24 小时 / 7 天 / 30 天次数与台数按全部版本算，与 Firebase 同口径；紧急判定仍只看报告版本 · 会话口径 crash-free 为下界估计，与用户口径不可比 · ANR 率与 Play 门槛口径不同 · 慢帧 >16ms / 冻结 >700ms 为帧级占比，判灯用平台整体值、最差页只作线索' \
  "$VERSION_COUNT" "$CRASH_DAYS" "$TIER_NEW_MIN" "$TIER_LONG_MIN" "$PERF_REGRESS_DAYS" "$PERF_REGRESS_PCT" \
  "$PERF_DAYS"  "$(win_days "$PERF_WIN_START" "$PERF_LCD" "$RUN_EPOCH" "$DATA_UNTIL")" \
  "$DAYS"       "$(win_compact "$RUN_EPOCH" "$TZ_LABEL" "$DAYS" "$ADOPTION_UNTIL")" \
  "$CRASH_DAYS" "$(win_compact "$RUN_EPOCH" "$TZ_LABEL" "$CRASH_DAYS" "$CRASH_UNTIL")" "$SESS_FALLBACK_NOTE")"
# 观察面板里的影响集中等行：💚 全版本 crash-free 已在 📈 健康度的两栏里，⛔ 不重复
WATCH_EXTRA="$(printf '%s\n' "$CARD_FOCUS" | grep -v '^💚' | grep -v '^$' || true)"
# 面板里统一用表（用户 2026-10-11）：影响集中 / 归因 / 放量等行转成「项 | 内容」两列表，按第一个全角冒号拆。
# 没有冒号的说明行（前后台摘要）整行进「内容」列，「项」写「说明」。⚠️ awk 按字节找「：」，对 UTF-8 是安全的
# （多字节序列不会与其他字符的字节错位匹配）。表格里的竖线换成「/」，免得把行拆成多列。
WATCH_EXTRA_TABLE=""
if [ -n "$WATCH_EXTRA" ]; then
  WATCH_EXTRA_TABLE="$(printf '%s\n' "$WATCH_EXTRA" | awk -v sep="：" '
    BEGIN { print "| 项 | 内容 |"; print "|---|---|" }
    NF { gsub(/\|/, "/"); i = index($0, sep)
         if (i > 0) printf "| %s | %s |\n", substr($0, 1, i - 1), substr($0, i + length(sep))
         else       printf "| 说明 | %s |\n", $0 }')"
fi

# 🚨 每条三窗并排约 3 KB，一行次数约 1.3 KB，卡片上限 30 KB：先按前 6 条并排组，装不下就少并排一条，
# 直到装得下。⛔ 不写死条数——周报其他段落本身就占一半，6 条时已经超限。
for WIN_MAX in 6 5 4 3 2 1 0; do
CARD_JSON="$(jq -n --argjson winmax "$WIN_MAX" \
  --arg hc "$HEADER_COLOR" --arg ht "$HEADER_TITLE" --arg hs "$HEADER_SUB" \
  --argjson nu "${TIER_N_URGENT:-0}" --argjson nw "${TIER_N_WATCH:-0}" \
  --argjson tiers "$TIERS_JSON" --argjson metric "$TIER_METRIC" \
  --argjson health "$HEALTH_JSON" --arg hh "$HEALTH_HEAD" --arg hf "$HEALTH_FOOT" \
  --argjson drill "$DRILL_ELEMS" --arg qf "$QFAIL_NOTE" --arg none "$NO_URGENT" --arg notes "$CARD_NOTES" --arg wx "$WATCH_EXTRA_TABLE" --arg nm "$NOTE_MD" \
  --arg tally "$TALLY_MD" --argjson fb "$FIX_BLOCK" --arg npend "${FIX_N_PEND:-0}" "$(issue_card_defs)$(health_card_defs)"'
  def g($s): "<font color=\u0027grey\u0027>" + $s + "</font>";
  def pn: if .plat == "ios" then "iOS" else "Android" end;
  def lk: if (.url // "") != "" then "[\(.id[0:8])](\(.url))" else .id[0:8] end;
  def btn($u): {tag:"button", text:{tag:"plain_text", content:"堆栈"}, type:"default", size:"small",
                behaviors:[{type:"open_url", default_url:$u}]};
  def block($bg; $md; $u):
    {tag:"column_set", flex_mode:"none", background_style:$bg, horizontal_spacing:"8px", margin:"4px 0px 4px 0px",
     columns:([{tag:"column", width:"weighted", weight:5, vertical_align:"center", padding:"8px 8px 8px 8px",
                elements:[{tag:"markdown", content:$md}]}]
              + (if $u != "" then [{tag:"column", width:"auto", vertical_align:"center", padding:"8px 8px 8px 0px",
                                    elements:[btn($u)]}] else [] end))};
  def panel($title; $md):
    {tag:"collapsible_panel", expanded:false, margin:"4px 0px 0px 0px",
     header:{title:{tag:"markdown", content:$title}, vertical_align:"center",
             icon:{tag:"standard_icon", token:"down-small-ccm_outlined", size:"16px 16px"},
             icon_position:"right", icon_expanded_angle:-180},
     border:{color:"grey", corner_radius:"5px"}, padding:"6px 8px 6px 8px",
     elements:[{tag:"markdown", content:$md}]};
  def tagof: if .fix_status == "修了仍在" and (.why | startswith("复发")) then "复发"
             elif .life == "🆕新增" then "新增" elif .life == "🔁回归" then "回归" elif .life == "📈暴涨" then "暴涨" else "持续出现" end;
  # ⚠️ 尖括号换成 ‹›：`<init>` 被截断成 `<i` 后会被卡片 markdown 当标签吞掉
  def ttl: (if (.title // "") == "" then "（标题未取到）" else (.title | gsub("<"; "‹") | gsub(">"; "›") | if length > 48 then .[0:47] + "…" else . end) end);
  # 负责人行（change crash-owner-mention）：未判出（无 owner_mod）不出这一行；兜底与「未配置」都要说出来
  def who: if (.owner_mod // "") == "" then ""
           else "\n👤 " + (if (.owner_id // "") != "" then "<at id=\(.owner_id)></at>" else "⚠️ 负责人未配置" end)
                + g(" · \(.owner_mod)（\(if .owner_src == "兜底" then "归不到模块 · 兜底" else .owner_src end)"
                    + (if .owner_note == "平台兜底" then " · 模块负责人未配置，转平台兜底" else "" end) + "）")
           end;
  [$tiers[] | select(.tier == "urgent")] as $u
  | [$tiers[] | select(.tier == "watch")] as $w
  | {schema:"2.0", config:{width_mode:"fill"},
     header:{template:$hc, title:{tag:"plain_text", content:$ht}, subtitle:{tag:"plain_text", content:$hs},
             text_tag_list:[
               {tag:"text_tag", text:{tag:"plain_text", content:"🚨 紧急 \($nu)"}, color:"red"},
               {tag:"text_tag", text:{tag:"plain_text", content:"🛠️ 已修未发版 \($npend)"}, color:"orange"},
               {tag:"text_tag", text:{tag:"plain_text", content:"👀 观察 \($nw)"}, color:"neutral"}]},
     body:{elements:(
       (if $qf == "" then [] else [{tag:"markdown", content:$qf}] end)
       + [{tag:"markdown", content:("**🚨 紧急 · 开发要修**" + (if any($u[]; .win != null) then "　" + g("点次数可打开 Firebase 对应时间窗（要有权限）") else "" end))}]
       + (if ($u | length) + ($metric | length) == 0
          then [{tag:"markdown", content:(if $qf == "" then "<font color=\u0027green\u0027>" + $none + "</font>" else $none end)}]
          else
            # 理由去掉标签已经说过的开头（「复发」「新增 · 」…），避免「「新增」 新增 · …」这种重复
            # 前 $winmax 条给三个窗口并排，之后只给一行次数
            [ $u | to_entries[] | .key as $i | .value
              | "**\(pn) · \(ttl)** `\(.id[0:8])`\n<text_tag color=\u0027red\u0027>\(tagof)</text_tag> \(.why | sub("^(复发：|新增 · |回归（曾消失又重现） · |暴涨 · |长期 · )"; ""))" as $head
              | if .win != null and $i < $winmax then ublock($head; who; (.url // ""))
                else block("red-50"; $head
                  + (if .win != null then "\n" + g(.win.text)
                     else (if (.by_ver // "") != "" then "\n" + g("7 天：" + .by_ver) else "" end) + "\n" + g(winmiss) end)
                  + who; (.url // "")) end ]
            + [ $metric[] | block("red-50"; "**\(.title)**\n<text_tag color=\u0027red\u0027>\(.tag)</text_tag> \(.why)"; "") ]
          end)
       # 🔧 修复进度：与周报同一段（core fix_progress_md；原「⏳ 等发版」并进来，已修未发版逐条在明细表里）
       + [{tag:"markdown", content:("**🔧 修复进度**" + (if $fb.scope != "" then "　" + g($fb.scope) else "" end)), margin:"12px 0px 0px 0px"}]
       + (if ($fb.lines | length) == 0 then [] else
            [{tag:"markdown", content:([ $fb.lines[] | if .k == "grey" then g(.t) elif .k == "vopen" then .t + " " + g("· 明细见完整报告") else .t end ] | join("\n"))}] end)
       + (if $fb.ptable == "" then [] else [panel("复发 / 已修未发版 " + g("· 点开看明细"); $fb.ptable)] end)
       # 问题盘点：🔧 之后、👀 之前（与周报同一位置）。🚨 段仍在正文最前（spec 首屏三档）
       + [{tag:"markdown", content:$tally, margin:"12px 0px 0px 0px"}]
       + (if ($w | length) == 0 and $wx == "" then [] else
            [{tag:"markdown", content:"**👀 观察 · 今天不用动**", margin:"12px 0px 0px 0px"},
             panel("观察 \($w | length) 项 " + g("· 点开看");
               (if ($w | length) > 0 then
                  "| 平台 | Issue | 标题 | 次数 24时/7天/30天 | 说明 |\n|---|---|---|---|---|\n"
                  + ([ $w[] | "| \(pn) | \(lk) | \(ttl | gsub("\\|"; "/") | .[0:28]) | \(winbrief) | \(.why | gsub("\\|"; "/")) |" ] | join("\n"))
                else "" end)
               + (if $wx != "" then (if ($w | length) > 0 then "\n\n" else "" end) + $wx else "" end))]
          end)
       + [{tag:"hr", margin:"12px 0px 4px 0px"}, {tag:"markdown", content:("**📈 健康度**　" + g($hh))}]
       + ($health | health_elems($hf))
       + $drill
       + (if $notes != "" then [{tag:"markdown", content:$notes, margin:"8px 0px 0px 0px"}] else [] end)
       + [{tag:"hr"},
          {tag:"div", text:{tag:"plain_text", content:$nm, text_size:"notation", text_color:"grey"}},
          {tag:"markdown", content:"📄 [完整报告](__DETAIL_URL__) · 🗂 [崩溃跟踪索引](__INDEX_URL__) · 📁 [全部报告](__FOLDER_URL__)"}]
     )}}')"
if card_fits "$CARD_JSON"; then break; fi
done

# markdown 回退视图（调试与 message.md；结构化卡片投递失败时人也能读）
# **文档专用**的 markdown 表：全量行 × 版本列，与 xml_table 同口径。
# ⚠️ 卡片已改为三档 + 健康度（不再有卡片表）——文档版本对照表保持全量行，是卡片敢只放要点的前提
# （change crash-card-brief D3：ROW_DEFS 必须拆成 _CARD / _DOC，三个调用点各自指定）。
md_table_doc() { # $1=plat $2=版本列 $3=V1 $4=V2
  local key label v
  printf '| 指标 |'; for v in $2; do printf ' %s%s |' "$v" "$(perf_only_tag "$1" "$v")"; done; [ -n "$4" ] && printf ' 对比 |'; printf '\n'
  printf '|---|'; for v in $2; do printf -- '---|'; done; [ -n "$4" ] && printf -- '---|'; printf '\n'
  while IFS='|' read -r key label; do
    [ -n "$key" ] || continue
    printf '| %s |' "$label"
    for v in $2; do printf ' %s |' "$(cell "$1" "$v" "$key" | sed -e 's|<font color=[a-z]*>||g' -e 's|</font>||g')"; done
    [ -n "$4" ] && printf ' %s |' "$(delta_of "$1" "$3" "$4" "$key" | sed -e 's|<font color=[a-z]*>||g' -e 's|</font>||g')"
    printf '\n'
  done <<< "$ROW_DEFS_DOC"
}

# 卡片的 markdown 回退视图（message.md / DRY RUN 预览）：与结构化卡片同一份数据（TIERS_JSON / 健康度 / 下钻），
# ⚠️ 结构化卡片与这里是**同一张卡的两套渲染**——改档位或健康度必须两处一起改（F35：预览与实发不一致）。
tier_md_list() { # $1=档(urgent|release|watch) → markdown 列表（空档输出空）
  printf '%s' "$TIERS_JSON" | jq -r --arg t "$1" "$(issue_card_defs)"'.[] | select(.tier == $t)
    | "- \(if .plat == "ios" then "iOS" else "Android" end) " +
      (if (.url // "") != "" then "[\(.id[0:8])](\(.url))" else .id[0:8] end) +
      (if (.title // "") == "" then "" else " " + (.title | gsub("<"; "‹") | gsub(">"; "›") | if length > 48 then .[0:47] + "…" else . end) end) + " — \(.why)" +
      (if $t == "release" and (.fix_subject // "") != "" then "（修复：\(.fix_subject)）" else "" end) +
      (if $t == "watch" then "（次数 24时/7天/30天：\(winbrief)）" elif .win == null and (.by_ver // "") != "" then "（\(.by_ver)）" else "" end) +
      (if $t == "urgent" and (.owner_mod // "") != "" then "（👤 \(.owner_mod) · \(.owner_src)\(if (.owner_id // "") == "" then " · 负责人未配置" else "" end)）" else "" end) +
      (if $t != "urgent" then "" elif .win == null then "\n  - " + winmiss else (winlines | map("\n  - " + .) | join("")) end)' 2>/dev/null || true
}
TIER_MD_URGENT="$(tier_md_list urgent)"
_tm="$(printf '%s' "$TIER_METRIC" | jq -r '.[] | "- \(.title) — \(.tag)：\(.why)"' 2>/dev/null || true)"
[ -n "$_tm" ] && TIER_MD_URGENT="${TIER_MD_URGENT:+$TIER_MD_URGENT
}$_tm"
[ -n "$TIER_MD_URGENT" ] || TIER_MD_URGENT="$NO_URGENT"
TIER_MD_WATCH="$(tier_md_list watch)"
HEALTH_MD_PLAIN="$(jq -rn --argjson h "$HEALTH_JSON" --arg f "$HEALTH_FOOT" "$(health_card_defs)"' $h | health_plain($f)')"
# ⛔ 带全角 / `·` 的段落先条件赋值再拼接，禁 ${var:+…}（CLAUDE.md 硬约束：bash 3.2 会把多字节并进变量名）
_md_watch=""; [ -n "$TIER_MD_WATCH" ] && _md_watch="
**👀 观察 · 今天不用动**
${TIER_MD_WATCH}
"
[ -n "$WATCH_EXTRA" ] && _md_watch="${_md_watch}${WATCH_EXTRA}
"
CARD="**${HEADER_TITLE}**
${HEADER_SUB} · 🚨 紧急 ${TIER_N_URGENT:-0} · 🛠️ 已修未发版 ${FIX_N_PEND:-0} · 👀 观察 ${TIER_N_WATCH:-0}
${QFAIL_NOTE:+
$QFAIL_NOTE
}
**🚨 紧急 · 开发要修**
${TIER_MD_URGENT}

${FIX_BLOCK_PLAIN}

${TALLY_PLAIN}
${_md_watch}
**📈 健康度** ${HEALTH_HEAD}

${HEALTH_MD_PLAIN}
${DRILL_MD:+
$DRILL_MD
}${CARD_NOTES:+
$CARD_NOTES
}
> $NOTE_MD"

# ── 同版本环比（DoD/WoW，只对最新 N 版；卡片不放，见 design D7）────────
# 环比数据（结构化）：每行「指标|今日|DoD|WoW」。
# 原来一行一句 "启动 P95 DoD +6359ms ↑（对比 A vs B）· WoW 无基准"，
# 五行把同一个对比日期和同一句「WoW 无基准」重复五遍——日期挪到表外说一次，表里只放数值。
dodwow_rows() { # $1=plat $2=版本
  local ce se rate ry r7 lbl ae arate ary ar7 cs cf cfy cf7
  ce="$(dv_ "$1" "$2" crash_events_1d)"; se="$(dv_ "$1" "$2" sessions_1d)"
  rate="$(daily_rate "$ce" "$se")"
  ry="$(daily_rate "$(hist_val "$YESTERDAY" "$1" "$2" crash_events_1d)" "$(hist_val "$YESTERDAY" "$1" "$2" sessions_1d)")"
  r7="$(daily_rate "$(hist_val "$D7" "$1" "$2" crash_events_1d)" "$(hist_val "$D7" "$1" "$2" sessions_1d)")"
  # ANR 率与崩溃率同分母（当日会话数），保持同口径可并读
  # crash-free 会话率（天级）。⚠️ `_row` 的 delta 方向是 lower_better，而 crash-free 越大越好，
  # 故单独用 higher_better 渲染，不走 _row。
  cs="$(dv_ "$1" "$2" crash_sessions_1d)"
  cf="$(daily_rate "$cs" "$se")";  [ -n "$cf" ] && cf="$(awk -v b="$cf" 'BEGIN{printf "%.2f", 100-b}')"
  cfy="$(daily_rate "$(hist_val "$YESTERDAY" "$1" "$2" crash_sessions_1d)" "$(hist_val "$YESTERDAY" "$1" "$2" sessions_1d)")"
  [ -n "$cfy" ] && cfy="$(awk -v b="$cfy" 'BEGIN{printf "%.2f", 100-b}')"
  cf7="$(daily_rate "$(hist_val "$D7" "$1" "$2" crash_sessions_1d)" "$(hist_val "$D7" "$1" "$2" sessions_1d)")"
  [ -n "$cf7" ] && cf7="$(awk -v b="$cf7" 'BEGIN{printf "%.2f", 100-b}')"
  ae="$(dv_ "$1" "$2" anr_events_1d)"
  arate="$(daily_rate "$ae" "$se")"
  ary="$(daily_rate "$(hist_val "$YESTERDAY" "$1" "$2" anr_events_1d)" "$(hist_val "$YESTERDAY" "$1" "$2" sessions_1d)")"
  ar7="$(daily_rate "$(hist_val "$D7" "$1" "$2" anr_events_1d)" "$(hist_val "$D7" "$1" "$2" sessions_1d)")"
  _row() { # $1=名 $2=今日 $3=昨日/前一日 $4=D-7 $5=单位 $6=今日展示后缀
    local today d w
    # 展示值去掉 BigQuery ROUND 留下的浮点尾巴（437.0ms → 437ms、30.0% → 30%）；
    # 差值计算仍用原始值，避免二次取整误差
    if [ -z "$2" ]; then today="—"
    elif [ "$5" = ms ]; then today="$(int "$2")$6"
    else today="$(pct "$2")$6"; fi
    d="$(delta_cell "$2" "$3" "$5" lower_better)"; w="$(delta_cell "$2" "$4" "$5" lower_better)"
    printf '%s|%s|%s|%s\n' "$1" "$today" "$d" "$w"
  }
  printf 'Crash-free 会话|%s|%s|%s\n' \
    "$([ -n "$cf" ] && printf '%s%%' "$cf" || printf -- '—')" \
    "$(delta_cell "$cf" "$cfy" pp higher_better)" "$(delta_cell "$cf" "$cf7" pp higher_better)"
  _row "崩溃率" "$rate" "$ry" "$r7" pp "%"
  # iOS 无 ANR：整行不输出，而不是输出一行全「—」——后者会被读成「数据没取到」
  [ "$1" = ios ] || _row "ANR 率" "$arate" "$ary" "$ar7" pp "%"
  # 非致命是**计数**不是百分比：单位必须用 n，否则 delta_cell 会渲染成「+3.00pp」
  _row "非致命" "$(dv_ "$1" "$2" nonfatal_events_1d)" "$(hist_val "$YESTERDAY" "$1" "$2" nonfatal_events_1d)" "$(hist_val "$D7" "$1" "$2" nonfatal_events_1d)" n ""
  _row "启动 P50" "$(dv_ "$1" "$2" start_p50_1d)" "$(dv_ "$1" "$2" prev.start_p50_1d)" "$(hist_val_perfday "$PERF_D7" "$1" "$2" start_p50_1d)" ms "ms"
  _row "启动 P95" "$(dv_ "$1" "$2" start_p95_1d)" "$(dv_ "$1" "$2" prev.start_p95_1d)" "$(hist_val_perfday "$PERF_D7" "$1" "$2" start_p95_1d)" ms "ms"
  _row "慢帧（平台级）" "$(dv_ "$1" "$2" slow_pct_1d)" "$(dv_ "$1" "$2" prev.slow_pct_1d)" "$(hist_val_perfday "$PERF_D7" "$1" "$2" slow_pct_1d)" pp "%"
  _row "冻结" "$(dv_ "$1" "$2" frozen_pct_1d)" "$(dv_ "$1" "$2" prev.frozen_pct_1d)" "$(hist_val_perfday "$PERF_D7" "$1" "$2" frozen_pct_1d)" pp "%"
  _row "接口错误率" "$(dv_ "$1" "$2" net_err_pct_1d)" "$(dv_ "$1" "$2" prev.net_err_pct_1d)" "$(hist_val_perfday "$PERF_D7" "$1" "$2" net_err_pct_1d)" pp "%"
  return 0
}
# 对比口径说明：一个版本块只说一次
dodwow_note() { # $1=plat $2=版本
  printf '天级单日值 · 崩溃/放量按昨日；性能按最近完整日（DoD %s vs %s · WoW 基准 %s）· DoD=日环比 · WoW=周环比' \
    "$(dv_ "$1" "$2" perf_day)" "$(dv_ "$1" "$2" perf_prev_day)" "${PERF_D7:-—}"
  # 跨口径 WoW 必须带标注，⛔ 不能静默给数（design D8；与「两套口径分离存储不可混比」同一条纪律）
  local _m; _m="$(hist_mode_perfday "${PERF_D7:-}" "$1" "$2")"
  if [ -n "$_m" ] && [ "$_m" != complete_day ]; then
    printf '；⚠️ 本行 WoW 跨口径：基准日 %s 取的是旧口径（该版本自己的最新可用单日，可能含 7 小时残日），口径切换于 %s，切满 7 天后此标注自动消失' \
      "$PERF_D7" "$WINDOW_SWITCH_DAY"
  fi
  return 0
}
dodwow_block() { # markdown 版
  local name today d w
  printf '| 指标 | 今日 | DoD | WoW |\n|---|---|---|---|\n'
  dodwow_rows "$1" "$2" | while IFS='|' read -r name today d w; do
    printf '| %s | %s | %s | %s |\n' "$name" "$today" \
      "$(printf '%s' "$d" | sed -e 's|<font color=[a-z]*>||g' -e 's|</font>||g')" \
      "$(printf '%s' "$w" | sed -e 's|<font color=[a-z]*>||g' -e 's|</font>||g')"
  done
  printf '\n> %s\n' "$(dodwow_note "$1" "$2")"
  return 0
}

# 「结论」段自动摘要：把版本间对比里变差 / 变好的指标各归一行（不解释原因，那是 triage 的活）
verdict_line() { # $1=plat $2=平台名 $3=V1 $4=V2
  local key label draw d worse="" better=""
  [ -n "$4" ] || { printf -- '- **%s** %s：无上一版可比\n' "$2" "$3"; return 0; }
  while IFS='|' read -r key label; do
    [ -n "$key" ] || continue
    draw="$(delta_of "$1" "$3" "$4" "$key")"
    d="$(printf '%s' "$draw" | sed -e 's|<font color=[a-z]*>||g' -e 's|</font>||g')"
    # 好坏判定必须看**颜色**不看箭头：delta_cell 已经把方向与好坏分开编码了
    # （箭头跟数值方向、颜色跟好坏）。按箭头分类等于假设「所有指标都越小越好」，会判错两类：
    #   · higher_better 指标（Crash-free 会话率）——降了会被说成「变好」；
    #   · neutral 指标（会话数）——放量掉一千个会话会被说成「变好」，而它本就不该判好坏。
    # 无色 = neutral 或无可比数据，两栏都不进。
    case "$draw" in
      *'<font color=red>'*)   worse="${worse:+${worse}、}$label $d";;
      *'<font color=green>'*) better="${better:+${better}、}$label $d";;
    esac
  done <<< "$ROW_DEFS"
  printf -- '- **%s** %s vs %s：' "$2" "$3" "$4"
  [ -n "$worse" ]  && printf '⚠️ 变差 %s' "$worse"
  [ -n "$worse" ] && [ -n "$better" ] && printf '；'
  [ -n "$better" ] && printf '✅ 变好 %s' "$better"
  { [ -z "$worse" ] && [ -z "$better" ]; } && printf '无可比数据'
  printf '\n'
  return 0
}

# 分档列（change crash-report-attention-tiers）：明细表每行标出它进了哪一档，读者从表里也能对回首屏。
# ⚠️ 只有报告版本集内的 issue 参与分档；「性能兜底」等补充列的版本不在其中，渲染「—」而不是「观察」。
tier_cell() { # $1=完整 issue id → 🚨紧急 / 🛠️已修未发版 / 👀观察 / —
  local t
  t="$(printf '%s' "${TIERS_JSON:-[]}" | jq -r --arg i "$1" 'first(.[] | select(.id == $i) | .tier) // ""' 2>/dev/null || echo "")"
  case "$t" in
    urgent)  printf '🚨紧急';;
    release) printf '🛠️已修未发版';;
    watch)   printf '👀观察';;
    *)       printf '—';;
  esac
}

# 明细段
issues_table() { # $1=plat $2=版本
  local f="$TMP/issues-$1-$2.json"
  if [ ! -s "$f" ] || [ "$(jq 'length' "$f" 2>/dev/null || echo 0)" = "0" ]; then
    printf '（该版本窗口内无致命崩溃事件）\n\n'; return 0
  fi
  # 集中度 = 事件 / 受影响安装：9 次影响 1 台（9.0）与 14 次影响 7 台（2.0）严重度完全不同，
  # 而只看事件数两者长得一样。排序已在 SQL 里改成按 users（change crash-impact-summary D3）。
  printf '| Issue | 分档 | 生命周期 | 开关 | 标题 | 事件 | 影响安装 | 集中度 | 最新 |\n|---|---|---|---|---|---|---|---|---|\n'
  # 生命周期与开关两列都逐行取：两者都要完整 id，而表里只显示短 id。
  # ⛔ 两列**不可合并**：一个是我们自己的历史判定，一个是 Firebase 侧的开关状态
  jq -r '.[] | [.issue_id, (if (.title // "") == "" then "—" else .title end), (.n|tostring), (.users|tostring), (((( .n|tonumber ) / (if (.users|tonumber) == 0 then 1 else (.users|tonumber) end) * 10 | round) / 10)|tostring), .latest] | @tsv' "$f" 2>/dev/null \
  | while IFS=$'\t' read -r fid ti n us cc la; do
      [ -n "$fid" ] || continue
      printf '| %s | %s | %s | %s | %s | %s | %s | %s | %s |\n' "$(_id_link "$1" "$fid")" "$(tier_cell "$fid")" "$(life_tag "$fid")" "$(issue_state_cell "$fid")" "$ti" "$n" "$us" "$cc" "$la"
    done
  printf '\n'
}
# NON_FATAL 明细。**位置与异常分两列**：iOS 的 issue_title 恒为 Crashlytics SDK 的包装帧
# （FIRCLSNonFatalError.m …），三条 top issue 标题完全相同、零区分度，信息全在 subtitle；
# Android 则两者互补（title=位置、subtitle=异常类型）。故两列都出，不做启发式取舍。
nonfatal_table() { # $1=plat $2=版本
  local f="$TMP/nonfatal-$1-$2.json"
  if [ ! -s "$f" ] || [ "$(jq 'length' "$f" 2>/dev/null || echo 0)" = "0" ]; then
    printf '（该版本窗口内无非致命异常）\n\n'; return 0
  fi
  printf '| Issue | 位置 | 异常 | 事件 | 影响 | 最新 |\n|---|---|---|---|---|---|\n'
  # 空标题也要渲染成「—」：iOS 存在 issue_title 为空的记录（实测 a7cb1856），
  # 空单元格会被读成「渲染坏了」。`// "—"` 挡不住空字符串，必须显式判空。
  jq -r '.[] | "| \(.issue_id[0:8]) | \(if (.title // "") == "" then "—" else .title end) | \(if (.subtitle // "") == "" then "—" else .subtitle end) | \(.n) | \(.users) | \(.latest) |"' "$f" 2>/dev/null || true
  printf '\n'
}
# ── 汇总段（change crash-impact-summary）：只回答三个问题 ──────────────
# 影响多少人 / 集中在哪 / 什么时候。⛔ 不给根因——维度聚合只能显示相关性，
# 与性能段「不出根因」是同一条硬约束。

# 块 A：影响多少人。集中度 = 事件 / 受影响安装。
sum_impact_rows() { # → CSV：平台,版本,受影响安装,受影响用户,崩溃事件,集中度
  local p v pn ev aff c u
  for p in ios and; do
    [ "$p" = ios ] && pn="iOS" || pn="Android"
    for v in $([ "$p" = ios ] && printf '%s' "$IOS_NEWEST" || printf '%s' "$AND_NEWEST"); do
      ev="$(mv_ "$p" "$v" crash.events)"; aff="$(mv_ "$p" "$v" crash.affected)"
      [ -n "$ev" ] || continue
      c="—"
      [ -n "$aff" ] && [ "$aff" != "0" ] && c="$(awk -v e="$ev" -v u="$aff" 'BEGIN{printf "%.1f", e/u}')"
      # 受影响用户数（change crash-affected-users）：⛔ **仅 iOS 有值**，Android 客户端不上报
      # user.id（实测 0/221）。Android 渲染「— 不上报」而**不是 0**——0 会被读成「没人受影响」，
      # 也不是留空——留空会被读成渲染坏了。⚠️ 与 iOS ANR 的「— 无此概念」语义不同，后缀必须区分。
      # ⛔ 与「受影响安装」**不可相加或相减**：两者是交叉的两套群体（实测前台子集出现过
      #    6 安装 / 7 用户，用户数反而更多）。
      u="$(mv_ "$p" "$v" crash.affected_users)"
      if [ "$p" = ios ]; then u="${u:-—}"; else u="— 不上报"; fi
      printf '%s,%s,%s,%s,%s,%s\n' "$pn" "$v" "${aff:-—}" "$u" "$ev" "$c"
    done
  done
}

# 块 B：集中在哪。两版 top N 完全一致时合并成一段并标注——稳态下这是常态，能大幅压缩版面。
# 收集某维度全部平台/版本的行 → CSV（供表格渲染；markdown 与 XML 共用同一份）。
# 用表而不是「小标题 + 项目符号」：内容本来就是表格数据，列对齐才能横向比较；
# 而且文档其余段都是带斑马纹的彩色表，裸 <p> 段落在视觉上也不统一。
dim_csv() { # $1=model|os → stdout: 平台,版本,取值,事件,影响安装,集中度[,崩溃率]
  local pk pn vers v f show_rate=0
  [ "$1" = os ] && show_rate=1
  for pp in "ios:iOS:$IOS_NEWEST" "and:Android:$AND_NEWEST"; do
    pk="${pp%%:*}"; rest="${pp#*:}"; pn="${rest%%:*}"; vers="${rest#*:}"
    plat_has_events "$pk" || continue
    for v in $vers; do
      f="$TMP/dim-$1-$pk-$v.csv"
      [ -s "$f" ] || continue
      csv2tsv < "$f" | awk -F'\t' -v pn="$pn" -v ver="$v" -v sr="$show_rate" -v minS="$DIM_MIN_SESSIONS" '
        NF>=6 {
          # 机型维度不给率（Android 机型碎片化，桶太小率不可靠）；系统版本样本不足时也不给
          rate = ($5 == "" || $4 == "" || $4+0 < minS) ? "—" : $5 "%"
          printf "\"%s\",\"%s\",\"%s\",\"%s\",\"%s\",\"%s\"", pn, ver, $1, $2, $3, $6
          if (sr) printf ",\"%s\"", rate
          printf "\n"
        }'
    done
  done
}
# 无分母维度的汇总行（change crash-screen-dimension）。
# ⛔ **不复用 dim_csv**：那份判 NF>=6 并读第 5 列作率，而无分母 CSV 只有 4 列——
#    套用只会静默拿到空表（NF>=6 不成立），不报错。列序差异见 qdim_nd 注释 ②。
dim_nd_csv() { # $1=维度名(screen) → stdout: "平台","版本","取值","事件","影响安装","集中度"
  local pk pn vers v f
  for pp in "ios:iOS:$IOS_NEWEST" "and:Android:$AND_NEWEST"; do
    pk="${pp%%:*}"; rest="${pp#*:}"; pn="${rest%%:*}"; vers="${rest#*:}"
    plat_has_events "$pk" || continue
    for v in $vers; do
      f="$TMP/dim-$1-$pk-$v.csv"
      [ -s "$f" ] || continue
      csv2tsv < "$f" | awk -F'\t' -v pn="$pn" -v ver="$v" 'NF>=4 {
        printf "\"%s\",\"%s\",\"%s\",\"%s\",\"%s\",\"%s\"\n", pn, ver, $1, $2, $3, $4
      }'
    done
  done
}

blame_csv() { # → 平台,版本,归因方,代码库,事件,影响安装
  local pk pn vers v f
  for pp in "ios:iOS:$IOS_NEWEST" "and:Android:$AND_NEWEST"; do
    pk="${pp%%:*}"; rest="${pp#*:}"; pn="${rest%%:*}"; vers="${rest#*:}"
    plat_has_events "$pk" || continue
    for v in $vers; do
      f="$TMP/blame-$pk-$v.csv"
      [ -s "$f" ] || continue
      csv2tsv < "$f" | awk -F'\t' -v pn="$pn" -v ver="$v" 'NF>=4 {
        o=$1
        if (o=="DEVELOPER") o="自家代码"; else if (o=="THIRD_PARTY") o="三方 SDK"; else if (o=="SYSTEM") o="系统"
        printf "\"%s\",\"%s\",\"%s\",\"%s\",\"%s\",\"%s\"\n", pn, ver, o, $2, $3, $4
      }'
    done
  done
}
# markdown 表渲染：$1=csv文件 $2=表头（逗号分隔）
md_csv_table() {
  if [ ! -s "$1" ]; then printf '（该窗口内无事件）\n\n'; return 0; fi
  printf '| %s |\n' "$(printf '%s' "$2" | sed 's/,/ | /g')"
  printf '|%s\n' "$(printf '%s' "$2" | awk -F, '{for(i=1;i<=NF;i++) printf "---|"}')"
  python3 -c "
import csv,sys
for r in csv.reader(open(sys.argv[1], encoding='utf-8')):
    print('| ' + ' | '.join(r) + ' |')" "$1"
  printf '\n'
}

plat_has_events() { # $1=plat键 → 0=有事件 1=无
  local v t=0
  for v in $([ "$1" = ios ] && printf '%s' "$IOS_NEWEST" || printf '%s' "$AND_NEWEST"); do
    t=$(( t + $(mv_ "$1" "$v" crash.events 2>/dev/null | grep -E '^[0-9]+$' || echo 0) ))
  done
  [ "$t" -gt 0 ]
}


# 块 C：什么时候。峰值（按一天中的第几小时汇总）与聚集（单个绝对小时桶占比）分开呈现——
# 合并会让常态的作息高峰被读成事故。
hours_peak() { # $1=plat $2=版本 → 「14:00 19 次 · 21:00 17 次」
  local f="$TMP/hours-$1-$2.csv"
  [ -s "$f" ] || { printf ''; return 0; }
  awk -F, 'NF>=4 {h[$2]+=$3} END{for(k in h) printf "%s\t%s\n", h[k], k}' "$f" \
    | sort -rn | sed -n 1,2p | awk -F'\t' '{printf "%s%s:00 %s 次", (NR>1?" · ":""), $2, $1}'
}
hours_cluster() { # $1=plat $2=版本 → 聚集提示（无则空）
  local f="$TMP/hours-$1-$2.csv"
  [ -s "$f" ] || { printf ''; return 0; }
  # 粗糙但稳健：最密集桶事件数 vs 均匀分布期望（总数 / 窗口小时数）。
  # ⛔ 不做统计检验——样本量在两百上下，任何显著性检验都会给出不可靠结论。
  # 双重门槛：既要显著高于期望（4 倍），也要绝对量够（>=5），否则「1 次 vs 期望 0.4 次」也会触发。
  awk -F, -v hrs="$((CRASH_DAYS * 24))" 'NF>=4 {t+=$3; if($3>mx){mx=$3; mb=$1}}
    END{ if(t>0 && mx>=5 && mx > 4*(t/hrs)) printf "⚠️ 存在时间聚集：%s 时段单小时 %d 次（占窗口内 %d 次的 %.0f%%）——集中爆发通常对应一次发版 / 配置推送 / 后端异常，值得回溯当时的变更", mb, mx, t, mx/t*100 }' "$f"
}

csv_table() { # $1=文件 $2=表头 $3=awk 格式
  if [ ! -s "$1" ]; then printf '（无数据）\n\n'; return 0; fi
  printf '%s\n' "$2"
  csv2tsv < "$1" | awk -F'\t' "$3"
  printf '\n'
}

# ── DocxXML 配色（日报 / 索引 / 周报共用，改一处全变）────────────────
XC_HEAD="${CRASH_REPORT_XC_HEAD:-light-blue}"       # 表头背景
XC_ZEBRA="${CRASH_REPORT_XC_ZEBRA:-light-gray}"     # 偶数行背景（单双行区分）
XC_HILITE="${CRASH_REPORT_XC_HILITE:-light-yellow}" # 最新版列表头

# ── DocxXML 渲染（文档要颜色只能走 XML；markdown 导入不支持颜色/高亮框）──
# 复用卡片那套 cell()/delta_of() 的判定与着色，只做标记转换，避免两套阈值逻辑漂移。
x() { sed -e 's|<font color=\([a-z]*\)>|<span text-color="\1">|g' -e 's|</font>|</span>|g'; }
xbold() { xesc | sed -E 's/\*\*([^*]+)\*\*/<b>\1<\/b>/g'; }   # 转义后把 **粗体** 换成 <b>：XML 里星号会原样显示
xesc() { python3 -c "import sys,html; sys.stdout.write(html.escape(sys.stdin.read(), quote=False))"; }
x_cell()  { cell "$1" "$2" "$3" | x; }
x_delta() { delta_of "$1" "$2" "$3" "$4" | x; }

# 版本对照表（每端一张）：表头灰底、最新版列蓝底，单元格颜色沿用阈值判定
xml_table() { # $1=plat $2=版本列 $3=V1 $4=V2
  local key label v first=1
  local n=0 bg
  printf '<table>\n<thead><tr><th background-color="%s">指标</th>' "$XC_HEAD"
  for v in $2; do
    if [ "$first" = 1 ]; then printf '<th background-color="%s">%s 最新</th>' "$XC_HILITE" "$v"; first=0
    else printf '<th background-color="%s">%s%s</th>' "$XC_HEAD" "$v" "$(perf_only_tag "$1" "$v")"; fi
  done
  [ -n "$4" ] && printf '<th background-color="%s">对比</th>' "$XC_HEAD"
  printf '</tr></thead>\n<tbody>\n'
  while IFS='|' read -r key label; do
    [ -n "$key" ] || continue
    n=$((n + 1)); bg=""; [ $((n % 2)) -eq 0 ] && bg=" background-color=\"$XC_ZEBRA\""
    printf '<tr><td%s>%s</td>' "$bg" "$label"
    for v in $2; do printf '<td%s>%s</td>' "$bg" "$(x_cell "$1" "$v" "$key")"; done
    [ -n "$4" ] && printf '<td%s>%s</td>' "$bg" "$(x_delta "$1" "$3" "$4" "$key")"
    printf '</tr>\n'
  done <<< "$ROW_DEFS"
  printf '</tbody>\n</table>\n'
}
# 环比表（XML）：日期说明放表外，表内只放数值；DoD/WoW 沿用 delta_cell 的红绿
xml_dodwow() { # $1=plat $2=版本
  local n=0 bg name today d w
  printf '<p><span text-color="gray">%s</span></p>\n' "$(dodwow_note "$1" "$2" | xesc)"
  printf '<table>\n<thead><tr>'
  printf '<th background-color="%s">指标</th><th background-color="%s">今日</th><th background-color="%s">DoD</th><th background-color="%s">WoW</th>' \
    "$XC_HEAD" "$XC_HILITE" "$XC_HEAD" "$XC_HEAD"
  printf '</tr></thead>\n<tbody>\n'
  while IFS='|' read -r name today d w; do
    [ -n "$name" ] || continue
    n=$((n + 1)); bg=""; [ $((n % 2)) -eq 0 ] && bg=" background-color=\"$XC_ZEBRA\""
    printf '<tr><td%s>%s</td><td%s>%s</td><td%s>%s</td><td%s>%s</td></tr>\n' \
      "$bg" "$(printf '%s' "$name" | xesc)" "$bg" "$(printf '%s' "$today" | xesc)" \
      "$bg" "$(printf '%s' "$d" | x)" "$bg" "$(printf '%s' "$w" | x)"
  done < <(dodwow_rows "$1" "$2")
  printf '</tbody>\n</table>\n'
  return 0
}

xml_issues() { # $1=plat $2=版本
  local f="$TMP/issues-$1-$2.json"
  if [ ! -s "$f" ] || [ "$(jq 'length' "$f" 2>/dev/null || echo 0)" = "0" ]; then
    printf '<p><span text-color="gray">该版本窗口内无致命崩溃事件</span></p>\n'; return 0
  fi
  : > "$TMP/iss-$1-$2.csv"
  jq -r '.[] | [.issue_id, (if (.title // "") == "" then "—" else .title end), (.n|tostring), (.users|tostring),
                (((( .n|tonumber ) / (if (.users|tonumber) == 0 then 1 else (.users|tonumber) end) * 10 | round) / 10)|tostring), .latest] | @tsv' \
    "$f" 2>/dev/null \
  | while IFS=$'\t' read -r fid ti n us cc la; do
      [ -n "$fid" ] || continue
      # 第 8 列是完整 32 位 id：**不显示**，只供渲染器构造链接（⛔ 不能用 8 位短 id 拼回去）
      printf '"%s","%s","%s","%s","%s","%s","%s","%s","%s","%s"\n' "${fid:0:8}" "$(tier_cell "$fid")" "$(life_tag "$fid")" "$(issue_state_cell "$fid")" "$ti" "$n" "$us" "$cc" "$la" "$fid" \
        >> "$TMP/iss-$1-$2.csv"
    done
  # ⚠️ 链接列规格里的 10 是**完整 32 位 id 的列号**：开关列插入时 8→9，分档列插入时 9→10——
  #    改漏不会报错，只会让每条链接指向「最新」列的内容（静默产出坏链接）。
  xml_csv_table "$TMP/iss-$1-$2.csv" 'Issue,分档,生命周期,开关,标题,事件,影响安装,集中度,最新' '1,2,3,4,5,6,7,8,9' "1:10:$(issue_url_prefix "$1")"
}
xml_nonfatal() { # $1=plat $2=版本
  local f="$TMP/nonfatal-$1-$2.json"
  if [ ! -s "$f" ] || [ "$(jq 'length' "$f" 2>/dev/null || echo 0)" = "0" ]; then
    printf '<p><span text-color="gray">该版本窗口内无非致命异常</span></p>\n'; return 0
  fi
  # 第 7 列是完整 32 位 id：不显示，只供渲染器构造链接
  jq -r '.[] | [.issue_id[0:8],
                (if (.title // "") == "" then "—" else .title end),
                (if (.subtitle // "") == "" then "—" else .subtitle end),
                (.n|tostring), (.users|tostring), .latest, .issue_id] | @csv' \
    "$f" 2>/dev/null > "$TMP/nf-$1-$2.csv" || true
  xml_csv_table "$TMP/nf-$1-$2.csv" 'Issue,位置,异常,事件,影响,最新' '1,2,3,4,5,6' "1:7:$(issue_url_prefix "$1")"
}
# CSV → 彩色表格。**结构标签不能转义、字段值必须转义**——早期版本把整行喂给 xesc，
# 结果 <tr><td> 全变成字面文本，飞书渲染出一张空表（2026-08-18 实测踩到）。
# $1=csv $2=逗号分隔表头 $3=列规格（"列号:后缀"，列号从 1 起）
# $4（可选）= 链接列规格 `<显示列号>:<完整id列号>:<URL前缀>`，缺省则行为与改造前**逐字节一致**。
# ⚠️ 单元格一律 html.escape，直接塞 <a> 会被转义成字面文本——所以链接必须由渲染器自己生成。
# ⛔ 只有显式传规格的调用点才产出链接；其余 9 个调用点一个字不变。
xml_csv_table() {
  if [ ! -s "$1" ]; then printf '<p><span text-color="gray">（无数据）</span></p>\n'; return 0; fi
  XC_HEAD="$XC_HEAD" XC_ZEBRA="$XC_ZEBRA" python3 - "$1" "$2" "$3" "${4:-}" <<'XMLPY'
import sys, csv, html, os
path, heads, spec = sys.argv[1], sys.argv[2].split(','), sys.argv[3].split(',')
linkspec = sys.argv[4] if len(sys.argv) > 4 else ''
link_disp = link_id = -1; link_pre = ''
if linkspec:
    _d, _i, link_pre = linkspec.split(':', 2)
    link_disp, link_id = int(_d) - 1, int(_i) - 1
head_bg, zebra = os.environ['XC_HEAD'], os.environ['XC_ZEBRA']
cols = []
for sp in spec:
    idx, _, suf = sp.partition(':')
    cols.append((int(idx) - 1, suf))
e = lambda t: html.escape(t, quote=False)
out = ['<table>', '<thead><tr>' + ''.join(
    '<th background-color="%s">%s</th>' % (head_bg, e(h)) for h in heads) + '</tr></thead>', '<tbody>']
n = 0
for row in csv.reader(open(path, newline='')):
    if not row or not any(f.strip() for f in row):
        continue
    n += 1
    bg = ' background-color="%s"' % zebra if n % 2 == 0 else ''
    tds = []
    for i, suf in cols:
        v = row[i].strip() if i < len(row) else ''
        if i == link_disp and link_id >= 0 and link_id < len(row) and row[link_id].strip():
            href = html.escape(link_pre + row[link_id].strip(), quote=True)
            tds.append('<td%s><a href="%s">%s</a>%s</td>' % (bg, href, e(v), e(suf)))
        else:
            tds.append('<td%s>%s%s</td>' % (bg, e(v), e(suf)))
    out.append('<tr>' + ''.join(tds) + '</tr>')
out += ['</tbody>', '</table>']
print('\n'.join(out))
XMLPY
}

step "生成日报文档"
# 技术诊断报错两张表：CSV 已在「技术诊断报错」一步算好（md / xml 两个渲染点共用，⛔ 不各算一遍）
DIAG_HEAD='平台,版本,签名,设备,用户,前 7 日均值,激增'
DIAG_NOTE="来源 app_diagnostic：$(diag_ph_note)。${DIAG_DAY} 全天（MYT），版本列同本报告其他按版本分列的表（最新 ${VERSION_COUNT} 版 + 主力补充列：iOS $(printf '%s' "$IOS_COLS" | tr '\n' ' ' | sed 's/ *$//') · Android $(printf '%s' "$AND_COLS" | tr '\n' ' ' | sed 's/ *$//')），按受影响设备降序取前 ${DIAG_TOP_N}。接口类 = api_result（物理请求）的 target × code，排除 2xx 与空 code；流程类 = diagnostic_id × reason，只取 tech_fail。设备按 user_pseudo_id（PostHog 里是同一个值 firebase_id）去重，用户按 user_id 去重（访客不计）。「前 7 日均值」是同平台同版本同签名的前 7 天均值。「激增」按签名级（跨平台、跨版本相加）判：≥${DIAG_DAILY_MIN} 台且 ≥${DIAG_DAILY_MULT}× 前 7 天均值；流程类未回测，不判。只给数字，不判断根因。"

REPORT="$STATE/reports/$DAY-daily.md"
{
  printf '# 崩溃 & 性能日报 · %s\n\n' "$DAY"
  printf '> **本报告只统计最新 %s 个版本**：iOS %s · Android %s\n' "$VERSION_COUNT" "$IOS_VER_SUM" "$AND_VER_SUM"
  # 性能段是完整日闭区间（无时刻），故不走 win_full 的双时区时刻串；崩溃/放量段口径未变仍走原样。
  printf '> 性能 %sd：**%s**（数据截止 %s）\n' "$PERF_DAYS" "$(win_days "$PERF_WIN_START" "$PERF_LCD" "$RUN_EPOCH" "$DATA_UNTIL")" "$DATA_UNTIL"
  printf '> 放量 %sd：**%s**\n' "$DAYS" "$(win_full "$RUN_EPOCH" "$TZ_LABEL" "$DAYS" "$ADOPTION_UNTIL")"
  printf '> 崩溃 %sd：**%s**\n' "$CRASH_DAYS" "$(win_full "$RUN_EPOCH" "$TZ_LABEL" "$CRASH_DAYS" "$CRASH_UNTIL")"
  printf '> iOS %s · Android %s\n' "$IOS_TOP_NOTE" "$AND_TOP_NOTE"
  printf '> 窗口起点 = 本次跑批时刻 − N 天（SQL 下界）；终点 = 该表实际取到的最新数据，两者之差即数据滞后。\n'
  printf '> 本次运行 %s · 审计 $STATE/audit/daily-%s.events.jsonl\n\n' "$RUN_ID" "$RUN_ID"

  # 首屏 = 三档（change crash-report-attention-tiers；spec「首屏只回答单一问题」）。
  # ⛔ 下方「一、汇总」及之后各段一个不少——卡片敢只放要点的前提正是文档保持完备。
  [ -z "$QFAIL_NOTE" ] || printf '> %s\n\n' "$QFAIL_NOTE"
  printf '## 今日要点\n\n'
  # 与周报同一骨架（用户 2026-12-21）：🚨 → 🔧 → 📋 → 👀
  printf '**🚨 紧急 · 开发要修**\n\n%s\n\n' "$TIER_MD_URGENT"
  printf '%s\n\n' "$FIX_BLOCK_PLAIN"
  printf '%s\n\n' "$TALLY_PLAIN"
  if [ -n "$TIER_MD_WATCH" ]; then printf '**👀 观察 · 今天不用动**\n\n%s\n\n' "$TIER_MD_WATCH"; fi
  if [ -n "$DRILL_MD" ]; then printf '**🔍 红灯下钻**\n\n%s\n\n' "$DRILL_MD"; fi
  printf '> 分档规则：%s\n\n' "🚨 = 复发且近 ${CRASH_DAYS} 天仍有事件 / 新增·回归 ≥${TIER_NEW_MIN} 台 / 长期 ≥${TIER_LONG_MIN} 台 / 崩溃率·ANR 红档 / 性能近 ${PERF_REGRESS_DAYS} 天比上一版差 ≥${PERF_REGRESS_PCT}%；🔧 = 有修复提交的 issue（复发、已修未发版逐条列出）；其余 👀。台数 = 报告版本内 FATAL 受影响安装。"

  printf '## 一、汇总\n\n'
  if [ -n "$QFAIL_NOTE" ] && [ -z "$SUMMARY_MD" ]; then printf '取到的指标没有超阈值\n\n'; else printf '%s\n\n' "$STATUS_MD"; fi
  [ -n "$VERSION_NOTES_MD" ] && printf '%s\n' "$VERSION_NOTES_MD"
  verdict_line ios "iOS" "$IOS_V1" "$IOS_V2"
  verdict_line and "Android" "$AND_V1" "$AND_V2"
  printf '\n%s\n\n' "$CF_ALL_LINE"

  printf '### 影响多少人\n\n'
  printf '| 平台 | 版本 | 受影响安装 | 受影响用户 | 崩溃事件 | 集中度 |\n|---|---|---|---|---|---|\n'
  sum_impact_rows | awk -F, '{printf "| %s | %s | %s | %s | %s | %s |\n",$1,$2,$3,$4,$5,$6}'
  # ⛔ 字面文本走 `printf '%s\\n' "…"`，**不可放进格式串**——文案里的 `96.6%` / `0%` 会被
  #    printf 当成格式符，报 `invalid format character` 并触发 ERR trap 发告警（2026-08-24 实测）。
  printf '%s\n' '> **受影响用户**（`user.id` 去重）**仅 iOS 可得**——实测 iOS 覆盖 96.6%、**Android 0%**（客户端不上报），故 Android 渲染「— 不上报」。⛔ 与「受影响安装」**不可相加或相减**：两者是交叉的两套群体（实测前台子集出现过 6 安装 / 7 用户，用户数反而更多）。⛔ **无用户崩溃率**——会话表无任何用户标识，用户分母不存在；⚠️ 也**不可与 Firebase 控制台首屏的受影响用户数对照**（口径与窗口均不同）。'
  printf '\n> 集中度 = 事件 / 受影响安装。9 次崩溃影响 1 台设备（9.0）与 14 次影响 7 台（2.0）严重度完全不同，\n'
  printf '> 而只看事件数两者长得一样。\n\n'

  printf '### 集中在哪\n\n'
  printf '> **本节口径 = FATAL + ANR**（影响面需覆盖卡死，ANR 事件量与崩溃持平）——与上表「影响多少人」\n'
  printf '> （仅 FATAL）**不可直接相加对照**；对照控制台需把事件类型勾成「崩溃 + ANR」。\n'
  printf '> **机型只给绝对数**：Android 机型碎片化，单机型会话量太小（实测最大桶 75 会话），率不可靠。\n'
  printf '> **未除以装机量，不代表该机型更易崩。** 系统版本维度桶足够大，给崩溃率。\n'
  printf '> ⛔ 维度分布只显示相关性，**不是根因**——需要钻取确认，见周报。\n\n'
  printf '**机型**\n\n'
  dim_csv model > "$TMP/sum-dim-model.csv"
  md_csv_table "$TMP/sum-dim-model.csv" '平台,版本,机型,事件,影响安装,集中度'
  printf '**系统版本**\n\n'
  dim_csv os > "$TMP/sum-dim-os.csv"
  md_csv_table "$TMP/sum-dim-os.csv" '平台,版本,系统版本,事件,影响安装,集中度,崩溃率'

  printf '**页面**（崩溃发生时所在页面）\n\n'
  dim_nd_csv screen > "$TMP/sum-dim-screen.csv"
  md_csv_table "$TMP/sum-dim-screen.csv" '平台,版本,页面,事件,影响安装,集中度'
  printf '> ⛔ **本维度只给绝对数，不给崩溃率**——`firebase_sessions` 表无页面字段，页面级会话分母**不存在**（不是暂时没做）。事件多的页面通常只是访问量大的页面。\n'
  printf '> ⚠️ 口径按端不同：**Android = FATAL + ANR，iOS = NON_FATAL**。iOS 近 60 天仅 5 次致命崩溃，按致命口径这张表只有一行——**两端此表不可并读为同一指标**。\n'
  printf '> ⚠️ `(未知)` 是取不到页面的事件，**照常参与排序不予丢弃**；ANR 的页面覆盖率最低（应用卡死时 custom key 写入本身也受影响）。\n'
  printf '> ⚠️ iOS 侧存在 UIKit 内部窗口（如 `UITrackingElementWindowController`），**不是业务页面**，埋点取值口径待与客户端确认前照实呈现、不做过滤。\n\n'
  printf '**归因（责任帧属于谁）**\n\n'
  printf '> ⛔ 归因方标识的是崩溃栈中**被判定为责任帧的那一帧属于谁**，**不是「谁触发了这次崩溃」**。\n'
  printf '> 归因方是「系统」或「三方」**不等于非自家问题**——实测存在「系统帧 + 自家包名」的组合，\n'
  printf '> 那是系统帧被自家代码调用。归因方与代码库必须一起读。\n\n'
  blame_csv > "$TMP/sum-blame.csv"
  md_csv_table "$TMP/sum-blame.csv" '平台,版本,归因方,代码库,事件,影响安装'

  printf '### 什么时候\n\n'
  # 遍历最新 N 版而非只看 V1：新版刚放量时事件数可能个位数（实测 1.5.4 只有 2 次），
  # 只看它会漏掉真正有量的主力版本（1.5.3 有 73 次）。
  for pp in "ios:iOS:$IOS_NEWEST" "and:Android:$AND_NEWEST"; do
    pk="${pp%%:*}"; rest="${pp#*:}"; pn="${rest%%:*}"; vers="${rest#*:}"
    for v in $vers; do
      peak="$(hours_peak "$pk" "$v")"; clu="$(hours_cluster "$pk" "$v")"
      [ -n "$peak" ] || continue
      printf -- '- **%s %s** 峰值时段（+08）：%s\n' "$pn" "$v" "$peak"
      [ -n "$clu" ] && printf -- '  - %s\n' "$clu"
    done
    plat_has_events "$pk" || printf -- '- **%s**：窗口内无事件\n' "$pn"
  done
  printf '\n> 峰值是**常态分布**的描述（作息高峰），聚集才是**异常**信号。两者分开呈现——合并会让常态被读成事故。\n\n'

  printf '## 二、版本对照\n\n'
  printf '### iOS · %s\n\n' "$IOS_VER_SUM"
  md_table_doc ios "$IOS_COLS" "$IOS_V1" "$IOS_V2"
  printf '\n### Android · %s\n\n' "$AND_VER_SUM"
  md_table_doc and "$AND_COLS" "$AND_V1" "$AND_V2"
  printf '\n'

  printf '## 三、明细\n\n### 崩溃 issue（按版本）\n\n'
  printf '> **本表已改为按「影响安装」排序**（原按事件数）：事件数相同的两个 issue 影响面可能差一个数量级，\n'
  printf '> 排在第一位的会被当成最该修的。集中度 = 事件 / 影响安装，高集中度往往是单设备或特定环境反复触发。\n\n'
  for v in $IOS_COLS; do printf '**iOS %s**\n\n' "$v"; issues_table ios "$v"; done
  for v in $AND_COLS; do printf '**Android %s**\n\n' "$v"; issues_table and "$v"; done
  printf '### 非致命异常（按版本）\n\n'
  printf '> 两端数量级**不可比**：非致命异常由客户端主动上报（`recordError` / `recordException`），\n'
  printf '> 覆盖多少取决于埋了多少收口点，不代表哪一端更稳。\n'
  printf '> iOS 的「位置」列恒为 Crashlytics SDK 包装帧，判读请看「异常」列。\n\n'
  for v in $IOS_COLS; do printf '**iOS %s**\n\n' "$v"; nonfatal_table ios "$v"; done
  for v in $AND_COLS; do printf '**Android %s**\n\n' "$v"; nonfatal_table and "$v"; done
  printf '### 性能（按版本）\n\n'
  for pv in $(printf 'ios %s\n' $IOS_COLS | tr ' ' ':') $(printf 'and %s\n' $AND_COLS | tr ' ' ':'); do
    p="${pv%%:*}"; v="${pv##*:}"
    [ "$p" = ios ] && pn="iOS" || pn="Android"
    # 停更时三张表全空，逐张打「（无数据）」会被读成「这版没样本」。直接说清是数据源断更。
    if [ -n "$(perf_stale_of "$p")" ]; then
      printf '**%s %s** · ⚠️ 数据未同步：性能表已停更 %s 天（截至 %s）\n\n' \
        "$pn" "$v" "$(perf_stale_of "$p")" "$(perf_max_of "$p")"
      continue
    fi
    printf '**%s %s** · 启动与自定义 trace\n\n' "$pn" "$v"
    csv_table "$TMP/traces-$p-$v.csv" '| trace | 次数 | P50 | P95 |
|---|---|---|---|' '{printf "| %s | %s | %s ms | %s ms |\n",$1,$2,$3,$4}'
    printf '**%s %s** · 页面渲染（慢帧 >16ms · 冻结 >700ms）\n\n' "$pn" "$v"
    csv_table "$TMP/screens-$p-$v.csv" '| 页面 | 样本 | 慢帧率 | 冻结帧率 | P50 停留 |
|---|---|---|---|---|' '{printf "| %s | %s | %s%% | %s%% | %s s |\n",$1,$2,$3,$4,$5}'
    printf '**%s %s** · 自家 API 网络\n\n' "$pn" "$v"
    csv_table "$TMP/net-$p-$v.csv" '| 接口 | 次数 | P50 | P95 | 错误率 |
|---|---|---|---|---|' '{printf "| %s | %s | %s ms | %s ms | %s%% |\n",$1,$2,$3,$4,$6}'
  done

  printf '### 版本放量（**全版本口径**，与上方版本级指标不可比）\n\n'
  printf '> 崩溃数为 0 可能是修好了、也可能是没人用——没有这个分母就分不清。\n'
  printf '> 本表刻意不做版本过滤：要回答「盘子里还剩多少旧版本」。\n\n'
  for ps in "iOS:$SESS_IOS" "Android:$SESS_AND"; do
    pn="${ps%%:*}"; tbl="${ps##*:}"
    printf '**%s**\n\n' "$pn"
    if [ -z "$tbl" ]; then printf '（sessions 表尚未同步）\n\n'; continue; fi
    rows="$(trap - ERR; bqq csv "$(q_render sessions-by-version.sql TABLE="$tbl" DAYS="$DAYS")" \
      | tail -n +2)" || true
    if [ -z "$rows" ]; then printf '（⚠️ 数据未同步）\n\n'; else
      printf '| 版本 | 会话 | 设备 | 最新数据 |\n|---|---|---|---|\n'
      printf '%s\n' "$rows" | awk -F, '{printf "| %s | %s | %s | %s |\n",$1,$2,$3,$4}'
      printf '\n'
    fi
  done

  printf '## 四、环比与口径\n\n### 同版本环比（DoD/WoW，天级单日值）\n\n'
  for v in $IOS_NEWEST; do printf '**iOS %s**\n\n' "$v"; dodwow_block ios "$v"; printf '\n'; done
  for v in $AND_NEWEST; do printf '**Android %s**\n\n' "$v"; dodwow_block and "$v"; printf '\n'; done
  printf '### 口径\n\n'
  printf -- '- **版本过滤**：崩溃 / 性能 / 放量核心指标全部只统计最新 %s 个版本；版本清单来自 `firebase_sessions` 活表，按版本号取最新（非会话量）。会话量 top2 不在其中时补「主力」列。\n' "$VERSION_COUNT"
  printf -- '- **崩溃**：BigQuery `firebase_crashlytics` 事件级（含已关闭 issue，不受 issue 开关状态影响）。\n'
  printf -- '- **崩溃率**：事件数 / 会话数；分母为 0 显示「无法计算」。与 Crash-free 互补——前者答「崩溃有多频繁」，后者答「多少会话是干净的」。\n'
  printf -- '- **Crash-free 会话率**：1 − 崩溃会话数 / 会话数，只计致命崩溃（ANR 与非致命各有自己的行）。同一会话崩多次只计一次。\n'
  printf -- '  - ⚠️ **会话**口径，与 Firebase 控制台首屏、应用商店的**用户**口径**不同，不可直接对照**。\n'
  printf -- '  - ⚠️ 用户口径只有**全版本**的，取自 Firebase（= 看板顶部那个数，近 7 天）；分版本的算不出：两个数据源的用户标识不同源（`installation_uuid` 64 字符十六进制 vs `instance_id` 22 字符 base64url，实测关联 0 行）。\n'
  printf -- '  - ⚠️ 本值为**下界估计**：分子分母取自两张表，未出现在会话表里的崩溃会话仍计入分子，故真实值**不低于**所示数字。\n'
  printf -- '- **慢帧 / 冻结**：帧级占比（单帧 >16ms / >700ms），「最差页」慢帧、冻结各取各的：窗口内该比率最高的页面（样本 ≥20 次）。\n'
  printf -- '- **数据缺失三态**：`表未同步`（表不存在）/ `数据未同步`（表整体无数据）/ `该版本无数据`（表有数据但该版本 0 行，新版在滞后的性能表里属常态）。\n'
  printf -- '- **环比**：卡片「对比」列 = 最新版 − 上一版；本节 DoD/WoW = 同版本天级单日值。两者口径不同，不可混读。\n'
  printf -- '- **ANR**：仅 Android（iOS 系统层无此概念，数据源不产出该 `error_type`；iOS 的卡顿信号见冻结率与慢帧）。ANR 率 = ANR 事件数 / 会话数，与崩溃率同分母、内部可比；**与 Google Play 的「用户感知 ANR 率」（日活用户分母）口径不同，不可直接对照商店门槛判定是否达标**。\n'
  printf -- '- **NON_FATAL**：双端数字**不可比**——非致命异常由客户端主动上报（`recordError` / `recordException`），覆盖多少取决于埋了多少收口点，不代表哪一端更稳。\n'
  printf -- '- **error_type 三类**：`is_fatal = TRUE` 等价于 `error_type = FATAL`；ANR 与 NON_FATAL 的 `is_fatal` 均为 FALSE，故崩溃次数 / 崩溃率 / 受影响安装三项**不含**这两类，各自单独成行。\n'
  printf '## 五、技术诊断报错（%s）\n\n' "$DIAG_DAY"
  if [ "$DIAG_OK" != 1 ]; then
    printf '> ⚠️ **取数失败**：本节今日缺失——⛔ 不是「无报错」。详见日志与审计事件 `diag`。\n\n'
  else
    printf '> %s\n\n' "$DIAG_NOTE"
    [ "$DIAG_VERS" = '{"IOS":[],"ANDROID":[]}' ] && printf '> ⚠️ **版本集不可得**（最新版本清单为空），下面两张表为空不代表「无报错」。\n\n'
    printf '### 接口类（target × code）\n\n'; md_csv_table "$TMP/diag-api.csv" "$DIAG_HEAD"
    printf '### 流程类（diagnostic_id × reason）\n\n'; md_csv_table "$TMP/diag-flow.csv" "$DIAG_HEAD"
  fi
  printf '\n---\n本报告自动生成，不含根因与修复方案。需要定位请跑 `firebase-crash-triage`。\n'
} > "$REPORT"
echo "--- 报告已生成：$REPORT ---"

if [ "$DRY_RUN" = "1" ]; then
  echo; echo "──────── DRY RUN · 卡片预览（不会发送）────────"
  printf '%s\n' "$CARD"
  echo "──────────────────────────────────────────────"
  mkdir -p "$STATE/publish"
  printf '%s\n' "$CARD_JSON" > "$STATE/publish/card.json"
  jq empty "$STATE/publish/card.json" && echo "  ✅ card.json 合法（jq empty 通过）"
  echo "  card.json 字节数：$(wc -c < "$STATE/publish/card.json" | tr -d ' ')，表格 $(card_tables "$CARD_JSON") 张"
  echo "（完整报告见 $REPORT · 快照与历史未写入，不影响明日基准）"
  audit run.end "" '{"ok":true,"dry_run":true}'
  RUN_COMPLETED=1; exit 0   # 合法提前退出，必须置哨兵
fi

# ── 索引页：跟踪表随每日数据变化，整份重建而非局部改块（局部改易错且难回滚）──
# 日报 URL 由 agent 建完文档后回填（__DAILY_URL__ 占位符）；台账入口是固定 URL 直链（${LEDGER_URL}），
# 周报归档 URL 来自 $STATE/ledger/weekly-index.jsonl（L2 每次追加一行，本页倒序渲染）。
build_index() {
  # 索引页渲染中间产物落跑批目录（不落 $STATE 顶层）：manifest 把这个路径交给 deliver.sh，
  # 而 $STATE/publish 下次跑批即被 rm -rf，runs/<日期>/ 留 30 天——补投时文件还在。
  local f="$TMP/index-render.md"
  # 报告归档：日报与周报统一记在一份 JSONL 里（{type,day,url,...}），由 deliver.sh 在文档建成后追加。
  # 不可再生（存的是飞书文档 URL，飞书端无法枚举本 bot 文档），所以放仓库里由 git 兜底。
  # ARCHIVE_LEGACY 是改成统一格式前的周报归档，读时合并进来，避免历史断链
  # （2.8 起本地源移入 $STATE/ledger/，与 LEDGER.md 同批迁移，仓库内不再保留）。
  local ARCH="$ARCHIVE_FILE" LEGACY="$STATE/ledger/weekly-index.jsonl"
  local ALL="$TMP/archive-merged.jsonl"
  : > "$ALL"
  [ -s "$LEGACY" ] && jq -c '. + {type:"weekly"}' "$LEGACY" >> "$ALL" 2>/dev/null
  [ -s "$ARCH" ] && cat "$ARCH" >> "$ALL"
  local LATEST_WEEKLY_DAY="" LATEST_WEEKLY_URL="" v
  if [ -s "$ALL" ]; then
    LATEST_WEEKLY_DAY="$(jq -rs 'map(select(.type=="weekly")) | last | .day // empty' "$ALL" 2>/dev/null)"
    LATEST_WEEKLY_URL="$(jq -rs 'map(select(.type=="weekly")) | last | .url // empty' "$ALL" 2>/dev/null)"
  fi
  {
    printf '# Dino 崩溃跟踪 · 索引\n\n'
    printf '> 本页自动生成，请勿手工编辑（每日 L1 运行时整份重建）。\n'
    printf '> 崩溃处置结论沉淀在台账（见下方文档入口），台账由 L2 周报独占产出，本页不再同步镜像。\n'
    printf '> 最后更新：%s · 日报口径：最新 %s 个版本（iOS %s · Android %s）\n' "$DAY" "$VERSION_COUNT" "$IOS_VER_SUM" "$AND_VER_SUM"
    printf '> iOS %s · Android %s\n\n' "$IOS_TOP_NOTE" "$AND_TOP_NOTE"
    printf '## 📍 文档入口\n\n| 文档 | 说明 | 维护 |\n|---|---|---|\n'
    printf '| 📄 [崩溃 & 性能日报（今日）](__DAILY_URL__) | 每日数据快照（最新 %s 版：崩溃/性能/放量） | 自动（L1） |\n' "$VERSION_COUNT"
    if [ -n "$LATEST_WEEKLY_URL" ]; then
      printf '| 📊 [崩溃周报（%s）](%s) | 每周变化播报 + 主力版本放量 | 自动（L2） |\n' "$LATEST_WEEKLY_DAY" "$LATEST_WEEKLY_URL"
    else
      printf '| 📊 崩溃周报 | 每周变化播报（暂无，L2 首跑后出现） | 自动（L2） |\n'
    fi
    printf '| 📒 [崩溃专项台账 LEDGER](%s) | 处置结论、风险分级、变更时间线 | 自动（L2 独占产出） |\n\n' "$LEDGER_URL"
    printf '## 🧭 导航\n\n'
    printf '本页所在父目录下有 `L1 日报` / `L2 周报` 两个子目录：按日期查找某天的历史报告去对应子目录翻，\n'
    printf '本页与台账固定在父目录根部（原地覆盖，链接永久不变）。\n\n'
    printf '## 🔥 今日概览（版本级）\n\n| 平台 | 版本 | 崩溃 | 崩溃率 | 启动 P50 | 慢帧最差页 |\n|---|---|---|---|---|---|\n'
    for v in $IOS_COLS; do
      printf '| iOS | %s | %s | %s | %s | %s |\n' "$v" \
        "$(cell ios "$v" crash_count | sed -e 's|<font color=[a-z]*>||g' -e 's|</font>||g')" \
        "$(cell ios "$v" crash_rate  | sed -e 's|<font color=[a-z]*>||g' -e 's|</font>||g')" \
        "$(cell ios "$v" start_p50)" "$(cell ios "$v" slow_worst | sed -e 's|<font color=[a-z]*>||g' -e 's|</font>||g')"
    done
    for v in $AND_COLS; do
      printf '| Android | %s | %s | %s | %s | %s |\n' "$v" \
        "$(cell and "$v" crash_count | sed -e 's|<font color=[a-z]*>||g' -e 's|</font>||g')" \
        "$(cell and "$v" crash_rate  | sed -e 's|<font color=[a-z]*>||g' -e 's|</font>||g')" \
        "$(cell and "$v" start_p50)" "$(cell and "$v" slow_worst | sed -e 's|<font color=[a-z]*>||g' -e 's|</font>||g')"
    done
    printf '\n## 🐞 跟踪中的 issue（**全版本口径**，来自 Firebase MCP OPEN 列表）\n\n'
    printf '> 本段与上方版本级数据口径不同：MCP `topIssues` 无版本过滤能力，且只返回 OPEN issue。\n'
    printf '> 它的用途是修复状态反查（`fix_commit`），不用于判断当前版本质量。\n\n'
    # iOS 有「提交带 Crashlytics issue ID」硬规则（crash-prevention），null ⇒ 未修，可信。
    # Android **也在用这个约定**——⛔ 旧注释「无此约定（2026-08-07 核实：全仓 0 处 32 位 hex
    # 引用）」是**已订正的过期结论**：那次核查只认 `[crash:<8位>]` 一种写法，而实际在用的是
    # `Crashlytics: <32位>`（写在 subject）。2026-09-05 在生产机业务仓复核：Android 近 90 天
    # 4 条（85c581ed / a34175e5 / ce481263 / fa48b2eb），iOS 1 条（写在 body）。
    # ⚠️ 但 Android 侧**没有强制规则**（iOS 由 crash-prevention skill 定为硬规则），采用是自发的，
    #    所以 null 在两端含义不同：iOS null ⇒ 未修；Android null ⇒ **提交信息里没找到**，
    #    既可能未修、也可能修了没写 id。⛔ 因此 Android 不渲染「🔴 未修」——那是过度断言；
    #    但**找到时必须显示出来**，写死 — 会把真实的修复记录一并丢掉（本次修的就是这个）。
    # 修复状态（change crash-fix-release-status）：反扫 + 发版判定命中的 issue 显示「commit · 状态」，
    # 状态文案只走 fix_mark（全仓唯一定义）；未命中的保持模型反查的 commit / 两端各自的空值写法。
    # ⚠️ 图例早就写着「代码已修·未发版 / 已发版·观察中」，此前却没有任何代码产出它们——图例描述的东西表里看不到。
    local _ix_fm='{}' _ix_id _ix_c _ix_st _ix_rc _ix_old _ix_ver _ix_state
    if [ -s "${FIXMAP_L1:-}" ]; then
      while IFS=$'\t' read -r _ix_id _ix_c _ix_st _ix_rc _ix_old _ix_ver; do
        [ -n "$_ix_id" ] || continue
        _ix_state="$(jq -r '.state // ""' "$STATE/issues/$_ix_id.json" 2>/dev/null || true)"
        _ix_fm="$(jq -c --arg id "$_ix_id" --arg v "$_ix_c · $(fix_mark "$_ix_st" "$_ix_rc" "$_ix_old" "$_ix_state" "$_ix_ver")" \
                  '. + {($id): $v}' <<<"$_ix_fm")"
      # ⛔ 不得输出空字段：IFS=制表符会合并连续空字段、让后续字段左移
      done < <(jq -r '(.mapped // {}) | to_entries[] | [.key, .value.commit, .value.status,
                       (.value.release_check // "ok"), ((.value.old_build_events // 0) | tostring),
                       ((.value.verified // false) | tostring)] | @tsv' \
                 "$FIXMAP_L1" 2>/dev/null || true)
    fi
    jq -r --arg ipre "$(issue_url_prefix ios)" --arg apre "$(issue_url_prefix android)" --argjson fm "$_ix_fm" \
       '"### iOS\n\n| Issue | 标题 | 事件 | 修复提交 |\n|---|---|---|---|\n" +
           ((.ios // []) | map("| [\(.id[0:8])](\($ipre)\(.id)) | \(.title) | \(.events) | \($fm[.id] // .fix_commit // "🔴 未修") |") | join("\n")) +
           "\n\n### Android\n\n| Issue | 标题 | 事件 | 修复提交 |\n|---|---|---|---|\n" +
           ((.android // []) | map("| [\(.id[0:8])](\($apre)\(.id)) | \(.title) | \(.events) | \($fm[.id] // .fix_commit // "—") |") | join("\n"))' \
      "$CRASH_JSON" 2>/dev/null || printf '（本次崩溃数据抓取失败）'
    printf '\n\n> **两端的「—」/「🔴 未修」含义不同**：iOS 有「提交必须带 Crashlytics issue ID」的硬规则，\n'
    printf '> 找不到即判「未修」；Android 采用同一约定但**非强制**（近 90 天 4 条），故 null 只渲染为「—」，\n'
    printf '> 意为**提交信息里没找到**——不等于未修，也可能是修了没写 id。其确切修复情况以每周 triage 的语义分析为准。\n'
    printf '\n\n## 🗂 报告归档\n\n'
    printf '> 日报与周报统一归档在本页。**今天这份的链接在最上方「文档入口」**——归档表记的是已投递过的历史，\n'
    printf '> 今日条目在本轮投递完成后写入，明天出现在这里。\n\n'
    printf '### 日报（最近 %s 天）\n\n' "$ARCHIVE_DAILY_KEEP"
    if [ -s "$ALL" ] && [ "$(jq -rs 'map(select(.type=="daily")) | length' "$ALL" 2>/dev/null)" != "0" ]; then
      printf '| 日期 | 报告 | 版本 |\n|---|---|---|\n'
      jq -rs --argjson k "$ARCHIVE_DAILY_KEEP" \
        'map(select(.type=="daily")) | reverse | .[:$k] | .[] | "| \(.day)\(if .at then " " + .at else "" end) | [打开](\(.url)) | \(.versions // "—") |"' "$ALL"
    else
      printf '（暂无归档，本轮投递后出现）\n'
    fi
    printf '\n### 周报\n\n'
    if [ -s "$ALL" ] && [ "$(jq -rs 'map(select(.type=="weekly")) | length' "$ALL" 2>/dev/null)" != "0" ]; then
      # 列名不写「OPEN」：数据源 2026-08-20 起是 BigQuery 事件级，含已关闭 issue。
      printf '| 日期 | 报告 | iOS issue | Android issue |\n|---|---|---|---|\n'
      jq -rs 'map(select(.type=="weekly")) | reverse | .[] | "| \(.day)\(if .at then " " + .at else "" end) | [打开](\(.url)) | \(.ios // "—") | \(.android // "—") |"' "$ALL"
    else
      printf '（暂无归档，L2 首次运行后出现）\n'
    fi
    printf '\n## 📖 修复状态图例\n\n| 标记 | 含义 | 判据（自动推导） |\n|---|---|---|\n'
    printf '| 🔴 未修 | 代码里找不到修复（仅 iOS，见上方说明） | `git log --grep=<issueId>` 无结果 |\n'
    printf '| ⚠️ 复发 | 含修复的包上仍有新事件——修复可能无效 | 修复提交之后，含修复的包上有事件 |\n'
    printf '| 📦 已发版待验 | 含修复的包已上线，其上无新事件；「旧包仍崩 N 次」是未升级用户 | iOS：修复后首次出现的上架包；Android：修复进了 main 或 V* 发版标签 |\n'
    printf '| 🟢 已验证 | 已发版待验满 %s 天，含修复的包上仍 0 事件 | 流水线历史里首次判成已发版待验的日子算起 |\n' "$FIX_VERIFY_DAYS"
    printf '| 🛠️ 已修未发版 | 修复已提交，含修复的包尚未上线 | 上一行的「已上线」判据不成立 |\n'
    printf '| ❔ 发版判定不可得 | 本轮取数失败，沿用只比时间的结果 | 取数恢复后自动改判 |\n'
    printf '\n---\n数据源：BigQuery Crashlytics（事件级·版本过滤）+ Firebase Crashlytics（OPEN 对照·全版本）+ BigQuery Performance · 由 crash-daily.sh 自动生成\n'
  } > "$f"
  echo "$f"
}

# ── 日报 XML 文档（有颜色的那一份；markdown 版保留作回退与调试）──
# 三档 → DocxXML 高亮框（链接与转义都在 jq 里做：@html 转义正文，href 用完整 id 构造的控制台 URL）
tier_xml_paras() { # $1=档(urgent|release|watch)
  local emoji bg ttl items metric=""
  case "$1" in
    urgent)  emoji="🚨"; bg="light-red";    ttl="紧急 · 开发要修";;
    *)       emoji="👀"; bg="light-blue";   ttl="观察 · 今天不用动";;
  esac
  items="$(printf '%s' "$TIERS_JSON" | jq -r --arg t "$1" "$(issue_card_defs)"'.[] | select(.tier == $t)
    | "  <p><b>" + ((if .plat == "ios" then "iOS" else "Android" end) + " · " + (if (.title // "") == "" then "（标题未取到）" else .title[0:48] end) | @html) + "</b> "
      + (if (.url // "") != "" then "<a href=\"" + (.url | @html) + "\">" + .id[0:8] + "</a>" else .id[0:8] end)
      + " — " + (.why | @html)
      + (if $t == "release" and (.fix_subject // "") != "" then "（修复：" + (.fix_subject | @html) + "）" else "" end)
      + (if $t == "watch" then "<span text-color=\"gray\">（次数 24时/7天/30天：" + winbrief + "）</span>"
         elif .win == null and (.by_ver // "") != "" then "<span text-color=\"gray\">（" + (.by_ver | @html) + "）</span>" else "" end)
      + (if $t == "urgent" and (.owner_mod // "") != "" then "<span text-color=\"gray\">（👤 " + ((.owner_mod + " · " + .owner_src + (if (.owner_id // "") == "" then " · 负责人未配置" else "" end)) | @html) + "）</span>" else "" end)
      + "</p>"
      + (if $t != "urgent" then "" elif .win == null then "\n  <p><span text-color=\"gray\">" + winmiss + "</span></p>"
         else (winlines | map("\n  <p>" + (gsub("\\*\\*"; "") | @html) + "</p>") | join("")) end)' 2>/dev/null || true)"
  [ "$1" = urgent ] && metric="$(printf '%s' "$TIER_METRIC" | jq -r '.[] | "  <p><b>" + (.title | @html) + "</b> — " + (.tag | @html) + "：" + (.why | @html) + "</p>"' 2>/dev/null || true)"
  if [ -z "$items" ] && [ -z "$metric" ]; then
    [ "$1" = urgent ] || return 0
    if [ -n "$QFAIL_NOTE" ]; then emoji="❗"; bg="light-yellow"; else emoji="✅"; bg="light-green"; fi
    printf '<callout emoji="%s" background-color="%s">\n  <p><b>%s</b></p>\n</callout>\n' "$emoji" "$bg" "${NO_URGENT#* }"
    return 0
  fi
  printf '<callout emoji="%s" background-color="%s">\n  <p><b>%s</b></p>\n' "$emoji" "$bg" "$ttl"
  [ -n "$items" ] && printf '%s\n' "$items"
  [ -n "$metric" ] && printf '%s\n' "$metric"
  printf '</callout>\n'
  return 0
}
# 🔧 修复进度 → DocxXML（与卡片同一份 FIX_BLOCK，⛔ 不另筛条目）：黄色高亮框，原「⏳ 等发版」框的位置
fix_block_xml() {
  printf '<callout emoji="🔧" background-color="light-yellow">\n'
  printf '%s' "$FIX_BLOCK" | jq -r '
    "  <p><b>修复进度</b>" + (if .scope != "" then " <span text-color=\"gray\">" + (.scope | @html) + "</span>" else "" end) + "</p>",
    (.lines[] | "  <p>" + (.t | gsub("\\*\\*"; "") | @html) + "</p>"),
    (if (.vlist | length) > 0 then "  <p>该关未关明细："
       + ([ ("ios", "android") as $p | [ .vlist[] | select(.plat == $p)
              | if (.url // "") != "" then "<a href=\"" + (.url | @html) + "\">" + .id[0:8] + "</a>" else .id[0:8] end ]
            | select(length > 0) | (if $p == "ios" then "iOS " else "Android " end) + join("、") ] | join("　")) + "</p>" else empty end),
    (.prows[] | "  <p>" + ((if .plat == "ios" then "iOS" else "Android" end) | @html) + " "
       + (if (.url // "") != "" then "<a href=\"" + (.url | @html) + "\">" + .id[0:8] + "</a>" else .id[0:8] end)
       + " " + (.mark | @html) + " — " + ((.subject + " · " + .commit) | @html) + "</p>")' 2>/dev/null || true
  printf '</callout>\n'
  return 0
}
# 问题盘点 → DocxXML（change crash-report-issue-tally）：数字取 DAILY_TALLY，⛔ 不另算；表头、脚注文案与卡片同源（tally_md）
tally_xml() {
  local _sc _ft
  if [ -z "$DAILY_TALLY" ]; then
    printf '<p><b>📋 问题盘点</b> <span text-color="gray">⚠️ 本轮计算失败（不是「没有问题」）</span></p>\n'; return 0
  fi
  _sc="$(printf '%s' "$TALLY_SCOPE" | xesc)"
  printf '<p><b>📋 问题盘点</b> <span text-color="gray">%s</span></p>\n' "$_sc"
  # 行取 tally_md 的竖表（表头、分隔行之外的 `| 行名 | iOS | Android |`），⛔ 不在这里另写行名
  printf '%s\n' "$TALLY_PLAIN" | awk -F' [|] ' '/^\| / && !/^\| 状态 \|/ && !/^\|---/ {
      gsub(/^\| /, "", $1); gsub(/ \|$/, "", $3); gsub(/"/, "\"\"")
      printf "\"%s\",\"%s\",\"%s\"\n", $1, $2, $3 }' > "$TMP/tally.csv" 2>/dev/null || : > "$TMP/tally.csv"
  xml_csv_table "$TMP/tally.csv" '状态,iOS,Android' '1,2,3'
  # 脚注取 tally_md 的灰字行（标题与表格之外的行），⛔ 不在这里再写一份文案
  _ft="$(printf '%s\n' "$TALLY_PLAIN" | awk 'NR > 1 && NF && !/^\|/')"
  # ⚠️ 循环体用 if 不用 `[ ] && …`：末行为空时 && 链返回 1，整条管道在 set -e 下会触发 ERR trap 发假故障卡
  while IFS= read -r _l; do
    if [ -n "$_l" ]; then printf '<p><span text-color="gray">%s</span></p>\n' "$(printf '%s' "$_l" | xesc)"; fi
  done <<< "$_ft"
  return 0
}
build_report_xml() {
  local v p pn tone emoji bg border
  REPORT_XML="$PUBLISH_DIR/docs/daily.xml"
  if [ -n "$ALERTS" ]; then tone="告警"; emoji="🔴"; bg="light-red"; border="red"
  else tone="无异常"; emoji="✅"; bg="light-green"; border="green"; fi
  {
    printf '<title>崩溃 &amp; 性能日报 · %s %s</title>\n' "$DAY" "$TS_HM"
    # 首屏 = 🚨 红 / 🔧 黄 / 👀 蓝三个高亮框（change crash-report-attention-tiers；🔧 取代 ⏳，change crash-report-issue-tally）。
    # ⚠️ 底色只用仓库里实际渲染过的三种（light-red / light-yellow / light-blue）——DocxXML 的颜色名
    #    在 lark-cli 包里查不到清单，用没验证过的名字可能让整份文档建不出来。
    [ -z "$QFAIL_NOTE" ] || printf '<callout emoji="❗" background-color="light-red" border-color="red">\n  <p><b>%s</b></p>\n</callout>\n' "$(printf '%s' "${QFAIL_NOTE#⚠️ }" | xesc)"
    printf '<h1>今日要点</h1>\n'
    # 与卡片、周报同一骨架（用户 2026-12-21）：🚨 → 🔧 → 📋 → 👀
    tier_xml_paras urgent
    fix_block_xml
    tally_xml
    tier_xml_paras watch
    if [ -n "$DRILL_MD" ]; then
      printf '<callout emoji="🔍" background-color="light-blue">\n'
      printf '%s\n' "$DRILL_MD" | grep -v '^$' | while IFS= read -r line; do
        printf '  <p>%s</p>\n' "$(printf '%s' "$line" | sed -e 's/\*\*//g' | xesc)"
      done
      printf '</callout>\n'
    fi
    # 健康度判灯行与流水线说明（原结论框内容）：⛔ 不删，挪到三档之后
    printf '<callout emoji="%s" background-color="%s" border-color="%s">\n' "$emoji" "$bg" "$border"
    if [ -n "$ALERTS" ]; then
      printf '%s\n' "$SUMMARY_MD" | grep -v '^$' | while IFS= read -r line; do
        printf '  <p>%s</p>\n' "$(printf '%s' "$line" | xesc)"
      done
    elif [ -n "$QFAIL_NOTE" ]; then
      printf '  <p>取到的指标没有超阈值</p>\n'
    else
      printf '  <p><b>指标无超阈值</b>：崩溃率 / 慢帧 / 冻结 / 启动 P95 / 接口错误率 全部在阈值内</p>\n'
    fi
    printf '  <p><span text-color="gray">只统计最新 %s 个版本：iOS %s · Android %s</span></p>\n' \
      "$VERSION_COUNT" "$(printf '%s' "$IOS_VER_SUM" | xesc)" "$(printf '%s' "$AND_VER_SUM" | xesc)"
    printf '  <p><span text-color="gray">iOS %s · Android %s</span></p>\n' \
      "$(printf '%s' "$IOS_TOP_NOTE" | xesc)" "$(printf '%s' "$AND_TOP_NOTE" | xesc)"
    printf '  <p><span text-color="gray">run %s · 审计 audit/daily-%s.events.jsonl</span></p>\n' "$RUN_ID" "$RUN_ID"
    printf '</callout>\n'

    printf '<h1>一、汇总</h1>\n'
    # 版本注记（change crash-version-notes）：与卡片、markdown 同位置——摘要最前
    if [ -n "$VERSION_NOTES_MD" ]; then
      printf '%b' "$VERSION_NOTES_MD" | sed 's/^- //' | while IFS= read -r _n; do
        [ -n "$_n" ] || continue
        printf '<p>%s</p>\n' "$(printf '%s' "$_n" | xbold)"
      done
    fi
    # ⛔ 必须带 \n：命令替换会吃掉末尾换行，read 读不到换行就丢掉最后一行（Android 那行 08-18 起一直没进文档）
    printf '%s\n' "$(verdict_line ios "iOS" "$IOS_V1" "$IOS_V2"; verdict_line and "Android" "$AND_V1" "$AND_V2")" \
      | sed 's/^- //' | while IFS= read -r line; do
        [ -n "$line" ] || continue
        printf '<p>%s</p>\n' "$(printf '%s' "$line" | xbold | sed -e 's/⚠️ 变差/<span text-color="red">⚠️ 变差<\/span>/' -e 's/✅ 变好/<span text-color="green">✅ 变好<\/span>/')"
      done

    printf '<p>%s</p>\n' "$(printf '%s' "$CF_ALL_LINE" | xbold)"
    printf '<h2>影响多少人</h2>\n'
    sum_impact_rows | awk -F, '{printf "\"%s\",\"%s\",\"%s\",\"%s\",\"%s\",\"%s\"\n",$1,$2,$3,$4,$5,$6}' > "$TMP/sum-impact.csv"
    xml_csv_table "$TMP/sum-impact.csv" '平台,版本,受影响安装,受影响用户,崩溃事件,集中度' '1,2,3,4,5,6'
    printf '<callout background-color="light-blue"><p>集中度 = 事件 / 受影响安装。9 次崩溃影响 1 台设备（9.0）与 14 次影响 7 台（2.0）严重度完全不同，而只看事件数两者长得一样。</p></callout>\n'

    printf '<h2>集中在哪</h2>\n'
    printf '<callout background-color="light-yellow"><p><b>本节口径 = FATAL + ANR</b>（影响面需覆盖卡死，ANR 事件量与崩溃持平）——与「影响多少人」表（仅 FATAL）<b>不可直接相加对照</b>。<b>机型只给绝对数</b>：Android 机型碎片化，单机型会话量太小（实测最大桶 75 会话），率不可靠——<b>未除以装机量，不代表该机型更易崩</b>。系统版本维度桶足够大，给崩溃率。维度分布只显示相关性，<b>不是根因</b>。</p></callout>\n'
    printf '<h3>机型</h3>\n'
    xml_csv_table "$TMP/sum-dim-model.csv" '平台,版本,机型,事件,影响安装,集中度' '1,2,3,4,5,6'
    printf '<h3>系统版本</h3>\n'
    xml_csv_table "$TMP/sum-dim-os.csv" '平台,版本,系统版本,事件,影响安装,集中度,崩溃率' '1,2,3,4,5,6,7'
    printf '<h3>页面（崩溃发生时所在页面）</h3>\n'
    printf '<callout background-color="light-yellow"><p>⛔ <b>本维度只给绝对数，不给崩溃率</b>——<code>firebase_sessions</code> 表无页面字段，页面级会话分母<b>不存在</b>（不是暂时没做）。事件多的页面通常只是访问量大的页面。⚠️ 口径按端不同：<b>Android = FATAL + ANR，iOS = NON_FATAL</b>（iOS 近 60 天仅 5 次致命崩溃，按致命口径此表只有一行）——<b>两端此表不可并读为同一指标</b>。⚠️ <code>(未知)</code> 是取不到页面的事件，照常参与排序不予丢弃。⚠️ iOS 侧存在 UIKit 内部窗口（如 <code>UITrackingElementWindowController</code>），<b>不是业务页面</b>。</p></callout>\n'
    xml_csv_table "$TMP/sum-dim-screen.csv" '平台,版本,页面,事件,影响安装,集中度' '1,2,3,4,5,6'
    printf '<h3>归因（责任帧属于谁）</h3>\n'
    printf '<callout background-color="light-yellow"><p>⛔ 归因方标识的是崩溃栈中<b>被判定为责任帧的那一帧属于谁</b>，<b>不是「谁触发了这次崩溃」</b>。归因方是「系统」或「三方」<b>不等于非自家问题</b>——实测存在「系统帧 + 自家包名」的组合，那是系统帧被自家代码调用。归因方与代码库必须一起读。</p></callout>\n'
    xml_csv_table "$TMP/sum-blame.csv" '平台,版本,归因方,代码库,事件,影响安装' '1,2,3,4,5,6'

    printf '<h2>什么时候</h2>\n'
    for pp in "ios:iOS:$IOS_NEWEST" "and:Android:$AND_NEWEST"; do
      pk="${pp%%:*}"; rest="${pp#*:}"; pn="${rest%%:*}"; vers="${rest#*:}"
      for v in $vers; do
        peak="$(hours_peak "$pk" "$v")"; clu="$(hours_cluster "$pk" "$v")"
        [ -n "$peak" ] || continue
        printf '<p><b>%s %s</b> 峰值时段（+08）：%s</p>\n' "$pn" "$v" "$(printf '%s' "$peak" | xesc)"
        [ -n "$clu" ] && printf '<callout background-color="light-red"><p>%s</p></callout>\n' "$(printf '%s' "$clu" | xesc)"
      done
      plat_has_events "$pk" || printf '<p><b>%s</b>：窗口内无事件</p>\n' "$(printf '%s' "$pn" | xesc)"
    done
    printf '<p><span text-color="gray">峰值是常态分布的描述（作息高峰），聚集才是异常信号。两者分开呈现——合并会让常态被读成事故。</span></p>\n'

    printf '<h1>二、版本对照</h1>\n'
    printf '<h2>iOS · %s</h2>\n' "$(printf '%s' "$IOS_VER_SUM" | xesc)"
    xml_table ios "$IOS_COLS" "$IOS_V1" "$IOS_V2"
    printf '<h2>Android · %s</h2>\n' "$(printf '%s' "$AND_VER_SUM" | xesc)"
    xml_table and "$AND_COLS" "$AND_V1" "$AND_V2"

    printf '<h1>三、明细</h1>\n<h2>崩溃 issue（按版本）</h2>\n'
    printf '<callout background-color="light-blue"><p><b>本表已改为按「影响安装」排序</b>（原按事件数）：事件数相同的两个 issue 影响面可能差一个数量级，排在第一位的会被当成最该修的。集中度 = 事件 / 影响安装，高集中度往往是单设备或特定环境反复触发。</p></callout>\n'
    for v in $IOS_COLS; do printf '<h3>iOS %s</h3>\n' "$v"; xml_issues ios "$v"; done
    for v in $AND_COLS; do printf '<h3>Android %s</h3>\n' "$v"; xml_issues and "$v"; done
    printf '<h2>非致命异常（按版本）</h2>\n'
    printf '<callout background-color="light-yellow"><p>两端数量级<b>不可比</b>：非致命异常由客户端主动上报，覆盖多少取决于埋了多少收口点，不代表哪一端更稳。iOS 的「位置」列恒为 Crashlytics SDK 包装帧，判读请看「异常」列。</p></callout>\n'
    for v in $IOS_COLS; do printf '<h3>iOS %s</h3>\n' "$v"; xml_nonfatal ios "$v"; done
    for v in $AND_COLS; do printf '<h3>Android %s</h3>\n' "$v"; xml_nonfatal and "$v"; done
    printf '<h2>性能（按版本）</h2>\n'
    for pv in $(printf 'ios %s\n' $IOS_COLS | tr ' ' ':') $(printf 'and %s\n' $AND_COLS | tr ' ' ':'); do
      p="${pv%%:*}"; v="${pv##*:}"
      [ "$p" = ios ] && pn="iOS" || pn="Android"
      printf '<h3>%s %s</h3>\n' "$pn" "$v"
      if [ -n "$(perf_stale_of "$p")" ]; then
        printf '<p><span text-color="orange">⚠️ 数据未同步：性能表已停更 %s 天（截至 %s）</span></p>\n' \
          "$(perf_stale_of "$p")" "$(perf_max_of "$p")"
        continue
      fi
      printf '<p><b>启动与自定义 trace</b></p>\n'
      xml_csv_table "$TMP/traces-$p-$v.csv" 'trace,次数,P50,P95' '1,2,3: ms,4: ms'
      printf '<p><b>页面渲染（慢帧 &gt;16ms · 冻结 &gt;700ms）</b></p>\n'
      xml_csv_table "$TMP/screens-$p-$v.csv" '页面,样本,慢帧率,冻结帧率,P50 停留' '1,2,3:%,4:%,5: s'
      printf '<p><b>自家 API 网络</b></p>\n'
      xml_csv_table "$TMP/net-$p-$v.csv" '接口,次数,P50,P95,错误率' '1,2,3: ms,4: ms,6:%'
    done

    printf '<h1>四、环比与口径</h1>\n<h2>同版本环比（DoD/WoW，天级单日值）</h2>\n'
    for v in $IOS_NEWEST; do printf '<h3>iOS %s</h3>\n' "$v"; xml_dodwow ios "$v"; done
    for v in $AND_NEWEST; do printf '<h3>Android %s</h3>\n' "$v"; xml_dodwow and "$v"; done
    # 口径收口成一个蓝色高亮框，不再逐段插注释淹没数据
    printf '<callout emoji="📌" background-color="light-blue" border-color="blue">\n'
    printf '  <p><b>口径</b></p>\n'
    printf '  <p>版本过滤：三段只统计最新 %s 个版本；版本清单取自 firebase_sessions 活表，按版本号排序（非会话量）。会话量 top2 不在其中时补「主力」列。</p>\n' "$VERSION_COUNT"
    printf '  <p>崩溃：BigQuery firebase_crashlytics 事件级（含已关闭 issue）。崩溃率 = 事件数 / 会话数；分母为 0 显示「无法计算」。</p>\n'
    printf '  <p>Crash-free 会话率 = 1 − 崩溃会话数 / 会话数，只计致命崩溃。<b>会话口径，与控制台首屏的用户口径不同、不可直接对照</b>（用户口径只有全版本的，取自 Firebase；分版本的算不出：两个数据源的用户标识不同源）。本值为<b>下界估计</b>，真实值不低于所示数字。</p>\n'
    printf '  <p>慢帧 / 冻结：帧级占比（单帧 &gt;16ms / &gt;700ms），「最差页」慢帧、冻结各取各的：窗口内该比率最高的页面（样本 ≥20 次）。</p>\n'
    printf '  <p>缺数三态：表未同步（表不存在）/ 数据未同步（表整体无数据）/ 该版本无数据（表有数据但该版本 0 行，新版在滞后的性能表里属常态）。</p>\n'
    printf '  <p>环比：卡片「对比」列 = 最新版 − 上一版；本节 DoD/WoW = 同版本天级单日值。两者口径不同，不可混读。</p>\n'
    printf '  <p>数据截止：性能 %s · 放量 %s · 崩溃 %s</p>\n' "$DATA_UNTIL" "$ADOPTION_UNTIL" "$CRASH_UNTIL"
    printf '</callout>\n'
    printf '<h1>五、技术诊断报错（%s）</h1>\n' "$DIAG_DAY"
    if [ "$DIAG_OK" != 1 ]; then
      printf '<callout background-color="light-red"><p>⚠️ <b>取数失败</b>：本节今日缺失——⛔ 不是「无报错」。详见日志与审计事件 diag。</p></callout>\n'
    else
      printf '<callout background-color="light-blue"><p>%s</p></callout>\n' "$(printf '%s' "$DIAG_NOTE" | xesc)"
      [ "$DIAG_VERS" = '{"IOS":[],"ANDROID":[]}' ] && printf '<callout background-color="light-red"><p>⚠️ <b>版本集不可得</b>（最新版本清单为空），下面两张表为空不代表「无报错」。</p></callout>\n'
      printf '<h2>接口类（target × code）</h2>\n'; xml_csv_table "$TMP/diag-api.csv" "$DIAG_HEAD" '1,2,3,4,5,6,7'
      printf '<h2>流程类（diagnostic_id × reason）</h2>\n'; xml_csv_table "$TMP/diag-flow.csv" "$DIAG_HEAD" '1,2,3,4,5,6,7'
    fi
    printf '<p><span text-color="gray">本报告自动生成，不含根因与修复方案。需要定位请跑 firebase-crash-triage。</span></p>\n'
  } > "$REPORT_XML"
}

step "产出投递清单"
PUBLISH_DIR="$STATE/publish"
rm -rf "$PUBLISH_DIR"; mkdir -p "$PUBLISH_DIR/docs"
printf '%s\n' "$CARD" > "$PUBLISH_DIR/message.md"
printf '%s\n' "$CARD_JSON" > "$PUBLISH_DIR/card.json"
# 预览件：占位符降级后的副本，供人手工单发去验版面/列宽。⛔ 原件保持带占位符——
# 「重跑 deliver.sh 补投」要靠它回填真实文档 URL（write_card_preview 只动副本）。
write_card_preview "$PUBLISH_DIR/card.json"
[ -s "$REPORT" ] && cp "$REPORT" "$PUBLISH_DIR/docs/daily.md" || true

build_report_xml
INDEX_FILE="$(build_index)"
# 索引页彩色版：与日报/周报/台账同一套配色，走 md2docx.py 通用转换
INDEX_XML=""
if [ -s "$INDEX_FILE" ] && [ -x "$ROOT/bin/md2docx.py" ]; then
  if "$ROOT/bin/md2docx.py" "$INDEX_FILE" --title "Dino 崩溃跟踪 · 索引" \
       --head-bg "$XC_HEAD" --zebra "$XC_ZEBRA" > "$PUBLISH_DIR/docs/index.xml" 2>/dev/null; then
    INDEX_XML="$PUBLISH_DIR/docs/index.xml"
  fi
fi

# 台账已移交 L2 独占产出（change crash-ledger-l2-ownership D1），L1 不再渲染或投递台账镜像。
# 索引页台账入口是固定 URL 直链（${LEDGER_URL}，见脚本顶部），不依赖本次跑批产出任何台账文件。

# 投递：日报/索引页两份文档每次新建（docx.builtin.import），URL 由 agent 回填。
# 卡片两态并存：message.md（纯 markdown 回退/调试视图）+ card.json（结构化 interactive 卡片，agent 原样投递）。
# card.json 末尾的占位符 __DETAIL_URL__ / __INDEX_URL__ 由 agent 建完文档后回填。
jq -n \
  --arg chat "$CHAT_ID" \
  --arg day "$DAY" \
  --arg run "$RUN_ID" \
  --arg msg  "$PUBLISH_DIR/message.md" \
  --arg card "$PUBLISH_DIR/card.json" \
  --arg report "$PUBLISH_DIR/docs/daily.md" \
  --arg reportxml "$REPORT_XML" \
  --arg title "崩溃 & 性能日报 · $DAY $TS_HM" \
  --arg index "$INDEX_FILE" \
  --arg indexxml "$INDEX_XML" \
  --arg index_id "$DOC_INDEX_ID" \
  --arg arch "$ARCHIVE_FILE" \
  --arg vsum "iOS ${IOS_V1:-—} · Android ${AND_V1:-—}" \
  '{type:"daily", day:$day, run_id:$run, chat_id:$chat, message_file:$msg, card_file:$card,
    create_doc: {file:$report, xml_file:$reportxml, title:$title, label:"日报"},
    index_doc: (if $index != "" then {file:$index, xml_file:$indexxml, title:"Dino 崩溃跟踪 · 索引", label:"索引", doc_id:$index_id} else null end),
    archive_append: {jsonl_file:$arch, type:"daily", day:$day, versions:$vsum}}' \
  > "$PUBLISH_DIR/manifest.json"
echo "  ✅ 投递清单 $PUBLISH_DIR/manifest.json"

# ── 持久化：按版本存储的天级历史（design D9）+ 快照 ──────────────
# 结构：{day, versions:{ios:[…],android:[…]}, ios:{"<ver>":{…}}, android:{…}}
# 按 day upsert（同日重跑覆盖而非追加，根治 DoD 基准静默漂移），保留最近 7 天，原子写。
plat_hist_obj() { # $1=plat键 $2=版本列表 → {"<ver>":{…}}
  local acc='{}' v
  for v in $2; do
    [ -s "$TMP/d-$1-$v.json" ] || continue
    acc="$(printf '%s' "$acc" | jq -c --arg v "$v" --slurpfile d "$TMP/d-$1-$v.json" \
      '. + {($v): ($d[0] | del(.prev))}')"
  done
  printf '%s' "$acc"
}
# ⚠️ `window_mode` 标记本行的**性能字段**取自哪套窗口口径（change crash-data-completeness，design D8）：
#   legacy       —— 旧口径。perf_day 取「该版本自己的最新可用单日」，⚠️ 那一天**可能是 7 小时的残日**
#   complete_day —— 新口径。perf_day 恒为 LCD，两端都是完整天
# ⛔ **不回填、不重算历史**：原始数据还在 BigQuery，但重跑多天 × 双端 × 多版本成本高，
#    且旧报告已经发出去了，改历史会让报告与历史对不上。缺这个字段的旧行一律按 legacy 读。
# ⚠️ 崩溃/放量字段口径未变，本标记只约束性能那几项——跨口径比较由渲染层标注（5.3）。
HISTORY_LINE="$(jq -cn --arg day "$DAY" --arg wm "$HISTORY_WINDOW_MODE" \
  --argjson vers "$(jq -cn --argjson i "$(printf '%s' "$IOS_NEWEST" | jq -Rsc 'split("\n")|map(select(length>0))')" \
                           --argjson a "$(printf '%s' "$AND_NEWEST" | jq -Rsc 'split("\n")|map(select(length>0))')" '{ios:$i,android:$a}')" \
  --argjson io "$(plat_hist_obj ios "$IOS_NEWEST")" \
  --argjson ao "$(plat_hist_obj and "$AND_NEWEST")" \
  '{day:$day, window_mode:$wm, versions:$vers, ios:$io, android:$ao}')"
{
  printf '%s' "$HIST_ARR" | jq -c --arg d "$DAY" '.[] | select(.day != $d)'
  printf '%s\n' "$HISTORY_LINE"
} | tail -"$HISTORY_KEEP" > "$HISTORY.tmp" && mv "$HISTORY.tmp" "$HISTORY" \
  || echo "  ⚠️ 历史写入失败（不影响日报投递）"

# 快照：供明日「新增 issue」判定（MCP ids）与口径回溯（版本集）
# MCP 抓取失败时 CRASH_JSON 不存在，slurpfile 会整条失败——指到 /dev/null 让 ids 落空数组即可。
[ -s "$CRASH_JSON" ] || CRASH_JSON=/dev/null
jq -n --arg day "$DAY" \
  --argjson vers "$(jq -cn --argjson i "$(printf '%s' "$IOS_COLS" | jq -Rsc 'split("\n")|map(select(length>0))')" \
                           --argjson a "$(printf '%s' "$AND_COLS" | jq -Rsc 'split("\n")|map(select(length>0))')" '{ios:$i,android:$a}')" \
  --slurpfile c "$CRASH_JSON" \
  --argjson prev "$SEEN_JSON" \
  --argjson mcpprev "$MCP_SEEN_JSON" \
  --argjson cur "$(printf '%s' "$CUR_IDS" | jq -Rsc 'split("\n")|map(select(length>0))')" \
  --arg cut "$(day_ago "$HISTORY_KEEP")" \
  --arg mok "$MCP_OK" --arg ifat "${IOS_FATAL_ALL:-}" --arg afat "${AND_FATAL_ALL:-}" \
  '{day:$day, versions:$vers,
    ios_ids:[($c[0].ios // [])[].id], android_ids:[($c[0].android // [])[].id],
    # 该端 *_ids 可信否，供明日 _mcp_split 判「空 = 真的没有」还是「空 = 没取到」。
    # ⛔ MCP 结果由模型写出、不分端报成败；单端为空时只认 BigQuery 全版本致命事件数为 0 的印证。
    #    取不到印证（空串）一律 false → 明日弃权，⛔ 不得默认可信。
    mcp_ok: {
      ios:     ($mok == "1" and (((($c[0].ios // []) | length) > 0) or $ifat == "0")),
      android: ($mok == "1" and (((($c[0].android // []) | length) > 0) or $afat == "0"))
    },
    issue_seen: (
      ($prev | with_entries(select(.value >= $cut)))     # 超期清理：末次出现早于保留期起点即丢弃
      + ($cur | map({key:., value:$day}) | from_entries) # 本轮出现的刷成今天
    ),
    # MCP OPEN 全版本空间的基准，供**摘要行**分列新增/回归。⛔ 与 issue_seen 是两个 id 空间，
    # 结构相同但**不得互相借用**。⚠️ MCP 抓取失败时本轮没有 id 可刷，靠保留期原样留住旧条目——
    # ⛔ 不得因为本轮为空就清空（那会让明天所有 issue 都变成「新增」）。
    mcp_seen: (
      ($mcpprev | with_entries(select(.value >= $cut)))
      + ([($c[0].ios // [])[].id] + [($c[0].android // [])[].id] | map({key:., value:$day}) | from_entries)
    )}' \
  > "$SNAP" 2>/dev/null || echo "  ⚠️ 快照写入失败，明日无「新增 issue」基准"

# ── 投递（确定性，无 LLM）──────────────────────────────
# 生成与投递分两个脚本、串行调用：投递失败不改变本脚本的退出码——数据已落盘，
# 重跑 deliver.sh 即可补投（--idempotency-key 保证不会重复发卡片）。
# CRASH_REPORT_NO_DELIVER=1 可只生成不投递。
if [ "${CRASH_REPORT_NO_DELIVER:-0}" != "1" ] && [ -x "$ROOT/bin/deliver.sh" ]; then

# ── 产物自检（2026-09-02 立）───────────────────────────────────
# ⛔ 单独一个脚本等于「靠人记得跑」——今天连漏三次都是这么漏的。挂在投递**之前**：
#    产物已齐、还没发出去，此时发现问题代价最小。
# ⚠️ **只告警不中止**：链接缺失是增强项失效，数字本身没错，为它拦下整条投递不划算；
#    但必须在日志里显眼，⛔ 不能静默。
# ⛔ 放在 `if` 条件位——它失败时返回非零，裸调会触发 ERR trap 发假告警卡。
if [ -x "$ROOT/bin/test/assert-artifacts.sh" ]; then
  if bash "$ROOT/bin/test/assert-artifacts.sh" "$PUBLISH_DIR" >&2; then :; else
    echo "  ⚠️ 产物自检未通过（见上方 ❌ 行）——数据无误，但产物有增强项失效，投递照常" >&2
  fi
fi
  # ⛔ 不得写成 `|| echo …`：那会把退出码吞掉（F17 同类），健康文件照写 ok:true。
  #    2026-09-11 实测：投递挂了、群里收到告警卡，而整跑与 Hermes 双双记「成功」。
  DELIVER_RC=0
  "$ROOT/bin/deliver.sh" "$PUBLISH_DIR/manifest.json" || DELIVER_RC=$?
  if [ "$DELIVER_RC" != 0 ]; then
    echo "  ⚠️ 投递失败（rc=${DELIVER_RC}，数据已落盘，可重跑 deliver.sh 补投）"
  fi
fi

# ⛔ ok 不得写死：它是「今天这轮到底成没成」的唯一机读判据，写死等于永远报成功。
jq -n --arg t "$TS" --arg u "$DATA_UNTIL" --arg r "$RUN_ID" \
  --argjson ok "$([ "${DELIVER_RC:-0}" = 0 ] && echo true || echo false)" \
  --argjson drc "${DELIVER_RC:-0}" \
  --arg iv "$(printf '%s' "$IOS_COLS" | tr '\n' ' ')" --arg av "$(printf '%s' "$AND_COLS" | tr '\n' ' ')" \
  '{last_run:$t,run_id:$r,ok:$ok,deliver_rc:$drc,data_until:$u,versions:{ios:$iv,android:$av}}' > "$STATE/health-daily.json"

# latest 软链指向本次跑批产物，供 2.4/2.5 回归对比与人工排查使用（ln -sfn 覆盖式，指向相对路径避免机器间路径漂移）
ln -sfn "$TS" "$STATE/runs/$DAY/L1/latest"

# 中间产物保留 30 天（每个卡片数字最直接的审计物证），按 $STATE/runs/<日期>/ 整目录清理（design D7）
cleanup_old_runs "$STATE"
# 日志按文件名前缀分别删，正是漏网的成因：bq-stderr-*.log 既不叫 daily-* 也不叫 weekly-*，
# 从 L1/L2 两张网中间漏过去，永不清理（2026-08-20 盘出 20 个陈年文件）。改成整目录按 mtime 清。
find "$STATE/logs" -type f -mtime +60 -delete 2>/dev/null || true
# 审计事件流 60 天（design D9），与 logs 同步清理
find "$STATE/audit" -type f -mtime +60 -delete 2>/dev/null || true
# 日报/周报 markdown 本地副本与文档台账同寿（deliver.sh 的 DOC_KEEP_DAYS 默认 90 天）
find "$STATE/reports" -type f -name '*.md' -mtime +90 -delete 2>/dev/null || true
# 被 kill 的跑批留下的 SQL 临时文件：上方 bq_init 后挂的 EXIT trap 对 SIGKILL / cron 超时杀进程不生效
find "$STATE" -maxdepth 1 -type f -name '.bq-sql-*.sql' -mtime +1 -delete 2>/dev/null || true
# ⛔ 审计与退出码都要如实：投递失败时整跑**不是**成功的——群里收不到报告就是故障。
audit run.end "" "$([ "${DELIVER_RC:-0}" = 0 ] && echo '{"ok":true}' || echo '{"ok":false,"reason":"deliver_failed"}')"
if [ "${DELIVER_RC:-0}" != 0 ]; then
  echo "=== 完成（投递失败，rc=${DELIVER_RC}）==="
  RUN_COMPLETED=1; exit "$DELIVER_RC"
fi
echo "=== 完成 ==="
RUN_COMPLETED=1
exit
}
