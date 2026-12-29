#!/usr/bin/env bash
# 提交前自检。⚠️ **十项**（本文件是唯一权威；文档若与此不符以本文件为准）：
#  1. bash 语法（递归扫 bin/**/*.sh）
#  2. $VAR 紧跟多字节字符 —— bash 3.2（macOS 自带）会把多字节的首字节并进变量名，
#     报 "VAR?: unbound variable"。2026-08-18 一天内连踩五次，做成检查项。
#     用 python 做匹配：BSD grep -E 不支持 \x 转义，写正则会误报一片。
#  3. 依赖方向（核心层不得出现取数 / 投递 / 模型 / 状态目录）
#  4. 同名函数跨文件重复定义
#  5. bq query 直连收口（只允许 bin/lib/bq.sh）
#  6. printf 格式串里的字面 %（F22：只在运行时炸，bash -n 查不出）
#  7. 顶层「先用后定」（F24 同源：常量/函数定义晚于使用，报错常被 EXIT trap 吞成 0）
#  8. 纯函数断言（bin/test/run.sh）+ **全部**函数级夹具（bin/test/fn-*.sh，生产 shell 设置下）
#  9. ShellCheck（可选依赖，未安装则跳过，不影响退出码）
# 10. 过期论断 lint（已被订正的结论不得复活；文件里紧邻第 4 项——两者同源：
#     一个查重复代码、一个查重复论断，而论断的重复没有任何别的工具抓得到）
#
# ⚠️ 每加一项都要**双向测试**：①塞违规样本确认真的变红 ②在**当前全量代码**上确认不误报。
#    只做①不够——2026-08-24 加的「多传占位符」检查对正常设计也报，当轮就给使用方
#    发了误报告警卡（失效模式 F30）。⛔ 检查本身也不得走会触发 ERR trap 的路径。
#    一个不会红的检查项危险，一个乱红的检查项更危险——它会训练人忽略告警。
set -uo pipefail
SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
rc=0
# ⚠️ **必须递归**：早先只扫 "$SELF_DIR"/*.sh，于是 bin/lib/ 与 bin/test/ 下的新代码
# 完全不受任何检查——包括下面那条多字节变量 lint。实测第一个放进 bin/test/ 的脚本
# 就带着 `$SCRIPT（` 这种写法通过了自检，运行时才炸。
while IFS= read -r f; do
  [ "$(basename "$f")" = "check-scripts.sh" ] && continue
  bash -n "$f" || { echo "❌ 语法: ${f#"$SELF_DIR"/}"; rc=1; }
done < <(find "$SELF_DIR" -name '*.sh' -type f | sort)
python3 - "$SELF_DIR" <<'PY' || rc=1
import sys, re, pathlib
bad = 0
pat = re.compile(r'\$([A-Za-z_][A-Za-z0-9_]*)(?=[^\x00-\x7F])')
for f in sorted(pathlib.Path(sys.argv[1]).rglob('*.sh')):
    if f.name == 'check-scripts.sh':
        continue
    for n, line in enumerate(f.read_text(encoding='utf-8').splitlines(), 1):
        for m in pat.finditer(line):
            rel = f.relative_to(pathlib.Path(sys.argv[1]))
            print(f'❌ {rel}:{n} 变量紧邻多字节字符，需写成 ${{{m.group(1)}}}：{line.strip()[:70]}')
            bad = 1
sys.exit(bad)
PY
# ⚠️ 扫 bin/ 下**所有** .py，不写死文件名——2026-09-11 新增 fetch-issue-states.py 时
# 才发现这条只盯着 md2docx.py 一个文件（与第 1 项「必须递归」同一类遗漏）。
while IFS= read -r _py; do
  python3 -c "import ast,sys; ast.parse(open(sys.argv[1]).read())" "$_py" 2>/dev/null \
    || { echo "❌ Python 语法: ${_py#"$SELF_DIR"/}"; rc=1; }
done < <(find "$SELF_DIR" -name '*.py' -type f | sort)

