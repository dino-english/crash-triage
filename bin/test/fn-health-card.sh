#!/usr/bin/env bash
# 日报 📈 健康度（change crash-card-health-windows）：每端一个色底块（三个时间窗 + 一句结论），全部指标收在折叠面板。
# 覆盖：四种底色、缺数、小样本、三窗并进 m-*.json、30 天沿用 7 天的 P95、冻结最差页各取各的、下钻从全部页面排。
ROOT="${CRASH_REPORT_ROOT:-$(cd "$(dirname "$0")/../.." && pwd)}"
. "$ROOT/bin/test/harness.sh"
. "$ROOT/bin/lib/core/format.sh"; . "$ROOT/bin/lib/core/verdict.sh"; . "$ROOT/bin/lib/core/version.sh"
. "$ROOT/bin/lib/core/window.sh"; . "$ROOT/bin/lib/windows.sh"; . "$ROOT/bin/lib/csv.sh"
D="$ROOT/bin/crash-daily.sh"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
TMP="$T"; export TMP

# 常量与生产相同；阈值直接从日报脚本里取，改了阈值这里跟着变
eval "$(grep -hE '^(ANR_RATE_RED|ANR_RATE_YELLOW|CRASH_FREE_RED|CRASH_FREE_YELLOW|CRASH_RATE_RED|CRASH_RATE_YELLOW|NET_ERR_RED|NET_ERR_YELLOW|SLOW_FRAME_RED|SLOW_FRAME_YELLOW|FROZEN_RED|FROZEN_YELLOW|START_P95_RED|START_P95_YELLOW)=' "$D" "$ROOT/bin/lib/common.sh")"
CRASH_DAYS=7 PERF_DAYS=7 PERF_REGRESS_DAYS=3 PERF_LCD=2026-12-28 PERF_P95_SAMPLE_MIN=20 PERF_FRAMES_SAMPLE_MIN=20 SAMPLE_SESSION_MIN=213 CELL_BREVITY=0
PERF_STALE_DAYS=3 RUN_EPOCH="$(date -j -f "%Y-%m-%d %H:%M:%S" "2026-12-30 08:30:00" +%s)"
IOS_ALERT_VER=9.1.0 AND_ALERT_VER=9.1.0 IOS_V1=9.1.0 AND_V1=9.1.0 IOS_PERF_MAX="" AND_PERF_MAX=""
CONSOLE_JSON='{"users":{"ios":99.96,"android":99.9},"users_win":{"1":{"ios":99.91,"android":99.8},"7":{"ios":99.96,"android":99.9},"30":{"ios":99.97,"android":99.95}}}'
HEALTH_CF_ALL='{"ios":{"1":"99.90","7":"99.92","30":"99.93"},"and":{"1":"99.80","7":"99.82","30":"99.83"}}'
HL="$ROOT/bin/lib/health.sh"; . "$HL"
h_load "$ROOT/bin/lib/card.sh" card_tables || { h_summary "health-card"; exit 1; }
h_load "$D" _drill_trend _chart _drill_add drill_platform perf_sample_note state_text_perf internal_build
audit() { :; }
IOS_VER_CSV="" AND_VER_CSV=""
vlist() { printf '"%s"' "$1"; }

