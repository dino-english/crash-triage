#!/usr/bin/env bash
# 卡片大小：飞书卡片请求体上限 30 KB（超了报 230025），send_card 发压缩 JSON，超预算省略折叠面板。
# 从 deliver.sh 抽 send_card 原文测，lk / fail / strip_unfilled_links 用桩。
# 桩用的全局变量只经抽出来的 send_card 读取，ShellCheck 看不见，SC2034 是误报：
# shellcheck disable=SC2034
set -uo pipefail
SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SELF_DIR/../.." && pwd)"
# shellcheck disable=SC1091
. "$SELF_DIR/harness.sh"

echo "── deliver.sh send_card：压缩 + 超预算降级 ──"
h_load "$ROOT/bin/deliver.sh" send_card || { h_summary; exit 1; }
h_load "$ROOT/bin/lib/card.sh" card_req_bytes card_fits || { h_summary; exit 1; }

T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
DRY_RUN=0; CHAT_ID="oc_test"; LARK_AS=bot; RUN_ID="test-run"; LK=(lark-cli)
strip_unfilled_links() { :; }
# 桩：把 --content 的值写进文件；fail 只记录并 exit（与生产一致，不触发 ERR trap）
lk() {
  : > "$T/lk-called"
  while [ $# -gt 0 ]; do
    if [ "$1" = "--content" ]; then printf '%s' "$2" > "$T/content"; fi
    shift
  done
}
fail() { echo "$1" > "$T/fail-msg"; exit 1; }  # 生产的 fail 也是 exit 1

# 真实形状的卡片样本（带缩进）；$1=折叠面板里文本重复次数
mkcard() {
  local long; long="$(awk -v n="$1" 'BEGIN{for(i=0;i<n;i++) printf "明细行 iPhone15,2 崩溃 abc123 "}')"
  jq -n --arg long "$long" '{schema:"2.0",header:{title:{tag:"plain_text",content:"日报"}},
    body:{elements:[{tag:"markdown",content:"摘要"},
      {tag:"collapsible_panel",expanded:false,header:{title:{tag:"markdown",content:"明细"}},
       elements:[{tag:"markdown",content:$long}]}]}}' > "$2"
}
reset() { rm -f "$T/content" "$T/lk-called" "$T/fail-msg"; }
esize() { jq -Rs . < "$T/content" | wc -c | tr -d ' '; }
run() { h_run send_card "$1" > "$T/out" 2>&1 || true; }  # 输出在 $T/out

echo "① 小卡片：发压缩 JSON，不降级"
reset; mkcard 3 "$T/small.json"
CRASH_REPORT_CARD_MAX_BYTES=29000 run "$T/small.json"
h_assert_eq "$(jq -c . "$T/small.json")" "$(cat "$T/content")" "content == jq -c 结果"
if [ "$(wc -l < "$T/content" | tr -d ' ')" = 0 ]; then H_PASS=$((H_PASS+1)); echo "  ✅ content 无换行"
else H_FAIL=$((H_FAIL+1)); echo "  ❌ content 含换行"; fi
h_assert_contains "$(cat "$T/content")" 'collapsible_panel' "未降级"
h_assert_contains "$(cat "$T/out")" '卡片大小：' "打印卡片大小行"

echo "② 超预算且有折叠面板：省略面板"
reset; mkcard 200 "$T/big.json"
CRASH_REPORT_CARD_MAX_BYTES=3000 run "$T/big.json"
h_assert_absent "$(cat "$T/content")" 'collapsible_panel' "content 里没有折叠面板"
h_assert_contains "$(cat "$T/content")" '已省略' "含省略提示"
if [ "$(esize)" -le 3000 ]; then H_PASS=$((H_PASS+1)); echo "  ✅ 转义后大小 $(esize) ≤ 3000"
else H_FAIL=$((H_FAIL+1)); echo "  ❌ 转义后大小 $(esize) > 3000"; fi
h_assert_contains "$(cat "$T/out")" '已省略折叠面板明细' "打印降级提示"

echo "③ 降级后仍超：fail，不调 lk"
reset
CRASH_REPORT_CARD_MAX_BYTES=100 run "$T/big.json"
if [ -e "$T/fail-msg" ]; then H_PASS=$((H_PASS+1)); echo "  ✅ fail 被调用：$(cat "$T/fail-msg")"
else H_FAIL=$((H_FAIL+1)); echo "  ❌ fail 未被调用"; fi
if [ ! -e "$T/lk-called" ]; then H_PASS=$((H_PASS+1)); echo "  ✅ lk 未被调用"
else H_FAIL=$((H_FAIL+1)); echo "  ❌ lk 被调用了"; fi

echo "④ 双向：预算很大时同一张大卡片不降级"
reset
CRASH_REPORT_CARD_MAX_BYTES=1000000 run "$T/big.json"
h_assert_contains "$(cat "$T/content")" 'collapsible_panel' "大预算下面板保留"
h_assert_eq "$(jq -c . "$T/big.json")" "$(cat "$T/content")" "内容仍是 jq -c 原样"

echo "── card_fits：组卡时判断装不装得下，留 500 字节 ──"
_c() { jq -cn --argjson n "$1" '{t:("a" * $n)}'; }   # 请求体 = n + 15 字节
h_assert_eq "1000" "$(card_req_bytes "$(_c 985)")" "样本大小算准"
CRASH_REPORT_CARD_MAX_BYTES=1500
h_assert_rc 0 card_fits "$(_c 985)"
h_assert_rc 1 card_fits "$(_c 986)"
h_assert_rc 0 card_fits "$(_c 985 | jq .)"

h_summary
