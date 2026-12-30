#!/usr/bin/env bash
# 周报 📈 健康度的接线（crash-weekly.sh → bin/lib/health.sh）：底稿、判哪一版、停更、没有版本。
# 取数 / 判灯 / 版式本身在 fn-health-card.sh。两段都取生产原文跑，⛔ 不是复制品；bqq / qc 用桩。
# 桩用的全局变量只经抽出来的语句读取，ShellCheck 看不见：
# shellcheck disable=SC2034
ROOT="${CRASH_REPORT_ROOT:-$(cd "$(dirname "$0")/../.." && pwd)}"
. "$ROOT/bin/test/harness.sh"
for f in core/format core/verdict core/version core/window windows csv health; do . "$ROOT/bin/lib/$f.sh"; done
W="$ROOT/bin/crash-weekly.sh"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
OUT_DIR="$T"; TMP="$T"; PROJECT=p; WEEK_DAYS=7; MIN_SESSIONS=1; RUN_EPOCH="$(date -j -f '%Y-%m-%d %H:%M:%S' '2026-12-30 05:30:00' +%s)"
eval "$(grep -hE '^(ANR|CRASH|NET|SLOW|FROZEN|START|PERF|SAMPLE)_[A-Z0-9_]*=' "$ROOT/bin/lib/common.sh")"
audit() { :; }; step() { :; }

BASE="$(awk '/# 健康度的底稿/ {on=1} on {print} on && /\.json"$/ {exit}' "$W")"
GLUE="$(awk '/^CRASH_DAYS="\$WEEK_DAYS"; PERF_DAYS=/ {on=1} on {print} on && /^HEALTH_MD_PLAIN=/ {exit}' "$W")"
h_assert_contains "$BASE" 'jq -cn' "取到底稿那一句"
h_assert_contains "$GLUE" 'health_fetch' "取到接线那一段"

h_assert_eq "1" "$(grep -c 'console_stats_fetch "$RUN_EPOCH" "$WEEK_DAYS,1,30"' "$W")" "用户口径三个窗口都向 Firebase 要了（只要 7 天，另两格会一直写「没取到」）"
ln() { grep -n "$1" "$W" | head -1 | cut -d: -f1; }
h_assert_eq "yes" "$([ "$(ln "printf '## 二、")" -lt "$(ln '### 健康度：24 小时')" ] && [ "$(ln '### 健康度：24 小时')" -lt "$(ln "printf '## 三、")" ] && echo yes)" "三个窗口的完整表在文档第二节（卡片放不下时指到这里）"

echo "── ① 底稿：用主力版本表同一次查询的数 ──"
base() { eval "$BASE"; }
mk() { pname="$1" ver="$2" cev=6 csess=5000 ccs=5 cfree="99.90%" anrev=3 sess=4900 dev=900; h_run base; }
mk iOS 9.1.0; mk iOS 9.0.0; mk Android 9.1.0
h_assert_eq "0.12 0.10 99.90 5000 0.06" "$(jq -r '"\(.crash.rate_pct) \(.crash.crash_free_bad) \(.crash.crash_free_pct) \(.crash.sessions) \(.errtype.anr_rate_pct)"' "$T/m-and-9.1.0.json")" "崩溃率 / crash-free / ANR 率"
h_assert_eq "" "$(jq -r '.errtype.anr_rate_pct' "$T/m-ios-9.1.0.json")" "iOS 没有 ANR：留空，⛔ 不写 0"
nosess() { pname=iOS ver=8.0.0 cev="" csess="" ccs="" cfree="无法计算" anrev="" sess=1 dev=1; h_run base; }; nosess
h_assert_eq "||" "$(jq -r '"\(.crash.rate_pct)|\(.crash.crash_free_bad)|\(.crash.crash_free_pct)"' "$T/m-ios-8.0.0.json")" "没有分母：全部留空，⛔ 不写 100%"

h_assert_eq "stale" "$(jq -r '.crash.state' "$T/m-ios-9.1.0.json")" "底稿先不算数：没核过崩溃表的时间就不是 ok"
h_assert_eq "yes" "$([ "$(ln '^IOS_TOP2_VERS=""; AND_TOP2_VERS=""')" -lt "$(ln "bqq csv 'SELECT 1'")" ] && echo yes)" "主力版本清单在探 bq 之前就有定义（bq 不可用时 set -u 不中止）"

echo "── ② 判会话量第一的版本，三个时间窗齐全 ──"
q() { case "$1" in (perf-traces*) printf '_app_start,900,700,1200\n';; (perf-screens*) printf 'A,50,20.0,0.10,3\nB,40,1.0,2.50,3\n';; (perf-network*) printf 'u,100,1,2,0,0.0\n';; (*) printf '900,12.0,0.20\n';; esac; }
qc() { case "$1" in (crash-rate.sql) echo '[{"crash_events":"1","sessions":"1000","crash_sessions":"1"}]';; (*) echo '[{"anr_events":"0"}]';; esac; }
bqq() { echo '[{"win":"1","start_n":"300","p95_ms":"1100","frames_n":"300","slow_pct":"11","frozen_pct":"0.1","net_err_pct":"0"},{"win":"30","start_n":"2000","p95_ms":"1300","frames_n":"900","slow_pct":"13","frozen_pct":"0.3","net_err_pct":"0"}]'; }
resolve_versions() { printf '9.1.0,%s00,%s\n9.0.0,1,1\n' "$2" "$2$2"; }   # 设备数 = 天数写两遍，看得出取自哪个窗口
allver_crashfree() { printf '99.9%s\tx\n' "$3"; }
IMAX="2026-12-29 06:59 UTC"
AMAX="2026-12-29 06:59 UTC"
tbl_max() { echo "2026-12-29 20:00 UTC"; }
q_render() { echo SQL; }
glue() { eval "$GLUE" >/dev/null; printf '%s' "$HEALTH_JSON"; }
go() { : > "$H_ERR_LOG"; IOS_PERF_TBL=T AND_PERF_TBL=T CRASH_TBL_IOS=C CRASH_TBL_AND=C IOS_CF_ALL=99.97 AND_CF_ALL=99.87 IOS_PERF_MAX="$IMAX" AND_PERF_MAX="$AMAX"
  PERF_LCD=2026-12-28 PERF_WIN_START=2026-12-22 CONSOLE_JSON='{"users":{},"users_win":{"1":{"ios":99.91,"android":99.8},"7":{"ios":99.96,"android":99.9},"30":{"ios":99.97,"android":99.95}}}'
  h_run glue; }