# 判灯窗口的底稿：两端一样，只有 iOS 的慢帧低于黄线
base() { # $1=慢帧 $2=会话 $3=启动样本
  jq -cn --arg slow "$1" --arg s "$2" --arg n "$3" '
    {crash:{state:"ok",sessions:$s,crash_free_pct:"99.90",crash_free_bad:"0.10",rate_pct:"0.12"}, errtype:{anr_rate_pct:"0.05"},
     adopt:{sessions:"900",devices:"800"},
     perf:{state:"ok",start_samples:$n,p95:"1200",frames_n:"5000",slow_all:$slow,frozen_all:"0.12",net_err:"0.1",
           worst_screen:"AlphaActivity",worst_slow:"88",worst_samples:"40",frozen:"6.40",frozen_screen:"BetaActivity",frozen_samples:"55"}}'; }
base 12 5000 3000 > "$T/m-ios-9.1.0.json"; base 45.5 5000 3000 > "$T/m-and-9.1.0.json"

echo "── ① 性能三窗：并进 .perfw，判灯窗口照抄 .perf，30 天样本数相同就沿用 P95 ──"
W3='[{"win":"1","start_n":"500","p95_ms":"1301.4","frames_n":"900","slow_pct":"13.26","frozen_pct":"0.514","net_err_pct":"0.06"},
     {"win":"3","start_n":"1500","p95_ms":"1250","frames_n":"10","slow_pct":"13","frozen_pct":"0.5","net_err_pct":null},
     {"win":"30","start_n":"3000","p95_ms":"1188","frames_n":"5000","slow_pct":"12.04","frozen_pct":"0.12","net_err_pct":"0.1"}]'
q_render() { printf '%s\n' "$*" >> "$T/render"; echo SQL; }
bqq() { [ ! -e "$T/bqfail" ] || return 1; printf '%s' "$W3"; }
h_run perf_windows_fetch ios 9.1.0 T_PERF 1,3,30 >/dev/null
pw() { jq -r --arg p "$1" 'getpath($p | split(".")) // "null"' "$T/m-ios-9.1.0.json"; }
h_assert_contains "$(cat "$T/render")" "WINS=1,3,30 LCD_START=2026-11-29 LCD_END=2026-12-28" "起日按最长的窗口算（30 个完整日）"
h_assert_eq "1301 13.3 0.514 0.1" "$(pw perfw.1.p95) $(pw perfw.1.slow_all) $(pw perfw.1.frozen_all) $(pw perfw.1.net_err)" "小数位同判灯：慢帧 / 接口 1 位，冻结不抹"
h_assert_eq "1250|||" "$(pw perfw.3.p95)|$(pw perfw.3.slow_all)|$(pw perfw.3.frozen_all)|$(pw perfw.3.net_err)" "SCREEN_TRACE 只有 10 条：慢帧 / 冻结留空；没有接口数据：留空"
h_assert_eq "1200 12" "$(pw perfw.7.p95) $(pw perfw.7.slow_all)" "7 天照抄判灯用的值"
h_assert_eq "1200" "$(pw perfw.30.p95)" "30 天样本数和 7 天一样多：P95 沿用 7 天的 1200，⛔ 不用重算出来的 1188"
base 45.5 5000 2000 > "$T/m-and-9.1.0.json"; h_run perf_windows_fetch and 9.1.0 T_PERF 1,3,30 >/dev/null
h_assert_eq "1188" "$(jq -r '.perfw["30"].p95' "$T/m-and-9.1.0.json")" "样本数不同：用 30 天自己的"

echo "── ② 查询失败只降级 ──"
base 12 5000 3000 > "$T/m-ios-8.0.0.json"; touch "$T/bqfail"
h_run perf_windows_fetch ios 8.0.0 T_PERF 1,3,30 >/dev/null
h_assert_eq "" "$(cat "$H_ERR_LOG")" "查询失败不踩 ERR"
h_assert_eq '["7"]' "$(jq -c '.perfw | keys' "$T/m-ios-8.0.0.json")" "其他窗口没有键，判灯窗口还在"
rm "$T/bqfail"
h_run perf_windows_fetch ios 7.7.7 T_PERF 3 >/dev/null; h_assert_eq "no" "$([ -e "$T/m-ios-7.7.7.json" ] && echo yes || echo no)" "没有这个版本的底稿：不凭空造一份"

echo "── ③ 崩溃三窗 ──"
qc() { case "$1 $4" in ("crash-rate.sql 1") echo '[{"crash_events":"3","sessions":"100","crash_sessions":"2"}]';; ("crash-rate.sql 30") echo '[{"crash_events":"6","sessions":"9000","crash_sessions":"9"}]';;
  ("crash-error-types.sql 1") echo '[{"anr_events":"1"}]';; ("crash-error-types.sql 30") echo '[{"anr_events":"18"}]';; esac; }
