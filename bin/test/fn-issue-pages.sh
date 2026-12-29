#!/usr/bin/env bash
# issue 堆栈页（bin/issue-pages.py / issue-pages.sh，change add-issue-stack-pages）
#
# 用假飞书（fake-lark.py）+ 假 Crashlytics 接口（fake-notes-api.py）跑**生产原脚本**，不联网。
# 重点防的几件事：换错段落把评论挤掉位置；页没建成却把链接换了；同一条评论写出两条 note；
# 接口说成功其实没写进去；状态文件坏了被当成空、把所有页重建一遍。
ROOT="${CRASH_REPORT_ROOT:-$(cd "$(dirname "$0")/../.." && pwd)}"
. "$ROOT/bin/test/harness.sh"
T="$(mktemp -d)"; export FAKE_LARK="$T/lark" CRASH_REPORT_STATE_DIR="$T/state"; NPID=""
trap 'kill $NPID 2>/dev/null; rm -rf "$T"' EXIT
mkdir -p "$T/bin" "$FAKE_LARK/docs" "$FAKE_LARK/comments" "$T/state/logs"
printf '#!/bin/bash\nexec python3 "%s" "$@"\n' "$ROOT/bin/test/fake-lark.py" > "$T/bin/lark-cli"
printf '#!/bin/bash\necho fake-token\n' > "$T/bin/gcloud"
printf '#!/bin/bash\n[ -e "%s/bq-fail" ] && exit 1\ncat > "%s/last.sql"; if grep -q "_IOS" "%s/last.sql"; then cat "%s/ios.json"; else cat "%s/and.json"; fi\n' "$T" "$T" "$T" "$T" "$T" > "$T/bin/bq"
chmod +x "$T/bin/"*; export PATH="$T/bin:$PATH"; printf 'PATH="%s"\n' "$PATH" > "$T/state/path.env"
I=2cdce9f125f761c32aec95f94e74846b; A=7dfa3855794eb372215f49e06ff23814; B=85c581edcdb39b941df627e7b1324a71
U=https://console.firebase.google.com/v1/appid/project/dino-english-497507/crashlytics/app/1:465344775452
UI="$U:ios:610bc2f8ea0750fff466d9/issues/$I"; UA="$U:android:2c546b57b0176325f466d9/issues/$A"; UB="$U:android:2c546b57b0176325f466d9/issues/$B"

row() { # $1=平台 $2=id $3=最近一次时间戳 $4=版本 $5=版本序号 → 一行查询结果（bq 的 JSON 里数字和布尔都是字符串）
  jq -cn --arg p "$1" --arg i "$2" --arg t "$3" --arg v "$4" --arg k "$5" '
    def ev: {t:$t, v:$v, b:"100", mf:"HUAWEI", md:"M50", os:"14", screen:"HomePage"};
    {plat:$p, issue_id:$i, ev7:"3", us7:"2", vers7:$v, last:(ev + {title:"libfoo", subtitle:"a<b> 联系 kid@mail.com", error_type:"FATAL"}),
     pick:(ev + {vk:$k, error_type:"FATAL", errors:[], threads:[], exceptions:[
       {type:"java.lang.RuntimeException", msg:"外层", nested:"false", frames:[
         {symbol:"-[FIRCLSx y]", file:"FIRCLSx.m", line:"1", owner:"DEVELOPER", library:"app"},
         {symbol:"com.prime.dino.english.Home.open", file:"Home.kt", line:"42", owner:"DEVELOPER", library:"app"},
         {symbol:"android.os.Looper.loop", file:null, line:null, owner:"SYSTEM", library:"libc.so"}]},
       {type:"java.lang.IllegalStateException", msg:"里层 \($v)", nested:"true", frames:[{symbol:"x.y", file:null, line:null, owner:"SYSTEM", library:"libc.so"}]}]})}'
}
row ios "$I" 1000 2.4.0 2004000 | jq -s . > "$T/ios.json"
{ row android "$A" 1000 2.3.0 2003000; row android "$B" 1000 2.3.0 2003000; } | jq -s . > "$T/and.json"
jq -n --arg i "$I" --arg a "$A" --arg b "$B" '{($i): [{createTime:"2026-12-20T20:00:00Z", body:"2.4.0 观察（非根因修复）：旧的", author:"someone@x.com"},{createTime:"2026-12-21T01:00:00Z", body:"新的 a|b"}], ($a): [], ($b): []}' > "$T/notes.json"
start_api() { # $1=额外参数
  if [ -n "$NPID" ]; then kill "$NPID"; wait "$NPID" 2>/dev/null || true; fi; rm -f "$T/port"
  python3 "$ROOT/bin/test/fake-notes-api.py" "$T/notes.json" "$T/port" ${1:+"$1"} & NPID=$!
  local n=0; until [ -s "$T/port" ]; do n=$((n+1)); [ $n -gt 50 ] && { echo "假接口没起来"; exit 1; }; sleep 0.1; done
  ISSUE_NOTES_API="http://127.0.0.1:$(cat "$T/port")"; export ISSUE_NOTES_API
}
start_api
run() { : > "$FAKE_LARK/log"; RC=0; OUT="$(bash "$ROOT/bin/issue-pages.sh" "$@" 2>&1)" || RC=$?; }
page() { cat "$FAKE_LARK/docs/$(jq -r --arg k "$1" '.[$k].token' "$T/state/issue-pages.json").xml"; }
hint_id() { page "$1" | grep -oE '<p id="b[0-9n]+">✍️' ; }
P="$T/pub"; mkdir -p "$P"
files() {
  jq -n --arg a "[7dfa3855]($UA)" --arg i "[2cdce9f1]($UI)" --arg b "[85c581ed]($UB)" '{body:{elements:[{tag:"markdown",content:$a},{tag:"markdown",content:$i},{tag:"markdown",content:$b},{tag:"markdown",content:"页脚"}]}}' > "$P/card.json"
  printf '<p><a href="%s">2cdce9f1</a> 和 <a href="%s">7dfa3855</a></p>\n' "$UI" "$UA" > "$P/daily.xml"
}

