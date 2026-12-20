#!/usr/bin/env bash
# shellcheck disable=SC2034  # SQL_DIR 给 source 进来的库用
# diag_daily_store 的目录写锁（审查 G5：L2 / L1 / 手工回填并发读-改-写会互相覆盖）：
#   无锁正常写并释放｜新鲜锁被占 → 等满 120 次后返回非零且不改文件｜超 10 分钟的残留锁被清掉｜全程不踩 ERR trap。
# ⚠️ 不真等 120 秒：函数里的 `sleep 1` 用同名 shell 函数替身（函数优先于外部命令），只记次数，业务代码不改。
# ⛔ 必须跑在 harness 的生产 shell 设置下；h_run 在当前 shell 调、输出写文件（否则 H_ERR_HIT 传不回来）。
ROOT="${CRASH_REPORT_ROOT:-$(cd "$(dirname "$0")/../.." && pwd)}"
. "$ROOT/bin/test/harness.sh"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
STATE="$T"; SQL_DIR="$ROOT/bin/sql"
. "$ROOT/bin/lib/core/diag.sh"
. "$ROOT/bin/lib/query.sh"
. "$ROOT/bin/lib/diag.sh"

LOCK="$STATE/diag/.daily.lock"
H_ERR_HIT=0   # 每个用例前显式清零（先于首次引用，check-scripts 第 7 项）
mkdir -p "$STATE/diag"
SLEEPS="$T/sleeps"; : > "$SLEEPS"
sleep() { echo "$1" >> "$SLEEPS"; }
NSLEEP() { wc -l < "$SLEEPS" | tr -d ' '; }

SRC="$T/rows.json"
cat > "$SRC" <<'JSON'
[{"d":"2026-11-23","kind":"api","plat":"ios","ver":"2.1.0","s1":"a","s2":"b","devices":"5","users":"4","events":"9"}]
JSON
SRC2="$T/rows2.json"
sed 's/"events":"9"/"events":"77"/' "$SRC" > "$SRC2"

# 照抄调用方的形态：`diag_daily_store … || rc=$?`
_like_caller() { local rc=0; diag_daily_store "$1" 2026-11-23 2026-11-23 "${2:-posthog}" >/dev/null || rc=$?; echo "$rc"; }

echo "── 1. 无锁：写入 daily.jsonl 与 coverage，返回 0，锁释放 ──"
h_run _like_caller "$SRC" > "$T/out" 2>/dev/null || true; out="$(cat "$T/out")"
h_assert_eq "0" "$out" "返回 0"
h_assert_eq "0" "$H_ERR_HIT" "⛔ ERR trap 未触发"
h_assert_eq "1" "$(wc -l < "$DIAG_DAILY_FILE" | tr -d ' ')" "daily.jsonl 写入 1 行"
h_assert_eq "9" "$(jq -r '.events' "$DIAG_DAILY_FILE")" "行内容：events=9（字符串已转数字）"
h_assert_eq "true" "$(jq -r 'has("2026-11-23")' "$DIAG_DAILY_COV_PH")" "daily-coverage-posthog.json 记了 2026-11-23"
[ -d "$LOCK" ] && _held=yes || _held=no
h_assert_eq "no" "$_held" "锁已释放"
h_assert_eq "0" "$(NSLEEP)" "无锁时不等待"

echo "── 2. 新鲜锁被别人持有：等满 120 次后返回非零，文件不被改写 ──"
cp "$DIAG_DAILY_FILE" "$T/jsonl.before"; cp "$DIAG_DAILY_COV_PH" "$T/cov.before"
: > "$SLEEPS"; mkdir "$LOCK"
H_ERR_HIT=0
h_run _like_caller "$SRC2" > "$T/out" 2>"$T/err" || true; out="$(cat "$T/out")"
h_assert_eq "1" "$out" "返回 1（调用方据此降级）"
h_assert_eq "0" "$H_ERR_HIT" "⛔ ERR trap 未触发"
h_assert_eq "120" "$(NSLEEP)" "恰好等了 120 次（上限）"
h_assert_contains "$(cat "$T/err")" "写锁超时" "stderr 说明超时原因"
cmp -s "$DIAG_DAILY_FILE" "$T/jsonl.before" && _same="same" || _same="diff"
h_assert_eq "same" "$_same" "daily.jsonl 未被改写"
cmp -s "$DIAG_DAILY_COV_PH" "$T/cov.before" && _same="same" || _same="diff"
h_assert_eq "same" "$_same" "daily-coverage-posthog.json 未被改写"
[ -d "$LOCK" ] && _held=yes || _held=no
h_assert_eq "yes" "$_held" "别人的锁没被误删"
rmdir "$LOCK"

