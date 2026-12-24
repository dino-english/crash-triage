#!/usr/bin/env bash
# 生命周期基准不得被空对象覆盖（F83）：渲染器算不出来时输出空，落盘闸门要求保留期内的旧条目一条不少。
#
# 起因（2026-12-24）：第 ④ 段 jq 失败时回落成 '{}'，闸门只判「是不是 object」，于是基准里一条坏数据
# 就能把全部历史清空，且 rc=0、无任何报错（生产 12-21 基准副本复现：78 条 → 0 条）。
# 样本形状照生产 issue-seen.json：{"<32位id>":{"first","last"}}；坏条目是构造的（值写成日期字符串，即旧结构）。
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck disable=SC1091
. "$ROOT/bin/test/harness.sh"

T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
A=aaaa0000111122223333444455556666   # 本轮还在
B=bbbb0000111122223333444455556666   # 上一轮在、本轮不在，保留期内
C=cccc0000111122223333444455556666   # 超期，应清理
CUT=2026-09-29
jq -n --arg a "$A" '{ios:[], android:[{id:$a,title:"ta",events:1}]}' > "$T/snap.json"
echo '{"mapped":{}}' > "$T/fix.json"; echo '{}' > "$T/diff.json"; echo '{}' > "$T/disp.json"
jq -n --arg a "$A" --arg b "$B" --arg c "$C" '{($a):{first:"2026-10-05",last:"2026-12-21"},
  ($b):{first:"2026-08-19",last:"2026-12-21"}, ($c):{first:"2026-08-19",last:"2026-09-21"}}' > "$T/seen.json"
jq --arg b "$B" '.[$b] = "2026-12-21"' "$T/seen.json" > "$T/seen-bad.json"   # 一条坏条目，文件仍是合法 JSON
printf '{"aaaa' > "$T/seen-broken.json"                                     # 写到一半的文件

# 整脚本跑，第 ④ 段写进 $T/next.json；退出码回传
render() { # $1=基准文件
  local rc=0
  CRASH_REPORT_ROOT="$ROOT" CRASH_REPORT_ISSUE_STATES="" bash "$ROOT/bin/render-ledger.sh" \
    "$T/snap.json" "$T/fix.json" "" "$T/diff.json" 2026-12-28 "__REPORT_URL__" "$1" "$CUT" "$T/disp.json" \
    > "$T/out" 2>"$T/err" || rc=$?
  awk 'BEGIN{RS="\x1e"} NR==4' "$T/out" > "$T/next.json"
  return $rc
}
h_load "$ROOT/bin/crash-weekly.sh" seen_next_ok || { h_summary; exit 1; }
gate() { if seen_next_ok "$1" "$2" "$CUT" 2>/dev/null; then echo 落盘; else echo 保持上一轮; fi; }

echo "── 正常路径 ──"
render "$T/seen.json"; h_assert_eq "0" "$?" "正常基准跑通"
h_assert_eq "2026-10-05 2026-12-28" "$(jq -r --arg a "$A" '.[$a] | "\(.first) \(.last)"' "$T/next.json")" "本轮条目 first 不变、last 刷新"
h_assert_eq "false" "$(jq --arg c "$C" 'has($c)' "$T/next.json")" "超期条目被清理"
h_assert_eq "落盘" "$(gate "$T/next.json" "$T/seen.json")" "正常基准（含清理超期条目）放行"
echo '{}' > "$T/empty.json"; render "$T/empty.json"
h_assert_eq "落盘" "$(gate "$T/next.json" "$T/empty.json")" "首次建立基准放行"

echo "── ⛔ 算不出来时不得清空历史 ──"
render "$T/seen-bad.json"; h_assert_eq "0" "$?" "坏条目不影响台账渲染"
h_assert_eq "0" "$(wc -c < "$T/next.json" | tr -d ' ')" "⛔ 第 ④ 段输出空，不是 '{}'"
h_assert_contains "$(cat "$T/err")" '生命周期基准计算失败' "失败写进 stderr"
h_assert_eq "保持上一轮" "$(gate "$T/next.json" "$T/seen-bad.json")" "端到端：坏条目不落盘"
if render "$T/seen-broken.json"; then rc=0; else rc=1; fi
h_assert_eq "1" "$rc" "⛔ 基准文件解析不了 → 中止，不当作空基准"

echo "── ⛔ 闸门单独挡得住 ──"
h_assert_eq "保持上一轮" "$(gate "$T/empty.json" "$T/seen.json")" "'{}' 不得覆盖有历史的基准"
jq --arg b "$B" 'del(.[$b])' "$T/seen.json" > "$T/less.json"
h_assert_eq "保持上一轮" "$(gate "$T/less.json" "$T/seen.json")" "少一条保留期内的旧条目也不落盘"
h_assert_eq "保持上一轮" "$(gate "$T/seen.json" "$T/seen-broken.json")" "现有基准读不出来时不覆盖"

h_summary