echo "── ① 建页：一个失败不影响其余，链接只换建成的 ──"
files; echo "85c581ed" > "$FAKE_LARK/fail"
run link FOLDER "$P/card.json" "$P/daily.xml"
h_assert_eq 1 "$RC" "有一页没建成 → 退出码 1（deliver.sh 接住，不挡投递）"
h_assert_eq 2 "$(jq length "$T/state/issue-pages.json")" "建成 2 页、失败的不进状态文件"
h_assert_eq "0" "$(grep -c console.firebase "$P/daily.xml" || true)" "建成的链接全部换掉"
h_assert_contains "$(jq -r '.body.elements[2].content' "$P/card.json")" "$UB" "没建成的保留 Firebase 链接"
h_assert_contains "$(jq -r '.body.elements[3].content' "$P/card.json")" "1 个 issue 没建成堆栈页" "卡片页脚之前注明退回了几个"
h_assert_eq "页脚" "$(jq -r '.body.elements[-1].content' "$P/card.json")" "页脚仍在最后"
h_assert_contains "$(grep permission.public "$FAKE_LARK/log" | head -1)" '"external_access": false' "关掉对外分享"
h_assert_contains "$(grep '+create' "$FAKE_LARK/log" | head -1)" "--parent-token FOLDER" "建在指定目录"
# 卡片上点次数的时间窗链接保留 Firebase；接口默认写法 ?&time=90d 照旧换（change crash-card-firebase-windows D6）
printf '[**13 次**](%s?&time=1798417800000:1798504200000) [全部](%s?&time=90d)\n' "$UA" "$UA" > "$T/win.md"
run link FOLDER "$T/win.md"
h_assert_contains "$(cat "$T/win.md")" "[**13 次**]($UA?&time=1798417800000:1798504200000)" "时间窗链接不换成堆栈页"
h_assert_eq "1" "$(grep -o console.firebase "$T/win.md" | wc -l | tr -d ' ')" "同一个 issue 的其他写法照旧换"
x="$(page "ios|$I")"
h_assert_contains "$x" "Home.open (Home.kt:42)" "列出我们自己的代码帧"
h_assert_eq 1 "$(printf '%s' "$x" | grep -c 'FIRCLSx.m:1')" "上报工具自己的包装帧只在完整堆栈里出现一次"
h_assert_contains "$x" "Caused by: java.lang.IllegalStateException: 里层" "嵌套异常分开写"
h_assert_absent "$x" "kid@mail.com" "邮箱被遮掉"
h_assert_absent "$x" "someone@x.com" "不写 note 作者"
h_assert_contains "$x" "2026-12-21</b>　新的 a|b" "note 新的在上，日期按东八区"

