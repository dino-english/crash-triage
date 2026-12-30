#!/usr/bin/env bash
# 外壳层共享函数（change crash-perf-functional-core）。
#
# ⚠️ **必须在 $ROOT / $STATE / $TS 赋值之后 source**——本文件依赖它们，
#    以及调用方预设的四个差异变量（见下）。核心层（bin/lib/core/）没有这个限制，
#    它不依赖任何全局，可任意顺序加载。
#
# 调用方需预设：
#   ALERT_SOURCE   告警来源标识（daily / weekly / …）
#   ALERT_RUN_ID   告警携带的 run id（L1 传 RUN_ID，L2 传 TS）
#   ALERT_FLAG     去重标记文件路径（各链路一个，避免互相压制）
#   HEALTH_FILE    健康状态文件路径
#   ALERT_TO       可选：失败告警的投递目标（设了才传 alert.sh --to，空值 = 不发；只有 L0 用）
#
# 这四项是 crash-daily.sh 与 crash-weekly.sh 之间**仅有的**差异；
# 此前为了这三处不同，整整 5 个函数各存了一份，改一处漏一处只是时间问题
# （2026-08-21 的告警风暴修复就是在两个文件里各改了一遍）。

ALERTED=0
CURRENT_STEP="启动"

# ── L1 / L2 共用的判定常量（change crash-report-attention-tiers）──────────────
# ⛔ 只在这里定义一次：日报与周报是两个进程、各自 source 本文件——两处各写一份必然漂移。
# 崩溃率红 / 黄线（原在 crash-daily.sh 顶部；周报的红灯下钻也要判它，故上移到这里）。
CRASH_RATE_RED="${CRASH_REPORT_CRASH_RATE_RED:-1.0}"        # 崩溃率 红 >1%（拍板）
CRASH_RATE_YELLOW="${CRASH_REPORT_CRASH_RATE_YELLOW:-0.5}"  # 黄 0.5–1%、绿 <0.5%（待对齐）
# ANR 率（仅 Android；iOS 系统层无此概念，数据源不产出该 error_type）。
# ⚠️ 0.47 参考 Google Play 的 Bad Behaviour 门槛，但**口径不同**：
#    Play 用「用户感知 ANR 率」（日活用户分母），我们用「ANR 事件数 / 会话数」。
#    取此值只因没有更好的锚且宁可偏严，**不是对齐后的数值**——报告上必须标注不可直接对照。
ANR_RATE_RED=0.47
ANR_RATE_YELLOW=0.24
# crash-free 会话率：**方向与其它指标相反，越大越好**。
# ⚠️ `traffic_light()` 的语义是「大于红线 → red」，直接套用会把 100% 判成红档且**不会报错**，
#    只会安静地把最健康的版本标红。因此判定时用「崩溃会话率」（100 − crash-free）这个坏方向值，
#    与其余指标保持同一套判定语义；展示时才换回 crash-free。
CRASH_FREE_RED=99.0       # 低于此 → 红（等价：崩溃会话率 > 1.0%）
CRASH_FREE_YELLOW=99.5    # 低于此 → 黄（等价：崩溃会话率 > 0.5%）
NET_ERR_RED=1.0           # 接口错误率 红 >1%（需求对齐）；黄 0.5–1%、绿 <0.5%（待对齐）
NET_ERR_YELLOW=0.5
SLOW_FRAME_RED=50         # 慢帧占比 红 >50%（拍板）；黄 30–50%、绿 ≤30%（待对齐）
SLOW_FRAME_YELLOW=30
FROZEN_RED=1.0            # 冻结率 红 >1%（拍板）；黄 0.5–1%、绿 <0.5%（待对齐）
FROZEN_YELLOW=0.5
START_P95_RED=2000        # 启动 P95 红 >2000ms（拍板）；黄 1500–2000、绿 ≤1500（待对齐）
START_P95_YELLOW=1500
# 性能表停更判定：最新数据离跑批超过这么多天才算停更（⛔ 不跟着判灯窗口走，见 crash-daily.sh 的 PERF_DAYS）
PERF_STALE_DAYS="${CRASH_REPORT_PERF_STALE_DAYS:-3}"
# 启动 P95 的样本下限：n<20 时 P95 退化成最大值（实测依据见 crash-daily.sh 的 PERF_P50_SAMPLE_MIN）
PERF_P95_SAMPLE_MIN="${CRASH_REPORT_PERF_P95_SAMPLE_MIN:-20}"
# 慢帧 / 冻结的平台整体值样本下限（SCREEN_TRACE 条数）。与 perf-screens.sql 的单页 HAVING 20 同量级，
# 平台整体动辄上万条，这条只挡「新版刚放量只有几条」的情形。
PERF_FRAMES_SAMPLE_MIN="${CRASH_REPORT_PERF_FRAMES_SAMPLE_MIN:-20}"
# 小样本会话数阈值：**版本级**会话数低于此值 → 单元格追加「⚠️」，
# 且**告警判定回退到会话量最大的版本**（change crash-alert-sample-fallback）。
# 改为可配是为了能验证「稳态等价性」——调低它即可模拟「最新版样本充足」的常态。
#
# ⛔ **213 不是拍脑袋，是从最严的比率阈值推出来的**（2026-09-05，原值 30 是拍板的）：
#    一个比率指标要能回答「有没有超过阈值 t」，样本量至少得让**单个事件**落在 t 附近，
#    即 n ≥ 1/t。当前最严的是 ANR_RATE_RED = 0.47% → n ≥ 100/0.47 ≈ 213。
#    2026-09-04 实测反例：Android 1.6.0 有 45 个会话，1 个 ANR 就是 2.22%——是阈值的 4.7 倍。
#    **该样本量下这个指标只能读出 0% 或 ≥2.2%，无法表达「刚好在阈值上」**，
#    于是它恒为 0.00% 而看起来「健康」，把真正超标的 1.5.6（0.77%）挤出了判定。
# ⚠️ 对崩溃率（红线 1.0% → 只需 100）而言 213 偏严。**刻意用单一常量**：
#    design D1 已否决「每个指标各用自己的判据」（会引入 6 套判据），而偏严的方向是安全的
#    ——它只会让判定对象从「几乎没人用的新版」挪到「用户实际在跑的版本」。
SAMPLE_SESSION_MIN="${CRASH_REPORT_SAMPLE_SESSION_MIN:-213}"
# 三档分档阈值（design D1 / Q2）。2026-10-11 用生产近 16 轮 L1 回测：按 2 / 5 每天紧急约 1–4 条，
# 不天天空也不天天满；设 8 则长期未修几乎从不触发。⚠️ 判的是**报告版本集内 FATAL 受影响安装**。
TIER_NEW_MIN="${CRASH_REPORT_TIER_NEW_MIN:-2}"     # 新增 / 回归 / 暴涨 issue 进 🚨 的 7 天台数下限
TIER_LONG_MIN="${CRASH_REPORT_TIER_LONG_MIN:-5}"   # 长期未修 issue 进 🚨 的 7 天台数下限

