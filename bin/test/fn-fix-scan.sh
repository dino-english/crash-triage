#!/usr/bin/env bash
# scan-fix-commits.sh 的提交约定识别：两种形式都认，且 subject / body 都要扫
ROOT="${CRASH_REPORT_ROOT:-$(cd "$(dirname "$0")/../.." && pwd)}"
. "$ROOT/bin/test/harness.sh"

R="$(mktemp -d)"; git -C "$R" init -q 2>/dev/null; git -C "$R" config user.email t@t; git -C "$R" config user.name t
mk() { echo "$RANDOM" > "$R/f"; git -C "$R" add -A; git -C "$R" commit -q -m "$1"; }
mk "fix(a): 旧约定 [crash:aaaaaaaa] 修好了"
mk "fix(b): Android 形式 Crashlytics: bbbbbbbb111122223333444455556666 写在 subject"
mk "$(printf 'fix(c): iOS 形式 写在 body\n\n- Crashlytics issue: cccccccc111122223333444455556666\n')"
# ⛔ 下面两条取自生产仓库原文（2026-09-11 实测漏检的两种写法）：
mk "fix(pag): 中低端默认软解  Crashlytics ffffffff；不保证 SIGSEGV 归零"
mk "$(printf 'fix(g): iOS 无冒号写法\n\n- 修复 Crashlytics issue 99999999111122223333444455556666\n')"
# ⛔ 取自 Android 8fea0314 原文（2026-10-02 实测漏检）：git trailer 写法，连字符连接
mk "$(printf 'fix(ai): 仅上报最终 ASR 停止失败\n\nCrashlytics-Issue: 88888888111122223333444455556666\n')"
mk "fix(d): 与 issue 无关的普通提交"
# ⛔ 取自 Android d0dcb015 原文（2026-10-11 生产误判）：文档提交里提到 issue id，不是修复
mk "$(printf 'docs(crash): 更新 77777777 定向规避与验证边界\n\nCrashlytics: 77777777111122223333444455556666\n')"
mk "test(scan): 夹具里出现 Crashlytics: 66666666111122223333444455556666"
# chore 刻意不排除：依赖升级修崩溃常写成 chore
mk "chore(deps): 升级 fragment-ktx 修复 Crashlytics: 55555555111122223333444455556666"
mk "fix(e): 提到 crashlytics 但没有 id"
# ⛔ 取自 iOS 9a4f2bd3a / edb356077 原文（2026-12-21）：把 main 同步进 dev-2.4.0 的 squash 提交，正文搬运了
#    原修复提交的「关联 Crashlytics <32位>」。它不是修复，当成「最新一次修复」会把已上线的修复翻回「已修未发版」。
mk "$(printf 'chore(merge): 将 2.3.0 发布后的 main 同步到 dev-2.4.0 (#309)\n\n* 🐛 fix(login): 防护转场崩溃\n- 关联 Crashlytics 44444444111122223333444455556666\n')"
# 真合并提交（两个父提交）正文带 id：被合入的原提交本身在 --all 里，合并提交不算修复
#    侧分支写另一个文件：两边都改 f 会冲突，merge 失败后 ⑫ 变成空测（⑬ 自检拦这个）
git -C "$R" checkout -q -b side 2>/dev/null; echo side > "$R/g"; git -C "$R" add -A; git -C "$R" commit -q -m "fix(side): 侧分支修复"
git -C "$R" checkout -q - 2>/dev/null
mk "fix(main): 主线另一提交"
git -C "$R" merge -q --no-ff side -m "$(printf "Merge branch 'side'\n\nCrashlytics: 33333333111122223333444455556666\n")" 2>/dev/null

# 直接跑生产 scan_repo（从脚本抽出，非拷贝）
WINDOW=3650; TMP_HITS="$(mktemp)"; TMP_UNAVAIL="$(mktemp)"
h_load "$ROOT/bin/scan-fix-commits.sh" scan_repo
h_run scan_repo "$R" testplat >/dev/null
out="$(cat "$TMP_HITS")"

h_assert_contains "$out" "aaaaaaaa" "① 旧约定 [crash:<8位>] 仍认（⛔ 不得回归）"
h_assert_contains "$out" "bbbbbbbb" "② Crashlytics: <32位> 写在 subject 也认（Android 实际写法）"
h_assert_contains "$out" "cccccccc" "③ Crashlytics issue: <32位> 写在 body 也认（iOS 实际写法）"
h_assert_contains "$out" "ffffffff" "⑥ Crashlytics+8位、无冒号也认（Android a4a7ce99 实际写法）"
h_assert_contains "$out" "99999999" "⑦ Crashlytics issue+32位、无冒号也认（iOS a9c8c306 实际写法）"
h_assert_contains "$out" "88888888" "⑧ Crashlytics-Issue: <32位> trailer 也认（Android 8fea0314 实际写法）"
h_assert_contains "$out" "55555555" "⑩ chore 提交仍认（依赖升级修复，刻意不排除）"
h_assert_eq "" "$(printf '%s' "$out" | grep -o '77777777\|66666666' || true)" "⑨ docs / test 提交提到 id 也不算修复（d0dcb015 生产误判）"
h_assert_eq "7" "$(printf '%s' "$out" | grep -c . )" "④ 无 id 的提交不产生命中（负向：不误报）"
h_assert_eq "" "$(printf '%s' "$out" | grep -o 'dddddddd\|eeeeeeee' || true)" "⑤ 「提到 crashlytics 但没 id」不误命中"
h_assert_eq "" "$(printf '%s' "$out" | grep -o '44444444' || true)" "⑪ chore(merge) 同步提交搬运的 id 不算修复（iOS 9a4f2bd3a 生产误判）"
h_assert_eq "" "$(printf '%s' "$out" | grep -o '33333333' || true)" "⑫ 合并提交正文里的 id 不算修复"
h_assert_eq "1 1" "$(git -C "$R" log --merges --format=%H | wc -l | tr -d ' ') $(git -C "$R" log -i --grep=crashlytics --format=%s | grep -c '^chore(merge)')" "⑬ 夹具自检：确有 1 个合并提交、1 个 chore(merge) 提交（否则 ⑪⑫ 是空测）"
h_summary