echo "── 3. 超过 10 分钟的残留锁：被清掉并正常写入 ──"
: > "$SLEEPS"; mkdir "$LOCK"; touch -t 200001010000 "$LOCK"
H_ERR_HIT=0
h_run _like_caller "$SRC2" > "$T/out" 2>/dev/null || true; out="$(cat "$T/out")"
h_assert_eq "0" "$out" "返回 0"
h_assert_eq "0" "$H_ERR_HIT" "⛔ ERR trap 未触发"
h_assert_eq "0" "$(NSLEEP)" "残留锁不等待"
h_assert_eq "77" "$(jq -r '.events' "$DIAG_DAILY_FILE")" "新数据已写入（整段替换）"
[ -d "$LOCK" ] && _held=yes || _held=no
h_assert_eq "no" "$_held" "锁已释放"

echo "── 4. 只存 PostHog（change crash-diag-posthog-only）：整段替换不动 GA4 历史行；读时按平台 × 版本 × 天二选一 ──"
# 起点：本地留着的 GA4 历史行（上线前写入的；一行没有 src 字段 = 更早的旧行），PostHog 一侧上一段写过一行
: > "$DIAG_DAILY_FILE"
printf '%s\n' \
  '{"d":"2026-11-23","kind":"api","plat":"ios","ver":"2.1.0","s1":"a","s2":"b","devices":5,"users":4,"events":9}' \
  '{"d":"2026-11-23","kind":"api","plat":"IOS","ver":"2.1.2","s1":"ga4-212","s2":"x","devices":1,"users":1,"events":1,"src":"ga4"}' \
  '{"d":"2026-11-23","kind":"api","plat":"ANDROID","ver":"2.2.0","s1":"dev-220","s2":"x","devices":5,"users":5,"events":5,"src":"ga4"}' \
  > "$DIAG_DAILY_FILE"
cat > "$T/ph.json" <<'JSON'
[{"d":"2026-11-23","kind":"api","plat":"IOS","ver":"2.1.2","s1":"ph","s2":"y","devices":7,"users":7,"events":8},
 {"d":"2026-11-23","kind":"api","plat":"ANDROID","ver":"2.2.0","s1":"dev-220","s2":"x","devices":4,"users":4,"events":4}]
JSON
H_ERR_HIT=0
h_run _like_caller "$T/ph.json" posthog > "$T/out" 2>/dev/null || true
h_assert_eq "0	0" "$(cat "$T/out")	${H_ERR_HIT}" "PostHog 写入：返回 0，ERR 未触发"
h_assert_eq "5" "$(jq -s length "$DIAG_DAILY_FILE")" "GA4 历史 3 行 + PostHog 2 行，⛔ 不在存储时丢行"
h_assert_eq "ga4 ga4 ga4 posthog posthog" "$(jq -r '.src // "ga4"' "$DIAG_DAILY_FILE" | sort | tr '\n' ' ' | sed 's/ $//')" "⛔ PostHog 整段替换没有抹掉 GA4 同一天的历史行"
_picked="$(diag_daily_rows 2026-11-23 2026-11-23)"
h_assert_eq "ph" "$(jq -r '[.[]|select(.ver=="2.1.2")|.s1]|join(",")' <<<"$_picked")" "iOS 2.1.2：PostHog 7 台 > GA4 历史 1 台 → 只留 PostHog"
h_assert_eq "5" "$(jq '[.[]|select(.ver=="2.2.0")|.devices]|add' <<<"$_picked")" \
  "⛔ Android 2.2.0：GA4 历史 5 台 > PostHog 4 台 → 只留 GA4，不相加成 9（历史行仍作基线）"
h_assert_eq "5" "$(diag_daily_rows 2026-11-23 2026-11-23 raw | jq length)" "raw = 两边原样"
echo '[]' > "$T/empty.json"
h_run _like_caller "$T/empty.json" ga4 > "$T/out" 2>"$T/err" || true
h_assert_eq "1	0" "$(cat "$T/out")	${H_ERR_HIT}" "⛔ 不再接受写 GA4：返回 1，ERR 未触发"
h_assert_eq "5" "$(jq -s length "$DIAG_DAILY_FILE")" "拒绝时文件不变"
h_run _like_caller "$T/empty.json" bogus > "$T/out" 2>"$T/err" || true
h_assert_eq "1	0" "$(cat "$T/out")	${H_ERR_HIT}" "未知数据源：返回 1，ERR 未触发"

