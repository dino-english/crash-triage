#!/usr/bin/env bash
# L0 每小时诊断告警的端到端夹具（change crash-tech-diagnostics tasks 4.1–4.4；change crash-diag-posthog-only 改为只取 PostHog）。
#
# 跑的是**真的 bin/diag-hourly.sh**（它自己就是 set -euo pipefail + errtrace + ERR trap 的生产设置），
# 只把外部命令换成桩：curl（PostHog 查询，bin/test/fake-posthog-curl.py）、lark-cli（只记录调用），
# 以及 bq（⛔ 不该被调用：一调就记一行到 bq.calls 并失败）。零 BigQuery 字节、零 PostHog 请求、零飞书调用。
# 投递目标只能经 $STATE/local.env 给——这正是被测的约束之一。
#
# 夹具数据（MYT 2026-11-23 18 点判定，UTC 日 20261123；基线 UTC 日 20261116～20261122），全部在 PostHog 一侧（iOS 2.1.2）：
#   /app/v2/onboarding-journey/bootstrap × http_409：前 7 天 18 点每天 2 台 → 当天 18 点 35 台、19 点 40 台（激增）；
#     17 点 13 台（前 7 天 17 点 0 台）→ 判 18 点时复判 17 点也激增，本轮首个小时 = 17 点
#   /app/v1/shop/purchase × biz_40010：每天 18 点 40 台 → 当天 42 台（平稳）
#   /x/late × http_401：只在当天 21 点 12 台 → 判 22 点时复判 21 点补报（⑨）
#   /x/now × http_500：只在当天 22 点 11 台 → 判 22 点时本小时激增（⑨：同一轮两张卡、复判一侧失败不连累它）
# 预置的 GA4 历史行（上线前本地已有的，src=ga4 或没有 src；GA4 导出自 2026-12-17 起排除了 app_diagnostic）：
#   心跳：前 7 天每个有报错的小时各一行、当天没有 → ⛔ 不得判 GA4 断数（2026-12-19 ～ 12-20 的误报）
#   /x/mixed × http_500（iOS 2.1.1）：前 7 天 18 点每天 30 台在 GA4，当天 18 点 31 台在 PostHog → 历史 GA4 行仍作基线，判平稳
#  （只看 PostHog 的话基线为 0，31 台会被判成激增）
ROOT="${CRASH_REPORT_ROOT:-$(cd "$(dirname "$0")/../.." && pwd)}"
. "$ROOT/bin/test/harness.sh"

T="$(mktemp -d)"
trap '[ -n "${KEEP_T:-}" ] || rm -rf "$T"' EXIT
mkdir -p "$T/bin" "$T/state/diag" "$T/fx"
unset HERMES_HOME OPENCLAW_HOME CRASH_REPORT_ALERT_CHAT_ID CRASH_REPORT_DIAG_ALERT_CHAT_ID CRASH_REPORT_BQ_CACHE

# ── 夹具行 ──
python3 - "$T" <<'PY2'
import json, sys
t = sys.argv[1]
B = "/app/v2/onboarding-journey/bootstrap"
def row(h, target, code, n, users=None, events=None, plat="IOS", ver="2.1.2"):
    return {"h": h, "plat": plat, "ver": ver, "target": target, "code": code,
            "devices": n, "users": n if users is None else users, "events": n if events is None else events}
ph = []
for d in range(16, 23):
    ph.append(row(f"2026-11-{d} 18", B, "http_409", 2))
    ph.append(row(f"2026-11-{d} 18", "/app/v1/shop/purchase", "biz_40010", 40, events=50))
    ph.append(row(f"2026-11-{d} 17", "/app/v1/shop/purchase", "biz_40010", 5))
for h, n in (("17", 13), ("18", 35), ("19", 40)):
    ph.append(row(f"2026-11-23 {h}", B, "http_409", n, users=n - 2, events=n * 10))
