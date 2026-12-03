#!/usr/bin/env bash
# 业务仓库相关的共享判据，由 crash-daily.sh / crash-weekly.sh / setup.sh source。
# ⚠️ 单独成文件而不放进 lib.sh：周报要在「同步仓库」就用 repo_fetch，而 lib.sh 一提前加载，
#    step() 就会更早开始写审计事件，run.start 不再是第一条（2026-12-03 审查）。
# 业务仓库 fetch：逐个远端拉，远端配了 tagOpt=--no-tags 的只拉分支、不拉 tag，其余照旧 --tags --prune。
# ⛔ 不直接写 `fetch --all --tags`：命令行上的 --tags 会盖掉 tagOpt。开发机的 iOS / Android 同时配了
#    origin（打包机 runner 改写的副本）和 super（dinoclass），两边同名 tag 指向不同提交，--all --tags 必然报
#    would clobber existing tag、整步失败（2026-12-03 本机周报卡在「同步仓库」）。给 origin 设 tagOpt=--no-tags
#    后 tag 只从 super 拉。日报机只有一个远端、没设 tagOpt，效果与 `fetch --all --tags --prune` 相同。
# 返回：每个远端都试一遍，任一失败则非零（与 --all 一致）。
# ⚠️ 与 --all 在多远端时不完全相同：不认 remote.<名>.skipFetchAll，远端按 `git remote` 的字母序而非配置顺序。
#    只影响开发机（日报机只有一个远端）。
repo_fetch() { # $1=仓库目录
  local d="$1" r opt remotes rc=0
  remotes="$(trap - ERR; git -C "$d" remote)" || return 1
  for r in $remotes; do
    opt="$(trap - ERR; git -C "$d" config --get "remote.$r.tagOpt" || true)"
    if [ "$opt" = "--no-tags" ]; then
      git -C "$d" fetch --prune --quiet "$r" || rc=1
    else
      git -C "$d" fetch --tags --prune --quiet "$r" || rc=1
    fi
  done
  return "$rc"
}

# fix-release-status.sh 的成败判据（日报、周报共用）：退出码为 0，或 2（「有一端取数失败、文件照写」），
# **并且**产物里每条修复都带 release_check，才算写出来了。
# ⛔ 只看退出码不够：bash 语法错（例如脚本正被原地覆写、结尾还没写全）也是 rc=2，此时一行没执行，
#    产物还是调用前的反扫结果；周报下游把缺 release_check 当成「判定可得」，静默退回只比时间的两态（2026-12-03 审查）。
fix_release_ok() { # $1=退出码 $2=产物 fixmap.json → 0 = 可用
  case "$1" in 0|2) ;; *) return 1;; esac
  jq -e '(.mapped // {}) | all(.[]; has("release_check"))' "$2" >/dev/null 2>&1 || return 1
}
