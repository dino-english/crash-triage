#!/usr/bin/env bash
# 三个时间窗与 Firebase 控制台数据的取数（bin/lib/windows.sh + bin/fetch-console-stats.py，change crash-card-firebase-windows）
# 在**生产 shell 设置**下跑：任何一步取不到都⛔ 不得触发 ERR trap（= 发假告警卡），条目不丢，也不得变成 0。
ROOT="${CRASH_REPORT_ROOT:-$(cd "$(dirname "$0")/../.." && pwd)}"
. "$ROOT/bin/test/harness.sh"
T="$(mktemp -d)"; APID=""; trap 'kill $APID 2>/dev/null; rm -rf "$T"' EXIT
export SQL_DIR="$ROOT/bin/sql"
. "$ROOT/bin/lib.sh"; . "$ROOT/bin/lib/query.sh"; . "$ROOT/bin/lib/core/window.sh"; . "$ROOT/bin/lib/windows.sh"
h_load "$ROOT/bin/lib/common.sh" issue_url_prefix allver_crashfree
SQL_FG_NORM="process_state"; FIREBASE_PROJECT=p; FIREBASE_APP_IOS=1:1:ios:a; FIREBASE_APP_AND=1:1:android:b
export SQL_FG_NORM FIREBASE_PROJECT FIREBASE_APP_IOS FIREBASE_APP_AND
A=aaaa0000111122223333444455556666; B=bbbb0000111122223333444455556666
ITEMS="[{\"plat\":\"android\",\"id\":\"$A\",\"users\":5},{\"plat\":\"ios\",\"id\":\"$B\",\"users\":1},{\"plat\":\"ios\",\"id\":\"not-an-id\"}]"
row() { printf '[{"issue_id":"%s","until_ms":"1798504200000","n24":"%s","u24":"1","n7":"9","u7":"2","n30":"9","u30":"2","daily":["0","0","0","0","0","0","9"],"fw":null,"top":[]}]' "$1" "$2"; }

echo "── ① 两端各查一次，SQL 里带 id、不带别的端的 id ──"
bqq() { printf '%s\n' "$2" >> "$T/sql"; case "$2" in (*T_AND*) row "$A" 3;; (*T_IOS*) row "$B" 0;; esac; }
ROWS="$(h_run issue_win_rows "$ITEMS" T_IOS T_AND)"
h_assert_eq "2" "$(printf '%s' "$ROWS" | jq length)" "两端的行合在一起"
h_assert_eq "0" "$(grep -c 'not-an-id' "$T/sql" || true)" "不是 32 位 id 的不进 SQL"
h_assert_eq "0" "$(grep -c '{{' "$T/sql" || true)" "占位符全部换掉"
OUT="$(h_run issue_win_apply "$ITEMS" "$ROWS" '{}')"
h_assert_eq "3 / 9 / 9|0 / 9 / 9|没取到" "$(printf '%s' "$OUT" | jq -r '[.[] | .win.brief // "没取到"] | join("|")')" "有行的补上（真的 0 次照写 0），没有行的不补"
h_assert_contains "$(printf '%s' "$OUT" | jq -r '.[0].win.cols[0].url')" "/app/1:1:android:b/issues/$A?&time=" "链接用对应端的前缀"

echo "── ② 一端查询失败：那一端不补，另一端照出，⛔ 不踩 ERR ──"
bqq() { case "$2" in (*T_AND*) return 1;; (*) row "$B" 1;; esac; }
ROWS="$(h_run issue_win_rows "$ITEMS" T_IOS T_AND 2>"$T/err")"
h_assert_eq "没取到|1 / 9 / 9|没取到" "$(h_run issue_win_apply "$ITEMS" "$ROWS" '{}' | jq -r '[.[] | .win.brief // "没取到"] | join("|")')" "失败的一端是「没取到」，⛔ 不是 0"
h_assert_contains "$(cat "$T/err")" "三个时间窗的次数查询失败（android）" "日志写明哪一端"
bqq() { printf '不是 JSON'; }
h_assert_eq "[]" "$(h_run issue_win_rows "$ITEMS" T_IOS T_AND 2>/dev/null)" "返回的不是 JSON：当没取到"
h_assert_eq "$(printf '%s' "$ITEMS" | jq -c .)" "$(h_run issue_win_apply "$ITEMS" "坏的" '{}' | jq -c .)" "算不出来：条目原样返回"
h_assert_eq "[]" "$(h_run issue_win_rows "$ITEMS" "" "")" "两端表都没有：空"

