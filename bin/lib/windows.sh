#!/usr/bin/env bash
# 外壳层——issue 三个时间窗与 Firebase 控制台数据的取数（change crash-card-firebase-windows）。
# 渲染在 core/window.sh。L1 / L2 共用，⛔ 不要在两个脚本里各写一份。
#
# 依赖（调用方先 source）：bin/lib.sh（run_with_timeout）、bin/lib/bq.sh（bqq、SQL_FG_NORM）、bin/lib/query.sh（q_render）、
#   bin/lib/common.sh（issue_url_prefix）、bin/lib/core/window.sh；全局只读 ${ROOT}。
#
# ⛔ 任何一步失败都不中断跑批：条目原样返回（没有 .win），渲染侧写「没取到」。
# ⚠️ 失败必须在命令替换**内部**接住：生产开着 errtrace，替换里最后一条命令失败会先触发 ERR trap（= 发假告警卡，F72）。

# console_stats_fetch：$1=止点 epoch $2=窗口天数（可给多个，逗号分隔，第一个是主窗口） $3=要查标记的条目 JSON（只传 🚨，每条一次调用）→ stdout 控制台数据 JSON，取不到输出 {}
console_stats_fetch() {
  local out ids got='{}'
  out="$(mktemp)"
  ids="$(printf '%s' "$3" | jq -r '.[] | select(.id | test("^[0-9a-f]{32}$")) | "\(.plat):\(.id)"' 2>/dev/null || true)"
  # shellcheck disable=SC2086  # ids 是「平台:id」清单，按空白拆成多个参数
  run_with_timeout 120 python3 "$ROOT/bin/fetch-console-stats.py" --until "$1" --days "$2" --out "$out" $ids >&2 \
    || echo "  ⚠️ Firebase 控制台数据没有取全，缺的在报告里写「没取到」" >&2
  if jq -e . "$out" >/dev/null 2>&1; then got="$(jq -c . "$out")"; fi
  rm -f "$out"
  printf '%s' "$got"
}

# console_users_pct：$1=控制台数据 JSON $2=ios|android $3=天数（可空=主窗口）→ 用户口径 crash-free（两位小数），没取到输出空串
console_users_pct() {
  local v
  v="$(printf '%s' "$1" | jq -r --arg p "$2" --arg d "${3:-}" '(if $d == "" then .users[$p] else .users_win[$d][$p] end) // empty' 2>/dev/null || true)"
  if [ -n "$v" ]; then awk -v v="$v" 'BEGIN{printf "%.2f", v}'; fi
}

# issue_win_rows：$1=条目 JSON（含 plat/id）$2=iOS crash 表 $3=Android crash 表 → 窗口行 JSON 数组（取不到的端没有行）
issue_win_rows() {
  local items="$1" rows='[]' p tbl ids got
  for p in ios android; do
    tbl="$2"; [ "$p" = android ] && tbl="$3"
    [ -n "$tbl" ] || continue
    ids="$(printf '%s' "$items" | jq -r --arg p "$p" \
      '[.[] | select(.plat == $p) | .id | select(test("^[0-9a-f]{32}$")) | "\"" + . + "\""] | unique | join(",")' 2>/dev/null || true)"
    [ -n "$ids" ] || continue
    got="$(trap - ERR; bqq json "$(q_render crash-issue-windows.sql TABLE="$tbl" IDS="$ids" FG_NORM="$SQL_FG_NORM" || true)" 2>/dev/null || true)"
    if printf '%s' "$got" | jq -e 'type == "array" and length > 0' >/dev/null 2>&1; then
      rows="$(printf '%s\n%s' "$rows" "$got" | jq -cs 'add')"
    else
      echo "  ⚠️ 三个时间窗的次数查询失败（${p}），报告里写「没取到」" >&2
    fi
  done
  printf '%s' "$rows"
}

# issue_win_apply：$1=条目 JSON $2=窗口行 JSON $3=控制台数据 JSON → 补了 .win 的条目 JSON；算不出来原样返回
issue_win_apply() {
  local out
  out="$(issue_win_attach "$1" "$2" "$3" "$(issue_url_prefix ios)" "$(issue_url_prefix android)" 2>/dev/null || true)"
  if [ -n "$out" ]; then printf '%s' "$out"; else printf '%s' "$1"; fi
}