echo "── ② 补投：缺的页补上，卡片提示撤掉 ──"
rm "$FAKE_LARK/fail"; run link FOLDER "$P/card.json" "$P/daily.xml"
h_assert_eq 0 "$RC" "补投成功"
h_assert_eq 1 "$(grep -c '+create' "$FAKE_LARK/log")" "只建缺的那一页"
h_assert_eq "0 4" "$(grep -c console.firebase "$P/card.json" || true) $(jq '.body.elements|length' "$P/card.json")" "链接全换、提示撤掉"

echo "── ③ 台账：备注列补最新 note，重复跑不叠加 ──"
printf '| 平台 | Issue ID | 备注 |\n|---|---|---|\n| iOS | [2cdce9f1](%s) | abc fix |\n| iOS | [2cdce9f1](%s) |  |\n| Android | [7dfa3855](%s) | x |\n' "$UI" "$UI" "$UA" > "$P/ledger.md"
run link-ledger FOLDER "$P/ledger.md"; cp "$P/ledger.md" "$P/l1"; run link-ledger FOLDER "$P/ledger.md"
h_assert_contains "$(sed -n 3p "$P/ledger.md")" '| abc fix · 📝 2 条 note，最新 12-21：新的 a\|b |' "接在原备注后面，竖线转义"
h_assert_contains "$(sed -n 4p "$P/ledger.md")" ') | 📝 2 条 note' "原备注为空时直接写"
h_assert_contains "$(sed -n 5p "$P/ledger.md")" ') | x |' "没有 note 的行不动"
h_assert_eq "" "$(diff "$P/l1" "$P/ledger.md")" "第二次跑内容不变"

echo "── ④ 更新：只换变化的段落，评论挂的那一行永远不动 ──"
run refresh
h_assert_eq "0 0" "$RC $(grep -cE '\+fetch|\+update' "$FAKE_LARK/log" || true)" "没有变化 → 一次文档调用都没有"
h0="$(hint_id "ios|$I")"; row ios "$I" 2000 2.4.0 2004000 | jq -s . > "$T/ios.json"; run refresh
h_assert_eq "1 1" "$(grep -c '+update' "$FAKE_LARK/log") $(grep '+update' "$FAKE_LARK/log" | grep -c '<table>')" "同版本又崩 → 只换信息表"
row ios "$I" 3000 2.5.0 2005000 | jq -s . > "$T/ios.json"; run refresh
h_assert_eq 2 "$(grep -c '+update' "$FAKE_LARK/log")" "出现更高版本 → 换信息表和堆栈"
h_assert_eq "1 0" "$(page "ios|$I" | grep -c '里层 2.5.0') $(page "ios|$I" | grep -c '里层 2.4.0' || true)" "堆栈是新版本的，旧的没有残留"
row ios "$I" 4000 2.3.0 2003000 | jq -s . > "$T/ios.json"; run refresh
h_assert_eq 1 "$(page "ios|$I" | grep -c '里层 2.5.0')" "旧版本又崩 → 堆栈不倒退"
jq --arg i "$I" '.[$i] += [{createTime:"2026-12-26T01:00:00Z", body:"再加一条"}]' "$T/notes.json" > "$T/n" && cp "$T/n" "$T/notes.json"; run refresh
h_assert_eq "1 1" "$(grep -c '+update' "$FAKE_LARK/log") $(page "ios|$I" | grep -c '再加一条')" "note 变了 → 只换 note 段"
h_assert_eq "$h0" "$(hint_id "ios|$I")" "几轮更新后「要写记录」那一行还是同一个块（评论不会丢位置）"
h_assert_eq 0 "$(grep -c overwrite "$FAKE_LARK/log" || true)" "从不整份覆盖"