ph.append(row("2026-11-23 18", "/app/v1/shop/purchase", "biz_40010", 42, events=60))
ph.append(row("2026-11-23 18", "/x/mixed", "http_500", 31, ver="2.1.1"))
ph.append(row("2026-11-23 21", "/x/late", "http_401", 12, users=9, events=30))
ph.append(row("2026-11-23 22", "/x/now", "http_500", 11, events=20))
# 心跳行（change crash-diag-missing-heartbeat）：有报错行的每个小时各一行，events = 该小时全部接口结果事件数
hours = sorted({r["h"] for r in ph})
ph += [{"h": h, "plat": "", "ver": "", "target": "", "code": "__beat__", "devices": 0, "users": 0, "events": 80} for h in hours]
json.dump(ph, open(f"{t}/fx/ph-hourly.json", "w"))
# 预置 GA4 历史：报错行（/x/mixed，一半没有 src 字段 = 最早的旧行）与心跳行（前 7 天的小时，当天没有）
with open(f"{t}/state/diag/hourly.jsonl", "w") as f:
    for d in range(16, 23):
        r = dict(row(f"2026-11-{d} 18", "/x/mixed", "http_500", 30, ver="2.1.1"))
        if d % 2 == 0:
            r["src"] = "ga4"
        f.write(json.dumps(r) + "\n")
with open(f"{t}/state/diag/beat.jsonl", "w") as f:
    for h in hours:
        if not h.startswith("2026-11-23"):
            f.write(json.dumps({"h": h, "src": "ga4", "events": 80}) + "\n")
PY2
cat > "$T/fx/ph-breakdown.json" <<'JSON'
[{"dim":"geo","sig":"/app/v2/onboarding-journey/bootstrap × http_409","k1":"IOS","k2":"","k3":"2.1.2","devices":35,"affected":35},
 {"dim":"cfg","sig":"/app/v2/onboarding-journey/bootstrap × http_409","k1":"experiment","k2":"2124743975533666306","k3":"","devices":18,"affected":35}]
JSON
GA4_SEED="$(wc -l < "$T/state/diag/hourly.jsonl" | tr -d ' ') $(wc -l < "$T/state/diag/beat.jsonl" | tr -d ' ')"
# ── 桩：curl（PostHog）──
printf '#!/usr/bin/env bash\nexec python3 %q "$@"\n' "$ROOT/bin/test/fake-posthog-curl.py" > "$T/bin/curl"
export CRASH_REPORT_POSTHOG_API_KEY="phx_fixture"
# ── 桩：bq ──（⛔ L0 不再查 GA4：被调用就记一行并失败）
cat > "$T/bin/bq" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE_DIR/bq.calls"
echo "bq 不该被调用" >&2; exit 2
STUB
# ── 桩：lark-cli ──（记录参数；FAKE_LARK_FAIL=1 时失败）
cat > "$T/bin/lark-cli" <<'STUB'
#!/usr/bin/env bash
printf '%s' "$*" | tr '\n' ' ' >> "$FAKE_DIR/lark.calls"; echo >> "$FAKE_DIR/lark.calls"   # 一次调用一行（卡片内容里有换行）
if [ "${FAKE_LARK_FAIL:-0}" = 1 ]; then echo '{"ok":false,"error":"fake"}'; exit 1; fi
echo '{"ok":true,"data":{"message_id":"om_fake123"}}'
STUB
chmod +x "$T/bin/curl" "$T/bin/bq" "$T/bin/lark-cli"
echo "PATH=\"$T/bin:$PATH\"" > "$T/state/path.env"
export FAKE_DIR="$T" CRASH_REPORT_STATE_DIR="$T/state" CRASH_REPORT_ROOT="$ROOT" CRASH_REPORT_PH_RETRY_DELAY=0   # PostHog 失败用例不真等重试

run() { # $1=小时 → 退出码；输出进 $T/last.log
  local rc=0
  CRASH_REPORT_DIAG_HOUR="$1" bash "$ROOT/bin/diag-hourly.sh" > "$T/last.log" 2>&1 || rc=$?
  return "$rc"
}
nlark() { [ -f "$T/lark.calls" ] && wc -l < "$T/lark.calls" | tr -d ' ' || echo 0; }
nbd() { [ -f "$T/ph.bodies" ] || { echo 0; return; }; grep -c 'affected AS' "$T/ph.bodies" || true; }   # 分布查询次数
st() { jq -r "$1" "$T/state/diag/alerted.json"; }
B="/app/v2/onboarding-journey/bootstrap × http_409"