echo "── 4b. 心跳行（kind=__beat__）另存 daily-beat.jsonl：区间内每天一行、没回的天写 0，⛔ 不进 daily.jsonl ──"
: > "$DIAG_DAILY_FILE"
printf '{"d":"2026-11-22","src":"ga4","events":900}\n{"d":"2026-11-23","src":"ga4","events":0}\n' > "$DIAG_DAILY_BEAT"   # GA4 历史心跳
cat > "$T/withbeat.json" <<'JSON'
[{"d":"2026-11-22","kind":"api","plat":"IOS","ver":"2.1.1","s1":"a","s2":"b","devices":"9","users":"9","events":"9"},
 {"d":"2026-11-22","kind":"__beat__","plat":"","ver":"","s1":"","s2":"","devices":"0","users":"0","events":"1200"}]
JSON
_store_range() { local rc=0; diag_daily_store "$1" 2026-11-22 2026-11-23 "$2" >/dev/null || rc=$?; echo "$rc"; }
H_ERR_HIT=0
h_run _store_range "$T/withbeat.json" posthog > "$T/out" 2>/dev/null || true
h_assert_eq "0	0" "$(cat "$T/out")	${H_ERR_HIT}" "写入：返回 0，ERR 未触发"
h_assert_eq "1	0" "$(jq -s length "$DIAG_DAILY_FILE")	$(jq -s '[.[] | select(.kind == "__beat__")] | length' "$DIAG_DAILY_FILE")" "daily.jsonl 只有报错行（旧版本代码读到心跳行会算错，回退要安全）"
h_assert_eq "2026-11-22 posthog 1200,2026-11-23 posthog 0" "$(jq -sr 'map(select(.src == "posthog") | "\(.d) \(.src) \(.events)") | join(",")' "$DIAG_DAILY_BEAT")" "心跳：22 日 1200 条；23 日查询没回 → 写 0（取过、没数据）"
h_assert_eq "4" "$(jq -s length "$DIAG_DAILY_BEAT")" "PostHog 写入不抹 GA4 的历史心跳行（按来源整段替换）"
h_assert_eq "[]	[2026-11-20 2026-11-21]" "[$(_diag_beat_need posthog '["2026-11-22","2026-11-23"]')]	[$(_diag_beat_need posthog '["2026-11-20","2026-11-21","2026-11-22"]')]" "_diag_beat_need：有行（哪怕 0）= 取过；没行 = 要补"

echo "── 5. 断数检测 diag_daily_gaps：只看 PostHog 的心跳——当天 0 条事件而前 7 天每天都有 → 报出来 ──"
: > "$DIAG_DAILY_FILE"; : > "$DIAG_DAILY_BEAT"
for k in 1 2 3 4 5 6 7; do
  d="$(_diag_day_add 2026-11-23 "-$k")"
  printf '{"d":"%s","src":"posthog","events":500}\n{"d":"%s","src":"ga4","events":900}\n' "$d" "$d" >> "$DIAG_DAILY_BEAT"
  printf '{"d":"%s","kind":"api","plat":"IOS","ver":"2.1.1","s1":"a","s2":"b","devices":9,"users":9,"events":9,"src":"posthog"}\n' "$d" >> "$DIAG_DAILY_FILE"
done
_gap_like_caller() { local g; g="$(trap - ERR; diag_daily_gaps 2026-11-23 2026-11-23)"; echo "[$g]"; }
# 当天：GA4 0 条（导出排除了 app_diagnostic，12-20 日报实例）；PostHog 一条报错都没有（daily.jsonl 无当天行），但心跳 300 条
printf '{"d":"2026-11-23","src":"ga4","events":0}\n{"d":"2026-11-23","src":"posthog","events":300}\n' >> "$DIAG_DAILY_BEAT"
H_ERR_HIT=0
h_run _gap_like_caller > "$T/out" 2>/dev/null || true
h_assert_eq "[]	0" "$(cat "$T/out")	${H_ERR_HIT}" \
  "⛔ GA4 当天 0 条不报（改回两边都判则多报 ga4@，变红）；PostHog 没有报错行但有 300 条事件 → 不报（改回读报错行则变红）；ERR 未触发"
jq -c 'if .d == "2026-11-23" and .src == "posthog" then .events = 0 else . end' "$DIAG_DAILY_BEAT" > "$T/b" && mv "$T/b" "$DIAG_DAILY_BEAT"
H_ERR_HIT=0
h_run _gap_like_caller > "$T/out" 2>/dev/null || true
h_assert_eq "[posthog@2026-11-23]	0" "$(cat "$T/out")	${H_ERR_HIT}" "PostHog 当天 0 条事件 → 报；ERR 未触发"

h_summary
