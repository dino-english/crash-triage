#!/usr/bin/env bash
# 台账时间线查重夹具：从 crash-weekly.sh 原样抽 ledger_tl_dedup，在生产 shell 设置下跑。
#
# 为什么需要它（2026-12-21）：查重键原来只有「去掉周报链接后的正文」，正文带日期，只挡得住同周重跑。
# render-ledger.sh 每周把 fixmap 的修复状态全部重出一遍，生产台账 298 条 🛠️ 行里 235 条是
# 同一 issue、同一状态、同一提交的逐周重复。现在按「平台 + issue」比最后一次的「状态 + 提交」。
# 样本形状照生产台账行（2026-12-21 生产 LEDGER.md）；用生产 12-21 增量回放的结果见 docs/CLAUDE-架构与数据口径.md「时间线跨周查重」。
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
. "$ROOT/bin/test/harness.sh"

T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
cat > "$T/ledger.md" <<'EOF'
- 项目常量：包名 com.prime.dino（不是时间线条目）
<!-- LEDGER:TIMELINE:BEGIN -->
- 2026-12-07：🛠️ [ios] 已修未发版 fix(d): 丁（ddddddd4，issue 44444444） · [周报](https://example.com/w1)
- 2026-12-14：🛠️ [ios] 已发版待验 fix(a): 甲（aaaaaaa1，issue 11111111） · [周报](https://example.com/w2)
- 2026-12-14：🛠️ [android] 修了仍在 fix(b): 乙（bbbbbbb2，issue 22222222） · [周报](https://example.com/w2)
- 2026-12-14：🛠️ [ios] 已修未发版 fix(c): 丙（ccccccc3，issue 33333333）
- 2026-12-14：🛠️ [ios] 已发版待验 fix(d): 丁（ddddddd4，issue 44444444）
- 2026-12-14：🛠️ [ios] 已修未发版 fix(g): 庚（fffffff6，issue 77777777）
- 2026-12-14：🆕 [iOS] 新增 [55555555](https://example.com/i5) 标题五（3 事件） · [周报](https://example.com/w2)
<!-- LEDGER:TIMELINE:END -->
EOF
cat > "$T/delta.md" <<'EOF'
- 2026-12-21：🛠️ [ios] 已发版待验 fix(a): 甲（aaaaaaa1，issue 11111111） · [周报](__REPORT_URL__)
- 2026-12-21：🛠️ [android] 复发 fix(b): 乙（bbbbbbb2，issue 22222222） · [周报](__REPORT_URL__)
- 2026-12-21：🛠️ [ios] 已发版待验 fix(c): 丙（ccccccc3，issue 33333333） · [周报](__REPORT_URL__)
- 2026-12-21：🛠️ [ios] 已修未发版 fix(d): 丁（ddddddd4，issue 44444444） · [周报](__REPORT_URL__)
- 2026-12-21：🛠️ [ios] 已修未发版 fix(g): 庚（fffffff7，issue 77777777） · [周报](__REPORT_URL__)
- 2026-12-21：🛠️ [android] 已发版待验 fix(a): 甲（aaaaaaa1，issue 11111111） · [周报](__REPORT_URL__)
- 2026-12-21：🛠️ [ios] 已修未发版 fix(h): 辛（abcdef08，issue 88888888） · [周报](__REPORT_URL__)
- 2026-12-21：🛠️ [ios] 已修未发版 fix(h): 辛（abcdef08，issue 88888888） · [周报](__REPORT_URL__)
- 2026-12-14：🆕 [iOS] 新增 [55555555](https://example.com/i5) 标题五（3 事件） · [周报](__REPORT_URL__)
- 2026-12-21：✅ [iOS] 消失 [55555555](https://example.com/i5) 标题五 · [周报](__REPORT_URL__)
EOF

h_load "$ROOT/bin/crash-weekly.sh" ledger_tl_dedup || { h_summary; exit 1; }
echo "── 跨周查重（生产 shell 设置）──"
OUT="$(h_run ledger_tl_dedup "$T/ledger.md" "$T/delta.md")"
case "$OUT" in (*"[ios] 已发版待验 fix(a)"*) H_FAIL=$((H_FAIL+1)); echo "  ❌ iOS 11111111 状态未变仍写入";; (*) H_PASS=$((H_PASS+1)); echo "  ✅ iOS 11111111 状态未变 → 不写";; esac
h_assert_absent   "$OUT" "issue 22222222"  "旧行「修了仍在」与新叫法「复发」视为同一状态 → 不写"
h_assert_contains "$OUT" "issue 33333333"  "状态变了（已修未发版 → 已发版待验）→ 写"
h_assert_contains "$OUT" "issue 44444444"  "跟最后一次比，不跟更早的比（已发版待验 → 已修未发版）→ 写"
h_assert_contains "$OUT" "fffffff7，issue 77777777" "状态没变但换了修复提交 → 写"
h_assert_contains "$OUT" "[android] 已发版待验 fix(a)" "同一 issue 不同平台分开记 → 写"
h_assert_eq "1" "$(printf '%s\n' "$OUT" | grep -c 'issue 88888888' || true)" "同一批增量里重复两条只写一条"
h_assert_absent   "$OUT" "2026-12-14：🆕" "同日同正文（同周重跑）照旧不写"
h_assert_contains "$OUT" "✅ [iOS] 消失 [55555555]" "非修复状态行照旧按正文查重，新事件照写"
h_assert_absent   "$OUT" "项目常量" "台账里非时间线的列表项不进输出"

echo "── 双向：去掉跨周规则，状态未变的行必须重新出现 ──"
SRC="$(h_extract "$ROOT/bin/crash-weekly.sh" ledger_tl_dedup)"
BROKEN="$(printf '%s\n' "$SRC" | grep -v 'istl(\$0) && fx(\$0)' | sed 's/^ledger_tl_dedup()/ledger_tl_dedup_broken()/')"
[ "$BROKEN" != "$(printf '%s\n' "$SRC" | sed 's/^ledger_tl_dedup()/ledger_tl_dedup_broken()/')" ] \
  && { H_PASS=$((H_PASS+1)); echo "  ✅ 删掉了跨周规则那一行"; } \
  || { H_FAIL=$((H_FAIL+1)); echo "  ❌ 没找到跨周规则那一行（改了写法就同步本夹具）"; }
eval "$BROKEN"
OUTB="$(h_run ledger_tl_dedup_broken "$T/ledger.md" "$T/delta.md")"
h_assert_contains "$OUTB" "[ios] 已发版待验 fix(a)" "无跨周规则时 11111111 会重复写入（规则确实起作用）"

echo "── 双向：去掉「修了仍在 = 复发」，22222222 必须重新出现 ──"
BROKEN2="$(printf '%s\n' "$SRC" | grep -v 'st = "复发"' | sed 's/^ledger_tl_dedup()/ledger_tl_dedup_broken2()/')"
eval "$BROKEN2"
OUTC="$(h_run ledger_tl_dedup_broken2 "$T/ledger.md" "$T/delta.md")"
h_assert_contains "$OUTC" "issue 22222222" "无叫法映射时 22222222 会重复写入（映射确实起作用）"

h_summary