resolve_versions() { printf '9.1.0,1,%s\n' "$2$2"; }
for p in ios and; do h_run crash_windows_fetch $p 9.1.0 T_C T_S >/dev/null; done
cw() { jq -r --arg p "$1" 'getpath($p | split(".")) // "null"' "$T/m-and-9.1.0.json"; }
h_assert_eq "98.00 3.00 1.00 100 800" "$(cw crashw.1.crash_free_pct) $(cw crashw.1.rate_pct) $(cw crashw.1.anr_rate_pct) $(cw crashw.1.sessions) $(cw crashw.1.devices)" "24 小时；设备数用放量段的"
h_assert_eq "99.90 0.12 0.05 5000 77" "$(cw crashw.7.crash_free_pct) $(cw crashw.7.rate_pct) $(cw crashw.7.anr_rate_pct) $(cw crashw.7.sessions) $(cw crashw.7.devices)" "7 天照抄判灯用的值"
h_assert_eq "99.90 0.07 0.20 3030" "$(cw crashw.30.crash_free_pct) $(cw crashw.30.rate_pct) $(cw crashw.30.anr_rate_pct) $(cw crashw.30.devices)" "30 天"
qc() { return 0; }
base 12 5000 3000 > "$T/m-ios-8.0.0.json"; h_run crash_windows_fetch ios 8.0.0 T_C T_S >/dev/null
h_assert_eq "null 99.90" "$(jq -r '"\(.crashw["1"].crash_free_pct) \(.crashw["7"].crash_free_pct)"' "$T/m-ios-8.0.0.json")" "没取到：没有值，⛔ 不写 100% 或 0"

qc() { echo '[{"crash_events":"0","sessions":"5000","crash_sessions":"0","anr_events":"0"}]'; }
base 12 5000 3000 | jq -c '.crash.state="stale" | .crash.crash_free_pct="100.00"' > "$T/m-ios-8.0.0.json"; h_run crash_windows_fetch ios 8.0.0 T_C T_S >/dev/null
h_assert_eq "null null null" "$(jq -r '[.crashw["1","7","30"].crash_free_pct | . // "null"] | join(" ")' "$T/m-ios-8.0.0.json")" "崩溃表是空的：三个窗口都不给值，⛔ 不出 100%"

echo "── ④ 卡片：底色、结论、超线逐项 ──"
hj() { { h_run health_data ios iOS ios; h_run health_data and Android android; } | jq -cs .; }
elems() { jq -cn --argjson h "$1" "$(health_card_defs)"' $h | health_elems("脚注"; "")'; }
H="$(hj)"; E="$(elems "$H")"
h_assert_eq "" "$(cat "$H_ERR_LOG")" "组数据不踩 ERR"
bg() { printf '%s' "$1" | jq -r --argjson i "$2" '.[$i].background_style'; }
txt() { printf '%s' "$1" | jq -r --argjson i "$2" '[.[$i] | .. | .content? // empty] | join("\n")'; }
# 面板：分栏按行拼回「| 行名 | 值 | 值 | 值 |」，好逐行断言
pan() { printf '%s' "$1" | jq -r --argjson i "$2" '[.[$i].header.title.content] + [.[$i].elements[] | if .tag == "column_set" then ([.columns[].elements[0].content | split("\n")] | transpose[] | "| " + join(" | ") + " |") else .content end] | join("\n")'; }
h_assert_eq "blue-50 orange-50" "$(bg "$E" 0) $(bg "$E" 1)" "全好 = 蓝；有偏高 = 橙"
h_assert_contains "$(txt "$E" 0)" "✅ <font color='blue'>6 项指标都正常</font>" "iOS 6 项"
h_assert_contains "$(txt "$E" 1)" "🟡 <font color='orange'>7 项里 1 项偏高</font>" "Android 7 项（多一项 ANR）"
h_assert_contains "$(txt "$E" 1)" "慢帧 <font color='orange'>**45.5%**</font><font color='grey'>　超 30% 偏高，超 50% 亮红</font>" "超线的写数值和阈值"
h_assert_contains "$(txt "$E" 0)" "<font color='grey'>24 小时</font>
**99.91%**
<font color='grey'>会话 99.90%</font>" "三格：大字用户口径，小字会话口径"
h_assert_absent "$(printf '%s' "$E" | jq -r '.[0:2][] | .columns[0].elements[1] | tostring')" "color='red'" "⛔ 全版本的数字不着色"

