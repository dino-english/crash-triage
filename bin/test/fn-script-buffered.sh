#!/usr/bin/env bash
# 跑批用到的 bash 脚本必须整段包进 `{ … exit; }`，启动时整个读进内存（CLAUDE.md「跑批期间不得改 bin/**」）。
#
# 为什么：bash 按字节偏移边读边执行。没包的脚本在跑批中被**原地覆写**（`>` 重定向、原地保存的编辑器），
# 运行中的进程会从旧偏移处读新内容，报出与改动无关的错误，甚至执行拼接出来的逻辑（失效模式 F23）。
# 包进 `{ … exit; }` 后，bash 要先读完整个复合命令才开始执行；末尾的 `exit` 保证执行完不再往下读。
# 以前只靠 Claude Code 钩子（guard.py R1）拦，人在终端里操作不经过钩子。
# （`git pull`、`sed -i` 是换新文件，运行中的进程读的仍是旧文件，本来就不错位。）
#
# 四段：① 机制本身（双向：没包的会读到新内容，包了的不会）
#       ② 下面清单里每个脚本都包了
#       ③ bin/ 顶层新出现的脚本必须登记：要么进 WRAPPED，要么进 EXEMPT 并写理由
#       ④ 清单里的脚本调用的子脚本（任意目录）也必须在清单里——放在 bin/test/ 下的子脚本靠这段兜住
ROOT="${CRASH_REPORT_ROOT:-$(cd "$(dirname "$0")/../.." && pwd)}"
. "$ROOT/bin/test/harness.sh"

# 跑批（L0 / L1 / L2）过程中会被执行的 bash 脚本，以及会长时间手动跑的 diag-backfill.sh
WRAPPED=(
  bin/crash-daily.sh bin/crash-weekly.sh bin/diag-hourly.sh
  bin/deliver.sh bin/alert.sh bin/issue-pages.sh
  bin/fetch-snapshot.sh bin/fetch-snapshot-bq.sh
  bin/fix-release-status.sh bin/scan-fix-commits.sh bin/render-ledger.sh
  bin/diag-backfill.sh
  bin/test/assert-artifacts.sh bin/test/assert-fact-cache.sh
)
# 不包的顶层脚本：被 source 的库，或只由人手动跑、不在跑批里的工具
EXEMPT=(
  bin/lib.sh            # 被 source，不单独执行
  bin/install.sh        # 装机时手动跑一次
  bin/setup.sh          # 装机 / update.sh 拉完代码后跑，运行时间秒级
  bin/update.sh         # 部署时手动跑；git pull 换新文件，不会让它自己错位
  bin/check-scripts.sh  # 开发自检
)

echo "── ① 机制：原地覆写运行中的脚本 ──"
T="$(mktemp -d)"
# 脚本先阻塞在读 fifo 上；测试趁这时原地覆写脚本，再放行，看它接着执行的是旧内容还是新内容。
# ⚠️ 中间必须垫 64 KB 注释：bash 按块读脚本（缓冲约 8 KB），小文件一次就整个进了缓冲区，
#    原地覆写碰不到它，对照组会假装「没包也安全」（初版就是这样，对照组没红）。真实的入口脚本都远大于缓冲区。
PAD="$(awk 'BEGIN{for(i=0;i<1024;i++) printf "# %060d\n", i}')"
probe() { # $1=wrap|bare → stdout：脚本放行后打印的内容
  local f="$T/p-$1.sh" fifo="$T/fifo-$1" open="" close=""
  [ "$1" = wrap ] && { open="{"; close=$'exit\n}'; }
  rm -f "$fifo"; mkfifo "$fifo"
  local ready="$T/ready-$1"; rm -f "$ready"
  printf '#!/bin/bash\n%s\n: > "%s"\nread -r _ < "%s"\n%s\necho OLD-1\necho OLD-2\n%s\n' "$open" "$ready" "$fifo" "$PAD" "$close" > "$f"
  /bin/bash "$f" > "$T/out-$1" 2>&1 &
  local pid=$!
  # 等脚本走到读 fifo 之前的就绪标记（⚠️ 不能用 lsof 判：卡在打开 fifo 时文件还没打开，lsof 看不到）；最多等 5 秒
  local i=0
  while [ "$i" -lt 50 ] && [ ! -e "$ready" ] && kill -0 "$pid" 2>/dev/null; do sleep 0.1; i=$((i+1)); done
  # 原地覆写（同一个 inode，`>` 截断再写）：同样的前缀，后面换成 NEW
  printf '#!/bin/bash\n%s\n: > "%s"\nread -r _ < "%s"\n%s\necho NEW-1\necho NEW-2\n%s\n' "$open" "$ready" "$fifo" "$PAD" "$close" > "$f"
  # 写 fifo 放后台：脚本若在打开 fifo 之前就退出，前台写会永远卡住、把 check-scripts 挂死
  echo go > "$fifo" &
  local wp=$!
  wait "$pid" 2>/dev/null || true
  kill "$wp" 2>/dev/null || true
  wait "$wp" 2>/dev/null || true
  tr '\n' ' ' < "$T/out-$1"
}
bare="$(probe bare)"
wrap="$(probe wrap)"
# 双向：没包的必须读到新内容（证明本夹具能复现错位，不是一条永远通过的断言）
h_assert_contains "$bare" "NEW-1" "对照组：没包的脚本被原地覆写后执行了新内容"
h_assert_eq "OLD-1 OLD-2 " "$wrap" "包进 { … exit; } 的脚本被原地覆写后仍执行旧内容"
rm -rf "$T"