echo "── ① 未配置投递目标：照常计算，跳过投递，不调 lark-cli（tasks 4.4）──"
# ⛔ 命令行给的同名变量必须被忽略：目标只从 local.env 读
rc=0; CRASH_REPORT_DIAG_ALERT_CHAT_ID=oc_should_be_ignored run "2026-11-23 18" || rc=$?
h_assert_eq "0" "$rc" "退出码 0"
h_assert_eq "0" "$(nlark)" "⛔ 没有任何 lark-cli 调用（命令行的 oc_ 目标被忽略）"
h_assert_contains "$(cat "$T/last.log")" "未设置 CRASH_REPORT_DIAG_ALERT_CHAT_ID" "日志写明跳过原因"
h_assert_eq "2026-11-23 17	2026-11-23 18	null" "$(st ".[\"$B\"] | [.first, .last, (.sent|tostring)] | @tsv")" \
  "状态记下本轮激增（复判 17 点也激增 → first 17 点），但 sent 为空（没投递就不算发过）"
h_assert_eq "false" "$(st 'has("/app/v1/shop/purchase × biz_40010")')" "biz_40010 同小时基线 40 → 平稳，不进状态"
h_assert_eq "2026-11-23 18	null
2026-11-23 17	true" "$(grep 'onboarding-journey' "$T/state/diag/hits.jsonl" | jq -r '[.h, (.recheck|tostring)] | @tsv')" "命中记录写入 hits.jsonl：本小时一行、复判上一小时一行（recheck:true）"
h_assert_eq "true	ok" "$(jq -r '[.ok, .data] | @tsv' "$T/state/health-diag.json")" "health-diag.json ok、数据 ok"
h_assert_contains "$(cat "$T/last.log")" "本地基线（PostHog）缺 UTC 日" "首次运行本地无 PostHog 基线 → 回填（⛔ 不当作基线为 0）"
h_assert_eq "0" "$(nbd)" "没有投递目标 → 不跑分布查询"
h_assert_eq "absent" "$([ -e "$T/bq.calls" ] && echo present || echo absent)" "⛔ 一次 bq 都不调（GA4 不再查）"
h_assert_eq "20261116 20261117 20261118 20261119 20261120 20261121 20261122 20261123" \
  "$(jq -r 'keys | join(" ")' "$T/state/diag/coverage-posthog.json")" "PostHog 覆盖记下 8 个 UTC 日"
h_assert_eq "1" "$(jq -r '."20261123".beat' "$T/state/diag/coverage-posthog.json")" "coverage 记下这次取数带心跳行（beat:1）"
h_assert_eq "absent" "$([ -e "$T/state/diag/coverage.json" ] && echo present || echo absent)" "GA4 覆盖记录不再写"
h_assert_eq "posthog 80" "$(jq -sr '[.[] | select(.h == "2026-11-23 18") | "\(.src) \(.events)"] | sort | join(",")' "$T/state/diag/beat.jsonl")" \
  "当天心跳只有 PostHog 一行 {h, src, events}"
h_assert_eq "7 $(echo "$GA4_SEED" | cut -d' ' -f2)" "$(jq -s '[.[] | select((.src // "ga4") == "ga4")] | length' "$T/state/diag/hourly.jsonl") $(jq -s '[.[] | select(.src == "ga4")] | length' "$T/state/diag/beat.jsonl")" \
  "预置的 GA4 历史报错行与心跳行原样保留（upsert 只换 PostHog 的行）"
h_assert_contains "$(cat "$T/last.log")" "数据 ok" \
  "⛔ GA4 历史心跳前 7 天每小时都在、当天没有 → 不判数据缺失（12-19 误报；diag_missing 改回两边都判则变红）"
