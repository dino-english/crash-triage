#!/usr/bin/env bash
# 台账渲染器（design D2/D11，change crash-ledger-l2-ownership）：把当次 topIssues 快照 +
# 修复状态反扫结果 + 已有台账现状表（保留首次纳入日期与结论性备注）合成新的现状表 markdown，
# 并生成本轮变更时间线条目（只含真正变化：新增/消失/暴涨/状态变更）。
# 纯函数：只读输入、只写 stdout，不碰任何持久文件——持久化由调用方负责。
#
# 用法：render-ledger.sh <snapshot.json> <fixmap.json> <prev_table.md或空> <diff.json> <day> <report_url>
#       [issue-seen.json] [seen-cutoff] <dispositions.json>
# 输出：**三段**用 \x1e（record separator）分隔写到 stdout：
#   ① FATAL 现状表 markdown  ② 变更时间线 markdown  ③ NON_FATAL 现状表 markdown
#   ④ 更新后的生命周期基准 JSON —— **必须由本脚本产出**：first_seen 的取值优先级只在这里
#      实现一次。调用方另算一遍必然与表格里的值漂移（2026-08-24 实测：调用方按 `first=今天`
#      播种，下一轮 $s.first 反过来覆盖了台账里真实的历史首次纳入日期）。
{ # 整段读入内存再执行：跑批中原地覆写本文件不会让运行中的进程错位（CLAUDE.md「跑批期间不得改 bin/**」）
set -euo pipefail

SNAPSHOT="${1:?用法：render-ledger.sh <snapshot.json> <fixmap.json> <prev_table.md或空> <diff.json> <day> <report_url> [issue-seen.json] [seen-cutoff] <dispositions.json>}"
FIXMAP="${2:?缺少 fixmap.json}"
PREV_TABLE="${3:-}"   # 可以是空字符串或不存在的路径 → 视为无历史
DIFF_FILE="${4:?缺少 diff.json}"
DAY="${5:?缺少 day}"
REPORT_URL="${6:-}"
SEEN_FILE="${7:-}"   # 生命周期基准 {"<32位id>":{"first","last"}}；缺省则退回两态
SEEN_CUTOFF="${8:-}" # 基准保留期起点（YYYY-MM-DD），早于它的条目在第 ④ 段输出时清理
# issue 的 OPEN/CLOSED 状态表 {"<32位id>":"OPEN|CLOSED"}，由 fetch-issue-states.py 落进事实层后汇出。
# ⛔ 没有它时**退回旧行为**（不标已关闭），⚠️ 但那意味着 CLOSED 的 issue 会被标成「已修待验」——
#    失效模式 R4：反扫的输入是「永久保留不清理」的事实层缓存，2026-09-11 实测 24 条里 14 条已 CLOSED。
STATES_FILE="${CRASH_REPORT_ISSUE_STATES:-}"
STATES_JSON='{}'
if [ -n "$STATES_FILE" ] && [ -s "$STATES_FILE" ]; then
  STATES_JSON="$(jq -c . "$STATES_FILE" 2>/dev/null || echo '{}')"
fi
# 三个时间窗的次数 {"asof":"MM-DD HH:MM","brief":{"<32位id>":"24时 / 7天 / 30天"}}，由 crash-weekly.sh 落盘后 export
#    （change crash-card-firebase-windows；与卡片同一次取数）。
# ⛔ 没取到时另外两个窗口写「—」、7 天用快照里的次数，⛔ 不写 0——0 会被读成「没有崩」。
WINDOWS_FILE="${CRASH_REPORT_ISSUE_WINDOWS:-}"
WIN_JSON='{}'
if [ -n "$WINDOWS_FILE" ] && [ -s "$WINDOWS_FILE" ]; then
  WIN_JSON="$(jq -c . "$WINDOWS_FILE" 2>/dev/null || echo '{}')"
fi
# 列名带截止时刻：台账一周才更新一次，不写时刻的「24 小时」会被当成现在的 24 小时
WIN_HEAD="次数 24时/7天/30天"
_win_asof="$(printf '%s' "$WIN_JSON" | jq -r '.asof // ""' 2>/dev/null || true)"
if [ -n "$_win_asof" ]; then WIN_HEAD="${WIN_HEAD}（截至 ${_win_asof}）"; fi

# ── 处置结论存储（change crash-ledger-disposition-store，design D1/D2/D5）────
# 人工结论的**唯一**存续途径。⛔ 不从上一版表格解析——NON_FATAL 表是按受影响安装取头部的
# 滚动榜单，行一掉榜结论就随表消失，回榜时是白纸（design D1）。
# ⛔ **本脚本对该文件只读**：一次都不写（D2 写入权属归人工）。跑批前后须逐字节一致。
#
# ⚠️ 入参缺失与文件缺失是两件事，处理方式相反：
#   · **调用点漏传路径** → 立刻炸（`:?`）。漏传会让每一行都渲染成「无结论」，
#     和「这些 issue 确实还没结论」**长得一模一样**，是最典型的静默降级
#     （`REPORT_URL` 那类可选参数可以留空，结论存储不行）。
#   · **路径给了但文件不在** → 降级：机器列照渲、结论列写明「不可得」、跑批继续（D5 前半）。
DISPO_FILE="${9:?缺少处置结论存储路径（dispositions.json）——⛔ 漏传会把全部行静默渲染成「无结论」，与「尚无结论」不可分辨}"
DISPO_JSON='{}'
DISPO_OK=1
if [ ! -s "$DISPO_FILE" ]; then
  # 首次启用 / 文件丢失 / 零字节：不可得，降级但不中止（D5 前半）。
  DISPO_OK=0
  # ⛔ 变量必须写成 ${VAR}：紧邻全角字符时 bash 3.2 会把多字节首字节并进变量名
  #    （报 `DISPO_FILE?: unbound variable`）——check-scripts 第 2 项守的就是这个
  echo "⚠️ 处置结论存储不可得（${DISPO_FILE}）：本轮结论列渲染为「不可得」，机器列不受影响" >&2
elif ! DISPO_JSON="$(jq -ce 'if type == "object" then . else error("顶层必须是 issue_id → {first_seen,disposition,note} 的对象") end' "$DISPO_FILE" 2>&1)"; then
  # ⛔ 损坏**必须中止**，不得静默当作空存储（D5 后半）——静默降级会让台账渲出一张
  #    结论全空的表并同步上去，而人工资产不可重算，这一步就是永久丢失。
  #    与 deliver.sh「block_replace 定位失败不退化为 overwrite」是同一条纪律。
  # ⛔ 中止不等于覆写：本脚本从头到尾不写 ${DISPO_FILE}，文件内容原样留在盘上待人工修。
  echo "❌ 处置结论存储损坏，无法解析：$DISPO_FILE" >&2
  echo "   jq: $DISPO_JSON" >&2
  echo "   ⛔ 本轮不渲染台账（不以空结论覆写现状表）；该文件未被改动，请人工修复后重跑" >&2
  exit 1
fi

[ -s "$SNAPSHOT" ] || { echo "snapshot.json 为空：$SNAPSHOT" >&2; exit 1; }
[ -s "$FIXMAP" ] || echo '{"mapped":{},"ambiguous":[],"platform_unavailable":[]}' > "$FIXMAP"

# ⚠️ **函数不跨进程**：本脚本由 crash-weekly.sh 以子进程调用，父进程 source 的函数到不了这里，
#    issue_url / issue_url_prefix 必须自己加载一次（与 fetch-snapshot-bq.sh 同一处理）。
# ⚠️ 缺文件时降级为不带链接，⛔ 不阻塞台账渲染——台账内容比链接重要得多。
CORE_LINK_OK=0
if [ -f "$(dirname "$0")/lib/common.sh" ]; then
  # shellcheck disable=SC1091
  . "$(dirname "$0")/lib/common.sh" && CORE_LINK_OK=1
fi
[ "$CORE_LINK_OK" = 1 ] || { issue_url() { printf ''; }; issue_url_prefix() { printf ''; }; }

# DIFF_FILE 可能是调用方传入的进程替换（<(...)），底层是命名管道，只能被消费一次——
# 下方对同一份 diff 数据要读 6 次（2 平台 × new/resolved/spiked），第 2 次起会读到空，
# 静默丢失时间线条目（2026-08-19 实测：DRY RUN 真实变化 5 条，时间线渲染出 0 条）。
# 落一份普通临时文件再多次读，从根上避免管道单次消费的限制。
DIFF_TMP="$(mktemp)"
cat "$DIFF_FILE" > "$DIFF_TMP"
DIFF_FILE="$DIFF_TMP"
trap 'rm -f "$DIFF_TMP"' EXIT

# ── 解析已有现状表（若存在），建立 id → {first_seen, disposition, note} 的历史映射 ──
# 表格列序固定：平台|Issue ID|标题|类型|首次纳入|处置状态|本次状态|次数（三个时间窗）|备注
# Issue ID 列渲染为短 id（8 位十六进制），用它反查历史（短 id 在当前 issue 集合内假定唯一，
# 冲突场景走 5.3 的歧义分支，不落这张表）。
PREV_JSON='{}'
if [ -n "$PREV_TABLE" ] && [ -s "$PREV_TABLE" ]; then
  PREV_JSON="$(awk -F'|' '
    /^\| *平台/ {next}
    /^\|---/ {next}
    NF >= 10 {
      gsub(/^ +| +$/, "", $3); gsub(/^ +| +$/, "", $6); gsub(/^ +| +$/, "", $7); gsub(/^ +| +$/, "", $10)
      # ⛔ Issue ID 列自 2026-09-10 起渲染为 `[短id](控制台url)`（见下方 build_rows 输出行），
      #    原样当键会让下面 `$prev[$short]` **永远查不到**——「沿用上一轮」静默失效（F63）。剥成短 id。
      sub(/^\[/, "", $3); sub(/\].*$/, "", $3)
      # 列序：$1=(空) $2=平台 $3=Issue ID(短id) $4=标题 $5=类型 $6=首次纳入 $7=处置状态 $8=本次状态 $9=次数 $10=备注
      print $3 "\t" $6 "\t" $7 "\t" $10
    }
  ' "$PREV_TABLE" 2>/dev/null | jq -Rsc '
    split("\n") | map(select(length>0) | split("\t")) |
    map(select(length>=4)) |
    map({key: .[0], value: {first_seen:.[1], disposition:.[2], note:.[3]}}) |
    from_entries
  ' 2>/dev/null || echo '{}')"
fi

# ── 生命周期基准（change crash-report-correctness-fixes，design D4）──────────
# spec crash-perf-issue-lifecycle 要三态：新增 / 回归 / 长期。此前只有两态，回归从未被渲染过。
# 「上一轮」取基准里的**最大 last**，不假设为「上周」——漏跑一轮时按固定周期推断
# 会把全部 issue 误判成回归（crash-daily.sh:830 已踩过同一个坑）。
SEEN_JSON='{}'; SEEN_PREV_DAY=""; LIFECYCLE_OK=0
if [ -n "$SEEN_FILE" ] && [ -s "$SEEN_FILE" ]; then
  # ⛔ 读不出来必须中止，不得当作空基准：空基准会让第 ④ 段只剩本轮条目，落盘就丢掉全部历史（F83）
  SEEN_JSON="$(jq -c '.' "$SEEN_FILE")" || { echo "❌ 生命周期基准损坏，无法解析：$SEEN_FILE" >&2; exit 1; }
  SEEN_PREV_DAY="$(printf '%s' "$SEEN_JSON" | jq -r '[.[].last] | max // ""' 2>/dev/null || echo "")"
  [ "$(printf '%s' "$SEEN_JSON" | jq 'length' 2>/dev/null || echo 0)" -gt 0 ] && LIFECYCLE_OK=1
fi

# ── 逐平台构建现状表行 ──────────────────────────────────
# 台账是把 markdown 直接交给飞书的（周报、索引走 md2docx.py，那边会转义），成对的尖括号会被当标签吞掉：
# `<empty stack>` 整格空白、`<init>` 只剩类名。换成 ‹›，与卡片同一写法。只换成对的，`A -> B` 不动；
# 里面可以有箭头和转义过的竖线（`Foo<(Int) -> Void>`、`<A\|B>`），⛔ 不跨表格的格子。
angle_text() { LC_ALL=C sed -E -e ':a' -e 's/<(([^<>|]|->|\\\|)*)>/‹\1›/' -e 'ta'; }

build_rows() { # $1=平台标签(iOS|Android) $2=snapshot key(ios|android) $3=类型(FATAL|ANR，缺省 FATAL)
  # ⚠️ 类型只改**取哪个数组**与「类型」列的取值，处置状态 / 生命周期 / 备注三列的判定
  # 与 FATAL 逐字相同——ANR 走的就是同一套跟踪机制，这正是本 change 的目的。
  local label="$1" key="$2" etype="${3:-FATAL}"
  local urlpre; urlpre="$(issue_url_prefix "$key")"
  jq -r --arg label "$label" --arg key "$key" --arg day "$DAY" --arg urlpre "$urlpre" \
    --arg etype "$etype" \
    --slurpfile fm "$FIXMAP" --argjson prev "$PREV_JSON" \
    --argjson seen "$SEEN_JSON" --arg prevday "$SEEN_PREV_DAY" --argjson lcok "$LIFECYCLE_OK" \
    --argjson states "$STATES_JSON" --argjson win "$WIN_JSON" '
    ($fm[0].mapped // {}) as $mapped |
    (if $etype == "ANR" then ((.anr[$key]) // []) else (.[$key] // []) end)[] |
    . as $iss |
    ($iss.id[0:8]) as $short |
    ($mapped[$iss.id] // null) as $fix |
    ($prev[$short] // null) as $p |
    ($seen[$iss.id] // null) as $s |
    {
      platform: $label,
      short: $short,
      full: $iss.id,
      title: $iss.title,
      type: $etype,
      # 基准的 first 优先：issue 消失后从现状表掉出，$p 随之为空，
      # 只看 $p 会把回归的 issue 记成「今天首次纳入」。
      first_seen: ($s.first // $p.first_seen // $day),
      # 处置状态：反扫命中优先；否则保留历史结论；否则「未修」（5.7：反扫只改这两列，不碰备注）
      # 显示名「复发」（change crash-report-issue-tally，用户 2026-12-21 定，与卡片同一叫法）：
      #   fixmap 的 status 值仍是「修了仍在」，只在这里换显示名；旧台账沿用的「未处理」「修了仍在…」同样换掉。
      # ⛔ **已关闭优先于反扫结论**（失效模式 R4）：反扫读的是永久保留的事实层缓存，
      #    关掉的 issue 永远留在里面，不加这一层就会把 CLOSED 的标成「已修待验」，
      #    让人去跟进已经关掉的问题。2026-09-11 实测：台账 6 条已修待验中 4 条已 CLOSED。
      # ⛔ **MUTED 是第三态，不得与 CLOSED 合并也不得落进「未修」**
      #    （change crash-issue-state-visibility，2026-09-22 实测存在）：
      #    CLOSED 是「认为已了结」，MUTED 是「知情并主动不处理」——压成一格
      #    会让被静音的问题反复被推给人跟进，正是 R4 那个 bug 的镜像。
      disposition: (if $states[$iss.id] == "CLOSED" then
                      (if $fix != null then "✅已关闭（\($fix.commit)）" else "✅已关闭" end)
                    elif $states[$iss.id] == "MUTED" then
                      (if $fix != null then "🔕已静音（\($fix.commit)）" else "🔕已静音" end)
                    # 四态（change crash-fix-release-status）：取数失败时 status 是只比时间的回退值，必须明说；
                    # 「已发版待验」带旧包次数——处置相同（等升级），但量级要看得见。
                    # ⚠️ 无 release_check 字段（旧 fixmap / 夹具）按 ok 处理，原样透传。
                    elif $fix != null then
                      # 已验证（change crash-report-issue-tally）：「已发版待验」的子集，L1 / L2 都由 fix_verify_apply（lib/common.sh）判出，台账只吃 L2 的 fixmap；
                      # 无 verified 字段（旧 fixmap / 夹具）= false，行为与改前逐字节相同。
                      (($fix.status | if . == "修了仍在" then "复发" elif . == "已修待验" then "已修" else . end)) as $fst |
                      (if ($fix.release_check // "ok") != "ok" then "\($fst)·发版判定不可得"
                       elif $fix.status == "已发版待验" then
                         (if ($fix.verified // false) then "已验证" else "已发版待验" end)
                         + (if (($fix.old_build_events // 0) > 0) then "·旧包仍崩 \($fix.old_build_events) 次" else "" end)
                       else $fst end)
                    # ⛔ 开关状态派生的值（✅已关闭 / 🔕已静音）**不沿用**：它们每轮按 $states 重算，
                    #    走到这里说明本轮已不是 CLOSED / MUTED——沿用就是把重新打开的 issue 显示成已了结
                    #    （R4 的镜像）。2026-09-28 实测 8101c07c：09-21 CLOSED → 09-28 OPEN（F63）。
                    elif $p.disposition != null and $p.disposition != ""
                         and ($p.disposition | test("^(✅已关闭|🔕已静音)") | not) then
                      # 旧两态的「已修待验」在四态下有歧义（可能未发版，也可能已发版）——沿用时标明是旧口径
                      ($p.disposition | if . == "已修待验" then "已修待验（旧口径）"
                                         elif . == "未处理" then "未修"
                                         elif startswith("修了仍在") then "复发" + ltrimstr("修了仍在")
                                         else . end)
                    else "未修" end),
      # 三态（spec crash-perf-issue-lifecycle）。⚠️ $s.last 是**上一轮**的值——
      # 基准提升发生在渲染之后，此处读到的还没被刷成今天。
      status_badge: (
        if $lcok == 1 then
          (if $s == null then "🆕新增"
           elif $prevday != "" and $s.last == $prevday then "🔁遗留"
           else "🔁回归" end)
        else
          # 基准尚未建立（本 change 落地后的第一轮）：退回旧两态，不比现状差，
          # 也不会凭空刷出一屏「回归」。下一轮基准就位后自动切到三态。
          (if $p == null then "🆕新增" else "🔁遗留" end)
        end),
      events: ($win.brief[$iss.id] // "— / \($iss.events // 0) / —"),
      note: (if $fix != null then ($fix.commit + " " + $fix.subject)
             elif $p.note != null then $p.note
             else "" end)
    } |
    "| \(.platform) | \(if $urlpre == "" then .short else "[\(.short)](\($urlpre)\(.full))" end) | \(.title | gsub("\\|"; "\\|")) | \(.type) | \(.first_seen) | \(.disposition) | \(.status_badge) | \(.events) | \(.note) |"
  ' "$SNAPSHOT"
}

{
  printf '| 平台 | Issue ID | 标题 | 类型 | 首次纳入 | 处置状态 | 本次状态 | %s | 备注 |\n' "$WIN_HEAD"
  printf '|---|---|---|---|---|---|---|---|---|\n'
  build_rows "iOS" ios
  build_rows "Android" android
  # ANR 与 FATAL 同表，靠「类型」列区分（spec crash-perf-ledger-ownership）。
  # ⛔ 不按类型拆表：与 NON_FATAL 分表的理由是**量级**（iOS 14 天 1020 条会淹没 FATAL），
  #    而 ANR 过影响面阈值后是个位数。⚠️ 哪天过阈值的 ANR 多过 FATAL，拆表前提才成立。
  build_rows "iOS" ios ANR
  build_rows "Android" android ANR
} > /tmp/.render-ledger-table.$$
TABLE_MD="$(angle_text < /tmp/.render-ledger-table.$$)"
rm -f /tmp/.render-ledger-table.$$

# ── NON_FATAL 现状表 ────────────────────────────────────
# **与 FATAL 分两张表，不加「类型」列混排**：单表混排时两类交错，读者无法一眼看出
# 「有几个致命问题」——而那是台账最主要的用途。
# **必须截断**：取数层已按受影响安装数取 top N；此处标注未呈现的数量，不静默丢弃。
NF_TABLE=""
nf_rows() { # $1=平台标签 $2=snapshot key
  # 空标题必须渲染成「—」：iOS 存在 issue_title 为空的记录（实测 a7cb1856），
  # 空单元格会被读成「渲染坏了」。`// "—"` 挡不住空字符串，必须显式判空。
  #
  # 末两列是**人工结论**（按 issue_id join ${DISPO_FILE}，change crash-ledger-disposition-store）：
  #   · 存储可读、该 id 无记录 → 两列留空（含义：这条尚无人工结论）
  #   · 存储整体不可得         → 处置状态列写明「结论存储不可得」
  # ⛔ 这两种情况**必须可分辨**：都渲成空白等于把「读不到」伪装成「看过了没问题」（design D5）。
  # ⛔ 结论只读不写：掉榜的 issue 其结论留在存储里，回榜时这行 join 自然把它接回来（D1）。
  local urlpre; urlpre="$(issue_url_prefix "$2")"
  jq -r --arg label "$1" --arg key "$2" --arg urlpre "$urlpre" \
    --argjson dispo "$DISPO_JSON" --arg dispook "$DISPO_OK" --argjson win "$WIN_JSON" '
    # 单元格里的裸 | 会把一行切成两列且无任何告警——与 csv2tsv 防的是同一类错
    # （结论是人写的自由文本，写进一个 | 就能悄悄毁掉整张表的列对齐）。
    def cell(s): (s // "") | gsub("\\|"; "\\|");
    ((.nonfatal[$key]) // [])[] |
    ($dispo[.issue_id] // null) as $d |
    (if $dispook == "0" then "⚠️结论存储不可得" else cell($d.disposition) end) as $dcell |
    (if $dispook == "0" then "" else cell($d.note) end) as $ncell |
    "| \($label) | \(if $urlpre == "" then .issue_id[0:8] else "[\(.issue_id[0:8])](\($urlpre)\(.issue_id))" end) | \(if (.title // "") == "" then "—" else cell(.title) end) | \(if (.subtitle // "") == "" then "—" else cell(.subtitle) end) | \($win.brief[.issue_id] // "— / \(.n) / —") | \(.users) | \(.latest) | \($dcell) | \($ncell) |"
  ' "$SNAPSHOT" 2>/dev/null || true
}
NF_N_IOS="$(jq -r '((.nonfatal.ios) // []) | length' "$SNAPSHOT" 2>/dev/null || echo 0)"
NF_N_AND="$(jq -r '((.nonfatal.android) // []) | length' "$SNAPSHOT" 2>/dev/null || echo 0)"
if [ "$NF_N_IOS" != "0" ] || [ "$NF_N_AND" != "0" ]; then
  NF_TABLE="$({
    printf '| 平台 | Issue ID | 位置 | 异常 | %s | 影响安装（7天） | 最新 | 处置状态 | 备注 |\n' "$WIN_HEAD"
    printf '|---|---|---|---|---|---|---|---|---|\n'
    nf_rows "iOS" ios
    nf_rows "Android" android
    # ⛔ **只输出表格本身，不带说明文字**：deliver.sh 的 block_replace 替换的是飞书文档里的
    # 单个 <table> 块，把说明一起塞进去会把段落挤进表格位置。说明常驻在文档/LEDGER.md 的
    # 标题下方（静态内容，不参与同步），与 FATAL 现状表同一套做法。
  } | angle_text)"
fi

# ── 变更时间线：只记录真正的变化（新增/消失/暴涨/反扫命中的状态变更），平稳周不追加 ──
# ⛔ 链接版不加反引号：md2docx.py 的链接正则不处理嵌套行内代码。
_id_tok() { # $1=平台键 $2=完整id → 可点的 8 位短 id（无链接时退回反引号包裹）
  local _u; _u="$(issue_url "$1" "$2")"
  if [ -n "$_u" ]; then printf '[%s](%s)' "${2:0:8}" "$_u"; else printf '`%s`' "${2:0:8}"; fi
}
TIMELINE_LINES=""
add_line() { TIMELINE_LINES="${TIMELINE_LINES}- ${DAY}：$(printf '%s' "$1" | angle_text)$([ -n "$REPORT_URL" ] && printf ' · [周报](%s)' "$REPORT_URL")
"; }

# ⚠️ 每条带 8 位 issue id（change crash-report-issue-identity）：标题不是稳定标识——
# 同一条崩溃在责任帧命名与人工描述之间不可互推，2026-09-01 的一次人工比对因此把同一条
# issue 判成了两条。时间线是回溯「这条崩溃何时首次出现」的唯一入口，只有标题时链路会断。
# ⚠️ 加 id 改变了条目正文，而查重键正是「去掉 ` · [周报](` 后缀的正文」（crash-weekly.sh:377）——
#    **重跑本 change 之前的旧周次**时，旧格式条目匹配不上新格式，会重复追加。
#    稳态无影响（同一周内两次跑批都是新格式）。
for plat_key_label in "ios:iOS" "android:Android"; do
  key="${plat_key_label%%:*}"; label="${plat_key_label##*:}"
  while IFS=$'\t' read -r id title events; do
    [ -n "$title" ] || continue
    add_line "🆕 [$label] 新增 $(_id_tok "$key" "$id") ${title}（$events 事件）"
  done < <(jq -r --arg k "$key" '(.[$k].new // [])[] | [.id, .title, .events] | @tsv' "$DIFF_FILE" 2>/dev/null || true)

  while IFS=$'\t' read -r id title; do
    [ -n "$title" ] || continue
    add_line "🔁 [$label] 回归 $(_id_tok "$key" "$id") ${title}"
  done < <(jq -r --arg k "$key" '(.[$k].regressed // [])[] | [.id, .title] | @tsv' "$DIFF_FILE" 2>/dev/null || true)

  while IFS=$'\t' read -r id title; do
    [ -n "$title" ] || continue
    add_line "✅ [$label] 消失 $(_id_tok "$key" "$id") $title"
  done < <(jq -r --arg k "$key" '(.[$k].resolved // [])[] | [.id, .title] | @tsv' "$DIFF_FILE" 2>/dev/null || true)

  while IFS=$'\t' read -r id title events; do
    [ -n "$title" ] || continue
    add_line "📈 [$label] 暴涨 $(_id_tok "$key" "$id") ${title}（$events 事件）"
  done < <(jq -r --arg k "$key" '(.[$k].spiked // [])[] | [.id, .title, .events] | @tsv' "$DIFF_FILE" 2>/dev/null || true)
done

# 反扫命中的状态变更（已发版待验/复发等）也进时间线——这是台账真正的价值：结论随代码事实更新
while IFS=$'\t' read -r id plat status commit subject; do
  [ -n "$id" ] || continue
  # ⚠️ 已关闭的 issue 仍然进时间线（修复发生过是事实），但**不得**写成「已修待验」——
  #    那是给人看的待办信号，而它已经关了。
  _st="$(printf '%s' "$STATES_JSON" | jq -r --arg k "$id" '.[$k] // ""' 2>/dev/null || true)"
  if [ "$_st" = "CLOSED" ]; then status="✅已关闭"; fi
  if [ "$_st" = "MUTED" ]; then status="🔕已静音"; fi
  add_line "🛠️ [$plat] $status ${subject}（${commit}，issue ${id:0:8}）"
# ⛔ 发版判定不可得的条目**不进时间线**（change crash-fix-release-status，design D6）：它的 status 是只比时间的
#    回退值，写进去就是一条永久的「事实」，下一轮判定恢复后又写一条相反的——时间线只追加、不修改。
# 已验证与现状表同一写法（change crash-report-issue-tally）
done < <(jq -r '.mapped // {} | to_entries[] | select((.value.release_check // "ok") == "ok")
                | [.key, .value.platform,
                   (if .value.status == "已发版待验" and (.value.verified // false) then "已验证"
                    elif .value.status == "修了仍在" then "复发" else .value.status end),
                   .value.commit, .value.subject] | @tsv' "$FIXMAP" 2>/dev/null || true)

# ── ④ 更新后的生命周期基准 ─────────────────────────────
# first 的取值与表格行逐字相同（基准的 first 优先，其次上一版表格的首次纳入，最后本轮日期）。
# ⚠️ last 一律刷成本轮日期；超期条目按 SEEN_CUTOFF 清理（缺省则不清理）。
# ⛔ 算不出来就输出**空**，不得回落成 '{}'：'{}' 是合法的 object，调用方会当成有效基准覆盖全部历史（F83）。
#    空输出 = 「未产出」，调用方保持上一轮不变；jq 的报错留在 stderr（调用方落进 render-ledger.log）。
SEEN_NEXT="$(jq -c --argjson prev "$PREV_JSON" --argjson seen "$SEEN_JSON" \
  --arg day "$DAY" --arg cut "$SEEN_CUTOFF" '
  # ⛔ ANR 必须一起进基准：现状表已经在渲染它们，基准里没有就等于每轮 $s 都是 null，
  #    生命周期列会**永远**判「🆕新增」——一个每周都说自己是新的条目，比不显示更糟。
  [(.ios // [])[], (.android // [])[], ((.anr.ios) // [])[], ((.anr.android) // [])[]]
  | map({ id: .id, short: (.id[0:8]) })
  | map({ key: .id,
          value: { first: ((($seen[.id] // {}).first) // (($prev[.short] // {}).first_seen) // $day),
                   last:  $day } })
  | from_entries
  | . as $cur
  | (if $cut == "" then $seen else ($seen | with_entries(select(.value.last >= $cut))) end) + $cur
' "$SNAPSHOT")" || { echo "❌ 生命周期基准计算失败，本轮不产出基准" >&2; SEEN_NEXT=""; }

printf '%s\x1e%s\x1e%s\x1e%s' "$TABLE_MD" "$TIMELINE_LINES" "$NF_TABLE" "$SEEN_NEXT"
exit
}
