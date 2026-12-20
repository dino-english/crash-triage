#!/usr/bin/env bash
# shellcheck disable=SC2034  # SQL_DIR 由 source 进来的 query.sh 读取
# 技术诊断日聚合的一次性回填（change crash-tech-diagnostics）。
#
# 用法：bash bin/diag-backfill.sh <天数>
#   回填「昨天（MYT）往前 <天数> 天」到 $STATE/diag/daily.jsonl：PostHog 一条 HogQL（不计费）。
#   2026-12-20 起只补 PostHog（change crash-diag-posthog-only：GA4 导出排除了 app_diagnostic），
#   原来的 --dry-run（估 GA4 扫描量）、--posthog-only 一并去掉。
#
# 日常补缺由 L1 / L2 自己做，不需要跑本脚本；换机 / 重建 $STATE 后想让周报「前 4 周未出现」一次补齐时用。
# ⚠️ 只写 $STATE/diag/daily*.json*，不碰 L0 的小时聚合（L0 首次运行自己回填前 7 天）。
{ # 整段读入内存再执行：跑批中原地覆写本文件不会让运行中的进程错位（CLAUDE.md「跑批期间不得改 bin/**」）
set -euo pipefail
unset PYTHONPATH

N="${1:-}"
case "$N" in (''|*[!0-9]*) echo "用法：bash bin/diag-backfill.sh <天数>" >&2; exit 2 ;; esac
[ "$#" -le 1 ] || { echo "多余参数：${*:2}（--dry-run、--posthog-only 已去掉：只补 PostHog，不计费）" >&2; exit 2; }

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="${CRASH_REPORT_ROOT:-$(dirname "$SELF_DIR")}"
STATE="${CRASH_REPORT_STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/crash-triage}"
# shellcheck disable=SC1091
[ -f "$STATE/path.env" ] && . "$STATE/path.env"
export PATH
# PostHog 只读 key（CRASH_REPORT_POSTHOG_API_KEY）只放在 local.env
# shellcheck disable=SC1091
[ -f "$STATE/local.env" ] && . "$STATE/local.env"
SQL_DIR="$ROOT/bin/sql"
# shellcheck disable=SC1091
. "$ROOT/bin/lib.sh"
# shellcheck disable=SC1091
. "$ROOT/bin/lib/query.sh"
# shellcheck disable=SC1091
. "$ROOT/bin/lib/core/diag.sh"
# shellcheck disable=SC1091
. "$ROOT/bin/lib/diag.sh"

TO="$(TZ=Asia/Kuala_Lumpur date -v-1d +%Y-%m-%d)"
FROM="$(_diag_day_add "$TO" "-$((N - 1))")"
echo "技术诊断日聚合回填（PostHog）：${FROM} ～ ${TO}（${N} 天）→ ${DIAG_DAILY_FILE}"
diag_daily_fetch_ph "$FROM" "$TO"
exit
}