echo "── ⑤ 全部指标面板 ──"
P="$(pan "$E" 2)"
h_assert_eq "collapsible_panel false" "$(printf '%s' "$E" | jq -r '.[2] | "\(.tag) \(.expanded)"')" "默认收起"
h_assert_contains "$P" "9.1.0 全部指标" "两端同版本只写一次"
h_assert_contains "$P" "| crash-free 会话 | 98.00% ⚠️ | 99.90% | 99.90% |" "24 小时只有 100 个会话：标 ⚠️，不上色"
h_assert_contains "$P" "| **性能** | <font color='grey'>12-28</font> | <font color='grey'>7 天</font> | <font color='grey'>30 天</font> |" "性能第一列写日期，⛔ 不写 24 小时"
h_assert_contains "$P" "| 慢帧 | 13.3% | <font color=orange>45.5%</font> | 12% |" "每格按自己的值上色"
h_assert_contains "$P" "慢帧最差页 Alpha 88%（40 次） · 冻结最差页 Beta 6.40%（55 次）" "两个最差页各写各的页面和次数"
h_assert_contains "$P" "iOS 9.1.0 的性能数据都在近 7 天内，30 天与 7 天相同" "样本数相同时说明两列相同（只有 iOS）"
h_assert_eq "0" "$(card_tables "$E")" "⛔ 一张表都不占：整张卡最多 5 张，其余段落已用 4 张"
h_assert_eq "true" "$(printf '%s' "$E" | jq '[.[2].elements[] | select(.tag == "column_set") | [.columns[].elements[0].content | split("\n") | length] | unique | length == 1] | all')" "四列行数一样，才对得齐"
# 卡片其余段落的表格是固定的几处；谁再加一处，这里会红，要么腾一张、要么换分栏
seps() { grep -oE '\|(---\|)+' "$1" | wc -l | tr -d ' '; }
TPL="$(grep -c '"| 平台 | Issue | ' "$D") $(grep -c 'print "|---|---|"' "$D") $(seps "$ROOT/bin/lib/core/fixrelease.sh") $(seps "$ROOT/bin/lib/core/tier.sh")"
h_assert_eq "1 1 1 1" "$TPL" "其余段落：观察、说明、修复明细、问题盘点各一张，共 4 张"
h_assert_eq "3" "$(card_tables '{"a":[{"tag":"table"},{"content":"| a | b |\n|---|---|\n| 1 | 2 |\n\n| c |\n| :-- |\n| 3 |"},{"content":"没有表 --- | x"}]}')" "两种写法都数得到，普通文字不算"