h_assert_eq "0" "$(jq -s '[.[] | select(.code == "__beat__" or .devices == null)] | length' "$T/state/diag/hourly.jsonl")" "⛔ 心跳行不进 hourly.jsonl（旧版本代码读到会出错，回退要安全）"
h_assert_eq "absent" "$(jq -r '.[].sig' "$T/state/diag/last-eval.json" | grep -q '__beat__' && echo present || echo absent)" "⛔ 心跳行不参与签名判定"
h_assert_eq "31	30	flat" "$(jq -r '.[] | select(.sig | test("x/mixed")) | [.devices, .baseline, .verdict] | @tsv' "$T/state/diag/last-eval.json")" \
  "历史 GA4 行仍作基线：iOS 2.1.1 前 7 天 GA4 每天 30 台、当天 PostHog 31 台 → 基线 30、平稳"
h_assert_eq "35" "$(jq -r '.[] | select(.sig | test("onboarding")) | .devices' "$T/state/diag/last-eval.json")" "签名级设备数 = PostHog 35 台"
h_assert_absent "$(cat "$T/last.log")" "以退出码" "⛔ 正常路径没有触发 ERR trap"

echo "── ② 配置私聊目标后重跑同一小时：发一张卡（上次没投递成功）──"
echo 'export CRASH_REPORT_DIAG_ALERT_CHAT_ID="ou_fixture"' > "$T/state/local.env"
: > "$T/ph.bodies"
rc=0; run "2026-11-23 18" || rc=$?
h_assert_eq "0" "$rc" "退出码 0"
h_assert_eq "1" "$(nlark)" "lark-cli 调用 1 次（两小时都激增的签名只进本小时那张卡，不另发复判卡）"
h_assert_contains "$(cat "$T/lark.calls")" "从 17:00 起持续" "本小时卡片写明从复判出的 17 点起持续"
h_assert_absent "$(cat "$T/lark.calls")" "复判补报" "⛔ 不发复判卡"
h_assert_contains "$(cat "$T/lark.calls")" "--user-id ou_fixture" "ou_ 走 --user-id"
h_assert_contains "$(cat "$T/lark.calls")" "分布：iOS 2.1.2 35 台" "卡片带平台 × 版本分布"
h_assert_absent "$(cat "$T/lark.calls")" "未知" "⛔ 分布不再列国家（PostHog Logs 没有，列出来只会是「未知」）"
h_assert_contains "$(cat "$T/lark.calls")" "2124743975533666306" "卡片带策略配置分布"
h_assert_contains "$(cat "$T/lark.calls")" "受影响 35 台里" "受影响设备数取自 PostHog 分布"
h_assert_contains "$(tail -1 "$T/ph.bodies" | jq -r '.query.values.sigs[]')" "onboarding-journey/bootstrap × http_409" "PostHog 分布查询的签名走 values"
h_assert_eq "1795431600" "$(st ".[\"$B\"].sent")" "投递成功后 sent = 该小时结束时刻"
h_assert_absent "$(cat "$T/last.log")" "回填" "基线已完整 → 不再回填"
h_assert_eq "1" "$(nbd)" "分布查询 1 次（所有待发签名一次查完）"

echo "── ③ 同一小时第三次跑：去重，不发、不取分布 ──"
: > "$T/ph.bodies"
rc=0; run "2026-11-23 18" || rc=$?
h_assert_eq "0	1" "$rc	$(nlark)" "退出码 0，lark-cli 仍只 1 次"
h_assert_eq "0" "$(nbd)" "不发就不跑分布查询"

echo "── ④ 下一小时仍激增：6 小时内不重复发，本轮首个小时沿用 18 点 ──"
rc=0; run "2026-11-23 19" || rc=$?
h_assert_eq "0	1" "$rc	$(nlark)" "退出码 0，不发"
h_assert_eq "2026-11-23 17	2026-11-23 19" "$(st ".[\"$B\"] | [.first, .last] | @tsv")" "first 沿用、last 前移"

