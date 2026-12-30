#!/usr/bin/env bash
# 单条查询失败（F72）：① ⛔ 不得触发 ERR trap（= 群里多一张「以退出码 N 终止」的假故障卡）；
# ② 报告里必须写出来——失败的查询多半被当成空列表，数字变成 0，不说就会被读成「没有问题」。
# ③ 周报取 issue 时失败必须中止：接着跑会把台账时间线永久写错。
# ⚠️ 用真 bqq + 必定失败的 bq：把 bqq 桩成 `return 1` 测不到它内部那一层。
ROOT="${CRASH_REPORT_ROOT:-$(cd "$(dirname "$0")/../.." && pwd)}"
. "$ROOT/bin/test/harness.sh"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
D="$ROOT/bin/crash-daily.sh"; W="$ROOT/bin/crash-weekly.sh"
export SQL_DIR="$ROOT/bin/sql" STATE="$T" TS=t RUN_ID=t AUDIT_FILE="$T/audit.jsonl"
mkdir -p "$T/failbin"; printf '#!/bin/bash\necho x >> "%s/bq.calls"\nexit 1\n' "$T" > "$T/failbin/bq"; chmod +x "$T/failbin/bq"
export PATH="$T/failbin:$PATH" BQ_CACHE="" BQ_TIMEOUT=5
. "$ROOT/bin/lib.sh"; . "$ROOT/bin/lib/query.sh"; . "$ROOT/bin/lib/csv.sh"; . "$ROOT/bin/lib/bq.sh"
. "$ROOT/bin/lib/core/owner.sh"; . "$ROOT/bin/lib/owner.sh"; . "$ROOT/bin/lib/windows.sh"
bq_init >/dev/null

# 被抽的函数有缩进的、有整行以 `; }` 收尾的，h_load 只认列 0 的 `}`：这里逐行累加，到语法完整为止
load() { # $1=脚本 $2..=函数名
  local f="$1" fn src line; shift
  for fn in "$@"; do
    src=""
    while IFS= read -r line; do
      src="${src}${line}
"
      case "$line" in (*"}"*) if bash -n <<< "$src" 2>/dev/null; then break; fi;; esac
    done < <(awk -v fn="$fn" '!on && $0 ~ "^ *" fn "\\(\\) \\{" { on=1 } on' "$f")
    if [ -n "$src" ] && eval "$src" 2>/dev/null; then :; else echo "  ❌ 抽不到 $fn"; H_FAIL=$((H_FAIL+1)); fi
  done
}
load "$ROOT/bin/lib/health.sh" vlist q qc resolve_versions
load "$D" qdim qdim_nd qhours q1d table_max perf_version_scan qdrill_startup add_alert add_summary
load "$W" main_versions ver_dim ver_dim_nd ver_blame ver_etypes ver_crash dd_fetch tbl_max dd_block
h_load "$ROOT/bin/lib/common.sh" allver_crashfree
PROJECT=p DAYS=1 WEEK_DAYS=7 CRASH_DAYS=7 MIN_SESSIONS=1 DIM_TOP=3 DIM_TOP_W=3 DIM_MIN_SESSIONS=200 DIM_MIN_W=200 DD_TOP_N=3
PERF_WIN_START=2026-12-24 PERF_LCD=2026-12-26 START_P95_RED=2000 PERF_SCREENS_MAX=1000
ISS='[{"plat":"ios","id":"aaaa0000111122223333444455556666"}]'