echo "── ⑥ 亮红、缺数、小样本版本、最新版另起一行 ──"
cp "$T/m-and-9.1.0.json" "$T/keep"
jq -c '.perf.slow_all="55" | .perf.frozen_all="" | .crash.crash_free_bad="0.70" | .crash.crash_free_pct="99.30"' "$T/keep" > "$T/m-and-9.1.0.json"
AND_V1=9.1.1; jq -cn '{adopt:{sessions:"3",devices:"2"}}' > "$T/m-and-9.1.1.json"
E="$(elems "$(hj)")"; A="$(txt "$E" 1)"
h_assert_eq "red-50" "$(bg "$E" 1)" "有亮红 = 红底"
h_assert_contains "$A" "🔴 <font color='red'>7 项里 1 项亮红，1 项超黄线</font><font color='grey'>，1 项没有数据</font>" "红、黄、缺数都写；crash-free 越低越差，不说「偏高」"
h_assert_contains "$A" "crash-free 会话 <font color='orange'>**99.30%**</font><font color='grey'>　低于 99.5% 偏低，低于 99.0% 亮红</font>" "crash-free 的方向"
h_assert_contains "$A" "没有数据：冻结（样本不足）" "缺哪项、为什么"
h_assert_contains "$A" "最新版 9.1.1 · 2 设备" "判定版本不是最新版：最新版另起一行"
jq -c '.perf={state:"stale"} | .perfw["7"]={}' "$T/keep" > "$T/m-and-9.1.0.json"; E="$(elems "$(hj)")"
h_assert_eq "grey-50" "$(bg "$E" 1)" "性能停更、其余正常 = 灰底"
h_assert_contains "$(txt "$E" 1)" "7 项里 4 项没有数据，其余正常" "⛔ 不说「都正常」"
h_assert_contains "$(pan "$E" 2)" "| 没有数据 | " "格子里只写短词，停更的原因在结论里"
jq -c '.perf.start_samples="3" | .perf.p95="2600" | .perf.slow_all="12"' "$T/keep" > "$T/m-and-9.1.0.json"; E="$(elems "$(hj)")"
h_assert_eq "grey-50" "$(bg "$E" 1)" "启动只有 3 个样本、2600ms：⛔ 不亮红"
h_assert_contains "$(txt "$E" 1)" "没有数据：启动 P95（只有 3 个启动样本，2600ms 仅供参考）" "数值和样本数照样看得见"
jq -c '.perf.slow_all="12"' "$T/keep" > "$T/m-and-9.1.0.json"; AND_PERF_MAX="2026-12-25 06:59 UTC"; E="$(elems "$(hj)")"
h_assert_eq "grey-50" "$(bg "$E" 1)" "两端一起停更、窗口里还有旧数据：不给蓝底"
h_assert_contains "$(txt "$E" 1)" "7 项都没超线，但性能是旧数据
<font color='grey'>⚠️ 性能数据停更 4 天，截至 12-25</font>" "写明停更几天、截至哪天"
AND_PERF_MAX=""
jq -c '.perf.net_err="" | .perfw["7"].net_err="" | .perfw["1"]={start_samples:"30",p95:"1200",slow_all:"",frozen_all:"0.1",net_err:""} | del(.perfw["30"])' "$T/keep" > "$T/m-and-9.1.0.json"; P="$(pan "$(elems "$(hj)")" 2)"
h_assert_contains "$P" "| 接口错误 | 样本不足 | 样本不足 | 没取到 |" "查到了但样本不够 / 查询没成，两种缺法分开写"
cp "$T/keep" "$T/m-and-9.1.0.json"; AND_V1=9.1.0

echo "── ⑦ 没有判定版本 / 一端全空 / 接口没取到 ──"
IOS_ALERT_VER=""; E="$(elems "$(hj)")"
h_assert_contains "$(txt "$E" 0)" "没有判定版本，只有全部版本的数" "全版本三格照给"
h_assert_contains "$(txt "$E" 2)" "**Android 9.1.0**" "面板只有另一端"
CONSOLE_JSON='{}'; HEALTH_CF_ALL='{"and":{"1":"99.80","7":"","30":"99.83"}}'; E="$(elems "$(hj)")"
h_assert_eq "3" "$(printf '%s' "$E" | jq length)" "iOS 什么都没有：整块不出，只剩 Android、面板、脚注"
h_assert_contains "$(txt "$E" 0)" "**没取到**
<font color='grey'>会话 99.80%</font>" "用户口径没取到：写没取到，⛔ 不写 0"
h_assert_contains "$(elems '[]')" "本轮没取到数据" "两端都没有：说没取到，⛔ 不留一个空标题"

