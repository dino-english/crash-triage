#!/usr/bin/env bash
# check-scripts 第 7 项「顶层先用后定」（bin/test/lint-order.py）的双向用例。
#
# 起因（2026-12-03）：周报在「同步仓库」调 lib.sh 的 repo_fetch，lib.sh 却在后面十几行才 source。
# lint 当时有两处盲区，check-scripts 全绿放行，跑批 `repo_fetch: command not found` → 发失败卡：
#   ① 只认本文件里定义的函数，source 进来的函数不在检查范围；
#   ② 只认行首的调用，for / if 块里缩进的那一行不算。
ROOT="${CRASH_REPORT_ROOT:-$(cd "$(dirname "$0")/../.." && pwd)}"
. "$ROOT/bin/test/harness.sh"

T="$(mktemp -d)"
mkdir -p "$T/bin/lib"
printf '%s\n' '#!/usr/bin/env bash' 'helper_fn() { # 库函数' '  echo hi' '}' > "$T/bin/lib/x.sh"

lint() { python3 "$ROOT/bin/test/lint-order.py" "$T/bin" >/dev/null 2>&1; }

echo "── ① source 进来的函数先用后定（调用在 for 块里、有缩进）：必须红 ──"
printf '%s\n' '#!/usr/bin/env bash' 'for r in a b; do' '  helper_fn "$r" || exit 1' 'done' '. "$ROOT/bin/lib/x.sh"' > "$T/bin/a.sh"
h_assert_rc 1 lint

echo "── ② 先 source 再用：必须绿 ──"
printf '%s\n' '#!/usr/bin/env bash' '. "$ROOT/bin/lib/x.sh"' 'for r in a b; do' '  helper_fn "$r" || exit 1' 'done' > "$T/bin/a.sh"
h_assert_rc 0 lint

echo "── ③ 同文件函数先用后定，不带参数、单独一行的调用：必须红 ──"
printf '%s\n' '#!/usr/bin/env bash' 'local_fn' 'local_fn() { # 本地' '  :' '}' > "$T/bin/a.sh"
h_assert_rc 1 lint

echo "── ⑤ 2026-12-03 审查补的调用位置：每种都必须红 ──"
red() { # $1=说明 $2..=a.sh 的行（第一行之后）
  local what="$1"; shift
  printf '%s\n' '#!/usr/bin/env bash' "$@" > "$T/bin/a.sh"
  if lint; then H_FAIL=$((H_FAIL+1)); echo "  ❌ 没报：$what"; else H_PASS=$((H_PASS+1)); echo "  ✅ 报了：$what"; fi
}
red 'if ! fn（日报 / 周报的 fix_release_ok 形态）' 'if ! helper_fn x; then :; fi' '. "$ROOT/bin/lib/x.sh"'
red 'run_with_timeout <秒> fn（日报的 repo_fetch 形态）' 'run_with_timeout 120 helper_fn x || :' '. "$ROOT/bin/lib/x.sh"'
red 'while fn' 'while helper_fn; do break; done' '. "$ROOT/bin/lib/x.sh"'
red '{ fn; }' '{ helper_fn; } || :' '. "$ROOT/bin/lib/x.sh"'
printf '%s\n' '#!/usr/bin/env bash' 'ml_fn() { echo a' '  echo b' '}' > "$T/bin/lib/m.sh"
red '库里 `name() { 语句;` 跨多行的函数' 'ml_fn' '. "$ROOT/bin/lib/m.sh"'
red '同文件带尾随注释的单行函数' 'one_fn' 'one_fn() { :; }   # 注释'
mkdir -p "$T/bin/t"
printf '%s\n' '#!/usr/bin/env bash' 'helper_fn x' '. "$SELF_DIR/../lib/x.sh"' > "$T/bin/t/b.sh"
printf '%s\n' '#!/usr/bin/env bash' ': ok' > "$T/bin/a.sh"
if lint; then H_FAIL=$((H_FAIL+1)); echo "  ❌ 没报：\$SELF_DIR 相对路径 source 的库"; else H_PASS=$((H_PASS+1)); echo "  ✅ 报了：\$SELF_DIR 相对路径 source 的库"; fi
rm -f "$T/bin/t/b.sh"
# 对照：顺序对了必须绿（防止上面全红只是 lint 坏了、什么都报）
printf '%s\n' '#!/usr/bin/env bash' '. "$ROOT/bin/lib/x.sh"' 'if ! helper_fn x; then :; fi' 'run_with_timeout 120 helper_fn x || :' 'while helper_fn; do break; done' > "$T/bin/a.sh"
h_assert_rc 0 lint

echo "── ④ 全仓当前代码不误报 ──"
h_assert_rc 0 python3 "$ROOT/bin/test/lint-order.py" "$ROOT/bin"

rm -rf "$T"
h_summary