echo "── ① 每个取数函数：查询失败时⛔ 不踩 ERR，且真的查过 ──"
one() { # $1=应发起的查询数 $2..=函数与参数
  local want="$1" out; shift
  : > "$T/bq.calls"; : > "$H_ERR_LOG"
  out="$(h_run "$@" 2>/dev/null)" || true
  h_assert_eq "${want} 次查询，0 次误报" "$(grep -c . "$T/bq.calls" || true) 次查询，$(grep -c . "$H_ERR_LOG" || true) 次误报" "$1 $2"
  : > "$H_ERR_LOG"
}
probe() { bqq csv 'SELECT 1' >/dev/null 2>&1 || echo 不可用; }
one 1 probe "（探活：|| fail 自己发卡，⛔ 不该再多一张）"
one 1 allver_crashfree T S 7
run_with_timeout() { shift; "$@"; }   # 上面两条走真的超时函数；它每次至少等 1 秒，下面只换掉等待，退出码照传
one 1 q perf-traces.sql T 2026-12-24 2026-12-26 1.0.0
one 1 qc crash-issues.sql T S 7 1.0.0
one 1 qdim T S 1.0.0 device.model 3
one 1 qdim_nd T 1.0.0 x 3 "'FATAL'"
one 1 qhours T 1.0.0
one 1 q1d daily-crash-1d.sql T 1 1.0.0
one 1 table_max T
one 1 perf_version_scan T 2026-12-24 2026-12-26 2026-11-26
one 1 resolve_versions S
one 1 qdrill_startup T 1.0.0
one 1 main_versions S
one 1 ver_dim T S 1.0.0 device.model
one 1 ver_dim_nd T 1.0.0 x "'FATAL'"
one 1 ver_blame T 1.0.0
one 1 ver_etypes T 1.0.0
one 1 ver_crash T S 1.0.0
one 1 tbl_max T
one 1 owner_enrich "$ISS" '{}' T_IOS T_AND
one 1 issue_win_rows "$ISS" T_IOS T_AND

echo "── ② 周报下钻：查询失败要写「取数失败」，⛔ 不是「没有 issue」 ──"
drill() { local ok=1; dd_fetch T "1.0.0" "'FATAL','ANR'" > "$T/dd.csv" || ok=0; dd_block "$T/dd.csv" Android FATAL "$ok"; }
h_assert_contains "$(h_run drill 2>/dev/null)" "Android 下钻取数失败" "失败说失败"
h_assert_eq "" "$(cat "$H_ERR_LOG")" "……也不踩 ERR"

echo "── ③ 静态：命令替换里的 bqq 一律先清 ERR trap（新加的取数函数照这个写）──"
h_assert_eq "" "$(grep -nE '\$\(bqq ' "$ROOT"/bin/crash-*.sh "$ROOT"/bin/lib/*.sh | grep -vE ':[0-9]+: *#' || true)" "没有漏写的"

echo "── ④ 报告里写出失败条数 ──"
note() { bq_fail_note; }
printf '%s\n' '{"type":"bq.call","payload":{"rc":0}}' '{"type":"query","payload":{"rc":1}}' > "$AUDIT_FILE"
h_assert_eq "" "$(h_run note)" "没有失败：不出这一行"
printf '%s\n' '半行坏的{' '{"type":"bq.call","payload":{"rc":124}}' '{"type":"bq.call","payload":{"rc":1}}' >> "$AUDIT_FILE"
h_assert_eq "⚠️ 本轮有 2 条数据查询失败，受影响的数字可能显示成 0 或「—」，不代表没有问题" "$(h_run note)" "超时和报错都算，坏行跳过"
echo "── ⑤ 提示放在最前面，没有失败时一字不变 ──"
N="$(note)"
card_stmt() { awk '/^for WIN_MAX in / {on=1} on {print} on && /^done$/ {exit}' "$1"; }
. "$ROOT/bin/lib/core/window.sh"; . "$ROOT/bin/lib/card.sh"
# 组卡语句用到的变量全给空值，只看第一段
HEADER_COLOR=red HEADER_TITLE=t HEADER_SUB=s TIER_N_URGENT=0 TIER_N_WATCH=0 TIERS_JSON='[]' TIER_METRIC='[]' HEALTH_JSON='[]' HEALTH_HEAD="" HEALTH_FOOT=""
DRILL_ELEMS='[]' CARD_NOTES="" WATCH_EXTRA_TABLE="" NOTE_MD=口径 TALLY_MD="" FIX_N_PEND=0 FIX_BLOCK='{"scope":"","lines":[],"ptable":""}'
DAY=2026-12-28 TS_HM=05:30 WEEK_VERDICT=v WEEK_TAG="" WEEK_N_URGENT=0 WEEK_N_PEND=0 WEEK_N_WATCH=0 WEEK_URGENT='[]' WEEK_WATCH='[]' WEEK_SRC_NOTE=""
WEEK_CHG_COUNTS="" WEEK_CHG_TABLE="" VERSION_NOTES_MD="" ADOPT_WOW_PLAIN="" WEEK_OWNER_COV="" ADOPT_JSON='[]' CHART_DRILL='[]' DRILL_NOTE="" CHART_P95='[]'
WEEK_TALLY_MD="" WEEK_NET_MD="" WEEK_MAIN_SCOPE="" ALERTS="" SUMMARY_MD="" NO_URGENT=""
for f in "$D" "$W"; do
  STMT="$(card_stmt "$f")"
  card() { eval "$STMT"; printf '%s' "$CARD_JSON"; }
  QFAIL_NOTE="$N"; h_assert_eq "$N" "$(h_run card | jq -r '.body.elements[0].content')" "$(basename "$f") 卡片第一段就是提示"
  QFAIL_NOTE="";   h_assert_contains "$(h_run card | jq -r '.body.elements[0].content')" "🚨 紧急" "……没有失败时第一段还是紧急项"