echo "── ⑤ PostHog 取数失败：非零退出 + 失败告警只发私聊、只发一次、写具体原因（spec「检查失败不冒充平稳」）──"
rc=0; FAKE_PH_FAIL=1 run "2026-11-23 20" || rc=$?
h_assert_eq "1" "$rc" "非零退出"
h_assert_eq "false" "$(jq -r .ok "$T/state/health-diag.json")" "health-diag.json ok=false"
h_assert_eq "2" "$(nlark)" "发了 1 张失败告警"
h_assert_contains "$(tail -1 "$T/lark.calls")" "--user-id ou_fixture" "⛔ 失败告警走诊断告警目标，不回落日报群"
h_assert_contains "$(tail -1 "$T/lark.calls")" "取 PostHog 小时聚合失败" "失败卡里是 fail 的具体原因"
h_assert_absent "$(tail -1 "$T/lark.calls")" "未预期的失败" "⛔ 不是子 shell 里 on_err 抢先发的泛化卡"
rc=0; FAKE_PH_FAIL=1 run "2026-11-23 21" || rc=$?
h_assert_eq "1	2" "$rc	$(nlark)" "持续失败：不再发第二张（只在成功→失败时发一次）"
rc=0; run "2026-11-23 19" || rc=$?
h_assert_eq "0" "$rc" "恢复成功"
h_assert_eq "absent" "$([ -e "$T/state/diag/.alerted-failure" ] && echo present || echo absent)" "成功后清掉失败标记"

echo "── ⑤d PostHog 分布查询失败：非零退出，卡片不发、sent 不写（下一小时再试）──"
jq -c --arg b "$B" 'del(.[$b])' "$T/state/diag/alerted.json" > "$T/a" && mv "$T/a" "$T/state/diag/alerted.json"
: > "$T/lark.calls"
rc=0; FAKE_PH_FAIL_BREAKDOWN=1 run "2026-11-23 18" || rc=$?
h_assert_eq "1	1" "$rc	$(nlark)" "非零退出，只发 1 张失败卡（激增卡没发出去）"
h_assert_contains "$(cat "$T/lark.calls")" "取 PostHog 分布失败" "失败卡写具体原因"
h_assert_absent "$(cat "$T/lark.calls")" "技术诊断报错激增" "⛔ 不拿半份分布发激增卡"
h_assert_eq "true" "$(st ".[\"$B\"] == null")" "状态未写，下一小时照发"
rm -f "$T/state/diag/.alerted-failure"

echo "── ⑥ 投递失败：非零退出，sent 不写（下一小时再试）──"
jq -c --arg b "$B" 'del(.[$b])' "$T/state/diag/alerted.json" > "$T/a" && mv "$T/a" "$T/state/diag/alerted.json"
rc=0; FAKE_LARK_FAIL=1 run "2026-11-23 18" || rc=$?
h_assert_eq "1" "$rc" "非零退出"
h_assert_eq "true" "$(st ".[\"$B\"] == null")" "状态未写（失败前不落盘），下一小时照发"
rm -f "$T/state/diag/.alerted-failure"

