#!/usr/bin/env bash
# 外壳层——📈 健康度的取数、判灯、组数（change crash-card-health-windows）。L1 / L2 共用，⛔ 不要在两个脚本里各写一份。
# 版式在 core/window.sh 的 health_card_defs；阈值在 common.sh。
#
# 依赖（调用方先 source）：lib.sh（audit）、lib/common.sh、lib/bq.sh、lib/query.sh、lib/csv.sh、lib/windows.sh、core/{format,verdict,version,window}.sh。
# 调用方要先给好：
#   变量  TMP（m-*.json 所在目录）、CRASH_DAYS / PERF_DAYS（判灯窗口）、PERF_WIN_START / PERF_LCD、MIN_SESSIONS、
#         IOS_ALERT_VER / AND_ALERT_VER（判哪一版）、IOS_V1 / AND_V1（最新版，与判的那一版相同就不另起一行）、
#         IOS_PERF_MAX / AND_PERF_MAX、RUN_EPOCH、CONSOLE_JSON、HEALTH_CF_ALL（初值 {}）
#   函数  internal_build（只有最新版另起一行时才用）；state_text_perf 可选（性能缺数写得更细，只有日报有）
#
# m-<ios|and>-<版本>.json = 一个版本的全部数：.crash / .errtype / .perf / .adopt 是判灯窗口的，.crashw / .perfw 是三个时间窗的。

HEALTH_HEAD="大字 = 全部版本的用户 crash-free，和 Firebase 看板同一个算法"
health_foot() { printf '底色：蓝 = 都正常，橙 = 有偏高，红 = 有亮红，灰 = 有数据没取到 · %s' "$1"; }   # $1=底色看哪个窗口

# ── 查询助手（全部带版本过滤；{{VERSIONS}} 的值是带引号的逗号列表，谓词写在 SQL 文件里）──
vlist() { printf '"%s"' "$1"; }   # 单版本 → "1.5.4"（多版本形式保留给未来 N>1 的合并查询）

# ⚠️ q() 只服务性能三查（perf-traces / perf-screens / perf-network），窗口一律是**完整日闭区间**——
#    故直接收两端日期，不再收「天数」。⛔ 起止由调用方显式算好传入，本函数不设默认值：
#    共享层一旦有默认窗口，漏传时会静默用错窗口（bin/lib/query.sh 顶部同一条纪律）。
PERF_SCREENS_MAX=1000   # 只有 perf-screens.sql 用：取全部页面（样本 ≥20），慢帧最差与冻结最差各排各的
q() { # $1=sql文件 $2=表名 $3=起日 $4=止日 $5=版本 → CSV（无表头）
  local _t0=$SECONDS _rc=0 _out
  [ -n "$3" ] && [ -n "$4" ] || { echo "" ; return 0; }
  _out="$(trap - ERR; bqq csv "$(q_render "$1" TABLE="$2" LCD_START="$3" LCD_END="$4" VERSIONS="$(vlist "$5")" LIMIT="$PERF_SCREENS_MAX")" \
    | tail -n +2)" || _rc=$?
  audit query q "$(jq -cn --arg sql "$1" --arg tbl "$2" --arg from "$3" --arg to "$4" --arg ver "$5" \
    --argjson rows "$(printf '%s' "$_out" | grep -c . || true)" --argjson secs "$((SECONDS - _t0))" --argjson rc "$_rc" \
    '{fn:"q",sql:$sql,table:$tbl,from:$from,to:$to,version:$ver,rows:$rows,secs:$secs,rc:$rc}')"
  [ -n "$_out" ] && printf '%s\n' "$_out"
  return 0
}
qc() { # $1=sql文件 $2=crashlytics表 $3=sessions表 $4=窗口天数 $5=版本 → JSON
  # 崩溃查询用 --format=json + jq 渲染：issue 标题是自由文本可能含逗号，CSV+awk 会错列。
  local _t0=$SECONDS _rc=0 _out
  # ⚠️ VER_FILTER 是**整条谓词**（crash-nonfatal-issues.sql 用它）：日报按版本分列故传完整过滤；
  #    台账跨版本追踪传空串。⛔ 多传占位符不是异常——qc 是通用包装，某份 SQL 用不到几个是设计如此。
  _out="$(trap - ERR; bqq json "$(q_render "$1" TABLE="$2" SESSIONS_TABLE="$3" DAYS="$4" \
                  VERSIONS="$(vlist "$5")" VER_FILTER="AND application.display_version IN ($(vlist "$5"))" \
                  LIMIT="${ISSUE_LIMIT:-20}" FG_NORM="${SQL_FG_NORM}")")" || _rc=$?
  audit query qc "$(jq -cn --arg sql "$1" --arg tbl "$2" --arg days "$4" --arg ver "$5" \
    --argjson rows "$(printf '%s' "${_out:-[]}" | jq 'length' 2>/dev/null || echo -1)" --argjson secs "$((SECONDS - _t0))" --argjson rc "$_rc" \
    '{fn:"qc",sql:$sql,table:$tbl,days:$days,version:$ver,rows:$rows,secs:$secs,rc:$rc}')"
  [ -n "$_out" ] && printf '%s\n' "$_out"
  return 0
}
csv() { csv_field1 "$1" "$2"; }   # bq CSV 取列一律走 bin/lib/csv.sh，⛔ 不得裸 cut -d,