echo "── ②b 真的 bqq + 必定失败的 bq：⛔ 不踩 ERR（桩函数直接 return 1 测不出这一层，F72）──"
mkdir -p "$T/failbin"; printf '#!/bin/bash\nexit 1\n' > "$T/failbin/bq"; chmod +x "$T/failbin/bq"
real_bqq() { # $1..=要跑的函数与参数；子 shell 里换上真 bqq
  ( export PATH="$T/failbin:$PATH" BQ_CACHE="" BQ_TIMEOUT=5 BQ_SQLTMP="$T/q.sql" BQ_ERRLOG="$T/bq.err"
    . "$ROOT/bin/lib/bq.sh"; BQ_SQLTMP="$T/q.sql"; BQ_ERRLOG="$T/bq.err"; BQ_CACHE=""; BQ_TIMEOUT=5
    h_run "$@" )
}
h_assert_eq "[]" "$(real_bqq issue_win_rows "$ITEMS" T_IOS T_AND 2>/dev/null)" "窗口查询失败：空结果"
h_assert_eq "" "$(real_bqq allver_crashfree T_C T_S 7 2>/dev/null)" "全版本会话查询失败：空结果"
h_assert_eq "" "$(cat "$H_ERR_LOG")" "两处都没有触发 ERR trap（触发 = 群里多一张假故障卡）"