step() { CURRENT_STEP="$1"; echo "--- $1 ---"
  # 审计只记录不 gating；audit 未定义（lib.sh 未加载）或未接入（无 AUDIT_FILE）都静默跳过
  { declare -F audit >/dev/null && audit step.start "$1"; } 2>/dev/null || true; }

# 告警去重：ALERTED 只在主进程有效——命令替换 / 管道都在子 shell 里跑，
# 那里的 ALERTED=1 传不回来（2026-08-21 实测一次 grep 无匹配就在群里连发 8 张卡）。
# 故再加一道文件标记，跑批开始时由调用方清一次。
alert_once() { # $1=step $2=message $3=rc
  [ "$ALERTED" = 1 ] && return 0
  [ -e "$ALERT_FLAG" ] && return 0
  ALERTED=1; : > "$ALERT_FLAG"
  [ -x "$ROOT/bin/alert.sh" ] || return 0
  # 输出一律走 stderr：ERR trap 可能在命令替换里触发，告警文案打到 stdout 会被当成取数结果
  # captured 进变量（2026-08-21：`printf: 📣 已发送告警到 oc_…: invalid number`）。
  # ALERT_TO：调用方**设了**（哪怕是空值）就显式传 --to，空值 = 不发（L0 用；L1 / L2 不设，行为不变）
  local _to=()
  [ -n "${ALERT_TO+x}" ] && _to=(--to "$ALERT_TO")
  "$ROOT/bin/alert.sh" --source "$ALERT_SOURCE" --severity error --step "$1" \
    --message "$2" --rc "${3:-1}" --run-id "$ALERT_RUN_ID" --log "$LOG" ${_to[@]+"${_to[@]}"} >&2 || true
}

