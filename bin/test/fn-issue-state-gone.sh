#!/usr/bin/env bash
# fetch-issue-states.py：HTTP 404（已过 Crashlytics 保留期）不重试、不算失败、下一轮跳过（失效模式 F76）。
# 跑的是真的 bin/fetch-issue-states.py，MCP server 换成 bin/test/fake-mcp-server.py（零网络、零 Firebase 调用）。
#
# 夹具事实层 4 条：
#   aaaaaaaa…  OPEN，接口照常回 OPEN
#   bbbbbbbb…  缓存 CLOSED，接口 404（过期）→ ⛔ state 保留 CLOSED，记 state_gone
#   cccccccc…  缓存 OPEN，接口 404 → 同上，⛔ 不能变成 CLOSED（未知不当 CLOSED）
#   dddddddd…  接口 503 三轮都失败 → 算失败、日志带回包原文
set -uo pipefail
SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SELF_DIR/../.." && pwd)"
# shellcheck disable=SC1091
. "$SELF_DIR/harness.sh"

T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
mkdir -p "$T/issues"
A=aaaaaaaa000000000000000000000000; B=bbbbbbbb000000000000000000000000
C=cccccccc000000000000000000000000; D=dddddddd000000000000000000000000
mk() { printf '{"id":"%s","platform":"android","state":"%s","latest_event":"%s"}\n' "$1" "$2" "$3" > "$T/issues/$1.json"; }
mk "$A" OPEN   "2026-11-20 01:00 UTC"
mk "$B" CLOSED "2026-08-17 13:06 UTC"
mk "$C" OPEN   "2026-08-26 09:53 UTC"
mk "$D" OPEN   "2026-10-01 00:00 UTC"
export FAKE_ISSUES="{\"$B\":\"404\",\"$C\":\"404\",\"$D\":\"ERR\"}" FAKE_CALLS_LOG="$T/calls" FETCH_ISSUE_STATE_DELAYS="0,0,0"
MCP_CMD=(python3 "$ROOT/bin/test/fake-mcp-server.py")
run() { python3 "$ROOT/bin/fetch-issue-states.py" "$T" "$@" "${MCP_CMD[@]}" 2> "$T/err"; }
calls() { local n; n="$(grep -c "get_issue $1" "$T/calls" 2>/dev/null)" || true; printf '%s' "${n:-0}"; }

echo "── ① 第一轮：404 不重试、不算失败；其余失败带回包原文 ──"
run; rc=$?
h_assert_eq "0" "$rc" "退出码 0"
h_assert_contains "$(cat "$T/err")" "issue 状态同步：1 条（OPEN 1） · 已过保留期 2 条" "汇总行单列「已过保留期 2 条」"
h_assert_contains "$(cat "$T/err")" "⚠️ 失败 1 条（dddddddd）" "⛔ 只有 503 那条算失败"
h_assert_absent "$(cat "$T/err")" "bbbbbbbb）" "404 的不进失败名单"
h_assert_contains "$(cat "$T/err")" "dddddddd 取不到 state，回包：" "失败条目把回包原文写进日志"
h_assert_contains "$(cat "$T/err")" "HTTP Error: 503" "回包原文里有真实错误"
h_assert_eq "1	1	3" "$(calls "$B")	$(calls "$C")	$(calls "$D")" "⛔ 404 只调 1 次（不退避重试）；503 照常重试 3 次"
h_assert_eq "CLOSED	OPEN" "$(jq -r .state "$T/issues/$B.json")	$(jq -r .state "$T/issues/$C.json")" "⛔ 404 的 state 保留原值（OPEN 不被改成 CLOSED）"
h_assert_eq "2026-08-26 09:53 UTC" "$(jq -r .state_gone.latest_event "$T/issues/$C.json")" "state_gone 记下当时的 latest_event"
h_assert_eq "OPEN" "$(jq -r .state "$T/issues/$A.json")" "正常条目照常写 state"
h_assert_eq "null" "$(jq -r .state_gone "$T/issues/$A.json")" "正常条目不带 state_gone"

echo "── ② 第二轮：已过保留期的不再调用 ──"
: > "$T/calls"
run
h_assert_eq "0	0	1" "$(calls "$B")	$(calls "$C")	$(calls "$A")" "⛔ 已标记且没有新事件 → 不调用；正常条目照查"
h_assert_contains "$(cat "$T/err")" "已过保留期 2 条" "跳过的照样计入「已过保留期」"

echo "── ③ 过期 issue 又有新事件（L2 更新了 latest_event）：重新查，查到就清掉标记 ──"
jq '.latest_event = "2026-11-28 10:00 UTC"' "$T/issues/$C.json" > "$T/x" && mv "$T/x" "$T/issues/$C.json"
export FAKE_ISSUES="{\"$B\":\"404\",\"$C\":\"OPEN\",\"$D\":\"ERR\"}"
: > "$T/calls"
run
h_assert_eq "1	0" "$(calls "$C")	$(calls "$B")" "latest_event 变了 → 重新查；没变的照旧跳过"
h_assert_eq "OPEN	null" "$(jq -r '[.state, (.state_gone|tostring)] | @tsv' "$T/issues/$C.json")" "查到 state 后清掉 state_gone"

echo "── ④ 补查（--extra-ids）的 404：计入已过保留期，不建事实层文件 ──"
E=eeeeeeee000000000000000000000000
printf 'android\t%s\n' "$E" > "$T/extra"
export FAKE_ISSUES="{\"$B\":\"404\",\"$D\":\"ERR\",\"$E\":\"404\"}"
: > "$T/calls"
run --extra-ids "$T/extra" --emit-map "$T/map"
h_assert_eq "1" "$(calls "$E")" "补查的 404 也只调 1 次"
h_assert_eq "absent" "$([ -e "$T/issues/$E.json" ] && echo present || echo absent)" "⛔ 不给补查 id 建事实层文件"
h_assert_eq "false" "$(jq --arg e "$E" 'has($e)' "$T/map")" "emit-map 里没有它（取不到就不给值，调用方沿用缓存）"
h_assert_absent "$(cat "$T/err")" "eeeeeeee）" "补查的 404 不进失败名单"

h_summary
