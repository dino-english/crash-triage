#!/usr/bin/env bash
# 周频崩溃变化播报（自动档）。
#
# 定位：只报「变了什么」，不做根因、不给修复方案——那是人工跑 firebase-crash-triage skill 的活。
#       理由见 2026-08-06 实例：自动生成的修复方案可能看似合理实则错误，
#       且会被下一轮 git log --grep 误判为「已修复」，错误自我强化。
#
# 变化检测由 jq 做（确定性），模型只负责抓数据 + git 反查。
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

# PATH 由 setup.sh 探测后写入 path.env——launchd 只给最小 env，硬编码路径在别的机器上必挂。
# 实测教训（2026-08-06）：node 在 /usr/local/bin 而非 /opt/homebrew/bin，漏了它 npx/claude 直接起不来。
if [ -f "$STATE/path.env" ]; then
  # shellcheck disable=SC1091
  . "$STATE/path.env"
else
  PATH="/opt/homebrew/bin:/usr/local/bin:$HOME/.npm-global/bin:/usr/bin:/bin:/usr/sbin:/sbin"
fi
# 机器本地配置，见 crash-daily.sh 同处注释：setup.sh 会覆写 path.env，配置只能放 local.env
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
# 文档标题带时分：同日多次跑批会覆盖 docs.json 里同一份文档（键 weekly-<日期>），
# 但飞书文档列表里只看标题分不清是哪一次的产物（2026-08-20 Sir 反馈）。
# 键保持 weekly-<日期> 不变——覆盖语义是对的，改的只是标题可读性。
TS_HM="$(date +%H:%M)"
DAY="$(date +%Y-%m-%d)"
LOG="$STATE/logs/weekly-$TS.log"
SNAP_NEW="$STATE/snapshot-$TS.json"
SNAP_LAST="$STATE/last-snapshot.json"
HEALTH="$STATE/health.json"
RUN_ID="$TS"
# 审计事件流（change crash-perf-execution-audit-log）：命名同 logs/ 的 weekly- 前缀，
# 与 L1 共用 audit/ 目录，不带前缀会让同日重复检测把对方误判成重复
AUDIT_DIR="$STATE/audit"
AUDIT_FILE="$AUDIT_DIR/weekly-$RUN_ID.events.jsonl"
mkdir -p "$AUDIT_DIR"
# export：子进程 fetch-snapshot-bq.sh 的 bq.call 事件汇入同一条时间线（父进程等它跑完，
# 无并发写；seq 取文件行数，跨进程天然单调）。函数不跨进程，环境变量跨。
export AUDIT_FILE RUN_ID

# ── 配置 ───────────────────────────────────────────────
CHAT_ID="${CRASH_REPORT_CHAT_ID:?未设置 CRASH_REPORT_CHAT_ID}"   # 目标群；先用私聊验证再换群
DRY_RUN="${CRASH_REPORT_DRY_RUN:-0}"                              # 1 = 只打印不发送
# ──────────────────────────────────────────────────────

mkdir -p "$STATE"/{logs,reports}
exec > >(tee -a "$LOG") 2>&1
echo "=== 崩溃周报 $TS ==="

# ── 故障告警：失败要发出去，不能死在日志里 ─────────────────
# 两条通路：fail() 覆盖已知失败，ERR trap 兜住未预期的非零退出（set -e 直接杀进程那种）。
# ALERTED 防重复：fail() 已发过就不再由 trap 补发。
# ⚠️ ALERTED 只在主进程有效：命令替换 / 管道都在子 shell 里跑，那里的 ALERTED=1 传不回来。
# 去重改用文件标记，跑批开始时清一次（起因见 crash-daily.sh 同处注释）。
# 五个共享函数（step / alert_once / err_stack / on_err / fail）已收口到 bin/lib/common.sh。
# 两条链路仅有的差异用下面四个变量表达——此前为这三处不同，整整 5 个函数各存了一份。
ALERT_FLAG="$STATE/.alerted-weekly"
ALERT_SOURCE="weekly"
ALERT_RUN_ID="$TS"
HEALTH_FILE="$HEALTH"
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
# shellcheck disable=SC1091
. "$ROOT/bin/lib/repo.sh" || { echo "❌ 外壳层缺失：bin/lib/repo.sh" >&2; exit 1; }   # ⛔ 必须在「同步仓库」之前（repo_fetch）
set -o errtrace
trap 'on_err' ERR   # 不传 ${LINENO}：bash 3.2 下它不准，位置改由 err_stack 的函数链给

# ── 1. 凭证探活（端到端真调，不猜状态字符串）──────────
# 飞书投递已改由 Hermes agent 经 lark-mcp 完成，此处只探 firebase。
step "凭证探活"
grep -q '@' <<< "$(trap - ERR; npx -y firebase-tools@latest login:list 2>/dev/null)" \
  || fail "firebase 未登录，在本机跑 npx -y firebase-tools@latest login"

# ── 2. 同步只读 clone ─────────────────────────────────
step "同步仓库"
for r in dino-english-ios dino-english-android; do
  d="$REPOS_ROOT/$r"
  [ -d "$d/.git" ] || fail "$d 不是 git 仓库"
  repo_fetch "$d" || fail "$r fetch 失败"   # 逐个远端按 tagOpt 拉，见 lib/repo.sh
  # 只 fetch，不 checkout / reset：REPOS_ROOT 可能指向你正在用的工作仓库，绝不能破坏未提交状态（只读约束）。
  # 对照分支 = 最近有提交的远程分支（过滤 refs/remotes/origin/HEAD——它的 short 形式是裸 "origin"，会拼出 origin/origin，2026-08-06 踩过）
  br="$(git -C "$d" for-each-ref --sort=-committerdate --format='%(refname:short)' refs/remotes/origin/ \
        | grep -vE '^origin(/HEAD)?$' | sed -n '1s|^origin/||p')"
  [ -n "$br" ] || fail "$r 未能确定对照分支"
  echo "  $r → 对照 origin/$br @ $(git -C "$d" rev-parse --short "origin/$br")"
done

# ── 3. 数据层：bq 取快照（纯脚本，不调模型）───────────
# 数据与分析分层：数据是确定性聚合，分析才需要模型。
# 旧实现把两者绑在一次 `claude -p` 里，代价是 2026-08-19/20 实测的那次 429——
# 模型额度一挂，snapshot.json 落不了盘，整跑 fail，群里什么都收不到。
# 现在数据走 bq（额度无关），分析层单独跑且失败只降级。
step "L2 数据层：bq 取崩溃快照"
OUT_DIR="$STATE/runs/$DAY/L2/$TS"
mkdir -p "$OUT_DIR"
# shellcheck disable=SC1091
. "$ROOT/bin/lib.sh"
. "$ROOT/bin/lib/csv.sh"   # bq CSV 解析唯一入口（csv2tsv），L1/L2 共用
. "$ROOT/bin/lib/query.sh" # SQL 占位符替换唯一入口（q_render），漏传占位符当场失败
# 核心层（纯函数），与 L1 共用同一份实现——此前 _fmt / _until_epoch / win_* / stale_days
# 在两个脚本里各存了一份，其中 stale_days 逐字节相同。
for _c in format verdict version cache fixrelease tier owner diag window; do
  # shellcheck disable=SC1090
  . "$ROOT/bin/lib/core/${_c}.sh" || { echo "❌ 核心层缺失：bin/lib/core/${_c}.sh" >&2; exit 1; }
done
# bq 查询唯一通道（findings F1/F5 收口）：本文件十处直连全部改走 bqq——
# 直连绕过 CRASH_REPORT_BQ_CACHE，L2 的三层等价性 diff 因此永远不为空。
# shellcheck disable=SC1091
. "$ROOT/bin/lib/bq.sh" || { echo "❌ 外壳层缺失：bin/lib/bq.sh" >&2; exit 1; }
# 负责人 @ 的取信号与读内容文件（change crash-owner-mention），L1 / L2 共用一份
. "$ROOT/bin/lib/owner.sh" || { echo "❌ 外壳层缺失：bin/lib/owner.sh" >&2; exit 1; }
# issue 三个时间窗与 Firebase 控制台数据（change crash-card-firebase-windows），L1 / L2 共用一份
. "$ROOT/bin/lib/windows.sh" || { echo "❌ 外壳层缺失：bin/lib/windows.sh" >&2; exit 1; }
# 健康度的取数、判灯、组数（change crash-card-health-windows），L1 / L2 共用一份
. "$ROOT/bin/lib/health.sh" || { echo "❌ 外壳层缺失：bin/lib/health.sh" >&2; exit 1; }
TMP="$OUT_DIR"   # health.sh 的 m-*.json 与性能明细放本轮产物目录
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
_PRIOR_RUNS="$(find "$AUDIT_DIR" -maxdepth 1 -name "weekly-${RUN_ID%%-*}-*.events.jsonl" ! -name "weekly-${RUN_ID}.events.jsonl" 2>/dev/null | sed 's|.*/||; s|\.events\.jsonl$||' | sort | paste -sd, - || true)"
[ -z "$_PRIOR_RUNS" ] || audit duplicate_run "" "$(jq -cn --arg p "$_PRIOR_RUNS" '{prior_runs:$p}')"

# 反扫提前到取数之前：它是纯 git、不依赖快照，而快照要用它填 fix_commit。
LEDGER_DIR="$STATE/ledger"
LEDGER_LOCAL="$LEDGER_DIR/LEDGER.md"
mkdir -p "$LEDGER_DIR"

# ── 处置结论存储（change crash-ledger-disposition-store，design D1/D2/D5）────
# 人工写、跑批只读。⛔ 本脚本一次都不写它——它是**不可重算的人工资产**，
# 与 last-snapshot.json 同级纳入备份（docs/CLAUDE-部署与运维.md 的 $STATE 表）。
# ⚠️ 三态必须分开，⛔ 不能压成「有/没有」：
#   ok      → 台账两列与周报正文都 join 得到结论
#   missing → 首次启用或文件丢失：降级渲染 + 显式标注，跑批照常 rc=0
#   corrupt → 内容损坏：台账本轮不更新（不以空结论覆写），周报数据段照常产出并投递，
#             **但整跑以非零退出**——静默吞掉等于放任人工资产在下一次写入时被清零。
# ⚠️ 定义位置必须早于三个使用点（台账渲染 / 周报正文 dd_block / 收尾判定）——
#    顶层「先用后定」会被 check-scripts 第 7 项拦下，且运行期报错常被 EXIT trap 吞成 0。
DISPO_FILE="$LEDGER_DIR/dispositions.json"
DISPO_TSV="$OUT_DIR/dispositions.tsv"   # issue_id \t 处置状态 \t 备注，供周报正文 join
DISPO_STATE=ok
: > "$DISPO_TSV"
if [ ! -s "$DISPO_FILE" ]; then
  DISPO_STATE=missing
  echo "  ⚠️ 处置结论存储不可得（${DISPO_FILE}）：台账结论列与周报结论行本轮降级，机器数据不受影响"
elif ! jq -r 'to_entries[] | [.key, (.value.disposition // ""), (.value.note // "")] | @tsv'        "$DISPO_FILE" > "$DISPO_TSV" 2>"$OUT_DIR/dispositions-parse.log"; then
  DISPO_STATE=corrupt
  : > "$DISPO_TSV"
  echo "  ❌ 处置结论存储损坏（${DISPO_FILE}）：本轮不更新台账，周报数据段照常产出；整跑将以非零退出"
fi
FIXMAP_FILE="$OUT_DIR/fixmap.json"
# ⚠️ 回溯窗口 2026-09-11 从 14 天改为 90 天。同一份仓库同一天实测：
#    14 天命中 2 条，90 天命中 **8 条**（其中 2 条是「修了仍在」）——
#    14 天藏掉了四分之三。⛔ 「已修待验」讲的是「代码改了还没验证到位」，
#    这个状态天然跨多个 sprint，用两周窗口去框它是口径错配。
#    90 与事实层的 89 天保留期同量级，git log 的成本可忽略。
# ⛔ 反扫之前先把 issue 的 OPEN/CLOSED 取回来（失效模式 R4）：反扫读的是「永久保留不清理」的
#    事实层缓存，2026-09-11 实测 24 条里 14 条已 CLOSED，其中 6 条被台账标成「已修待验」。
# ⚠️ 取数失败时保持缓存原值并继续——状态缺失只让台账退回旧行为，不该拦下整条周报。
if [ -f "$ROOT/bin/fetch-issue-states.py" ]; then
  python3 "$ROOT/bin/fetch-issue-states.py" "$STATE" >&2 \
    || echo "  ⚠️ issue 状态同步失败，台账沿用缓存里的既有 state" >&2
fi
# 汇出 {id: state} 供 render-ledger.sh 使用（它不该自己去翻事实层目录）
ISSUE_STATES_FILE="$OUT_DIR/issue-states.json"
jq -sc 'map(select(.state != null) | {key: .id, value: .state}) | from_entries' \
  "$STATE"/issues/*.json > "$ISSUE_STATES_FILE" 2>/dev/null || echo '{}' > "$ISSUE_STATES_FILE"
export CRASH_REPORT_ISSUE_STATES="$ISSUE_STATES_FILE"
# 卡片渲染也要用（_fix_rows / 变化行）——⚠️ 函数不跨进程，但同进程内读一次变量即可。
ISSUE_STATES_JSON="$(jq -c . "$ISSUE_STATES_FILE" 2>/dev/null || echo '{}')"

if [ -x "$ROOT/bin/scan-fix-commits.sh" ]; then
  "$ROOT/bin/scan-fix-commits.sh" "$STATE" "$REPOS_ROOT/dino-english-ios" "$REPOS_ROOT/dino-english-android" \
    "${CRASH_REPORT_FIX_SCAN_DAYS:-90}" > "$FIXMAP_FILE" 2>"$OUT_DIR/fixmap-scan.log" \
    || echo "  ⚠️ 修复状态反扫失败，台账现状表本轮不更新处置状态列（详见 fixmap-scan.log）"
else
  echo '{"mapped":{},"ambiguous":[],"platform_unavailable":["ios","android"]}' > "$FIXMAP_FILE"
fi
[ -s "$FIXMAP_FILE" ] || echo '{"mapped":{},"ambiguous":[],"platform_unavailable":["ios","android"]}' > "$FIXMAP_FILE"
# 发版判定（change crash-fix-release-status）：反扫只比时间，看不见事件在哪个包上——
# 修复没发版、或旧包用户还在崩，都会被报成「修了仍在」。这里按 build 改判四态，覆盖 ${FIXMAP_FILE}；
# 反扫原样留在 fixmap-scan.json 供对照。⛔ 失败（rc≠0）不中断周报，但每条都要带 release_check，
# 呈现处据此标「发版判定不可得」（design D6）——⛔ 不得静默退回两态。
cp "$FIXMAP_FILE" "$OUT_DIR/fixmap-scan.json"
_frs_rc=0
"$ROOT/bin/fix-release-status.sh" "$OUT_DIR/fixmap-scan.json" "$FIXMAP_FILE" || _frs_rc=$?
if ! fix_release_ok "$_frs_rc" "$FIXMAP_FILE"; then
  # 判据见 lib/repo.sh fix_release_ok：rc=2 也可能是 bash 语法错，产物逐条带 release_check 才可信；否则从反扫结果重建
  jq '.mapped |= map_values(. + {release_check: "unavailable"})' "$OUT_DIR/fixmap-scan.json" > "$FIXMAP_FILE"
  echo "  ⚠️ 发版判定失败（rc=${_frs_rc}，或产物缺 release_check），修复状态沿用只比时间的结果并逐条标注「发版判定不可得」"
fi
AMBIG_N="$(jq '.ambiguous | length' "$FIXMAP_FILE" 2>/dev/null || echo 0)"
[ "$AMBIG_N" -gt 0 ] 2>/dev/null && echo "  ⚠️ 反扫发现 $AMBIG_N 个歧义短标识，未自动更新，详见 fixmap.json"
# 已验证（change crash-report-issue-tally）：「已发版待验」上线满 FIX_VERIFY_DAYS 天、含修复的包上 0 事件 → 🟢 已验证。
# 判定在 lib/common.sh fix_verify_apply（L1 / L2 共用，读 $STATE/runs 历史，⛔ 不新增 BigQuery 查询）。
fix_verify_apply "$FIXMAP_FILE" "$DAY"
if [ "$VERIFY_STATE" != failed ]; then
  _vf_txt="$VERIFY_FIRST"; [ -n "$_vf_txt" ] || _vf_txt="无"
  echo "  已验证：$(jq '[.mapped[] | select(.verified)] | length' "$FIXMAP_FILE") 条（上线满 ${FIX_VERIFY_DAYS} 天、新包 0 事件；发版判定历史最早 ${_vf_txt}，${VERIFY_STATE}）"
else
  echo "  ⚠️ 已验证判定失败，本轮修复进度不分「已验证」（一律按已发版待验呈现），卡片明写计算失败"
fi

SNAP_NEW="$OUT_DIR/snapshot.json"
"$ROOT/bin/fetch-snapshot-bq.sh" "$OUT_DIR" "$FIXMAP_FILE" \
  || fail "崩溃 issue 没取全（哪一条查询见日志），已中止：接着跑会把没取到的 issue 在台账里写成「消失」。重跑即可"
# 数据层失败 = 真失败：没有快照就没有台账、没有变化摘要，发出去只会是错误信息。
[ -s "$SNAP_NEW" ] || fail "数据层未产出 snapshot.json"
jq -e '.ios and .android' "$SNAP_NEW" >/dev/null || fail "快照 JSON 结构不符（缺 ios/android）"

# ── 分析层实际执行者（change crash-report-issue-identity，spec crash-perf-data-analysis-split）──
# ⛔ 只写「模型产出」不够：调用可能经本机代理转发到第三方端点，**请求的模型名与实际执行的模型名
#    不必相同**。2026-09-01 实测生产机：ANTHROPIC_BASE_URL 指向本机 cc-switch，上游是
#    azure-foundry，代理日志里 request_model=claude-opus-4-8 实际由 gpt-5.6-terra 执行，
#    且 opus/sonnet/haiku/fable 四档全部映射到同一个模型。而分析层 prompt 与台账的证据分级
#    （✅钻取确认 / ⚠️聚合推断）是按特定模型的行为调校的——读者若默认根因出自被请求的那个模型，
#    「未经人工复核」这句标注就没有起到它该起的作用。
# ⚠️ 只能取**运行环境的声明**，不是上游确认：代理可把请求改写并转发至任意上游，脚本侧无从证实。
# ⛔ 取不到时如实写「无法确定」，**不得回落成请求时用的模型名**，更不得表述为某个厂商的模型。
# ⚠️ 全程不失败：读不到配置只降级为「无法确定」，不得成为整跑失败的原因。
model_provenance() { # stdout: 一行说明
  local _cfg="$HOME/.claude/settings.json" _base _req _act _host
  _base="$(jq -r '.env.ANTHROPIC_BASE_URL // ""'                "$_cfg" 2>/dev/null || true)"
  _req="$(jq  -r '.env.ANTHROPIC_DEFAULT_OPUS_MODEL // ""'      "$_cfg" 2>/dev/null || true)"
  _act="$(jq  -r '.env.ANTHROPIC_DEFAULT_OPUS_MODEL_NAME // ""' "$_cfg" 2>/dev/null || true)"
  if [ -z "$_base" ] && [ -z "$_act" ]; then
    printf '⚠️ **无法确定**（运行环境未声明端点与模型映射）'
    return 0
  fi
  _host="$_base"
  [ -n "$_host" ] || _host="（未声明，按默认端点）"
  if [ -n "$_act" ] && [ -n "$_req" ] && [ "$_act" != "$_req" ]; then
    printf '端点 `%s` · 模型映射 `%s` → `%s`' "$_host" "$_req" "$_act"
  elif [ -n "$_act" ]; then
    printf '端点 `%s` · 模型 `%s`' "$_host" "$_act"
  else
    printf '端点 `%s` · 模型未声明，**无法确定实际执行者**' "$_host"
  fi
  return 0
}

# ── 3b. 分析层：模型跑深度分析（可选，失败只降级）──────
# 额度耗尽 / 超时 / 模型不可用都只让本周少一章分析，不影响数据、台账与投递。
TRIAGE_REPORT="$OUT_DIR/report.md"
ANALYSIS_OK=0
ANALYSIS_SKIP_REASON=""
# ⛔ 补救建议**必须跟着实际原因走**，不能写死。原文案无论何种原因都说「额度恢复后重跑」，
#    而显式跳过与超时都**与额度无关**——2026-08-24 实测产出过自相矛盾的两行：
#    「原因：按 CRASH_REPORT_SKIP_ANALYSIS=1 跳过」+「额度恢复后重跑本周即可补齐」。
#    这与 CLAUDE.md 记的 NON_FATAL「线上仍为零上报」是同一类：**静态文案与实况相反**。
ANALYSIS_FIX_HINT=""
if [ "${CRASH_REPORT_SKIP_ANALYSIS:-0}" = "1" ]; then
  ANALYSIS_SKIP_REASON="按 CRASH_REPORT_SKIP_ANALYSIS=1 跳过"
  ANALYSIS_FIX_HINT="这是显式跳过（调试/验收常用），**与额度无关**；去掉该环境变量重跑即可补齐。"
  step "分析层：跳过（${ANALYSIS_SKIP_REASON}）"
else
  step "分析层：firebase-crash-triage（模型）"
  # 完整 triage 实测跑 12 分钟以上；给 30 分钟上限防挂死（挂死会导致下周又起一个）。
  TRIAGE_TIMEOUT="${TRIAGE_TIMEOUT:-1800}"
  # set -e 下 run_with_timeout 超时返回 124 会直接杀死脚本；用 || 捕获退出码让降级路径存活。
  run_with_timeout "$TRIAGE_TIMEOUT" "$ROOT/bin/fetch-snapshot.sh" "$OUT_DIR/analysis" full || TRIAGE_RC=$?
  if [ "${TRIAGE_RC:-0}" -eq 124 ]; then
    ANALYSIS_SKIP_REASON="分析超时（${TRIAGE_TIMEOUT}s）"
    ANALYSIS_FIX_HINT="**与额度无关**；调大 TRIAGE_TIMEOUT 或减少 issue 数后重跑本周即可补齐。"
  elif [ "${TRIAGE_RC:-0}" -ne 0 ]; then
    # ⛔ **从日志读真实错误码，不按退出码猜**。原文案一律写「常见原因：额度耗尽 429」，
    #    而 2026-08-24 实测真实是 **529 Overloaded**（服务端过载，与额度无关）——
    #    猜错的代价是读者按「等额度恢复」处理，正确动作却是「立刻重试」（失效模式 F29 同源）。
    # ⚠️ 扫**全部**重试日志而不是最新那个：重试进行中时最新文件可能为空，
    #    只看它会把已知的 529 误判成「未能识别」（实测踩到）。
    # ⛔ `|| true` 不可省：grep 无匹配返回 1，而「无匹配」是正常路径（F31）。
    _alog="$OUT_DIR/analysis/agent"
    _atxt="$(cat "${_alog}"*.log 2>/dev/null | tail -c 8000 || true)"
    _acode="$(printf '%s' "$_atxt" | grep -oE 'API Error: [0-9]{3}' | grep -oE '[0-9]{3}' | tail -1 || true)"
    # ⛔ **无 HTTP 码的失败也必须能被识别**。2026-08-28 ~ 09-01 实测：ANTHROPIC_BASE_URL 指向的
    #    本机代理（cc-switch，127.0.0.1:15721）未运行时，日志只有
    #    `API Error: Connection refused …（ConnectionRefused）`，一个数字都没有，
    #    于是落进兜底分支写「未能识别 API 错误码」——而正确动作是「拉起本地代理」，
    #    与「等额度恢复」南辕北辙。与 F29 同源：**猜错原因比不给原因更贵**。
    # ⚠️ 判断放在 `if` 条件位上，grep 无匹配返回 1 不触发 ERR trap（F31 指的是命令位）。
    if grep -q 'ConnectionRefused\|Connection refused' <<< "$_atxt"; then
      ANALYSIS_SKIP_REASON="模型端点连接被拒（本机代理未运行）"
      ANALYSIS_FIX_HINT="**与额度无关**；检查 ANTHROPIC_BASE_URL 指向的本机代理是否在监听（fetch-snapshot.sh 已尝试自动拉起，仍失败说明拉起也没成功），恢复后重跑本周即可补齐。"
    else
    case "${_acode:-}" in
      (429) ANALYSIS_SKIP_REASON="模型额度耗尽（API 429）"
            ANALYSIS_FIX_HINT="额度恢复后重跑本周即可补齐。" ;;
      (529) ANALYSIS_SKIP_REASON="模型服务端过载（API 529）"
            ANALYSIS_FIX_HINT="**与额度无关**，服务端临时问题；稍后重跑本周即可补齐（可查 status.claude.com）。" ;;
      (5??) ANALYSIS_SKIP_REASON="模型服务端错误（API ${_acode}）"
            ANALYSIS_FIX_HINT="**与额度无关**；稍后重跑本周即可补齐。" ;;
      (4??) ANALYSIS_SKIP_REASON="模型请求被拒（API ${_acode}）"
            ANALYSIS_FIX_HINT="需看 ${_alog}-*.log 定位，⛔ 不要默认当成额度问题。" ;;
      (*)   ANALYSIS_SKIP_REASON="模型不可用（退出码 ${TRIAGE_RC:-?}）"
            ANALYSIS_FIX_HINT="未能从日志识别 API 错误码，需看 ${_alog}-*.log 定位，⛔ 不要默认当成额度问题。" ;;
    esac
    fi
  fi
  if [ -s "$OUT_DIR/analysis/report.md" ]; then
    cp "$OUT_DIR/analysis/report.md" "$TRIAGE_REPORT"
    ANALYSIS_OK=1
    echo "  ✅ 分析报告已产出"
  else
    [ -n "$ANALYSIS_SKIP_REASON" ] || ANALYSIS_SKIP_REASON="未产出 report.md"
    [ -n "${ANALYSIS_FIX_HINT:-}" ] || ANALYSIS_FIX_HINT="退出码为 0 但产物缺失，属未预期情况；看分析日志定位后重跑。"
    echo "  ⚠️ 本周无深度分析：${ANALYSIS_SKIP_REASON}（数据与台账不受影响）"
  fi
fi

# ── 事实层缓存新鲜度断言 ──────────────────────────────────────────
# 取舍与理由见 crash-daily.sh 同名段（只告警不失败 / 只能对落盘产物断言）。
# L2 比 L1 更该说：台账由 L2 独占产出，事实层滞后直接体现在台账的**事件明细**上。
# ⚠️ 判据是快照在不在，不是 ANALYSIS_OK：full 模式下 report.md 缺失但 snapshot.json 已写出
#    是实测存在的组合（2026-08-23），那种情况事实层同样该被断言。
# ⛔ 断言必须放 `if` 条件位（errtrace 会把 ERR trap 传进命令替换的子 shell，`||` 兜不住）——
#    完整解释见 crash-daily.sh 同名段。
FACT_CACHE_NOTE=""
_fc_snap="$OUT_DIR/analysis/snapshot.json"
_fc_log="$OUT_DIR/analysis/fact-cache-assert.log"
if [ -s "$_fc_snap" ] && [ -x "$ROOT/bin/test/assert-fact-cache.sh" ] \
   && ! "$ROOT/bin/test/assert-fact-cache.sh" "$_fc_snap" > "$_fc_log" 2>&1; then
  # ⛔ 「无法判定」≠「判定为陈旧」——完整解释与 2026-09-05 的假告警实例见 crash-daily.sh 同名段。
  # ⚠️ 数去重后的 issue 个数，不是 ❌ 行数；`grep -oE` 无匹配返回 1，先取串再判空避开 pipefail。
  _fc_ids="$(grep -oE '^❌ [0-9a-f]{8} ' "$_fc_log" 2>/dev/null | sort -u || true)"
  _fc_n=0
  [ -n "$_fc_ids" ] && _fc_n="$(printf '%s\n' "$_fc_ids" | wc -l | tr -d ' ')"
  if [ "$_fc_n" -gt 0 ]; then
    _fc_day="$(grep -oE 'last_synced=[0-9]{4}-[0-9]{2}-[0-9]{2}' "$_fc_log" | sort | head -1 | cut -d= -f2 || true)"
    _fc_since=""
    [ -n "$_fc_day" ] && _fc_since="，最早停在 ${_fc_day}"
    FACT_CACHE_NOTE="$(printf '\n🟡 **事实层缓存未刷新** — %s 个 issue 的 last_synced 不是本轮%s；台账的**事件明细**据此滞后（现状表的计数仍来自本轮 BigQuery，不受影响）。补齐：CRASH_REPORT_FORCE_REFETCH=1 重跑本周。' "$_fc_n" "$_fc_since")"
    echo "  ⚠️ 事实层缓存断言未通过（${_fc_n} 个 issue），详情："
  else
    _fc_why="$(sed -n '1s/^❌ *//p' "$_fc_log")"
    [ -n "$_fc_why" ] || _fc_why="断言未产出可识别的原因"
    FACT_CACHE_NOTE="$(printf '\n🟡 **事实层本轮未校验** — %s。⛔ 这是「没查成」不是「已确认陈旧」，缓存新鲜度未知，台账的事件明细本轮无法保证是最新。' "$_fc_why")"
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

