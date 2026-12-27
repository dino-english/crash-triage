#!/usr/bin/env bash
# issue 堆栈页的入口（change add-issue-stack-pages）。页面怎么建、怎么更新见 bin/issue-pages.py 头部。
#
# 用法：
#   issue-pages.sh link <目录token> <产物文件…>   建缺的页，再把产物里的 Firebase 链接换掉（deliver.sh 发布之前调）
#   issue-pages.sh link-ledger <目录token> <台账表…>   同上，另把最新一条 note 补进备注列
#   issue-pages.sh refresh                        更新已有的页（deliver.sh 发完卡片之后调）
#   issue-pages.sh comments                       评论写回 Crashlytics（每小时一次，单独的 cron）
#
# ⛔ 前三个由 deliver.sh 调用，失败不得影响日报 / 周报：调用方一律接住退出码，链接退回 Firebase。
{ # 整段读入内存再执行（CLAUDE.md「跑批期间不得改 bin/**」）
set -euo pipefail
unset PYTHONPATH

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export CRASH_REPORT_ROOT="${CRASH_REPORT_ROOT:-$(dirname "$SELF_DIR")}"
ROOT="$CRASH_REPORT_ROOT"
STATE="${CRASH_REPORT_STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/crash-triage}"
if [ -f "$STATE/path.env" ]; then
  # shellcheck disable=SC1091
  . "$STATE/path.env"
else
  PATH="/opt/homebrew/bin:/usr/local/bin:$HOME/.npm-global/bin:/usr/bin:/bin:/usr/sbin:/sbin"
fi
# shellcheck disable=SC1091
[ -f "$STATE/local.env" ] && . "$STATE/local.env"
export PATH CRASH_REPORT_STATE_DIR="$STATE" CRASH_REPORT_ISSUE_NOTE_WRITE="${CRASH_REPORT_ISSUE_NOTE_WRITE:-0}"
export CRASH_REPORT_CHAT_ID="${CRASH_REPORT_CHAT_ID:-}"   # 查评论人在日报群里的名字，用来署名
# 与 deliver.sh 的 LARK_PROFILE 同一规则：hermes 上下文里没有命名 profile
ISSUE_PAGES_LARK_PROFILE="${CRASH_REPORT_LARK_PROFILE:-crash-triage}"
[ -n "${HERMES_HOME:-}${OPENCLAW_HOME:-}" ] && ISSUE_PAGES_LARK_PROFILE=""
export ISSUE_PAGES_LARK_PROFILE

TS="$(date +%Y%m%d-%H%M%S)"
SQL_DIR="$ROOT/bin/sql"
PROJECT="${CRASH_REPORT_BQ_PROJECT:-dino-english-497507}"
# shellcheck disable=SC1091
. "$ROOT/bin/lib.sh"
# shellcheck disable=SC1091
. "$ROOT/bin/lib/bq.sh"
# shellcheck disable=SC1091
. "$ROOT/bin/lib/query.sh"
WORK="$(mktemp -d)"
BQ_MAX_ROWS=2000; BQ_MAX_BYTES=5000000000; BQ_SQLTMP="$WORK/q.sql"
trap 'rm -rf "$WORK"; [ "${RUN_COMPLETED:-0}" = 1 ] || exit 1' EXIT
bq_init

pages() { python3 "$ROOT/bin/issue-pages.py" "$@"; }

# 取堆栈：$1=id 清单（平台\tid） $2=回看天数 $3=输出 JSON。任一端失败就返回非零，不拿半份数据去建页
fetch_stacks() {
  local plat ids tbl sql
  for plat in ios android; do
    ids="$(awk -F'\t' -v p="$plat" '$1 == p { printf "%s\"%s\"", s, $2; s = "," }' "$1")"
    [ -n "$ids" ] || continue
    tbl="$PROJECT.firebase_crashlytics.com_prime_dino_english_$(printf '%s' "$plat" | tr '[:lower:]' '[:upper:]')"
    sql="$(q_render crash-issue-stacks.sql PLAT="$plat" TABLE="$tbl" DAYS="$2" IDS="$ids")" || return 1
    bqq json "$sql" > "$WORK/st-$plat.json" || return 1
  done
  cat "$WORK"/st-*.json 2>/dev/null | jq -s 'add // []' > "$3"
}

CMD="${1:-}"; [ $# -gt 0 ] && shift
RC=0
case "$CMD" in
  link|link-ledger)
    FOLDER="${1:-}"; shift
    # 查不出来也要往下走：rewrite 会在卡片上注明有几个链接还指向 Firebase
    pages ids "$@" > "$WORK/ids.tsv" || { RC=1; : > "$WORK/ids.tsv"; }
    if [ -s "$WORK/ids.tsv" ]; then
      # 回看一年：台账里有几个月前的 issue；扫描量约 0.3 GB
      if fetch_stacks "$WORK/ids.tsv" 365 "$WORK/stacks.json"; then
        pages create "$WORK/stacks.json" --folder "$FOLDER" || RC=1
      else
        echo "  ⚠️ 堆栈查询失败，本轮不建新页" >&2; RC=1
      fi
    fi
    if [ "$CMD" = link-ledger ]; then pages rewrite --ledger "$@" || RC=1; else pages rewrite "$@" || RC=1; fi
    ;;
  refresh)
    pages ids --all > "$WORK/ids.tsv"
    if [ -s "$WORK/ids.tsv" ]; then
      if fetch_stacks "$WORK/ids.tsv" 8 "$WORK/stacks.json"; then pages refresh "$WORK/stacks.json" || RC=1
      else echo "  ⚠️ 堆栈查询失败，本轮不更新" >&2; RC=1; fi
    fi
    ;;
  comments)
    # 单次失败多半是限流或断网，下个小时会重来；连着 3 次才告警，之后每天（13 次）再提醒一次，成功后清零
    FAILS="$STATE/.issue-comments-fails"
    if pages comments 2>"$WORK/err"; then rm -f "$FAILS"; cat "$WORK/err" >&2
    else
      RC=1; cat "$WORK/err" >&2
      n="$(cat "$FAILS" 2>/dev/null || echo 0)"; n=$((n + 1)); echo "$n" > "$FAILS"
      if [ $((n % 13)) -eq 3 ]; then
        "$ROOT/bin/alert.sh" --source issue-comments --severity warn --step "评论写回 Crashlytics" --rc 1 \
          --message "连续 $n 次没处理完：$(tail -1 "$WORK/err")" --hint "看日志 $STATE/logs/issue-comments.log；同事评论里的「写入note：」会等到恢复后再处理" >&2 || true
      fi
    fi
    ;;
  *) echo "用法见脚本头部：issue-pages.sh link|link-ledger|refresh|comments" >&2; RC=2 ;;
esac
RUN_COMPLETED=1
if [ "$RC" -ne 0 ]; then exit "$RC"; fi
exit
}