resolve_versions() { # $1=sessions表 $2=窗口天数 → CSV「version,sessions,devices,devs_perf_on,max_build_tail3」（无表头，未排序）
  # ⚠️ 2026-09-17 起多两列（内部构建判据）。既有消费者只取第 1~3 列，⛔ 形态兼容。
  [ -n "$1" ] || return 0
  bqq csv "$(q_render latest-versions.sql TABLE="$1" DAYS="$2" MIN_SESSIONS="$MIN_SESSIONS")" \
    | tail -n +2 || true
}

# ── 三态数据判定（design D6，顺序不可颠倒）────────────────────────
# 1 表不存在 → table_missing；2 表整体窗口内无数据 → stale；3 表有数据但该版本 0 行 → no_version
data_state() { # $1=表 $2=该版本查询是否有行(非空且非0即有) $3=表整体 MAX 时间戳 $4=停更天数（空=未停更）
  if [ -z "$1" ]; then echo table_missing; return 0; fi
  if [ -n "$2" ] && [ "$2" != "0" ]; then echo ok; return 0; fi
  # 第 2 态不能只判「MAX 为空」：表里存着 08-17 的数据、导出却已断更 4 天时，MAX 非空，
  # 判定就会掉进第 3 态「该版本无数据」——那是「新版刚发」的常态噪音，没人会追。
  # 2026-08-21 实测：firebase_performance 断更 4 天，日报每天照出，没有任何信号（stale_days()）。
  if [ -z "$3" ] || [ -n "${4:-}" ]; then echo stale; return 0; fi
  echo no_version
}
# 崩溃段单独判定：有会话就有分母，「0 条致命事件」是结论本身（0 崩溃），不是缺数。
# 渲染成「该版本无数据」会让「这版没崩过」这个最该被看见的好消息消失。
crash_state() { # $1=crashlytics表 $2=表整体 MAX 时间戳
  [ -n "$1" ] || { echo table_missing; return 0; }
  [ -n "$2" ] && echo ok || echo stale
  return 0
}
# CELL_BREVITY=1 时用短文案（卡片用）。
# ⚠️ 起因：性能停更时，「⚠️ 数据未同步（截至 2026-08-18 06:59 UTC）」这一句会在
# 8 个格子里各重复一遍，把 CardKit 表格的列宽整个撑爆——实测桌面端就已经截断成
# 「⚠️ 数据未同步（截至...」，信息量归零。而**截止时刻在卡片顶部的黄色摘要行里已经说过了**，
# 格子里重复 8 遍纯属浪费。文档不受此限（有的是宽度），仍给完整文案。
CELL_BREVITY=0
state_text() { # $1=state $2=表整体最新时间戳 → 单元格文案
  case "$1" in
    ok)            printf '';;
    table_missing) [ "$CELL_BREVITY" = 1 ] && printf '表未同步' || printf '表未同步';;
    stale)         if [ "$CELL_BREVITY" = 1 ]; then printf '⚠️ 停更'
                   else printf '⚠️ 数据未同步（截至 %s）' "${2:-—}"; fi;;
    no_version)    [ "$CELL_BREVITY" = 1 ] && printf -- '— 无数据' || printf -- '— 该版本无数据';;
  esac
}

# 只有一端停更时，窗口终点跟着另一端走，停更端在 7 天窗口里还剩几天旧数据——会被判成「都正常」。
# 近 PERF_STALE_DAYS 个完整日一天都没有的，不取数，走「停更」那一态（窗口还是 3 天时，它自然是空的）。
perf_lagging() { # $1=这一端表的最新时间戳 → 1 或空
  [ -n "$1" ] && [ -n "$PERF_LCD" ] || return 0
  if [[ "$(day_shift "${1:0:10}" -1)" < "$(day_shift "$PERF_LCD" "-$((PERF_STALE_DAYS - 1))")" ]]; then printf 1; fi
}
perf_max_of()   { [ "$1" = ios ] && printf '%s' "$IOS_PERF_MAX"   || printf '%s' "$AND_PERF_MAX"; }
perf_stale_of() { stale_days "$RUN_EPOCH" "$(perf_max_of "$1")" "$PERF_STALE_DAYS"; }   # 停更几天（空 = 没停更）

