#!/usr/bin/env bash
# 核心层（Functional Core）——issue 的 24 小时 / 7 天 / 30 天次数、每日走势、集中度、Firebase 信号
# （change crash-card-firebase-windows）。日报与周报的卡片 / 群消息 / 文档首屏都从这里取，⛔ 不在两个脚本里各写一份。
#
# ⛔ 本层是**纯函数**：所有输入经位置参数传入，输出经 stdout 返回；不读写文件、不查数据、不引用脚本全局变量。

# issue_win_attach：把取数结果变成每条 issue 的展示字段。
#   $1 = 条目 JSON [{plat:"ios|android", id, …}]
#   $2 = 窗口行 JSON（crash-issue-windows.sql 两端合并；bq 的数字是字符串）
#   $3 = 控制台数据 JSON（fetch-console-stats.py 的产物；{} = 没取到）
#   $4 / $5 = iOS / Android 的控制台 issue 链接前缀
# → 每条补 .win；没有对应窗口行的条目**不补**，渲染侧据此写「没取到」，⛔ 不写成 0。
#   .win = {cols:[{k,n,u,url}…3 个], brief:"13 / 17 / 18", text:"24 小时 13 次 4 台 · …", trend, focus, signal}
#   focus / signal 没有内容时为空串。
issue_win_attach() {
  jq -cn --argjson items "$1" --argjson rows "$2" --argjson con "$3" --arg pi "$4" --arg pa "$5" '
    def num: (. // 0) | tonumber;
    # 走势字符：最小值到最大值分 8 档；全部相等画成一条中线
    def spark: . as $v | ($v | min) as $lo | ($v | max) as $hi
      | [ $v[] | if $hi == $lo then "▄" else ((. - $lo) / ($hi - $lo) * 7 | floor) as $i | "▁▂▃▄▅▆▇█"[$i:$i + 1] end ] | join("");
    def pctof($n; $all): ($n / $all * 100 | round);
    # 集中度：每个维度次数最多的值，占比 ≥ 40% 才点名；不到就写「分散」，⛔ 不点一个只占一两成的名字误导排查
    def focus($plat):
      if .fw == null then "" else
        (.fw | tonumber) as $fw
        | (if $fw == 1 then (.n24 | num) elif $fw == 7 then (.n7 | num) else (.n30 | num) end) as $all
        | (if $fw == 1 then (.u24 | num) elif $fw == 7 then (.u7 | num) else (.u30 | num) end) as $dev
        | (if $fw == 1 then "24 小时" else "\($fw) 天" end) as $span
        # ⚠️ 尖括号换成 ‹›：SwiftUI 的页面名带泛型，原样进卡片会被 markdown 当标签吞掉（与标题同一处理）
        | ([ (.top // [])[] | {key:.k, value:{v:(.v | gsub("<"; "‹") | gsub(">"; "›")), n:(.n | num)}} ] | from_entries) as $t
        | def one($k; name; loose): $t[$k] as $x
            | if $x == null then empty
              elif pctof($x.n; $all) >= 40 then ($x.v | name) + " **\(pctof($x.n; $all))%**"
              else loose end;
          [ one("os"; (if $plat == "ios" then "iOS " else "Android " end) + .; "系统版本分散"),
            one("screen"; .; "页面分散"),
            one("model"; .; "机型分散"),
            one("fg"; (if . == "FOREGROUND" then "前台" else "后台" end); empty) ]
        | if $dev == 1 then
            # 只有 1 台设备时每个维度都是 100%，说「集中」是同义反复：只列这台设备是什么，不写百分比
            ([ $t.model.v, (if $t.os then (if $plat == "ios" then "iOS " else "Android " end) + $t.os.v else null end), $t.screen.v ]
             | map(select(. != null)) | join(" · ")) as $one
            | "🎯 \($span)内只有 1 台设备" + (if $one == "" then "" else "：" + $one end)
          elif length == 0 then "" else "🎯 \($span)集中在：" + join(" · ") end
      end;
    ["Jan","Feb","Mar","Apr","May","Jun","Jul","Aug","Sep","Oct","Nov","Dec"] as $mon
    | def md($m; $d): (($mon | index($m)) + 1 | tostring | if length < 2 then "0" + . else . end) + "-" + ($d | if length < 2 then "0" + . else . end);
      # Firebase 自己打的标记。含义见 https://firebase.google.com/docs/crashlytics/troubleshooting
      def sig1:
        if .signal == "SIGNAL_REGRESSED" then
          (((.description // "") | capture("closed on (?<m1>[A-Z][a-z]{2}) (?<d1>[0-9]+), [0-9]+ but regressed on (?<m2>[A-Z][a-z]{2}) (?<d2>[0-9]+), [0-9]+ in version (?<v>[^ ]+)")
            | "\(md(.m1; .d1)) 关闭，\(md(.m2; .d2)) 在 \(.v) 重现") // "关闭后重现")
        elif .signal == "SIGNAL_FRESH" then "近 7 天首次出现"
        elif .signal == "SIGNAL_EARLY" then "多数崩在启动 5 秒内"
        elif .signal == "SIGNAL_REPETITIVE" then "同一台设备反复崩（平均 ≥3 次）"
        else (.signal // "" | sub("^SIGNAL_"; "")) end;
      ([ $rows[]? | {key:.issue_id, value:.} ] | from_entries) as $r
    | [ $items[] | . as $x | $r[$x.id] as $w
        | if $w == null then $x else
            ($w.until_ms | num) as $end
            | (if $x.plat == "ios" then $pi else $pa end) as $pre
            | [ ["24 小时", $w.n24, $w.u24, 1], ["7 天", $w.n7, $w.u7, 7], ["30 天", $w.n30, $w.u30, 30]
                | {k:.[0], n:(.[1] | num), u:(.[2] | num),
                   url:(if $pre == "" then "" else "\($pre)\($x.id)?&time=\($end - .[3] * 86400000):\($end)" end)} ] as $c
            | ([ ($w.daily // [])[] | num ]) as $d
            | ([ ($con.signals[$x.id] // [])[] | sig1 ] | map(select(. != ""))) as $s
            | $x + {win:{
                cols:$c,
                brief:([ $c[].n | tostring ] | join(" / ")),
                text:([ $c[] | "\(.k) \(.n) 次 \(.u) 台" ] | join(" · ")),
                trend:(if ($d | length) == 0 then "" else "近 7 天每日 " + ($d | spark) end),
                daily:([ $d[] | tostring ] | join("·")),
                focus:($w | focus($x.plat)),
                signal:(if ($s | length) == 0 then "" else "🔁 Firebase 信号：" + ($s | join(" · ")) end)}}
          end ]'
}

# 两份报告的 jq 程序共用的定义，拼在各自程序的最前面：jq … "$(issue_card_defs)"'…'
#   winrow       .win → 三个窗口并排的 column_set，次数带 Firebase 时间窗链接
#   wintail      .win → 走势 / 集中度 / 信号三行（没有的不出）
#   ublock       有窗口数据的 🚨 条目：上=标题与理由，中=三个窗口，下=走势等与负责人，最下=「堆栈」按钮
#   winlines     .win → 群消息 / 文档用的文字行数组（与卡片同一份 .win，F35）；没有窗口数据时是空数组
#   winbrief     .win → 「13 / 17 / 18」；没取到是「—」，⛔ 不是 0
issue_card_defs() {
  cat <<'JQ'
  def grey($s): "<font color='grey'>" + $s + "</font>";
  def winrow:
    {tag:"column_set", flex_mode:"none", horizontal_spacing:"6px",
     columns:[ .win.cols[] | {tag:"column", width:"weighted", weight:1, background_style:"bg-white", padding:"6px 4px 6px 4px",
       elements:[{tag:"markdown", text_align:"center",
         content:(grey(.k) + "\n" + (if .url == "" then "**\(.n) 次**" else "[**\(.n) 次**](\(.url))" end) + "\n" + grey("\(.u) 台"))}]} ]};
  def wintail:
    [ (if .win.trend == "" then empty else "📈 " + .win.trend + "　" + grey(.win.daily) end),
      (.win.focus | select(. != "")), (.win.signal | select(. != "")) ] | join("\n");
  def ublock($head; $tail; $u):
    {tag:"column_set", flex_mode:"none", background_style:"red-50", margin:"4px 0px 4px 0px",
     columns:[{tag:"column", width:"weighted", weight:1, padding:"8px 8px 8px 8px", vertical_spacing:"6px",
       elements:([{tag:"markdown", content:$head}, winrow]
         + (([wintail, ($tail | ltrimstr("\n"))] | map(select(. != "")) | join("\n")) as $t
            | if $t == "" then [] else [{tag:"markdown", content:$t}] end)
         + (if $u == "" then [] else
              [{tag:"button", text:{tag:"plain_text", content:"堆栈"}, type:"default", size:"small",
                behaviors:[{type:"open_url", default_url:$u}]}] end))}]};
  def winmiss: "⚠️ 24 小时 / 7 天 / 30 天次数本轮没取到";
  def winlines: if .win == null then [] else
    [ .win.text, (if .win.trend == "" then empty else .win.trend + " " + .win.daily end),
      (.win.focus | select(. != "")), (.win.signal | select(. != "")) ] end;
  def winbrief: (.win.brief // "—");
JQ
}

# 📈 健康度，日报周报共用（change crash-card-health-windows）。卡片和群消息文字版都从同一份数据出，⛔ 不各写一份（F35）。
# 数据由 bin/lib/health.sh 的 health_data 组好，每端一个对象：
#   {name, ver, note, newest, wins:[{k,u,s}], items:[{name,st,val,hint,why}], crash:{head,rows}, perf:{head,rows}, worst, stale, same30}
#   stale = 这一端性能数据停更的说明（空 = 没停更）；有它就不给蓝底
#   st = red / yellow / green / miss，判定在 health_data 里走 traffic_light，⛔ 这里只摆放、不判定。
#   health_elems($foot; $short) → 卡片元素数组：每端一个色底块（三个窗口 + 结论），下面一个收起的「全部指标」面板；$short 非空时面板换成这句话
#   health_plain($foot)   → 群消息用的 markdown
# 底色：蓝 = 都正常，橙 = 有偏高，红 = 有亮红，灰 = 有指标没取到、或性能停更，且其余正常。⛔ 全版本的数字不判灯、不上色。
health_card_defs() {
  cat <<'JQ'
  def hgrey($s): "<font color='grey'>" + $s + "</font>";
  def hpct: if . == "" then "没取到" else . + "%" end;
  def hverdict:
    (.items | length) as $n
    | [.items[] | select(.st == "red")] as $r | [.items[] | select(.st == "yellow")] as $y | [.items[] | select(.st == "miss")] as $m
    # crash-free 是越低越差，混在里面时不能笼统说「偏高」
    | (if any($y[]; .name | startswith("crash-free")) then "项超黄线" else "项偏高" end) as $yw
    | (if ($m | length) == 0 then "" else hgrey("，\($m | length) 项没有数据") end) as $mt
    | . as $h | (if ($r | length) > 0 then
         {bg:"red-50", t:("🔴 <font color='red'>\($n) 项里 \($r | length) 项亮红" + (if ($y | length) > 0 then "，\($y | length) \($yw)" else "" end) + "</font>" + $mt)}
       elif ($y | length) > 0 then {bg:"orange-50", t:("🟡 <font color='orange'>\($n) 项里 \($y | length) \($yw)</font>" + $mt)}
       elif ($m | length) > 0 then {bg:"grey-50", t:("⚠️ \($n) 项里 \($m | length) 项没有数据" + (if ($m | length) < $n then "，其余正常" else "" end))}
       elif .stale != "" then {bg:"grey-50", t:"⚠️ \($n) 项都没超线，但性能是旧数据"}
       else {bg:"blue-50", t:"✅ <font color='blue'>\($n) 项指标都正常</font>"} end)
    + {lines:([ $r[] | "\(.name) <font color='red'>**\(.val)**</font>" + hgrey("　" + .hint) ]
              + [ $y[] | "\(.name) <font color='orange'>**\(.val)**</font>" + hgrey("　" + .hint) ]
              + [ $m | group_by(.why)[] | hgrey("没有数据：" + ([.[].name] | join("、")) + "（" + .[0].why + "）") ] + (if $h.stale == "" then [] else [hgrey("⚠️ " + $h.stale)] end))};
  def hbottom: if .ver == "" then "⚠️ 没有判定版本，只有全部版本的数" else
    hverdict as $v | ([ "**\(.ver)**\(.note)　" + $v.t ] + $v.lines + (if .newest == "" then [] else [hgrey(.newest)] end)) | join("\n") end;
  def htable: "| " + (.head | join(" | ")) + " |\n|" + ([ .head[] | "---|" ] | join("")) + "\n" + ([ .rows[] | "| " + join(" | ") + " |" ] | join("\n"));
  # 卡片里的明细用分栏对齐，⛔ 不用表格：一张卡最多 5 张表（markdown 表格也算），其余段落日报已用 4 张、周报已用 5 张，超了整张卡拒收（F88）。
  # 每行靠换行对齐，格子里 ⛔ 不放会折行的长文；小字号是为了手机上「crash-free 会话」不折行。
  def hgrid: . as $g | {tag:"column_set", flex_mode:"none", horizontal_spacing:"6px", columns:[ range($g.head | length) as $i
    | {tag:"column", width:"weighted", weight:(if $i == 0 then 3 else 2 end), elements:[{tag:"markdown", text_size:"notation",
       content:([ if $i == 0 then "**\($g.head[0])**" else hgrey($g.head[$i]) end ] + [ $g.rows[][$i] ] | join("\n"))}]} ]};
  def hnote: [ .[] | select(.same30) | "\(.name) \(.ver)" ] as $s
    | "性能数据晚约 2 天导出，第一列是最近一个完整日" + (if ($s | length) == 0 then "" else "；" + ($s | join("、")) + " 的性能数据都在近 7 天内，30 天与 7 天相同" end);
  def htitle: ([ .[].ver ] | unique) as $u | if ($u | length) == 1 then $u[0] else ([ .[] | "\(.name) \(.ver)" ] | join(" · ")) end;
  # $short 非空：卡片装不下，「全部指标」面板换成这句话（写明去哪看）
  def health_elems($foot; $short):
    if length == 0 then [{tag:"markdown", content:hgrey("本轮没取到数据")}] else
    [ .[] | {tag:"column_set", flex_mode:"none", background_style:(if .ver == "" then "grey-50" else hverdict.bg end), margin:"4px 0px 4px 0px",
        columns:[{tag:"column", width:"weighted", weight:1, padding:"8px 8px 8px 8px", vertical_spacing:"6px",
          elements:[{tag:"markdown", content:"**\(.name)**"},
            {tag:"column_set", flex_mode:"none", horizontal_spacing:"6px",
             columns:[ .wins[] | {tag:"column", width:"weighted", weight:1, background_style:"bg-white", padding:"6px 4px 6px 4px",
               elements:[{tag:"markdown", text_align:"center", content:(hgrey(.k) + "\n**" + (.u | hpct) + "**\n" + hgrey("会话 " + (.s | hpct)))}]} ]},
            {tag:"markdown", content:hbottom}]}]} ]
    + ([ .[] | select(.ver != "") ] as $p | if ($p | length) == 0 then [] elif $short != "" then [{tag:"markdown", content:hgrey($short)}] else
      [{tag:"collapsible_panel", expanded:false, margin:"4px 0px 0px 0px",
        header:{title:{tag:"markdown", content:(($p | htitle) + " 全部指标 " + hgrey("· 点开看"))}, vertical_align:"center",
                icon:{tag:"standard_icon", token:"down-small-ccm_outlined", size:"16px 16px"}, icon_position:"right", icon_expanded_angle:-180},
        border:{color:"grey", corner_radius:"5px"}, padding:"6px 8px 6px 8px",
        elements:([ $p[] | {tag:"markdown", content:"**\(.name) \(.ver)**"}, (.crash | hgrid), (.perf | hgrid),
                           (if .worst == "" then empty else {tag:"markdown", content:hgrey(.worst)} end) ]
                  + [{tag:"markdown", content:hgrey($p | hnote)}])}] end)
    + [{tag:"markdown", content:hgrey($foot)}] end;
  def health_plain($foot):
    [ .[] | "**\(.name)**\n全部版本用户 crash-free：" + ([ .wins[] | "\(.k) \(.u | hpct)" ] | join(" · "))
            + "（会话 " + ([ .wins[] | .s | hpct ] | join(" / ")) + "）\n" + hbottom
            + (if .ver == "" then "" else "\n\n" + (.crash | htable) + "\n\n" + (.perf | htable) + (if .worst == "" then "" else "\n\n" + .worst end) end) ]
    + (if length == 0 then ["本轮没取到数据"] else [ ([ .[] | select(.ver != "") ] | if length == 0 then "" else hnote + "\n" end) + $foot ] end)
    | join("\n\n") | gsub("<font color=[a-z\u0027]*>"; "") | gsub("</font>"; "");
JQ
}

# 全版本 crash-free 两行：用户口径（Firebase 看板顶部那个数）+ 会话口径。⛔ 取不到写「没取到」，不留空也不写 0。
allver_cf_md() { # $1=用户口径（两位小数，不带 %；空=没取到） $2=会话口径（同） $3=行间分隔
  local u="— 本轮没取到" s="— 本轮没取到"
  if [ -n "$1" ]; then u="**$1%**"; fi
  if [ -n "$2" ]; then s="$2%"; fi
  printf '用户　%s%s会话　%s' "$u" "$3" "$s"
}

# 上面那份数的一行式，群消息与文档用，两份报告同一句话
allver_cf_line() { # $1=天数 $2=iOS 用户口径 $3=iOS 会话口径 $4=Android 用户口径 $5=Android 会话口径
  printf '全版本 crash-free（近 %s 天）：iOS %s；Android %s。用户口径 = Firebase 看板顶部那个数' \
    "$1" "$(allver_cf_md "$2" "$3" " · ")" "$(allver_cf_md "$4" "$5" " · ")"
}