echo "── ⑤ 更新失败的几种情况 ──"
row ios "$I" 5000 2.5.0 2005000 | jq -s . > "$T/ios.json"; echo "+update" > "$FAKE_LARK/noop"; run refresh
h_assert_eq "1 4000" "$RC $(jq --arg k "ios|$I" '.[$k].last_t' "$T/state/issue-pages.json")" "飞书说成功但没改（F41）→ 算失败，下次重试"
rm "$FAKE_LARK/noop"; f="$FAKE_LARK/docs/$(jq -r --arg k "ios|$I" '.[$k].token' "$T/state/issue-pages.json").xml"; cp "$f" "$T/keep"; sed -i '' 's/要继续查/改了标题/' "$f"; run refresh
h_assert_eq "1 0" "$RC $(grep -c '+update' "$FAKE_LARK/log" || true)" "页面标题被改、定位不到 → 报错，不动页面"
cp "$T/keep" "$f"; run refresh; h_assert_eq 0 "$RC" "恢复后更新成功"
jq --arg a "$A" 'del(.[$a])' "$T/notes.json" > "$T/n" && cp "$T/n" "$T/notes.json"; row android "$B" 1000 2.3.0 2003000 | jq -s . > "$T/and.json"
run refresh; : > "$T/notes.json.log"; run refresh
h_assert_eq "true 0" "$(jq --arg k "android|$A" '.[$k].gone' "$T/state/issue-pages.json") $(grep -c "$A" "$T/notes.json.log" || true)" "Crashlytics 已删的 issue 记下来，没有新事件就不再查"
h_assert_eq "false" "$(jq --arg k "android|$B" '.[$k].gone' "$T/state/issue-pages.json")" "没有 note 的 issue 不当成已删"
touch "$T/bq-fail"; run refresh; h_assert_eq "1 0" "$RC $(grep -c . "$FAKE_LARK/log" || true)" "查询失败 → 不拿空数据去更新"; rm "$T/bq-fail"
cp "$T/state/issue-pages.json" "$T/st"; echo '{坏' > "$T/state/issue-pages.json"; files; run link FOLDER "$P/card.json"
h_assert_eq "1 0" "$RC $(grep -c '+create' "$FAKE_LARK/log" || true)" "状态文件坏了 → 报错，不当成空去重建所有页"
h_assert_contains "$(jq -r '.body.elements[3].content' "$P/card.json")" "3 个 issue 没建成堆栈页" "……链接留在 Firebase，卡片上照样注明"
echo '{}' > "$T/state/issue-pages.json"; files; run link "" "$P/card.json"
h_assert_eq "1 0" "$RC $(grep -c '+create' "$FAKE_LARK/log" || true)" "没拿到目录 → 不建页（否则永久落在云空间根目录）"
python3 -c 'import fcntl,sys,time; f=open(sys.argv[1],"w"); fcntl.flock(f,2); open(sys.argv[2],"w").write("1"); time.sleep(60)' "$T/state/issue-pages.lock" "$T/held" & LPID=$!
until [ -s "$T/held" ]; do sleep 0.1; done
files; ISSUE_PAGES_LOCK_WAIT=1 run link FOLDER "$P/card.json"; kill "$LPID"; wait "$LPID" 2>/dev/null || true
h_assert_eq "1 0 1" "$RC $(grep -c '+create' "$FAKE_LARK/log" || true) $(grep -c '没建成堆栈页' "$P/card.json")" "别的任务占着锁 → 等到上限就放弃，不挂住投递，卡片注明"
cp "$T/st" "$T/state/issue-pages.json"

