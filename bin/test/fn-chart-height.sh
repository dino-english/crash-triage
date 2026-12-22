#!/usr/bin/env bash
# 日报下钻图高度：按柱数给固定 px，⛔ 不用 height:"auto"。
# auto 按宽高比算高，手机默认 1:1，3 根柱子撑满一个正方形（2026-12-22 日报 Android 慢帧下钻图）。
# 从 crash-daily.sh 抽 _chart 原文测；周报的两张图在 fn-week-card.sh ⑤。
set -uo pipefail
SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SELF_DIR/../.." && pwd)"
# shellcheck disable=SC1091
. "$SELF_DIR/harness.sh"

echo "── crash-daily.sh _chart：高度随柱数 ──"
h_load "$ROOT/bin/crash-daily.sh" _chart || { h_summary; exit 1; }

# 样本取自 2026-12-22 08:30 生产日报卡片（Android 2.3.0 慢帧 → 最差页面）
V3='[{"k":"PermissionRequestActivit · 34 次","v":97.8},{"k":"DinoClassLessonEntryActi · 1499 次","v":94.7},{"k":"GuardedProxyBillingActiv · 401 次","v":80.8}]'
V8="$(jq -c '[range(8) | {k:("Android \(. + 7) · 100 次"), v:(1000 + . * 300)}]' <<< 'null')"

OUT="$(h_run _chart "$V3" 50 "红线 50%")"
h_assert_eq "168px" "$(printf '%s' "$OUT" | jq -r '.height')" "3 根柱子 → 168px"
h_assert_eq "50" "$(printf '%s' "$OUT" | jq -r '.chart_spec.markLine[0].x')" "红线照旧"
OUT="$(h_run _chart "$V8" 3000 "红线 3000ms")"
h_assert_eq "328px" "$(printf '%s' "$OUT" | jq -r '.height')" "8 根柱子（启动下钻上限）→ 328px"
h_assert_eq "" "$(printf '%s' "$OUT" | jq -r '.aspect_ratio // empty')" "不设 aspect_ratio（固定高度时它失效）"

echo "── 双向：高度改回 auto，夹具必须变红 ──"
BAD="$(mktemp)"; trap 'rm -f "$BAD"' EXIT
# shellcheck disable=SC2016  # 单引号里的 $vals 是 sed 要匹配的 jq 原文，不是 shell 变量
sed 's/height:((($vals | length) \* 32 + 72 | tostring) + "px")/height:"auto"/' "$ROOT/bin/crash-daily.sh" > "$BAD"
if cmp -s "$BAD" "$ROOT/bin/crash-daily.sh"; then
  H_FAIL=$((H_FAIL+1)); echo "  ❌ 变异没生效（_chart 的高度写法变了），双向测试是空的——同步本段 sed"
else
  unset -f _chart; h_load "$BAD" _chart || { h_summary; exit 1; }
  if [ "$(h_run _chart "$V3" 50 "红线 50%" | jq -r '.height')" = "168px" ]; then
    H_FAIL=$((H_FAIL+1)); echo "  ❌ auto 写法居然给出 168px——夹具拦不住"
  else H_PASS=$((H_PASS+1)); echo "  ✅ auto 写法在这里失败——夹具拦得住"; fi
fi

h_summary
