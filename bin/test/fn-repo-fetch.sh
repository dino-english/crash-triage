#!/usr/bin/env bash
# bin/lib/repo.sh 的两个判据：
#   repo_fetch      业务仓库逐个远端 fetch，远端配了 tagOpt=--no-tags 的不拉 tag
#   fix_release_ok  fix-release-status.sh 的成败判据：退出码 + 产物逐条带 release_check
#
# 起因（2026-12-03）：
#   ① 开发机的 iOS 仓库同时配了 origin（打包机 runner 改写的副本）和 super（dinoclass），两边同名 tag
#      指向不同提交，`fetch --all --tags` 报 would clobber existing tag，本机周报在「同步仓库」退出。
#      命令行上的 --tags 会盖掉 tagOpt，所以只改仓库配置不够，脚本要逐个远端按配置拉。
#   ② fix-release-status.sh 的 rc=2 既是「有一端取数失败、文件照写」，也是 bash 语法错（一行没执行）。
#      调用方只看退出码，会把调用前的反扫结果当成判定结果，周报静默退回只比时间的两态。
ROOT="${CRASH_REPORT_ROOT:-$(cd "$(dirname "$0")/../.." && pwd)}"
. "$ROOT/bin/test/harness.sh"

h_load "$ROOT/bin/lib/repo.sh" repo_fetch fix_release_ok

T="$(mktemp -d)"
g() { git -c user.email=t@t -c user.name=t -c init.defaultBranch=main -c advice.detachedHead=false "$@"; }
# 上游仓库：一个提交 + 附注 tag v1。作者不同 → 同样内容、不同 SHA（模拟 runner 改写身份）
mkup() { # $1=目录 $2=作者名
  g init -q "$1"; echo x > "$1/f"; g -C "$1" add f
  GIT_AUTHOR_NAME="$2" GIT_COMMITTER_NAME="$2" g -C "$1" commit -qm c1
  g -C "$1" tag -a v1 -m v1
}
mkup "$T/super" real
mkup "$T/origin" rewritten
SUPER_V1="$(git -C "$T/super" rev-parse 'v1^{commit}')"

# 开发机形状：两个远端
g clone -q "$T/super" "$T/dev"
g -C "$T/dev" remote rename origin super
g -C "$T/dev" remote add origin "$T/origin"

echo "── ① 对照：两个远端同名 tag 不同提交，origin 没设 tagOpt ──"
# 本夹具必须先能复现冲突，否则 ② 的通过说明不了任何事
h_assert_rc 1 repo_fetch "$T/dev"

echo "── ② origin 设 tagOpt=--no-tags：tag 只从 super 拉，origin 的分支照拉 ──"
g -C "$T/dev" config remote.origin.tagOpt --no-tags
h_assert_silent repo_fetch "$T/dev"
h_assert_eq "$SUPER_V1" "$(git -C "$T/dev" rev-parse 'v1^{commit}')" "v1 指向 super 的提交"
h_assert_eq "ok" "$(git -C "$T/dev" rev-parse -q --verify refs/remotes/origin/main >/dev/null && echo ok)" "origin 的分支已拉到"

echo "── ③ 日报机形状：单远端、没设 tagOpt，新 tag 照样拉到 ──"
g clone -q "$T/super" "$T/prod"
g -C "$T/super" tag -a v2 -m v2
h_assert_silent repo_fetch "$T/prod"
h_assert_eq "ok" "$(git -C "$T/prod" rev-parse -q --verify 'refs/tags/v2' >/dev/null && echo ok)" "上游新打的 v2 已拉到"

echo "── ④ 远端拉不到：非零 ──"
g -C "$T/prod" remote set-url origin "$T/不存在"
h_assert_rc 1 repo_fetch "$T/prod"