# ── 3. 依赖方向 lint（change crash-perf-functional-core，design D5）───────────
# bash 没有编译器，这是「内层不知道外层」这条依赖规则在这门语言里**唯一能落地的强制形式**。
# 核心层出现取数 / 投递 / 模型调用 / 网络，或引用运行目录、状态目录变量，即失败。
# 跳过整行注释；行内注释的假阳性是刻意接受的代价——**假阴性（核心层偷读 $STATE）才是真风险**。
if [ -d "$SELF_DIR/lib/core" ]; then
  hits="$(grep -nE '^[^#]*(\bbq\b|lark-cli|claude |curl |firebase|\$STATE|\$ROOT|\$\{STATE|\$\{ROOT)' \
            "$SELF_DIR"/lib/core/*.sh 2>/dev/null || true)"
  if [ -n "$hits" ]; then
    echo "❌ 核心层出现外层依赖（应为纯函数，见 bin/lib/core/*.sh 顶部说明）："
    printf '%s\n' "$hits" | sed 's|^'"$SELF_DIR"'/|   |'
    rc=1
  fi
fi

# ── 4. 重复定义检测 ──────────────────────────────────────────────
# 同名函数出现在两个及以上文件即失败。豁免清单以**数据形式**集中在下面，
# 每项带一行理由——散落的 if 判断会让清单悄悄长大而无人察觉。
#   fail:deliver.sh      独立进程，不写 health 文件（投递失败不改变生成脚本的健康状态），语义不同
#   fail:crash-daily.sh  common.sh 缺失时的回落分支
#   fail:crash-weekly.sh 同上
#   say:install.sh       装机链路，与流水线运行时无关，本次未合并（不是「不该合并」）
#   say:update.sh        同上
#
# ⛔ **本项只比对生产文件，排除 bin/test/**（2026-09-05）。理由是结构性的，不是图省事：
#    本项的判据是「共享函数应收口到 bin/lib/」，而夹具里的函数**本来就不该被收口**——
#    它们是桩与局部助手（`json_only(){ cat; }` 注释明写「夹具里退化为直通」、
#    `note_new` 是副作用记录器、`mk`/`probe`/`ok`/`bad` 是各夹具自己的打印助手）。
#    把 bin/test/ 一并比对的结果是**这一项长期常红 6 条**，而常红等于没有：
#    2026-09-05 一天三次部署，每次都看见同一条 ❌，新旧无从分辨。
#    ⚠️ 一个不会红的检查项危险，一个乱红的检查项更危险——它会训练人忽略告警（本文件开头原话）。
# ⚠️ 代价要说清：夹具**照抄**生产函数（而非 h_load 抽取）这种情况本项不再报。
#    但本项只比名字不比函数体，本来也分辨不了「桩」与「照抄」——那属于测试质量，
#    另有 bin/test/harness.sh 的 h_load 约定负责，不该由重名检查兼职。
# ⚠️ 递归扫描的其余各项（语法 / 多字节 lint / 先用后定 …）**仍然覆盖 bin/test/**，此处只改本项。
dup="$(
  { for f in $(find "$SELF_DIR" -name '*.sh' -type f -not -path '*/test/*' | sort); do
      grep -oE '^[a-zA-Z_][a-zA-Z0-9_]*\(\)' "$f" | tr -d '()' | sed "s|\$|	${f#"$SELF_DIR"/}|"
    done; } | grep -vE '^(fail	(deliver|crash-daily|crash-weekly)\.sh|say	(install|update)\.sh)$' \
  | awk -F'\t' '{n[$1]=n[$1]" "$2; c[$1]++} END{for(k in c) if(c[k]>1) print "   " k ": " n[k]}' | sort
)"
if [ -n "$dup" ]; then
  echo "❌ 同名函数在多个文件中重复定义（共享函数应收口到 bin/lib/）："
  printf '%s\n' "$dup"
  rc=1
fi

