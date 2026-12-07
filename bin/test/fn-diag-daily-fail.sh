#!/usr/bin/env bash
# shellcheck disable=SC2034  # SQL_DIR / x 给 source 进来的库与对照写法用
# 技术诊断日聚合取数失败只降级、不触发 ERR trap（change crash-tech-diagnostics，tasks 8.5 审查 S1）。
#
# 起因：errtrace 下 `$( )` 子 shell 继承 ERR trap，外层 `|| rc=$?` / `if` 都接不住——
# L1 / L2 这一节取数失败本该只降级成「取数失败」，却会在子 shell 里触发 on_err，
# 往日报告警目标（生产机即正式群）发一张「L1 日报失败」的假故障卡。bash 3.2 实测复现。
# ⛔ 本夹具必须跑在 harness 的生产 shell 设置下（set -euo pipefail + errtrace + ERR trap），否则测不出来。
ROOT="${CRASH_REPORT_ROOT:-$(cd "$(dirname "$0")/../.." && pwd)}"
. "$ROOT/bin/test/harness.sh"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
STATE="$T"; SQL_DIR="$ROOT/bin/sql"; SQL_DIAG_API_PRED="did = 'api_result'"
. "$ROOT/bin/lib/core/diag.sh"
. "$ROOT/bin/lib/query.sh"
. "$ROOT/bin/lib/diag.sh"
H_ERR_HIT=0   # 先于首次引用（check-scripts 第 7 项）

# ⚠️ h_run 必须在当前 shell 里调、输出写文件：写成 out="$(h_run …)" 时 h_run 跑在子 shell 里，
#    它记下的 H_ERR_HIT 传不回来，「ERR 未触发」的断言永远通过（本夹具初版就这么错过，双向测试抓到）。
# 照抄 L1 / L2 的调用形态：`diag_daily_ensure … || _drc=$?`——ERR 只可能来自函数内部
_like_l1() { local _drc=0; diag_daily_ensure 2026-11-23 7 1000 || _drc=$?; echo "$_drc"; }

echo "── bq 失败：返回非零、不触发 ERR trap ──"
bqq() { return 2; }
h_run _like_l1 > "$T/out" 2>/dev/null || true; out="$(cat "$T/out")"
h_assert_eq "1" "$out" "diag_daily_ensure 返回 1（调用方据此降级）"
h_assert_eq "0" "$H_ERR_HIT" "⛔ ERR trap 未触发（触发 = 生产里一张假故障卡）"

echo "── 回归对照：旧写法（\$( ) 里不清 trap）必然触发 ──"
# 不走 h_run（那会把这次故意的触发记成失败）：自己在生产 shell 设置下跑，捕获 trap 打到 stderr 的标记
_old() { local x rc=0; x="$(bqq csv x)" || rc=$?; echo "$rc"; }
bqq() { return 2; }
_ctl="$( { set -euo pipefail; set -o errtrace; trap 'echo __OLD_ERR__ >&2' ERR; _old; } 2>&1 >/dev/null || true )"
h_assert_contains "$_ctl" "__OLD_ERR__" "旧写法确实触发 ERR trap——证明本夹具测得出这类问题"

echo "── 表不存在：同样只返回非零 ──"
bqq() { echo "table_id"; }
h_run _like_l1 > "$T/out" 2>/dev/null || true; out="$(cat "$T/out")"
h_assert_eq "1	0" "${out}	${H_ERR_HIT}" "返回 1，ERR trap 未触发"

