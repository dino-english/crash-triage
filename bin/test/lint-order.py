#!/usr/bin/env python3
"""顶层「先用后定」检测。

bash 顺序执行，声明与使用隔着几百行时没有任何工具在守。2026-08-24 一天内同类错误四次
（DD_TOP_N / dd_fetch / WOW_CUT / …），⚠️ 表现各不相同且**全都不报错或报错被吞**：
  · 常量先用后定 → `unbound variable`，退出码曾被 EXIT trap 吞成 0（F24）
  · 函数先用后定 → `command not found`，被 `|| true` 吞掉 → 空产物 + rc=0

判定范围：
  ⚠️ 只看**顶层**引用——函数体内互相引用与定义顺序无关（合法，运行时才解析）。
  ⚠️ 跳过 ${VAR:-x} / ${VAR:+x} / ${VAR:?x}：那是「显式允许未设置」，不是先用后定。
  ⚠️ 跳过 trap/alias 单引号体：它们的执行时机与所在行无关。
"""
import re, sys, pathlib

ASSIGN = re.compile(r'^([A-Z][A-Z0-9_]*)=')
# ⚠️ `{` 后面允许尾随注释（2026-09-17）：本仓库几乎每个函数都写成 `f() { # $1=…`，
#    而原正则要求 `{` 后直接换行 —— 实测 268 个函数定义里**只认得出 98 个，63% 完全看不见**。
#    后果有两层：①那 170 个函数的先用后定从来没被检查过（当天就踩了 internal_note）；
#    ②它们的函数体被当成顶层扫描，`in_func` 的排除形同虚设，不误报纯属运气。
FUNC_S = re.compile(r'^([a-z_][a-z0-9_]*)\(\)\s*\{\s*(?:#.*)?$')
FUNC_1 = re.compile(r'^([a-z_][a-z0-9_]*)\(\)\s*\{.*\}\s*(?:#.*)?$')   # 单行函数（2026-12-03：允许尾随注释）
# `name() { 语句; …` 跨多行（2026-12-03）：只登记「在这一行定义」，⛔ 不算函数体范围——
#    它们不一定以列 0 的 `}` 收尾，按 `}` 找结尾会把后面的顶层代码吞进函数体、反而漏检。函数体照旧按顶层扫。
FUNC_M = re.compile(r'^([a-z_][a-z0-9_]*)\(\)\s*\{')
CALL_KW = re.compile(r'\b(?:elif|while|until|time|run_with_timeout\s+\S+)\s+(?:!\s+)?([a-z_][a-z0-9_]{2,})(?=[\s);]|$)')
VAR_USE = re.compile(r'\$\{([A-Z][A-Z0-9_]*)\}|\$([A-Z][A-Z0-9_]*)')
VAR_DEF = re.compile(r'\$\{[A-Z][A-Z0-9_]*[:-]')                   # ${V:-x} 形式，整体跳过
# source 进来的库（2026-12-03）：库里的函数记作「在 source 那一行定义」。
# ⚠️ 原先只认本文件里定义的函数，source 来的函数完全不在检查范围：周报在 :129 调 lib.sh 的 repo_fetch，
#    lib.sh 到 :146 才 source，check-scripts 全绿放行，跑批 `repo_fetch: command not found` → 发失败卡。
#    只认路径写死的 `$ROOT/bin/…` 与 `$SELF_DIR/…`；带变量的路径（如 core/${_c}.sh）解析不了，照旧不查。
SOURCE = re.compile(r'^\s*(?:\.|source)\s+"?\$\{?(ROOT|SELF_DIR)\}?/([A-Za-z0-9_./-]+\.sh)"?')

def func_ranges(lines):
    """返回顶层函数体行号区间 [(start,end)]，函数以列 0 的 `}` 收尾（本仓库风格）。"""
    out, i, n = [], 0, len(lines)
    while i < n:
        s = lines[i]
        if FUNC_1.match(s):
            out.append((i + 1, i + 1)); i += 1; continue
        if FUNC_S.match(s):
            j = i + 1
            while j < n and lines[j] != '}':
                j += 1
            out.append((i + 1, j + 1)); i = j + 1; continue
        i += 1
    return out