# ⚠️ 本块原在台账渲染段（第 5 组）内，2026-09-01 上移至此：变化检测要读同一份基准判「回归」，
#    而顶层「先用后定」会被 check-scripts 第 7 项拦下。⛔ 只移动位置，内容与时序语义未变
#    （SEEN_FILE 的提升仍在跑批收尾，见文件末尾）。
# ── 生命周期基准（change crash-report-correctness-fixes，design D4）────────────
# spec crash-perf-issue-lifecycle 要求三态（新增 / 回归 / 长期），台账此前只有两态。
# ⛔ **不复用 L1 的 issue_seen**：L1 取数走 `crash-issues.sql`（**带版本过滤**，只看最新 2 版），
#    L2 走 `crash-issues-all.sql`（**刻意不带**，台账要跨版本追踪）。只在老版本上发生的 issue
#    从不进 L1 基准，复用会让它们每周都被标成「🆕新增」——比现在的「全是遗留」更糟，因为它是错的。
# 结构：{"<32位id>": {"first":"YYYY-MM-DD","last":"YYYY-MM-DD"}}，保留 90 天。
SEEN_FILE="$STATE/issue-seen.json"
SEEN_KEEP_DAYS="${CRASH_REPORT_SEEN_KEEP_DAYS:-90}"
SEEN_CUTOFF="$(day_ago "$SEEN_KEEP_DAYS")"   # 渲染清理与落盘闸门共用一个值
SEEN_NEXT_FILE="$OUT_DIR/issue-seen-next.json"
[ -s "$SEEN_FILE" ] || echo '{}' > "$SEEN_FILE"

# ── 4. 变化检测（纯 jq，不经模型）─────────────────────
step "变化检测"
# 首跑无基准时不能把全部 issue 当「新增」播报（2026-08-07 实测刷出 26 条）。
# 标记为建立基线，只报总数。
IS_BASELINE=0
if [ ! -f "$SNAP_LAST" ]; then
  IS_BASELINE=1
  echo '{"ios":[],"android":[]}' > "$SNAP_LAST"
fi

