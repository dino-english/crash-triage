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
. "$ROOT/bin/lib/core/window.sh"
. "$ROOT/bin/lib/card.sh"

# 取出「for WIN_MAX … done」整段：组 CARD_JSON 的 jq 语句 + 装不下就少并排一条的循环
card_stmt() { awk '/^for WIN_MAX in / {on=1} on {print} on && /^done$/ {exit}' "$1"; }

STMT="$(card_stmt "$ROOT/bin/crash-weekly.sh")"
echo "── 取出卡片 jq 语句 ──"
case "$STMT" in
  (*'def rwhy'*'__FOLDER_URL__'*'card_fits'*) H_PASS=$((H_PASS+1)); echo "  ✅ 取到组卡整段（含 def rwhy、页脚与大小判断）";;
  (*) H_FAIL=$((H_FAIL+1)); echo "  ❌ crash-weekly.sh 里取不到「for WIN_MAX … done」整段——改了写法就同步本夹具的 card_stmt"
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
  VERSION_NOTES_MD=""; QFAIL_NOTE=""; NO_URGENT="✅ 本周无需开发处理的崩溃"; ADOPT_WOW_PLAIN="环比 iOS 2.2.0：崩溃 2→5"; NOTE_MD="口径：近 7 天"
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
  # 健康度的数据结构与生产同一个（bin/lib/health.sh 的 health_data）；iOS 全部正常，Android 一项亮红
  HEALTH_JSON='[{"name":"iOS","ver":"9.1.0","note":"","newest":"","stale":"","same30":false,"worst":"","wins":[{"k":"24 小时","u":"99.91","s":"99.90"},{"k":"7 天","u":"99.95","s":"99.98"},{"k":"30 天","u":"99.97","s":"99.93"}],
      "items":[{"name":"慢帧","st":"green","val":"12%","hint":"超 30% 偏高","why":""}],"crash":{"head":["崩溃","24 小时","7 天","30 天"],"rows":[["崩溃率","0.1%","0.1%","0.1%"]]},"perf":{"head":["性能","12-28","7 天","30 天"],"rows":[["慢帧","12%","12%","12%"]]}},
    {"name":"Android","ver":"9.1.0","note":"","newest":"","stale":"","same30":false,"worst":"","wins":[{"k":"24 小时","u":"","s":"99.80"},{"k":"7 天","u":"99.90","s":"99.88"},{"k":"30 天","u":"99.95","s":"99.83"}],
      "items":[{"name":"冻结","st":"red","val":"1.80%","hint":"超 0.5% 偏高，超 1.0% 亮红","why":""}],"crash":{"head":["崩溃","24 小时","7 天","30 天"],"rows":[["崩溃率","0.1%","0.1%","0.1%"]]},"perf":{"head":["性能","12-28","7 天","30 天"],"rows":[["冻结","1.80%","1.80%","1.80%"]]}}]'
  HEALTH_HEAD="大字说明"; HEALTH_FOOT="底色只看 7 天"; WEEK_MAIN_SCOPE="近 7 天 · 会话量 top2 ∪ 当日 top1"
}
# 给条目补上三个时间窗（与生产同一个 issue_win_attach；数值现编）：$1=条目 JSON
with_win() {
  issue_win_attach "$1" "$(printf '%s' "$1" | jq -c '[.[] | {issue_id:.id, until_ms:"1798504200000", n24:"0", u24:"0", n7:"12", u7:"3", n30:"13", u30:"4",
    daily:["0","0","0","2","3","7","0"], fw:"7", top:[{k:"os",v:"18",n:"12"}]}]')" '{}' "https://ios/" "https://and/"
}