bad = 0
BIN = pathlib.Path(sys.argv[1])

def lib_funcs(path):
    try:
        ls = path.read_text(encoding='utf-8').splitlines()
    except OSError:
        return []
    return [m.group(1) for m in map(FUNC_M.match, ls) if m]

for f in sorted(pathlib.Path(sys.argv[1]).rglob('*.sh')):
    if f.name == 'check-scripts.sh':
        continue
    lines = f.read_text(encoding='utf-8').splitlines()
    ranges = func_ranges(lines)
    in_func = lambda n: any(a <= n <= b for a, b in ranges)
    defined, used = {}, {}
    for n, raw in enumerate(lines, 1):
        if raw.lstrip().startswith('#'):
            continue
        if in_func(n):
            # 函数体里只登记「定义」不登记「引用」
            continue
        m = ASSIGN.match(raw)
        if m:
            defined.setdefault(m.group(1), n)
        ms = SOURCE.match(raw)
        if ms:
            base = BIN.parent if ms.group(1) == 'ROOT' else f.parent
            for fn in lib_funcs(base / ms.group(2)):
                defined.setdefault(fn, n)
        if "trap '" in raw or 'trap "' in raw:
            continue
        body = VAR_DEF.sub('', raw)                    # 剥掉 ${V:-x} 这类
        for a, b in VAR_USE.findall(body):
            used.setdefault(a or b, n)
        # ⚠️ 前缀补齐（2026-12-03 审查）：if / elif / while / until（可带 !）、`! fn`、`{ fn; }`、`time fn`，
        #    以及 `run_with_timeout <秒> fn`（函数在参数位）——原先这些位置的调用全看不见，
        #    本批 4 个新调用点里 lint 只管得住 2 个。
        # ⚠️ 终止符还要含行尾（2026-12-03）：单独一行、不带参数的调用（`local_fn`）原先整类漏检。
        # ⚠️ 终止符必须含 `)`（2026-09-17）：原先只认空白，于是 `x="$(func)"` 这种
        #    **零参数命令替换**整类漏检——名字后面紧跟的是 `)` 不是空白。
        #    实测全仓有 13 处这种写法，此前一处都没被这条 lint 看过；
        #    当天就踩了：`add_alert "$(internal_note)"` 先用后定，check-scripts 全绿放行，
        #    跑批日志里躺着 `internal_note: command not found` 而退出码是 0（F24 同源的静默）。
        for name in re.findall(r'(?:^\s*|[;&|]\s*|\$\(\s*|\bthen\s+|\belse\s+|\bdo\s+|\bif\s+(?:!\s+)?|(?<![\w$])!\s+|(?<!\$)\{\s*)([a-z_][a-z0-9_]{2,})(?=[\s);]|$)', raw):
            used.setdefault(name, n)
        # ⚠️ 关键字后、参数位的调用要另跑一遍：上面那条在行首会先把 while / until / time / run_with_timeout
        #    本身当成名字吃掉（findall 不重叠），后面的函数名就轮不到（审查当场测出 while、run_with_timeout 两种漏）。
        for name in CALL_KW.findall(raw):
            used.setdefault(name, n)
    # 函数定义行（顶层）
    for n, raw in enumerate(lines, 1):
        m = FUNC_M.match(raw)
        if m and not (FUNC_S.match(raw) or FUNC_1.match(raw)):
            defined.setdefault(m.group(1), n)
    for a, b in ranges:
        m = FUNC_S.match(lines[a - 1]) or FUNC_1.match(lines[a - 1])
        if m:
            defined.setdefault(m.group(1), a)
    for name, dl in defined.items():
        ul = used.get(name)
        if ul is not None and ul < dl:
            print(f'❌ {f.name}:{ul} 顶层引用 `{name}`，但它定义在 :{dl}（先用后定）')
            bad = 1
sys.exit(bad)