# 一个版本在判灯窗口里的性能数：日报每个版本都取，周报只取健康度判的那一版。明细留在 $TMP/{traces,screens,screens-all,net,frames}-$1.csv
collect_perf() { # $1=平台键-版本（文件名用） $2=版本 $3=perf表 $4=perf表最新时间戳 $5=perf停更天数（空=未停更）→ m-*.json 的 .perf 一节
  local v="$2" traces="$TMP/traces-$1.csv" screens="$TMP/screens-$1.csv" net="$TMP/net-$1.csv"
  local p50="" p95="" p_n="" wscreen="" wslow="" frozen="" neterr="" pstate prows=0
  local wsamples="" wnet="" wnet_pct=""
  local frames="$TMP/frames-$1.csv" slow_all="" frozen_all="" frames_n=""
  local allscr="$TMP/screens-all-$1.csv" fzrow="" fzscreen="" fzsamples=""
  : > "$traces"; : > "$screens"; : > "$net"; : > "$frames"; : > "$allscr"
  if [ -n "$3" ] && [ -n "$PERF_LCD" ] && ! { [ -n "${5:-}" ] && [ -n "$(perf_lagging "$4")" ]; }; then
    q perf-traces.sql  "$3" "$PERF_WIN_START" "$PERF_LCD" "$v" > "$traces"  || true
    # ⚠️ BQ_MAX_ROWS 必须给：bq 默认只回 100 行且不报错。$screens 仍是慢帧前 10（文档明细表用），$allscr 是全部页面
    BQ_MAX_ROWS="$PERF_SCREENS_MAX" q perf-screens.sql "$3" "$PERF_WIN_START" "$PERF_LCD" "$v" > "$allscr" || true
    sed -n 1,10p "$allscr" > "$screens"
    q perf-network.sql "$3" "$PERF_WIN_START" "$PERF_LCD" "$v" > "$net"     || true
    # 慢帧 / 冻结的平台整体窗口值（判灯用，change crash-report-attention-tiers D3）。
    # ⛔ 不计入 prows：它与 screens 同源（SCREEN_TRACE），screens 为空时它也为空，计两次会掩盖缺数三态。
    q perf-platform-frames.sql "$3" "$PERF_WIN_START" "$PERF_LCD" "$v" > "$frames" || true
  fi
  prows=$(( $(wc -l < "$traces") + $(wc -l < "$screens") + $(wc -l < "$net") ))
  # `|| true` 不是防御性冗余：性能表停更时 traces 为空，grep 无匹配返回 1，pipefail 把整条
  # 管道判成失败；命令替换的子 shell 继承 set -e + errtrace，于是良性的「没这行」被 ERR trap
  # 当成故障告警发出去（2026-08-21 07:00：4 个版本 × 2 处 = 群里连发 8 张误报卡）。
  p50="$(int "$(grep '^_app_start,' "$traces" 2>/dev/null | cut -d, -f3 | head -1 || true)")"
  p95="$(int "$(grep '^_app_start,' "$traces" 2>/dev/null | cut -d, -f4 | head -1 || true)")"
  # ⚠️ 第 2 列是 `COUNT(*) AS n`（perf-traces.sql），2026-09-16 前一直没被读——
  #    于是 1 个样本也照样渲染成 P50/P95 数字发出去（F50）。⛔ 同一条 grep，不多一次取数。
  p_n="$(int "$(grep '^_app_start,' "$traces" 2>/dev/null | cut -d, -f2 | head -1 || true)")"
  wscreen="$(csv "$screens" 1)"
  wslow="$(pct "$(csv "$screens" 3)")"
  # 冻结最差页 = 全部页面里冻结率最高的那个。⛔ 不取慢帧最差页那一行：2026-12-30 实测 Android 报 0%，真正最差的是 5.79%。
  # ⛔ 不走 pct()：1 位小数会把 0.09 写成 0.1（与 frozen_all 同一条理由）
  fzrow="$(csv2tsv < "$allscr" | sort -t$'\t' -k4,4 -gr | sed -n 1p)"
  fzscreen="$(printf '%s' "$fzrow" | cut -f1)"; fzsamples="$(printf '%s' "$fzrow" | cut -f2)"; frozen="$(printf '%s' "$fzrow" | cut -f4)"
  neterr="$([ -s "$net" ] && csv2tsv < "$net" | awk -F'\t' '{e+=$5; n+=$2} END{if(n>0) printf "%.2f", e/n*100}' || echo "")"
  neterr="$(pct "$neterr")"
  # 最差页的样本量：94% 慢帧率在 3 次打开和 3000 次打开上是完全不同的结论（决策 D5）
  wsamples="$(csv "$screens" 2)"
  # 最差接口 = 错误率最高的那条。崩溃给了最差 issue、慢帧给了最差页面，接口只给总数，三者不对称（决策 D7）
  if [ -s "$net" ]; then
    wnet="$(csv2tsv < "$net" | awk -F'\t' 'NF>=6 && $6+0 > mx {mx=$6+0; n=$1} END{print n}')"
    wnet_pct="$(pct "$(csv2tsv < "$net" | awk -F'\t' 'NF>=6 && $6+0 > mx {mx=$6+0} END{if(mx>0) print mx}')")"
  fi
  pstate="$(data_state "$3" "$prows" "$4" "${5:-}")"
  frames_n="$(csv "$frames" 1)"
  # 样本不足不给值（空 → 「— 样本不足」、不判灯），与启动 P95 的样本闸门同一纪律
  if [ -n "$frames_n" ] && [ "$(awk -v a="$frames_n" -v b="$PERF_FRAMES_SAMPLE_MIN" 'BEGIN{print (a>=b)}')" = "1" ]; then
    # ⛔ 冻结不走 pct()：它格式化到 1 位小数，0.51 → 0.5 正好压在黄线上被判绿（2026-10-11 实算 Android 1.8.2 = 0.51）
    slow_all="$(pct "$(csv "$frames" 2)")"; frozen_all="$(csv "$frames" 3)"
  fi
  jq -cn --arg pstate "$pstate" --arg p50 "$p50" --arg p95 "$p95" --arg pn "$p_n" --arg wscreen "$wscreen" --arg wslow "$wslow" \
    --arg frozen "$frozen" --arg fzscreen "$fzscreen" --arg fzsamp "$fzsamples" --arg neterr "$neterr" \
    --arg wsamp "$wsamples" --arg wnet "$wnet" --arg wnetp "$wnet_pct" \
    --arg slowall "$slow_all" --arg frozenall "$frozen_all" --arg framesn "$frames_n" \
    '{state:$pstate, p50:$p50, p95:$p95, start_samples:$pn, worst_screen:$wscreen, worst_slow:$wslow,
      frozen:$frozen, frozen_screen:$fzscreen, frozen_samples:$fzsamp, net_err:$neterr,
      worst_samples:$wsamp, worst_net:$wnet, worst_net_pct:$wnetp,
      slow_all:$slowall, frozen_all:$frozenall, frames_n:$framesn}'
}

