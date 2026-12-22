#!/usr/bin/env bash
# 周报卡片 jq 夹具：从 crash-weekly.sh **原样取出**组装 CARD_JSON 的那条 jq 语句，
# 在生产 shell 设置（set -e + errtrace + ERR trap）下喂样本跑。
#
# 为什么需要它（2026-12-21，change crash-report-issue-tally）：这条 jq 没有兜底，失败即 ERR trap、
# 周报整轮失败并发故障卡；而它只在整跑时执行。新写的 `def rwhy` 先取 `.why` 再读 `.priority`
# （在字符串上取字段），全部夹具与 check-scripts 都是绿的，本机整跑到第 5 分钟才炸。
# ⚠️ 测的是原文，不是复制品：语句被改写到取不出来时本夹具当场报红，⛔ 不静默跳过。
# 样本的字段与文案取自 2026-12-21 生产 STATE 副本上的整跑（规则判定与模型判定各一轮）。
# 样本变量只经 eval 的卡片语句读取，ShellCheck 看不见，SC2034 全是误报：
# shellcheck disable=SC2034
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
. "$ROOT/bin/test/harness.sh"

# 取出 `CARD_JSON="$(jq -n \` 起、到第一行以 `')"` 结尾止的整条语句
card_stmt() { awk '/^CARD_JSON="\$\(jq -n \\$/ {on=1} on {print} on && /\x27\)"$/ {exit}' "$1"; }

STMT="$(card_stmt "$ROOT/bin/crash-weekly.sh")"
echo "── 取出卡片 jq 语句 ──"
case "$STMT" in
  (*'def rwhy'*'__FOLDER_URL__'*) H_PASS=$((H_PASS+1)); echo "  ✅ 取到 CARD_JSON 整条语句（含 def rwhy 与页脚）";;
  (*) H_FAIL=$((H_FAIL+1)); echo "  ❌ crash-weekly.sh 里取不到 CARD_JSON=\"\$(jq -n \\ … ')\" 语句——改了写法就同步本夹具的 card_stmt"
      h_summary; exit 1;;
esac

card() { eval "$STMT"; printf '%s' "$CARD_JSON"; }
md_of() { printf '%s' "$1" | jq -r '[.. | objects | select(.tag == "markdown") | .content] | join("\n")'; }

base() {
  HEADER_COLOR="red"; DAY="2026-12-21"; TS_HM="05:30"; WEEK_DAYS=7; WEEK_TAG=""
  WEEK_N_PEND="2"; WEEK_SRC_NOTE="规则判定"; WEEK_CHG_COUNTS="🆕 新增 **1**　🔁 回归 **1**　📈 暴涨 **0**　✅ 消失 **2**"
  WEEK_CHG_TABLE='| 平台 | 变化 | Issue |
|---|---|---|
| iOS | 🆕 新增 | 677eb411 |'
  VERSION_NOTES_MD=""; ADOPT_WOW_PLAIN="环比 iOS 2.2.0：崩溃 2→5"; NOTE_MD="口径：近 7 天"
  WEEK_OWNER_COV="🧭 模块归属覆盖（近 7 天受影响设备）：iOS 2/6 台"
  ADOPT_JSON='[{"plat":"iOS","ver":"2.2.0","sess":"1000","dev":"800","crash":"5","rate":"0.03%","cfree":"99.97%","anr":"—","nf":"282"}]'
  CHART_DRILL='[]'; DRILL_TITLE=""; DRILL_NOTE=""; CHART_P95='[]'
  WEEK_TALLY_MD='**📋 问题盘点**　<font color='"'"'grey'"'"'>近 7 天有 FATAL 事件的 issue · 全版本</font>

| 状态 | iOS | Android |
|---|---|---|
| 本期 issue | 5 | 6 |'
  FIX_BLOCK='{"scope":"近 90 天有修复提交的 issue（含 ANR，不限本期）","lines":[{"t":"修复有效率 **12 / 15**","k":"grey"},{"t":"🔔 已验证但 Crashlytics 仍开启 **12** 个","k":"vopen"}],"ptable":"| 平台 | Issue | 状态 | 修复 |\n|---|---|---|---|\n| iOS | 09ee5ad3 | ⚠️ 复发 | fix(asr) · 5b0dec2f |","n_pend":2}'
  WEEK_NET_MD='⚖️ 待修净变化：iOS 新增 2 · 本周修复 2（净 0）
本周修复 = 本周有修复提交、且本期或上期有 FATAL 事件的 issue'
  WEEK_WATCH='[{"plat":"ios","id":"04deebf6feb8522665a349759d315ce2","title":"[libobjc.A.dylib] objc_release_x8","url":"","priority":"","why":"已发版待验","users":2}]'
  WEEK_N_WATCH=1
}