echo "── ⑧ 群消息文字版和卡片同一份数据 ──"
IOS_ALERT_VER=9.1.0
M="$(jq -rn --argjson h "$H" "$(health_card_defs)"' $h | health_plain("脚注")')"
h_assert_contains "$M" "**9.1.0**　🟡 7 项里 1 项偏高" "结论一致"
h_assert_contains "$M" "慢帧 **45.5%**　超 30% 偏高，超 50% 亮红" "超线项一致"
h_assert_absent "$M" "<font" "没有颜色标签残留"

echo "── ⑨ 冻结最差页从全部页面里取，⛔ 不是慢帧最差那一页 ──"
SEL="$(grep -E '^ *fzrow=' "$HL")"
{ for i in $(seq 1 12); do echo "S$i,100,$((90 - i)).0,0.00,10"; done; echo "Deep,55,1.0,6.40,10"; } > "$T/all.csv"
pick() { local allscr="$T/all.csv" fzrow=""; eval "$SEL"; printf '%s' "$fzrow"; }
h_assert_contains "$(h_run pick)" "Deep" "排在慢帧第 13 的页面也选得到"

echo "── ⑩ 只有一端停更：那一端不拿旧数据判灯 ──"
h_assert_eq "1|" "$(h_run perf_lagging "2026-12-25 06:59 UTC")|$(h_run perf_lagging "2026-12-29 06:59 UTC")" "近 3 个完整日一天都没有 = 停更端；正常端不受影响"
h_assert_eq "" "$(h_run perf_lagging "2026-12-27 06:59 UTC")$(h_run perf_lagging "")" "边界：还有 12-26 这一天就照常取；时间戳取不到不猜"
h_assert_contains "$(h_extract "$HL" collect_perf)" '[ -n "$(perf_lagging "$4")" ]' "取数处接上了"
PERF_WIN_START=2026-12-22; q() { case "$1" in (perf-traces*) printf '_app_start,900,700,1200\n';; (perf-screens*) printf 'A,50,20.0,0.10,3\n';; (perf-network*) printf 'u,100,1,2,1,1.0\n';; (*) printf '900,12.0,0.20\n';; esac; }
cp_of() { h_run collect_perf t-9 9.1.0 T_PERF "$1" "$2" | jq -r '"\(.state) \(.p95) \(.slow_all)"'; }
h_assert_eq "ok 1200 12" "$(cp_of "2026-12-29 06:59 UTC" "")" "正常端：取数"
h_assert_eq "stale  " "$(cp_of "2026-12-25 06:59 UTC" 5)" "停更端：不取，状态写停更"
h_assert_eq "stale  " "$(PERF_LCD=""; cp_of "" "")" "表的最新时间取不到：写停更，⛔ 不写「样本不足」"

echo "── ⑪ 冻结亮红的下钻从全部页面里排 ──"
cmp_prev_ver_of() { echo 9.0.0; }
base 12 5000 3000 | jq -c '.perf.frozen_all="1.4"' > "$T/m-and-9.1.0.json"; base 12 5000 3000 | jq -c '.perf.frozen_all="0.9"' > "$T/m-and-9.0.0.json"
AND_PERF_TBL=T IOS_PERF_TBL=T CARD_DRILL_MAX=2; cp "$T/all.csv" "$T/screens-all-and-9.1.0.csv"; sed -n 1,10p "$T/all.csv" > "$T/screens-and-9.1.0.csv"; : > "$T/net-and-9.1.0.csv"
dr() { DRILL_ELEMS='[]' DRILL_N=0 DRILL_MD=""; drill_platform and Android; printf '%s' "$DRILL_ELEMS"; }
DR="$(h_run dr)"
h_assert_contains "$DR" "最差页：Deep 6.40%" "慢帧排第 13 的页面也进得了图"
h_assert_contains "$DR" "近 7 天对比上一版 9.0.0：0.9% → 本版 1.4%" "对比写明看几天（🚨 的退化看 3 天，不能混）"
h_summary "health-card"