# 取值助手：$1=plat $2=版本 $3=jq 路径（如 crash.rate_pct）
mv_() { local f="$TMP/m-$1-$2.json"; [ -s "$f" ] || { echo ""; return 0; }
  jq -r --arg p "$3" 'getpath($p | split(".")) // "" | tostring' "$f" 2>/dev/null || echo ""; }
# 启动 P95 的判定值：样本不足 PERF_P95_SAMPLE_MIN 不判（空）。告警行、健康度、下钻都从这里取，⛔ 不各自读 perf.p95
p95_judged() { # $1=plat $2=版本
  local n; n="$(mv_ "$1" "$2" perf.start_samples)"
  if [ -n "$n" ] && [ "$n" -ge "$PERF_P95_SAMPLE_MIN" ] 2>/dev/null; then mv_ "$1" "$2" perf.p95; fi
}
# 小样本提示（版本级，取代原平台级口径）
sample_note() { # $1=plat $2=版本
  local s; s="$(mv_ "$1" "$2" adopt.sessions)"
  [ -n "$s" ] || { printf ''; return 0; }
  if [ "$(awk -v a="$s" -v b="$SAMPLE_SESSION_MIN" 'BEGIN{print (a<b)}')" = "1" ]; then
    # 卡片里只留一个警告符号——「样本小」三个字在窄列里会把整格挤到截断
    [ "$CELL_BREVITY" = 1 ] && printf ' ⚠️' || printf ' ⚠️ 样本小'
  fi
  return 0
}