# ⚠️ 「不在上一轮快照里」有两种情形，此前挤在同一个 new 桶里（change crash-report-issue-identity）：
#    真正的新 issue，和**曾出现过、上一轮消失、本轮回来**的回归。两者处置方式不同——
#    回归意味着修复失效或场景重现。台账用 90 天基准早已能判三态，而段一只跟上一轮快照比，
#    于是同一轮跑批可以自相矛盾（2026-08-31 实测：`2a800b33` 台账标🆕新增、日报标长期）。
# ⛔ 复用台账那份 SEEN_FILE，**不新建第三份基准**：保留期、清理、「上一轮取最大 last」三条规则
#    都已在 spec 里定死并踩过坑，复制一份等于把三个坑重开一次。
# ⛔ 读取必须在基准提升**之前**（提升在跑批收尾）——提升后每条的 last 都是今天，判定恒为「长期」。
# ⚠️ 基准为空（首次建立）时 $sn 恒为 null，自动退回两态，与 render-ledger.sh 的回落一致。
# ⛔ **这里不再算 fixed_pending**（2026-09-07 移除）：它曾是 `[$n[] | select(.fix_commit != null)]`，
#    但 $n 是当周快照——修好且不再崩的 issue 根本不在里面，而那正是「已修待验」的定义。
#    该状态改由 _fix_rows() 直接读 fixmap 渲染，与台账时间线同源。⛔ 不要再往这里加回来。
DIFF="$(jq -n --slurpfile new "$SNAP_NEW" --slurpfile old "$SNAP_LAST" --slurpfile seen "$SEEN_FILE" '
  ($seen[0] // {}) as $sn
  | def bykey: map({key:.id, value:.}) | from_entries;
    def plat($p):
      ($new[0][$p] // []) as $n | ($old[0][$p] // []) as $o
      | ($n | bykey) as $nm | ($o | bykey) as $om
      | {
          total:    ($n | length),
          events:   ($n | map(.events) | add // 0),
          new:       [ $n[] | select($om[.id] == null and $sn[.id] == null) ],
          regressed: [ $n[] | select($om[.id] == null and $sn[.id] != null) ],
          resolved: [ $o[] | select($nm[.id] == null) ],
          spiked:   [ $n[] | select($om[.id] != null and .events >= ($om[.id].events * 2) and .events >= 5) ]
        };
    {ios: plat("ios"), android: plat("android")}
')"

if [ "$IS_BASELINE" = "1" ]; then
  CHANGED=0
  echo "  首次运行，建立基线（不报新增）"
else
  CHANGED=$(echo "$DIFF" | jq '[.ios,.android] | map(.new,.regressed,.resolved,.spiked) | flatten | length')
  echo "  变化项：$CHANGED"
fi

# ── 4b-0. 三个时间窗的次数（change crash-card-firebase-windows）────────────
# 台账、🚨、👀 共用这一次取数：快照里全部 issue（FATAL / ANR / NON_FATAL）一次查齐，⛔ 不各查各的——
# 几分钟内又有新崩溃时，同一份周报里的两处会对不上。取不到只影响显示，不中断。
SQL_DIR="${SQL_DIR:-$ROOT/bin/sql}"
PROJECT="dino-english-497507"
CRASH_TBL_IOS="$PROJECT.firebase_crashlytics.com_prime_dino_english_IOS_REALTIME"
CRASH_TBL_AND="$PROJECT.firebase_crashlytics.com_prime_dino_english_ANDROID_REALTIME"
step "三个时间窗的次数"
_win_items="$(jq -c '[("ios","android") as $k
  | ((((.[$k]) // [])[], ((.anr[$k]) // [])[]) | {plat:$k, id}), (((.nonfatal[$k]) // [])[] | {plat:$k, id:.issue_id})]' \
  "$SNAP_NEW" 2>/dev/null || echo '[]')"
# 模型分诊会点到数据层快照之外的 issue（11-30～12-28 五期里四期各 1 条），👀 / 🚨 里照样要有次数，一起查
_win_items="$(printf '%s' "$_win_items" | jq -c --argjson p "$(jq -c '[.[]? | {plat:((.platform // "") | tostring | ascii_downcase), id:((.issue_id // "") | tostring | ascii_downcase)}]' "$OUT_DIR/analysis/priorities.json" 2>/dev/null || echo '[]')" \
  '. + $p | unique_by(.id)')"
WIN_ROWS="$(issue_win_rows "$_win_items" "$CRASH_TBL_IOS" "$CRASH_TBL_AND")"
# 给 render-ledger.sh 的那一份：{asof:"MM-DD HH:MM", brief:{id:"24时 / 7天 / 30天"}}。⚠️ 子进程，走文件 + export
_win_asof="$(printf '%s' "$WIN_ROWS" | jq -r '[.[].until_ms | tonumber] | max // empty' 2>/dev/null || true)"
if [ -n "$_win_asof" ]; then _win_asof="$(date -r $((_win_asof / 1000)) '+%m-%d %H:%M')"; fi
issue_win_apply "$_win_items" "$WIN_ROWS" '{}' | jq -c --arg t "$_win_asof" \
  '{asof:$t, brief:([.[] | select(.win != null) | {key:.id, value:.win.brief}] | from_entries)}' \
  > "$OUT_DIR/issue-windows.json" 2>/dev/null || echo '{}' > "$OUT_DIR/issue-windows.json"
export CRASH_REPORT_ISSUE_WINDOWS="$OUT_DIR/issue-windows.json"
echo "  取到 $(printf '%s' "$WIN_ROWS" | jq 'length') / $(printf '%s' "$_win_items" | jq 'length') 个 issue，截至 ${_win_asof:-—}"

# ── 4b. 台账渲染（design D1/D2/D11，L2 独占产出，L1 不再碰台账）──────────
# 本地源 $STATE/ledger/LEDGER.md：Issue 现状表在跑批期全量重算，变更时间线只追加真正变化。
# 修复状态由 3. 的反扫驱动（bin/scan-fix-commits.sh），不依赖模型推断——
# 反扫在取数之前跑完，其结果已经填进 snapshot.json 的 fix_commit 字段。
step "台账渲染"

# 从本地台账里抽出既有现状表（两个锚点之间的内容），供 render-ledger.sh 做「保留首次纳入/备注」的合并。
PREV_TABLE_FILE="$OUT_DIR/prev-table.md"
LEDGER_BOOTSTRAPPED=0
if [ -s "$LEDGER_LOCAL" ] && grep -q '<!-- LEDGER:ISSUES:BEGIN -->' "$LEDGER_LOCAL"; then
  LEDGER_BOOTSTRAPPED=1
  awk '/<!-- LEDGER:ISSUES:BEGIN -->/{f=1;next}/<!-- LEDGER:ISSUES:END -->/{f=0}f' "$LEDGER_LOCAL" > "$PREV_TABLE_FILE"
else
  : > "$PREV_TABLE_FILE"
fi

LEDGER_TABLE_FILE="$OUT_DIR/ledger-table.md"
LEDGER_TIMELINE_FILE="$OUT_DIR/ledger-timeline-delta.md"
LEDGER_NF_FILE="$OUT_DIR/ledger-nonfatal-table.md"
LEDGER_RENDER_OK=0

# ⚠️ 基准是否已建立**必须在 render-ledger.sh 之前判**：跑批收尾会把 SEEN_FILE 覆盖成本轮值，
# 之后再判永远是「已建立」。回归数的分母同理——见下方 RECUR_MD。
SEEN_WAS_ESTABLISHED=0
[ "$(jq 'length' "$SEEN_FILE" 2>/dev/null || echo 0)" -gt 0 ] && SEEN_WAS_ESTABLISHED=1
# ⛔ 脚注里的基准规模必须现算：原为写死的「实测 14 项」，2026-08-31 与 09-07 两周一字不差，
#    而真实规模是 10 / 16。⚠️ 有记录的口径标注不能是字面量——它会随时间静默变成假话。
SEEN_SIZE="$(jq 'length' "$SEEN_FILE" 2>/dev/null || echo 0)"
if [ -x "$ROOT/bin/render-ledger.sh" ]; then
  # 周报文档 URL 此刻还不存在（由 deliver.sh 建文档后才知道），时间线先写占位符
  # __REPORT_URL__，deliver.sh 拿到 URL_REPORT 后统一回填（与卡片 __REPORT_URL__ 占位符同机制）。
  # 8.8：周报投递失败则占位符永远不会被回填——deliver.sh 只在投递成功分支才 fill。
  # ⛔ **已订正的过期结论**：原注释称「未回填的占位符不会被当成真链接展示、不会挂空链接」。
  #    2026-09-07 实测：飞书把它渲染成 `http://__report_url__` 的死链。
  #    本文件 LEDGER_TL_DEDUP 段其实早就写着「会作为死链永久留在台账里（实测已污染 18 行）」，
  #    同一个文件里两句话互相打架。卡片侧的兜底已补在 deliver.sh 的 strip_unfilled_links()。
  # ⚠️ 第 9 个参数 = 处置结论存储路径。走 **argv** 而不是环境变量：渲染器把它设成必填
  #    （`${9:?}`），⛔ 漏传当场炸，不会静默把整张表渲成「无结论」——那正是 REPOS_ROOT
  #    漏 export 那次的失效形态（子进程有自己的默认值，不报错、只出坏数据）。
  RENDER_OUT="$("$ROOT/bin/render-ledger.sh" "$SNAP_NEW" "$FIXMAP_FILE" "$PREV_TABLE_FILE" \
    <(echo "$DIFF") "$DAY" "__REPORT_URL__" "$SEEN_FILE" "$SEEN_CUTOFF" \
    "$DISPO_FILE" \
    2>"$OUT_DIR/render-ledger.log")" \
    && LEDGER_RENDER_OK=1 || echo "  ⚠️ 台账渲染失败，本轮跳过台账更新（详见 render-ledger.log）"
  if [ "$LEDGER_RENDER_OK" = "1" ]; then
    printf '%s' "$RENDER_OUT" | awk 'BEGIN{RS="\x1e"} NR==1' > "$LEDGER_TABLE_FILE"
    printf '%s' "$RENDER_OUT" | awk 'BEGIN{RS="\x1e"} NR==2' > "$LEDGER_TIMELINE_FILE"
    printf '%s' "$RENDER_OUT" | awk 'BEGIN{RS="\x1e"} NR==3' > "$LEDGER_NF_FILE"
    # ④ 更新后的生命周期基准。先落临时文件，**跑批收尾时才覆盖正式基准**——
    # 与 SNAP_LAST 同一时机，中途失败不会留下半提升的基准。
    printf '%s' "$RENDER_OUT" | awk 'BEGIN{RS="\x1e"} NR==4' > "$SEEN_NEXT_FILE"
  fi
else
  echo "  ⚠️ bin/render-ledger.sh 不存在，跳过台账渲染"
fi

# 生命周期基准落盘闸门：保留期内的旧条目一条都不能少（顶层函数供 bin/test/fn-ledger-seen-guard.sh 抽原文来测；
# 调用点在跑批收尾的基准提升处）。
# ⛔ 判据不能只是「是个 object」：'{}' 也是 object，会静默清空全部历史（F83）。
# 任一文件读不出来、有条目结构不对，jq 都非零退出 → 不落盘。
seen_next_ok() { # $1=本轮算出的基准 $2=现有基准 $3=保留期起点
  [ -s "$1" ] && jq -e --slurpfile old "$2" --arg cut "$3" '
    type == "object"
    and (([($old[0] // {}) | to_entries[] | select(.value.last >= $cut) | .key] - keys) | length == 0)
  ' "$1" >/dev/null
}

# 时间线增量查重（顶层函数只为让 bin/test/fn-ledger-tl-dedup.sh 抽原文来测；调用点在下方台账更新段）。
# 查重键取「 · [周报](」之前的正文：同一条目不同轮次的链接不同（未投递是占位符、
# 投递后是真 URL），整行比对查不出重复。
# ⚠️ 只把 `- YYYY-` 开头的行当时间线条目——台账其他段落也有 `- ` 列表项。
# ⛔ 修复状态行（🛠️）还要**跨周**查重：正文带日期，上面的键只挡同周重跑。render-ledger.sh 每周把
#    fixmap 全部条目重出一遍，状态没变也照写——2026-12-21 生产台账 298 条 🛠️ 行里 235 条是
#    同一 issue、同一状态、同一提交的逐周重复。判据：按「平台 + issue」取台账里最后一次的
#    「状态 + 提交」，相同就跳过；旧行的「修了仍在」与现叫法「复发」同义（用户 2026-12-21 定统一叫复发）。
ledger_tl_dedup() { # $1=本地台账全文 $2=本轮时间线增量 → stdout 查重后的增量
  awk '
    function body(s,   i) { i = index(s, " · [周报](");  return (i > 0 ? substr(s, 1, i - 1) : s) }
    function istl(s)      { return (s ~ /^- [0-9][0-9][0-9][0-9]-/) }
    # 🛠️ 行 → FX_KEY「平台|issue」、FX_VAL「状态|提交」；不是或解析不了返回 0（只按上面的正文键查重）
    function fx(s,   b, i, r, t, c, st) {
      b = body(s); i = index(b, "：🛠️ [")
      if (i == 0) return 0
      r = substr(b, i + length("：🛠️ [")); FX_P = substr(r, 1, index(r, "]") - 1)
      r = substr(r, index(r, "] ") + 2);  st = substr(r, 1, index(r, " ") - 1)
      if (st == "修了仍在") st = "复发"
      if (!match(b, /（[0-9a-f]+，issue [0-9a-f]+）$/)) return 0
      t = substr(b, RSTART, RLENGTH); c = t
      sub(/^（/, "", c); sub(/，issue .*$/, "", c); sub(/^.*issue /, "", t); sub(/）$/, "", t)
      FX_KEY = FX_P "|" t; FX_VAL = st "|" c
      return 1
    }
    # ⚠️ 按文件名分辨两份输入，⛔ 不用 NR == FNR：台账是 0 字节时它会把增量当台账读掉，整批丢失
    FILENAME == ARGV[1] { if (istl($0)) { seen[body($0)] = 1; if (fx($0)) last[FX_KEY] = FX_VAL }; next }
    istl($0) && (body($0) in seen) { next }
    istl($0) && fx($0) { if ((FX_KEY in last) && last[FX_KEY] == FX_VAL) next; last[FX_KEY] = FX_VAL }
    { print }
  ' "$1" "$2"
}

if [ "$LEDGER_RENDER_OK" = "1" ]; then
  # 更新本地源：现状表在两个锚点之间原地替换；时间线增量插到 END 锚点之前（只增不改历史）。
  # 本地源里的 __REPORT_URL__ 占位符同样等 deliver.sh 投递成功后回填（8.8：失败则不追加/不回填）。
  LEDGER_TMP="$(mktemp)"
  awk -v tf="$LEDGER_TABLE_FILE" '
    /<!-- LEDGER:ISSUES:BEGIN -->/ { print; while ((getline line < tf) > 0) print line; skip=1; next }
    /<!-- LEDGER:ISSUES:END -->/ { skip=0 }
    skip { next }
    { print }
  ' "$LEDGER_LOCAL" > "$LEDGER_TMP" 2>/dev/null || cp "$LEDGER_LOCAL" "$LEDGER_TMP"
  if [ -s "$LEDGER_NF_FILE" ]; then
    LEDGER_TMPNF="$(mktemp)"
    awk -v nf="$LEDGER_NF_FILE" '
      /<!-- LEDGER:NONFATAL:BEGIN -->/ { print; while ((getline line < nf) > 0) print line; skip=1; next }
      /<!-- LEDGER:NONFATAL:END -->/ { skip=0 }
      skip { next }
      { print }
    ' "$LEDGER_TMP" > "$LEDGER_TMPNF" 2>/dev/null && mv "$LEDGER_TMPNF" "$LEDGER_TMP"
  fi
  if [ -s "$LEDGER_TIMELINE_FILE" ]; then
    # ── 追加前先去重（change crash-report-correctness-fixes，design D2）──
    # ⛔ 时间线是 **append，不幂等**。CLAUDE.md 的「台账同步不需要幂等键」只对现状表成立
    #    （那边是 block_replace）。同周重跑会重新算出同一批增量，原先无条件追加——
    #    实测台账里 2026-08-22 那批 6 条**原样重复了三遍**。
    # 查重规则见上方 ledger_tl_dedup()。
    LEDGER_TL_DEDUP="$(mktemp)"
    ledger_tl_dedup "$LEDGER_LOCAL" "$LEDGER_TIMELINE_FILE" > "$LEDGER_TL_DEDUP" 2>/dev/null \
      || cp "$LEDGER_TIMELINE_FILE" "$LEDGER_TL_DEDUP"
    # 查重后的增量写回增量文件：发布给飞书台账文档的是这份（下方 ledger_sync.timeline_file），
    # ⛔ 原先发的是查重前的原始增量，本机台账去了重、飞书那份照样重复。全被查掉时清空，deliver 见空不追加。
    grep '^- ' "$LEDGER_TL_DEDUP" > "$LEDGER_TIMELINE_FILE" || true
    # 本轮不投递（NO_DELIVER / DRY RUN）时去掉链接后缀（design D3）：回填由 deliver.sh 在投递成功后做，
    # 不投递就永远不回填，`__REPORT_URL__` 会作为**死链**永久留在台账里（实测已污染 18 行）。
    # ⛔ 不能改成「不投递就不写台账」——L2 的基线提升无条件发生，跳过写入会让这批变化**永久丢失**。
    if [ "$DRY_RUN" = "1" ] || [ "${CRASH_REPORT_NO_DELIVER:-0}" = "1" ]; then
      # 就地替换走 python，与 deliver.sh 的 fill() 同一套（仓库无 sed -i 先例，BSD/GNU 语法不同）
      python3 - "$LEDGER_TL_DEDUP" <<'FILLPY' 2>/dev/null || true
import sys, pathlib
p = pathlib.Path(sys.argv[1])
p.write_text(p.read_text().replace(" · [周报](__REPORT_URL__)", ""))
FILLPY
    fi
    # 去掉增量尾部空行：每轮追加都会带一行，累积下来时间线里全是空行
    printf '%s\n' "$(cat "$LEDGER_TL_DEDUP")" > "$LEDGER_TL_DEDUP".t && mv "$LEDGER_TL_DEDUP".t "$LEDGER_TL_DEDUP"
    # ⛔ 判据必须是「有没有内容」不是 `[ -s ]`（有没有字节）：上一行的 `printf '%s\n'` 在内容为空时
    #    **仍然写出一个换行**，文件 1 字节 → `[ -s ]` 判非空 → 把那个空行追进台账，而下面那句
    #    「跳过追加（幂等）」永远走不到。2026-08-27 连跑两轮实测：条目数 23 → 23 没增长，
    #    但空行 6 → 7——⚠️ 幂等看起来成立，实际每一轮「无新增条目」的跑批都在往时间线里塞空行。
    #    `$(cat …)` 会剥掉全部尾随换行，故内容只剩空白时这里判空，正是想要的语义。
    if [ -n "$(cat "$LEDGER_TL_DEDUP")" ]; then
      LEDGER_TMP2="$(mktemp)"
      awk -v tlf="$LEDGER_TL_DEDUP" '
        /<!-- LEDGER:TIMELINE:END -->/ { while ((getline line < tlf) > 0) print line }
        { print }
      ' "$LEDGER_TMP" > "$LEDGER_TMP2" 2>/dev/null && mv "$LEDGER_TMP2" "$LEDGER_TMP"
    else
      echo "  ℹ️ 时间线增量全部已存在于台账，跳过追加（幂等）"
    fi
    rm -f "$LEDGER_TL_DEDUP"
  fi
  mv "$LEDGER_TMP" "$LEDGER_LOCAL"
  echo "  ✅ 本地台账已更新：${LEDGER_LOCAL}（__REPORT_URL__ 占位符待投递成功后回填）"
fi

# 收件人既可能是群（oc_）也可能是个人（ou_，首次部署验证用）——投递由 agent 读 manifest 的 chat_id 决定。

# ── 5. 主力版本放量（与日报口径互补）────────────────────
# 日报看「版本号最新的 2 个版本」——新版发得怎么样；
# 周报看「会话量 top2 的主力版本」——盘子里承载用户的大头是什么。
# 两者常常不是同一批版本（新版刚放量时尤其），并列着看才完整（change crash-perf-latest-2-versions）。
# 本段依赖 bq；bq 不可用时整段降级（周报核心是 MCP 变化摘要，不因放量段失败而不发）。
MIN_SESSIONS="${CRASH_REPORT_MIN_SESSIONS:-5}"
WEEK_DAYS="${CRASH_REPORT_WEEK_DAYS:-7}"
# WoW / 环比基准的时间下界。⚠️ 必须定义在**所有取数与渲染之前**——4b 崩溃侧环比与
# 5b 性能段都用它，首版定义在 5b 附近，4b 处报 unbound variable（check-scripts 第 9 项已能拦下）。
WOW_CUT="$(day_ago 4)"   # 基准只认至少 4 天前的记录——同日/隔夜重跑不是「上周」
# TOP N 下钻（change crash-issue-drilldown）。⚠️ 常量必须定义在**取数步骤之前**——
# 首版放在渲染函数区（文件后半），取数处引用时报 unbound variable（2026-08-24 实测）。
DD_TOP_N="${CRASH_REPORT_DD_TOP_N:-3}"
DD_MODEL_CONC_PCT="${CRASH_REPORT_DD_MODEL_CONC_PCT:-60}"
DIM_ABSENT=""          # TSV：平台 \t 版本 \t 有无FATAL \t 有无页面事件——供维度段显式说明缺席原因
ADOPT_ROWS=""          # TSV：平台 \t 版本 \t 会话 \t 设备 \t 崩溃事件 \t 崩溃率 \t crash-free \t ANR \t 非致命
# ⛔ 入选理由**另开查找表，不进 ADOPT_ROWS**：后者是 9 列，第 10 列会被 9 变量的 read 吸进
#    最后一个字段；而把理由拼进「版本」列会污染 weekly-metrics.jsonl 的 WoW 匹配键
#    （同一版本这周「窗口主力」、下周「当日主力」就匹配不上，环比静默断档）。
ADOPT_REASONS=""       # TSV：平台 \t 版本 \t 入选理由
ADOPT_OK=0
IOS_TOP2_VERS=""; AND_TOP2_VERS=""   # 供健康度、性能段复用同一批主力版本（不重复解析）；bq 不可用时也要有定义（set -u）

if command -v bq >/dev/null 2>&1 && bqq csv 'SELECT 1' >/dev/null 2>&1; then
  ADOPT_OK=1
  step "主力版本放量（bq）"
  # 主力版本集合 = 窗口内会话量 top2 ∪ **当日**会话量 top1，上限 3（change crash-report-version-alignment）。
  # ⛔ 单靠「近 N 天累计」是滞后积分量，发版周会系统性选中正在退役的版本：实测 2026-08-31，
  #    Android 1.5.6 当日 855 会话（占 93%），7 天累计 1819 落后 1.5.5 的 2064 而落榜，
  #    于是周报二/三/四段整体在描述当天合计仅 66 个会话的两个版本，1.5.6 上的 3 条 FATAL 一条未呈现。
  # ⛔ **不换判据、只补一列**：窗口累计答「盘子里的大头」，当日答「现在线上跑什么」，
  #    两者分歧本身就是要看见的信息。与日报的「主力版本补列」「性能兜底选版」同构。
  # ⛔ **不得掺任何会话量门槛**：排序取 top1，不筛选——门槛会把刚放量或被叫停的新版静默剔除
  #    （MIN_SESSIONS 早已中和为 1，此处不得绕回来）。小样本由 SAMPLE_SESSION_MIN 标出，不藏起来。
  # ⚠️ 补入版本的会话/设备取**窗口口径**（与其余列同窗），⛔ 不能塞当日数字进来混窗。
  # ⚠️ 当日窗口用 DAYS=1（与日报放量段、告警小样本回退同一个窗口），
  #    ⛔ 不用性能段那个「最后一个完整日」——sessions 是活表，没有残日问题。
  main_versions() { # $1=sessions表 → 「版本,会话,设备,理由」最多 3 行
    local _all _top2 _d1v _row
    # ⚠️ **只取前 3 列**（版本,会话,设备）：latest-versions.sql 自 2026-09-17 起多出 devs_perf_on / max_build_tail3
    #    两列（内部构建识别用），本函数在行尾拼「理由」、调用方按 `read -r ver sess dev why` 读——
    #    多出的两列连同理由一起被吸进 why，周报「入选」列渲染成「1493,,窗口主力」（2026-10-05 生产实证）。
    #    ⛔ 走 csv2tsv 再取列，不裸 cut -d,（CLAUDE.md：bq CSV 一律走 csv2tsv）。
    _all="$(trap - ERR; bqq csv "$(q_render latest-versions.sql TABLE="$1" DAYS="$WEEK_DAYS" MIN_SESSIONS="$MIN_SESSIONS")" \
      | tail -n +2 | csv2tsv | awk -F'\t' 'NF>=3{print $1","$2","$3}' | sort -t, -k2,2 -nr || true)"
    [ -n "$_all" ] || return 0
    _top2="$(sed -n 1,2p <<< "$_all")"
    _d1v="$(trap - ERR; bqq csv "$(q_render latest-versions.sql TABLE="$1" DAYS=1 MIN_SESSIONS="$MIN_SESSIONS")" \
      | tail -n +2 | csv2tsv | sort -t$'\t' -k2,2 -nr | head -1 | cut -f1 || true)"
    printf '%s\n' "$_top2" | while IFS= read -r _row; do
      [ -n "$_row" ] || continue
      if [ -n "$_d1v" ] && [ "${_row%%,*}" = "$_d1v" ]; then printf '%s,窗口+当日\n' "$_row"
      else printf '%s,窗口主力\n' "$_row"; fi
    done
    # 当日 top1 不在窗口 top2 内 → 补一行，⚠️ 取它在**窗口**里的会话/设备（同窗不混）
    if [ -n "$_d1v" ] && ! grep -qx "$_d1v" <<< "$(cut -d, -f1 <<< "$_top2")"; then
      _row="$(awk -F, -v v="$_d1v" '$1==v{print; exit}' <<< "$_all")"
      [ -n "$_row" ] && printf '%s,当日主力\n' "$_row"
    fi
    return 0
  }
  # ANR 与 NON_FATAL 计数：两者 is_fatal 均为 FALSE，crash-rate.sql 取不到
  # 影响面维度（change crash-impact-summary）：机型 / 系统版本 top3，用于跨周对比适配面变化。
  # ⚠️ **只有系统版本给率**——Android 机型碎片化，单机型会话桶太小，率不可靠。
  DIM_TOP_W="${CRASH_REPORT_DIM_TOP:-3}"
  DIM_MIN_W="${CRASH_REPORT_DIM_MIN_SESSIONS:-200}"
  ver_dim() { # $1=crash表 $2=sessions表 $3=版本 $4=维度表达式 → CSV（无表头）
    bqq csv "$(q_render crash-dimensions.sql TABLE="$1" SESSIONS_TABLE="$2" DAYS="$WEEK_DAYS" \
        VERSIONS="\"$3\"" DIM="$4" SESS_DIM="$4" LIMIT="$DIM_TOP_W" MIN_SESSIONS="$DIM_MIN_W")" \
      | tail -n +2 || true
  }
  # 页面：custom_keys 是 REPEATED RECORD，取值必须走标量子查询
  DIM_SCREEN_EXPR_W="(SELECT value FROM UNNEST(custom_keys) WHERE key = 'current_screen' LIMIT 1)"
  ver_dim_nd() { # $1=crash表 $2=版本 $3=维度表达式 $4=错误类型 → CSV（无表头，4 列）
    bqq csv "$(q_render crash-dimensions-nodenom.sql TABLE="$1" DAYS="$WEEK_DAYS" \
        VERSIONS="\"$2\"" DIM="$3" LIMIT="$DIM_TOP_W" ERROR_TYPES="$4")" \
      | tail -n +2 || true
  }
  # 归因分布（change crash-actionable-signals 1.5，与日报汇总段同源同 SQL）。
  # ⚠️ 与 ver_dim 不同：crash-blame.sql 不需要 sessions 表——归因不给率，只给绝对数。
  #    给率要除以「该归因方的会话数」，而会话表里根本没有归因维度，除不出来。
  ver_blame() { # $1=crash表 $2=版本 → CSV「归因方,代码库,事件,影响安装」（无表头）
    bqq csv "$(q_render crash-blame.sql TABLE="$1" DAYS="$WEEK_DAYS" \
        VERSIONS="\"$2\"" LIMIT="$DIM_TOP_W")" \
      | tail -n +2 || true
  }
  ver_etypes() { # $1=crashlytics表 $2=版本 → 「anr事件,anr安装,非致命事件,非致命安装」
    bqq csv "$(q_render crash-error-types.sql TABLE="$1" DAYS="$WEEK_DAYS" VERSIONS="\"$2\"" \
        FG_NORM="${SQL_FG_NORM}")" \
      | tail -n +2 | head -1 || true
  }
  ver_crash() { # $1=crashlytics表 $2=sessions表 $3=版本 → 「事件数,会话数,受影响安装,崩溃会话数」
    bqq csv "$(q_render crash-rate.sql TABLE="$1" SESSIONS_TABLE="$2" DAYS="$WEEK_DAYS" \
        VERSIONS="\"$3\"")" \
      | tail -n +2 | head -1 || true
  }
  for entry in "iOS|$PROJECT.firebase_sessions.com_prime_dino_english_IOS_REALTIME|$PROJECT.firebase_crashlytics.com_prime_dino_english_IOS_REALTIME" \
               "Android|$PROJECT.firebase_sessions.com_prime_dino_english_ANDROID_REALTIME|$PROJECT.firebase_crashlytics.com_prime_dino_english_ANDROID_REALTIME"; do
    IFS='|' read -r pname stbl ctbl <<< "$entry"
    while IFS=, read -r ver sess dev why; do
      [ -n "$ver" ] || continue
      if [ "$pname" = "iOS" ]; then IOS_TOP2_VERS="${IOS_TOP2_VERS}${ver}
"; else AND_TOP2_VERS="${AND_TOP2_VERS}${ver}
"; fi
      cr="$(ver_crash "$ctbl" "$stbl" "$ver")"
      cev="$(printf '%s' "$cr" | cut -d, -f1)"; csess="$(printf '%s' "$cr" | cut -d, -f2)"
      ccs="$(printf '%s' "$cr" | cut -d, -f4)"
      rate="—"
      if [ -n "$cev" ] && [ -n "$csess" ] && [ "$csess" != "0" ]; then
        rate="$(awk -v e="$cev" -v s="$csess" 'BEGIN{printf "%.2f%%", e/s*100}')"
      fi
      # crash-free 会话率。分母为 0 → 「无法计算」，⛔ 不得渲染成 100%
      cfree="无法计算"
      if [ -n "$ccs" ] && [ -n "$csess" ] && [ "$csess" != "0" ]; then
        cfree="$(awk -v c="$ccs" -v s="$csess" 'BEGIN{printf "%.2f%%", 100 - c/s*100}')"
      fi
      et="$(ver_etypes "$ctbl" "$ver")"
      anrev="$(printf '%s' "$et" | cut -d, -f1)"; nfev="$(printf '%s' "$et" | cut -d, -f3)"
      # iOS 无 ANR 概念（数据源不产出该 error_type），不填 0——0 会被读成「iOS 没有卡死问题」
      if [ "$pname" = "iOS" ]; then anrcell="— 无此概念"
      else
        anrcell="${anrev:-0} 次"
        if [ -n "$anrev" ] && [ -n "$csess" ] && [ "$csess" != "0" ]; then
          anrcell="$(awk -v e="$anrev" -v s="$csess" 'BEGIN{printf "%d 次 %.2f%%", e, e/s*100}')"
        fi
      fi
      ADOPT_ROWS="${ADOPT_ROWS}${pname}	${ver}	${sess}	${dev}	${cev:-—}	${rate}	${cfree}	${anrcell}	${nfev:-0} 次
"
      ADOPT_REASONS="${ADOPT_REASONS}${pname}	${ver}	${why:-窗口主力}
"
      # 健康度的底稿（bin/lib/health.sh）：和上面这一行是同一次查询，⛔ 不另取一遍（窗口锚在跑批时刻，两次会差几个会话）
      # state 先写 stale：健康度那一步核过表时间才改成 ok，没核到就不能当成「都正常」
      jq -cn --arg v "$ver" --arg cev "$cev" --arg s "$csess" --arg rp "$(rate_pct "$cev" "$csess")" --arg bad "$(rate_pct "$ccs" "$csess")" \
        --arg cf "${cfree%\%}" --arg ar "$([ "$pname" = iOS ] || rate_pct "$anrev" "$csess")" \
        '{version:$v, crash:{state:"stale", crash_events:$cev, sessions:$s, rate_pct:$rp, crash_free_bad:$bad, crash_free_pct:(if $bad == "" then "" else $cf end)},
          errtype:{anr_rate_pct:$ar}}' > "$OUT_DIR/m-$([ "$pname" = iOS ] && echo ios || echo and)-$ver.json"
      echo "  ${pname} ${ver}：${sess} 会话 / ${dev} 设备 / 崩溃 ${cev:-—} 次 ${rate} / crash-free ${cfree} / ANR ${anrcell} / 非致命 ${nfev:-0} 次"
      # 维度只在该版本确有事件时才查——零事件的版本查了必然全空，白花查询。
      # ⛔ **闸门必须按各维度自己的 error_type 判**，不能一律用 FATAL 数 ${cev}：
      #    页面维度对 iOS 走 NON_FATAL，而 iOS 主力版本常年 FATAL=0——实测 2026-08-24
      #    iOS 1.5.3 有 **958 条 NON_FATAL、0 条 FATAL**，旧闸门把这 958 条带页面信息的
      #    事件整个挡在门外，`dim-screen-iOS-1.5.3.csv` 根本没生成，而报告里**不留任何痕迹**
      #    （`for f in dim-*.csv` 轮不到不存在的文件）——读者分不清「无事件 / 查询失败 / 被忽略」。
      _has_fatal=0; { [ -n "$cev" ] && [ "$cev" != "0" ] && [ "$cev" != "—" ]; } && _has_fatal=1
      # 页面维度的闸门：iOS 看非致命数，Android 看 FATAL+ANR
      _dim_et="'FATAL','ANR'"; _screen_n="$cev"
      if [ "$pname" = "iOS" ]; then _dim_et="'NON_FATAL'"; _screen_n="$nfev"; fi
      _has_screen=0; { [ -n "$_screen_n" ] && [ "$_screen_n" != "0" ] && [ "$_screen_n" != "—" ]; } && _has_screen=1
      if [ "$_has_fatal" = 1 ]; then
        ver_dim "$ctbl" "$stbl" "$ver" "CONCAT(device.manufacturer,' ',device.model)" > "$OUT_DIR/dim-model-${pname}-${ver}.csv" || true
        ver_dim "$ctbl" "$stbl" "$ver" "operating_system.display_version"             > "$OUT_DIR/dim-os-${pname}-${ver}.csv"    || true
        ver_blame "$ctbl" "$ver"                                                       > "$OUT_DIR/blame-${pname}-${ver}.csv"     || true
      fi
      if [ "$_has_screen" = 1 ]; then
        ver_dim_nd "$ctbl" "$ver" "$DIM_SCREEN_EXPR_W" "$_dim_et" > "$OUT_DIR/dim-screen-${pname}-${ver}.csv" || true
      fi
      # ⛔ **版本缺席必须显式留痕**，不能靠「文件不存在」静默省略（镜头 6：缺失可不可见）
      DIM_ABSENT="${DIM_ABSENT}${pname}\t${ver}\t${_has_fatal}\t${_has_screen}\n"
    done <<< "$(main_versions "$stbl")"
  done
else
  echo "--- ⚠️ bq 不可用，跳过主力版本放量段（不影响变化摘要）---"
fi

# ── 4b. 崩溃侧周度基准（analyst G10：二段全是孤立当期值，metrics-history 是 L1 的
#        天级口径，⛔ 不可混用——L2 自建 7d 快照历史，upsert by (day,平台,版本)）────────
WEEKLY_HIST="$STATE/weekly-metrics.jsonl"
ADOPT_WOW_MD=""
if [ "$ADOPT_OK" = "1" ] && [ -n "$ADOPT_ROWS" ]; then
  while IFS=$'\t' read -r _wp _wv _ws _wd _wc _wr _wf _wa _wn; do
    [ -n "$_wp" ] || continue
    _wa_n="${_wa%% *}"; _wn_n="${_wn%% *}"   # 「45 次 0.67%」→「45」；「— 无此概念」→「—」
    if [ -s "$WEEKLY_HIST" ]; then
      _prev="$(jq -cs --arg p "$_wp" --arg v "$_wv" --arg c "$WOW_CUT" \
        '[.[] | select(.platform==$p and .version==$v and .day <= $c)] | last // empty' "$WEEKLY_HIST" 2>/dev/null || true)"
      if [ -n "$_prev" ]; then
        _pd="$(printf '%s' "$_prev" | jq -r '.day')"
        ADOPT_WOW_MD="${ADOPT_WOW_MD}> 环比 ${_wp} ${_wv}（vs ${_pd}）：崩溃 $(printf '%s' "$_prev" | jq -r '.crash // "—"')→${_wc} · ANR $(printf '%s' "$_prev" | jq -r '.anr // "—"')→${_wa_n} · 非致命 $(printf '%s' "$_prev" | jq -r '.nf // "—"')→${_wn_n} · crash-free $(printf '%s' "$_prev" | jq -r '.cfree // "—"')→${_wf}\n"
      fi
    fi
  done <<< "$ADOPT_ROWS"
  # upsert：删掉今天已有的行再整批追加（同日重跑不膨胀）；保留 120 天
  _wh="$(mktemp)"
  { [ -s "$WEEKLY_HIST" ] && jq -c --arg d "$DAY" --arg cut "$(day_ago 120)" \
      'select(.day != $d and .day >= $cut)' "$WEEKLY_HIST" 2>/dev/null; } > "$_wh" || true
  printf '%s' "$ADOPT_ROWS" | while IFS=$'\t' read -r _wp _wv _ws _wd _wc _wr _wf _wa _wn; do
    [ -n "$_wp" ] || continue
    jq -nc --arg p "$_wp" --arg v "$_wv" --arg d "$DAY" --arg c "$_wc" --arg f "$_wf" \
      --arg a "${_wa%% *}" --arg n "${_wn%% *}" \
      '{platform:$p, version:$v, day:$d, crash:$c, cfree:$f, anr:$a, nf:$n}'
  done >> "$_wh"
  mv "$_wh" "$WEEKLY_HIST"
fi

# ── 5a. TOP N 事件下钻（change crash-issue-drilldown）──────────────────────
# ⚠️ 取数函数**必须定义在这里**（调用点之前）——bash 顺序执行，定义在文件后半的
#    渲染函数区会报 `dd_fetch: command not found`，而 `|| true` 会把 127 吞掉，
#    结果是空产物 + 退出码 0（2026-08-24 实测跑了一轮才发现）。
dd_fetch() { # $1=crashlytics表 $2=版本列表(空格分隔) $3=错误类型 → CSV（无表头）
  local vers="" v
  for v in $2; do [ -n "$v" ] && vers="${vers:+$vers,}\"$v\""; done
  [ -n "$vers" ] || return 0
  bqq csv "$(q_render crash-issue-drilldown.sql TABLE="$1" DAYS="$WEEK_DAYS" VERSIONS="$vers" \
      ERROR_TYPES="$3" TOP_N="$DD_TOP_N" FG_NORM="${SQL_FG_NORM}")" | tail -n +2   # ⛔ 不吞退出码：DD_*_OK 靠它区分「没有」和「没取到」
}
# 复用 5. 已解析出的主力版本；SQL 自己选 top N（不从快照取 id——快照只有 FATAL，
# 会让按受影响安装排第一的那个 ANR 整个消失）。bq 不可用时整段降级，不阻塞周报。
DD_IOS_CSV="$OUT_DIR/drilldown-ios.csv"; DD_AND_CSV="$OUT_DIR/drilldown-android.csv"
: > "$DD_IOS_CSV"; : > "$DD_AND_CSV"
if [ "$ADOPT_OK" = "1" ]; then
  step "TOP ${DD_TOP_N} 事件下钻（bq，窗口 ${WEEK_DAYS}d）"
  # ⚠️ 记下取数是否成功：空产物有两种成因——「本窗口真的没有 issue」与「取数挂了」，
  #    ⛔ 两者渲染成同一句「无可下钻的 issue」会把故障读成好消息。
  DD_IOS_OK=1; DD_AND_OK=1
  dd_fetch "$PROJECT.firebase_crashlytics.com_prime_dino_english_IOS_REALTIME" \
    "$IOS_TOP2_VERS" "'NON_FATAL'" > "$DD_IOS_CSV" || DD_IOS_OK=0
  dd_fetch "$PROJECT.firebase_crashlytics.com_prime_dino_english_ANDROID_REALTIME" \
    "$AND_TOP2_VERS" "'FATAL','ANR'" > "$DD_AND_CSV" || DD_AND_OK=0
  echo "  iOS $(grep -c . "$DD_IOS_CSV" 2>/dev/null || true) 行（ok=${DD_IOS_OK}） · Android $(grep -c . "$DD_AND_CSV" 2>/dev/null || true) 行（ok=${DD_AND_OK}）"
fi

# ── 5b. 性能段（design D8/D9，L2 独占，不进台账，不出根因）────────────────
# 复用 5. 已解析出的主力版本（会话量 top2），复用 L1 现有 SQL（perf-traces/screens/network.sql），
# 只改窗口天数为 WEEK_DAYS——同一份 SQL 两条链路各自套用不同窗口，口径一致（design D9）。
# 只给趋势 / 可定位对象 / 下一步取证方向，不出根因与修复方案（硬约束，见 CLAUDE.md）。
# 时间助手与 tbl_max 原本定义在下方「取数区间」段，为供本段的停更判定使用而前移（定义唯一，未复制）。
RUN_EPOCH="$(date +%s)"
tbl_max() { [ -n "$1" ] || { echo ""; return 0; }
  bqq csv "SELECT FORMAT_TIMESTAMP('%Y-%m-%d %H:%M UTC', MAX(event_timestamp)) AS ts FROM \`$1\`" \
    | tail -n +2 | tail -1 || true; }
PERF_OK=0
IOS_PERF_STALE=""; AND_PERF_STALE=""; IOS_PERF_MAX=""; AND_PERF_MAX=""   # bq 不可用时也要有定义（set -u）
PERF_UNTIL=""; PERF_LCD=""; PERF_WIN_START=""                          # 同上：完整日窗口三件套
PERF_WINDOW_MODE=legacy   # 本轮性能窗口口径；⚠️ 只有真取到 LCD 才算 complete_day
PERF_WOW_CROSS=0          # 本轮有没有出现「新口径 vs 旧口径」的 WoW（决定表下要不要出那句解释）
IOS_PERF_TBL="$PROJECT.firebase_performance.com_prime_dino_english_IOS"
AND_PERF_TBL="$PROJECT.firebase_performance.com_prime_dino_english_ANDROID"
PERF_ROWS=""    # TSV：平台/版本/启动P50/启动P95/慢帧最差页/慢帧率/冻结率（最差页，自带 % 和页面名）/接口错误率（列以制表符分隔）
# 周环比基准（7.4）：按 (平台,版本) 存最近几轮的性能快照，供 WoW 对比；无基准则显式标明而非显示零变化。
PERF_HISTORY="$STATE/perf-history.jsonl"
# 卡片 P95 趋势图的样本闸门（Q4）：与日报 PERF_P95_SAMPLE_MIN 同一个环境变量、同一缺省值
# （P95 在 n<20 时退化成最大值）。
WEEK_P95_SAMPLE_MIN="${CRASH_REPORT_PERF_P95_SAMPLE_MIN:-20}"
PERF_MISSING=""   # TSV「平台 版本 kind 日期」：kind=stale_fetch(本轮未取到) / never(尚无数据)
# 第 3 态细分（change crash-data-completeness C 组，与 L1 同一判据）。
# ⛔ 数据源是 **perf-history.jsonl**（性能侧 p50/p95），⚠️ tasks 3.6 原文写的
#    `weekly-metrics.jsonl` 是**崩溃侧**周度基准（crash/cfree/anr/nf），里面没有任何性能字段。
# ⛔ 也不可混用 L1 的 metrics-history.jsonl——那是天级口径（见本文件 4b 段既有注释）。
# ⛔ 判据必须显式判 `!= null`，MUST NOT 用真值性判断（0 是合法值，见 L1 同名约束）。
perf_hist_last_day() { # $1=平台名(iOS/Android) $2=版本 → 最后一次有值的日期，无则空
  [ -s "$PERF_HISTORY" ] || { echo ""; return 0; }
  jq -rs --arg p "$1" --arg v "$2" \
    '[.[] | select(.platform==$p and .version==$v and ((.p50 != null) or (.p95 != null))) | .day] | last // ""' \
    "$PERF_HISTORY" 2>/dev/null || true
}
PERF_HISTORY_KEEP="${CRASH_REPORT_PERF_HISTORY_KEEP:-12}"   # 12 周，约一季度
if [ "$ADOPT_OK" = "1" ]; then
  step "性能段（bq，窗口 ${WEEK_DAYS}d）"
  perf_row() { # $1=平台标签 $2=perf表 $3=版本 → 一行 TSV（失败字段留空，由调用方判定缺数原因）
    local pname="$1" tbl="$2" ver="$3" traces screens net p50 p95 wscreen wslow frozen neterr _lastd
    # 完整日闭区间 [LCD−(WEEK_DAYS−1), LCD]；窗口两端由调用方算好，⛔ 共享层不设默认值（bin/lib/query.sh）。
    # 无 LCD（性能表连 MAX 都取不到）时不发查询：空日期喂给 BETWEEN 会让 BigQuery 报类型错，
    # 徒增一条失败查询与一段 stderr，而结果与直接留空完全一样。
    if [ -z "$PERF_LCD" ]; then
      # 整行皆空 = 该版本本轮没有任何性能数据 → 分两种情况登记，供表下注解区分
    # 「正常滞后，明天就有」与「取数故障，要查」（design D5 第 3 态细分）。
    if [ -z "${p50}${p95}${wscreen}${frozen}${neterr}" ]; then
      _lastd="$(perf_hist_last_day "$pname" "$ver")"
      if [ -n "$_lastd" ]; then PERF_MISSING="${PERF_MISSING}${pname}	${ver}	stale_fetch	${_lastd}
"
      else PERF_MISSING="${PERF_MISSING}${pname}	${ver}	never	
"
      fi
    fi
    PERF_ROWS="${PERF_ROWS}${pname}	${ver}	—	—	—	—	—	—	—（无基准）
"
      return 0
    fi
    traces="$(trap - ERR; bqq csv "$(q_render perf-traces.sql TABLE="$tbl" LCD_START="$PERF_WIN_START" LCD_END="$PERF_LCD" VERSIONS="\"$ver\"")" | tail -n +2 || true)"
    screens="$(trap - ERR; BQ_MAX_ROWS="$PERF_SCREENS_MAX" bqq csv "$(q_render perf-screens.sql LIMIT="$PERF_SCREENS_MAX" TABLE="$tbl" LCD_START="$PERF_WIN_START" LCD_END="$PERF_LCD" VERSIONS="\"$ver\"")" | tail -n +2 || true)"
    net="$(trap - ERR; bqq csv "$(q_render perf-network.sql TABLE="$tbl" LCD_START="$PERF_WIN_START" LCD_END="$PERF_LCD" VERSIONS="\"$ver\"")" | tail -n +2 || true)"
    # `|| true`：性能表停更时 traces 为空，grep 无匹配返回 1，pipefail 让赋值整体失败，
    # set -e 直接杀掉整跑（同源问题在 L1 是误报告警，见 crash-daily.sh collect_window）。
    p50="$(printf '%s\n' "$traces" | grep '^_app_start,' | cut -d, -f3 | head -1 || true)"
    p95="$(printf '%s\n' "$traces" | grep '^_app_start,' | cut -d, -f4 | head -1 || true)"
    # 样本数（perf-traces.sql 第 2 列）：写进历史，供卡片 P95 趋势图做样本闸门（Q4）
    p_n="$(printf '%s\n' "$traces" | grep '^_app_start,' | cut -d, -f2 | head -1 || true)"
    wscreen="$(sed -n 1p <<< "$screens" | cut -d, -f1)"
    wslow="$(sed -n 1p <<< "$screens" | cut -d, -f3)"
    # 冻结最差页 = 全部页面里冻结率最高的那个，⛔ 不取慢帧最差那一行（F87）
    frozen="$(printf '%s\n' "$screens" | csv2tsv | sort -t$'\t' -k4,4 -gr | awk -F'\t' 'NR==1 && $4 != "" {if ($4+0 > 0) printf "%s%%（%s）", $4, $1; else printf "0%%"}')"
    # csv2tsv：NETWORK_REQUEST 的 event_name 是 URL，可能含逗号（见 csv2tsv 处注释）
    neterr="$(printf '%s\n' "$net" | csv2tsv | awk -F'\t' '{e+=$5; n+=$2} END{if(n>0) printf "%.2f", e/n*100}')"
    # 三态缺数判定（design 缺数三态，简化为周报够用的两态）：表不存在/查询失败 → 空值走「⚠️ 数据未同步」；
    # 表存在但该版本无样本（HAVING 阈值过滤掉）→ 空值走「该版本无数据」。两者在渲染时统一显示 —，
    # 性能段不做告警判定（design D8：只给趋势，不触发红黄绿），故不需要像 L1 那样细分三态文案。
    # WoW：基准取同 (平台,版本) 中 day <= 今天−4 的最近一条，⛔ **不是 last**——
    # last 会取到同一天早些时候的跑批（同日重跑各追加一条），实测 2026-08-24 三次跑批后
    # iOS 1.5.3 报「WoW 持平」，而真上周（08-22 578ms → 701ms）应是 +123ms（analyst G9）。
    # 基准日直接写进文案（vs 08-17），读者自己能看出比的是哪天——比隐式假设「上周」诚实。
    local prev_rec prev_p95="" prev_day="" prev_mode="" wow="" wow_cell="—（无基准）"
    if [ -s "$PERF_HISTORY" ]; then
      prev_rec="$(jq -cs --arg p "$pname" --arg v "$ver" --arg c "$WOW_CUT" \
        '[.[] | select(.platform==$p and .version==$v and .day <= $c)] | last // empty' "$PERF_HISTORY" 2>/dev/null || true)"
      if [ -n "$prev_rec" ]; then
        prev_p95="$(printf '%s' "$prev_rec" | jq -r '.p95 // empty' 2>/dev/null || true)"
        prev_day="$(printf '%s' "$prev_rec" | jq -r '.day // empty' 2>/dev/null || true)"
        # ⛔ 基准是旧口径就必须说出来，不能静默给数（design D8）：旧口径的 7 天窗首尾两天残缺，
        #    与完整日窗比出来的差值里混着「窗口形状变了」这一项，读者会当成真实变化。
        prev_mode="$(printf '%s' "$prev_rec" | jq -r '.window_mode // "legacy"' 2>/dev/null || true)"
      fi
    fi
    if [ -n "${prev_p95:-}" ] && [ -n "$p95" ]; then
      local delta; delta="$(awk -v a="$p95" -v b="$prev_p95" 'BEGIN{printf "%.0f", a-b}' 2>/dev/null || true)"
      if [ -n "$delta" ]; then
        if [ "$delta" -gt 0 ] 2>/dev/null; then wow="（WoW P95 +${delta}ms↑ 变差 vs ${prev_day}）"; wow_cell="+${delta}ms↑（vs ${prev_day}）"
        elif [ "$delta" -lt 0 ] 2>/dev/null; then wow="（WoW P95 ${delta}ms↓ 变好 vs ${prev_day}）"; wow_cell="${delta}ms↓（vs ${prev_day}）"
        else wow="（WoW P95 持平 vs ${prev_day}）"; wow_cell="持平（vs ${prev_day}）"; fi
        # 跨口径就在格子里挂个记号，完整解释放表下说一次——⛔ 每格重复一整句会把列宽撑爆
        if [ -n "$prev_mode" ] && [ "$prev_mode" != complete_day ]; then
          wow_cell="${wow_cell} ⚠️跨口径"; wow="${wow}⚠️ 基准为旧窗口口径"; PERF_WOW_CROSS=1
        fi
      fi
    else
      wow="（无近周基准，本轮建立）"
    fi
    PERF_ROWS="${PERF_ROWS}${pname}	${ver}	${p50:-—}	${p95:-—}	${wscreen:-—}	${wslow:-—}	${frozen:-—}	${neterr:-—}	${wow_cell}
"
    echo "  ${pname} ${ver}：启动 P50 ${p50:-—}ms / P95 ${p95:-—}ms ${wow} · 慢帧最差页 ${wscreen:-—} ${wslow:-—}% · 冻结最差页 ${frozen:-—} · 接口错误率 ${neterr:-—}%"
    # 落一行到历史（本轮快照，供下周环比），只在拿到值时写，避免用空值污染基准
    if [ -n "$p95" ] || [ -n "$p50" ]; then
      # ⛔ 按 (平台,版本,日) upsert 而非裸 append：同日重跑各追一条会把 KEEP=12 的窗口吃光
      #    （实测 Android 1.5.1 的 12 条全在 08-20/08-22 两天里），WoW 基准随之失效。
      if [ -s "$PERF_HISTORY" ]; then
        local _ph; _ph="$(mktemp)"
        jq -c --arg p "$pname" --arg v "$ver" --arg d "$DAY" \
          'select((.platform==$p and .version==$v and .day==$d) | not)' "$PERF_HISTORY" > "$_ph" 2>/dev/null \
          && mv "$_ph" "$PERF_HISTORY" || rm -f "$_ph"
      fi
      # ⚠️ window_mode 标记这条记录取自哪套窗口（change crash-data-completeness，design D8）：
      #   legacy       —— 锚在跑批时刻的 7 天滚动窗，首尾两天都残缺
      #   complete_day —— 完整日闭区间 [LCD-6, LCD]
      # ⛔ 不回填不重算旧行；缺该字段的旧行一律读作 legacy。
      # ⚠️ n 是 change crash-report-attention-tiers 起新增的字段；旧行没有它，读取侧按「无 n」单独处理（Q4）
      jq -nc --arg p "$pname" --arg v "$ver" --arg d "$DAY" --arg p50 "${p50:-}" --arg p95 "${p95:-}" \
        --arg wm "$PERF_WINDOW_MODE" --arg n "${p_n:-}" \
        '{platform:$p, version:$v, day:$d, window_mode:$wm, p50:($p50|tonumber? // null), p95:($p95|tonumber? // null), n:($n|tonumber? // null)}' >> "$PERF_HISTORY"
    fi
  }
  PERF_OK=1
  IOS_PERF_MAX="$(tbl_max "$IOS_PERF_TBL")"; AND_PERF_MAX="$(tbl_max "$AND_PERF_TBL")"
  IOS_PERF_STALE="$(stale_days "$RUN_EPOCH" "$IOS_PERF_MAX" "$WEEK_DAYS")"
  AND_PERF_STALE="$(stale_days "$RUN_EPOCH" "$AND_PERF_MAX" "$WEEK_DAYS")"
  [ -n "$IOS_PERF_STALE" ] && echo "  ⚠️ iOS 性能表已停更 ${IOS_PERF_STALE} 天（截至 ${IOS_PERF_MAX}）"
  [ -n "$AND_PERF_STALE" ] && echo "  ⚠️ Android 性能表已停更 ${AND_PERF_STALE} 天（截至 ${AND_PERF_MAX}）"
  # 完整日窗口（change crash-data-completeness，与 L1 同一判据、同一实现）：
  # ⚠️ LCD 必须由**性能表**的 MAX 算出——下方「取数区间」的 DATA_UNTIL 取的是 sessions 活表，
  #    那是实时源、恒为「刚才」，拿它算 LCD 会得到今天，把整个残日全掺进来。⛔ 两者不可混用。
  PERF_UNTIL="$(printf '%s\n%s\n' "$IOS_PERF_MAX" "$AND_PERF_MAX" | grep -v '^$' | sort -r | head -1 || true)"
  PERF_LCD="$(last_complete_day "$PERF_UNTIL")"
  PERF_WIN_START="$(day_shift "$PERF_LCD" "-$((WEEK_DAYS - 1))")"
  if [ -n "$PERF_LCD" ]; then PERF_WINDOW_MODE=complete_day; fi
  if [ -n "$PERF_LCD" ]; then echo "  性能完整日窗口：$PERF_WIN_START ~ $PERF_LCD"
  else echo "  ⚠️ 性能表无最新时间戳，完整日窗口无法确定——性能段各列留空走既有缺数渲染"; fi
  while IFS= read -r v; do [ -n "$v" ] && perf_row "iOS" "$IOS_PERF_TBL" "$v"; done <<< "$IOS_TOP2_VERS"
  while IFS= read -r v; do [ -n "$v" ] && perf_row "Android" "$AND_PERF_TBL" "$v"; done <<< "$AND_TOP2_VERS"
  # 保留最近 N 条同 (platform,version) 记录：避免无限增长
  if [ -s "$PERF_HISTORY" ]; then
    PERF_HIST_TMP="$(mktemp)"
    jq -sc --argjson keep "$PERF_HISTORY_KEEP" \
      'group_by(.platform + "|" + .version) | map(.[-$keep:]) | flatten | .[] ' \
      "$PERF_HISTORY" 2>/dev/null > "$PERF_HIST_TMP" && mv "$PERF_HIST_TMP" "$PERF_HISTORY" || rm -f "$PERF_HIST_TMP"
  fi
else
  echo "--- ⚠️ bq 不可用，跳过性能段（崩溃段变化摘要不受影响，design 缺数不告警）---"
fi

# ── 取数区间（双时区）─────────────────────────────────
# 与日报同一套口径：起点 = 本次跑批时刻 − WEEK_DAYS 天（latest-versions.sql / crash-rate.sql
# 里都是 TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL {{DAYS}} DAY)，下界锚在跑批时刻）；
# 终点 = sessions 活表实际取到的最新事件时间。起点是「查询下界」不是「首条数据时间」。
# bq 不可用时整段降级为空字符串，周报照发（核心是 MCP 变化摘要）。
TZ_LABEL="$(date '+%z')"
DATA_UNTIL="—"
if [ "$ADOPT_OK" = "1" ]; then
  _MI="$(tbl_max "$PROJECT.firebase_sessions.com_prime_dino_english_IOS_REALTIME")"
  _MA="$(tbl_max "$PROJECT.firebase_sessions.com_prime_dino_english_ANDROID_REALTIME")"
  DATA_UNTIL="$(printf '%s\n%s\n' "$_MI" "$_MA" | grep -v '^$' | sort -r | head -1 || true)"
  [ -n "$DATA_UNTIL" ] || DATA_UNTIL="—"
fi
WIN_COMPACT="$(win_compact "$RUN_EPOCH" "$TZ_LABEL" "$WEEK_DAYS" "$DATA_UNTIL")"
WIN_FULL="$(win_full "$RUN_EPOCH" "$TZ_LABEL" "$WEEK_DAYS" "$DATA_UNTIL")"
echo "  取数区间 ${WEEK_DAYS}d：$WIN_COMPACT"

# ── 6. 组装播报 ───────────────────────────────────────
# ⚠️ 段一**同时进卡片与文档**（卡片的 markdown 块 / 文档正文），二者共用本组函数。
#    Firebase 直达链接只能进文档：群卡片一屏十几条变化各挂一个 console URL，版面立刻不能看。
# ⛔ 不为此复制出「卡片版」「文档版」两份渲染——那正是 F35 的形状（卡片表格的列集合有两个
#    定义点，改一处就让预览与实发不一致）。改为**一个定义点、两次调用**，靠参数区分。
_chg_rows() { # $1=平台key $2=桶名 $3=图标与词 $4=是否带事件数(1/0) $5=是否带链接(1/0)
  local k="$1" bucket="$2" mark="$3" with_events="$4" want_link="$5"
  local id title events vers vtxt suffix idtok u fixstatus fixcommit fixrc fixold fixver fixtxt
  # ⚠️ 与 fixmap 左连接：命中的行把修复状态**并进本行**，而不是让 _fix_rows 再单独出一行。
  #    2026-09-07 实测：`470ed3ef` 同时满足「消失」（本周窗口无事件）与「已修待验」
  #    （有修复提交、且提交后无更晚事件）——两者不矛盾，是同一件事的观察与解释，
  #    但分成两行、各带一个不同的描述（issue 标题 vs commit subject）会被读成两条打架的记录。
  # ⛔ 括注只放短 hash，不放 commit subject：卡片列宽装不下，subject 留给周报文档。
  local fmap="${FIXMAP_FILE:-}"; [ -s "$fmap" ] || fmap=/dev/null
  while IFS=$'\t' read -r id title events vers fixrc fixold fixver fixstatus fixcommit; do
    [ -n "$id" ] || continue
    # 版本构成：⚠️ **只在跨版本时出括注**——单版本时它与主数字重复，只增噪音。
    # ⛔ 全角括号先条件赋值再拼接，禁 ${var:+（...）}：bash 会把全角字节并进变量名。
    vtxt=""
    if [ -n "$vers" ] && [ "$vers" != "null" ] \
       && [ "$(printf '%s' "$vers" | jq 'length' 2>/dev/null || echo 0)" -gt 1 ]; then
      vtxt="（$(printf '%s' "$vers" | jq -r 'map("\(.version) \(.n)") | join(" · ")')）"
    fi
    suffix=""
    [ "$with_events" = "1" ] && suffix=" · ${events} 事件"
    # ⚠️ 展示用 8 位短 id，链接里用完整 32 位——两者各取所需，不需要反查。
    # ⛔ 链接版**不加反引号**：md2docx.py 的链接正则是 `\[text\](url)`，不处理嵌套行内代码，
    #    `[`id`](url)` 会渲染成字面反引号。聊天侧无链接，用反引号让 id 在正文里可辨。
    idtok="\`${id:0:8}\`"
    if [ "$want_link" = "1" ]; then
      u="$(issue_url "$k" "$id")"
      [ -n "$u" ] && idtok="[${id:0:8}]($u)"
    fi
    # ⛔ 全角括号先条件赋值再拼接，禁 ${var:+（...）}
    fixtxt=""
    if [ -n "$fixcommit" ]; then
      # ⛔ 同 _fix_rows：已关闭优先（R4）。⚠️ 这是第三条渲染路径——改一处不够。
      _cr_state="$(printf '%s' "$ISSUE_STATES_JSON" | jq -r --arg k "$id" '.[$k] // ""' 2>/dev/null || true)"
      # ⛔ 状态 → 文案只走 fix_mark（core/fixrelease.sh，全仓唯一定义）：这里曾自写 if/elif 且以
      #    「其余一律修了仍在」兜底，与 _fix_rows 各一份——新状态一进来就被说成修复无效（change crash-fix-release-status）。
      _cr_mark="$(fix_mark "$fixstatus" "$fixrc" "$fixold" "$_cr_state" "$fixver")"
      fixtxt="（${_cr_mark} · ${fixcommit}）"
    fi
    printf -- '- %s %s %s%s%s%s\n' "$mark" "$idtok" "$title" "$suffix" "$vtxt" "$fixtxt"
  done < <(echo "$DIFF" | jq -r --slurpfile fm "$fmap" --arg k "$k" --arg b "$bucket" '
      ($fm[0].mapped // {}) as $m
      | .[$k][$b][]?
      | [ .id, .title, (.events // ""),
          (if .versions == null then "null" else (.versions|tojson) end),
          # ⛔ IFS=制表符属空白类，**连续空字段会被合并、后续字段左移**（实测：缺 release_check 的条目
          #    被读成「发版判定不可得」）。新字段从源头给非空缺省，且排在可能为空的 status/commit 之前。
          ((($m[.id] // {}).release_check // "ok")), ((($m[.id] // {}).old_build_events // 0) | tostring),
          # 已验证（change crash-report-issue-tally）：true / false，⛔ 不输出空串（理由同上）
          ((($m[.id] // {}).verified // false) | tostring),
          (($m[.id] // {}).status // ""), (($m[.id] // {}).commit // "") ] | @tsv' 2>/dev/null || true)
  # ⛔ 必须显式 return 0：末尾的条件判断为假会让函数返回 1，而调用方在 set -e 下会整脚本退出。
  return 0
}

# ⛔ **数据源是 fixmap，不是当周快照**（2026-09-07 生产核验）。
#    旧写法读 `DIFF.$k.fixed_pending`（= 快照里 fix_commit != null），当轮实测输出 **0 条**，
#    而同一轮台账时间线有 **2 条**——两者本就不同源，台账走 render-ledger.sh 的 fixmap.mapped。
#    根因不是平台过滤（那条 e15bbcd 已经拆掉了），是**快照当不了源**：issue 一旦修好、
#    7 天窗内不再崩就掉出快照，而那**正是「已修待验」的定义**。以快照为源，只有
#    「修了但还在崩」的才有机会被渲染出来，恰好把该顶到卡片上的那一类全过滤掉。
# ⚠️ 状态取 fixmap 自己的 `status`，⛔ 不得写死「已修待验」——scan-fix-commits.sh 比较过
#    提交时间与最大事件时间，已经判好了「已修待验」与「修了仍在」两态（spec
#    crash-perf-fix-status-reconcile），写死会把后者说成前者，方向正好相反。
# ⚠️ 标题用提交 subject 而非 issue title：这些 issue 通常**不在**当周快照里，拿不到 title。
_fix_rows() { # $1=平台key $2=是否带链接(1/0)
  local k="$1" want_link="${2:-0}"
  local id plat status commit rc old ver subject mark idtok u
  [ -s "$FIXMAP_FILE" ] || return 0
  while IFS=$'\t' read -r id plat status commit rc old ver subject; do
    [ -n "$id" ] || continue
    # ⛔ **已关闭优先**（失效模式 R4）：fixmap 来自「永久保留不清理」的事实层缓存，
    #    2026-09-11 实测卡片上 6 条「已修待验」中 4 条在 Crashlytics 已是 CLOSED。
    #    ⚠️ 台账那侧（render-ledger.sh）已先接上，卡片这条路径**当时漏了**——
    #    同一个数据源两条渲染路径，只堵一条等于没堵。
    _fr_state="$(printf '%s' "$ISSUE_STATES_JSON" | jq -r --arg k "$id" '.[$k] // ""' 2>/dev/null || true)"
    mark="$(fix_mark "$status" "$rc" "$old" "$_fr_state" "$ver")"   # 唯一定义，见 _chg_rows 同处注释
    # ⛔ 与 _chg_rows 同一条约定：链接版不加反引号（md2docx.py 的链接正则不处理嵌套行内代码）。
    idtok="\`${id:0:8}\`"
    if [ "$want_link" = "1" ]; then
      u="$(issue_url "$k" "$id")"
      [ -n "$u" ] && idtok="[${id:0:8}]($u)"
    fi
    printf -- '- %s %s %s · %s\n' "$mark" "$idtok" "$subject" "$commit"
  done < <(jq -rn --slurpfile fm "$FIXMAP_FILE" --argjson diff "$DIFF" --arg k "$k" '
             # 变化行已经渲染过的 id 不再单独成行——保证 fixmap 每条在卡片上**恰好出现一次**
             ([ $diff[$k].new[]?, $diff[$k].regressed[]?, $diff[$k].spiked[]?,
                $diff[$k].resolved[]? ] | map(.id)) as $shown
             | ($fm[0].mapped // {}) | to_entries[]
             | select(.value.platform == $k)
             | select(.key as $i | $shown | index($i) | not)
             # ⚠️ subject 放最后：它是自由文本，放中间时 read 会把后续字段错位（含制表符时）
             | [.key, .value.platform, .value.status, .value.commit,
                # ⛔ 不得输出空字段：IFS=制表符会合并连续空字段、让后续字段左移（同 _chg_rows）
                (.value.release_check // "ok"), ((.value.old_build_events // 0) | tostring),
                ((.value.verified // false) | tostring),
                # 只取 subject 首行、60 字：曾把整段提交正文拼进卡片（2026-10-05 生产卡片实证）。
                # ⚠️ 在 jq 里截（按码点），⛔ 不用 bash ${s:0:60}——cron 下 locale 可能是 C，会按字节切坏 UTF-8
                ((.value.subject // "") | split("\n")[0] | .[0:60])] | @tsv' \
           2>/dev/null || true)
  # ⛔ 同 _chg_rows：必须显式 return 0。
  return 0
}

sec() { # $1=平台名 $2=json key $3=1 带控制台链接（文档用），0/缺省不带（卡片用）
  local name="$1" k="$2" want_link="${3:-0}"
  local total events
  total=$(echo "$DIFF" | jq -r ".$k.total")
  events=$(echo "$DIFF" | jq -r ".$k.events")
  # 口径已从 MCP topIssues（只含 OPEN）换成 BigQuery 事件级（含已关闭 issue），
  # 再写 OPEN 就是错的——已关闭但仍在崩的 issue 正是当初迁移的动机。
  printf '**%s** — FATAL issue %s 个 / 近 7 天 %s 事件\n' "$name" "$total" "$events"
  [ "$IS_BASELINE" = "1" ] && { printf '（首次运行，建立基线，不列新增）\n'; return 0; }
  # ⚠️ 顺序：新增 → 回归 → 暴涨 → 消失。「回归」与「新增」必须分列——回归意味着修复失效
  #    或场景重现，与全新问题的处置方式不同（spec crash-perf-issue-lifecycle）。
  _chg_rows "$k" new       "🆕 新增" 1 "$want_link"
  _chg_rows "$k" regressed "🔁 回归" 1 "$want_link"
  _chg_rows "$k" spiked    "📈 暴涨" 1 "$want_link"
  _chg_rows "$k" resolved  "✅ 消失" 0 "$want_link"
  # ⚠️ 双端都渲染（e15bbcd 拆掉的 ios-only 过滤，⛔ 不得复活）：fixmap 里的条目**非 null 即无歧义**
  #    ——提交信息里确实引用了这个 issue。有歧义的是 null（Android 无强制规则时 null ≠ 未修），
  #    而 null 本就进不了 fixmap。数据源为何不能是快照，见 _fix_rows 上方。
  _fix_rows "$k" "$want_link"
  # 必须显式 return 0：本函数末尾若以可能求值为假的语句结尾会返回 1，
  # 而 CHANGES_MD="$(sec ...)" 在 set -e 下会因此整脚本退出（旧版嵌在 heredoc 里侥幸没暴露）。
  return 0
}
# 卡片版不带链接、文档版带链接（design D7）。⛔ 两者出自同一个 sec()，不是两份拷贝。
# ⚠️ 卡片版**也带链接**（change crash-card-issue-links）：段一在卡片里的载体是 markdown 块，
#    2026-09-01 实发实测**可点且列宽无变化**——`[2a800b33](url)` 只显示锚文本，与纯文本一样宽。
#    ⛔ 原先禁掉是把「裸 URL」与「markdown 链接」混为一谈了。卡片是多数人唯一会看的产物，
#    最该能下钻的地方不能只给灰色文本。⛔ 表格单元格另说：实测不渲染链接，那边保持无链接。
CHANGES_MD="$(sec "iOS" ios 1; printf '\n'; sec "Android" android 1)"

# 版本注记（change crash-version-notes）：函数在 bin/lib/card.sh，L1/L2 共用。
# ⚠️ 传的是**主力版本**（会话量 top2），与日报的「最新 N 版」常常不同——
#    同一条注记只出现在命中的那一份报告里，这是设计如此不是缺陷（design D3）。
VERSION_NOTES_MD="$(version_notes_md "$IOS_TOP2_VERS" "$AND_TOP2_VERS")"
# ⚠️ **消费点有三个，别只数两个**（2026-09-01 实施本 change 时就因此改错了地方）：
#   群消息 message.md（MSG heredoc）· 卡片（--arg ch）· 周报文档（printf '## 一、本周变化'）。
#   三者现在**用同一份带链接的内容**（change crash-card-issue-links 实测：卡片的 markdown 块
#   链接可点且不改宽度）。⛔ 但消费点仍是三个——改这里之前照样要数清楚。

# ── 回归数（change crash-recurrence-rate；2026-12-21 由「本周复发」改名「本周回归」，change crash-report-issue-tally）──
# ⛔ 「复发」一词自 2026-12-21 起专指「修复上线后新包仍崩」（卡片「📋 问题盘点」，用户定）；这里数的是
#    生命周期「🔁回归」（上一轮窗口无事件、本轮重现），两者不是一回事，⛔ 不得再叫「复发」。
# ⛔ **给分数不给百分比**：基准实测只有 14 个 key，1 个回归 = 7.1%、2 个 = 14.3%——
#    百分比在这个分母上是伪精度，且周与周之间跳动会被读成趋势。分数形态自带分母。
# ⛔ 三态判定**不在这里重算**，直接数已渲染的现状表——判定只在 render-ledger.sh 实现一次
#    （失效模式 F4：同一个值多来源必然漂移）。
# ⚠️ 「回归」= 该 issue 在上一轮基准日无记录、本轮重新出现。判定窗口是崩溃段的滚动窗口，
#    「消失」的含义是**窗口内无事件**，不是「已修复」。
# ⚠️ 台账取数带 LIMIT 20，issue 总数逼近 20 时掉出榜单再回来会被误计为回归
#    （实测 Android FATAL 7d 唯一 issue 数 13 < 20，暂未咬合）。
RECUR_MD=""
if [ "${LEDGER_RENDER_OK:-0}" = "1" ] && [ -s "$LEDGER_TABLE_FILE" ]; then
  # ⛔ 不能写 `$(grep -c … || echo 0)`：grep -c 零匹配时**既输出 "0" 又返回 1**，
  #    `|| echo 0` 会再追加一个 0，值变成 "0\n0"，后续 `[ … -gt 0 ]` 直接报
  #    「integer expression expected」（2026-08-24 实测踩到）。用 `|| true` 保留 grep 自己的 0。
  _rc_total="$(grep -c '^| \(iOS\|Android\) |' "$LEDGER_TABLE_FILE" 2>/dev/null || true)"; _rc_total="${_rc_total:-0}"
  _rc_regr="$(grep -c '回归' "$LEDGER_TABLE_FILE" 2>/dev/null || true)"; _rc_regr="${_rc_regr:-0}"
  if [ "$SEEN_WAS_ESTABLISHED" != "1" ]; then
    # ⛔ 基准未建立时**不显示 0/0，也不显示 0%**——「没有回归」与「还没法算」必须可分
    RECUR_MD="**本周回归**：本轮建立基准，回归数下轮起可用"
  elif [ "$_rc_regr" -gt 0 ]; then
    RECUR_MD="**本周回归**：${_rc_regr} / ${_rc_total}（${_rc_regr} 个 issue 在上一轮窗口内无事件，本轮重新出现；⛔ 不等于修复失效，复发见「📋 问题盘点」）"
  else
    RECUR_MD="**本周回归**：0 / ${_rc_total}（无 issue 回归）"
  fi
fi

# ── 发送策略（三态，2026-08-18 修订）──────────────────────
# 旧实现把「首跑不列新增」和「无变化不发」合成了一条，结果首跑连总数都发不出去，
# 而 spec 原文写的是首跑「只报总数」——是发，不是不发。
# 另外周报现在带主力版本放量段，每周都有实打实的数值：平稳的一周什么都不发，
# 看的人无法区分「这周很好」和「流水线挂了」——监控系统最忌讳的沉默。
if [ "$IS_BASELINE" = "1" ]; then
  WEEK_STATE="baseline"; WEEK_TAG="· 建立基线"
elif [ "$CHANGED" -gt 0 ]; then
  WEEK_STATE="changed";  WEEK_TAG=""
else
  WEEK_STATE="quiet";    WEEK_TAG="· ✅ 本周无新增"
  CHANGES_MD="$(printf '**✅ 本周无新增 / 暴涨 / 消失的 issue**\n\niOS FATAL issue %s 个 · Android FATAL issue %s 个（近 7 天）' \
    "$(echo "$DIFF" | jq -r '.ios.total')" "$(echo "$DIFF" | jq -r '.android.total')")"
fi

IOS_BR="$(git -C "$REPOS_ROOT/dino-english-ios" rev-parse --abbrev-ref HEAD)"
AND_BR="$(git -C "$REPOS_ROOT/dino-english-android" rev-parse --abbrev-ref HEAD)"
# 口径行同时承担「本周有没有分析」的告知——卡片读者多数不会点进文档，
# 缺分析必须在卡片上就看得见，否则会被读成「本周无异常」。
ANALYSIS_NOTE="根因与修复方案见完整报告（**未经人工复核**，落地前须验证）"
[ "$ANALYSIS_OK" = "1" ] || ANALYSIS_NOTE="⚠️ **本周无深度分析**（${ANALYSIS_SKIP_REASON}）；数据与台账不受影响"
# 数据源停更 ≠ 本周性能平稳。缺了这句，导出断更会被读成「没什么变化」（2026-08-21 日报踩到）。
PERF_STALE_NOTE=""
if [ -n "$IOS_PERF_STALE" ] || [ -n "$AND_PERF_STALE" ]; then
  _ist="正常"; [ -n "$IOS_PERF_STALE" ] && _ist="停更 ${IOS_PERF_STALE} 天（截至 ${IOS_PERF_MAX}）"
  _ast="正常"; [ -n "$AND_PERF_STALE" ] && _ast="停更 ${AND_PERF_STALE} 天（截至 ${AND_PERF_MAX}）"
  PERF_STALE_NOTE="$(printf '\n🟡 **性能数据源停更** — iOS %s · Android %s；Firebase→BigQuery 导出未产出，非流水线故障，本周性能段不可读作「平稳」。' "$_ist" "$_ast")"
fi
# 台账的 ANR 跟踪注解（change crash-ledger-anr-tracking）。
# ⛔ 这个数**放不进台账表块**——deliver.sh 的 block_replace 替换的是单个 <table>，
#    塞说明文字会把段落挤进表格位置。⇒ 放在每周重算的周报口径行里。
# ⚠️ 取数命中安全上界时，未入选数只能说「至少」（spec：不得把被截断的结果当全量）。
ANR_LEDGER_NOTE=""; ANR_LEDGER_LONG=""
if [ -s "$SNAP_NEW" ]; then
  _anr_in="$(jq -r '[((.anr.ios)//[])[], ((.anr.android)//[])[]] | length' "$SNAP_NEW" 2>/dev/null || echo 0)"
  _anr_below="$(jq -r '(((.anr_below.ios)//0) + ((.anr_below.android)//0))' "$SNAP_NEW" 2>/dev/null || echo 0)"
  _anr_trunc="$(jq -r 'if ((.anr_truncated.ios)//false) or ((.anr_truncated.android)//false) then "至少 " else "" end' "$SNAP_NEW" 2>/dev/null || echo "")"
  if [ "$_anr_in" != "0" ] || [ "$_anr_below" != "0" ]; then
    # ⛔ **短版**：NOTE_MD 被卡片与群消息**逐字节共用**（本文件 1504 行的注释写着这条，
    #    F37 同源）。初版在这里塞了 200 多字的判据解释，实测整条糊进了 card.json——
    #    卡片读者要的是「有没有、几条」，不是为什么这么筛。长版只进文档侧（见下方 ANR_LEDGER_LONG）。
    ANR_LEDGER_NOTE="$(printf '\n🟡 **台账 ANR 跟踪** — 本轮 %s 条入现状表，另有 %s%s 条单设备 ANR 未列入。' \
      "$_anr_in" "$_anr_trunc" "$_anr_below")"
    # 长版：⚠️ **只加在文档侧**，⛔ 不得并进 NOTE_MD。
    ANR_LEDGER_LONG="$(printf '\n> **台账的 ANR 入选判据**：受影响安装 ≥ 阈值，⛔ **不是 top N**。实测单设备长尾占绝大多数（本轮 %s 条里 %s 条只影响 1 台），在完全并列的取值上取 top N，成员资格由 issue_id 字典序决定——新条目一出现就把旧的挤出榜单，台账随即报「消失」、下轮报「回归」，而这些变化没有任何事实对应。\n> ⚠️ ANR 的「首次纳入」是**越过阈值那天**，不是首次发生那天，与 FATAL 的语义不同。\n> ⛔ ANR **不参与**变化摘要的新增/回归/消失/暴涨统计与回归数；但处置状态变更照常进变更时间线。\n' \
      "$((_anr_in + _anr_below))" "$_anr_below")"
  fi
fi
NOTE_MD="$(printf '变化摘要口径：BigQuery 事件级（含已关闭 issue，全版本），近 %s 天窗，**纯脚本取数不经模型**。\n取数区间 %sd：%s\n主力版本 = 近 %s 天会话量 top2 **∪ 当日会话量 top1**（上限 3，每行标注入选理由）。⚠️ 「当日主力」那一版的窗口累计可能很小——它入选是因为**现在线上跑的是它**，与「盘子里的大头」是两个问题。日报看的是「版本号最新的 2 个版本」，三者互补，不可混比。\n崩溃率 = 事件数/会话数 · 对照分支：iOS %s · Android %s
Crash-free 会话率 = 1 − 崩溃会话数/会话数，**会话口径**。⚠️ 与**用户**口径不同、**不可直接对照**；用户口径只有全版本的，取自 Firebase（= 看板顶部那个数），分版本的算不出——两个数据源的用户标识不同源。会话口径为**下界估计**，真实值不低于所示数字。
24 小时 / 7 天 / 30 天次数与台数按**全部版本**算，与 Firebase 同口径。
ANR 仅 Android（iOS 系统层无此概念）；ANR 率与崩溃率同分母，**与 Play 的用户感知 ANR 率口径不同，不可对照商店门槛**。非致命双端**不可比**（收口点覆盖不同）。\n%s%s%s%s' \
  "$WEEK_DAYS" "$WEEK_DAYS" "$WIN_COMPACT" "$WEEK_DAYS" "$IOS_BR" "$AND_BR" "$ANALYSIS_NOTE" "$PERF_STALE_NOTE" "$FACT_CACHE_NOTE" "$ANR_LEDGER_NOTE")"

# 入选理由查找（bash 3.2 无关联数组，用行匹配）。⚠️ 取不到时回落「窗口主力」而不是空——
# 空单元格会被读成「渲染坏了」，而绝大多数情形本来就是窗口主力。
adopt_reason() { # $1=平台 $2=版本 → stdout: 入选理由
  local _r
  _r="$(awk -F'\t' -v p="$1" -v v="$2" '$1==p && $2==v {print $3; exit}' <<< "$ADOPT_REASONS")"
  printf '%s' "${_r:-窗口主力}"
}

# 主力版本表（markdown 与卡片共用同一批数据）
adopt_md() {
  [ -n "$ADOPT_ROWS" ] || { printf '（本次未取到放量数据）\n'; return 0; }
  # ⚠️ 列头显式标 FATAL（analyst G5）——同一行并排三类事件，「崩溃」不标口径会被当总数
  # ⛔ 逐列标注入选理由，**不得一律写「主力」**——「当日主力」那一版的窗口累计可能很小，
  #    读者必须能看出这一列的分母基础与其余列不同。
  printf '| 平台 | 版本 | 入选 | 会话 | 设备 | 崩溃(FATAL) | FATAL率 | Crash-free 会话 | ANR | 非致命 |\n|---|---|---|---|---|---|---|---|---|---|\n'
  printf '%s' "$ADOPT_ROWS" | while IFS=$'\t' read -r _p _v _s _d _c _r _f _a _n; do
    [ -n "$_p" ] || continue
    printf '| %s | %s | %s | %s | %s | %s | %s | %s | %s | %s |\n' \
      "$_p" "$_v" "$(adopt_reason "$_p" "$_v")" "$_s" "$_d" "$_c" "$_r" "$_f" "$_a" "$_n"
  done
}

# 影响面维度段（change crash-impact-summary）。⛔ 与性能段同一条硬约束：只给可定位对象，不出根因——
# 维度聚合只显示相关性，某机型崩溃率高仍可能源自该机型用户的网络环境或功能路径。
dims_md() {
  local any=0 f
  for f in "$OUT_DIR"/dim-*.csv; do [ -s "$f" ] && any=1 && break; done
  [ "$any" = 1 ] || { printf '（本周主力版本无崩溃事件，无维度分布）\n'; return 0; }
  # ⛔ 用**表格**不用「加粗维度名 + 斜体平台版本 + 项目符号」三层嵌套：
  #    同一份数据 L1 日报早就是表（md_csv_table），L2 却是列表——同源数据两种排版，
  #    且列表形态的垂直空间约是表格的 3 倍（2026-08-24 实测该段 64 行）。
  #    平台与版本进列，读者才能横向对照「新版是否引入了新机型问题」。
  dim_table model '机型' '**机型**（绝对数，**未除以装机量**，不代表该机型更易崩）'
  dim_table os    '系统版本' '**系统版本**（含 FATAL+ANR 率，该维度会话桶足够大）'
  printf '%s\n\n' '> 表中 `—` = 该桶会话数不足（低于阈值），率不可靠故不展示——与「无此概念」「缺数」不同义（analyst G6）。⚠️ 本表比率为 **FATAL+ANR / 该系统版本会话**，与二段「FATAL率」（FATAL / 全部会话）**不是同一个率**，实测可差 6 倍以上。'
  # 页面维度（change crash-screen-dimension）。⚠️ 无分母 CSV 只有 4 列，走 dim_table_nd，
  # ⛔ 不能套 dim_table（那份判 NF>=6 读第 5 列作率，套用会静默拿空表）。
  dim_table_nd screen '页面' '**页面**（崩溃发生时所在页面）'
  # ⛔ 缺席的主力版本必须点名，⛔ 不能靠「表里没有那行」让读者自己发现——
  #    「该版本无事件」「查询失败」「被闸门忽略」在版面上长得一模一样（镜头 6）。
  if [ -n "${DIM_ABSENT:-}" ]; then
    printf '%b' "$DIM_ABSENT" | awk -F'\t' 'NF>=4 && ($3=="0" || $4=="0") {
      why = ($3=="0" && $4=="0") ? "该口径下本窗口无事件" : (($3=="0") ? "无致命/卡死事件（机型·系统版本·归因三表不适用）" : "无该端主口径事件（页面表不适用）")
      printf "> ⚠️ **%s %s** 未出现在上方维度表中：%s。\n", $1, $2, why }'
    printf '\n'
  fi
  printf '%s\n' '> ⛔ 页面维度**只给绝对数不给崩溃率**——`firebase_sessions` 表无页面字段，页面级会话分母**不存在**。事件多的页面通常只是访问量大的页面。'
  printf '%s\n\n' '> ⚠️ `(未知)` 是取不到页面的事件，**照常参与排序不予丢弃**；ANR 的页面覆盖率最低（应用卡死时 custom key 写入本身也受影响）。⚠️ iOS 侧存在 UIKit 内部窗口（如 `UITrackingElementWindowController`），**不是业务页面**。'
  blame_md
}

# 有分母维度（机型 / 系统版本）→ 表。列序对应 crash-dimensions.sql：
#   $1 dim · $2 events · $3 users · $4 sessions · $5 rate_pct · $6 concentration
dim_table() { # $1=kind $2=列名 $3=段标题
  local f b pname ver rows=""
  printf '%s\n\n' "$3"
  for f in "$OUT_DIR"/dim-$1-*.csv; do
    [ -s "$f" ] || continue
    b="$(basename "$f" .csv)"; b="${b#dim-$1-}"; pname="${b%%-*}"; ver="${b#*-}"
    rows="${rows}$(csv2tsv < "$f" | awk -F'\t' -v pn="$pname" -v v="$ver" -v sr="$([ "$1" = os ] && echo 1 || echo 0)" -v minS="$DIM_MIN_W" '
      NF>=6 { rate = ($5 == "" || $4 == "" || $4+0 < minS) ? "—" : $5 "%"
        printf "| %s | %s | %s | %s | %s | %s%s |\n", pn, v, $1, $2, $3, $6, (sr ? " | " rate : "") }')
"
  done
  if [ -n "$(printf '%s' "$rows" | tr -d '[:space:]')" ]; then
    # ⚠️ 列名写明 FATAL+ANR（analyst G3）：与二段「FATAL率」同名不同义，实测差 6.7 倍（0.42% vs 2.83%）
    if [ "$1" = os ]; then printf '| 平台 | 版本 | %s | 事件 | 影响安装 | 集中度 | FATAL+ANR率 |\n|---|---|---|---|---|---|---|\n' "$2"
    else printf '| 平台 | 版本 | %s | 事件 | 影响安装 | 集中度 |\n|---|---|---|---|---|---|\n' "$2"; fi
    printf '%s' "$rows" | grep -v '^$' || true
  else
    printf '（本周主力版本该维度无数据）\n'
  fi
  printf '\n'
}

# 无分母维度（页面等）→ 表。列序对应 crash-dimensions-nodenom.sql：
#   $1 dim · $2 events · $3 users · $4 concentration（⚠️ 第 4 列不是会话数）
dim_table_nd() { # $1=kind $2=列名 $3=段标题
  local f b pname ver rows=""
  printf '%s\n\n' "$3"
  for f in "$OUT_DIR"/dim-$1-*.csv; do
    [ -s "$f" ] || continue
    b="$(basename "$f" .csv)"; b="${b#dim-$1-}"; pname="${b%%-*}"; ver="${b#*-}"
    rows="${rows}$(csv2tsv < "$f" | awk -F'\t' -v pn="$pname" -v v="$ver" '
      NF>=4 { printf "| %s | %s | %s | %s | %s | %s |\n", pn, v, $1, $2, $3, $4 }')
"
  done
  if [ -n "$(printf '%s' "$rows" | tr -d '[:space:]')" ]; then
    printf '| 平台 | 版本 | %s | 事件 | 影响安装 | 集中度 |\n|---|---|---|---|---|---|\n' "$2"
    printf '%s' "$rows" | grep -v '^$' || true
  else
    printf '（本周主力版本该维度无数据）\n'
  fi
  printf '\n'
}

# 归因块（change crash-actionable-signals 1.5，与日报汇总段同一口径与同一条警告）。
# ⛔ owner 与 library **必须一起呈现**：实测最有信息量的一行是
#    `SYSTEM · com.prime.dino.english`——归因方是系统、库却是自家包名，那是系统帧被自家代码调用。
#    只看 owner 会读成「系统的问题，与我无关」；只看 library 会读成「自家代码崩了」。两者都不对。
# ── TOP N 事件下钻（change crash-issue-drilldown）───────────────────────────
# 每个 top issue 一个块，六个维度按**可行动性**排序（页面最前，责任帧最后）。
# ⛔ 各维度占比的分母是**该 issue 的事件数**，不是该维度的崩溃率——页面/前后台/内存档
#    都没有会话分母。占比高只说明「这个 issue 集中在这里」，不说明「这里更容易崩」。
# ⚠️ 口径按端不同：Android 用 FATAL+ANR（实测按受影响安装排第一的是个 ANR，
#    纯 FATAL 榜会让它整个消失）；iOS 用 NON_FATAL（60 天仅 5 次致命崩溃）。
dd_block() { # $1=CSV文件 $2=平台名 $3=口径说明 $4=取数是否成功 → markdown 表 + 脚注
  if [ ! -s "$1" ]; then
    # ⛔ 缺数与无异常是两件事：取数失败要说「未取到」，别渲染成「没有 issue」
    if [ "${4:-1}" = "1" ]; then printf '（%s 本窗口无可下钻的 issue）\n\n' "$2"
    else printf '⚠️ （%s 下钻取数失败，本段缺失——不代表没有 issue）\n\n' "$2"; fi
    return 0
  fi
  printf '**%s**（口径：%s）\n\n' "$2" "$3"
  # 列序（11 列，⚠️ SQL 加列必须同步这里——套错不报错只出坏数，2026-08-24 已踩）：
  #  $1 issue_id · $2 title · $3 subtitle · $4 dim · $5 value
  #  $6 events · $7 users · $8 n_distinct · $9 total_events · $10 total_users
  # 表列取舍（analyst 审计 2026-08-24）：
  #  · 「场景」列：iOS 用自埋 scene（覆盖 99.7%，把 190 字符标题压到 20 字符）；
  #    Android scene 覆盖仅 52% 且单一取值，改用 title 末段。完整标题进表下脚注。
  #  · ⛔ 机型不进表——per-issue 唯一机型数≈安装数，「top 机型」是随机一台设备；
  #    只有「集中」或「单台设备」两种有信号的判定进脚注，「分散」不占版面。
  #  · ⛔ 内存档不进表——mem_tier 无会话侧分母，「low 50%」与装机基准率无法区分。
  csv2tsv < "$1" | awk -F'\t' -v plat="$2" -v conc="$DD_MODEL_CONC_PCT" -v dispof="$DISPO_TSV" '
    function pct(a, b) { return (b+0 > 0) ? sprintf("%.0f", a/b*100) : "0" }
    function fgcn(x) { if (x=="FOREGROUND") return "前台"; if (x=="BACKGROUND") return "后台"; return x }
    function owner_cn(x) { sub(/^SYSTEM/,"系统",x); sub(/^DEVELOPER/,"自家",x); sub(/^THIRD_PARTY/,"三方",x); sub(/^PLATFORM/,"平台层",x); return x }
    function short_title(t,   n, a, tail) {
      # Android：取「 - 」之后再留末两个点段：Native method - android.os.MessageQueue.nativePollOnce
      # → MessageQueue.nativePollOnce；com.….RemoteAnimationSpecKt.sha256Hex → RemoteAnimationSpecKt.sha256Hex
      tail = t; while (index(tail, " - ") > 0) tail = substr(tail, index(tail, " - ") + 3)
      n = split(tail, a, "."); if (n > 2) return a[n-1] "." a[n]
      return tail
    }
    BEGIN {
      # 人工结论（change crash-ledger-disposition-store，design D4）：按**完整 issue_id** join
      # 台账的处置结论存储。⛔ 只读，本段不产生也不改写任何结论。
      # ⚠️ 存储不可得 / 损坏时 dispof 是空文件 → 一条结论行都不输出，
      #    段首那行标注负责告诉读者「是读不到，不是没有」（spec：两者必须可分辨）。
      if (dispof != "") {
        while ((getline dl < dispof) > 0)
          if (split(dl, da, "\t") >= 3) { dsp[da[1]] = da[2]; dnt[da[1]] = da[3] }
        close(dispof)
      }
    }
    function flush(   sc, row) {
      if (last == "") return
      if (plat == "iOS" && val["scene"] != "" && val["scene"] != "(未知)") sc = val["scene"]
      else sc = short_title(title)
      row = sprintf("| %s | %s | %s / %s（%.1f） | %s %s%% | %s %s%% | %s · %s%% | %s |", \
        substr(last,1,8), sc, tev, tus, (tus+0>0 ? tev/tus : 0), \
        val["screen"], p["screen"], fgcn(val["fgbg"]), p["fgbg"], val["os"], p["os"], owner_cn(val["blame"]))
      rows = rows row "\n"
      fn = fn "> `" substr(last,1,8) "`：" title ((sub2 != "" && sub2 != title) ? " · " sub2 : "") "\n"
      if (tus+0 <= 1)
        fn = fn "> `" substr(last,1,8) "` 机型：单台设备（" tev " 次）——⛔ 样本仅 1 台判不了机型特异性，需复现\n"
      else if (p["model"]+0 >= conc+0 && nd["model"]+0 <= tus/2)
        fn = fn "> `" substr(last,1,8) "` 机型：⚠️ 集中于 " val["model"] "（" p["model"] "%；共 " nd["model"] " 种机型 / " tus " 台设备）\n"
      # ⛔ 只在**确有结论时**输出这一行。给无结论的 issue 渲染一个空结论块，
      #    等于用空白暗示「已复核、没问题」——spec 明文禁止（MUST NOT 以空白暗示无问题）。
      if (last in dsp && dsp[last] != "")
        fn = fn "> `" substr(last,1,8) "` 人工结论（**人工沉淀，非当期数据推导**）：" dsp[last] " — " dnt[last] "\n"
      delete val; delete p; delete nd
    }
    $1 != last { flush(); last = $1; title = $2; sub2 = $3; tev = $9; tus = $10 }
    { val[$4] = $5; p[$4] = pct($6, $9); nd[$4] = $8 }
    END {
      flush()
      print "| Issue | 场景 | 事件/安装（集中度） | 页面 | 前后台 | 系统版本 | 责任帧 |"
      print "|---|---|---|---|---|---|---|"
      printf "%s\n", rows
      printf "%s", fn
    }'
  printf '\n'
}

blame_md() {
  local any=0 f b pname ver rows=""
  for f in "$OUT_DIR"/blame-*.csv; do [ -s "$f" ] && any=1 && break; done
  [ "$any" = 1 ] || return 0
  printf '**归因**（责任帧属于谁，绝对数）\n\n'
  printf '%s\n' '> ⛔ 归因方标识的是崩溃栈中**被判定为责任帧的那一帧属于谁**，**不是「谁触发了这次崩溃」**。'
  printf '%s\n\n' '> 归因方是「系统」或「三方」**不等于非自家问题**——实测存在「系统帧 + 自家包名」的组合，那是系统帧被自家代码调用。归因方与代码库必须一起读。'
  for f in "$OUT_DIR"/blame-*.csv; do
    [ -s "$f" ] || continue
    b="$(basename "$f" .csv)"; b="${b#blame-}"; pname="${b%%-*}"; ver="${b#*-}"
    rows="${rows}$(csv2tsv < "$f" | awk -F'\t' -v pn="$pname" -v v="$ver" 'NF>=4 {
      o=$1
      if (o=="DEVELOPER") o="自家代码"; else if (o=="THIRD_PARTY") o="三方 SDK"
      else if (o=="SYSTEM") o="系统"
      # ⚠️ PLATFORM 与空值必须映射（analyst G7）：iOS 实测出现裸 PLATFORM、Android 出现 (null)，
      #    不映射就是一行英文枚举混在中文表里
      else if (o=="PLATFORM") o="平台层"; else if (o=="" || o=="(null)" || o=="null") o="(未知)"
      lib=$2; if (lib=="" || lib=="(null)" || lib=="null") lib="(未知)"
      printf "| %s | %s | %s | %s | %s | %s |\n", pn, v, o, lib, $3, $4 }')
"
  done
  if [ -n "$(printf '%s' "$rows" | tr -d '[:space:]')" ]; then
    printf '| 平台 | 版本 | 归因方 | 代码库 | 事件 | 影响安装 |\n|---|---|---|---|---|---|\n'
    printf '%s' "$rows" | grep -v '^$' || true
  else
    printf '（本周主力版本无归因数据）\n'
  fi
  printf '\n'
}

# 性能段表（design D8/D9：只给趋势与对象，不出根因；不进台账，只在周报文档呈现）
perf_md() {
  if [ "$PERF_OK" != "1" ]; then
    printf '（性能数据源不可用，跳过本段；崩溃段变化摘要不受影响）\n'; return 0
  fi
  [ -n "$IOS_PERF_STALE" ] && printf '> ⚠️ **iOS 性能表已停更 %s 天**（截至 %s）——窗口内 0 行，下表 iOS 各列为空是数据源断更，不是「本周无异常」。\n\n' "$IOS_PERF_STALE" "$IOS_PERF_MAX"
  [ -n "$AND_PERF_STALE" ] && printf '> ⚠️ **Android 性能表已停更 %s 天**（截至 %s）——窗口内 0 行，下表 Android 各列为空是数据源断更，不是「本周无异常」。\n\n' "$AND_PERF_STALE" "$AND_PERF_MAX"
  # 停更已过 PERF_STALE_DAYS 天、还没满 WEEK_DAYS 天：窗口里剩着停更前的几天，健康度写「停更」，这里也要说明
  if [ -z "$IOS_PERF_STALE" ] && [ -n "$(perf_stale_of ios)" ]; then printf '> ⚠️ **iOS 性能表已停更 %s 天**（截至 %s）——下表 iOS 只有停更前的数据，不代表本周现状。\n\n' "$(perf_stale_of ios)" "$IOS_PERF_MAX"; fi
  if [ -z "$AND_PERF_STALE" ] && [ -n "$(perf_stale_of and)" ]; then printf '> ⚠️ **Android 性能表已停更 %s 天**（截至 %s）——下表 Android 只有停更前的数据，不代表本周现状。\n\n' "$(perf_stale_of and)" "$AND_PERF_MAX"; fi
  # 完整日窗口标注（design D2）：窗口 + 滞后 + 上游进度三者都给。⛔ 与上方「取数区间 7d」不是一回事——
  # 那一行是崩溃/放量段的口径（锚在跑批时刻的 sessions 活表），性能段是完整日闭区间，两套口径不可混读。
  [ -n "$PERF_LCD" ] && printf '> 性能窗口：**%s**\n\n' "$(win_days "$PERF_WIN_START" "$PERF_LCD" "$RUN_EPOCH" "$PERF_UNTIL")"
  [ -n "$PERF_ROWS" ] || { printf '（本次未取到性能数据）\n'; return 0; }
  printf '| 平台 | 版本 | 启动 P50 | 启动 P95 | P95 WoW | 慢帧最差页 | 慢帧率 | 冻结率（最差页） | 接口错误率 |\n|---|---|---|---|---|---|---|---|---|\n'
  printf '%s' "$PERF_ROWS" | awk -F'\t' 'NF>=9{printf "| %s | %s | %sms | %sms | %s | %s | %s%% | %s | %s%% |\n",$1,$2,$3,$4,$9,$5,$6,$7,$8}'
  printf '%s\n' '> WoW 基准 = 同 (平台,版本) 至少 4 天前的最近一轮（基准日已标注）；「—（无基准）」= 尚无足够早的记录，⛔ 不是持平。'
  if [ "$PERF_WOW_CROSS" = 1 ]; then
    printf '%s\n' '> ⚠️ **标「跨口径」的 WoW 不可当作真实变化**：本轮性能窗口已切换为完整日闭区间，而基准那一轮取的是锚在跑批时刻的滚动窗（首尾两天残缺）。差值里混着「窗口形状变了」这一项。⛔ 历史不回填不重算，切满一轮后此标注自动消失。'
  fi
  # 第 3 态细分（C 组）：整行为空的版本在这里说清是哪一种，⛔ 不在 6 个格子里各重复一遍。
  # ⚠️ 只给日期不给数值——性能表里的滚动窗口值与 perf-history 存的单轮值口径不同，搬过来会误导。
  if [ -n "$PERF_MISSING" ]; then
    printf '%s' "$PERF_MISSING" | while IFS=$'\t' read -r _mp _mv _mk _md; do
      [ -n "$_mp" ] || continue
      if [ "$_mk" = stale_fetch ]; then
        printf '> ⚠️ **%s %s 本轮未取到性能数据**（上次有值 %s）——历史有值说明这版产出过数据，属取数故障或导出退化，⛔ 不是「这版没问题」。\n' "$_mp" "$_mv" "$_md"
      else
        printf '> — %s %s 尚无性能数据：该版本从未在性能表出现过，属批量表滞后的正常表现。\n' "$_mp" "$_mv"
      fi
    done
  fi
}

# 结构化卡片（CardKit v2，与日报同款；agent 原样投递，仅回填 __REPORT_URL__）
# ⚠️ 卡片只给**补入那一版**打角标（`·当日`）：窗口 top 通常同时也是当日 top，全都打上等于
#    稳态每行都多三个字，白占列宽；而需要解释的恰恰是那个「窗口累计落榜、当日却是大头」的版本。
#    ⛔ 角标只进卡片显示，不进 ADOPT_ROWS，更不进 weekly-metrics.jsonl（那会污染 WoW 匹配键）。
ADOPT_JSON="$(printf '%s' "$ADOPT_ROWS" | while IFS=$'\t' read -r _p _v _s _d _c _r _f _a _n; do
    [ -n "$_p" ] || continue
    _tag=""; [ "$(adopt_reason "$_p" "$_v")" = "当日主力" ] && _tag=" ·当日"
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$_p" "${_v}${_tag}" "$_s" "$_d" "$_c" "$_r" "$_f" "$_a" "$_n"
  done \
  | jq -Rsc 'split("\n") | map(select(length>0) | split("\t")
      | {plat:.[0], ver:.[1], sess:.[2], dev:.[3], crash:.[4], rate:.[5], cfree:.[6], anr:.[7], nf:.[8]})')"
# ── 三档分档（change crash-report-attention-tiers，design D2）──────────────────
# 🚨 取自分析层产物 priorities.json 的 P0/P1（经脚本校验）；契约失效时回落为日报同一套确定性规则。
# ⛔ priorities.json **不进分析层成功判据**（fetch-snapshot.sh 的产物齐全判据与本文件的 report.md 判据保持两端一致）：
#    缺它只降级、不让整轮失败。⚠️ prompt 没有语法检查、模型未必照办——唯一可靠的检查是这里的产物校验。
PRIO_FILE="$OUT_DIR/analysis/priorities.json"
# ⚠️ 两份快照**各自读**：合在一个 jq 调用里时缺任一份整体失败，id 集合变空——模型给的 P0/P1 会被
#    当成「快照外编造」全部剔除，卡片却显示「本周无必修」（把取数故障渲染成好消息）。
_wk_ids="$( { jq -c '[(.ios // [])[]?.id, (.android // [])[]?.id]' "$SNAP_NEW" 2>/dev/null || true
              jq -c '[(.ios // [])[]?.id, (.android // [])[]?.id]' "$OUT_DIR/analysis/snapshot.json" 2>/dev/null || true; } \
  | jq -cs 'add // [] | map(select(. != null)) | unique' 2>/dev/null || echo '[]')"
# 数据层快照的 id：P0/P1 只认它（与「本周变化」同一窗口，见 priorities_validate 第 3 参）
_wk_win_ids="$(jq -c '[(.ios // [])[]?.id, (.android // [])[]?.id] | map(select(. != null)) | unique' "$SNAP_NEW" 2>/dev/null || echo '[]')"
WEEK_TIER_SRC="rule"; WEEK_TIER_WHY=""
WEEK_URGENT='[]'; WEEK_WATCH='[]'
_wk_title_of() { # $1=平台键 $2=完整 id → 标题（数据层快照没有则取分析层快照，都没有则空）
  { jq -r --arg k "$1" --arg i "$2" '(.[$k] // [])[]? | select(.id == $i) | .title // empty' "$SNAP_NEW" 2>/dev/null || true
    jq -r --arg k "$1" --arg i "$2" '(.[$k] // [])[]? | select(.id == $i) | .title // empty' "$OUT_DIR/analysis/snapshot.json" 2>/dev/null || true; } \
    | head -1 || true
}
_wk_users_of() { # $1=平台键 $2=完整 id → 受影响用户（快照里没有则 0）
  jq -r --arg k "$1" --arg i "$2" '[(.[$k] // [])[]? | select(.id == $i) | .users // 0][0] // 0' "$SNAP_NEW" 2>/dev/null || echo 0
}
if [ "$ANALYSIS_OK" = "1" ]; then
  PRIO_JSON="$(priorities_validate "$(cat "$PRIO_FILE" 2>/dev/null || true)" "$_wk_ids" "$_wk_win_ids")"
  if [ "$(printf '%s' "$PRIO_JSON" | jq -r '.ok')" = "true" ] \
     && { [ "$(printf '%s' "$PRIO_JSON" | jq '.items | length')" -gt 0 ] || [ "$(printf '%s' "$_wk_ids" | jq 'length')" = 0 ]; }; then
    WEEK_TIER_SRC="model"
    _pd="$(printf '%s' "$PRIO_JSON" | jq -r '.dropped')"
    [ "${_pd:-0}" -gt 0 ] 2>/dev/null && WEEK_TIER_WHY="已剔除 ${_pd} 条不合规或快照外的条目"
    _pdm="$(printf '%s' "$PRIO_JSON" | jq -r '.demoted')"
    if [ "${_pdm:-0}" -gt 0 ] 2>/dev/null; then
      _pdm_sep=""; [ -n "$WEEK_TIER_WHY" ] && _pdm_sep=" · "
      WEEK_TIER_WHY="${WEEK_TIER_WHY}${_pdm_sep}${_pdm} 条本周窗口内无事件，降为观察"
    fi
  else
    WEEK_TIER_WHY="$(printf '%s' "$PRIO_JSON" | jq -r 'if .ok then "校验后为空而本周快照非空" else .reason end')"
  fi
else
  WEEK_TIER_WHY="本周无深度分析"
fi
if [ "$WEEK_TIER_SRC" = "model" ]; then
  # 补标题 / 台数 / 链接（模型只给 id + 优先级 + 一句话，标题与台数以数据层快照为准，⛔ 不信模型自报的数）
  # 模型照抄 fixmap 存值写「修了仍在」，显示统一叫「复发」（用户 2026-12-21 定）：在这一处换，卡片 / message.md / 文档同源
  _wk_items='[]'
  while IFS=$'\t' read -r _wp _wi _wpr _wa _ww; do
    [ -n "$_wi" ] || continue
    _wk_items="$(printf '%s' "$_wk_items" | jq -c --arg p "$_wp" --arg i "$_wi" --arg pr "$_wpr" --arg a "$_wa" --arg w "$_ww" \
      --arg t "$(_wk_title_of "$_wp" "$_wi")" --arg u "$(_wk_users_of "$_wp" "$_wi")" --arg url "$(issue_url "$_wp" "$_wi")" \
      '. + [{plat:$p, id:$i, priority:$pr, action:($a | gsub("修了仍在"; "复发")), why:($w | gsub("修了仍在"; "复发")), title:$t, users:($u|tonumber? // 0), url:$url}]')"
  done < <(printf '%s' "$PRIO_JSON" | jq -r '.items[] | [.plat, .id, .priority, .action, .why] | @tsv' 2>/dev/null || true)
  WEEK_URGENT="$(printf '%s' "$_wk_items" | jq -c '[.[] | select(.priority == "P0" or .priority == "P1")]')"
  WEEK_WATCH="$(printf '%s' "$_wk_items" | jq -c '[.[] | select(.priority == "P2")]')"
else
  # 回落：日报同一套 tier_classify（周口径数据）。生命周期取本周变化检测的桶。
  _wk_in="$(jq -c --argjson d "$DIFF" '
      def life($k; $i): if ([$d[$k].new[]?.id] | index($i)) then "🆕新增"
                        elif ([$d[$k].regressed[]?.id] | index($i)) then "🔁回归"
                        elif ([$d[$k].spiked[]?.id] | index($i)) then "📈暴涨" else "长期" end;
      [ ("ios", "android") as $k | (.[$k] // [])[]?
        | {plat:$k, id, title:(.title // ""), users:(.users // 0),
           by_ver:((.versions // []) | map("\(.version) \(.n) 次") | join(" · ")), life:life($k; .id)} ]' "$SNAP_NEW" 2>/dev/null || echo '[]')"
  _wk_fm="$(jq -c . "$FIXMAP_FILE" 2>/dev/null || echo '{}')"
  _wk_t="$(tier_classify "$_wk_in" "$_wk_fm" "$ISSUE_STATES_JSON" "$TIER_NEW_MIN" "$TIER_LONG_MIN" 2>/dev/null || echo '[]')"
  _wk_urls='{}'
  while IFS=$'\t' read -r _up _ui; do
    [ -n "$_ui" ] || continue
    _wk_urls="$(printf '%s' "$_wk_urls" | jq -c --arg i "$_ui" --arg u "$(issue_url "$_up" "$_ui")" '. + {($i): $u}')"
  done < <(printf '%s' "$_wk_t" | jq -r '.[] | [.plat, .id] | @tsv' 2>/dev/null || true)
  # 已修未发版在周报里归 🔧 修复进度段，不进 🚨 / 👀
  WEEK_URGENT="$(printf '%s' "$_wk_t" | jq -c --argjson u "$_wk_urls" '[.[] | select(.tier == "urgent") | . + {priority:"", action:"", url:($u[.id] // "")}]')"
  WEEK_WATCH="$(printf '%s' "$_wk_t" | jq -c --argjson u "$_wk_urls" '[.[] | select(.tier == "watch") | . + {priority:"", action:"", url:($u[.id] // "")}]')"
fi
WEEK_N_URGENT="$(printf '%s' "$WEEK_URGENT" | jq 'length')"; WEEK_N_WATCH="$(printf '%s' "$WEEK_WATCH" | jq 'length')"
echo "  三档：🚨 ${WEEK_N_URGENT}（来源 ${WEEK_TIER_SRC}${WEEK_TIER_WHY:+ · $WEEK_TIER_WHY}）· 👀 ${WEEK_N_WATCH}"

# 🔧 修复进度：fixmap 四态 + 开关态。状态 → 文案只走 fix_mark（core/fixrelease.sh，全仓唯一定义）。
# ⛔ 反扫失败（fixmap 不是 {mapped:{…}}）时整块写明原因，不显示成「暂无结果已知的修复」（与日报同一判据）。
FIX_PROGRESS='[]'; FIX_PROGRESS_OK=0
if jq -e '.mapped | type == "object"' "$FIXMAP_FILE" >/dev/null 2>&1; then
  FIX_PROGRESS="$(trap - ERR; fix_progress_build "$FIXMAP_FILE" "$ISSUE_STATES_JSON" 2>/dev/null)" && FIX_PROGRESS_OK=1 || FIX_PROGRESS='[]'   # lib/common.sh，L1 / L2 共用
  [ -n "$FIX_PROGRESS" ] || { FIX_PROGRESS='[]'; FIX_PROGRESS_OK=0; }
fi
# 修复反扫不可用的端（fixmap 的 platform_unavailable；fixmap 本身坏了 = 两端）。🔧 与 ⚖️ 据此写「算不出」，⛔ 不写 0
if [ "$FIX_PROGRESS_OK" = 1 ]; then
  WEEK_FIX_UN="$(jq -c '.platform_unavailable // []' "$FIXMAP_FILE" 2>/dev/null || echo '["ios","android"]')"
else WEEK_FIX_UN='["ios","android"]'; fi
WEEK_CHG_COUNTS="$(printf '%s' "$DIFF" | jq -r '[("ios","android") as $k | [(.[$k].new // [] | length), (.[$k].regressed // [] | length), (.[$k].spiked // [] | length), (.[$k].resolved // [] | length)]]
  | transpose | map(add) | "🆕 新增 **\(.[0])**　🔁 回归 **\(.[1])**　📈 暴涨 **\(.[2])**　✅ 消失 **\(.[3])**"' 2>/dev/null || echo "")"

# ── 问题盘点 / 修复有效率 / 该关未关 / 待修净变化（change crash-report-issue-tally，用户 2026-12-21 定）──
# ⛔ 全部用本轮已有的数据（快照、fixmap、开关状态、生命周期基准），不新增 BigQuery 查询。
TALLY_AGE_DAYS=30   # 待修年龄门槛：首次纳入距今 ≥ 此天数的待修 issue 单独点名
WEEK_TALLY="$(trap - ERR; issue_tally "$(jq -c '[("ios","android") as $k | (.[$k] // [])[]? | {plat:$k, id}]' "$SNAP_NEW")" \
  "$(jq -c . "$FIXMAP_FILE")" "$ISSUE_STATES_JSON" "$(jq -c . "$SEEN_FILE" 2>/dev/null || echo '{}')" \
  "$DAY" "$TALLY_AGE_DAYS" "$(jq -c '[(.fatal_truncated // {}) | to_entries[] | select(.value) | .key]' "$SNAP_NEW" 2>/dev/null || echo '[]')" \
  2>/dev/null)" || WEEK_TALLY=""
WEEK_TALLY_MD=""
if [ -n "$WEEK_TALLY" ]; then
  WEEK_TALLY_MD="$(trap - ERR; tally_md "$WEEK_TALLY" "近 ${WEEK_DAYS} 天有 FATAL 事件的 issue · 全版本" "$TALLY_AGE_DAYS" 1 "$VERIFY_STATE" 2>/dev/null)" || WEEK_TALLY_MD=""
fi
# ⛔ 算不出来要明说，不能整块消失——消失会被读成「没有问题」
[ -n "$WEEK_TALLY_MD" ] || WEEK_TALLY_MD="**📋 问题盘点**　⚠️ 本轮计算失败（不是「没有问题」）"
# 🔧 修复进度块（有效率 / 该关未关 / 复发与已修未发版明细）：core fix_progress_md，日报同一份函数（用户 2026-12-21「同一骨架」）。
FIX_BLOCK=""
if [ "$FIX_PROGRESS_OK" = 1 ]; then
  FIX_BLOCK="$(trap - ERR; fix_progress_md "$FIX_PROGRESS" "$VERIFY_STATE" "$VERIFY_FIRST" "$FIX_VERIFY_DAYS" \
    "近 ${CRASH_REPORT_FIX_SCAN_DAYS:-90} 天有修复提交的 issue（含 ANR，不限本期）" "$WEEK_FIX_UN" 2>/dev/null)" || FIX_BLOCK=""
fi
if [ -z "$FIX_BLOCK" ]; then
  if [ "$FIX_PROGRESS_OK" = 1 ]; then _fb_why="⚠️ 修复进度本轮计算失败"; else _fb_why="⚠️ 修复状态反扫失败（详见 fixmap-scan.log）"; fi
  FIX_BLOCK="$(jq -cn --arg w "${_fb_why}（不是「没有修复」）" '{scope:"", lines:[{t:$w, k:"warn"}], prows:[], ptable:"", vlist:[], vopen:"", n_pend:0, n_recur:0}')"
fi
# 群消息 / 文档用的纯文本（卡片在 CARD_JSON 里按 k 着灰）
FIX_BLOCK_PLAIN="$(printf '%s' "$FIX_BLOCK" | jq -r '"**🔧 修复进度**" + (if .scope != "" then "　" + .scope else "" end) + "\n"
  + ([.lines[].t] | join("\n")) + (if .vopen != "" then "\n" + .vopen else "" end)
  + (if .ptable != "" then "\n\n" + .ptable else "" end)')"
# 待修净变化：本周新增 issue 数 vs 本周有修复提交的 issue 数（提交时间落在数据层同一个 7×24h 窗口）。
#   ⛔ 首跑（建基线）不出：那一轮的「新增」不成立。
WEEK_NET_MD=""
if [ "$IS_BASELINE" != "1" ]; then
  #   ⛔ 两边要是同一批 issue：「新增」只算 FATAL（ANR 不进变化摘要），「本周修复」也只数本期或上期快照里
  #      有 FATAL 事件的（= 本期快照 ∪ 本周「消失」），否则 ANR 的修复会被拿去抵 FATAL 的新增（2026-12-21 审查）。
  #   ⚠️ 定义写进正文第二行：卡片、群消息、文档三处共用这一个变量，只在卡片上补说明会漂（F35 同形）。
  WEEK_NET_MD="$(jq -rn --argjson d "$DIFF" --argjson fx "$FIX_PROGRESS" --slurpfile sn "$SNAP_NEW" \
      --argjson t0 "$((RUN_EPOCH - WEEK_DAYS * 86400))" --argjson un "$WEEK_FIX_UN" '
    [ ("ios", "android") as $k
      | ([($sn[0][$k] // [])[].id] + [($d[$k].resolved // [])[].id]) as $u
      | (($d[$k].new // []) | length) as $n
      | ([$fx[] | select(.plat == $k and .ct >= $t0) | .id as $i | select(any($u[]; . == $i))] | length) as $f
      | if ($un | index($k)) != null then "\(if $k == "ios" then "iOS" else "Android" end) 新增 \($n) · 本周修复未计算（修复反扫不可用）"
        else "\(if $k == "ios" then "iOS" else "Android" end) 新增 \($n) · 本周修复 \($f)（净 \(if $n > $f then "+" else "" end)\($n - $f)）" end ]
    | "⚖️ 待修净变化：" + join("　")
      + "\n本周修复 = 本周有修复提交、且本期或上期有 FATAL 事件的 issue；净 > 0 表示新增比修得快"' 2>/dev/null || true)"
fi
# 本周变化明细表（卡片面板用）：与「修复进度」面板同一种载体——markdown 表格（用户 2026-10-11：面板里的表要统一）。
# ⛔ 文档与群消息仍用 CHANGES_MD 列表（文档一节、三个消费点的约定不动），只有卡片面板换成表。
# 修复列取 FIX_PROGRESS 里同一 issue 的 mark（fix_mark 唯一定义），没有修复映射的写「—」。
_chg_urls='{}'
while IFS=$'\t' read -r _ck _ci; do
  [ -n "$_ci" ] || continue
  _chg_urls="$(printf '%s' "$_chg_urls" | jq -c --arg i "$_ci" --arg u "$(issue_url "$_ck" "$_ci")" '. + {($i): $u}')"
done < <(printf '%s' "$DIFF" | jq -r '("ios","android") as $k | [.[$k].new[]?, .[$k].regressed[]?, .[$k].spiked[]?, .[$k].resolved[]?] | .[] | [$k, .id] | @tsv' 2>/dev/null || true)
WEEK_CHG_TABLE="$(jq -rn --argjson d "$DIFF" --argjson fx "$FIX_PROGRESS" --argjson u "$_chg_urls" '
  [ ("ios", "android") as $k
    | (["new", "🆕 新增"], ["regressed", "🔁 回归"], ["spiked", "📈 暴涨"], ["resolved", "✅ 消失"]) as [$b, $lab]
    | ($d[$k][$b] // [])[]
    | {k:$k, lab:$lab, id, title:(.title // ""), ev:(if $b == "resolved" then "—" else ((.events // "—") | tostring) end)} ] as $rows
  | if ($rows | length) == 0 then "" else
      "| 平台 | 变化 | Issue | 标题 | 事件 | 修复 |\n|---|---|---|---|---|---|\n"
      + ([ $rows[] | . as $r
           | "| \(if $r.k == "ios" then "iOS" else "Android" end) | \($r.lab) | "
             + (if ($u[$r.id] // "") != "" then "[\($r.id[0:8])](\($u[$r.id]))" else $r.id[0:8] end)
             + " | \($r.title | gsub("\\|"; "/") | gsub("<"; "‹") | gsub(">"; "›") | if length > 36 then .[0:35] + "…" else . end)"
             + " | \($r.ev) | \(([$fx[] | select(.id == $r.id) | .mark][0]) // "—") |" ] | join("\n"))
    end' 2>/dev/null || echo "")"

# 🚨 紧急项带上修复状态（用户 2026-10-11 采纳）：模型可能把「已修未发版」的 issue 排成 P0——那条该催发版，
# 不该再派人去修。状态取 FIX_PROGRESS 的 mark（fix_mark 唯一定义），⛔ 不在这里另判。
# ⚠️ 只给模型路径加：规则路径的理由本身就带修复状态（「修了仍在：修复 … 已随 … 发版」），再加一行是重复。
if [ "$WEEK_TIER_SRC" = model ]; then
  WEEK_URGENT="$(printf '%s' "$WEEK_URGENT" | jq -c --argjson fx "$FIX_PROGRESS" \
    'map(. as $x | . + {fixmark:(([$fx[] | select(.id == $x.id) | .mark][0]) // "")})' 2>/dev/null || printf '%s' "$WEEK_URGENT")"
fi

# 负责人 @ 与模块归属覆盖率（change crash-owner-mention，design D4 / D5）。
# ⚠️ 平台键：周报条目用 ios/android，owner_enrich 内部换算。⛔ 归属走确定性规则，不让模型决定 @ 谁。
_own_fm="$(jq -c '.mapped // {}' "$FIXMAP_FILE" 2>/dev/null || echo '{}')"
if [ "${WEEK_N_URGENT:-0}" -gt 0 ]; then
  WEEK_URGENT="$(owner_enrich "$WEEK_URGENT" "$_own_fm" "$CRASH_TBL_IOS" "$CRASH_TBL_AND")"
fi
# 覆盖率：本周快照内全部 issue 按台数算「能归到具体模块」的占比。⛔ 只给分数不给百分比（样本小，百分比是伪精度）。
WEEK_OWNER_COV=""
OWNER_COV_MIN=10   # 某端受影响台数低于此值只给分数、不给补埋点建议（用户 2026-10-21）
_own_all="$(jq -c '[("ios","android") as $k | (.[$k] // [])[]? | {plat:$k, id, users:(.users // 0)}]' "$SNAP_NEW" 2>/dev/null || echo '[]')"
if [ "$(printf '%s' "$_own_all" | jq 'length')" -gt 0 ]; then
  WEEK_OWNER_COV="$(owner_coverage_line "$(owner_coverage "$(owner_enrich "$_own_all" "$_own_fm" "$CRASH_TBL_IOS" "$CRASH_TBL_AND")")" "$OWNER_COV_MIN" 2>/dev/null || true)"
fi
# 三个时间窗（行在台账渲染之前已取齐）+ Firebase 看板的用户口径与标记（change crash-card-firebase-windows），与日报同一处代码
CONSOLE_JSON="$(console_stats_fetch "$RUN_EPOCH" "$WEEK_DAYS,1,30" "$WEEK_URGENT")"
WEEK_URGENT="$(issue_win_apply "$WEEK_URGENT" "$WIN_ROWS" "$CONSOLE_JSON")"; WEEK_WATCH="$(issue_win_apply "$WEEK_WATCH" "$WIN_ROWS" '{}')"
IFS=$'\t' read -r IOS_CF_ALL _ <<< "$(allver_crashfree "$CRASH_TBL_IOS" "$PROJECT.firebase_sessions.com_prime_dino_english_IOS_REALTIME" "$WEEK_DAYS")"
IFS=$'\t' read -r AND_CF_ALL _ <<< "$(allver_crashfree "$CRASH_TBL_AND" "$PROJECT.firebase_sessions.com_prime_dino_english_ANDROID_REALTIME" "$WEEK_DAYS")"
_ucf_ios="$(console_users_pct "$CONSOLE_JSON" ios)"; _ucf_and="$(console_users_pct "$CONSOLE_JSON" android)"
# 文档第二节用的一行式
CF_ALL_LINE="$(allver_cf_line "$WEEK_DAYS" "$_ucf_ios" "${IOS_CF_ALL:-}" "$_ucf_and" "${AND_CF_ALL:-}")"
# ── 📈 健康度：取数、判灯、版式都与日报同一份（bin/lib/health.sh）──
# 判会话量第一的主力版本，其余主力版本在下面那张表里；判灯窗口 = 周报窗口。
CRASH_DAYS="$WEEK_DAYS"; PERF_DAYS="$WEEK_DAYS"
IOS_ALERT_VER="$(sed -n 1p <<< "$IOS_TOP2_VERS")"; AND_ALERT_VER="$(sed -n 1p <<< "$AND_TOP2_VERS")"
IOS_V1="$IOS_ALERT_VER"; AND_V1="$AND_ALERT_VER"
# ⛔ 停更用 perf_stale_of（PERF_STALE_DAYS 天，与日报同），不用性能段那个按 WEEK_DAYS 天判的 *_PERF_STALE
step "健康度的三个时间窗（24 小时 / ${WEEK_DAYS} 天 / 30 天）"
HEALTH_CF_ALL='{}'
for _hp in ios and; do
  if [ "$_hp" = ios ]; then _hv="$IOS_ALERT_VER"; _hpt="$IOS_PERF_TBL"; _hct="$CRASH_TBL_IOS"; _hst="$PROJECT.firebase_sessions.com_prime_dino_english_IOS_REALTIME"; _h7="${IOS_CF_ALL:-}"
  else _hv="$AND_ALERT_VER"; _hpt="$AND_PERF_TBL"; _hct="$CRASH_TBL_AND"; _hst="$PROJECT.firebase_sessions.com_prime_dino_english_ANDROID_REALTIME"; _h7="${AND_CF_ALL:-}"; fi
  if [ -n "$_hv" ]; then
    _hpf="$(collect_perf "$_hp-$_hv" "$_hv" "$_hpt" "$(perf_max_of "$_hp")" "$(perf_stale_of "$_hp")")"
    _hd1="$(resolve_versions "$_hst" 1)"   # .adopt.devices 是 24 小时的（与日报同），⛔ 不拿本周累计顶；.adopt.sessions 只管版本号旁的小样本 ⚠️，跟底色同窗
    health_merge "$_hp" "$_hv" '.crash.state = $d.s | .perf = $d.p | .adopt = {sessions:.crash.sessions, devices:$d.b}'       "$(jq -cn --arg s "$(crash_state "$_hct" "$(tbl_max "$_hct")")" --argjson p "$_hpf" --arg b "$(ver_field "$_hd1" "$_hv" 3)" '{s:$s, p:$p, b:$b}')"
  fi
  health_fetch "$_hp" "$_hv" "$_hpt" "$_hct" "$_hst" "$_h7" "1,30"
done
health_cf_log
HEALTH_JSON="$(health_json)"
HEALTH_FOOT="$(health_foot "底色只看 ${WEEK_DAYS} 天")"
HEALTH_MD_PLAIN="$(jq -rn --argjson h "$HEALTH_JSON" --arg f "$HEALTH_FOOT" "$(health_card_defs)"' $h | health_plain($f)')"
WEEK_MAIN_SCOPE="近 ${WEEK_DAYS} 天 · 会话量 top2 ∪ 当日 top1"
# 查询失败的提示：卡片、文档的第一行。⛔ 必须在所有取数之后数
QFAIL_NOTE="$(bq_fail_note)"
# 卡片：三档 + 修复进度 + 本周变化 + 主力版本（change crash-report-attention-tiers，样稿 W2）
WEEK_N_PEND="$(printf '%s' "$FIX_BLOCK" | jq -r '.pend_tag // "\(.n_pend // 0)"')"   # 标签文本：反扫两端不可用时是「—」
# 判词与日报同一写法（用户 2026-12-21「两份报告同一骨架」）
if [ "${WEEK_N_URGENT:-0}" -gt 0 ]; then HEADER_COLOR="red"; WEEK_VERDICT="${WEEK_N_URGENT} 项需开发处理"
elif [ -n "$QFAIL_NOTE" ]; then HEADER_COLOR="orange"; WEEK_VERDICT="数据没取全"   # 与日报同一写法
elif [ "$WEEK_STATE" = changed ]; then HEADER_COLOR="orange"; WEEK_VERDICT="本周无需开发处理"
else HEADER_COLOR="green"; WEEK_VERDICT="本周无需开发处理"; fi
NO_URGENT="✅ 本周无需开发处理的崩溃"; [ -z "$QFAIL_NOTE" ] || NO_URGENT="⚠️ 取到的数据里没有要处理的崩溃"
WEEK_SRC_NOTE="模型分析 · 未经人工复核，落地前须验证"
[ "$WEEK_TIER_SRC" = rule ] && WEEK_SRC_NOTE="⚠️ 分析层优先级不可用（${WEEK_TIER_WHY}）——以下为规则判定"
[ "$WEEK_TIER_SRC" = model ] && [ -n "$WEEK_TIER_WHY" ] && WEEK_SRC_NOTE="${WEEK_SRC_NOTE}（${WEEK_TIER_WHY}）"
ADOPT_WOW_PLAIN="$(printf '%b' "${ADOPT_WOW_MD:-}" | sed 's/^> //' | grep -v '^$' || true)"

# ── 卡片图表（change crash-card-charts → crash-report-attention-tiers 收敛）──────────
# 卡片只留两类图：① 红灯下钻（主力版本崩溃率红档 → 按 issue 拆）；② 启动 P95 趋势（只画主力版本 + 样本闸门，Q4）。
# 「三类事件构成」「崩溃页面 TOP5」两张图移出卡片：前者的数字就在主力版本表里，后者在文档「三、影响面分布」——
# 卡片只放要点（用户 2026-10-11：卡片只留要点，文档保留明细）。
CHART_DRILL='[]'; DRILL_NOTE=""
if [ -n "$ADOPT_ROWS" ]; then
  while IFS=$'\t' read -r _p _v _s _d _c _r _f _a _n; do
    [ -n "$_p" ] || continue
    _rv="$(printf '%s' "$_r" | tr -d '%')"
    [ "$(traffic_light "$_rv" "$CRASH_RATE_RED" "$CRASH_RATE_YELLOW")" = red ] || continue
    _k="$([ "$_p" = iOS ] && echo ios || echo android)"
    CHART_DRILL="$(jq -c --arg k "$_k" --arg v "$_v" '[(.[$k] // [])[]?
        | {id, title:(.title // ""), n:([(.versions // [])[]? | select(.version == $v) | .n][0] // 0)}
        | select(.n > 0)] | sort_by(-.n) | .[0:5]
        | map({k:(.id[0:8] + " " + (.title | .[0:20])), v:.n})' "$SNAP_NEW" 2>/dev/null || echo '[]')"
    if [ "$(printf '%s' "$CHART_DRILL" | jq 'length')" -gt 0 ]; then
      DRILL_NOTE="$(printf '%s' "$CHART_DRILL" | jq -r --arg p "$_p" --arg v "$_v" --arg c "$_c" \
        '"**结论：** \($c) 次崩溃里 \(.[0].v) 次（\((.[0].v / ($c|tonumber? // 1) * 100) | floor)%）来自 " + (.[0].k | split(" ")[0])' 2>/dev/null || true)"
      DRILL_TITLE="🔍 ${_p} ${_v} 崩溃率 ${_r} 为什么红 · 按 issue"
      break   # 卡片下钻图上限：周报只画最差的一个版本
    fi
  done <<< "$ADOPT_ROWS"
fi
# ② 启动 P95 趋势：只画本周主力版本；有样本数 n 的行按 P95 样本闸门过滤，旧行（无 n）去掉该版本首次出现那一周
#    ——首周样本最少，2026-09-28 Android 1.8.1 首周 P95 7784ms 正是这种点，按「每日各版本最大值」会被画成体验暴跌。
CHART_P95='[]'
if [ -s "$PERF_HISTORY" ]; then
  _main="$(printf 'iOS\t%s\n' $IOS_TOP2_VERS; printf 'Android\t%s\n' $AND_TOP2_VERS)"
  _main_j="$(printf '%s\n' "$_main" | jq -Rsc 'split("\n") | map(select(length>0) | split("\t") | {p:.[0], v:.[1]})')"
  CHART_P95="$(jq -sc --argjson m "$_main_j" --argjson gate "$WEEK_P95_SAMPLE_MIN" '
      [.[] | select(.p95 != null)] as $all
      | [ $all[] | . as $r | select([$m[] | select(.p == $r.platform and .v == $r.version)] | length > 0) ]
      | group_by(.platform + " " + .version)
      | map( (map(.day) | min) as $first
             | .[] | select(if .n != null then .n >= $gate else .day != $first end) )
      | map({x:.day, type:(.platform + " " + .version), y:.p95}) | sort_by(.x)' "$PERF_HISTORY" 2>/dev/null || echo '[]')"
  # ⛔ 少于 2 个日期不画折线：单点连不成趋势
  [ "$(printf '%s' "$CHART_P95" | jq '[.[].x]|unique|length' 2>/dev/null || echo 0)" -ge 2 ] || CHART_P95='[]'
fi

# 🚨 每条三窗并排约 3 KB，一行次数约 1.3 KB，卡片上限 30 KB：先按前 6 条并排组，装不下就少并排一条，
# 直到装得下。⛔ 不写死条数——周报其他段落本身就占一半，6 条时已经超限。
# 6+ = 带健康度的「全部指标」面板（约 4 KB）；装不下先去掉它，再少并排紧急项。
for WIN_MAX in 6+ 6 5 4 3 2 1 0; do
CARD_JSON="$(jq -n --argjson winmax "${WIN_MAX%+}" --arg hshort "$([ "$WIN_MAX" = 6+ ] || echo "卡片放不下「全部指标」，见完整报告第二节")" \
  --arg hc "$HEADER_COLOR" --arg ht "📊 崩溃周报 · ${DAY:5} ${TS_HM} · ${WEEK_VERDICT}" \
  --arg hs "主力版本 · 近 ${WEEK_DAYS} 天${WEEK_TAG:+ $WEEK_TAG}" \
  --argjson nu "${WEEK_N_URGENT:-0}" --arg npend "${WEEK_N_PEND:-0}" --argjson nw "${WEEK_N_WATCH:-0}" \
  --argjson urg "$WEEK_URGENT" --argjson wat "$WEEK_WATCH" \
  --arg srcn "$WEEK_SRC_NOTE" --arg cc "$WEEK_CHG_COUNTS" --arg ch "$WEEK_CHG_TABLE" --arg vn "$VERSION_NOTES_MD" \
  --arg wow "$ADOPT_WOW_PLAIN" --arg nm "$NOTE_MD" --arg ocov "$WEEK_OWNER_COV" \
  --argjson rows "${ADOPT_JSON:-[]}" --argjson chd "$CHART_DRILL" --arg dt "${DRILL_TITLE:-}" --arg dn "$DRILL_NOTE" \
  --argjson chp95 "${CHART_P95:-[]}" --arg qf "$QFAIL_NOTE" --arg none "$NO_URGENT" \
  --arg tally "$WEEK_TALLY_MD" --argjson fb "$FIX_BLOCK" --arg net "$WEEK_NET_MD" \
  --argjson health "$HEALTH_JSON" --arg hh "$HEALTH_HEAD" --arg hf "$HEALTH_FOOT" --arg mv "$WEEK_MAIN_SCOPE" "$(issue_card_defs)$(health_card_defs)"'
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
  # ⚠️ 尖括号换成 ‹›：`<init>` 被截断成 `<i` 后会被卡片 markdown 当标签吞掉（与日报同一处理）
  def ttl: (if (.title // "") == "" then "（标题未取到）" else (.title | gsub("<"; "‹") | gsub(">"; "›") | if length > 48 then .[0:47] + "…" else . end) end);
  # 负责人行（change crash-owner-mention）：与日报同一写法；未判出不出这一行
  def who: if (.owner_mod // "") == "" then ""
           else "\n👤 " + (if (.owner_id // "") != "" then "<at id=\(.owner_id)></at>" else "⚠️ 负责人未配置" end)
                + g(" · \(.owner_mod)（\(if .owner_src == "兜底" then "归不到模块 · 兜底" else .owner_src end)"
                    + (if .owner_note == "平台兜底" then " · 模块负责人未配置，转平台兜底" else "" end) + "）")
           end;
  # 标签与日报同一定义（用户 2026-12-21 定同一骨架）：模型给的条目标 P0 / P1，规则判定的条目标生命周期 / 复发，
  # 理由去掉标签已经说过的开头。「规则判定」在段头的来源注记里已写明，条目上不再重复。
  def tagof: if (.fix_status // "") == "修了仍在" and ((.why // "") | startswith("复发")) then "复发"
             elif .life == "🆕新增" then "新增" elif .life == "🔁回归" then "回归" elif .life == "📈暴涨" then "暴涨" else "持续出现" end;
  def ptag: if (.priority // "") != "" then "<text_tag color=\u0027" + (if .priority == "P0" then "red" else "orange" end) + "\u0027>\(.priority)</text_tag> "
            else "<text_tag color=\u0027red\u0027>\(tagof)</text_tag> " end;
  def rwhy: if (.priority // "") != "" then (.why // "")
            else ((.why // "") | sub("^(复发：|新增 · |回归（曾消失又重现） · |暴涨 · |长期 · )"; "")) end;
  {schema:"2.0", config:{width_mode:"fill"},
     header:{template:$hc, title:{tag:"plain_text", content:$ht}, subtitle:{tag:"plain_text", content:$hs},
             text_tag_list:[
               {tag:"text_tag", text:{tag:"plain_text", content:"🚨 紧急 \($nu)"}, color:"red"},
               {tag:"text_tag", text:{tag:"plain_text", content:"🛠️ 已修未发版 \($npend)"}, color:"orange"},
               {tag:"text_tag", text:{tag:"plain_text", content:"👀 观察 \($nw)"}, color:"neutral"}]},
     body:{elements:(
       (if $qf == "" then [] else [{tag:"markdown", content:$qf}] end)
       + [{tag:"markdown", content:("**🚨 紧急 · 开发要修**　" + g($srcn)
          + (if any($urg[]; .win != null) then "\n" + g("点次数可打开 Firebase 对应时间窗（要有权限）") else "" end))}]
       + (if ($urg | length) == 0
          then [{tag:"markdown", content:(if $qf == "" then "<font color=\u0027green\u0027>" + $none + "</font>" else $none end)}]
          # 前 $winmax 条给三个窗口并排，之后只给一行次数（与日报同一做法）
          else [ $urg | to_entries[] | .key as $i | .value
                 | ("**\(pn) · \(ttl)** `\(.id[0:8])`\n" + ptag + rwhy
                   + (if .win == null and (.users // 0) > 0 and (rwhy | test("台") | not) then " · 7 天 \(.users) 台" else "" end)) as $head
                 | ((if (.fixmark // "") != "" then "\n" + g("修复状态：" + .fixmark) else "" end)
                   + (if (.action // "") != "" then "\n" + g("👉 " + .action) else "" end) + who) as $tail
                 | if .win != null and $i < $winmax then ublock($head; $tail; (.url // ""))
                   else block("red-50"; $head + "\n" + g(if .win != null then .win.text else winmiss end) + $tail; (.url // "")) end ]
          end)
       # 🔧 修复进度：与日报同一段（core fix_progress_md）。该关未关卡片只给个数，明细在完整报告（卡片 30 KB 上限）
       + [{tag:"markdown", content:("**🔧 修复进度**" + (if $fb.scope != "" then "　" + g($fb.scope) else "" end)), margin:"12px 0px 0px 0px"}]
       + (if ($fb.lines | length) == 0 then [] else
            [{tag:"markdown", content:([ $fb.lines[] | if .k == "grey" then g(.t) elif .k == "vopen" then .t + " " + g("· 明细见完整报告") else .t end ] | join("\n"))}] end)
       + (if $fb.ptable == "" then [] else [panel("复发 / 已修未发版 " + g("· 点开看明细"); $fb.ptable)] end)
       + [{tag:"markdown", content:$tally, margin:"12px 0px 0px 0px"}]
       + [{tag:"markdown", content:("**📌 本周变化**　" + $cc), margin:"12px 0px 0px 0px"}]
       + (if $net == "" then [] else [{tag:"markdown", content:($net | split("\n") | map(if startswith("⚖️") then . else g(.) end) | join("\n"))}] end)
       + (if $ch == "" then [] else [panel("本周变化明细 " + g("· 点开看"); $ch)] end)
       + (if $ocov == "" then [] else [{tag:"markdown", content:g($ocov), margin:"8px 0px 0px 0px"}] end)
       + (if ($wat | length) == 0 then [] else
            [{tag:"markdown", content:"**👀 观察 · 本周不用动**", margin:"12px 0px 0px 0px"},
             panel("观察 \($wat | length) 项 " + g("· 点开看");
               "| 平台 | Issue | 标题 | 次数 24时/7天/30天 | 说明 |\n|---|---|---|---|---|\n"
               + ([ $wat[] | "| \(pn) | \(lk) | \(ttl | gsub("\\|"; "/") | .[0:28]) | \(winbrief) | \(((.priority // "") + " " + ((.why // "") | gsub("\\|"; "/"))) | ltrimstr(" ")) |" ] | join("\n")))]
          end)
       + [{tag:"hr", margin:"12px 0px 4px 0px"},
          {tag:"markdown", content:("**📈 健康度**　" + g($hh))}]
       + ($health | health_elems($hf; $hshort))
       + [{tag:"markdown", content:("**📱 主力版本**　" + g($mv)), margin:"12px 0px 0px 0px"}]
       + (if ($rows | length) > 0 then [
           {tag:"table", page_size:10, row_height:"low",
            header_style:{text_align:"left", text_size:"normal", background_style:"grey", text_color:"default", bold:true, lines:1},
            columns:[{name:"plat",display_name:"平台",data_type:"text",width:"auto",horizontal_align:"left"},
                     {name:"ver",display_name:"版本",data_type:"text",width:"auto",horizontal_align:"left"},
                     {name:"sess",display_name:"会话",data_type:"text",width:"auto",horizontal_align:"left"},
                     {name:"dev",display_name:"设备",data_type:"text",width:"auto",horizontal_align:"left"},
                     {name:"crash",display_name:"崩溃",data_type:"text",width:"auto",horizontal_align:"left"},
                     {name:"rate",display_name:"崩溃率",data_type:"lark_md",width:"auto",horizontal_align:"left"},
                     {name:"cfree",display_name:"Crash-free",data_type:"text",width:"auto",horizontal_align:"left"},
                     {name:"anr",display_name:"ANR",data_type:"text",width:"auto",horizontal_align:"left"},
                     {name:"nf",display_name:"非致命",data_type:"text",width:"auto",horizontal_align:"left"}],
            rows:$rows}]
          else [{tag:"markdown", content:"（本次未取到放量数据）"}] end)
       + (if $wow != "" then [{tag:"markdown", content:g($wow)}] else [] end)
       + (if ($chd | length) > 0 then [
           {tag:"markdown", content:("**" + $dt + "**"), margin:"10px 0px 0px 0px"},
           {tag:"chart", color_theme:"brand", height:((($chd | length) * 32 + 72 | tostring) + "px"),
            chart_spec:{type:"bar", direction:"horizontal", data:{values:$chd}, xField:"v", yField:"k",
                        label:{visible:true, position:"outside"}, tooltip:{visible:true}}}]
           + (if $dn != "" then [{tag:"markdown", content:$dn}] else [] end)
          else [] end)
       + (if ($chp95 | length) > 0 then [
           {tag:"markdown", content:("**🚀 启动 P95 趋势** " + g("主力版本 · 样本不足的周不画")), margin:"10px 0px 0px 0px"},
           {tag:"chart", color_theme:"complementary", height:"240px",
            chart_spec:{type:"line", data:{values:$chp95}, xField:"x", yField:"y", seriesField:"type",
                        legends:{visible:true, position:"bottom"}}}]
          else [] end)
       + (if $vn != "" then [{tag:"markdown", content:$vn}] else [] end)
       + [{tag:"hr"},
          {tag:"div", text:{tag:"plain_text", content:$nm, text_size:"notation", text_color:"grey"}},
          {tag:"markdown", content:"📄 [完整报告](__REPORT_URL__) · 🗂 [崩溃跟踪索引](__INDEX_URL__) · 📁 [全部报告](__FOLDER_URL__)"}])}}')"
if card_fits "$CARD_JSON"; then break; fi
done

# 群消息 markdown（message.md）：与卡片同一份数据的文本形态
WEEK_MD_URGENT="$(printf '%s' "$WEEK_URGENT" | jq -r "$(issue_card_defs)"'.[] | "- \(if (.priority // "") != "" then .priority + " " else "" end)\(if .plat == "ios" then "iOS" else "Android" end) \(if (.url // "") != "" then "[\(.id[0:8])](\(.url))" else .id[0:8] end) \((.title // "") | gsub("<"; "‹") | gsub(">"; "›") | if length > 48 then .[0:47] + "…" else . end) — \(.why // "")\(if (.action // "") != "" then "；👉 " + .action else "" end)\(if (.fixmark // "") != "" then "（修复状态：" + .fixmark + "）" else "" end)\(if (.owner_mod // "") != "" then "（👤 \(.owner_mod) · \(.owner_src)\(if (.owner_id // "") == "" then " · 负责人未配置" else "" end)）" else "" end)"
  + (if .win == null then "\n  - " + winmiss else (winlines | map("\n  - " + .) | join("")) end)' 2>/dev/null || true)"
[ -n "$WEEK_MD_URGENT" ] || WEEK_MD_URGENT="$NO_URGENT"
# 👀 观察（与日报同一骨架：卡片、群消息、文档首屏都有这一段）
WEEK_MD_WATCH="$(printf '%s' "$WEEK_WATCH" | jq -r "$(issue_card_defs)"'.[] | "- \(if .plat == "ios" then "iOS" else "Android" end) \(if (.url // "") != "" then "[\(.id[0:8])](\(.url))" else .id[0:8] end) \((.title // "") | gsub("<"; "‹") | gsub(">"; "›") | if length > 48 then .[0:47] + "…" else . end) — \(((.priority // "") + " " + (.why // "")) | ltrimstr(" "))（次数 24时/7天/30天：\(winbrief)）"' 2>/dev/null || true)"
# 卡片上灰字的那几段，群消息 / 文档用纯文本（⛔ 与卡片同一份数据，F35：两套渲染各写一份会漂）
_ungrey() { sed -e "s|<font color='grey'>||g" -e 's|</font>||g'; }
# ⛔ 带全角的段落先条件赋值再拼接，禁 ${var:+…}（CLAUDE.md 硬约束）
_wk_md_watch=""
if [ -n "$WEEK_MD_WATCH" ]; then _wk_md_watch="
**👀 观察 · 本周不用动**
${WEEK_MD_WATCH}
"; fi
WEEK_TALLY_PLAIN="$(printf '%s\n' "$WEEK_TALLY_MD" | _ungrey)"
MSG="$(cat <<MSG_END
**📊 崩溃周报 · ${DAY:5} ${TS_HM} · ${WEEK_VERDICT}**
主力版本 · 近 ${WEEK_DAYS} 天 · 🚨 紧急 ${WEEK_N_URGENT:-0} · 🛠️ 已修未发版 ${WEEK_N_PEND:-0} · 👀 观察 ${WEEK_N_WATCH:-0}
${QFAIL_NOTE:+
$QFAIL_NOTE
}
**🚨 紧急 · 开发要修**（${WEEK_SRC_NOTE}）
${WEEK_MD_URGENT}

${FIX_BLOCK_PLAIN}

${WEEK_TALLY_PLAIN}

**📌 本周变化**：${WEEK_CHG_COUNTS}
${WEEK_NET_MD}

$CHANGES_MD

${WEEK_OWNER_COV}
${_wk_md_watch}
**📈 健康度** ${HEALTH_HEAD}

${HEALTH_MD_PLAIN}

**📱 主力版本** ${WEEK_MAIN_SCOPE}

$(adopt_md)

$VERSION_NOTES_MD
> $NOTE_MD
MSG_END
)"

# ── 技术诊断报错（change crash-tech-diagnostics）─────────────────────────
# 本周 / 上周 / 前 4 周都从本地日聚合（$STATE/diag/daily.jsonl）算，缺的日先补；jq 确定性计算，⛔ 不进 claude -p 分析层。
# ⛔ 取数失败不让周报失败（不走 fail），也不冒充「无报错」：DIAG_W_OK=0 时这一节写「取数失败」。
step "技术诊断报错"
DIAG_W_DAY="${CRASH_REPORT_DIAG_DAY:-$(TZ=Asia/Kuala_Lumpur date +%Y-%m-%d)}"   # 跑批日 D；覆盖只供回放测试
DIAG_W_OK=0; DIAG_W='{}'
DIAG_W_NEW_MIN=10      # 「本周新出现」的单日峰值下限（同 L0 的小时下限量级）；标题与计算共用这一个值
DIAG_W_TOP_N=10
_drc=0
diag_daily_ensure "$(_diag_day_add "$DIAG_W_DAY" -1)" 34 || _drc=$?
# 本周 7 天里 PostHog 某天 0 条诊断事件（心跳，daily-beat.jsonl）、而前 7 天每天都有 = 断数，⛔ 不冒充「无报错」（design 决策 8，同 L1）
if [ "$_drc" -eq 0 ]; then
  _dgap="$(trap - ERR; diag_daily_gaps "$(_diag_day_add "$DIAG_W_DAY" -7)" "$(_diag_day_add "$DIAG_W_DAY" -1)")" || _drc=$?
  if [ -n "${_dgap:-}" ]; then echo "  ⚠️ 技术诊断：疑似断数（某来源某天 0 条诊断事件而前 7 天每天都有）：${_dgap}"; _drc=3; fi
fi
if [ "$_drc" -eq 0 ]; then
  # 版本口径 = 周报自己的主力版本（窗口 top2 ∪ 当日 top1），与二 / 三 / 四 / 五段同一份
  _dw_vers="$(trap - ERR; jq -cn --arg i "${IOS_TOP2_VERS:-}" --arg a "${AND_TOP2_VERS:-}" \
    '{IOS: [$i | splits("\\s+") | select(. != "")], ANDROID: [$a | splits("\\s+") | select(. != "")]}')" || _dw_vers='{}'
  # ⚠️ 35 天约 3 MB：管道喂 stdin，⛔ 不作参数传（ARG_MAX）。
  # ⛔ `$( )` 内先 `trap - ERR`：errtrace 下子 shell 继承 ERR trap，外层 if 接不住（审查 S1）
  if DIAG_W="$(trap - ERR; diag_daily_rows "$(_diag_day_add "$DIAG_W_DAY" -35)" "$(_diag_day_add "$DIAG_W_DAY" -1)" \
                 | diag_weekly "$DIAG_W_DAY" "$_dw_vers" "$DIAG_W_TOP_N" "$DIAG_W_NEW_MIN" "$DIAG_DAILY_MIN")"; then
    DIAG_W_OK=1
    echo "  技术诊断本周：头部 $(jq '.top | length' <<<"$DIAG_W") 行 · 新出现 $(jq '.new | length' <<<"$DIAG_W") · 持续高位 $(jq '.high | length' <<<"$DIAG_W")"
  else
    DIAG_W='{}'; echo "  ⚠️ 技术诊断周计算失败，周报这一节降级为「取数失败」"
  fi
else
  echo "  ⚠️ 技术诊断取数失败（rc=${_drc}），周报这一节降级为「取数失败」"
fi
audit diag "技术诊断报错" "$(jq -cn --arg d "$DIAG_W_DAY" --argjson ok "$DIAG_W_OK" '{day:$d,ok:($ok==1)}')"

REPORT="$STATE/reports/$DAY-weekly.md"
{
  printf '# 崩溃周报 · %s %s\n\n' "$DAY" "$WEEK_TAG"
  [ -z "$QFAIL_NOTE" ] || printf '> %s\n\n' "$QFAIL_NOTE"   # 紧跟标题、后面空一行：连续的 > 会并成一个框
  printf '> 取数区间 %sd：**%s**\n' "$WEEK_DAYS" "$WIN_FULL"
  printf '> 窗口起点 = 本次跑批时刻 − %s 天（SQL 下界）；终点 = sessions 活表实际取到的最新数据。\n' "$WEEK_DAYS"
  [ -n "$VERSION_NOTES_MD" ] && printf '%s\n' "$VERSION_NOTES_MD"
  # 首屏 = 🚨 紧急 + 🔧 修复进度 + 📋 问题盘点（change crash-report-attention-tiers / crash-report-issue-tally）。⛔ 这是**引用**：
  #    分析层段落仍原样追加在文末（spec「周报文档构成——数据层段落不得被分析层替换」）。
  # 首屏与日报同一骨架（用户 2026-12-21）：🚨 → 🔧 → 📋 → 📌 → 👀
  printf '## 本周要点\n\n**🚨 紧急 · 开发要修**\n\n> %s\n\n%s\n\n' "$WEEK_SRC_NOTE" "$WEEK_MD_URGENT"
  printf '%s\n\n' "$FIX_BLOCK_PLAIN"
  printf '%s\n\n' "$WEEK_TALLY_PLAIN"
  printf '**📌 本周变化**：%s\n\n' "$WEEK_CHG_COUNTS"
  [ -n "$WEEK_NET_MD" ] && printf '%s\n\n' "$WEEK_NET_MD"
  [ -n "$WEEK_OWNER_COV" ] && printf '%s\n\n' "$WEEK_OWNER_COV"
  if [ -n "$WEEK_MD_WATCH" ]; then printf '**👀 观察 · 本周不用动**\n\n%s\n\n' "$WEEK_MD_WATCH"; fi
  printf '## 一、本周变化\n\n%s\n\n' "$CHANGES_MD"
  [ -n "$RECUR_MD" ] && printf '%s\n\n' "$RECUR_MD"
  [ -n "$RECUR_MD" ] && printf '> ⚠️ 「回归」指该 issue 在**上一轮基准日**（取基准里 `last` 的最大值，**不是「上周」**）无记录、本轮重新出现。判定窗口是崩溃段的滚动窗口——「消失」是**窗口内无事件**，⛔ 不等于「已修复」。⛔ 只给分数不给百分比：基准规模小（本轮 '"$SEEN_SIZE"' 项），百分比是伪精度。\n\n'
  printf '## 二、主力版本（近 %s 天会话量 top2 ∪ 当日 top1）\n\n' "$WEEK_DAYS"
  printf '%s\n\n' "$CF_ALL_LINE"
  adopt_md
  printf '\n> 日报盯的是「版本号最新的 2 个版本」（新版发得怎么样），本段盯的是「承载用户最多的版本」（盘子里的大头）。\n'
  printf '> 两段版本集常常不同，各自回答不同的问题，**不可混比**。\n'
  # G4（analyst）：crash-free 与 ANR 的必要标注原本在六段、离数字 155 行——标注必须随数字同现。
  # ⚠️ 六段（NOTE_MD）那份**不能删**，卡片用的是同一份文案。
  printf '%s\n' '> 表内 Crash-free 为**会话**口径且为**下界估计**（分子刻意不做 JOIN，见口径段），⛔ 不可与表上方的**用户**口径对照。'
  printf '%s\n' '> ANR 率分母为会话数，与 Play Console「用户感知 ANR 率」（日活分母）**口径不同**，⛔ 不可对照商店门槛。'
  if [ -n "${ADOPT_WOW_MD:-}" ]; then printf '%b' "$ADOPT_WOW_MD"
  elif [ "$ADOPT_OK" = "1" ]; then printf '%s\n' '> 环比：本轮建立基准，下轮起显示与上一周的对比。'
  fi
  # 卡片放不下「全部指标」面板时指到这里（紧急项多的周基本都放不下），⛔ 别删
  printf '\n### 健康度：24 小时 / %s 天 / 30 天\n\n%s\n\n' "$WEEK_DAYS" "$HEALTH_MD_PLAIN"
  printf '## 三、影响面分布（近 %s 天，主力版本）\n\n' "$WEEK_DAYS"
  printf '> ⛔ 只给可定位对象与取证方向，**不出根因**——维度聚合只显示相关性，与性能段同一条硬约束。\n'
  printf '> **本节口径 = FATAL + ANR**（影响面需覆盖卡死），与「主力版本」表的崩溃列（仅 FATAL）**不可直接相加对照**。\n\n'
  dims_md
  printf '\n## 四、TOP %s 事件下钻（近 %s 天，主力版本）\n\n' "$DD_TOP_N" "$WEEK_DAYS"
  printf '%s\n' '> ⛔ 各维度占比的分母是**该 issue 自己的事件数**，**不是该维度的崩溃率**——页面 / 前后台 / 内存档都没有会话分母（`firebase_sessions` 表无对应字段）。占比高只说明「这个 issue 集中在这里」，⛔ 不说明「这里更容易崩」。'
  printf '%s\n' '> ⚠️ **两端口径不同不可并读**：Android = FATAL + ANR（实测按受影响安装排第一的是个 ANR，纯致命榜会让它消失）；iOS = NON_FATAL（近 60 天仅 5 次致命崩溃）。'
  # 去重（change crash-report-readability）：owner 的完整读法在三段「归因」注解里已经写过一遍，
  # 此处只留交叉引用 + 本段特有的「未经人工复核」。⛔ 不是删掉，是不在同一份文档里说两遍。
  printf '%s\n' '> ⚠️ 责任帧 `owner` 的读法同三段「归因」注解（**不是谁触发了崩溃**）。⚠️ 本段结论**未经人工复核**。'
  # 处置结论的可见性（change crash-ledger-disposition-store，design D4：L2 呈现、L1 不呈现）。
  # ⚠️ 这行必须与上下的 `>` 行连续，中间不能空行——md2docx 把连续 `>` 合成一个 callout，
  #    断开会多出一个孤立的灰框（F58 同源）。
  if [ "$DISPO_STATE" = "ok" ]; then
    printf '%s\n' '> 📌 条目下方的「人工结论」行取自台账的处置结论存储，是**人工沉淀、非当期数据推导**；⛔ 没有该行只表示**尚无人工结论**，不表示已确认无问题。'
  elif [ "$DISPO_STATE" = "missing" ]; then
    printf '%s\n' '> ⚠️ **处置结论存储不可得**，本段只呈现当期数据——⛔ 缺少「人工结论」行是读不到，不是这些 issue 没有结论。'
  else
    printf '%s\n' '> ⚠️ **处置结论存储损坏**，本段只呈现当期数据，台账本轮未更新——⛔ 缺少「人工结论」行是读不到，不是这些 issue 没有结论。'
  fi
  printf '%s\n\n' '> ⛔ 机型**不给 top 值当结论**：实测 per-issue 的唯一机型数≈影响安装数（一设备一机型），此时「top 机型」只是随机一台设备。只在真正集中时才点名，样本仅 1 台时明说判不了。'
  dd_block "$DD_AND_CSV" "Android" "FATAL + ANR" "${DD_AND_OK:-1}"
  dd_block "$DD_IOS_CSV" "iOS" "NON_FATAL" "${DD_IOS_OK:-1}"
  printf '\n## 五、性能（近 %s 天，主力版本，双端分列）\n\n' "$WEEK_DAYS"
  # ⛔ 性能段**不能套用 $WIN_FULL**——那是 sessions 活表的终点。实测 2026-08-24：
  #    sessions 到 08-24 02:11 UTC，而性能表只到 08-22 06:5x UTC，**虚报 43 小时**，
  #    读者会以为 P95 覆盖到今早。各表终点各自算，这是架构文档「缺口本身就是要看见的信息」。
  printf '> 取数区间 %sd：起点同上；**终点按各性能表自己的最新事件**——iOS %s · Android %s。\n' \
    "$WEEK_DAYS" "${IOS_PERF_MAX:-未取到}" "${AND_PERF_MAX:-未取到}"
  printf '%s\n' '> ⚠️ 性能表的同步滞后于 sessions 表是常态；⛔ 不要用一/二段的窗口终点理解本段——两者不是同一个终点。'
  printf '> 性能是连续指标、无追踪 ID，**只给趋势、可定位对象与下一步取证方向，不出根因与修复方案**（硬约束）。\n'
  printf '> **本段不写入台账**（design D8：台账只收有唯一标识、可跨周追踪的崩溃 issue）。\n\n'
  perf_md
  printf '\n> 与日报口径互补但不可混比：日报是日维度当期值，本段是周维度趋势快照，窗口天数不同。\n\n'
  # D2（analyst）：NOTE_MD 里的分析层说明与下方「分析层：…」段重复——文档侧剥掉那一行，
  # ⛔ 不能改 NOTE_MD 本身（卡片与它逐字节共用，卡片读者看不到下面那段）。
  printf '## 六、口径\n\n%s\n' "$(printf '%s\n' "$NOTE_MD" | grep -v '本周无深度分析' | grep -v '根因与修复方案见完整报告' || true)"
  # 排障信息下沉（change crash-report-readability）：run_id 与审计路径不是判读须知，
  # 读者不需要、排障才需要——原先摆在文档开头与取数区间并列，权重被读成同一级。
  # ⚠️ 只加在文档侧：NOTE_MD 被卡片与群消息逐字节共用，改它本身会把审计路径塞进卡片（F37）。
  # ⚠️ 只加在文档侧（同下一行的理由）：判据解释是给要动这块的人看的，卡片读者不需要。
  # ⚠️ 结尾必须补换行：`$(printf …)` **吞掉尾部换行**，不补的话本块最后一行与下面
  #    「本次运行」那行之间没有空行，md2docx 的「连续 > 合成一个 callout」会把排障信息
  #    粘进 ANR 判据的 💡 框里（2026-09-22 实发才看出来，本地 markdown 看不出所以然）。
  [ -n "$ANR_LEDGER_LONG" ] && printf '%s\n' "$ANR_LEDGER_LONG"
  printf '\n> 本次运行 %s · 审计 $STATE/audit/weekly-%s.events.jsonl（排障用，非判读须知）\n' "$RUN_ID" "$RUN_ID"
  # 数据/分析分层的可见化：读者必须能一眼看出「本周没有根因分析」是模型不可用，
  # 而不是「本周没问题」。缺分析和无异常是两件完全不同的事。
  if [ "$ANALYSIS_OK" = "1" ]; then
    printf '\n> 分析层：✅ 本周含深度分析（根因与修复方案**未经人工复核**，落地前须验证）。\n'
    # spec：有分析时 MUST 同时标注实际执行分析的模型标识与端点归属，且标明是环境声明。
    printf '> 执行者（**环境声明**，非上游确认）：%s\n' "$(model_provenance)"
  else
    printf '\n> 分析层：⚠️ **本周无深度分析** — %s。\n' "$ANALYSIS_SKIP_REASON"
    printf '> 以上数据、台账与变化检测均由 BigQuery + git 纯脚本产出，**不受影响**；缺的只是根因与修复方案。\n'
    printf '> %s\n' "${ANALYSIS_FIX_HINT:-看分析日志定位后重跑。}"
  fi
  # 分析层作为不参与编号的「分析层 · 根因分析」段追加进同一份文档（change crash-weekly-report-composition）。
  # 这里曾经不追加，而是在投递时用 triage 报告**整份覆盖**数据层周报——分析层按 triage skill
  # 自己的模板成文，其 prompt（fetch-snapshot.sh full 模式）从未要求带维度与指标，于是
  # 「分析越成功、周报数据面越空」：2026-08-20 投递的 30,991 字符文档里，主力版本 / 性能 /
  # crash-free / 系统版本 / 取数区间命中数**全为 0**。
  # ⛔ 只丢弃 triage 的第一行 h1（避免文档出现第二个 h1），**其余标题层级一律不动**——
  #    split-fix-list.py 用 `^##\s*.*修复清单` 定位段落，把 `## 四、修复清单` 降成三级会让它
  #    静默失效（找不到就原样返回，退出码 0、无告警）。序号重排的收益是排版，风险是断掉一条
  #    无告警的下游依赖，不划算（design D2）。
  # 七、技术诊断报错（change crash-tech-diagnostics）：放在分析层附录之前，⛔ 一至六段编号不动
  if [ "$DIAG_W_OK" != 1 ]; then
    printf '\n## 七、技术诊断报错\n\n> ⚠️ **取数失败**：本节本周缺失——⛔ 不是「无报错」。详见日志与审计事件 `diag`。\n'
  else
    printf '\n## 七、技术诊断报错（%s ～ %s）\n\n' "$(jq -r '.week[0]' <<<"$DIAG_W")" "$(jq -r '.week[1]' <<<"$DIAG_W")"
    printf '%s\n' "> 来源 app_diagnostic：$(diag_ph_note)；接口类 = api_result（物理请求）的 target × code，排除 2xx 与空 code；流程类 = diagnostic_id × reason，只取 tech_fail。纯脚本确定性计算，⛔ 不经模型、不判断根因。"
    printf '%s\n\n' "> ⚠️ 数字是**日均受影响设备**（7 天日值之和 / 7，设备按 user_pseudo_id 去重）——周内去重设备数不能由日数相加得到。上周 = $(jq -r '.prev | join(" ～ ")' <<<"$DIAG_W")。"
    printf '### 头部签名（全版本合计环比，附主力版本分布）\n\n'
    printf '%s\n\n' "> 环比按签名合计（跨平台、跨版本），⛔ 不按版本算——新版本上周还没放量，按版本算会得出上万百分比的假激增。「主力版本分布」只列本报告的主力版本。"
    if [ "$_dw_vers" = '{"IOS":[],"ANDROID":[]}' ] || [ "$_dw_vers" = '{}' ]; then
      printf '> ⚠️ **主力版本不可得**：「主力版本分布」一列为空不代表这些版本无报错。\n\n'
    fi
    if [ "$(jq '.top | length' <<<"$DIAG_W")" -gt 0 ]; then
      printf '| 类 | 签名 | 本周日均 | 上周日均 | 环比 | 主力版本分布（本周日均） |\n|---|---|---|---|---|---|\n'
      # ⚠️ 签名来自数据：`|` 会撑破 md 表格（周报走 md2docx 对外交付），换成「/」
      jq -r '.top[] | "| \(if .kind == "api" then "接口" else "流程" end) | \(.sig | gsub("[|]"; "/")) | \(.this_avg) | \(.prev_avg) | \(if .wow == null then "上周无" elif .wow > 0 then "+\(.wow)%" else "\(.wow)%" end) | \(if (.by_ver | length) == 0 then "主力版本无" else (.by_ver | map("\(.plat) \(.ver) \(.this_avg)") | join(" · ")) end) |"' <<<"$DIAG_W"
      printf '\n'
    else
      printf '（本周无技术诊断报错）\n\n'
    fi
    printf '### 本周新出现（前 4 周未出现、本周单日峰值 ≥%s 台，全版本）\n\n' "$DIAG_W_NEW_MIN"
    if [ "$(jq '.new | length' <<<"$DIAG_W")" -gt 0 ]; then
      printf '| 类 | 签名 | 首次出现 | 本周单日峰值 | 本周日均 |\n|---|---|---|---|---|\n'
      jq -r '.new[] | "| \(if .kind == "api" then "接口" else "流程" end) | \(.sig | gsub("[|]"; "/")) | \(.first) | \(.peak) | \(.this_avg) |"' <<<"$DIAG_W"
      printf '\n'
    else
      printf '无\n\n'
    fi
    printf '### 持续高位（接口类，本周与上周日均都 ≥%s 台，全版本）\n\n' "$DIAG_DAILY_MIN"
    if [ "$(jq '.high | length' <<<"$DIAG_W")" -gt 0 ]; then
      printf '| 签名 | 本周日均 | 上周日均 |\n|---|---|---|\n'
      jq -r '.high[] | "| \(.sig | gsub("[|]"; "/")) | \(.this_avg) | \(.prev_avg) |"' <<<"$DIAG_W"
      printf '\n'
    else
      printf '无\n\n'
    fi
  fi
  if [ "$ANALYSIS_OK" = "1" ] && [ -s "$TRIAGE_REPORT" ]; then
    printf '\n## 分析层 · 根因分析（模型产出，**未经人工复核**）\n\n'
    # 模型报告照抄 fixmap 存值写「修了仍在」，显示统一叫「复发」（用户 2026-12-21 定）；报告文件本身不改
    awk 'h==0 && /^# /{h=1; next} {gsub(/修了仍在/, "复发"); print}' "$TRIAGE_REPORT"
  fi
} > "$REPORT"

# ── 7. 产出投递清单（发消息/建文档由 bin/deliver.sh 用 lark-cli 执行）──
# send 只区分「正式跑批」与「DRY RUN」，**与本周有无变化无关**。
# 这里曾写着「无变化不发（避免播报噪音化）」，2026-08-20 实测证伪：代码从来没有
# 判断过 WEEK_STATE，平稳周照样发卡片、照样建文档。注释与 CLAUDE.md 都描述了
# 一个不存在的行为——比代码错更隐蔽，因为下一个人会照着它做判断。
# 平稳周仍然投递是对的：周报正文有卡片装不下的性能趋势与版本明细，
# 而「本周无异常」本身就是要让人看见的结论。
SEND_FLAG="true"; [ "$DRY_RUN" = "1" ] && SEND_FLAG="false"
echo "  本周状态：${WEEK_STATE}（发送=${SEND_FLAG}）"
if [ "$DRY_RUN" = "1" ]; then
  echo "--- DRY RUN，以下内容不会投递 ---"; printf '%s\n' "$MSG"
fi

# 基线提升必须在写 manifest **之前**：manifest 一旦落盘就可能被 agent 读走投递，
# 若此时基线还没提升而进程被杀，下周会把本周已播报的 issue 全部再报一遍新增
# （2026-08-07 事故类型）。顺序 = 先提升基线，再产出投递物。
cp "$SNAP_NEW" "$SNAP_LAST"

# 生命周期基准提升：与 SNAP_LAST 同一时机（都必须在 manifest 落盘之前，见上方注释）。
# ⚠️ 顺序不可提前到 render-ledger.sh 之前——渲染判「回归」要看的是**上一轮**的基准，
#    先提升会让每个 issue 的 last 都等于今天，三态永远只渲染出「遗留」。
# ⛔ 基准内容**只由 render-ledger.sh 算**（第 ④ 段），这里只负责落盘：first_seen 的取值优先级
#    在渲染器里已实现一次，调用方再算一遍必然漂移（2026-08-24 实测：调用方按 `first=今天`
#    播种，下一轮反过来把台账里真实的历史首次纳入日期全覆盖成了当天）。
if seen_next_ok "$SEEN_NEXT_FILE" "$SEEN_FILE" "$SEEN_CUTOFF"; then
  # 先写临时文件再改名：直接 cp 写到一半被杀会留下 0 字节基准，下一轮当首次启用重建，历史照样丢
  cp "$SEEN_NEXT_FILE" "$SEEN_FILE.tmp" && mv "$SEEN_FILE.tmp" "$SEEN_FILE"
else
  echo "  ⚠️ 生命周期基准未产出或会丢掉历史条目，保持上一轮不变（查 $OUT_DIR/render-ledger.log 和 ${SEEN_FILE}）"
fi

PUBLISH_DIR="$STATE/publish"
rm -rf "$PUBLISH_DIR"; mkdir -p "$PUBLISH_DIR/docs"
printf '%s\n' "$MSG" > "$PUBLISH_DIR/message.md"
printf '%s\n' "$CARD_JSON" > "$PUBLISH_DIR/card.json"
# 预览件：占位符降级后的副本，供人手工单发去验版面/列宽。⛔ 原件保持带占位符——
# 「重跑 deliver.sh 补投」要靠它回填真实文档 URL（write_card_preview 只动副本）。
write_card_preview "$PUBLISH_DIR/card.json"
REPORT_XML=""
REPORT_FILE=""
# 文档投递条件：只要有周报正文就建文档。
#
# 这里曾有一条「平稳周且无根因报告 → 只发卡片不建文档（内容与卡片完全重复）」的分支，
# 2026-08-20 实测删除：数据/分析分层（D12）之后前提不再成立。周报正文有三样卡片
# 没有的东西——性能段趋势与 WoW、主力版本明细、取数区间双时区标注；卡片受 CardKit
# 表格能力限制装不下。跳过建文档会让「本周平稳」的那几周**永久丢失性能趋势记录**，
# 而平稳周恰恰是趋势最该被留档的时候（异常周反正有人盯）。
if [ -s "$REPORT" ]; then
  # 单一来源：$REPORT 已是完整文档——数据层五段 + （若本轮有）分析层的「分析层 · 根因分析」段。
  #
  # 这里曾是二选一：`if [ -s "$TRIAGE_REPORT" ]` 投模型报告、`elif` 才投数据层周报。
  # 那是一次回归——互斥分支自 Initial commit 就在，而影响面维度段是 2303dcc 才加进数据层的，
  # 加的时候没回头动这里。后果见上方 $REPORT 生成处的注释（08-20 实测数据面全空）。
  # 下方「跳过建文档会永久丢失性能趋势记录」的理由在**有分析的那几周同样成立**，
  # 却只在 fallback 分支被兑现——合并之后两条路径都兑现了。
  cp "$REPORT" "$PUBLISH_DIR/docs/weekly.md"; REPORT_FILE="$PUBLISH_DIR/docs/weekly.md"
fi

# 修复清单按平台分组（纯排版，不改条目内容）：模型产出的清单是 iOS/Android 混排，
# 读者分派任务时得逐条辨认平台。改 prompt 不可靠（模型未必照办、每轮结果漂移），
# 排版是确定性问题，交给脚本。失败不影响投递——排版是锦上添花，不能拖垮主链路。
if [ -n "$REPORT_FILE" ] && [ -x "$ROOT/bin/split-fix-list.py" ]; then
  "$ROOT/bin/split-fix-list.py" "$REPORT_FILE" 2>/dev/null \
    && echo "  ✅ 修复清单已按平台分组" \
    || echo "  ⚠️ 修复清单分组跳过（不影响投递）"
fi

# 彩色版：与日报同一套配色（表头蓝底、偶数行灰底、状态词按语义上色）。
# 周报正文是 triage 产出的 markdown，走 md2docx.py 通用转换，不单独写渲染器。
if [ -n "$REPORT_FILE" ] && [ -x "$ROOT/bin/md2docx.py" ]; then
  if "$ROOT/bin/md2docx.py" "$REPORT_FILE" --title "崩溃周报 · $DAY $TS_HM" \
       --head-bg "${CRASH_REPORT_XC_HEAD:-light-blue}" --zebra "${CRASH_REPORT_XC_ZEBRA:-light-gray}" \
       > "$PUBLISH_DIR/docs/weekly.xml" 2>/dev/null; then
    REPORT_XML="$PUBLISH_DIR/docs/weekly.xml"
  fi
fi

# 周报每次新建独立文档（快照性质，要留痕可跨版本 diff），不像日报覆盖同一份；
# 报告文档的 URL 由 agent 用 docx.builtin.import 创建后回填到卡片 __REPORT_URL__ 再发送；
# index_append 由 agent 在文档创建成功后追加一行（url = 刚创建的文档 URL）。
#
# 台账同步产物：现状表 + 时间线增量拷进 publish 目录，供 deliver.sh 走 sync_ledger()
# 定点更新飞书文档（block_replace 现状表 + append 时间线，绝不 overwrite，见 deliver.sh D2/D3）。
LEDGER_TABLE_PUB=""; LEDGER_TIMELINE_PUB=""; LEDGER_NF_PUB=""
if [ "${LEDGER_RENDER_OK:-0}" = "1" ] && [ -s "$LEDGER_TABLE_FILE" ]; then
  cp "$LEDGER_TABLE_FILE" "$PUBLISH_DIR/docs/ledger-table.md"
  if [ -s "$LEDGER_NF_FILE" ]; then
    cp "$LEDGER_NF_FILE" "$PUBLISH_DIR/docs/ledger-nonfatal-table.md"
    LEDGER_NF_PUB="$PUBLISH_DIR/docs/ledger-nonfatal-table.md"
  fi
  LEDGER_TABLE_PUB="$PUBLISH_DIR/docs/ledger-table.md"
  if [ -s "$LEDGER_TIMELINE_FILE" ]; then
    cp "$LEDGER_TIMELINE_FILE" "$PUBLISH_DIR/docs/ledger-timeline-delta.md"
    LEDGER_TIMELINE_PUB="$PUBLISH_DIR/docs/ledger-timeline-delta.md"
  fi
fi

jq -n \
  --arg chat "$CHAT_ID" \
  --arg day2 "$DAY" \
  --arg run "$TS" \
  --arg send "$SEND_FLAG" \
  --arg msg  "$PUBLISH_DIR/message.md" \
  --arg card "$PUBLISH_DIR/card.json" \
  --arg report "$REPORT_FILE" \
  --arg reportxml "$REPORT_XML" \
  --arg title "崩溃周报 · $DAY $TS_HM" \
  --arg idx "${CRASH_REPORT_ARCHIVE:-$STATE/report-index.jsonl}" \
  --arg day "$DAY" \
  --argjson ios "$(echo "$DIFF" | jq '.ios.total')" \
  --argjson and "$(echo "$DIFF" | jq '.android.total')" \
  --arg ledger_table "$LEDGER_TABLE_PUB" \
  --arg ledger_timeline "$LEDGER_TIMELINE_PUB" \
  --arg ledger_nf "$LEDGER_NF_PUB" \
  --arg ledger_local "$LEDGER_LOCAL" \
  '{type:"weekly", day:$day2, run_id:$run, chat_id:$chat, send:($send=="true"),
    message_file:$msg, card_file:$card,
    create_doc:(if $report != "" then {file:$report, xml_file:$reportxml, title:$title, label:"周报"} else null end),
    archive_append:(if $report != "" then {jsonl_file:$idx, type:"weekly", day:$day, ios:$ios, android:$and} else null end),
    ledger_sync:(if $ledger_table != "" then {table_file:$ledger_table, timeline_file:$ledger_timeline, nonfatal_file:$ledger_nf, local_file:$ledger_local} else null end)}' \
  > "$PUBLISH_DIR/manifest.json"

echo "  ✅ 投递清单 $PUBLISH_DIR/manifest.json（发送=${SEND_FLAG}）"

# ── 投递（确定性，无 LLM）──────────────────────────────
# 生成与投递分两个脚本、串行调用：投递失败不改变本脚本的退出码——数据已落盘，
# 重跑 deliver.sh 即可补投（--idempotency-key 保证不会重复发卡片）。
# CRASH_REPORT_NO_DELIVER=1 可只生成不投递。

# ── 产物自检（2026-09-02 立）——同 crash-daily.sh，理由见那边注释 ──
# ⛔ 放在 `if` 条件位；⚠️ 只告警不中止（数据无误，失效的是增强项）。
if [ -x "$ROOT/bin/test/assert-artifacts.sh" ]; then
  if bash "$ROOT/bin/test/assert-artifacts.sh" "$PUBLISH_DIR" >&2; then :; else
    echo "  ⚠️ 产物自检未通过（见上方 ❌ 行）——数据无误，但产物有增强项失效，投递照常" >&2
  fi
fi
if [ "${CRASH_REPORT_NO_DELIVER:-0}" != "1" ] && [ -x "$ROOT/bin/deliver.sh" ]; then
  "$ROOT/bin/deliver.sh" "$PUBLISH_DIR/manifest.json" || echo "  ⚠️ 投递失败（数据已落盘，可重跑 deliver.sh 补投）"
fi

# ── 8. 收尾 ───────────────────────────────────────────
jq -n --arg t "$TS" --argjson c "$CHANGED" '{last_run:$t,run_id:$t,ok:true,changes:$c}' > "$HEALTH"
audit run.end "" '{"ok":true}'

# latest 软链指向本次跑批产物，供 2.4/2.5 回归对比与人工排查使用（ln -sfn 覆盖式，指向相对路径避免机器间路径漂移）
ln -sfn "$TS" "$STATE/runs/$DAY/L2/latest"

# 同 L1：按前缀删会漏掉 bq-stderr-*.log，改整目录按 mtime 清（两边各清一次，幂等）
find "$STATE/logs" -type f -mtime +60 -delete 2>/dev/null || true
# -maxdepth 1 限定顶层：这是旧平铺布局的遗留清理，不带深度会递归进 runs/ 与 backup/ 误删同名文件
find "$STATE" -maxdepth 1 -name 'snapshot-*.json' -mtime +60 -delete 2>/dev/null || true
cleanup_old_runs "$STATE"
echo "=== 完成，报告：$REPORT ==="

# ── 结论存储备份（change crash-disposition-backup）──────────────────
# ⛔ 它是**不可重算的人工资产**：丢了就是人看完钻取报告得出的判断永久消失
#    （`last-snapshot.json` 丢了顶多误报一屏「新增」，下一轮自愈；这个没有下一轮）。
# ⛔ **只在 DISPO_STATE=ok 时备份**：把损坏的内容落进去，等于用坏数据把好副本挤到后面，
#    而恢复的人只会看最新那一份——备份反倒成了数据丢失的帮凶。
# D1 内容未变则不落：每周一份相同副本，一年 52 份，会把「哪一份是变更点」这个
#    唯一有用的信息淹掉；回滚时人要的是「上次改动之前长什么样」。
# D2 落盘后必须 `cmp`：⛔ 判据不是「文件存在」——本 change 要修的正是那种答非所问
#    （原 task 1.3 的 verify 写「备份脚本/文档中出现该路径」，写一句文档就绿了）。
# D3 失败只告警：⛔ 不改退出码、不走会触发 ERR trap 的路径——备份是保护措施，
#    ⛔ 不该为了防数据丢失而制造一次投递失败 + 一张告警卡。
if [ "$DISPO_STATE" = "ok" ] && [ -s "$DISPO_FILE" ]; then
  DISPO_BAK_DIR="$STATE/backup/dispositions"
  if mkdir -p "$DISPO_BAK_DIR" 2>/dev/null; then
    # ⛔ `|| true` 不可省：无匹配时 ls 返回非零，而「还没有任何副本」是首次启用的正常路径（F31）。
    _dbk_last="$(ls -1 "$DISPO_BAK_DIR"/dispositions-*.json 2>/dev/null | tail -1 || true)"
    if [ -n "$_dbk_last" ] && cmp -s "$_dbk_last" "$DISPO_FILE"; then
      echo "  ℹ️ 结论存储未变化，沿用既有备份 $(basename "$_dbk_last")"
    else
      _dbk_new="$DISPO_BAK_DIR/dispositions-${TS}.json"
      if cp "$DISPO_FILE" "$_dbk_new" 2>/dev/null && cmp -s "$_dbk_new" "$DISPO_FILE"; then
        echo "  ✅ 结论存储已备份 $(basename "$_dbk_new")（与现役逐字节一致）"
      else
        echo "  ⚠️ 结论存储备份失败或副本与现役不一致（${_dbk_new}）——本轮无新副本，请人工检查" >&2
      fi
    fi
  else
    echo "  ⚠️ 结论存储备份目录不可写（${DISPO_BAK_DIR}），本轮跳过备份" >&2
  fi
fi

# ⛔ 结论存储损坏 → 整跑非零退出（change crash-ledger-disposition-store，task 2.5）。
# ⚠️ 位置在投递**之后**是刻意的：spec 要求「周报照常产出、MUST NOT 中止投递」，
#    同时要求损坏不得被静默当作空存储。两者只能这样兼顾——先把报告发出去，再报失败。
# ⚠️ 必须先置完成哨兵再 exit，否则 EXIT trap 会再判一次（结果相同，但判据就不是这里了）。
if [ "$DISPO_STATE" = "corrupt" ]; then
  echo "❌ 处置结论存储损坏（${DISPO_FILE}）：台账本轮未更新，人工结论未呈现。" >&2
  echo "   ⛔ 该文件是不可重算的人工资产，跑批未改动它；修好 JSON 后重跑即可恢复。" >&2
  RUN_COMPLETED=1
  exit 1
fi
RUN_COMPLETED=1
exit
}