# ── 10. 过期论断 lint（2026-09-05）─────────────────────────────
# 起因：「Android 未采用提交约定、fix_commit 恒 null」这条结论 2026-09-01 已被订正
# （改扫描器后反扫从 0 条变 6 条），但它在仓库里留了**三份拷贝**：crash-daily.sh 的渲染、
# INSTALL.md 的已知限制、crash-weekly.sh 的变化摘要。09-05 修了前两处、**漏了第三处**，
# 直到事后搜索才发现——而那一处最贵：L2 跑了扫描器、拿到了 4 条 Android 命中，然后扔掉。
#
# ⛔ 跨文件的重复**论断**（不是重复代码）没有任何工具抓得到：它们措辞各异、散在注释与文档里，
#    订正一处不会让其余几处报错，只会让它们静默地继续指导代码。
# ⚠️ 这条 lint 的能力边界要说清：它只认**登记在册的**过期论断，认不出没登记的。
#    它防的是「同一条已知错误结论再次复活」，不是「发现新的错误结论」。
# 清单以数据形式集中，每条带订正日期与订正依据——散落的 grep 会让清单悄悄长大而无人察觉。
#   2026-09-01 订正｜Android 未采用 Crashlytics issue id 提交约定 / fix_commit 恒 null
#     依据：改扫描器后两仓反扫 0 → 6 条；2026-09-05 在生产机业务仓复核 Android 近 90 天 4 条
#     ⚠️ 允许出现的语境：**明确标注为已订正**的说明文字（含「已订正」「过期结论」字样的行）
#   2026-09-07 订正｜未回填的 __*_URL__ 占位符不会被当成真链接展示 / 不会挂空链接
#     依据：实测飞书把 [完整报告](__REPORT_URL__) 渲染成 http://__report_url__ 死链；
#           同文件 LEDGER_TL_DEDUP 段早已写着「会作为死链永久留在台账里（实测已污染 18 行）」
#     ⚠️ 兜底在 deliver.sh 的 strip_unfilled_links()（卡片出门唯一隘口），⛔ 不得因此结论撤掉
#   2026-09-07 订正｜ios_ids/android_ids 长期为空数组 / L1 的新增判定已经死了
#     依据：生产 daily-snapshot.json 实测 android_ids 8 条，当日摘要行报出「新增 1 个」
#     ⚠️ 真实缺陷不是「死了」而是「只有两态」——按旧结论行事会去删告警，而正解是补回归分列
stale_claims="$(
  find "$SELF_DIR" -name '*.sh' -type f | sort | while IFS= read -r f; do
    rel="${f#"$SELF_DIR"/}"
    case "$rel" in (check-scripts.sh) continue;; esac
    # ⛔ `|| true` 不可省：grep 无匹配返回 1，而无匹配是正常路径（F31）。
    grep -nE 'Android (未采用|无此约定|无 issue ID)|fix_commit 恒 (为 )?null' "$f" \
      | grep -vE '已订正|过期结论|旧结论|原为' | sed "s|^|   ${rel}:|" || true
    grep -nE 'ios_ids/android_ids .*长期为空|新增判定 ?实际(已经)?死了' "$f" \
      | grep -vE '已订正|过期结论|旧结论|原为' | sed "s|^|   ${rel}:|" || true
    grep -nE '占位符不会被当成真链接|不会挂空链接' "$f" \
      | grep -vE '已订正|过期结论|旧结论|原为' | sed "s|^|   ${rel}:|" || true
  done
  # 文档同样要扫：INSTALL.md 那份拷贝就在文档里
  for d in "$SELF_DIR"/INSTALL.md; do
    [ -f "$d" ] || continue
    grep -nE 'Android (未采用|无此约定|无 issue ID)|fix_commit 恒 (为 )?null' "$d" \
      | grep -vE '已订正|过期结论|旧结论|原为' | sed "s|^|   INSTALL.md:|" || true
  done
)"
if [ -n "$stale_claims" ]; then
  echo "❌ 出现已登记的过期论断（结论已被订正，此处仍在按旧结论行事）："
  printf '%s\n' "$stale_claims"
  echo "   订正依据见 bin/scan-fix-commits.sh 顶部注释；若确为「说明旧结论」的文字，请带上「已订正 / 过期结论」字样"
  rc=1
fi

# ── 5. bq 直连收口 lint（findings F1/F5 的护栏）──────────────────
# `bq query` 只允许出现在 bin/lib/bq.sh（bqq，全仓唯一取数通道）。直连会绕过
# CRASH_REPORT_BQ_CACHE，在等价性验收的「冻结面」上开洞——F5 实测：没有这条 lint，
# 每个照着旧写法新增的取数函数都在扩大缺口（9 处 → 10 处）。豁免清单（带理由）：
#   install.sh  装机自检探活，跑在 STATE 尚未建立时，且探活本就不该吃缓存
bq_direct="$(
  find "$SELF_DIR" -name '*.sh' -type f | sort | while IFS= read -r f; do
    rel="${f#"$SELF_DIR"/}"
    # 模式带前导 (：bash 3.2 在 $( ) 里会把 case 模式的裸 ) 当成命令替换终点，当场语法炸
    case "$rel" in (lib/bq.sh|install.sh|check-scripts.sh) continue;; esac
    grep -nE '^[^#]*\bbq query\b' "$f" | sed "s|^|   ${rel}:|" || true
  done
)"
if [ -n "$bq_direct" ]; then
  echo "❌ bq query 直连（应走 bin/lib/bq.sh 的 bqq，否则绕过等价性验收缓存）："
  printf '%s\n' "$bq_direct"
  rc=1
