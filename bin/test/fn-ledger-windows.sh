#!/usr/bin/env bash
# 台账现状表的三个时间窗次数列（change crash-card-firebase-windows）。整脚本跑：列名与窗口文件的读取都在脚本顶层。
# 重点：没取到⛔ 不写 0；列数与列序不变（下一轮靠列序沿用首次纳入 / 处置状态 / 备注）；列名带截止时刻。
ROOT="${CRASH_REPORT_ROOT:-$(cd "$(dirname "$0")/../.." && pwd)}"
. "$ROOT/bin/test/harness.sh"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
A=aaaa0000111122223333444455556666; B=bbbb0000111122223333444455556666; N=cccc0000111122223333444455556666; M=dddd0000111122223333444455556666
jq -n --arg a "$A" --arg b "$B" --arg n "$N" --arg m "$M" '{ios:[], android:[{id:$a,title:"ta",events:5}], anr:{android:[{id:$b,title:"tb",events:2}]},
  nonfatal:{ios:[{issue_id:$n,title:"tn",subtitle:"sn",n:"40",users:"30",latest:"x"},{issue_id:$m,title:"tm",subtitle:"sm",n:"8",users:"7",latest:"x"}]}}' > "$T/snap.json"
echo '{"mapped":{}}' > "$T/fix.json"; echo '{}' > "$T/diff.json"; echo '{}' > "$T/disp.json"; : > "$T/prev.md"
jq -n --arg a "$A" --arg n "$N" '{asof:"12-28 05:31", brief:{($a):"3 / 5 / 9", ($n):"0 / 40 / 41"}}' > "$T/win.json"
run() { # $1=窗口文件（可空）
  CRASH_REPORT_ROOT="$ROOT" CRASH_REPORT_ISSUE_STATES="" CRASH_REPORT_ISSUE_WINDOWS="$1" bash "$ROOT/bin/render-ledger.sh" \
    "$T/snap.json" "$T/fix.json" "$T/prev.md" "$T/diff.json" 2026-12-28 "" "" "" "$T/disp.json"; }
part() { printf '%s' "$OUT" | awk -v n="$1" 'BEGIN{RS="\x1e"} NR==n'; }
cell() { part "$1" | awk -F' [|] ' -v k="$2" -v c="$3" 'index($0, k) { print $c; exit }'; }   # $1=第几段 $2=短 id $3=第几列

echo "── ① 有窗口数据 ──"
RC=0; OUT="$(run "$T/win.json")" || RC=$?
h_assert_eq 0 "$RC" "整脚本跑通"
h_assert_eq "| 平台 | Issue ID | 标题 | 类型 | 首次纳入 | 处置状态 | 本次状态 | 次数 24时/7天/30天（截至 12-28 05:31） | 备注 |" "$(part 1 | head -1)" "FATAL / ANR 表：列数列序不变，列名带截止时刻"
h_assert_eq "3 / 5 / 9" "$(cell 1 aaaa0000 8)" "FATAL 行给三个窗口"
h_assert_eq "— / 2 / —" "$(cell 1 bbbb0000 8)" "ANR 行没取到：7 天用快照里的，另两个写「—」，⛔ 不是 0"
h_assert_contains "$(part 3 | head -1)" "| 异常 | 次数 24时/7天/30天（截至 12-28 05:31） | 影响安装（7天） |" "NON_FATAL 表同一列名"
h_assert_eq "0 / 40 / 41|30" "$(cell 3 cccc0000 5)|$(cell 3 cccc0000 6)" "NON_FATAL 行：真的 0 次照写 0；影响安装不变"
h_assert_eq "— / 8 / —" "$(cell 3 dddd0000 5)" "NON_FATAL 没取到同样处理"

echo "── ② 下一轮沿用：新列名的上一版表格照样按列序解析 ──"
part 1 | sed 's/| 未修 |/| 已修未发版 |/; s/| 2026-12-28 |/| 2026-10-01 |/' > "$T/prev.md"
OUT="$(run "$T/win.json")"
h_assert_eq "2026-10-01|已修未发版" "$(cell 1 aaaa0000 5)|$(cell 1 aaaa0000 6)" "首次纳入与处置状态沿用上一轮"
: > "$T/prev.md"

echo "── ③ 窗口文件没有 / 是坏的：照样出表 ──"
echo '坏的' > "$T/bad.json"
for f in "" "$T/nope.json" "$T/bad.json"; do
  RC=0; OUT="$(run "$f")" || RC=$?
  h_assert_eq "0|— / 5 / —" "$RC|$(cell 1 aaaa0000 8)" "窗口文件「${f##*/}」：不中断，7 天照写"
  h_assert_contains "$(part 1 | head -1)" "| 次数 24时/7天/30天 |" "……列名不带截止时刻"
done
h_summary "ledger-windows"