echo "── GA4 成功、PostHog 失败：整节降级（⛔ 不拿一半数据冒充全量），不触发 ERR trap ──"
# GA4 桩：表都在、查询回空
bqq() { if [ "$1" = csv ]; then echo "table_id"; for d in 15 16 17 18 19 20 21 22 23; do echo "events_202611$d"; done; else echo '[]'; fi; }
mkdir -p "$T/bin"; printf '#!/usr/bin/env bash\nexec python3 %q "$@"\n' "$ROOT/bin/test/fake-posthog-curl.py" > "$T/bin/curl"; chmod +x "$T/bin/curl"
PATH="$T/bin:$PATH"; export FAKE_DIR="$T"
PH_RETRY_DELAY=0   # posthog.sh 在上面已 source，直接改：PostHog 失败用例不真等重试
unset CRASH_REPORT_POSTHOG_API_KEY
H_ERR_HIT=0
h_run _like_l1 > "$T/out" 2>"$T/err" || true; out="$(tail -1 "$T/out")"   # 前面是进度行
h_assert_eq "1	0" "${out}	${H_ERR_HIT}" "未配置 PostHog key：返回 1，ERR trap 未触发"
h_assert_contains "$(cat "$T/err")" "未配置 CRASH_REPORT_POSTHOG_API_KEY" "stderr 写明缺 key"
export CRASH_REPORT_POSTHOG_API_KEY=phx_fixture
H_ERR_HIT=0
FAKE_PH_FAIL=1 h_run _like_l1 > "$T/out" 2>"$T/err" || true; out="$(tail -1 "$T/out")"   # 前面是进度行
h_assert_eq "1	0" "${out}	${H_ERR_HIT}" "PostHog 请求失败：返回 1，ERR trap 未触发"
h_assert_contains "$(cat "$T/err")" "PostHog 日聚合查询失败" "stderr 写明是 PostHog 一侧"
echo "── 两边都成功：返回 0；PostHog 一侧首次补满回看窗口 ──"
H_ERR_HIT=0
: > "$T/ph.bodies"
h_run _like_l1 > "$T/out" 2>"$T/err" || true; out="$(tail -1 "$T/out")"   # 前面是进度行
h_assert_eq "0	0" "${out}	${H_ERR_HIT}" "返回 0，ERR trap 未触发"
h_assert_eq "8" "$(jq 'length' "$DIAG_DAILY_COV_PH")" "PostHog 覆盖记满当日 + 前 7 天"
h_assert_eq "2" "$(grep -c '"t0"' "$T/ph.bodies" | tr -d ' ')" "PostHog 只发 2 次（当日 1 次 + 回看窗口一次补齐）"

echo "── 心跳（change crash-diag-day-gaps-heartbeat）：取过的日都有心跳行；没有心跳行的日自动补取 ──"
h_assert_eq "8 8" "$(jq -s '[.[] | select(.src == "ga4")] | length' "$DIAG_DAILY_BEAT") $(jq -s '[.[] | select(.src == "posthog")] | length' "$DIAG_DAILY_BEAT")" \
  "daily-beat.jsonl：两边各 8 天一行（查询回空也写 0 = 取过）"
H_ERR_HIT=0; : > "$T/ph.bodies"
h_run _like_l1 > "$T/out" 2>"$T/err" || true
h_assert_eq "0	1" "$(tail -1 "$T/out")	$(grep -c '"t0"' "$T/ph.bodies" | tr -d ' ')" "再跑一次：只重取当日，⛔ 不重复回填（心跳都在）"
# 上线前取的日 / 心跳文件丢了：coverage 说取完整了，但没有心跳行 → 要补，否则断数基线凑不齐、永远不报
# 变异：diag_daily_ensure 里去掉 bneed → 这里变红（不回填，心跳只剩当日一行）
rm -f "$DIAG_DAILY_BEAT"; H_ERR_HIT=0; : > "$T/ph.bodies"
h_run _like_l1 > "$T/out" 2>"$T/err" || true
h_assert_eq "0	0" "$(tail -1 "$T/out")	${H_ERR_HIT}" "返回 0，ERR trap 未触发"
h_assert_contains "$(cat "$T/out")" "缺 7 天心跳 → 回填 2026-11-16 ～ 2026-11-22" "coverage 完整但没有心跳行 → 前 7 天补取，日志写出实际区间"
h_assert_eq "8 8" "$(jq -s '[.[] | select(.src == "ga4")] | length' "$DIAG_DAILY_BEAT") $(jq -s '[.[] | select(.src == "posthog")] | length' "$DIAG_DAILY_BEAT")" "补完两边各 8 天"