order_ok() { # $1=卡片 JSON → "true" 表示 🚨 → 🔧 → 📋 → 📌 → 👀 → 📈 依次出现
  md_of "$1" | jq -Rrs '. as $t | [ "🚨 紧急 · 开发要修", "🔧 修复进度", "📋 问题盘点", "📌 本周变化", "👀 观察 · 本周不用动", "📈 健康度" ]
    | map(. as $k | $t | index($k)) | (all(. != null) and (. == sort))'
}

echo "── ① 规则判定：复发 / 新增条目，标签与理由不重复 ──"
base
WEEK_VERDICT="2 项需开发处理"; WEEK_N_URGENT=2
WEEK_URGENT='[
 {"plat":"ios","id":"09ee5ad371c6c16acf0388f898f1839f","title":"[MicrosoftCognitiveServicesSpeech] GetModuleObject","url":"https://console.firebase.google.com/x/09ee5ad3","users":1,"life":"🔁回归","fix_status":"修了仍在","why":"复发：修复 5b0dec2f 已发版，新包仍崩","priority":"","action":"","owner_mod":"voice","owner_id":"ou_x","owner_src":"修复 scope"},
 {"plat":"ios","id":"677eb411bb0ac40b11c2d76cba7e70aa","title":"[WebKit] <redacted>","url":"","users":3,"life":"🆕新增","fix_status":"","why":"新增 · 未修 · 7 天 3 台","priority":"","action":""}]'
OUT="$(h_run card)"; RC=$?
h_assert_eq 0 "$RC" "规则路径 rc=0（生产 shell 设置下不踩 ERR）"
h_assert_eq "2.0" "$(printf '%s' "$OUT" | jq -r '.schema' 2>/dev/null)" "输出是合法卡片 JSON"
h_assert_eq "📊 崩溃周报 · 12-21 05:30 · 2 项需开发处理" "$(printf '%s' "$OUT" | jq -r '.header.title.content')" "标题格式与日报相同"
h_assert_eq "🚨 紧急 2|🛠️ 已修未发版 2|👀 观察 1" "$(printf '%s' "$OUT" | jq -r '[.header.text_tag_list[].text.content] | join("|")')" "三个标签"
MD="$(md_of "$OUT")"
h_assert_contains "$MD" "<text_tag color='red'>复发</text_tag> 修复 5b0dec2f 已发版，新包仍崩 · 7 天 1 台" "复发条目：红标签 + 去掉「复发：」的理由 + 补台数"
h_assert_absent "$MD" "复发：" "理由开头的「复发：」不与标签重复"
h_assert_contains "$MD" "<text_tag color='red'>新增</text_tag> 未修 · 7 天 3 台" "新增条目：理由自带台数"
h_assert_absent "$MD" "7 天 3 台 · 7 天 3 台" "理由已含台数时不再补一次"
h_assert_contains "$MD" "‹redacted›" "标题里的尖括号换成 ‹›"
h_assert_contains "$MD" "👤 <at id=ou_x></at>" "负责人 @"
h_assert_contains "$MD" "🔔 已验证但 Crashlytics 仍开启 **12** 个 <font color='grey'>· 明细见完整报告</font>" "该关未关行带「明细见完整报告」"
h_assert_eq "true" "$(printf '%s' "$OUT" | jq '[.. | objects | select(.tag == "collapsible_panel") | .header.title.content | startswith("复发 / 已修未发版")] | any')" "🔧 明细面板"
h_assert_eq "true" "$(order_ok "$OUT")" "顺序 🚨 → 🔧 → 📋 → 📌 → 👀 → 📈"

echo "── ② 模型判定：P0 / P1 标签、修复状态、建议动作 ──"
base
WEEK_VERDICT="2 项需开发处理"; WEEK_N_URGENT=2; WEEK_SRC_NOTE="模型分析 · 未经人工复核，落地前须验证"
WEEK_URGENT='[
 {"plat":"android","id":"85c581ed00000000000000000000000a","title":"[libc.so] abort","url":"","users":2,"priority":"P0","why":"2.3.0 已含 fc29fed4c 仍崩；三类修复共用一个签名","action":"按自定义键切簇","fixmark":"🛠️ 已修未发版"},
 {"plat":"ios","id":"04deebf6feb8522665a349759d315ce2","title":"[libobjc.A.dylib] objc_release_x8","url":"","users":2,"priority":"P1","why":"本周事件最多 · 7 天 2 台","action":"","fixmark":"📦 已发版待验"}]'