LATE="/x/late × http_401"; NOWSIG="/x/now × http_500"
echo "── ⑨a 复判一侧的分布查询失败：本小时卡照发、去重状态落盘，非零退出（审查 2026-11-27 #1）──"
: > "$T/lark.calls"
rc=0; FAKE_PH_FAIL_BREAKDOWN_T0="2026-11-23 13:00:00" run "2026-11-23 22" || rc=$?
h_assert_eq "1	2" "$rc	$(nlark)" "非零退出；本小时卡 + 1 张失败卡"
h_assert_contains "$(head -1 "$T/lark.calls")" "技术诊断报错激增 · 2026-11-23 22:00" "先发的是本小时（22 点）的卡"
h_assert_contains "$(tail -1 "$T/lark.calls")" "取 PostHog 分布失败（2026-11-23 21:00）" "失败卡写明是复判 21 点那一侧"
h_assert_eq "1795446000	null" "$(st "[(.[\"$NOWSIG\"].sent|tostring), (.[\"$LATE\"].sent|tostring)] | @tsv")" "本小时签名 sent 已落盘，复判签名未记发送"
rm -f "$T/state/diag/.alerted-failure"
echo "── ⑨b 同一小时重跑：本小时卡不重发，复判卡补上 ──"
: > "$T/lark.calls"; : > "$T/ph.bodies"
rc=0; run "2026-11-23 22" || rc=$?
h_assert_eq "0	1" "$rc	$(nlark)" "退出码 0，只发 1 张（复判卡）"
h_assert_contains "$(cat "$T/lark.calls")" "技术诊断报错激增（复判补报）· 2026-11-23 21:00" "复判卡标题写被复判的 21 点"
h_assert_contains "$(cat "$T/lark.calls")" "$LATE" "复判卡写出补报的签名"
h_assert_eq "2026-11-23 13:00:00" "$(grep 'affected AS' "$T/ph.bodies" | jq -r .query.values.t0)" "分布查询只查一次，查的是 21 点（UTC 13 点）"
h_assert_eq "1795446000	2026-11-23 21" "$(st ".[\"$LATE\"] | [(.sent|tostring), .last] | @tsv")" "补报后 sent = 22 点结束时刻，last = 21 点"
h_assert_eq "true" "$(grep 'x/late' "$T/state/diag/hits.jsonl" | tail -1 | jq -r '.recheck and .sent')" "hits.jsonl 记下复判补报（recheck:true, sent:true）"
h_assert_eq "1" "$(jq -r .recheck_sent "$T/state/health-diag.json")" "health-diag.json 记下补报数"
rc=0; run "2026-11-23 22" || rc=$?
h_assert_eq "0	1" "$rc	$(nlark)" "再重跑：去重，不再发"
rc=0; run "2026-11-23 21" || rc=$?
h_assert_eq "0	1" "$rc	$(nlark)" "回放 21 点实时判定：已补报过，6 小时内不重复发"
echo "── ⑨c 同一轮两张卡：先本小时、后复判 ──"
jq -c "del(.[\"$LATE\"], .[\"$NOWSIG\"])" "$T/state/diag/alerted.json" > "$T/a" && mv "$T/a" "$T/state/diag/alerted.json"
: > "$T/lark.calls"
rc=0; run "2026-11-23 22" || rc=$?
h_assert_eq "0	2" "$rc	$(nlark)" "退出码 0，发 2 张"
h_assert_eq "22:00	复判补报" "$(head -1 "$T/lark.calls" | grep -o '2026-11-23 22:00' | head -1 | cut -c12-)	$(tail -1 "$T/lark.calls" | grep -o '复判补报' | head -1)" "第 1 张是 22 点本小时卡，第 2 张是复判卡"
echo "── ⑨d 实时那轮已判成激增、只被 6 小时去重压下：复判 ⛔ 不借机补发（审查 2026-11-27 #2）──"
_sent_1630="$(TZ=Asia/Kuala_Lumpur date -j -f '%Y-%m-%d %H:%M:%S' '2026-11-23 16:30:00' +%s)"
jq -c --argjson t "$_sent_1630" ".[\"$LATE\"] = {sent: \$t, first: \"2026-11-23 21\", last: \"2026-11-23 21\"}" "$T/state/diag/alerted.json" > "$T/a" && mv "$T/a" "$T/state/diag/alerted.json"
: > "$T/lark.calls"
rc=0; run "2026-11-23 22" || rc=$?
h_assert_eq "0	0" "$rc	$(nlark)" "退出码 0，不发（22:00 时距 16:30 投递 5.5 小时被压下；23:00 复判时已过 6 小时，但实时那轮判过）"
h_assert_contains "$(cat "$T/last.log")" "补报 0 个" "日志写明补报 0 个"

echo "── ⑩ 跨 UTC 日（判定 MYT 08 点）：复判的 07 点在前一个 UTC 日 → 那天重取一次，基线按两个小时的并集补 ──"
jq -c 'del(.["20261116"])' "$T/state/diag/coverage-posthog.json" > "$T/a" && mv "$T/a" "$T/state/diag/coverage-posthog.json"
: > "$T/ph.bodies"
rc=0; run "2026-11-24 08" || rc=$?
h_assert_eq "0" "$rc" "退出码 0"
h_assert_eq "2026-11-23 00:00:00	2026-11-25 00:00:00" "$(jq -r '.query.values | [.t0, .t1] | @tsv' "$T/ph.bodies" | head -1)" "一条查询覆盖前一个 UTC 日（20261123）与当天"
h_assert_contains "$(cat "$T/last.log")" "本地基线（PostHog）缺 UTC 日：20261116" "⛔ 只有复判的 07 点才要的 20261116 也补（只按本小时算会漏，基线当 0）"
rm -f "$T/state/diag/.alerted-failure"

echo "── ⑦a 当天 PostHog 一条报错都没有、但接口结果事件照常有：⛔ 不判数据缺失（change crash-diag-missing-heartbeat）──"
# 变异：diag-hourly.sh 里把 diag_missing 的入参从 beat.jsonl 改回 hourly.jsonl → 这里变红（判成断数）
: > "$T/lark.calls"
rc=0; FAKE_PH_NO_ERR_DAYS=20261123 run "2026-11-23 18" || rc=$?
h_assert_eq "0" "$rc" "退出码 0（没人报错不是检查失败）"
h_assert_contains "$(cat "$T/last.log")" "数据 ok" "日志：数据 ok"
h_assert_eq "absent" "$(grep -q '数据缺失' "$T/lark.calls" "$T/last.log" && echo present || echo absent)" "⛔ 不发「数据缺失」卡"
h_assert_eq "0	1" "$(jq -s '[.[] | select(.src == "posthog" and (.h | startswith("2026-11-23 1")))] | length' "$T/state/diag/hourly.jsonl")	$(jq -s '[.[] | select(.src == "posthog" and .h == "2026-11-23 18")] | length' "$T/state/diag/beat.jsonl")" \
  "前提成立：本地 PostHog 当天 16–19 点确实没有报错行，18 点心跳行在"
h_assert_eq "true" "$(jq -r .ok "$T/state/health-diag.json")" "health-diag.json ok"

echo "── ⑦ 当天 PostHog 整段无数据：卡片写「数据缺失」，不冒充平稳（tasks 4.3）──"
: > "$T/lark.calls"
rc=0; FAKE_PH_EMPTY_DAYS=20261123 run "2026-11-23 18" || rc=$?
h_assert_eq "1	1" "$rc	$(nlark)" "⛔ 非零退出（spec：数据未更新不冒充平稳），只发 1 张卡（不叠泛化失败卡）"
h_assert_contains "$(cat "$T/lark.calls")" "数据缺失" "卡片写明数据缺失"
h_assert_contains "$(cat "$T/lark.calls")" "PostHog 一侧没有" "卡片写明是 PostHog 一侧断数"
h_assert_eq "absent" "$(grep -q 'http_409' "$T/lark.calls" && echo present || echo absent)" "没有数据就不报任何签名激增"
h_assert_eq "false" "$(jq -r .ok "$T/state/health-diag.json")" "health-diag.json 留下失败记录"
rc=0; FAKE_PH_EMPTY_DAYS=20261123 run "2026-11-23 18" || rc=$?
h_assert_eq "1	1" "$rc	$(nlark)" "同一小时重跑仍缺：非零退出，6 小时内不重复发卡"
rm -f "$T/state/diag/.alerted-failure"

echo "── ⑦b beat.jsonl 丢了、coverage 还带 beat 标记：重取前 7 天，断数照样报得出（审查 2026-12-02 #1）──"
# 变异：diag-hourly.sh 里把 _beat_lost 恒置 0 → 日志写「基线完整」、判「数据 ok」，这里变红（断数静默不报）
jq -c 'del(.["__data_missing__"])' "$T/state/diag/alerted.json" > "$T/a" && mv "$T/a" "$T/state/diag/alerted.json"
rm -f "$T/state/diag/beat.jsonl"; : > "$T/lark.calls"
rc=0; FAKE_PH_EMPTY_DAYS=20261123 run "2026-11-23 18" || rc=$?
h_assert_contains "$(cat "$T/last.log")" "beat.jsonl 不存在或为空" "日志写明心跳文件丢了"
h_assert_contains "$(cat "$T/last.log")" "回填" "前 7 天重取（不信 coverage 里的 beat 标记）"
h_assert_eq "1	1" "$rc	$(nlark)" "PostHog 当天整段无数据 → 仍报数据缺失、非零退出"
h_assert_contains "$(cat "$T/lark.calls")" "PostHog 一侧没有" "卡片写明是 PostHog 一侧"
rm -f "$T/state/diag/.alerted-failure"

h_assert_eq "absent" "$([ -e "$T/bq.calls" ] && echo present || echo absent)" "全部用例跑完：⛔ 一次 bq 都没调"
h_summary