# ── 健康度的三个时间窗 + 退化比较的 3 天值（change crash-card-health-windows）────────
# 结果并进各版本的 m-*.json：.crashw / .perfw 以窗口天数为键，mv_ 直接按路径取（perfw.3.p95）。
# ⛔ 判灯窗口（崩溃 CRASH_DAYS、性能 PERF_DAYS）的值照抄 .crash / .perf，不重算——同一个数只能有一个来源。
# ⛔ 取不到就没有那个键，渲染写「没取到」；不写 0，不中断跑批。
health_merge() { # $1=plat $2=版本 $3=jq 程序 $4=数据 JSON → 就地并进 m-*.json；数据坏了就不动
  local f="$TMP/m-$1-$2.json" out=""
  [ -s "$f" ] || return 0
  out="$(trap - ERR; jq -c --argjson d "$4" --arg cd "$CRASH_DAYS" --arg pd "$PERF_DAYS" --argjson fmin "$PERF_FRAMES_SAMPLE_MIN" "$3" "$f" 2>/dev/null)" || out=""
  if [ -n "$out" ]; then printf '%s\n' "$out" > "$f"; fi
  return 0
}
perf_windows_fetch() { # $1=plat $2=版本 $3=perf表 $4=窗口天数清单（逗号分隔，⚠️ 升序：最后一个最长）
  local rows="" rc=0 t0=$SECONDS from
  [ -n "$2" ] && [ -n "$3" ] && [ -n "$PERF_LCD" ] || return 0
  from="$(day_shift "$PERF_LCD" "-$((${4##*,} - 1))")"
  rows="$(trap - ERR; bqq json "$(q_render perf-windows.sql TABLE="$3" WINS="$4" LCD_START="$from" LCD_END="$PERF_LCD" VERSIONS="$(vlist "$2")")")" || rc=$?
  audit query perf_windows "$(jq -cn --arg tbl "$3" --arg wins "$4" --arg from "$from" --arg to "$PERF_LCD" --arg ver "$2" \
    --argjson secs "$((SECONDS - t0))" --argjson rc "$rc" \
    '{fn:"perf_windows",sql:"perf-windows.sql",table:$tbl,wins:$wins,from:$from,to:$to,version:$ver,secs:$secs,rc:$rc}')"
  # 小数位与样本闸门同 collect_perf：慢帧 / 接口错误 1 位，冻结保留 2 位；SCREEN_TRACE 不够就不给慢帧 / 冻结
  health_merge "$1" "$2" '
    def s(f): if . == null then "" else (tonumber | f | tostring) end;
    .perf as $p | .perfw = ([ $d[]? | (.frames_n | tonumber) as $fn | {key:.win, value:{
        start_samples:(.start_n | s(.)), p95:(.p95_ms | s(round)), frames_n:(.frames_n | s(.)),
        slow_all:(if $fn < $fmin then "" else (.slow_pct | s(. * 10 | round / 10)) end),
        frozen_all:(if $fn < $fmin then "" else (.frozen_pct | s(.)) end),
        net_err:(.net_err_pct | s(. * 10 | round / 10))}} ] | from_entries)
    | .perfw[$pd] = ($p | {start_samples, p95, frames_n, slow_all, frozen_all, net_err})
    # 30 天的样本数和判灯窗口一样多 = 同一批数据，P95 沿用判灯窗口的（APPROX_QUANTILES 重算会差几毫秒）
    | if .perfw["30"] != null and .perfw["30"].start_samples == $p.start_samples then .perfw["30"].p95 = $p.p95 else . end' "${rows:-[]}"
}
crash_windows_fetch() { # $1=plat $2=版本 $3=crash表 $4=sess表
  local d rate et="" cev sess cs anr bad cf acc='{}' csv7="" csv30=""
  [ -n "$2" ] && [ -n "$3" ] && [ -n "$4" ] || return 0
  for d in 1 30; do
    # 崩溃表是空的或没查到：分子恒为 0，会算出 100%，所以一个窗口都不算
    [ "$(mv_ "$1" "$2" crash.state)" = ok ] || break
    rate="$(qc crash-rate.sql "$3" "$4" "$d" "$2")" || rate=""
    IFS=$'\t' read -r cev sess cs <<< "$(printf '%s' "${rate:-[]}" | jq -r '.[0] // {} | [.crash_events // "-", .sessions // "-", .crash_sessions // "-"] | @tsv' 2>/dev/null || true)"
    [ "${sess:--}" != "-" ] || continue
    anr=""
    if [ "$1" = and ]; then
      et="$(qc crash-error-types.sql "$3" "" "$d" "$2")" || et=""
      anr="$(printf '%s' "${et:-[]}" | jq -r '.[0].anr_events // empty' 2>/dev/null || true)"
    fi
    bad="$(rate_pct "$cs" "$sess")"; cf=""
    if [ -n "$bad" ]; then cf="$(awk -v b="$bad" 'BEGIN{printf "%.2f", 100 - b}')"; fi
    acc="$(printf '%s' "$acc" | jq -c --arg d "$d" --arg cf "$cf" --arg bad "$bad" --arg rp "$(rate_pct "$cev" "$sess")" --arg ar "$(rate_pct "$anr" "$sess")" --arg s "$sess" \
      '. + {($d): {crash_free_pct:$cf, crash_free_bad:$bad, rate_pct:$rp, anr_rate_pct:$ar, sessions:$s}}')"
  done
  csv7="$(resolve_versions "$4" "$CRASH_DAYS")"; csv30="$(resolve_versions "$4" 30)"
  health_merge "$1" "$2" '
    . as $m | .crashw = $d.w
    | .crashw[$cd] = if $m.crash.state != "ok" then {} else {crash_free_pct:$m.crash.crash_free_pct, crash_free_bad:$m.crash.crash_free_bad, rate_pct:$m.crash.rate_pct,
                      anr_rate_pct:$m.errtype.anr_rate_pct, sessions:$m.crash.sessions} end
    | .crashw["1"].devices = $m.adopt.devices | .crashw[$cd].devices = $d.d7 | .crashw["30"].devices = $d.d30' \
    "$(jq -cn --argjson w "$acc" --arg d7 "$(ver_field "$csv7" "$2" 3)" --arg d30 "$(ver_field "$csv30" "$2" 3)" '{w:$w, d7:$d7, d30:$d30}')"
}
health_fetch() { # $1=plat $2=版本 $3=perf表 $4=crash表 $5=sess表 $6=判灯窗口的全版本会话 crash-free $7=性能窗口清单（逗号分隔，升序）→ 并进 m-*.json 和 HEALTH_CF_ALL
  local a="" b=""
  perf_windows_fetch "$1" "$2" "$3" "$7"
  crash_windows_fetch "$1" "$2" "$4" "$5"
  IFS=$'\t' read -r a _ <<< "$(allver_crashfree "$4" "$5" 1)"
  IFS=$'\t' read -r b _ <<< "$(allver_crashfree "$4" "$5" 30)"
  HEALTH_CF_ALL="$(printf '%s' "$HEALTH_CF_ALL" | jq -c --arg p "$1" --arg cd "$CRASH_DAYS" --arg a "${a:-}" --arg b "$6" --arg c "${b:-}" \
    '. + {($p): ({"1":$a, "30":$c} + {($cd):$b})}')"
}
health_cf_log() {
  echo "  全版本会话 crash-free：$(printf '%s' "$HEALTH_CF_ALL" | jq -r --arg cd "$CRASH_DAYS" 'to_entries | map("\(.key) " + ([.value["1", $cd, "30"] | if . == "" then "没取到" else . + "%" end] | join(" / "))) | join(" · ")')"
}

# 健康度：每端一份数据，**每个数字独立判灯**（design D3/D4），摆放在 core/window.sh 的 health_card_defs。
_hitem() { # $1=名称 $2=判定值 $3=红 $4=黄 $5=显示值 $6=阈值说明 $7=没有数据的原因 → TSV 一行
  local s; s="$(traffic_light "$2" "$3" "$4")"
  printf '%s\t%s\t%s\t%s\t%s\n' "$1" "${s:-miss}" "$5" "$6" "$7"
}
_hcell() { # $1=判定值 $2=红 $3=黄 $4=单位 $5=样本数 $6=样本下限 $7=显示值（空=同判定值）→ 表格一格；样本不够只标 ⚠️、不上色；没有值写调用方的 $miss
  if [ -z "$1" ]; then printf '%s' "${miss:-没取到}"
  elif [ -n "${6:-}" ] && [ "${5:-0}" -lt "$6" ] 2>/dev/null; then printf '%s%s ⚠️' "${7:-$1}" "$4"
  else cell_color "$1" "$2" "$3" "${7:-$1}$4"; fi
}
health_data() { # $1=plat键 $2=平台名 $3=控制台数据里的平台键 → JSON 对象；没有判定版本、全版本也没数时输出空
  local v nv d u s miss="" stale="" wins='[]' any="" items="" crows="" prows="" worst="" cst cwhy pwhy cfr cfy key lab row ib="" newest="" pmax same=false
  if [ "$1" = ios ]; then v="$IOS_ALERT_VER"; nv="$IOS_V1"; pmax="$IOS_PERF_MAX"; else v="$AND_ALERT_VER"; nv="$AND_V1"; pmax="$AND_PERF_MAX"; fi
  for d in 1 "$CRASH_DAYS" 30; do
    u="$(console_users_pct "$CONSOLE_JSON" "$3" "$d")"; s="$(printf '%s' "$HEALTH_CF_ALL" | jq -r --arg p "$1" --arg d "$d" '.[$p][$d] // ""')"
    any="${any}${u}${s}"
    wins="$(printf '%s' "$wins" | jq -c --arg k "$([ "$d" = 1 ] && echo "24 小时" || echo "$d 天")" --arg u "$u" --arg s "$s" '. + [{k:$k, u:$u, s:$s}]')"
  done
  if [ -z "$v" ]; then
    if [ -n "$any" ]; then jq -cn --arg n "$2" --argjson w "$wins" '{name:$n, ver:"", wins:$w}'; fi
    return 0
  fi
  CELL_BREVITY=1
  # ── 判灯：值与告警行同一来源（.crash / .errtype / .perf）
  cst="$(mv_ "$1" "$v" crash.state)"; cwhy="没取到"
  if [ "$cst" != ok ]; then cwhy="$(state_text "$cst" "")"; elif [ "$(mv_ "$1" "$v" crash.sessions)" = 0 ]; then cwhy="没有会话，算不出"; fi
  pwhy="样本不足"
  s="$(mv_ "$1" "$v" perf.state)"
  # 日报有日级历史，缺数原因写得更细（state_text_perf）；周报没有，只分「停更」和「没有数据」
  if [ "$s" = ok ]; then :; elif declare -F state_text_perf >/dev/null; then pwhy="$(state_text_perf "$s" "$1" "$v" "$pmax" "$(mv_ "$1" "$v" adopt.sessions)")"; else pwhy="$(state_text "$s" "$pmax")"; fi
  cfr="$(awk -v r="$CRASH_FREE_RED" 'BEGIN{printf "%.2f", 100-r}')"; cfy="$(awk -v y="$CRASH_FREE_YELLOW" 'BEGIN{printf "%.2f", 100-y}')"
  u="$(mv_ "$1" "$v" crash.crash_free_bad)"; s="$(mv_ "$1" "$v" crash.rate_pct)"
  if [ "$cst" != ok ]; then u=""; s=""; fi
  items="$(_hitem "crash-free 会话" "$u" "$cfr" "$cfy" "$(mv_ "$1" "$v" crash.crash_free_pct)%" "低于 ${CRASH_FREE_YELLOW}% 偏低，低于 ${CRASH_FREE_RED}% 亮红" "$cwhy")
$(_hitem "崩溃率" "$s" "$CRASH_RATE_RED" "$CRASH_RATE_YELLOW" "${s}%" "超 ${CRASH_RATE_YELLOW}% 偏高，超 ${CRASH_RATE_RED}% 亮红" "$cwhy")"
  if [ "$1" = and ]; then
    s="$(mv_ "$1" "$v" errtype.anr_rate_pct)"; [ "$cst" = ok ] || s=""
    items="${items}
$(_hitem "ANR 率" "$s" "$ANR_RATE_RED" "$ANR_RATE_YELLOW" "${s}%" "超 ${ANR_RATE_YELLOW}% 偏高，超 ${ANR_RATE_RED}% 亮红" "$cwhy")"
  fi
  s="$(p95_judged "$1" "$v")"; u="$(mv_ "$1" "$v" perf.p95)"
  if [ -n "$u" ]; then u="只有 $(mv_ "$1" "$v" perf.start_samples) 个启动样本，${u}ms 仅供参考"; fi
  items="${items}
$(_hitem "启动 P95" "$s" "$START_P95_RED" "$START_P95_YELLOW" "${s}ms" "超 ${START_P95_YELLOW} 偏高，超 ${START_P95_RED} 亮红" "${u:-$pwhy}")"
  s="$(mv_ "$1" "$v" perf.slow_all)"
  items="${items}
$(_hitem "慢帧" "$s" "$SLOW_FRAME_RED" "$SLOW_FRAME_YELLOW" "${s}%" "超 ${SLOW_FRAME_YELLOW}% 偏高，超 ${SLOW_FRAME_RED}% 亮红" "$pwhy")"
  s="$(mv_ "$1" "$v" perf.frozen_all)"
  items="${items}
$(_hitem "冻结" "$s" "$FROZEN_RED" "$FROZEN_YELLOW" "${s}%" "超 ${FROZEN_YELLOW}% 偏高，超 ${FROZEN_RED}% 亮红" "$pwhy")"
  s="$(mv_ "$1" "$v" perf.net_err)"
  items="${items}
$(_hitem "接口错误" "$s" "$NET_ERR_RED" "$NET_ERR_YELLOW" "${s}%" "超 ${NET_ERR_YELLOW}% 偏高，超 ${NET_ERR_RED}% 亮红" "$pwhy")"
  # ── 全部指标：崩溃三窗（24 小时 / 7 天 / 30 天）、性能三窗（最近完整日 / 7 天 / 30 天）
  for key in crash_free_pct rate_pct anr_rate_pct devices; do
    [ "$key" != anr_rate_pct ] || [ "$1" = and ] || continue
    case "$key" in (crash_free_pct) lab="crash-free 会话";; (rate_pct) lab="崩溃率";; (anr_rate_pct) lab="ANR 率";; (*) lab="设备数";; esac
    row="$lab"; miss="没取到"
    if [ "$cwhy" != 没取到 ]; then miss="没有数据"; fi   # 原因写在上面的结论里，格子里只放短词（长了会折行、对不齐）
    for d in 1 "$CRASH_DAYS" 30; do
      s="$(mv_ "$1" "$v" "crashw.$d.$key")"; u="$(mv_ "$1" "$v" "crashw.$d.sessions")"
      case "$key" in
        (crash_free_pct) row="$row	$(_hcell "$(mv_ "$1" "$v" "crashw.$d.crash_free_bad")" "$cfr" "$cfy" "%" "$u" "$SAMPLE_SESSION_MIN" "$s")";;
        (rate_pct)       row="$row	$(_hcell "$s" "$CRASH_RATE_RED" "$CRASH_RATE_YELLOW" "%" "$u" "$SAMPLE_SESSION_MIN")";;
        (anr_rate_pct)   row="$row	$(_hcell "$s" "$ANR_RATE_RED" "$ANR_RATE_YELLOW" "%" "$u" "$SAMPLE_SESSION_MIN")";;
        (*)              row="$row	${s:-没取到}";;
      esac
    done
    crows="${crows}${row}
"
  done
  for key in p95 slow_all frozen_all net_err; do
    case "$key" in (p95) lab="启动 P95";; (slow_all) lab="慢帧";; (frozen_all) lab="冻结";; (*) lab="接口错误";; esac
    row="$lab"
    for d in 1 "$PERF_DAYS" 30; do
      s="$(mv_ "$1" "$v" "perfw.$d.$key")"
      # 三种缺法分开写：这一端没有数据（停更等，原因在结论里）/ 查到了但样本不够 / 查询没成
      if [ "$d" = "$PERF_DAYS" ]; then miss="$([ "$pwhy" = 样本不足 ] && echo 样本不足 || echo 没有数据)"
      elif [ -n "$(mv_ "$1" "$v" "perfw.$d.start_samples")" ]; then miss="样本不足"; else miss=""; fi
      case "$key" in
        (p95)        row="$row	$(_hcell "$s" "$START_P95_RED" "$START_P95_YELLOW" "ms" "$(mv_ "$1" "$v" "perfw.$d.start_samples")" "$PERF_P95_SAMPLE_MIN")";;
        (slow_all)   row="$row	$(_hcell "$s" "$SLOW_FRAME_RED" "$SLOW_FRAME_YELLOW" "%")";;
        (frozen_all) row="$row	$(_hcell "$s" "$FROZEN_RED" "$FROZEN_YELLOW" "%")";;
        (*)          row="$row	$(_hcell "$s" "$NET_ERR_RED" "$NET_ERR_YELLOW" "%")";;
      esac
    done
    prows="${prows}${row}
"
  done
  # 最差页只作线索、⛔ 不着色；次数必须带（94% 在 3 次打开和 3000 次打开上不是一回事）
  s="$(mv_ "$1" "$v" perf.worst_slow)"
  if [ -n "$s" ]; then worst="慢帧最差页 $(screen_brief "$(mv_ "$1" "$v" perf.worst_screen)") ${s}%（$(mv_ "$1" "$v" perf.worst_samples) 次）"; fi
  s="$(mv_ "$1" "$v" perf.frozen)"
  if [ -n "$s" ]; then worst="${worst} · 冻结最差页 $(screen_brief "$(mv_ "$1" "$v" perf.frozen_screen)") ${s}%（$(mv_ "$1" "$v" perf.frozen_samples) 次）"; fi
  s="$(mv_ "$1" "$v" perfw.30.start_samples)"
  if [ -n "$s" ] && [ "$s" != 0 ] && [ "$s" = "$(mv_ "$1" "$v" perf.start_samples)" ]; then same=true; fi
  # ⛔ 最新版必须可见（版本口径「让新版本被看见」）：判定版本因小样本回退时，最新版另起一行
  if [ -n "$nv" ] && [ "$nv" != "$v" ]; then
    if [ -n "$(internal_build "$1" "$nv")" ]; then ib=" · 内部构建"; fi
    newest="最新版 ${nv} · $(mv_ "$1" "$nv" adopt.devices) 设备$(sample_note "$1" "$nv")${ib}"
  fi
  s="$(perf_stale_of "$1")"
  if [ -n "$s" ]; then u="$(perf_max_of "$1")"; stale="性能数据停更 ${s} 天，截至 ${u:5:5}"; fi
  s="$(sample_note "$1" "$v")"
  CELL_BREVITY=0
  jq -cn --arg n "$2" --arg v "$v" --arg note "$s" --arg nw "$newest" --argjson w "$wins" --arg it "$items" --arg cr "$crows" --arg pr "$prows" \
    --arg worst "$worst" --arg stale "$stale" --argjson same "$same" --arg cd "$CRASH_DAYS 天" --arg pd "$PERF_DAYS 天" --arg lcd "${PERF_LCD:5}" '
    def lines($s): $s | split("\n") | map(select(. != "") | split("\t"));
    {name:$n, ver:$v, note:$note, newest:$nw, wins:$w, worst:$worst, stale:$stale, same30:$same,
     items:(lines($it) | map({name:.[0], st:.[1], val:.[2], hint:.[3], why:.[4]})),
     crash:{head:["崩溃", "24 小时", $cd, "30 天"], rows:lines($cr)},
     perf:{head:["性能", (if $lcd == "" then "最近一天" else $lcd end), $pd, "30 天"], rows:lines($pr)}}'
}
health_json() { printf '%s\n%s' "$(health_data ios iOS ios)" "$(health_data and Android android)" | jq -cs '.'; }