fi

# ── 6. printf 格式串里的字面 % ───────────────────────────────────
# 中文报告文案里百分比极常见（「覆盖 96.6%」「Android 0%」），写进 printf 的**格式串**
# 会被当成格式符，报 invalid format character——⚠️ **只在运行时炸**，且触发 ERR trap 发告警。
# `bash -n` 查不出（格式串语法合法），2026-08-24 实测让一次整跑在取数 5 分钟后作废（F22）。
# 修法：含字面 % 的文案走 `printf '%s\n' "…"`，不放进格式串。
python3 - "$SELF_DIR" <<'PY' || rc=1
import sys, re, pathlib
bad = 0
# 合法的转换说明符与 %%，其余的 % 视为字面量
ok = re.compile(r'%%|%[-+ #0-9.*]*[diouxXeEfgGaAcsbq]')
for f in sorted(pathlib.Path(sys.argv[1]).rglob('*.sh')):
    if f.name == 'check-scripts.sh':
        continue
    for n, line in enumerate(f.read_text(encoding='utf-8').splitlines(), 1):
        for m in re.finditer(r"printf\s+'([^']*)'", line):
            if '%' in ok.sub('', m.group(1)):
                rel = f.relative_to(pathlib.Path(sys.argv[1]))
                print(f'❌ {rel}:{n} printf 格式串含字面 %，改用 printf \'%s\\n\' "…"：{line.strip()[:70]}')
                bad = 1
sys.exit(bad)
PY

# ── 7. 顶层「先用后定」────────────────────────────────────────────
# bash 顺序执行，声明与使用隔着几百行时没有任何工具在守。2026-08-24 一天内同类错误四次
# （DD_TOP_N / dd_fetch / WOW_CUT / awk 列序），⚠️ **全都不报错或报错被吞**：
#   · 常量先用后定 → unbound variable，退出码曾被 EXIT trap 吞成 0（失效模式 F24）
#   · 函数先用后定 → command not found，被 `|| true` 吞掉 → 空产物 + rc=0
# 只看顶层引用（函数体内前向引用合法），跳过 ${VAR:-默认} 与 trap 体。
if [ -f "$SELF_DIR/test/lint-order.py" ]; then
  python3 "$SELF_DIR/test/lint-order.py" "$SELF_DIR" || rc=1
fi

# ── 8. 纯函数断言 ────────────────────────────────────────────────
if [ -x "$SELF_DIR/test/run.sh" ]; then
  bash "$SELF_DIR/test/run.sh" || rc=1
fi
# 函数级回归：跑在**生产 shell 设置**下（set -euo pipefail + errtrace + ERR trap）。
# ⛔ 与上面的纯函数断言不是一回事：那些验「输入→输出」，这些验「过程中有没有踩 ERR trap」。
#    2026-08-24 实测：`grep -o` 无匹配返回 1，普通夹具测出 rc=0 一切正常，
#    生产里每次成功渲染都触发一次 ERR trap → 发告警卡（失效模式 F31）。
#    详见 docs/CLAUDE-测试盲区.md。
#
# ⛔ **扫全部 `fn-*.sh`，不写死文件名**（2026-09-05）。原先只挂 `fn-regression.sh` 一个，
#    而 `bin/test/` 下另有 8 个夹具、共 77 条断言**从来没被验收链执行过**——
#    写完即失效，与「一个不会红的检查项」等价。⚠️ 它们全部离线、秒级、当时全绿，
#    没被跑纯粹是因为这行写死了一个文件名，新增夹具要靠人记得回来改。
# ⚠️ 逐个判退出码，不写 `for f in …; do bash "$f"; done || rc=1`：后者只保留最后一个的退出码。
# ⛔ **跳过不是通过**（2026-09-21）：`fn-fetch-events-mcp.sh` 在缺 PyYAML 的机器上
#    会自己跳过，而它覆盖的正是 429 退避、取不到不落盘这些最危险的分支。
#    夹具原本打一行 ℹ️ 就 exit 0，混在一片 ✅ 里**看起来像通过了**——
#    与 F51「一个不会红的检查项」和盲区⑥ 是同一回事。
#    约定：夹具用**退出码 77** 自述「缺依赖、跳过」，这里单独计数并在末尾报出来。
_FX_SKIPPED=0
_FX_SKIPPED_NAMES=""
# 4 个一起跑（逐个跑要几分钟）：各写各的输出和退出码，全部跑完再按文件名顺序打印、判定，输出不会混在一起。
# ⛔ 没有退出码 = 没跑完，算失败，不当通过。
_FX_OUT="$(mktemp -d)"
printf '%s\0' "$SELF_DIR"/test/fn-*.sh \
  | xargs -0 -n 1 -P 4 bash -c 'n="$1/${2##*/}"; bash "$2" > "$n.out" 2>&1; echo $? > "$n.rc"' _ "$_FX_OUT"
