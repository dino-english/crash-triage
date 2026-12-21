#!/usr/bin/env bash
# issue_tally / tally_md（core/tier.sh）与 fix_verify_annotate / fix_mark 第 5 参（core/fixrelease.sh）的断言
# （change crash-report-issue-tally）。
# 主用例取自 2026-12-21 生产周报：数据层快照 iOS 5 + Android 6 个 issue，fixmap 状态逐条照抄当日 fixmap.json，
# 期望值与当天人工逐条核对的结果一致（iOS 5/3/2/1、Android 6/1/5/0）。

_tl_id() { printf '%s%s' "$1" "000000000000000000000000"; }   # 8 位短 id → 32 位
_TL_ISS="[
 {\"plat\":\"ios\",\"id\":\"$(_tl_id 04deebf6)\"},{\"plat\":\"ios\",\"id\":\"$(_tl_id 09ee5ad3)\"},
 {\"plat\":\"ios\",\"id\":\"$(_tl_id 2cdce9f1)\"},{\"plat\":\"ios\",\"id\":\"$(_tl_id 677eb411)\"},
 {\"plat\":\"ios\",\"id\":\"$(_tl_id b81cdd71)\"},
 {\"plat\":\"android\",\"id\":\"$(_tl_id 07a41a6d)\"},{\"plat\":\"android\",\"id\":\"$(_tl_id 85c581ed)\"},
 {\"plat\":\"android\",\"id\":\"$(_tl_id 09064422)\"},{\"plat\":\"android\",\"id\":\"$(_tl_id e87dae39)\"},
 {\"plat\":\"android\",\"id\":\"$(_tl_id f4e23ef0)\"},{\"plat\":\"android\",\"id\":\"$(_tl_id f91de8b3)\"},
 {\"plat\":\"android\",\"id\":\"$(_tl_id f4e23ef0)\"}
]"
_TL_FM="{\"platform_unavailable\":[],\"mapped\":{
 \"$(_tl_id 04deebf6)\":{\"platform\":\"ios\",\"status\":\"已发版待验\",\"release_check\":\"ok\"},
 \"$(_tl_id 09ee5ad3)\":{\"platform\":\"ios\",\"status\":\"修了仍在\",\"release_check\":\"ok\"},
 \"$(_tl_id 2cdce9f1)\":{\"platform\":\"ios\",\"status\":\"已发版待验\",\"release_check\":\"ok\"},
 \"$(_tl_id b81cdd71)\":{\"platform\":\"ios\",\"status\":\"已发版待验\",\"release_check\":\"ok\"},
 \"$(_tl_id 85c581ed)\":{\"platform\":\"android\",\"status\":\"已修未发版\",\"release_check\":\"ok\"},
 \"$(_tl_id 4d05f9e7)\":{\"platform\":\"android\",\"status\":\"修了仍在\",\"release_check\":\"ok\"}
}}"
_TL_SEEN="{\"$(_tl_id 09ee5ad3)\":{\"first\":\"2026-10-05\",\"last\":\"2026-12-14\"},
 \"$(_tl_id f4e23ef0)\":{\"first\":\"2026-10-19\",\"last\":\"2026-12-14\"},
 \"$(_tl_id 09064422)\":{\"first\":\"2026-12-07\",\"last\":\"2026-12-07\"},
 \"$(_tl_id 85c581ed)\":{\"first\":\"2026-09-21\",\"last\":\"2026-12-14\"}}"

_tl="$(issue_tally "$_TL_ISS" "$_TL_FM" '{}' "$_TL_SEEN" 2026-12-21 30)"
_tl_n() { printf '%s' "$_tl" | jq -r --arg k "$1" '.[$k] | "\(.total)/\(.fixed)/\(.todo)/\(.recur)/\(.muted)/\(.unsure)"'; }
assert_eq "5/3/2/1/0/0" "$(_tl_n ios)" \
  "12-21 周报 iOS：3 个已发版待验 → 已修；677eb411 无修复 + 09ee5ad3 修了仍在 → 待修 2；复发只算修了仍在"
assert_eq "6/1/5/0/0/0" "$(_tl_n android)" \
  "12-21 周报 Android：重复 id 只算一次；85c581ed 已修未发版 → 已修；4d05f9e7 是 ANR、不在 FATAL 列表里，修了仍在也不算（总数只看本期 FATAL）"
assert_eq "09ee5ad3:77" "$(printf '%s' "$_tl" | jq -r '[.ios.old[] | "\(.id[0:8]):\(.days)"] | join(" ")')" \
  "待修年龄：修了仍在也是待修，首次纳入 10-05 → 77 天"
assert_eq "f4e23ef0:63" "$(printf '%s' "$_tl" | jq -r '[.android.old[] | "\(.id[0:8]):\(.days)"] | join(" ")')" \
  "待修年龄：09064422 只有 14 天不点名；85c581ed 已修不点名；基准里没有的不判"

# 分桶边界：静音 / 发版判定不可得 / 未知态
_tl_b="$(issue_tally "[{\"plat\":\"ios\",\"id\":\"$(_tl_id 11111111)\"},{\"plat\":\"ios\",\"id\":\"$(_tl_id 22222222)\"},
  {\"plat\":\"ios\",\"id\":\"$(_tl_id 33333333)\"},{\"plat\":\"ios\",\"id\":\"$(_tl_id 44444444)\"}]" \
  "{\"mapped\":{\"$(_tl_id 22222222)\":{\"status\":\"修了仍在\",\"release_check\":\"unavailable\"},
                \"$(_tl_id 33333333)\":{\"status\":\"状态未知\",\"release_check\":\"ok\"},
                \"$(_tl_id 44444444)\":{\"status\":\"修了仍在\",\"release_check\":\"ok\"}}}" \
  "{\"$(_tl_id 11111111)\":\"MUTED\",\"$(_tl_id 44444444)\":\"CLOSED\"}" '{}' 2026-12-21 30)"
assert_eq "4/2/1/1/1/2" "$(printf '%s' "$_tl_b" | jq -r '.ios | "\(.total)/\(.fixed)/\(.todo)/\(.recur)/\(.muted)/\(.unsure)"')" \
  "MUTED 不算已修也不算待修；判定不可得的「修了仍在」不算复发（记 unsure）；控制台已关但修了仍在照样算复发"

# 反扫不可用：⛔ 不得把全部 issue 报成待修
_tl_u="$(issue_tally "$_TL_ISS" '{"mapped":{},"platform_unavailable":["android"]}' '{}' '{}' 2026-12-21 30)"
assert_eq "true false" "$(printf '%s' "$_tl_u" | jq -r '"\(.ios.scan_ok) \(.android.scan_ok)"')" "platform_unavailable 逐端生效"
assert_eq "false false" "$(issue_tally "$_TL_ISS" '{}' '{}' '{}' 2026-12-21 30 | jq -r '"\(.ios.scan_ok) \(.android.scan_ok)"')" \
  "fixmap 为 {}（没有 mapped 键）= 两端都不可用"
_tl_um="$(tally_md "$_tl_u" "x" 30 1)"
# 竖表（2026-12-21 统一骨架：状态 × 平台，盘点是唯一一处状态计数）
_tl_row() { printf '%s\n' "$1" | grep -F "| $2 |" | head -1; }
assert_eq "| 本期 issue | 5 | 6 |" "$(_tl_row "$_tl_um" "本期 issue")" "反扫不可用的端：总数照常"
assert_eq "| 待修 | 5 | — |" "$(_tl_row "$_tl_um" "待修")" "反扫不可用的端：待修写「—」"
assert_eq "| └ ⚠️ 复发 | 0 | — |" "$(_tl_row "$_tl_um" "└ ⚠️ 复发")" "反扫不可用的端：复发写「—」"
assert_eq "| 已修 | 0 | — |" "$(_tl_row "$_tl_um" "已修")" "反扫不可用的端：已修写「—」"
assert_eq "1" "$(printf '%s\n' "$_tl_um" | grep -c 'Android 修复反扫不可用')" "并在脚注明说"
assert_eq "0" "$(printf '%s\n' "$_tl_um" | grep -c 'Android 待修 ≥')" "反扫不可用时不点名待修年龄"

# tally_md：表 + 脚注；两端 0 个也出表
_tl_md="$(tally_md "$_tl" "近 7 天" 30 1)"
assert_eq "| 状态 | iOS | Android |" "$(printf '%s\n' "$_tl_md" | grep '^| 状态 ')" "表头：状态 × 平台"
assert_eq "| 本期 issue | 5 | 6 |" "$(_tl_row "$_tl_md" "本期 issue")" "总数行"
assert_eq "| 待修 | 2 | 5 |" "$(_tl_row "$_tl_md" "待修")" "待修 = 未修 + 复发"
assert_eq "| └ 🔴 未修 | 1 | 5 |" "$(_tl_row "$_tl_md" "└ 🔴 未修")" "未修"
assert_eq "| └ ⚠️ 复发 | 1 | 0 |" "$(_tl_row "$_tl_md" "└ ⚠️ 复发")" "复发（fixmap 值「修了仍在」，显示名统一叫复发）"
assert_eq "| 已修 | 3 | 1 |" "$(_tl_row "$_tl_md" "已修")" "已修 = 已修未发版 + 已发版待验 + 已验证 + 判定不可得"
assert_eq "| └ 🛠️ 已修未发版 | 0 | 1 |" "$(_tl_row "$_tl_md" "└ 🛠️ 已修未发版")" "已修未发版"
assert_eq "| └ 📦 已发版待验 | 3 | 0 |" "$(_tl_row "$_tl_md" "└ 📦 已发版待验")" "已发版待验（不含已验证）"
assert_eq "| └ 🟢 已验证 | 0 | 0 |" "$(_tl_row "$_tl_md" "└ 🟢 已验证")" "已验证"
assert_eq "0" "$(printf '%s\n' "$_tl_md" | grep -c '已静音\|判定不可得')" "静音 / 判定不可得为 0 时不出行"
assert_eq "0" "$(printf '%s\n' "$_tl_md" | grep -c '修了仍在')" "显示层只叫「复发」，不出现状态值「修了仍在」"
assert_eq "1" "$(printf '%s\n' "$_tl_md" | grep -c 'iOS 待修 ≥30 天 1 个：09ee5ad3（纳入 77 天）')" \
  "年龄脚注列 id；写「纳入 N 天」不写「N 天」——首次纳入最早只到 08-19，是下限（D4）"
assert_eq "false false" "$(printf '%s' "$_tl" | jq -r '"\(.ios.capped) \(.android.capped)"')" "不传第 7 参 = 两端都没截断"
# 取数截断：总数写「≥」并在脚注明说是下限
_tl_c="$(issue_tally "$_TL_ISS" "$_TL_FM" '{}' "$_TL_SEEN" 2026-12-21 30 '["ios"]')"
assert_eq "true false" "$(printf '%s' "$_tl_c" | jq -r '"\(.ios.capped) \(.android.capped)"')" "第 7 参逐端生效"
_tl_cm="$(tally_md "$_tl_c" "近 7 天" 30 1)"
assert_eq "| 本期 issue | ≥5 | 6 |" "$(_tl_row "$_tl_cm" "本期 issue")" "截断的端总数写「≥」，没截断的端照常"
assert_eq "| 待修 | 2 | 5 |" "$(_tl_row "$_tl_cm" "待修")" "截断不影响分项"
assert_eq "1" "$(printf '%s\n' "$_tl_cm" | grep -c 'iOS 本期 issue 达到取数上限')" "脚注说明是下限"
assert_eq "0" "$(tally_md "$_tl" "近 7 天" 30 '' | grep -c '09ee5ad3')" "第 4 参为空：只给个数不列 id"
_tl_z="$(tally_md "$(issue_tally '[]' '{"mapped":{}}' '{}' '{}' 2026-12-21 30)" "近 7 天" 30 1)"
assert_eq "| 本期 issue | 0 | 0 |" "$(_tl_row "$_tl_z" "本期 issue")" "两端 0 个也出表（空表会被读成取数失败）"
# 分桶边界的竖表：❔ / 🔕 有值才出行；各列「待修 + 已修 + 静音 = 总数」
_tl_bm="$(tally_md "$_tl_b" x 30 1)"
assert_eq "| └ ❔ 发版判定不可得 | 2 | 0 |" "$(_tl_row "$_tl_bm" "└ ❔ 发版判定不可得")" "判定不可得有值才出行，归在已修下"
assert_eq "| 🔕 已静音 | 1 | 0 |" "$(_tl_row "$_tl_bm" "🔕 已静音")" "静音有值才出行，与待修 / 已修并列"
assert_eq "4=4" "$(printf '%s' "$_tl_b" | jq -r '.ios | "\(.total)=\(.todo + .fixed + .muted)"')" "列内守恒：待修 + 已修 + 静音 = 总数"
assert_eq "5=5 6=6" "$(printf '%s' "$_tl" | jq -r '[.ios, .android] | map("\(.total)=\(.todo + .fixed + .muted)") | join(" ")')" "主用例列内守恒"

# ── fix_verify_annotate ──
_TV_FM="{\"mapped\":{
 \"$(_tl_id aaaaaaa1)\":{\"status\":\"已发版待验\",\"release_check\":\"ok\",\"new_build_events\":0,\"commit\":\"c1\"},
 \"$(_tl_id aaaaaaa2)\":{\"status\":\"已发版待验\",\"release_check\":\"ok\",\"new_build_events\":0,\"commit\":\"c2\"},
 \"$(_tl_id aaaaaaa3)\":{\"status\":\"已发版待验\",\"release_check\":\"unavailable\",\"new_build_events\":0,\"commit\":\"c3\"},
 \"$(_tl_id aaaaaaa4)\":{\"status\":\"已发版待验\",\"release_check\":\"ok\",\"new_build_events\":0,\"commit\":\"c4\"},
 \"$(_tl_id aaaaaaa5)\":{\"status\":\"已修未发版\",\"release_check\":\"ok\",\"new_build_events\":0,\"commit\":\"c5\"},
 \"$(_tl_id aaaaaaa6)\":{\"status\":\"修了仍在\",\"release_check\":\"ok\",\"new_build_events\":\"3\",\"commit\":\"c6\"}}}"
_TV_RS="{\"$(_tl_id aaaaaaa1)@c1\":\"2026-12-07\",\"$(_tl_id aaaaaaa2)@c2\":\"2026-12-08\",\"$(_tl_id aaaaaaa3)@c3\":\"2026-11-01\",
 \"$(_tl_id aaaaaaa5)@c5\":\"2026-11-01\",\"$(_tl_id aaaaaaa6)@c6\":\"2026-11-01\"}"
_tv="$(fix_verify_annotate "$_TV_FM" "$_TV_RS" 2026-12-21 14)"
assert_eq "aaaaaaa1" "$(printf '%s' "$_tv" | jq -r '[.mapped | to_entries[] | select(.value.verified) | .key[0:8]] | join(" ")')" \
  "只有上线满 14 天（12-07→12-21）的已发版待验算已验证；13 天、判定不可得、首见日缺失、未发版、修了仍在都不算"
assert_eq "已发版待验|2026-12-07" "$(printf '%s' "$_tv" | jq -r --arg k "$(_tl_id aaaaaaa1)" '.mapped[$k] | "\(.status)|\(.released_since)"')" \
  "status 不改，只加字段"
assert_eq "false|" "$(printf '%s' "$_tv" | jq -r --arg k "$(_tl_id aaaaaaa4)" '.mapped[$k] | "\(.verified)|\(.released_since)"')" \
  "首见日缺失：不算已验证，released_since 为空串"
# ⚠️ JSON 先落变量：直接写在 "$( … )" 里，bash 会对其中的 {a,b,c} 做花括号展开、把参数拆成三份
_TV_NB="{\"mapped\":{\"$(_tl_id aaaaaaa1)\":{\"status\":\"已发版待验\",\"release_check\":\"ok\",\"new_build_events\":1,\"commit\":\"c1\"}}}"
assert_eq "false" "$(fix_verify_annotate "$_TV_NB" "$_TV_RS" 2026-12-21 14 | jq -r '.mapped[].verified')" \
  "新包有事件（累计）→ 不算已验证"
assert_eq "{}" "$(fix_verify_annotate '{"mapped":{}}' '{}' 2026-12-21 14 | jq -c '.mapped')" "空 fixmap 原样"

# ── fix_release_first_seen：首见日按「issue + 修复提交」算（审查复现：换提交不得继承旧提交的上线日）──
_FS_I="$(_tl_id bbbbbbb1)"
_FS_H="[
 {\"day\":\"2026-12-01\",\"mapped\":{\"$_FS_I\":{\"status\":\"已发版待验\",\"release_check\":\"ok\",\"commit\":\"oldfix\"}}},
 {\"day\":\"2026-12-08\",\"mapped\":{\"$_FS_I\":{\"status\":\"修了仍在\",\"release_check\":\"ok\",\"commit\":\"oldfix\"}}},
 {\"day\":\"2026-12-20\",\"mapped\":{\"$_FS_I\":{\"status\":\"已发版待验\",\"release_check\":\"ok\",\"commit\":\"newfix\"}}},
 {\"day\":\"2026-11-25\",\"mapped\":{\"$_FS_I\":{\"status\":\"已发版待验\",\"release_check\":\"unavailable\",\"commit\":\"newfix\"}}},
 {\"day\":\"2026-12-21\",\"mapped\":{\"$_FS_I\":{\"status\":\"已发版待验\",\"release_check\":\"ok\",\"commit\":\"newfix\"}}}]"
_fs="$(fix_release_first_seen "$_FS_H")"
assert_eq "2026-12-01|2026-12-20" "$(printf '%s' "$_fs" | jq -r --arg i "$_FS_I" '"\(.[$i + "@oldfix"])|\(.[$i + "@newfix"])"')" \
  "键带修复提交：新提交的首见日是它自己最早被判已上线的那天；发版判定不可得的那次不算"
_FS_FM="{\"mapped\":{\"$_FS_I\":{\"status\":\"已发版待验\",\"release_check\":\"ok\",\"new_build_events\":0,\"commit\":\"newfix\"}}}"
assert_eq "false|2026-12-20" "$(fix_verify_annotate "$_FS_FM" "$_fs" 2026-12-21 14 | jq -r '.mapped[] | "\(.verified)|\(.released_since)"')" \
  "换了修复提交、新提交上线才 1 天：不算已验证（不得继承旧提交 12-01 的上线日）"
assert_eq "{}" "$(fix_release_first_seen '[]')" "没有历史 → 空映射"

# ── fix_mark 第 5 参 ──
assert_eq "🟢 已验证" "$(fix_mark 已发版待验 ok 0 OPEN true)" "已验证"
assert_eq "🟢 已验证·旧包仍崩 2 次" "$(fix_mark 已发版待验 ok 2 OPEN true)" "已验证也带旧包次数"
assert_eq "📦 已发版待验" "$(fix_mark 已发版待验 ok 0 OPEN)" "不传第 5 参：与改前逐字节相同"
assert_eq "📦 已发版待验" "$(fix_mark 已发版待验 ok 0 OPEN false)" "false = 未验证"
assert_eq "✅ 已关闭" "$(fix_mark 已发版待验 ok 0 CLOSED true)" "已关闭仍优先（R4）"
assert_eq "⚠️ 复发" "$(fix_mark 修了仍在 ok 0 OPEN true)" "第 5 参只作用于已发版待验；状态值「修了仍在」显示成「复发」"

# ── fix_progress_md：🔧 修复进度块（2026-12-21 统一骨架，日报与周报同一函数）──
_FP='[
 {"plat":"ios","id":"a1000000000000000000000000000000","url":"https://u/a1","status":"已发版待验","state":"OPEN","verified":true,"rc":"ok","mark":"🟢 已验证","subject":"s1","commit":"c1"},
 {"plat":"android","id":"a2000000000000000000000000000000","url":"","status":"已发版待验","state":"CLOSED","verified":true,"rc":"ok","mark":"✅ 已关闭","subject":"s2","commit":"c2"},
 {"plat":"ios","id":"a3000000000000000000000000000000","url":"https://u/a3","status":"修了仍在","state":"OPEN","verified":false,"rc":"ok","mark":"⚠️ 复发","subject":"fix|x","commit":"c3"},
 {"plat":"android","id":"a4000000000000000000000000000000","url":"","status":"已修未发版","state":"OPEN","verified":false,"rc":"ok","mark":"🛠️ 已修未发版","subject":"s4","commit":"c4"},
 {"plat":"ios","id":"a5000000000000000000000000000000","url":"","status":"修了仍在","state":"MUTED","verified":false,"rc":"ok","mark":"🔕 已静音","subject":"s5","commit":"c5"},
 {"plat":"android","id":"a6000000000000000000000000000000","url":"","status":"已发版待验","state":"OPEN","verified":false,"rc":"unavailable","mark":"📦 已发版待验·发版判定不可得","subject":"s6","commit":"c6"}]'
_fp="$(fix_progress_md "$_FP" ok 2026-11-01 14 "近 90 天")"
assert_eq "修复有效率 **2 / 4**（已验证 ÷（已验证 + 复发））　已验证 = 上线满 14 天、含修复的包 0 事件　另有 1 条发版判定不可得，未计入" \
  "$(printf '%s' "$_fp" | jq -r '.lines[0].t')" "有效率：已验证 2（含已关闭）÷（2 + 复发 2，含静音）；判定不可得的不计入并明说"
assert_eq "vopen|🔔 已验证但 Crashlytics 仍开启 **1** 个：关闭后若再出现，Crashlytics 会自动标为回归" \
  "$(printf '%s' "$_fp" | jq -r '.lines[1] | "\(.k)|\(.t)"')" "该关未关只数 OPEN 的已验证"
assert_eq "该关未关明细：iOS [a1000000](https://u/a1)" "$(printf '%s' "$_fp" | jq -r '.vopen')" "该关未关明细带链接、按平台分组"
assert_eq "a3000000 a4000000" "$(printf '%s' "$_fp" | jq -r '[.prows[].id[0:8]] | join(" ")')" \
  "明细只列复发与已修未发版，复发在前；静音、已关闭不列"
assert_eq "1 1" "$(printf '%s' "$_fp" | jq -r '"\(.n_recur) \(.n_pend)"')" "标题标签用的计数与明细一致"
assert_eq "| iOS | [a3000000](https://u/a3) | ⚠️ 复发 | fix/x · c3 |" "$(printf '%s' "$_fp" | jq -r '.ptable' | grep 'a3000000')" \
  "明细表：提交说明里的 | 换成 /，不撑坏表格"
assert_eq "warn" "$(fix_progress_md "$_FP" failed '' 14 x | jq -r '.lines[0].k')" "已验证计算失败：警示色，不说成「修复没生效」"
assert_eq "1" "$(fix_progress_md "$_FP" short 2026-12-15 14 x | jq -r '.lines[0].t' | grep -c '发版判定历史不足 14 天（最早 2026-12-15）')" \
  "历史不足：不算有效率"
assert_eq "0" "$(fix_progress_md "$_FP" short 2026-12-15 14 x | jq -r '.lines[0].t' | grep -c '未计入')" "历史不足时不附「未计入」"
assert_eq "修复有效率：暂无结果已知的修复　已验证 = 上线满 14 天、含修复的包 0 事件||1" \
  "$(fix_progress_md '[]' ok '' 14 x | jq -r '"\(.lines[0].t)|\(.ptable)|\(.lines | length)"')" "空列表：不出明细、不出该关未关"
# 发版判定不可得：不进明细、不计已修未发版标签（与盘点记 ❔ 同一口径）
_FP_U='[{"plat":"android","id":"a7000000000000000000000000000000","url":"","status":"已修未发版","state":"OPEN","verified":false,"rc":"unavailable","mark":"❔ 已修未发版·发版判定不可得","subject":"s7","commit":"c7"},
 {"plat":"ios","id":"a8000000000000000000000000000000","url":"","status":"修了仍在","state":"OPEN","verified":false,"rc":"unavailable","mark":"❔ 复发·发版判定不可得","subject":"s8","commit":"c8"},
 {"plat":"ios","id":"a9000000000000000000000000000000","url":"","status":"已修未发版","state":"OPEN","verified":false,"rc":"ok","mark":"🛠️ 已修未发版","subject":"s9","commit":"c9"}]'
assert_eq "a9000000|1 0" "$(fix_progress_md "$_FP_U" ok 2026-11-01 14 x | jq -r '"\([.prows[].id[0:8]] | join(" "))|\(.n_pend) \(.n_recur)"')" \
  "发版判定不可得的复发 / 已修未发版：不进明细、不计标签"
assert_eq "❔ 复发·发版判定不可得" "$(fix_mark 修了仍在 unavailable 0 OPEN)" "判定不可得分支也叫「复发」，不出现状态值「修了仍在」"
assert_eq "❔ 已修未发版·发版判定不可得" "$(fix_mark 已修未发版 unavailable 0 OPEN)" "判定不可得：其他状态原样"
assert_eq "❔ 已修·发版判定不可得" "$(fix_mark 已修待验 unavailable 0 OPEN)" "判定不可得时旧两态词「已修待验」显示成「已修」"

# 反扫不可用的端（审查 2026-12-21）：⛔ 不得显示成「暂无结果已知的修复」/「已修未发版 0」
_fpu2="$(fix_progress_md '[]' ok '' 14 x '["ios","android"]')"
assert_eq "warn|—|1" "$(printf '%s' "$_fpu2" | jq -r '"\(.lines[0].k)|\(.pend_tag)|\(.lines | length)"')" "两端都不可用：整块警示、标签写「—」"
assert_eq "0" "$(printf '%s' "$_fpu2" | jq -r '.lines[0].t' | grep -c '暂无结果已知')" "两端都不可用：不说「暂无结果已知的修复」"
_fpu1="$(fix_progress_md "$_FP" ok 2026-11-01 14 x '["ios"]')"
assert_eq "warn|⚠️ iOS 修复反扫不可用，以下只含 Android" "$(printf '%s' "$_fpu1" | jq -r '.lines[0] | "\(.k)|\(.t)"')" "一端不可用：第一行写明只含另一端"
assert_eq "1" "$(printf '%s' "$_fpu1" | jq -r '.pend_tag')" "一端不可用：标签照常给另一端的数"
assert_eq "1" "$(fix_progress_md "$_FP" ok 2026-11-01 14 x | jq -r '.pend_tag')" "不传第 6 参 = 两端可用，标签与 n_pend 相同"

# tally_md 第 5 参：已验证算失败时 🟢 行写「—」（D5：只显示 0 会被读成修复全没生效）
_tl_vf="$(tally_md "$_tl" "近 7 天" 30 1 failed)"
assert_eq "| └ 🟢 已验证 | — | — |" "$(_tl_row "$_tl_vf" "└ 🟢 已验证")" "已验证算失败：🟢 行写「—」"
assert_eq "1" "$(printf '%s\n' "$_tl_vf" | grep -c '已验证本轮计算失败')" "并在脚注说明"
assert_eq "| └ 📦 已发版待验 | 3 | 0 |" "$(_tl_row "$_tl_vf" "└ 📦 已发版待验")" "其余行照常"
assert_eq "1" "$(tally_md "$_tl" "近 7 天" 30 1 short | grep -c '发版判定历史不足，会少判')" "历史不足：照常给数并注明会少判"
assert_eq "0" "$(tally_md "$_tl" "近 7 天" 30 1 | grep -c '已验证本轮\|会少判')" "不传第 5 参 = ok，无额外脚注"