echo "── 周报的调用形态（传 D-1、回看 34 天）：心跳只补最近 13 天；覆盖缺日与心跳缺日各取各的区间 ──"
# GA4 桩：要哪些表就说哪些表在（周报回看到 10 月），查询回空
bqq() { if [ "$1" = csv ]; then echo "table_id"; printf '%s\n' "$2" | grep -o "events_[0-9]\{8\}" | sort -u; else echo '[]'; fi; }
_like_l2() { local _drc=0; diag_daily_ensure 2026-11-23 34 1000 || _drc=$?; echo "$_drc"; }
H_ERR_HIT=0
h_run _like_l2 > "$T/out" 2>"$T/err" || true
h_assert_eq "0	0" "$(tail -1 "$T/out")	${H_ERR_HIT}" "首跑：返回 0，ERR trap 未触发"
h_assert_eq "35" "$(jq length "$DIAG_DAILY_COV")" "覆盖记满当日 + 前 34 天"
# 覆盖都完整、心跳文件丢了：只补 D-1 之前的 13 天（周报判 D-7 ～ D-1，基线最早到 D-14），⛔ 不跟着 34 天回看走
# 变异：DIAG_DAILY_BEAT_DAYS 改回 14 → 区间多出 11-09，变红
rm -f "$DIAG_DAILY_BEAT"; H_ERR_HIT=0
h_run _like_l2 > "$T/out" 2>"$T/err" || true
h_assert_contains "$(cat "$T/out")" "（GA4）缺 13 天心跳 → 回填 2026-11-10 ～ 2026-11-22" "心跳只补 11-10 ～ 11-22（13 天）"
h_assert_eq "2026-11-10 14" "$(jq -sr '[.[] | select(.src == "ga4") | .d] | "\(.[0]) \(length)"' "$DIAG_DAILY_BEAT")" "心跳从 11-10 起共 14 天（13 天 + 当日）"
# 一头缺覆盖（10-25）、一头缺心跳（11-20）：分两次各取各的，⛔ 不把 10-25 ～ 11-20 整段重扫
# 变异：把两步合并成一条「最早 ～ 最晚」→ 日志出现「回填 2026-10-25 ～ 2026-11-20」，变红
jq -c 'del(.["2026-10-25"])' "$DIAG_DAILY_COV" > "$T/c" && mv "$T/c" "$DIAG_DAILY_COV"
jq -c 'select((.src == "ga4" and .d == "2026-11-20") | not)' "$DIAG_DAILY_BEAT" > "$T/b" && mv "$T/b" "$DIAG_DAILY_BEAT"
H_ERR_HIT=0
h_run _like_l2 > "$T/out" 2>"$T/err" || true
h_assert_eq "0	0" "$(tail -1 "$T/out")	${H_ERR_HIT}" "返回 0，ERR trap 未触发"
h_assert_contains "$(cat "$T/out")" "（GA4）缺 1 天 → 回填 2026-10-25 ～ 2026-10-25" "覆盖缺的那天单独取"
h_assert_contains "$(cat "$T/out")" "（GA4）缺 1 天心跳 → 回填 2026-11-20 ～ 2026-11-20" "心跳缺的那天单独取"
h_assert_eq "absent" "$(grep -q '2026-10-25 ～ 2026-11-20' "$T/out" && echo present || echo absent)" "⛔ 没有把中间整段一起重取"
H_ERR_HIT=0
h_run _like_l2 > "$T/out" 2>"$T/err" || true
h_assert_eq "absent" "$(grep -q '回填' "$T/out" && echo present || echo absent)" "再跑一次：GA4 与 PostHog 都不再回填"

h_summary