for _fx in "$SELF_DIR"/test/fn-*.sh; do
  [ -f "$_fx" ] || continue
  _fxn="$_FX_OUT/$(basename "$_fx")"
  cat "$_fxn.out" 2>/dev/null
  _fxrc="$(cat "$_fxn.rc" 2>/dev/null || true)"
  if [ -z "$_fxrc" ]; then
    echo "❌ $(basename "$_fx") 没跑完"; rc=1
  elif [ "$_fxrc" = 77 ]; then
    _FX_SKIPPED=$((_FX_SKIPPED + 1))
    _FX_SKIPPED_NAMES="${_FX_SKIPPED_NAMES}${_FX_SKIPPED_NAMES:+ }$(basename "$_fx")"
  elif [ "$_fxrc" != 0 ]; then
    echo "❌ $(basename "$_fx") 退出码 ${_fxrc}"; rc=1
  fi
done
rm -rf "$_FX_OUT"

# ⛔ 夹具里**不得出现 `exit 0`**（2026-09-21，仍属第 8 项，不新增检查项）。
#    唯一合法的结尾是 `h_summary`（它按失败数给退出码）。一个提前的 `exit 0`
#    就是「静默跳过」，而 check-scripts 会把它记成通过——本轮之前
#    fn-fetch-events-mcp.sh 正是这样把 429 退避等分支藏了起来（盲区⑥）。
#    缺依赖要跳过就 `exit 77`，上面的循环会单独计数并报出来。
# ⚠️ 实测基线：本行加入时全仓 fn-*.sh 命中 **0 处**，零误报。
# ⚠️ 若将来桩脚本的 heredoc 里真的需要 `exit 0`，这条会误报——那时改判据，别删检查。
# ⛔ grep 无匹配返回 1，必须 || true（F31）。
_bad_exit="$(grep -nE '^[[:space:]]*exit 0([[:space:]]|$)' "$SELF_DIR"/test/fn-*.sh 2>/dev/null || true)"
if [ -n "$_bad_exit" ]; then
  echo "❌ 夹具里出现 \`exit 0\`——⛔ 跳过要用 exit 77，否则会被记成通过："
  printf '%s\n' "$_bad_exit" | sed 's/^/     /'
  rc=1
fi

# ── 9. ShellCheck（可选依赖）─────────────────────────────────────
# 生产机是无人值守的 Mac mini，不该为开发期工具多一项装机步骤。
# 未安装 → 跳过并提示，**不影响退出码**；已安装 → 计入。
if command -v shellcheck >/dev/null 2>&1; then
  sc="$(find "$SELF_DIR" -name '*.sh' -type f -print0 | xargs -0 shellcheck -S warning 2>&1 || true)"
  if [ -n "$sc" ]; then
    echo "⚠️ ShellCheck 报告（首 20 行）："; printf '%s\n' "$sc" | head -20
    SC_COUNT="$(printf '%s\n' "$sc" | grep -cE '^In .* line [0-9]+:' || true)"
    echo "   共 ${SC_COUNT} 处。首次接入若数量大，先记录再分批清理，不阻塞本轮（见 change findings）"
  fi
else
  echo "ℹ️ 未安装 shellcheck，跳过静态检查（可选依赖，不影响退出码）"
fi
# ⛔ 跳过必须在「全部通过」**之前**报出来，否则读的人只会看见最后那行 ✅。
if [ "$_FX_SKIPPED" -gt 0 ]; then
  echo "⚠️ ${_FX_SKIPPED} 个夹具被跳过（缺依赖）：${_FX_SKIPPED_NAMES}"
  echo "   ⛔ 跳过不是通过——它们覆盖的分支本轮**没有任何验证**。装依赖的办法见夹具头部注释"
fi
[ $rc -eq 0 ] && echo "✅ 全部通过"
exit $rc