IOS_TOP2_VERS=$'9.1.0\n9.0.0\n'; AND_TOP2_VERS=$'9.1.0\n'
J="$(go)"
h_assert_eq "" "$(cat "$H_ERR_LOG")" "不踩 ERR"
h_assert_eq "iOS 9.1.0,Android 9.1.0" "$(printf '%s' "$J" | jq -r 'map("\(.name) \(.ver)") | join(",")')" "两端都判会话量第一的版本"
h_assert_eq "99.91/99.91 99.96/99.97 99.97/99.930" "$(printf '%s' "$J" | jq -r '.[0].wins | map("\(.u)/\(.s)") | join(" ")')" "全版本三个窗口：用户 / 会话"
h_assert_eq "崩溃率 0.10% 0.12% 0.10%" "$(printf '%s' "$J" | jq -r '.[0].crash.rows[1] | join(" ")')" "7 天用底稿的数，24 小时和 30 天另取"
h_assert_eq "设备数 11 77 3030" "$(printf '%s' "$J" | jq -r '.[0].crash.rows[-1] | join(" ")')" "设备数各窗各取，⛔ 24 小时不拿本周的 900 顶"
h_assert_eq "启动 P95 1100ms 1200ms 1300ms" "$(printf '%s' "$J" | jq -r '.[0].perf.rows[0] | join(" ")')" "性能三个窗口"
h_assert_contains "$(printf '%s' "$J" | jq -r '.[0].worst')" "冻结最差页 B 2.50%（40 次）" "冻结最差页从全部页面里取"
h_assert_eq "" "$(printf '%s' "$J" | jq -r '.[0].newest')" "其余主力版本在下表里，不另起「最新版」一行"

h_assert_eq "" "$(printf '%s' "$J" | jq -r '.[0].note')" "7 天 5000 个会话、24 小时只有 100 个：版本号旁不标小样本 ⚠️（跟底色同窗）"

echo "── ③ 一端停更 4 天：⛔ 不拿旧数据判「都正常」──"
AMAX="2026-12-25 06:59 UTC"; J="$(go)"
h_assert_eq "" "$(cat "$H_ERR_LOG")" "不踩 ERR"
h_assert_eq "miss" "$(printf '%s' "$J" | jq -r '.[1].items[] | select(.name == "启动 P95") | .st')" "停更端的性能项按缺数算"
h_assert_contains "$(printf '%s' "$J" | jq -r '.[1].stale')" "停更" "并写明停更到哪天"
h_assert_eq "green" "$(printf '%s' "$J" | jq -r '.[0].items[] | select(.name == "启动 P95") | .st')" "另一端不受影响"
h_load "$W" perf_md || H_FAIL=$((H_FAIL+1))
win_days() { :; }; stale_md() { IOS_PERF_MAX="$IMAX" AND_PERF_MAX="$1" IOS_PERF_STALE="" AND_PERF_STALE="$2" PERF_OK=1 PERF_LCD="" PERF_ROWS=""; h_run perf_md; }
h_assert_contains "$(stale_md "$AMAX" "")" "Android 性能表已停更 4 天" "性能表那一节也写明停更，⛔ 不和健康度各说各的"
h_assert_absent "$(stale_md "$IMAX" "")" "停更" "没停更：不写"
h_assert_eq "1" "$(stale_md "2026-12-20 06:59 UTC" 9 | grep -c '停更')" "满 7 天：只写原来那一句，不重复"
AMAX="$IMAX"

echo "── ④ 主力版本没解析出来 / 查询失败 ──"
IOS_TOP2_VERS=""; J="$(go)"
h_assert_eq "" "$(cat "$H_ERR_LOG")" "没有版本：不踩 ERR"
h_assert_eq "|3" "$(printf '%s' "$J" | jq -r '.[0] | "\(.ver)|\(.wins | length)"')" "没有版本：只给全版本三个窗口"
IOS_TOP2_VERS=$'9.1.0\n'; qc() { return 1; }; bqq() { return 1; }; q() { return 1; }; resolve_versions() { return 0; }; tbl_max() { echo ""; }
J="$(go)"
h_assert_eq "" "$(cat "$H_ERR_LOG")" "查询全失败：不踩 ERR"
h_assert_eq "miss" "$(printf '%s' "$J" | jq -r '[.[0].items[].st] | unique | join(",")')" "查询全失败：每一项都是缺数，⛔ 没有「正常」"
h_summary "week-health"
