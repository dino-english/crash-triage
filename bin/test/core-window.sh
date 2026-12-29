#!/usr/bin/env bash
# window.sh 的断言（change crash-card-firebase-windows）。
# 行的形态照 crash-issue-windows.sql 经 `bq --format=json` 的真实输出（数字都是字符串，daily 是字符串数组），数值现编。

_W_A=aaaa0000111122223333444455556666; _W_B=bbbb0000111122223333444455556666
_W_C=cccc0000111122223333444455556666; _W_D=dddd0000111122223333444455556666
_W_ITEMS="[{\"plat\":\"android\",\"id\":\"$_W_A\"},{\"plat\":\"ios\",\"id\":\"$_W_B\"},{\"plat\":\"ios\",\"id\":\"$_W_C\"},{\"plat\":\"android\",\"id\":\"$_W_D\"}]"
_W_ROWS="[
 {\"issue_id\":\"$_W_A\",\"until_ms\":\"1798504200000\",\"n24\":\"10\",\"u24\":\"4\",\"n7\":\"14\",\"u7\":\"5\",\"n30\":\"15\",\"u30\":\"6\",\"daily\":[\"0\",\"0\",\"0\",\"1\",\"1\",\"2\",\"10\"],\"fw\":\"1\",
  \"top\":[{\"k\":\"fg\",\"v\":\"FOREGROUND\",\"n\":\"10\"},{\"k\":\"model\",\"v\":\"M1\",\"n\":\"4\"},{\"k\":\"os\",\"v\":\"13\",\"n\":\"10\"},{\"k\":\"screen\",\"v\":\"HomePage\",\"n\":\"3\"}]},
 {\"issue_id\":\"$_W_B\",\"until_ms\":\"1798504200000\",\"n24\":\"0\",\"u24\":\"0\",\"n7\":\"3\",\"u7\":\"1\",\"n30\":\"3\",\"u30\":\"1\",\"daily\":[\"1\",\"1\",\"1\",\"1\",\"1\",\"1\",\"1\"],\"fw\":\"7\",
  \"top\":[{\"k\":\"model\",\"v\":\"iPad9,9\",\"n\":\"3\"},{\"k\":\"os\",\"v\":\"17\",\"n\":\"3\"}]},
 {\"issue_id\":\"$_W_C\",\"until_ms\":\"1798504200000\",\"n24\":\"0\",\"u24\":\"0\",\"n7\":\"1\",\"u7\":\"1\",\"n30\":\"1\",\"u30\":\"1\",\"daily\":[\"0\",\"0\",\"0\",\"0\",\"1\",\"0\",\"0\"],\"fw\":null,\"top\":[]}]"
_W_CON="{\"users\":{},\"signals\":{\"$_W_A\":[{\"signal\":\"SIGNAL_REGRESSED\",\"description\":\"This issue was closed on Sep 14, 2026 but regressed on Oct 29, 2026 in version 1.9.0 (100)\"},{\"signal\":\"SIGNAL_EARLY\"}],\"$_W_B\":[{\"signal\":\"SIGNAL_REGRESSED\",\"description\":\"wording changed\"},{\"signal\":\"SIGNAL_NEWKIND\"}]}}"
_w_out="$(issue_win_attach "$_W_ITEMS" "$_W_ROWS" "$_W_CON" "https://ios/" "https://and/")"
_w() { printf '%s' "$_w_out" | jq -r --arg i "$1" ".[] | select(.id == \$i) | $2"; }

assert_eq "10 / 14 / 15" "$(_w $_W_A .win.brief)" "三个窗口的次数"
assert_eq "24 小时 10 次 4 台 · 7 天 14 次 5 台 · 30 天 15 次 6 台" "$(_w $_W_A .win.text)" "文字版：次数与台数"
# 链接的起止要和次数同一段：止点 − 24 小时 / 7 天 / 30 天（毫秒）
assert_eq "https://and/${_W_A}?&time=1798417800000:1798504200000" "$(_w $_W_A '.win.cols[0].url')" "24 小时链接的起止"
assert_eq "https://and/${_W_A}?&time=1795912200000:1798504200000" "$(_w $_W_A '.win.cols[2].url')" "30 天链接的起止"
assert_eq "https://ios/${_W_B}?&time=1797899400000:1798504200000" "$(_w $_W_B '.win.cols[1].url')" "iOS 用 iOS 的链接前缀"
assert_eq "近 7 天每日 ▁▁▁▁▁▂█|0·0·0·1·1·2·10" "$(_w $_W_A '"\(.win.trend)|\(.win.daily)"')" "走势：最小到最大分 8 档"
assert_eq "近 7 天每日 ▄▄▄▄▄▄▄" "$(_w $_W_B .win.trend)" "每天一样多 → 一条平线，不是满格"
# 集中度：40% 点名（含边界），30% 写分散
assert_eq "🎯 24 小时集中在：Android 13 **100%** · 页面分散 · M1 **40%** · 前台 **100%**" "$(_w $_W_A .win.focus)" "集中度：40% 点名、30% 写分散"
assert_eq "🎯 7 天内只有 1 台设备：iPad9,9 · iOS 17" "$(_w $_W_B .win.focus)" "只有 1 台设备：只列是什么，不写百分比"
assert_eq "" "$(_w $_W_C .win.focus)" "不到 3 次：不出集中度"
# Firebase 标记
assert_eq "🔁 Firebase 信号：09-14 关闭，10-29 在 1.9.0 重现 · 多数崩在启动 5 秒内" "$(_w $_W_A .win.signal)" "标记：关闭后重现带日期与版本"
assert_eq "🔁 Firebase 信号：关闭后重现 · NEWKIND" "$(_w $_W_B .win.signal)" "说明文字改了格式 / 出现没见过的标记：退回能认的部分，不报错"
assert_eq "" "$(_w $_W_C .win.signal)" "没有标记：空"
# ⛔ 没有行 = 没取到，不得变成 0
assert_eq "null" "$(_w $_W_D '.win | tostring')" "没有窗口行的 issue 不补 .win"
assert_eq "—" "$(printf '%s' "$_w_out" | jq -r --arg i "$_W_D" "$(issue_card_defs)"'.[] | select(.id == $i) | winbrief')" "没取到显示「—」，⛔ 不是 0"
assert_eq "0" "$(printf '%s' "$_w_out" | jq -r --arg i "$_W_D" "$(issue_card_defs)"'.[] | select(.id == $i) | winlines | length')" "没取到时没有文字行"

# 卡片组件：三列、次数可点、走势等在下、按钮在最后；没有前缀时不出空链接
_w_blk="$(printf '%s' "$_w_out" | jq -c --arg i "$_W_A" "$(issue_card_defs)"'.[] | select(.id == $i) | ublock("标题"; "\n👤 某人"; "https://stack")')"
assert_eq "markdown column_set markdown button" "$(printf '%s' "$_w_blk" | jq -r '[.columns[0].elements[].tag] | join(" ")')" "🚨 条目：标题 → 三窗 → 走势等 → 堆栈按钮"
assert_eq "[**10 次**](https://and/${_W_A}?&time=1798417800000:1798504200000)" "$(printf '%s' "$_w_blk" | jq -r '.columns[0].elements[1].columns[0].elements[0].content | split("\n")[1]')" "次数可点"
assert_eq "👤 某人" "$(printf '%s' "$_w_blk" | jq -r '.columns[0].elements[2].content | split("\n")[-1]')" "负责人在走势之后"
assert_eq "**10 次**" "$(issue_win_attach "$_W_ITEMS" "$_W_ROWS" '{}' "" "" | jq -r "$(issue_card_defs)"'.[0] | winrow.columns[0].elements[0].content | split("\n")[1]')" "没有链接前缀：只写次数，不出空链接"

assert_eq "🎯 7 天集中在：iOS 18 **100%** · Hosting‹Content‹A›› **100%**" \
  "$(issue_win_attach '[{"plat":"ios","id":"x"}]' '[{"issue_id":"x","until_ms":"1798504200000","n24":"0","u24":"0","n7":"5","u7":"3","n30":"5","u30":"3","daily":[],"fw":"7","top":[{"k":"os","v":"18","n":"5"},{"k":"screen","v":"Hosting<Content<A>>","n":"5"}]}]' '{}' "" "" | jq -r '.[0].win.focus')" \
  "页面名里的尖括号换成 ‹›（原样进卡片会被当标签吞掉）"
assert_eq "用户　**99.95%** · 会话　99.98%" "$(allver_cf_md 99.95 99.98 " · ")" "全版本 crash-free 一行式"
assert_eq "用户　— 本轮没取到 · 会话　99.98%" "$(allver_cf_md "" 99.98 " · ")" "用户口径没取到要写明，不留空"
assert_eq "全版本 crash-free（近 7 天）：iOS 用户　**99.95%** · 会话　99.98%；Android 用户　— 本轮没取到 · 会话　99.88%。用户口径 = Firebase 看板顶部那个数" \
  "$(allver_cf_line 7 99.95 99.98 "" 99.88)" "两份报告共用的一行式，两端不串"
