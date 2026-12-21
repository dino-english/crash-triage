#!/usr/bin/env bash
# 核心层（Functional Core）——修复发版四态判定（change crash-fix-release-status，design D1/D2）
#
# ⛔ 本层是**纯函数**：所有输入经位置参数传入，输出经 stdout 返回；不读文件、不查数据、不读时钟、
#    不引用任何脚本全局变量。取数在 bin/fix-release-status.sh + bin/sql/fix-release-builds.sql。
#
# 判据是「修复提交之后的事件发生在哪个包上」，⛔ 不是只比时间（旧规则把旧包存量报成「修了仍在」，
# 2026-10-06 生产 19 条里 6 条说反）：
#   含修复的包上有事件            → 修了仍在
#   否则，含修复的包已上线        → 已发版待验（不含修复的包上仍有 N 次 → old_build_events=N）
#   否则                          → 已修未发版
#
# 「含修复的包」与「已上线」按端可得的信号判（design D2）：
#   iOS     含修复 = 首现晚于提交 且 上架包（perf_on>0）
#           ⛔ 不用 tag（缺 v1.8.1/v1.8.2，修复多为 cherry-pick 不在 tag 祖先链上）
#           ⛔ 内部包（perf_on=0）不算含修复：一次内测崩溃不得改判「修了仍在」（c3184f91 先例）
#   Android 含修复 = 版本号 ≥ fixed_in_version 且 首现晚于提交；fixed_in_version 为 null（进 main 无 tag）
#           时退回「首现晚于提交」
#
# 「已上线」两端统一以**公开商店当前版本**为准（change crash-fix-store-version，2026-10-21）：
#   已上线 = 商店版本 ≥ 含修复的最低版本
#     Android 含修复的最低版本 = fixed_in_version（最早包含提交的 V* tag）；为 null（没进任何 tag）→ 未上线
#     iOS     含修复的最低版本 = rel 清单里首现晚于提交的上架包的最低版本
#   ⛔ 旧判据「进了 main / 打了 tag 即上线」已订正：2026-10-19 V1.9.0 打 tag 后 6 条修复被移出「等发版」，
#      而 Google Play 上仍是 1.8.2（1.9.0 每天 1~3 台）——tag 是「代码发布」，不是「用户拿到」。
#   ⛔ 商店版本不可得时**不调本函数**：调用方把该端标「发版判定不可得」（见 fix-release-status.sh）。
#
# 用法：fix_release_verdict <fix条目JSON> <该 issue 的 ev 行JSON数组> <rel 行JSON数组> <该端商店当前版本>
#   fix 条目至少含 platform / commit_epoch，Android 另含 release_ref / fixed_in_version
#   ev 行：{build, version, first_seen, perf_on, events}（数值可为字符串，bq json 输出即如此）
# 输出：{"status":…, "old_build_events":N, "new_build_events":N}
fix_release_verdict() {
  jq -cn --argjson fix "$1" --argjson ev "$2" --argjson rel "$3" --arg store "${4:-}" '
    # 版本号拆成数字数组比较（1.10.0 > 1.9.0）。⛔ 不从 versionCode 反推（末 3 位是 CI 序号）
    def vparts: tostring | split(".") | map(tonumber? // 0);
    def num: if . == null then 0 else tonumber end;
    ($fix.commit_epoch | num) as $ct |
    # 商店版本为空 = 调用方违约（应已标不可得）；按「未上线」保守处理，⛔ 不得当成已上线
    def onstore($minv): $store != "" and $minv != null and (($store | vparts) >= ($minv | vparts));
    ($fix.platform // "") as $p |
    (if $p == "android" then
       ($fix.fixed_in_version // null) as $fv |
       def contains_fix: (.first_seen | num) > $ct and
         (if $fv == null then true else ((.version | vparts) >= ($fv | vparts)) end);
       { released: onstore($fv),
         rows: ($ev | map(. + {fixed: contains_fix})) }
     else
       def contains_fix: (.first_seen | num) > $ct and (.perf_on | num) > 0;
       { released: onstore([ $rel[] | select((.first_seen | num) > $ct and (.perf_on | num) > 0) | .version ]
                           | sort_by(vparts) | .[0]),
         rows: ($ev | map(. + {fixed: contains_fix})) }
     end) as $j |
    ([$j.rows[] | select(.fixed)     | .events | num] | add // 0) as $new |
    ([$j.rows[] | select(.fixed|not) | .events | num] | add // 0) as $old |
    { status: (if $new > 0 then "修了仍在"
               elif $j.released then "已发版待验"
               else "已修未发版" end),
      old_build_events: $old,
      new_build_events: $new }'
}

# fix_release_first_seen：已上线首见日（change crash-report-issue-tally）。
#   $1 = 历次 fixmap 的数组 [{day:"YYYY-MM-DD", mapped:{…}}]（调用方从 runs/<日>/L1|L2/<时刻>/fixmap.json 读出）
# → {"<id>@<修复提交>": "YYYY-MM-DD"}：该修复提交最早一次被判成「已发版待验」且发版判定可得的跑批日。
# ⛔ 键必须带修复提交：同一 issue 换了新的修复提交（第二次修复、cherry-pick），新提交的上线日要从它自己第一次
#    被判成已上线算，不能继承旧提交的——否则刚上线 1 天的新修复会被判成已验证（2026-12-21 审查复现）。
fix_release_first_seen() {
  jq -c 'reduce (.[] | .day as $d | (.mapped // {}) | to_entries[]
            | select(.value.status == "已发版待验" and (.value.release_check // "ok") == "ok")
            | {k: (.key + "@" + (.value.commit // "")), d: $d}) as $e
          ({}; if (.[$e.k] // "9999-99-99") > $e.d then .[$e.k] = $e.d else . end)' <<<"$1"
}

# fix_verify_annotate：「已发版待验」里分出「🟢 已验证」（change crash-report-issue-tally）。
#   $1 = fixmap JSON（整份）
#   $2 = 已上线首见日 {"<id>@<修复提交>": "YYYY-MM-DD"}：fix_release_first_seen 的输出
#        （runs/ 保留 30 天，所以最多回溯 30 天——门槛必须 < 30）
#   $3 = 今天 YYYY-MM-DD   $4 = 门槛天数
# → 同结构 fixmap，mapped 每条加 released_since（字符串，可空）与 verified（bool）。⛔ status 不改：
#   四态判定与它的全部消费方（分档、台账、L1）照旧，「已验证」只是「已发版待验」的子集。
# 已验证 = release_check ok 且 status == 已发版待验 且 new_build_events == 0 且 今天 − 首见日 ≥ 门槛。
#   new_build_events 是修复提交以来的**累计**量，为 0 即含修复的包上从没崩过。
#   ⛔ 首见日取不到（历史被清、本轮才首次判成已上线）一律不算已验证——宁可晚报，不能把刚上线的修复报成生效。
#   ⛔ 不用商店发版日：iTunes / Play 只给当前版本的日期，没有历史版本的。
fix_verify_annotate() {
  jq -c --argjson rs "$2" --arg today "$3" --argjson days "$4" '
    ($today | strptime("%Y-%m-%d") | mktime) as $t0
    | .mapped = ((.mapped // {}) | with_entries(
        .key as $i | ($rs[$i + "@" + (.value.commit // "")] // "") as $d
        | .value += {
            released_since: $d,
            verified: ((.value.release_check // "ok") == "ok" and .value.status == "已发版待验"
                       and ((.value.new_build_events // 0) | tonumber) == 0
                       and ($d | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}$"))
                       and (($t0 - ($d | strptime("%Y-%m-%d") | mktime)) / 86400 >= $days)) }))' <<<"$1"
}

# 状态 → 呈现文案（design D8）。**全仓唯一定义**：周报 _chg_rows / _fix_rows、🔧 修复进度（fix_progress_md）与 L1 索引页都调它——
# 旧写法两处各写一份 if/elif，且都以「其余一律修了仍在」兜底：新状态一进来就被说成修复无效（F1 / F35 同形）。
# ⛔ 不设兜底归类：未列出的状态原样透出并打「❓」，MUST NOT 归入任一已知态（spec「两态不得被写死成一态」）。
# 用法：fix_mark <status> <release_check> <old_build_events> <开关状态 OPEN|CLOSED|MUTED|空> [verified true|空]
#   第 5 参（change crash-report-issue-tally）：fix_verify_annotate 判出的已验证；不传 = 改前行为，逐字节不变。
fix_mark() {
  local st="${1:-}" rc="${2:-}" old="${3:-0}" state="${4:-}" ver="${5:-}" old_txt=""
  # ⛔ 已关闭 / 已静音优先（R4）：fixmap 来自永久保留的事实层，关掉的 issue 永远在里面
  if [ "$state" = "CLOSED" ]; then printf '✅ 已关闭'; return 0; fi
  if [ "$state" = "MUTED" ]; then printf '🔕 已静音'; return 0; fi
  # 取数失败：沿用的是只比时间的结果，必须明说（design D6）
  if [ -n "$rc" ] && [ "$rc" != "ok" ]; then
    # 显示名与下面同一套：「修了仍在」显示成「复发」（台账 render-ledger.sh 同一写法）
    # 旧两态的「已修待验」是时间回退值，显示成「已修」（审查 2026-12-21：显示层不留旧词）
    case "$st" in
      修了仍在) printf '❔ 复发·发版判定不可得' ;;
      已修待验) printf '❔ 已修·发版判定不可得' ;;
      *)        printf '❔ %s·发版判定不可得' "$st" ;;
    esac
    return 0
  fi
  case "$old" in ''|*[!0-9]*) old=0 ;; esac
  if [ "$old" -gt 0 ]; then old_txt="·旧包仍崩 ${old} 次"; fi
  case "$st" in
    修了仍在)   printf '⚠️ 复发' ;;   # 显示名统一叫「复发」（用户 2026-12-21 定）；status 值仍是「修了仍在」
    已发版待验) if [ "$ver" = true ]; then printf '🟢 已验证%s' "$old_txt"; else printf '📦 已发版待验%s' "$old_txt"; fi ;;
    已修未发版) printf '🛠️ 已修未发版' ;;
    状态未知)   printf '❔ 已修·状态未知' ;;
    *)          printf '❓ %s' "$st" ;;
  esac
}

# fix_progress_md：🔧 修复进度块（日报 / 周报同一骨架，用户 2026-12-21 定）。卡片、message.md、文档都取这一份输出，
#   ⛔ 各处不再自己拼有效率 / 该关未关 / 明细表（F35：一份数据两处渲染必漂）。
#   $1 = 修复进度条目 JSON [{id,plat,status,state,mark,commit,subject,url,verified,rc}]（fix_progress_build 产出）
#   $2 = 已验证判定状态 ok|short|failed   $3 = 发版判定历史最早日（空 = 无）   $4 = 已验证门槛天数
#   $5 = 范围说明（如「近 90 天有修复提交的 issue（含 ANR，不限本期）」）
#   $6 = 修复反扫不可用的端 JSON 数组（fixmap 的 platform_unavailable，缺省 []）：
#        两端都不可用 → 整块写明算不出，标签写「—」；一端不可用 → 补一行说明下面只含另一端。
#        ⛔ 不得显示成「暂无结果已知的修复」/「已修未发版 0」——「没修」与「算不出」要分得开（审查 2026-12-21）
# → {scope, lines:[{t, k}], prows, ptable, vlist, vopen, n_pend, n_recur}
#   k = grey（说明，卡片着灰）/ warn（⚠️，不着灰）/ vopen（该关未关个数，卡片补「明细见完整报告」）
#   prows / ptable = 复发 + 已修未发版的明细（数组给 XML 文档；markdown 表给卡片与 md 文档，无则空串）；vopen = 该关未关明细（短 id + 控制台链接，只进文档）
# 口径（design D6 / D7）：
#   修复有效率 = 已验证 ÷（已验证 + 复发），只给分数；还没结论的不进分母；复发只算发版判定可得的；不看开关状态。
#   该关未关 = 已验证且 Crashlytics OPEN。⛔ 流水线只报数，不替人关（--allowedTools 禁写，曾误关线上 issue）。
#   ⛔ 卡片只给该关未关的个数：飞书卡片请求体上限 30 KB（230025），12-21 逐条列 13 行后周报卡片到 26.9 KB。
fix_progress_md() {
  jq -cn --argjson fp "$1" --arg vs "$2" --arg vfirst "$3" --argjson d "$4" --arg scope "$5" --argjson un "${6:-[]}" '
    def pn: if .plat == "ios" then "iOS" else "Android" end;
    def pname($p): if $p == "ios" then "iOS" else "Android" end;
    def lk: if (.url // "") != "" then "[\(.id[0:8])](\(.url))" else .id[0:8] end;
    ([$fp[] | select(.verified)] | length) as $v
    | ([$fp[] | select(.status == "修了仍在" and .rc == "ok")] | length) as $b
    | ([$fp[] | select(.rc != "ok")] | length) as $u
    | [$fp[] | select(.verified and .state == "OPEN")] as $o
    # 已关闭 / 已静音不进明细：人已经了结或决定不处理（fix_mark 对它们只给 ✅ / 🔕，放进「复发 / 已修未发版」表会自相矛盾）。
    # 发版判定不可得的不进明细、不计标签：状态是只比时间的回退值（design D6），与问题盘点记 ❔ 同一口径。
    | [$fp[] | select(.status == "修了仍在" and .rc == "ok" and .state != "CLOSED" and .state != "MUTED")] as $bad
    | [$fp[] | select(.status == "已修未发版" and .rc == "ok" and .state != "CLOSED" and .state != "MUTED")] as $pend
    | { scope: $scope,
        lines: (if ($un | length) >= 2 then
          [{t:"⚠️ 修复状态反扫不可用（iOS、Android），修复进度本轮算不出（不是「没有修复」）", k:"warn"}]
        else
          (if ($un | length) == 1 then
             [{t:"⚠️ \(pname($un[0])) 修复反扫不可用，以下只含 \(if $un[0] == "ios" then "Android" else "iOS" end)", k:"warn"}]
           else [] end)
          + [ if $vs == "failed" then {t:"⚠️ 已验证本轮计算失败（不是「修复没生效」）：🟢 已验证计 0，修复有效率未计算", k:"warn"}
            else {t:((if $vs == "short" then "修复有效率：发版判定历史不足 \($d) 天（最早 \(if $vfirst == "" then "无" else $vfirst end)），已验证会少判，暂不计算"
                      elif ($fp | length) > 0 and $u == ($fp | length) then "修复有效率：本轮发版判定全部不可得，未计算"
                      elif $v + $b > 0 then "修复有效率 **\($v) / \($v + $b)**（已验证 ÷（已验证 + 复发））"
                      else "修复有效率：暂无结果已知的修复" end)
                     + "　已验证 = 上线满 \($d) 天、含修复的包 0 事件"
                     + (if $vs == "ok" and $u > 0 and $u < ($fp | length) then "　另有 \($u) 条发版判定不可得，未计入" else "" end)),
                  k:"grey"} end ]
          + (if ($o | length) > 0 then [{t:"🔔 已验证但 Crashlytics 仍开启 **\($o | length)** 个：关闭后若再出现，Crashlytics 会自动标为回归", k:"vopen"}] else [] end)
        end),
        prows: [ ($bad + $pend)[] | {plat, id, url, mark, subject, commit} ],
        ptable: (if ($bad + $pend | length) == 0 then "" else
                   "| 平台 | Issue | 状态 | 修复 |\n|---|---|---|---|\n"
                   + ([ ($bad + $pend)[] | "| \(pn) | \(lk) | \(.mark) | \(.subject | gsub("\\|"; "/")) · \(.commit) |" ] | join("\n")) end),
        vlist: [ $o[] | {plat, id, url} ],
        vopen: ([ ("ios", "android") as $p | [$o[] | select(.plat == $p) | lk] | select(length > 0)
                  | (if $p == "ios" then "iOS" else "Android" end) + " " + join("、") ]
                | if length > 0 then "该关未关明细：" + join("　") else "" end),
        n_pend: ($pend | length), n_recur: ($bad | length),
        pend_tag: (if ($un | length) >= 2 then "—" else "\($pend | length)" end) }'
}