done
# 文档和群消息：取「提示那一行到要点标题」的原文跑
xesc() { sed -e 's/&/\&amp;/g'; }
doc_top() { eval "$(grep -hE '^ +\[ -z "\$QFAIL_NOTE" \] \|\| printf' "$1")"; }
QFAIL_NOTE="$N"
h_assert_eq "> ${N}

<callout emoji=\"❗\" background-color=\"light-red\" border-color=\"red\">
  <p><b>${N#⚠️ }</b></p>
</callout>" "$(h_run doc_top "$D")" "日报 markdown 和文档各一处"
h_assert_eq "> $N" "$(h_run doc_top "$W")" "周报文档一处"
QFAIL_NOTE=""; h_assert_eq "" "$(h_run doc_top "$D")$(h_run doc_top "$W")" "没有失败：都不出"
before() { [ "$(grep -n "$2" "$1" | head -1 | cut -d: -f1)" -lt "$(grep -n "$3" "$1" | head -1 | cut -d: -f1)" ] && echo 前; }
h_assert_eq "前前前" "$(before "$D" "printf '> %s.*QFAIL_NOTE" "## 今日要点")$(before "$D" 'QFAIL_NOTE" .* callout\|QFAIL_NOTE" \] || printf .<callout' "<h1>今日要点")$(before "$W" "printf '> %s.*QFAIL_NOTE" "printf '> 取数区间")" "日报排在要点标题之前，周报排在取数区间之前（⛔ 不能并进那个框）"
for f in "$D" "$W"; do h_assert_eq 1 "$(grep -c '^\$QFAIL_NOTE$' "$f")" "$(basename "$f") 群消息预览有这一行"; done
# 标题和 🚨 段：没有紧急项但有查询失败时⛔ 不能写「无需开发处理」（群列表里只看得到标题）
verdict() { # $1=脚本 $2=判词变量 → 「颜色|判词|🚨 段文字」
  eval "$(awk '/^if \[ "\$\{(TIER|WEEK)_N_URGENT:-0\}" -gt 0 \]; then HEADER_COLOR/ {on=1} on {print} on && /^NO_URGENT=/ {exit}' "$1")"
  printf '%s|%s|%s' "$HEADER_COLOR" "${!2}" "$NO_URGENT"; }
FIX_N_PEND_NUM=0 WEEK_STATE=stable HEADER_VERDICT=""
for v in "$D HEADER_VERDICT 今日" "$W WEEK_VERDICT 本周"; do read -r f var when <<< "$v"
  QFAIL_NOTE="$N"; h_assert_eq "orange|数据没取全|⚠️ 取到的数据里没有要处理的崩溃" "$(h_run verdict "$f" "$var")" "$(basename "$f") 有查询失败：标题写「数据没取全」"
  QFAIL_NOTE="";   h_assert_eq "green|${when}无需开发处理|✅ ${when}无需开发处理的崩溃" "$(h_run verdict "$f" "$var")" "……没有失败：照旧"
done
TIER_N_URGENT=2 QFAIL_NOTE="$N"; h_assert_contains "$(h_run verdict "$D" HEADER_VERDICT)" "red|2 项需开发处理" "有紧急项：照样写条数"; TIER_N_URGENT=0
h_load "$D" tier_xml_paras; NO_URGENT="⚠️ 取到的数据里没有要处理的崩溃"
h_assert_contains "$(h_run tier_xml_paras urgent)" '<callout emoji="❗" background-color="light-yellow">
  <p><b>取到的数据里没有要处理的崩溃</b>' "日报文档 🚨 段也不写"