OUT="$(h_run card)"; RC=$?
h_assert_eq 0 "$RC" "模型路径 rc=0（生产 shell 设置下不踩 ERR）"
MD="$(md_of "$OUT")"
h_assert_contains "$MD" "<text_tag color='red'>P0</text_tag> 2.3.0 已含 fc29fed4c 仍崩；三类修复共用一个签名 · 7 天 2 台" "P0：红标签 + 模型理由原样 + 补台数"
h_assert_contains "$MD" "<text_tag color='orange'>P1</text_tag> 本周事件最多 · 7 天 2 台" "P1：橙标签"
h_assert_absent "$MD" "7 天 2 台 · 7 天 2 台" "模型理由已含台数时不再补"
h_assert_contains "$MD" "修复状态：🛠️ 已修未发版" "修复状态行"
h_assert_contains "$MD" "👉 按自定义键切簇" "建议动作行"

echo "── ③ 🚨 为空、🔧 算不出：不留空段、不出明细面板 ──"
base
WEEK_VERDICT="本周无需开发处理"; WEEK_N_URGENT=0; WEEK_URGENT='[]'; WEEK_WATCH='[]'; WEEK_N_WATCH=0; HEADER_COLOR="green"
FIX_BLOCK='{"scope":"","lines":[{"t":"⚠️ 修复状态反扫不可用（iOS、Android），修复进度本轮算不出（不是「没有修复」）","k":"warn"}],"prows":[],"ptable":"","vlist":[],"vopen":"","n_pend":0,"n_recur":0}'
OUT="$(h_run card)"; RC=$?
h_assert_eq 0 "$RC" "空 🚨 + 兜底 🔧 rc=0"
MD="$(md_of "$OUT")"
h_assert_contains "$MD" "✅ 本周无需开发处理的崩溃" "🚨 为空写明，不留空段"
h_assert_contains "$MD" "修复进度本轮算不出（不是「没有修复」）" "🔧 算不出如实写"
h_assert_eq "false" "$(printf '%s' "$OUT" | jq '[.. | objects | select(.tag == "collapsible_panel") | .header.title.content | startswith("复发 / 已修未发版")] | any')" "没有明细时不出面板"

echo "── ④ 双向：把 12-21 出错的 rwhy 写法放回，夹具必须变红 ──"
BAD_SRC="$(mktemp)"
sed 's/def rwhy: if (.priority \/\/ "") != "" then (.why \/\/ "")/def rwhy: (.why \/\/ "") | if (.priority \/\/ "") != "" then ./' "$ROOT/bin/crash-weekly.sh" > "$BAD_SRC"
if cmp -s "$BAD_SRC" "$ROOT/bin/crash-weekly.sh"; then
  H_FAIL=$((H_FAIL+1)); echo "  ❌ 变异没生效（rwhy 的写法变了），双向测试是空的——同步本段 sed"
else
  BAD_STMT="$(card_stmt "$BAD_SRC")"
  base; WEEK_VERDICT="2 项需开发处理"; WEEK_N_URGENT=1
  WEEK_URGENT='[{"plat":"ios","id":"09ee5ad371c6c16acf0388f898f1839f","title":"t","url":"","users":1,"life":"🔁回归","fix_status":"修了仍在","why":"复发：修复 5b0dec2f 已发版，新包仍崩","priority":"","action":""}]'
  _bad_rc=0
  ( set -euo pipefail; eval "$BAD_STMT"; printf '%s' "$CARD_JSON" | jq -e '.schema' >/dev/null ) >/dev/null 2>&1 || _bad_rc=$?
  if [ "$_bad_rc" -ne 0 ]; then H_PASS=$((H_PASS+1)); echo "  ✅ 旧 rwhy 写法在这里失败（rc=${_bad_rc}）——夹具拦得住"
  else H_FAIL=$((H_FAIL+1)); echo "  ❌ 旧 rwhy 写法居然通过了——夹具拦不住 12-21 那类错"; fi
fi
rm -f "$BAD_SRC"

echo "── ⑤ 图表高度：固定 px，⛔ 不用 auto（手机默认 1:1，柱子撑满正方形） ──"
base; WEEK_VERDICT="本周无需开发处理"; WEEK_N_URGENT=0; WEEK_URGENT='[]'
CHART_DRILL='[{"k":"09ee5ad3 GetModuleObject","v":40},{"k":"677eb411 WebKit","v":12},{"k":"04deebf6 objc_release","v":5}]'
DRILL_TITLE="🔍 iOS 2.2.0 崩溃率 0.31% 为什么红 · 按 issue"
CHART_P95='[{"x":"2026-12-14","type":"iOS 2.2.0","y":2100},{"x":"2026-12-21","type":"iOS 2.2.0","y":2300}]'
OUT="$(h_run card)"; RC=$?
h_assert_eq 0 "$RC" "带两张图 rc=0"
h_assert_eq "168px|240px" "$(printf '%s' "$OUT" | jq -r '[.. | objects | select(.tag == "chart") | .height] | join("|")')" "下钻柱图 3 根 → 168px；P95 折线 240px"

h_summary