echo "── ⑥ 评论写回 Crashlytics ──"
tok="$(jq -r --arg k "ios|$I" '.[$k].token' "$T/state/issue-pages.json")"
cm() { jq -cn --arg id "$1" --arg t "$2" --argjson at "$3" --arg u "${4:-}" '{comment_id:("c"+$id), reply_list:{replies:[{reply_id:$id, update_time:$at, user_id:$u, content:{elements:[{type:"text_run", text_run:{text:$t}}]}}]}}'; }
{ cm 1 "写入note：2.5.0 修复：好的" 1; cm 2 "写入 note: 已修好" 1; cm 3 "聊两句 写入note：2.5.0 修复：不算" 1; cm 4 "写入note：2.4.0 观察（非根因修复）：旧的" 1; } | jq -s . > "$FAKE_LARK/comments/$tok.json"
posts() { grep -c POST "$T/notes.json.log" || true; }
: > "$T/notes.json.log"; run comments
h_assert_eq "0 0" "$RC $(posts)" "开关没开 → 什么都不做"
export CRASH_REPORT_ISSUE_NOTE_WRITE=1
CRASH_REPORT_DRY_RUN=1 run comments; h_assert_eq "0 0" "$(posts) $(grep -c add-reply "$FAKE_LARK/log" || true)" "预演只打印，不写也不回复"
run comments
h_assert_eq "0 1 3" "$RC $(posts) $(grep -c add-reply "$FAKE_LARK/log")" "合格的写 1 条；不合格、重复各回复一次；普通讨论不碰"
h_assert_contains "$(grep 'comment-id c1 ' "$FAKE_LARK/log")" "已写入 Crashlytics" "写成的回复"
h_assert_contains "$(grep 'comment-id c2 ' "$FAKE_LARK/log")" "没有写入：开头要写成" "格式不对的回复写清怎么改"
h_assert_contains "$(grep 'comment-id c4 ' "$FAKE_LARK/log")" "没有重复写" "已有相同 note 不重复写"
h_assert_eq 1 "$(page "ios|$I" | grep -c '2.5.0 修复：好的')" "页面上的 note 列表马上更新"
run comments; h_assert_eq "1 0" "$(posts) $(grep -c add-reply "$FAKE_LARK/log" || true)" "再跑一次：不重写、不重复回复"
{ cm 1 "写入note：2.5.0 修复：好的" 9; cm 2 "写入note：2.5.0 归因改进（非根因修复）：改好了" 9; } | jq -s . > "$FAKE_LARK/comments/$tok.json"; run comments
h_assert_eq "2 1" "$(posts) $(grep -c add-reply "$FAKE_LARK/log")" "被退回的改好后写入；写成过的改了也不再写"
start_api lose; cm 5 "写入note：2.5.0 修复：丢了" 1 | jq -s . > "$FAKE_LARK/comments/$tok.json"; run comments
h_assert_eq "1 3 1" "$RC $(posts) $(grep -c '没能核对是否写成' "$FAKE_LARK/log")" "接口回成功但读回没有 → 算失败，回复「没能核对」，不说「已写入」"
run comments; h_assert_eq "0 3" "$RC $(posts)" "……下一轮不写第二遍（否则每小时多一条）"
start_api
{ cm 6 "写入note：已修好" 1 | jq -c '.is_whole=true'; cm 7 "写入note：也修好了" 1 | jq -c '.is_solved=true'; } | jq -s . > "$FAKE_LARK/comments/$tok.json"; run comments
h_assert_eq "0 2 0" "$RC $(grep -c 'add-comment --full-comment' "$FAKE_LARK/log") $(grep -c add-reply "$FAKE_LARK/log" || true)" "整篇评论、已解决评论不接受回复 → 另发一条整篇评论说明"
cm 8 "写入note：还是不对" 1 | jq -s . > "$FAKE_LARK/comments/$tok.json"; echo add-reply > "$FAKE_LARK/fail"; run comments; r1=$RC; run comments; rm "$FAKE_LARK/fail"
h_assert_eq "1 0" "$r1 $RC" "回复发不出去只报一次，不会每小时失败、把真正的告警压掉"
cm 9 x 1 | jq -c '.reply_list.replies[0].content.elements=[{type:"text_run",text_run:{text:"写入note：2.5.0 修复：见 "}},{type:"docs_link",docs_link:{url:"https://d/1"}}]' > "$T/c9"
cm 10 x 1 | jq -c '.reply_list.replies[0].content.elements=[{type:"text_run",text_run:{text:"写入note：2.5.0 修复：由 "}},{type:"person",person:{user_id:"ou_1"}}]' > "$T/c10"
cm 11 "前面的回复" 1 | jq -c '.has_more=true' > "$T/c11"; cm 12 "写入note：2.5.0 修复：排在很后面" 1 | jq -c .reply_list.replies > "$FAKE_LARK/comments/c11.replies.json"
jq -s . "$T/c9" "$T/c10" "$T/c11" > "$FAKE_LARK/comments/$tok.json"; run comments
h_assert_contains "$(grep POST "$T/notes.json.log")" "见 https://d/1" "评论里的文档链接写成网址"
h_assert_contains "$(grep 'comment-id c10 ' "$FAKE_LARK/log")" "不能 @同事" "带 @ 的退回，不把残句写进去"
h_assert_contains "$(grep POST "$T/notes.json.log")" "排在很后面" "回复太多、列表没给全的，另取全"
tokb="$(jq -r --arg k "android|$B" '.[$k].token' "$T/state/issue-pages.json")"
h_assert_eq "ios|$I android|$B" "$(jq -r --arg a "ios|$I" --arg b "android|$B" '[keys_unsorted[]|select(.==$a or .==$b)]|join(" ")' "$T/state/issue-pages.json")" "（前提：iOS 那页排在前面）"
cm 13 x 1 | jq -c '.reply_list.replies[0]|=(del(.reply_id)|.content.elements[0].text_run.text="写入note：x")' | jq -s . > "$FAKE_LARK/comments/$tok.json"
cm 14 "写入note：2.5.0 修复：另一页的" 1 | jq -s . > "$FAKE_LARK/comments/$tokb.json"; run comments
h_assert_eq "1 1" "$RC $(grep POST "$T/notes.json.log" | grep -c '另一页的')" "一页的数据异常，不挡后面的页"
# 署名：Crashlytics 上作者都是同一个账号，靠末尾的名字看是谁写的
{ cm 15 "写入note：2.5.0 修复：有名字（等 2.5.1 改）" 1 ou_1; cm 16 "写入note：2.5.0 修复：没名字" 1 ou_9; cm 17 "写入note：2.5.0 修复：有名字" 1 ou_9; } | jq -s . > "$FAKE_LARK/comments/$tok.json"
: > "$T/notes.json.log"; CRASH_REPORT_CHAT_ID=oc_x run comments
h_assert_eq "2 1" "$(posts) $(grep -c 'chat-members-list --chat-id oc_x' "$FAKE_LARK/log")" "只差署名的算同一条，不重复写；群成员一次跑只查一遍"
h_assert_contains "$(cat "$T/notes.json.log")" '修复：有名字（等 2.5.1 改）（王 小明iOS 写）"' "末尾是评论人在群里的名字，正文原样保留"
h_assert_contains "$(cat "$T/notes.json.log")" '修复：没名字（飞书评论 写）"' "查不到名字也写明来自飞书评论"
toka="$(jq -r --arg k "android|$A" '.[$k].token' "$T/state/issue-pages.json")"
cm 18 "写入note：2.5.0 修复：写给已删的" 1 | jq -s . > "$FAKE_LARK/comments/$toka.json"; : > "$T/notes.json.log"; run comments
h_assert_eq "0 0" "$RC $(posts)" "Crashlytics 已删的 issue → 不写"
h_assert_contains "$(grep 'comment-id c18 ' "$FAKE_LARK/log")" "已经没有这个 issue" "……并回复原因"
h_assert_eq "" "$(find "$ROOT/bin" -name __pycache__)" "不在 bin/ 下留 __pycache__（update.sh 会因此拒绝更新）"

