#!/usr/bin/env bash
# 周报性能段的一行（crash-weekly.sh perf_row）：慢帧最差页、冻结最差页各取各的（F87）。
# perf_row 嵌在 if 块里，h_load 认不出，按缩进抽原文；bqq / q_render 用桩。
# 桩用的全局变量只经抽出来的函数读取，ShellCheck 看不见，SC2034 是误报：
# shellcheck disable=SC2034
set -uo pipefail
SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SELF_DIR/../.." && pwd)"
# shellcheck disable=SC1091
. "$SELF_DIR/harness.sh"
W="$ROOT/bin/crash-weekly.sh"
FN="$(sed -n '/^  perf_row() {/,/^  }$/p' "$W")"
[ -n "$FN" ] || { echo "❌ 没抽到 perf_row"; exit 1; }
eval "$FN"; eval "$(grep -E '^PERF_SCREENS_MAX=' "$ROOT/bin/lib/health.sh")"
# shellcheck disable=SC1091
. "$ROOT/bin/lib/csv.sh"

T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
PERF_HISTORY="$T/hist"; WOW_CUT=2026-12-26; DAY=2026-12-30; PERF_WINDOW_MODE=complete_day; PERF_WOW_CROSS=0
PERF_LCD=2026-12-28; PERF_WIN_START=2026-12-22
perf_hist_last_day() { echo ""; }
q_render() { echo "$*"; }
# 慢帧前 12 名冻结都是 0；冻结最差的 Deep 排第 13。按 LIMIT 截断，和真 SQL 一样；超过 100 行要靠 BQ_MAX_ROWS
SCREENS="$(for i in $(seq 1 12); do echo "S$i,100,$((90 - i)).0,0.00,10"; done; echo "Deep,55,1.0,5.79,10")"
bqq() {
  local n; n="$(printf '%s' "$2" | sed -n 's/.*LIMIT=\([0-9]*\).*/\1/p')"
  case "$2" in
    (perf-screens*) echo "$n ${BQ_MAX_ROWS:-100}" > "$T/limit"; echo "screen,samples,slow_pct,frozen_pct,p50"; [ -z "$SCREENS" ] || printf '%s\n' "$SCREENS" | sed -n "1,${n}p";;
    (perf-traces*)  printf 'name,n,p50,p95\n_app_start,500,700,1200\n';;
    (perf-network*) printf 'ep,n,p50,p95,errors,err_pct\n"https://a/b,c",100,1,2,1,1.0\n';;
  esac
}
row() { PERF_ROWS="" PERF_MISSING=""; perf_row "$@" > "$T/log"; printf '%s' "$PERF_ROWS"; }

echo "── 冻结最差页从全部页面里取，⛔ 不是慢帧最差那一页 ──"
R="$(h_run row Android T_PERF 9.1.0)"
h_assert_eq "" "$(cat "$H_ERR_LOG")" "不踩 ERR"
h_assert_eq "S1 89.0" "$(printf '%s' "$R" | cut -f5,6 | tr '\t' ' ')" "慢帧最差页照旧"
h_assert_eq "5.79%（Deep）" "$(printf '%s' "$R" | cut -f7)" "冻结写最差那一页的值和页面名"
h_assert_eq "1000 1000" "$(cat "$T/limit")" "取全部页面：SQL 条数和 bq 返回行数两个上限都放开"
h_assert_eq "" "$(unset BQ_MAX_ROWS; row Android T_PERF 9.1.0 >/dev/null; printf '%s' "${BQ_MAX_ROWS:-}")" "⛔ 放开的上限不留给后面的查询"

echo "── 没有冻结 / 没有数据 ──"
SCREENS="$(printf 'S1,100,80.0,0.00,10\nS2,100,70.0,0.00,10')"
h_assert_eq "0%" "$(h_run row Android T_PERF 9.1.0 | cut -f7)" "全部为 0：写 0%，⛔ 不点名任何一页"
SCREENS=""
h_assert_eq "—" "$(h_run row Android T_PERF 9.1.0 | cut -f7)" "没取到：写 —，⛔ 不写 0%"
h_assert_eq "" "$(cat "$H_ERR_LOG")" "没数据也不踩 ERR"
MD="$(grep -n "PERF_ROWS\" | awk" "$W" | cut -d: -f2-)"
PERF_ROWS="$(printf 'Android\t9.1.0\t700\t1200\tS1\t89.0\t5.79%%（Deep）\t1.00\t持平\n')"
h_assert_eq "| Android | 9.1.0 | 700ms | 1200ms | 持平 | S1 | 89.0% | 5.79%（Deep） | 1.00% |" "$(eval "$MD")" "表格里百分号只出现一次"
h_summary "week-perf-row"
