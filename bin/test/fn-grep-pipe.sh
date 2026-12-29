#!/usr/bin/env bash
# 管道后一段提前退出（grep -q / head / awk … exit），前面还没写完就被断管，pipefail 下整条算失败（F86）。
# 2026-12-29 机器忙时实测：日报 100 次错 2～4 次（漏掉最新版、换上旧版的性能数据），周报整份中止过一次。
ROOT="${CRASH_REPORT_ROOT:-$(cd "$(dirname "$0")/../.." && pwd)}"
. "$ROOT/bin/test/harness.sh"
. "$ROOT/bin/lib/core/version.sh"
# 清单长过管道缓冲（64 KB）、要找的在第一行：旧写法必错，不靠碰运气
LONG="$(printf '2.4.0\n2.3.0\n'; awk 'BEGIN{for(i=0;i<20000;i++) print "0.0." i}')"
h_assert_eq "2.4.0 2.3.0" "$(h_run pick_versions_perf "$(printf '2.4.0\n2.3.0\n2.2.0\n')" "$LONG" 2 2 | tr '\n' ' ')" "最新版在清单里就要选中"
h_assert_eq "" "$(grep -rnE '\| *grep +-[a-zA-Z]*q' "$ROOT/bin" --include='*.sh' | grep -v "^$ROOT/bin/test/" | grep -vE ':[0-9]+: *#' || true)" "没有别处这样写（改成 grep -q … <<< \"\$x\"）"
h_load "$ROOT/bin/crash-weekly.sh" adopt_reason
ADOPT_REASONS="$(printf 'ios\t2.4.0\t当日主力\n'; awk 'BEGIN{for(i=0;i<20000;i++) print "ios\t0.0." i "\t窗口主力"}')"
h_run adopt_reason ios 2.4.0 > /dev/null
h_assert_eq "0" "$H_ERR_HIT" "入选理由在第一行、后面还有很多行：不踩 ERR trap（踩了整份周报中止）"
# 没开 set -e 的脚本断管不影响结果；行尾有 `|| true` 的已经读到要的内容
h_assert_eq "" "$(grep -rnE '\| *(head( |$)|awk .*[;{ ]exit)' "$ROOT/bin" --include='*.sh' \
  | grep -vE "^$ROOT/bin/(test/|(alert|install|update|check-scripts)\.sh:)" | grep -vE ':[0-9]+: *#|\|\| true' || true)" "head / awk … exit 没有兜底的写法（改成 sed -n 1p，或 awk … <<< \"\$x\"）"
h_summary "grep-pipe"