echo "── ④b 按生产的调用形态跑（set -e + errtrace + ERR trap）：成功、失败都不得触发 ERR trap ──"
# h_assert_rc 只开 set -uo pipefail；这里用 h_run 补上生产设置，并照抄两处调用方的写法（2026-12-03 审查）
h_load "$ROOT/bin/lib.sh" run_with_timeout
like_weekly() { repo_fetch "$1" || echo "FETCH_FAIL"; }                                  # crash-weekly.sh 同步仓库
like_daily() { run_with_timeout 30 repo_fetch "$1" >/dev/null 2>&1 || echo "FETCH_FAIL"; }  # crash-daily.sh 反扫前
# ⚠️ ERR trap 写标记文件，不往 stderr 打：日报形态照抄了 `>/dev/null 2>&1`，打 stderr 会被吞掉，
#    而生产里 ERR trap 是直接发告警卡、不受重定向影响（初版用 h_run 测，去掉 trap - ERR 照样全绿）。
ERR_MARK="$(mktemp)"
err_hit() { # $1..=命令 → 生产设置下跑，触发过 ERR trap 就输出 hit
  rm -f "$ERR_MARK"
  ( set -euo pipefail; set -o errtrace; trap 'touch "$ERR_MARK"' ERR; "$@" ) >/dev/null 2>&1 || true
  if [ -e "$ERR_MARK" ]; then echo hit; fi
}
h_assert_eq "FETCH_FAIL" "$(like_weekly "$T/prod" 2>/dev/null)" "周报形态：远端拉不到 → 走 || fail"
h_assert_eq "FETCH_FAIL" "$(like_daily "$T/prod")" "日报形态（后台子 shell + 超时包装）：远端拉不到 → 走 ||"
h_assert_eq "" "$(like_daily "$T/dev")" "日报形态：双远端 + tagOpt 正常拉完"
for c in "like_weekly $T/prod" "like_weekly $T/不是仓库" "like_daily $T/prod" "like_daily $T/不是仓库" "like_daily $T/dev"; do
  # shellcheck disable=SC2086
  h_assert_eq "" "$(err_hit $c)" "不触发 ERR trap：${c%% *} ${c##*/}"
done
rm -f "$ERR_MARK"
rm -rf "$T"

echo "── ⑤ fix_release_ok：退出码 + 产物逐条带 release_check ──"
F="$(mktemp -d)"
printf '%s' '{"mapped":{"a":{"status":"fixed","release_check":"ok"},"b":{"status":"fixed","release_check":"unavailable"}}}' > "$F/full.json"
printf '%s' '{"mapped":{"a":{"status":"fixed"},"b":{"status":"fixed","release_check":"ok"}}}' > "$F/scan.json"
printf '%s' '{"mapped":{}}' > "$F/empty.json"
h_assert_rc 0 fix_release_ok 0 "$F/full.json"
h_assert_rc 0 fix_release_ok 2 "$F/full.json"
h_assert_rc 0 fix_release_ok 0 "$F/empty.json"
# ⛔ 下面三条是本判据存在的理由：rc=2 但产物是调用前的反扫结果 / 产物没写出来 / 子脚本自己崩了
h_assert_rc 1 fix_release_ok 2 "$F/scan.json"
h_assert_rc 1 fix_release_ok 2 "$F/不存在.json"
h_assert_rc 1 fix_release_ok 1 "$F/full.json"
rm -rf "$F"

echo "── ⑥ 业务仓库 fetch 一律走 repo_fetch ──"
# ⛔ `fetch --all --tags` 在双远端仓库上必然 clobber；新代码再这么写要当场红
bad="$(grep -rnE 'fetch[^#]*--all[^#]*--tags|fetch[^#]*--tags[^#]*--all' "$ROOT/bin" --include='*.sh' \
  | grep -vE '^[^:]+:[0-9]+:[[:space:]]*#' | grep -v 'fn-repo-fetch.sh' || true)"
if [ -z "$bad" ]; then H_PASS=$((H_PASS+1)); echo "  ✅ bin/ 下没有 fetch --all --tags"
else H_FAIL=$((H_FAIL+1)); echo "  ❌ 还有 fetch --all --tags，改用 repo_fetch："; printf '%s\n' "$bad" | sed 's/^/     /'; fi

h_summary