echo "── ⑦ deliver.sh 的接法 ──"
h_load "$ROOT/bin/deliver.sh" issue_pages
R="$T/root"; mkdir -p "$R/bin"; printf '#!/bin/bash\necho "$ISSUE_PAGES_STORE|$*" >> "%s/calls"; exit 1\n' "$T" > "$R/bin/issue-pages.sh"
ensure_folder() { printf 'F(%s)' "$1"; }
o="$(ROOT="$R" STATE=/s DRY_RUN=0 IS_PROD=1 FOLDER_ISSUE_NAME=堆栈 h_run issue_pages link ROOTTOK a.xml)"; rc=$?
h_assert_eq "0 /s/issue-pages.json|link F(堆栈) a.xml" "$rc $(cat "$T/calls")" "子脚本失败也返回 0，不挡投递"
h_assert_contains "$o" "不影响投递" "失败写进日志"
: > "$T/calls"; ROOT="$R" STATE=/s DRY_RUN=0 IS_PROD=0 FOLDER_ISSUE_NAME=堆栈 h_run issue_pages refresh >/dev/null
h_assert_eq "/s/issue-pages-test.json|refresh" "$(cat "$T/calls")" "自测用另一份状态，不动群里那批页"
: > "$T/calls"; ROOT="$R" STATE=/s DRY_RUN=1 IS_PROD=1 FOLDER_ISSUE_NAME=堆栈 h_run issue_pages link ROOTTOK a.xml >/dev/null
h_assert_eq "" "$(cat "$T/calls")" "DRY_RUN 不调用"
h_summary