echo "── ②c 周报：模型分诊点到、快照里没有的 issue 也一起查 ──"
BLK="$(awk '/^_win_items="\$\(jq -c/ {on=1} on {print} on && /unique_by\(\.id\)/ {exit}' "$ROOT/bin/crash-weekly.sh")"
h_assert_contains "$BLK" "priorities.json" "取到生产那段代码"
win_items() { eval "$BLK"; printf '%s' "$_win_items"; }
SNAP_NEW="$T/snap.json"; OUT_DIR="$T"; mkdir -p "$T/analysis"; export SNAP_NEW OUT_DIR
printf '{"ios":[{"id":"%s"}],"android":[],"anr":{},"nonfatal":{"android":[{"issue_id":"c1"}]}}' "$B" > "$SNAP_NEW"
printf '[{"issue_id":"%s","platform":"Android","priority":"P2"},{"issue_id":"%s","platform":"ios","priority":"P1"}]' "$A" "$B" > "$T/analysis/priorities.json"
h_assert_eq "android:$A ios:$B android:c1" "$(h_run win_items | jq -r '[.[] | "\(.plat):\(.id)"] | join(" ")')" "快照 + 分诊，去重，平台名归一成小写"
printf '坏的' > "$T/analysis/priorities.json"
h_assert_eq "ios:$B android:c1" "$(h_run win_items | jq -r '[.[] | "\(.plat):\(.id)"] | join(" ")')" "分诊文件坏了：只查快照里的，不中断"

echo "── ③ Firebase 接口：假接口 + 假 gcloud ──"
mkdir -p "$T/bin"; printf '#!/bin/bash\n[ -e "%s/nologin" ] && exit 1\necho fake-token\n' "$T" > "$T/bin/gcloud"; chmod +x "$T/bin/gcloud"; export PATH="$T/bin:$PATH"
cat > "$T/api.py" <<'PY'
import http.server, json, pathlib, sys
T = pathlib.Path(sys.argv[1])
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        with open(T / "req", "a") as f: f.write(self.path + " " + str(self.headers.get("Authorization")) + "\n")
        code, out = 200, {}
        if "/reports/appSummary" in self.path:
            if ":ios:" in self.path and "start_time=2026-12-22" in self.path and (T / "ioshang").exists(): import time; time.sleep(30)
            if ":android:" in self.path and (T / "andfail").exists(): code = 403
            else: out = {"groups": [{"metrics": [{"totalUsersCount": "0" if (T / "nouser").exists() else "1000", "crashFreeUsersPercentage": 99.954 if ":ios:" in self.path else 99.885}]}]}
        elif self.path.endswith("/issues/" + "c" * 32): import time; time.sleep(30)
        elif self.path.endswith("/issues/" + "a" * 4 + "0000111122223333444455556666"): out = {"signals": [{"signal": "SIGNAL_EARLY"}]}
        else: code = 404
        raw = json.dumps(out).encode()
        self.send_response(code); self.send_header("Content-Length", str(len(raw))); self.end_headers(); self.wfile.write(raw)
s = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H); (T / "port").write_text(str(s.server_port)); s.serve_forever()
PY
python3 "$T/api.py" "$T" & APID=$!
_n=0; until [ -s "$T/port" ]; do _n=$((_n+1)); [ $_n -gt 50 ] && { echo "❌ 假接口没起来"; exit 1; }; sleep 0.1; done
CONSOLE_STATS_API="http://127.0.0.1:$(cat "$T/port")"; export CONSOLE_STATS_API CONSOLE_STATS_WAITS=0
CON="$(h_run console_stats_fetch 1798504200 7 "[{\"plat\":\"android\",\"id\":\"$A\"}]")"
h_assert_eq "99.95 99.89" "$(h_run console_users_pct "$CON" ios) $(h_run console_users_pct "$CON" android)" "两端的用户口径，两位小数"
h_assert_eq "SIGNAL_EARLY" "$(printf '%s' "$CON" | jq -r --arg a "$A" '.signals[$a][0].signal')" "issue 的标记"
h_assert_contains "$(grep appSummary "$T/req" | head -1)" "start_time=2026-12-22T00%3A30%3A00Z&filter.interval.end_time=2026-12-29T00%3A30%3A00Z&filter.issue.error_types=FATAL" "窗口 = 止点往前 7 天，只算 FATAL"

# 健康度要三个窗口（change crash-card-health-windows）：一次取回，⛔ 每个窗口的起点各算各的；第一个是主窗口
: > "$T/req"; CON="$(h_run console_stats_fetch 1798504200 7,1,30 '[]')"
h_assert_eq "99.95 99.95 99.95 99.89" "$(h_run console_users_pct "$CON" ios) $(h_run console_users_pct "$CON" ios 1) $(h_run console_users_pct "$CON" ios 30) $(h_run console_users_pct "$CON" android 30)" "主窗口和另外两个窗口都取得到"
h_assert_eq "2026-11-29 2026-12-22 2026-12-28" "$(grep -o 'start_time=[0-9-]*' "$T/req" | cut -d= -f2 | sort -u | tr '\n' ' ' | sed 's/ $//')" "三个窗口的起点 = 止点往前 30 / 7 / 1 天"
h_assert_eq "" "$(h_run console_users_pct '{"users":{"ios":99.9}}' ios 30)" "没有那个窗口：为空，⛔ 不拿主窗口的顶替"
h_assert_eq '["signals","users"]' "$(h_run console_stats_fetch 1798504200 7 '[]' | jq -c keys)" "只要一个窗口时（周报）输出和原来一样"

# 接口卡住、外层到时间杀进程：已经取到的用户口径要留下
CONSOLE_STATS_WAITS=0 python3 "$ROOT/bin/fetch-console-stats.py" --until 1798504200 --days 7 --out "$T/part.json" "ios:$(printf 'c%.0s' $(seq 32))" 2>/dev/null & _cp=$!
_n=0; until [ "$(jq '.users | length' "$T/part.json" 2>/dev/null || echo 0)" = 2 ]; do _n=$((_n+1)); [ $_n -gt 80 ] && break; sleep 0.1; done
kill -9 $_cp 2>/dev/null; wait $_cp 2>/dev/null
h_assert_eq "99.95 99.89" "$(h_run console_users_pct "$(cat "$T/part.json")" ios) $(h_run console_users_pct "$(cat "$T/part.json")" android)" "issue 接口卡住被杀：两端用户口径已落盘"
# 排在最前面的一项卡住（iOS 7 天）：后面五项先回来的照样落盘，⛔ 不等它
touch "$T/ioshang"; rm -f "$T/part.json"
python3 "$ROOT/bin/fetch-console-stats.py" --until 1798504200 --days 7,1,30 --out "$T/part.json" 2>/dev/null & _cp=$!
_n=0; until [ "$(jq '[.users_win[]? | length] | add // 0' "$T/part.json" 2>/dev/null || echo 0)" = 5 ]; do _n=$((_n+1)); [ $_n -gt 50 ] && break; sleep 0.1; done
kill -9 $_cp 2>/dev/null; wait $_cp 2>/dev/null; rm -f "$T/ioshang"
CON="$(cat "$T/part.json" 2>/dev/null || echo '{}')"
h_assert_eq "|99.95|99.95|99.89|99.89" "$(h_run console_users_pct "$CON" ios)|$(h_run console_users_pct "$CON" ios 1)|$(h_run console_users_pct "$CON" ios 30)|$(h_run console_users_pct "$CON" android)|$(h_run console_users_pct "$CON" android 30)" "第一项卡住被杀：其余五项已落盘"

touch "$T/andfail"
CON="$(h_run console_stats_fetch 1798504200 7 "[{\"plat\":\"ios\",\"id\":\"$B\"}]" 2>"$T/err")"
h_assert_eq "99.95|" "$(h_run console_users_pct "$CON" ios)|$(h_run console_users_pct "$CON" android)" "一端 403：那一端为空，另一端照出"
h_assert_eq "null" "$(printf '%s' "$CON" | jq -c --arg b "$B" '.signals[$b]')" "issue 404：没有标记，⛔ 不写成空列表冒充「没有标记」"
h_assert_contains "$(cat "$T/err")" "Firebase 控制台数据没有取全" "日志写明没取全"
touch "$T/nouser"
h_assert_eq "" "$(h_run console_users_pct "$(h_run console_stats_fetch 1798504200 7 '[]' 2>/dev/null)" ios)" "总用户数为 0：算不出，⛔ 不写 100%"
touch "$T/nologin"
h_assert_eq '{"users":{},"signals":{}}' "$(h_run console_stats_fetch 1798504200 7 '[]' 2>/dev/null | jq -c .)" "没有登录：空结果，不中断"
h_assert_eq "0" "$(grep -c 'fake-token' "$T/err" || true)" "⛔ 日志里不出现令牌"

echo "── ④ 全版本会话口径（从日报搬到 common.sh，两份报告共用）──"
bqq() { printf '%s' "$2" > "$T/cf.sql"; printf 'crash_events,sessions,devices,crash_sessions\n7,10000,900,5\n'; }
h_assert_eq "99.95	7" "$(h_run allver_crashfree T_C T_S 9)" "crash-free 与致命事件数"
h_assert_contains "$(cat "$T/cf.sql")" "INTERVAL 9 DAY" "窗口天数由调用方传"
h_assert_absent "$(cat "$T/cf.sql")" "display_version IN" "不按版本过滤"

h_summary "windows"
