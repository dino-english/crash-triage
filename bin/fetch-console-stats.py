#!/usr/bin/env python3
"""取两样只有 Crashlytics 接口给得出的数（change crash-card-firebase-windows）：

1. 全版本 crash-free 用户率：`reports/appSummary`，只算 FATAL。接口自述「窗口超过 24 小时、只筛 FATAL 时，
   与 Firebase 控制台顶部的 Crash-free users 卡片是同一个数」。BigQuery 算不出它：crashlytics 与 sessions
   两张表的用户标识不同源，关联 0 行。
2. Firebase 给 issue 打的标记（关闭后重现、近 7 天首次出现等）：`issues/<id>` 的 `signals`。

用法：fetch-console-stats.py --until <epoch 秒> --days <天数[,天数…]> --out <结果.json> [平台:issue id …]
结果：{"users": {"ios": 99.95184, "android": 99.88}, "signals": {"<id>": [{"signal":…, "description":…}]}}
      `users` 是第一个天数的值；给了多个天数时另有 "users_win": {"1": {"ios":…}, "7":…, "30":…}

⛔ 取不到的那一项**不写进结果**（不写 0、不写 null），渲染侧写「没取到」；有任何一项没取到就退出码 1，
   调用方只打日志、照常出报告。
⛔ firebase-tools 的 MCP 没有 appSummary（15.27.0 的报表清单里只有 top* 几种），所以直连接口；
   登录用 gcloud 现取的 access token，只放在请求头里，不落盘、不打印（与 issue-pages.py 同一做法）。
"""
import argparse, concurrent.futures, datetime, http.client, json, os, pathlib, subprocess, sys, time
import urllib.error, urllib.parse, urllib.request

API = os.environ.get("CONSOLE_STATS_API", "https://firebasecrashlytics.googleapis.com/v1alpha")  # 夹具改指假接口
PROJECT = os.environ.get("CRASH_REPORT_BQ_PROJECT", "dino-english-497507")
APPS = {"ios": "1:465344775452:ios:610bc2f8ea0750fff466d9",
        "android": "1:465344775452:android:2c546b57b0176325f466d9"}
WAITS = tuple(int(x) for x in os.environ.get("CONSOLE_STATS_WAITS", "0,3,10").split(","))   # 重试间隔（秒）


def get(token, plat, tail):
    req = urllib.request.Request(f"{API}/projects/{PROJECT}/apps/{APPS[plat]}{tail}",
                                 headers={"Authorization": f"Bearer {token}", "x-goog-user-project": PROJECT})
    err = ""
    for wait in WAITS:
        time.sleep(wait)
        try:
            with urllib.request.urlopen(req, timeout=20) as f:
                return json.load(f)
        except urllib.error.HTTPError as e:
            err = f"HTTP {e.code}：{e.read()[:200]!r}"
            if e.code != 429 and e.code < 500:
                break
        except (OSError, ValueError, http.client.HTTPException) as e:
            err = str(e) or type(e).__name__
    raise RuntimeError(err)


def users_of(token, plat, until, days):
    iso = lambda s: datetime.datetime.fromtimestamp(s, datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    q = urllib.parse.urlencode({"filter.interval.start_time": iso(until - days * 86400),
                                "filter.interval.end_time": iso(until), "filter.issue.error_types": "FATAL"})
    m = get(token, plat, f"/reports/appSummary?{q}")["groups"][0]["metrics"][0]
    if int(m["totalUsersCount"]) <= 0:
        raise RuntimeError("总用户数为 0，算不出")
    return float(m["crashFreeUsersPercentage"])


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--until", type=int, required=True)
    ap.add_argument("--days", type=lambda s: [int(x) for x in s.split(",")], required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("ids", nargs="*")
    a = ap.parse_args()
    out, bad = {"users": {}, "signals": {}}, []
    save = lambda: pathlib.Path(a.out).write_text(json.dumps(out, ensure_ascii=False) + "\n")
    try:
        r = subprocess.run(["gcloud", "auth", "print-access-token"], capture_output=True, text=True,
                           stdin=subprocess.DEVNULL, timeout=30)
        token = r.stdout.strip() if r.returncode == 0 else ""
    except (OSError, subprocess.TimeoutExpired):
        token = ""
    if not token:
        bad.append("取不到 Firebase 登录（gcloud auth print-access-token 失败）")
    else:
        jobs = {("users", p): (users_of, (token, p, a.until, a.days[0])) for p in APPS}
        for d in a.days if len(a.days) > 1 else []:
            out.setdefault("users_win", {})[str(d)] = {}
            if d != a.days[0]:
                jobs.update({("users_win", f"{d}:{p}"): (users_of, (token, p, a.until, d)) for p in APPS})
        for x in a.ids:
            plat, _, iid = x.partition(":")
            if plat in APPS and iid:
                jobs[("signals", iid)] = (lambda *z: get(*z).get("signals") or [], (token, plat, f"/issues/{iid}"))
        with concurrent.futures.ThreadPoolExecutor(4) as ex:
            futs = {ex.submit(fn, *args): k for k, (fn, args) in jobs.items()}
            for f in concurrent.futures.as_completed(futs):   # 谁先回来先写谁：一项卡住不能连累已取到的
                kind, key = futs[f]
                try:
                    if kind == "users_win":
                        d, _, p = key.partition(":")
                        out[kind][d][p] = f.result()
                    else:
                        out[kind][key] = f.result()
                    if kind == "users" and len(a.days) > 1:
                        out["users_win"][str(a.days[0])][key] = out[kind][key]
                    save()   # 取到一项写一项：外层到时间会杀进程，已取到的不能跟着丢
                except (RuntimeError, KeyError, IndexError, TypeError, ValueError, AttributeError) as e:
                    bad.append(f"{kind} {key[:8]}：{type(e).__name__} {e}")
    save()
    for b in bad:
        print(f"  ⚠️ Firebase 接口：{b}", file=sys.stderr)
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
