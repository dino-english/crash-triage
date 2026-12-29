#!/usr/bin/env bash
# 台账里成对的尖括号换成 ‹›：台账直接交 markdown 给飞书，`<empty stack>` 会被当标签吞成空格（2026-12-29）
ROOT="${CRASH_REPORT_ROOT:-$(cd "$(dirname "$0")/../.." && pwd)}"
. "$ROOT/bin/test/harness.sh"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
A=aaaa0000111122223333444455556666; N=cccc0000111122223333444455556666
jq -n --arg a "$A" --arg n "$N" '{ios:[{id:$a,title:"<empty stack>",events:5}], android:[{id:$n,title:"x<A|B>",events:1}],
  nonfatal:{ios:[{issue_id:$n,title:"-[X y:]_block_invoke<void (bool, NSError*)>",subtitle:"Hosting<Content<A>> Opt<(Int) -> Void> <A|B>",n:"4",users:"3",latest:"x"}]}}' > "$T/snap.json"
jq -n --arg a "$A" '{ios:{new:[{id:$a,title:"<empty stack>",events:5}]}}' > "$T/diff.json"
jq -n --arg a "$A" '{mapped:{($a):{platform:"iOS",status:"已修未发版",commit:"abc1234",subject:"改 A -> B 的 <init>"}}}' > "$T/fix.json"
echo '{}' > "$T/disp.json"; : > "$T/prev.md"
OUT="$(CRASH_REPORT_ROOT="$ROOT" CRASH_REPORT_ISSUE_STATES="" CRASH_REPORT_ISSUE_WINDOWS="" bash "$ROOT/bin/render-ledger.sh" \
  "$T/snap.json" "$T/fix.json" "$T/prev.md" "$T/diff.json" 2026-12-28 "https://x/r" "" "" "$T/disp.json")"
part() { printf '%s' "$OUT" | awk -v n="$1" 'BEGIN{RS="\x1e"} NR==n'; }
h_assert_contains "$(part 1)" "| ‹empty stack› | FATAL |" "FATAL 表标题"
h_assert_contains "$(part 1)" "| x‹A\|B› | FATAL |" "标题里的竖线转义，不多出一格"
h_assert_contains "$(part 1)" "改 A -> B 的 ‹init›" "备注：成对的换，箭头不动"
h_assert_contains "$(part 3)" "| -[X y:]_block_invoke‹void (bool, NSError*)› | Hosting‹Content‹A›› Opt‹(Int) -> Void› ‹A\|B› |" "非致命表的位置和异常：嵌套、里面有箭头或竖线的也换"
h_assert_contains "$(part 2)" "‹empty stack›（5 事件） · [周报](https://x/r)" "时间线，链接不动"
h_assert_eq "" "$(printf '%s' "$OUT" | grep -oE '<[^<>|]*>' || true)" "三段都没有剩下的"

# 备注列的 note 由 issue-pages.py 在投递时补上，不经过上面那段
note_cell() { CRASH_REPORT_STATE_DIR="$T" python3 -B -c 'import importlib.util,sys; s=importlib.util.spec_from_file_location("p",sys.argv[1]); m=importlib.util.module_from_spec(s); s.loader.exec_module(m); print(m.note_cell({"n":2,"date":"2026-12-28","body":sys.argv[2]}))' "$ROOT/bin/issue-pages.py" "$1"; }
h_assert_eq "📝 2 条 note，最新 12-28：‹init› 里 A -> B，Foo‹(Int) -> Void› ‹a\\|b›" "$(note_cell '<init> 里 A -> B，Foo<(Int) -> Void> <a|b>')" "备注列的 note 也换"
h_assert_absent "$(note_cell "$(printf 'x%.0s' {1..57})<init>")" "<" "先换再截断，⛔ 不留半个尖括号"
h_summary "ledger-angle"