# 失败位置：脚本实际跑在 bash 3.2（macOS 系统 bash，`#!/usr/bin/env bash` → /bin/bash）。
# **3.2 下没有任何一种取行号的路子是准的**（2026-08-20 逐个实测）：
#   $LINENO 在函数内给的是函数定义行（第 12 行的失败报成第 8 行，也是「第 532 行」那条告警指错的原因）；
#   顶层的 $LINENO 在 case/if 等复合命令下给的是语句首行（真实 17 报成 15）；
#   BASH_LINENO 的调用点在简单调用下准，但在 for 循环里也偏（真实 586 报成 581）。
# 所以不再输出行号假装精确，只报**函数调用链**——函数名本身就足以定位，且它是准的。
err_stack() {
  local i out
  if [ "${#FUNCNAME[@]}" -le 3 ]; then printf 'main()'; return 0; fi
  out="${FUNCNAME[2]}()"
  for ((i=3; i<${#FUNCNAME[@]}; i++)); do out="${out} ← ${FUNCNAME[$i]}()"; done
  printf '%s' "$out"
}

on_err() { local rc=$?; [ "$rc" -eq 0 ] && return 0
  alert_once "$CURRENT_STEP" "以退出码 $rc 终止（未预期的失败）· 位置 $(err_stack)" "$rc"; }

fail() {
  echo "❌ $*"
  # run.end{ok:false} 先于 health：审计流是排障第一入口，health 只是最后状态
  { declare -F audit >/dev/null && audit run.end "$CURRENT_STEP" "$(jq -cn --arg e "$*" '{ok:false,error:$e}')"; } 2>/dev/null || true
  jq -n --arg t "$TS" --arg e "$*" '{last_run:$t,run_id:$t,ok:false,error:$e}' > "$HEALTH_FILE"
  alert_once "$CURRENT_STEP" "$*" 1
  exit 1
}

# ── Crashlytics 控制台直达链接（change crash-report-issue-identity）────────────
# 报告只给可定位对象与集中度，完整下钻交给控制台自己呈现——读者点过去看到的就是控制台口径，
# 于是「⛔ 不可与控制台对照」那一类注解失去存在理由。
# ⚠️ 链接必须用**完整 32 位 id**，⛔ 不能由展示用的 8 位短 id 拼回去（取数层拿到的本就是完整 id）。
# ⚠️ 两个 app id 在 bin/fetch-snapshot.sh 顶部另有一份（该脚本不 source 本文件，函数与常量都不跨进程）。
#    改动时两处都要动；这是已知的重复，登记在此而不是假装它不存在。
FIREBASE_PROJECT="${FIREBASE_PROJECT:-dino-english-497507}"
FIREBASE_APP_IOS="${FIREBASE_APP_IOS:-1:465344775452:ios:610bc2f8ea0750fff466d9}"
FIREBASE_APP_AND="${FIREBASE_APP_AND:-1:465344775452:android:2c546b57b0176325f466d9}"

issue_url() { # $1=平台键(ios/android) $2=完整 32 位 issue id → stdout: 控制台 URL（参数不全则空串）
  local _app
  # ⚠️ **两条链路的平台键不同**：L2 用 snapshot 的 `ios`/`android`，L1 内部一路用 `ios`/`and`
  #    （`AND_CRASH_TBL` / `mv_ and` / `xml_issues and` …）。只认 `android` 时 **Android 侧一条链接都不出**，
  #    而 iOS 侧正常——2026-09-02 实测：daily.xml 里 iOS 段 7 个链接、Android 段 0 个，静态看不出来。
  # ⛔ 仍保留 `(*)` 兜底返回空：拼错的键必须得到空串而不是猜一个平台。
  case "$1" in
    (ios|iOS|IOS)                 _app="$FIREBASE_APP_IOS" ;;
    (and|android|Android|ANDROID) _app="$FIREBASE_APP_AND" ;;
    (*)                           printf ''; return 0 ;;
  esac
  case "$2" in
    ([0-9a-f]*) : ;;
    (*) printf ''; return 0 ;;
  esac
  printf 'https://console.firebase.google.com/v1/appid/project/%s/crashlytics/app/%s/issues/%s' \
    "$FIREBASE_PROJECT" "$_app" "$2"
}

# jq 渲染的表格里没法调 shell 函数，故另给一个前缀版本：`<prefix><32位id>` 即完整 URL。
# ⛔ 两者共用同一组常量，不得各写一份 URL 形状。
issue_url_prefix() { # $1=平台键 → stdout: URL 前缀（平台无效则空串）
  local _app
  # ⚠️ **两条链路的平台键不同**：L2 用 snapshot 的 `ios`/`android`，L1 内部一路用 `ios`/`and`
  #    （`AND_CRASH_TBL` / `mv_ and` / `xml_issues and` …）。只认 `android` 时 **Android 侧一条链接都不出**，
  #    而 iOS 侧正常——2026-09-02 实测：daily.xml 里 iOS 段 7 个链接、Android 段 0 个，静态看不出来。
  # ⛔ 仍保留 `(*)` 兜底返回空：拼错的键必须得到空串而不是猜一个平台。
  case "$1" in
    (ios|iOS|IOS)                 _app="$FIREBASE_APP_IOS" ;;
    (and|android|Android|ANDROID) _app="$FIREBASE_APP_AND" ;;
    (*)                           printf ''; return 0 ;;
  esac
  printf 'https://console.firebase.google.com/v1/appid/project/%s/crashlytics/app/%s/issues/' \
    "$FIREBASE_PROJECT" "$_app"
}

# 全版本 crash-free：回答「整体健不健康」。最新版那个回答「新版发得怎么样」——
# 实测最新版 94.29% 基于 35 个会话，**没有统计意义**，却是卡片上唯一的 crash-free 数字。
# 两个并列，各自标口径（design D4）。L1 / L2 共用（change crash-card-firebase-windows），依赖调用方已 source query.sh / bq.sh。
allver_crashfree() { # $1=crash表 $2=sessions表 $3=窗口天数 → 「99.28<TAB>全版本致命事件数」或空
  # ⚠️ 第二列供 MCP 快照印证「该端 OPEN 列表为空是真的没有」（见快照写入处 mcp_ok）——
  #    ⛔ 不能拿第一列的「100.00」代替：那是四舍五入后的会话率，1 次崩溃也可能显示成 100.00。
  local sql out cs se ev
  [ -n "$1" ] && [ -n "$2" ] || { printf ''; return 0; }
  # 版本过滤改成恒真，其余照用 crash-rate.sql（同一份 SQL，口径不会漂）。
  # ⛔ **不能整行删掉**：sessions 子查询里那行就是 `WHERE ...`，删了会留下 `FROM ... AND` 语法错误。
  # ⚠️ 版本过滤改成恒真：先渲染其余占位符，再把版本谓词整段替换掉。
  #    ⛔ 不能让 {{VERSIONS}} 留到 q_render 的缺项检查——那会被当成漏传而失败，
  #    故先替换谓词、再补一个不会被用到的 VERSIONS 值。
  sql="$(q_render crash-rate.sql TABLE="$1" SESSIONS_TABLE="$2" DAYS="$3" VERSIONS="''" \
         | sed -e 's|application.display_version IN (.*)|TRUE|g')"
  out="$(trap - ERR; bqq csv "$sql" | sed -n 2p)" || return 0   # 失败只降级；不关 ERR 会先发一张假故障卡（F72）
  cs="$(printf '%s' "$out" | cut -d, -f4)"; se="$(printf '%s' "$out" | cut -d, -f2)"
  ev="$(printf '%s' "$out" | cut -d, -f1)"
  { [ -n "$cs" ] && [ -n "$se" ] && [ "$se" != "0" ]; } || { printf ''; return 0; }
  awk -v c="$cs" -v s="$se" -v e="$ev" 'BEGIN{printf "%.2f\t%s", 100 - c/s*100, e}'
}

# ── 🔧 修复进度的外壳层（change crash-report-issue-tally；L1 / L2 同一骨架，用户 2026-12-21 定）──
# 已验证门槛：「已发版待验」上线满这么多天、含修复的包上 0 事件 → 🟢 已验证。
# ⚠️ runs/ 只留 30 天（cleanup_old_runs），门槛必须 < 30；改保留期之前先看这里。
FIX_VERIFY_DAYS=14

# fix_verify_apply：给 fixmap 文件就地加 verified / released_since（status 不动——分档、告警、四态判定照旧）。
#   $1 = fixmap 文件  $2 = 今天 YYYY-MM-DD
#   「上线日」取流水线自己的历史：$STATE/runs/<日>/L1|L2/<时刻>/fixmap.json 里同一 issue 同一修复提交
#   最早一次判成「已发版待验」的跑批日（core fix_release_first_seen）。⛔ 不新增 BigQuery 查询。
# 设全局 VERIFY_STATE：ok / short（历史不足门槛天数，已验证会少判）/ failed（算不出来）；VERIFY_FIRST = 历史最早日。
#   ⛔ 后两种呈现处要明说，不能只显示「🟢 已验证 0」——那会被读成「修复全都没生效」。
# ⛔ 失败只降级，不 return 非零：调用方在 set -e 下。
# shellcheck disable=SC2034  # VERIFY_STATE / VERIFY_FIRST 是输出给调用方（L1 / L2）读的全局变量
fix_verify_apply() {
  local _f="$1" _day="$2" _hist="" _map="" _out=""
  VERIFY_STATE=failed; VERIFY_FIRST=""
  [ -s "$_f" ] || return 0
  _hist="$(trap - ERR; for _rf in "$STATE"/runs/*/L[12]/*/fixmap.json; do
      [ -s "$_rf" ] || continue
      _rd="${_rf#"$STATE"/runs/}"; _rd="${_rd%%/*}"
      jq -c --arg d "$_rd" '{day: $d, mapped: (.mapped // {})}' "$_rf" 2>/dev/null || true
    done | jq -cs . 2>/dev/null)" || _hist=""
  if [ -n "$_hist" ]; then
    _map="$(trap - ERR; fix_release_first_seen "$_hist" 2>/dev/null)" || _map=""
    VERIFY_FIRST="$(trap - ERR; jq -r 'map(.day) | min // ""' <<<"$_hist" 2>/dev/null)" || VERIFY_FIRST=""
  fi
  if [ -n "$_map" ]; then
    _out="$(trap - ERR; fix_verify_annotate "$(cat "$_f")" "$_map" "$_day" "$FIX_VERIFY_DAYS" 2>/dev/null)" || _out=""
  fi
  if [ -n "$_out" ] && jq -e '.mapped | type == "object"' <<<"$_out" >/dev/null 2>&1; then
    printf '%s\n' "$_out" > "$_f"
    VERIFY_STATE=ok
    if [ -z "$VERIFY_FIRST" ] || ! jq -en --arg a "$VERIFY_FIRST" --arg b "$_day" --argjson n "$FIX_VERIFY_DAYS" \
        '(($b | strptime("%Y-%m-%d") | mktime) - ($a | strptime("%Y-%m-%d") | mktime)) / 86400 >= $n' >/dev/null 2>&1; then
      VERIFY_STATE=short
    fi
  fi
  return 0
}

# fix_progress_build：fixmap 文件 + 开关状态 → 修复进度条目 JSON（core fix_progress_md 的输入）。
#   $1 = fixmap 文件（不存在 / 空 → []）  $2 = 开关状态映射 {<id>: OPEN|CLOSED|MUTED}
#   mark 取 core fix_mark（状态 → 文案的全仓唯一定义），url 取 issue_url。
#   ⛔ 字段都不输出空串再读回：IFS 合并空字段会让后面的列错位（同 _chg_rows）。
fix_progress_build() {
  local _f="$1" _states="${2:-}" _out='[]' _fi _fp _fs _fc _frc _fo _fver _fct _fsub _fst
  [ -n "$_states" ] || _states='{}'
  [ -s "$_f" ] || { printf '[]'; return 0; }
  while IFS=$'\t' read -r _fi _fp _fs _fc _frc _fo _fver _fct _fsub; do
    [ -n "$_fi" ] || continue
    _fst="$(printf '%s' "$_states" | jq -r --arg k "$_fi" '.[$k] // ""' 2>/dev/null || true)"
    _out="$(printf '%s' "$_out" | jq -c --arg i "$_fi" --arg p "$_fp" --arg s "$_fs" --arg st "$_fst" \
      --arg m "$(fix_mark "$_fs" "$_frc" "$_fo" "$_fst" "$_fver")" --arg c "$_fc" --arg sub "$_fsub" --arg url "$(issue_url "$_fp" "$_fi")" \
      --arg ver "$_fver" --arg ct "$_fct" --arg rc "$_frc" \
      '. + [{id:$i, plat:$p, status:$s, state:$st, mark:$m, commit:$c, subject:$sub, url:$url,
             verified:($ver == "true"), ct:($ct | tonumber? // 0), rc:$rc}]')"
  done < <(jq -r '(.mapped // {}) | to_entries[]
      | [.key, (.value.platform // ""), (.value.status // ""), (.value.commit // "-"),
         (.value.release_check // "ok"), ((.value.old_build_events // 0) | tostring),
         ((.value.verified // false) | tostring), ((.value.commit_epoch // 0) | floor | tostring),
         ((.value.subject // "") | split("\n")[0] | .[0:60])] | @tsv' "$_f" 2>/dev/null || true)
  printf '%s' "$_out"
}