echo "── ② 清单里的脚本都包了 ──"
for rel in "${WRAPPED[@]}"; do
  f="$ROOT/$rel"
  # 开头的注释块（含文件级 shellcheck 指令）留在 { 之前：指令写在复合命令前面才管得到整段
  first="$(awk 'NR > 1 && !/^[[:space:]]*(#|$)/ { print; exit }' "$f")"
  tail2="$(tail -n 2 "$f" | tr '\n' '|')"
  case "$first" in
    "{"|"{ "*) h_assert_eq "exit|}|" "$tail2" "$rel 末尾是 exit 和 }" ;;
    *) H_FAIL=$((H_FAIL+1)); echo "  ❌ $rel 第一条命令不是 {（实际：${first:0:60}）" ;;
  esac
done

echo "── ③ 顶层脚本都已登记 ──"
for f in "$ROOT"/bin/*.sh; do
  rel="bin/${f##*/}"
  hit=0
  for x in "${WRAPPED[@]}" "${EXEMPT[@]}"; do [ "$x" = "$rel" ] && hit=1; done
  if [ "$hit" = 1 ]; then H_PASS=$((H_PASS+1))
  else H_FAIL=$((H_FAIL+1)); echo "  ❌ $rel 未登记：跑批会执行它就包进 { … exit; } 并加进 WRAPPED，否则加进 EXEMPT 写明理由"; fi
done
echo "  （顶层 $(ls "$ROOT"/bin/*.sh | wc -l | tr -d ' ') 个脚本已逐个核对登记）"

echo "── ④ 清单里的脚本调用的子脚本都在清单里 ──"
# 取 $ROOT/… 或 $SELF_DIR/… 形式的 .sh 引用，去掉注释行和 source 行；bin/lib* 是库（source 时整文件读入，不受影响）
n_ref=0
for rel in "${WRAPPED[@]}"; do
  refs="$(grep -vE '^[[:space:]]*#' "$ROOT/$rel" \
    | grep -vE '(^|[;&|[:space:]])(\.|source)[[:space:]]+"?\$' \
    | grep -oE '\$\{?(ROOT|SELF_DIR)\}?/(bin/)?[A-Za-z0-9_/.-]+\.sh' || true)"
  while IFS= read -r ref; do
    [ -n "$ref" ] || continue
    sub="bin/${ref#*/bin/}"; case "$ref" in *'/bin/'*) ;; *) sub="bin/${ref#*/}";; esac
    case "$sub" in bin/lib.sh|bin/lib/*) continue;; esac
    n_ref=$((n_ref+1))
    hit=0
    for x in "${WRAPPED[@]}"; do [ "$x" = "$sub" ] && hit=1; done
    if [ "$hit" = 1 ]; then H_PASS=$((H_PASS+1))
    else H_FAIL=$((H_FAIL+1)); echo "  ❌ $rel 调用了 ${sub}，它不在 WRAPPED 里：包进 { … exit; } 并登记"; fi
  done <<< "$refs"
done
# ⛔ 一条引用都没抓到说明正则失效了，不能当通过
if [ "$n_ref" -gt 0 ]; then echo "  （核对了 $n_ref 处子脚本调用）"
else H_FAIL=$((H_FAIL+1)); echo "  ❌ 一处子脚本调用都没抓到——反查正则失效"; fi

h_summary