order_ok() { # $1=卡片 JSON → "true" 表示 🚨 → 🔧 → 📋 → 📌 → 👀 → 📈 依次出现
  md_of "$1" | jq -Rrs '. as $t | [ "🚨 紧急 · 开发要修", "🔧 修复进度", "📋 问题盘点", "📌 本周变化", "👀 观察 · 本周不用动", "📈 健康度", "📱 主力版本" ]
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
h_assert_contains "$MD" "⚠️ 24 小时 / 7 天 / 30 天次数本轮没取到" "没有窗口数据：写明没取到，⛔ 不留空也不写 0"
h_assert_contains "$MD" "| iOS | 04deebf6 | [libobjc.A.dylib] objc_relea | — |" "👀 表：没取到写「—」"
h_assert_eq "99.91% 99.95% 99.97%|没取到 99.90% 99.95%" "$(printf '%s' "$OUT" | jq -r '[ .body.elements[] | select(.tag == "column_set") | .columns[0].elements[1] | select(.tag? == "column_set") | [ .columns[].elements[0].content | split("**")[1] ] | select(length == 3) | join(" ") ] | .[-2:] | join("|")')" "📈 两端各三个时间窗，没取到要写明"
h_assert_eq "blue-50 red-50" "$(printf '%s' "$OUT" | jq -r '[ .body.elements[] | select(.tag == "column_set" and ((.columns[0].elements[0].content // "") | test("^\\*\\*(iOS|Android)\\*\\*$"))) | .background_style ] | join(" ")')" "📈 底色：全部正常蓝，有亮红红"
h_assert_contains "$MD" "底色只看 7 天" "📈 脚注"
h_assert_eq "true" "$(printf '%s' "$OUT" | jq '[.. | objects | select(.tag == "collapsible_panel") | .header.title.content | test("全部指标")] | any')" "📈 装得下时带「全部指标」面板"
h_assert_contains "$MD" "**📱 主力版本**　<font color='grey'>近 7 天 · 会话量 top2 ∪ 当日 top1</font>" "主力版本表有自己的标题"
h_assert_eq "yes" "$([ "$(card_tables "$OUT")" -le 5 ] && echo yes || card_tables "$OUT")" "表格不超过 5 张（超了整张卡拒收，F88）"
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

echo "── ②b 有窗口数据：三个窗口并排，前 6 条之后只给一行次数 ──"
base
WEEK_VERDICT="7 项需开发处理"; WEEK_N_URGENT=7
WEEK_URGENT="$(with_win "$(jq -cn '[range(1;8) | {plat:"android", id:("\(.)" * 32), title:"t\(.)", url:"https://stack/\(.)", users:3, priority:"P1", why:"理由\(.)", action:"动作\(.)", fixmark:""}]')")"
WEEK_WATCH="$(with_win "$WEEK_WATCH")"
OUT="$(h_run card)"; RC=$?
h_assert_eq 0 "$RC" "7 条都有窗口数据 rc=0"
MD="$(md_of "$OUT")"
h_assert_eq "6" "$(printf '%s' "$OUT" | jq '[.body.elements[] | select(.tag == "column_set" and (.columns | length) == 1 and .background_style == "red-50" and (.columns[0].elements | length) > 0 and .columns[0].elements[1].tag == "column_set" and (.columns[0].elements[0].content | test("^\\*\\*(iOS|Android)\\*\\*$") | not))] | length')" "前 6 条三个窗口并排"
h_assert_contains "$MD" "<font color='grey'>7 天</font>
[**12 次**](https://and/11111111111111111111111111111111?&time=1797899400000:1798504200000)
<font color='grey'>3 台</font>" "每格：窗口名 / 可点的次数 / 台数"
h_assert_contains "$MD" "<font color='grey'>24 小时 0 次 0 台 · 7 天 12 次 3 台 · 30 天 13 次 4 台</font>" "第 7 条给一行次数"
h_assert_contains "$MD" "**Android · t7**" "第 7 条没有丢"
h_assert_absent "$MD" "7 天 3 台" "有三个窗口就不再补「7 天 N 台」"
h_assert_absent "$MD" "本轮没取到</font>" "有数据时没有「没取到」的灰字"
h_assert_contains "$MD" "| iOS | 04deebf6 | [libobjc.A.dylib] objc_relea | 0 / 12 / 13 |" "👀 表给三个窗口的次数"
h_assert_eq "7" "$(printf '%s' "$OUT" | jq '[.. | objects | select(.tag == "button")] | length')" "每条都有堆栈按钮"

echo "── ②c 紧急项多、正文又长：少并排几条，⛔ 不超限、不丢条目 ──"
base
WEEK_VERDICT="10 项需开发处理"; WEEK_N_URGENT=10
_long="https://console.firebase.google.com/v1/appid/project/p/crashlytics/app/1:000000000000:android:0000000000000000000000/issues/"
WEEK_URGENT="$(issue_win_attach "$(jq -cn --arg l "$_long" '[range(0;10) | {plat:"android", id:("\(.)" * 32), title:("com.example.player.session.VeryLongTypeName.method\(.)"), url:($l + ("\(.)" * 32)), users:3, priority:"P1", why:("原因一句话说明" * 5), action:("动作一句话说明" * 5), fixmark:"⚠️ 复发", owner_mod:"player", owner_id:"ou_x", owner_src:"责任帧"}]')" \
  "$(jq -cn '[range(0;10) | {issue_id:("\(.)" * 32), until_ms:"1798504200000", n24:"10", u24:"3", n7:"12", u7:"3", n30:"13", u30:"4", daily:["0","0","0","2","3","7","0"], fw:"7", top:[{k:"os",v:"18",n:"12"},{k:"screen",v:"ExampleViewController",n:"12"}]}]')" '{}' "$_long" "$_long")"
WEEK_CHG_TABLE="$(jq -rn '"| 平台 | 变化 | Issue |\n|---|---|---|\n" + ([range(0;24) | "| iOS | 🆕 新增 | 677eb41\(.) 一行变化说明文字 |"] | join("\n"))')"
OUT="$(h_run card)"; RC=$?
h_assert_eq 0 "$RC" "10 条紧急 rc=0"
SZ="$(card_req_bytes "$(printf '%s' "$OUT" | jq -c .)")"
h_assert_eq "true" "$([ "$SZ" -le 28500 ] && echo true || echo "$SZ")" "装得进飞书上限（预留 500 字节给投递时填的链接）"
WN="$(printf '%s' "$OUT" | jq '[.body.elements[] | select(.tag == "column_set" and (.columns | length) == 1 and .columns[0].elements[1].tag == "column_set" and (.columns[0].elements[0].content | test("^\\*\\*(iOS|Android)\\*\\*$") | not))] | length')"
h_assert_contains "$(md_of "$OUT")" "卡片放不下「全部指标」，见完整报告第二节" "先去掉的是健康度的「全部指标」面板"
h_assert_eq "true" "$([ "$WN" -ge 1 ] && [ "$WN" -lt 6 ] && echo true || echo "$WN")" "只是少并排几条，不是全部退回一行"
MD="$(md_of "$OUT")"
h_assert_eq "10" "$(printf '%s' "$MD" | grep -c '^\*\*Android · com.example')" "10 条一条不少"
h_assert_eq "$((10 - WN))" "$(printf '%s' "$MD" | grep -c '24 小时 10 次 3 台 · 7 天 12 次 3 台 · 30 天 13 次 4 台')" "没并排的都有一行次数"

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