h_assert_eq "" "$(grep -nE '无需开发处理' "$D" "$W" | grep -vE 'VERDICT="|NO_URGENT="|: *#' || true)" "没有别处写死「无需开发处理」"
# 指标判定那一框：有查询失败时⛔ 不能写「全部在阈值内」
IND="$(awk '/^    if \[ -n "\$ALERTS" \]; then$/ {on=1} on {print} on && /^    fi$/ {exit}' "$D")"; ind() { eval "$IND"; }
QFAIL_NOTE="$N"; h_assert_absent "$(h_run ind)" "全部在阈值内" "有查询失败：不写「全部在阈值内」"
QFAIL_NOTE=""; h_assert_contains "$(h_run ind)" "全部在阈值内" "没有失败：照旧"

echo "── ⑥ 静态：数失败条数之后⛔ 不再有取数（数早了会漏报）──"
FETCH='bqq (csv|json)|\$\((q|qc|q1d|qdim|qdim_nd|qhours|table_max|perf_version_scan|resolve_versions|qdrill_startup|main_versions|ver_dim|ver_dim_nd|ver_blame|ver_etypes|ver_crash|tbl_max|allver_crashfree|owner_enrich|issue_win_rows) |dd_fetch |health_fetch |perf_windows_fetch |collect_perf |fetch-snapshot-bq'
after() { awk '/^QFAIL_NOTE="\$\(bq_fail_note\)"/ {on=1; next} on' "$1" | grep -vE '^ *#' | grep -E "$FETCH" | grep -vE 'sessions-by-version\.sql' || true; }
for f in "$D" "$W"; do
  h_assert_eq "1" "$(grep -c '^QFAIL_NOTE="$(bq_fail_note)"' "$f")" "$(basename "$f") 只数一次"
  h_assert_eq "" "$(after "$f")" "……之后没有取数"
done

echo "── ⑦ 周报取 issue：任何一条查询失败都中止，⛔ 不当成空列表（否则台账把那一端全写成「消失」）──"
mkdir -p "$T/okbin"; cat > "$T/okbin/bq" <<'BQ'
#!/bin/bash
n=$(( $(cat "$CNT" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$CNT"; cat > /dev/null
[ "$n" = "$FAIL_N" ] && exit 1
echo '[{"id":"aaaa0000111122223333444455556666","title":"t","events":"3","users":"2","latest":"2026-12-28 01:00:00","versions":[]}]'
BQ
chmod +x "$T/okbin/bq"
snap() { # $1=第几条失败（0 = 都成功）→ 「退出码 有没有快照」
  local rc=0; rm -rf "$T/out" "$T/st" "$T/cnt"; mkdir -p "$T/st"
  env -u BQ_CACHE -u AUDIT_FILE PATH="$T/okbin:$PATH" CNT="$T/cnt" FAIL_N="$1" CRASH_REPORT_STATE_DIR="$T/st" CRASH_REPORT_ROOT="$ROOT" \
    bash "$ROOT/bin/fetch-snapshot-bq.sh" "$T/out" > "$T/snap.log" 2>&1 || rc=$?
  echo "$rc $([ -s "$T/out/snapshot.json" ] && echo 有 || echo 没有)"
}
h_assert_eq "0 有 6" "$(snap 0) $(cat "$T/cnt")" "六条都成功：照常产出"
i=0; for what in "iOS 崩溃" "Android 崩溃" "iOS 非致命" "Android 非致命" "iOS ANR" "Android ANR"; do
  i=$((i+1)); h_assert_eq "1 没有" "$(snap "$i")" "${what} 失败：中止"
  h_assert_contains "$(cat "$T/snap.log")" "❌ ${what} 查询失败" "……日志写明是哪一条"
done
h_assert_contains "$(grep -A1 'fetch-snapshot-bq.sh" "$OUT_DIR"' "$W")" '|| fail "' "周报接住退出码，故障卡写具体原因"
h_summary "query-fail"
