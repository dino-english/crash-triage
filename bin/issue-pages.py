#!/usr/bin/env python3
"""issue 堆栈页（change add-issue-stack-pages）：每个 issue 一份飞书文档，公司内可看。

起因：报告里的 issue 都链到 Firebase 控制台，而多数开发没有 Firebase 权限，点开看不到堆栈。

由 bin/issue-pages.sh 调用（取数在 bash 侧走 bqq，本脚本不碰 BigQuery）。子命令：
  ids <文件…>            产物里出现、但还没有堆栈页的 issue，输出 `<平台>\t<32位id>`
  ids --all              已有堆栈页的全部 issue
  create <堆栈.json>     建缺的页（--folder 目录 token，--budget 秒数上限，超了剩下的下次再建）
  rewrite <文件…>        把产物里的 Firebase 链接换成堆栈页链接；没有页的**原样保留**
  refresh <堆栈.json>    有新崩溃 / 新版本 / 新 note 的页，只换变化的那一段
  comments               把评论里以「写入note：」开头的内容写进 Crashlytics，并在评论下回复结果

⛔ 页面**不得整份 overwrite**：2026-12-27 实测，overwrite 会让评论失去位置（content_deleted=true），
   只换某一段则评论留在原处。所以更新一律 block_replace，且⛔ 永不替换「✍️ 要写记录」那一行——评论挂在它上面。
⛔ 页面不放用户 / 设备标识，不写 note 的作者账号（正文末尾的署名照原样）。
⛔ Firebase 登录用 gcloud 现取的 access token，只放在请求头里，不落盘、不打印。

状态文件 $STATE/issue-pages.json：键 `<平台>|<32位id>`。⛔ 丢了就会给每个 issue 另建一份，旧页上的评论跟着失联。
"""
import argparse, concurrent.futures, datetime, fcntl, hashlib, html, http.client, importlib.util, json, os, pathlib, re
import subprocess, sys, tempfile, threading, time, urllib.error, urllib.request
import xml.etree.ElementTree as ET

HERE = pathlib.Path(__file__).resolve().parent
sys.dont_write_bytecode = True   # 不在 bin/ 下留 __pycache__：update.sh 见到工作区不干净就拒绝更新
_spec = importlib.util.spec_from_file_location("fetch_issue_states", HERE / "fetch-issue-states.py")
_fis = importlib.util.module_from_spec(_spec); _spec.loader.exec_module(_fis)
APPS = _fis.APPS   # 两端 app id 只认那一份

PROJECT = os.environ.get("FIREBASE_PROJECT", "dino-english-497507")
NOTES_API = os.environ.get("ISSUE_NOTES_API", "https://firebasecrashlytics.googleapis.com/v1alpha")  # 夹具改指假接口
STATE = pathlib.Path(os.environ["CRASH_REPORT_STATE_DIR"])
STORE = pathlib.Path(os.environ.get("ISSUE_PAGES_STORE", STATE / "issue-pages.json"))
NOTE_WRITE = os.environ.get("CRASH_REPORT_ISSUE_NOTE_WRITE") == "1"   # 评论写回开关，默认关
DRY = os.environ.get("CRASH_REPORT_DRY_RUN") == "1"
LOCK_WAIT = int(os.environ.get("ISSUE_PAGES_LOCK_WAIT", "60"))
LARK_TIMEOUT = 180   # 秒。限流退避在 lk 里，最长 80 秒；发卡片之前的每个外部调用都要有上限，挂住就等于当天没有日报

URL_RE = re.compile(r"https://console\.firebase\.google\.com/v1/appid/project/[\w-]+/crashlytics/app/"
                    r"1:\d+:(ios|android):[0-9a-f]+/issues/([0-9a-f]{32})(?![0-9a-f]|\?&time=\d+:\d+)")
# ⚠️ 带起止时刻的（?&time=<毫秒>:<毫秒>）是卡片上点次数用的，保留 Firebase（change crash-card-firebase-windows D6）：
#    换成堆栈页就看不到那段时间的数据，而且只换到 id 为止，会拼出「堆栈页地址?&time=…」。
LABEL = {"ios": "iOS", "android": "Android"}
KIND = {"FATAL": "崩溃（闪退）", "ANR": "ANR（卡死）", "NON_FATAL": "非致命（App 没有闪退）"}
# 上报工具自己的包装帧：owner 也是 DEVELOPER，但不是业务代码
WRAP = re.compile(r"^(FIRCLS|FIRCrashlytics|FirebaseNonFatalReporter|NonFatalReporter|FPRNS|<compiler)")
MAX_FRAMES = 200
H_LOG, H_STACK, H_MORE = "处理记录", "先看这几行", "要继续查"
HINT = "✍️ 要写记录：选中这一行，点评论。不需要 Firebase 权限，可以 @ 同事。"
# note 格式（维护者 10-15、10-27 定）。同一条规则在 hermes-ops 的 crashlytics MCP 里也有一份，改要一起改。
NOTE_OK = re.compile(r"^\d+\.\d+\.\d+ (修复|归因改进（非根因修复）|观察（非根因修复）)：(?=\S)")
NOTE_CMD = re.compile(r"^\s*写入\s*note\s*[:：]\s*(.*)$", re.I | re.S)
# 末尾的署名：（a 写）、（b 改）、（a 写，b 改）。对外的 crashlytics MCP 用同一套
NOTE_SIGN = re.compile(r"\s*（(?:[^（），]{1,40} 写，)?[^（），]{1,40} [写改]）$")
NOTE_EXAMPLE = "写入note：2.5.0 修复：登录页返回时不再重复释放，已合入 dev-2.5.0。保持 OPEN，发版后验证。"

E = lambda s: html.escape(str(s), quote=True)
def log(s): print(s, file=sys.stderr, flush=True)
def myt(sec): return datetime.datetime.fromtimestamp(int(sec), datetime.timezone(datetime.timedelta(hours=8)))
def console_url(plat, iid):
    return f"https://console.firebase.google.com/v1/appid/project/{PROJECT}/crashlytics/app/{APPS[plat]}/issues/{iid}"


# ── 状态文件 ─────────────────────────────────────────
def load():
    # ⛔ 读不出来必须报错退出，不得当成空：空等于「一份页都没有」，会把所有页重建一遍
    return json.loads(STORE.read_text()) if STORE.exists() else {}

def save(st):
    tmp = STORE.with_suffix(".tmp")
    tmp.write_text(json.dumps(st, ensure_ascii=False, indent=1) + "\n"); tmp.replace(STORE)


# ── 渲染 ─────────────────────────────────────────────
def clean(s): return re.sub(r"[\w.+-]+@[\w-]+(\.[\w-]+)*\.[A-Za-z]{2,}", "<邮箱>", str(s or ""))
def shorten(s): return re.sub(r"\b(?:[a-z][a-z0-9_]*\.){2,}(?=[A-Z])", "", s or "")
def loc(f):
    if f.get("file") and int(f.get("line") or 0): return f"({f['file']}:{f['line']})"
    lib = f.get("library") or ""
    return f"({lib})" if lib and lib != "com.prime.dino.english" else ""

def groups(p):
    """挑堆栈来源 → [(标题行, frames)]。非致命看 errors，其余先 exceptions 再 threads。"""
    has = lambda xs: any(x.get("frames") for x in xs or [])
    if has(p.get("errors")):
        return [(" ".join(x for x in (e.get("title"), e.get("subtitle")) if x), e["frames"]) for e in p["errors"] if e.get("frames")]
    if has(p.get("exceptions")):
        out = []
        for i, x in enumerate(p["exceptions"]):
            head = f"{x.get('type') or '异常'}: {x['msg']}" if x.get("msg") else (x.get("type") or "异常")
            out.append((("Caused by: " if i else "") + head, x.get("frames") or []))
        return out
    return [(" ".join(t[k] for k in ("signal_name", "signal_code") if t.get(k)) or t.get("title") or t.get("thread_name") or "崩溃线程",
             t["frames"]) for t in p.get("threads") or [] if t.get("frames")]

def stack_vk(r): return int(r["pick"]["vk"]) if any(fs for _, fs in groups(r["pick"])) else -1   # 没堆栈记 -1，以后有了就换上

def where(ev, plat):
    dev = ev.get("md") or "机型未知"
    if plat == "android" and ev.get("mf"): dev = f"{ev['mf']} {dev}"
    return f"{ev.get('v') or '?'}（{ev.get('b') or '?'}） · {dev} · {LABEL[plat]} {ev.get('os') or '?'} · 页面 {ev.get('screen') or '未记录'}"

def sec_info(r):
    l, plat = r["last"], r["plat"]
    n = (f"{r['ev7']} 次，{r['us7']} 台设备，版本 {r['vers7']}" if int(r["ev7"]) else "没有再发生")
    kv = [("Issue", r["issue_id"]), ("类型", KIND.get(l["error_type"], l["error_type"])),
          ("位置", clean(l.get("title")) or "—"), ("说明", clean(l.get("subtitle"))[:300] or "—"),
          ("近 7 天", f"{n}（全部版本，截至 {datetime.datetime.now(datetime.timezone(datetime.timedelta(hours=8))):%m-%d}）"),
          ("最近一次", f"{myt(l['t']):%Y-%m-%d %H:%M}（马来西亚 / 北京时间） · {where(l, plat)}")]
    return ('<table><colgroup><col width="120"/><col width="620"/></colgroup><tbody>'
            + "".join(f"<tr><td><p><b>{E(k)}</b></p></td><td><p>{E(v)}</p></td></tr>" for k, v in kv) + "</tbody></table>")

def sec_notes(notes, gone=False):
    how = (f"要同步到 Crashlytics：评论写成「{NOTE_EXAMPLE}」这样的一段，每小时处理一次，末尾自动署上你的名字，结果回复在评论下面。" if NOTE_WRITE else "")
    if gone and not notes: head = "Crashlytics 上已经没有这个 issue（长期没有新事件会被 Firebase 删除），所以没有 note。"
    elif notes is None: head = "Crashlytics 的 note 这次没取到，下次更新时补上。"
    elif not notes: head = "Crashlytics 上还没有 note。"
    else: head = f"Crashlytics 上的 note（{len(notes)} 条，新的在上，自动同步）"
    out = f"<p><b>{E(head)}</b></p>" + (f"<p>{E(how)}</p>" if how and not gone else "")
    if notes:
        out += "<ul>" + "".join(f"<li><b>{E(n['date'])}</b>　{E(n['body']).replace(chr(10), '<br/>')}</li>" for n in notes) + "</ul>"
    return out

def sec_stack(r):
    p, plat = r["pick"], r["plat"]; gs = groups(p)
    frames = [f for _, fs in gs for f in fs]
    own = [f for f in frames if f.get("owner") == "DEVELOPER" and f.get("file") and int(f.get("line") or 0) and not WRAP.match(f["file"])]
    code = lambda lines: f'<pre lang="plaintext"><code>{E(chr(10).join(lines))}</code></pre>'
    if not frames: return f"<h2>{H_STACK}：没有堆栈</h2><p>这个 issue 的事件都没有带堆栈（Firebase 没有收到线程信息），只能看上面的机型、版本和页面。</p>"
    out = f"<h2>{H_STACK}：我们自己的代码（{len(own)} 帧）</h2>"
    out += code([f"{shorten(f['symbol'])} {loc(f)}".rstrip() for f in own[:MAX_FRAMES]]) if own else \
        "<p>堆栈里没有带行号的自己的代码，崩在第三方库或系统里，请看下面的完整堆栈。</p>"
    src = f"取自 {myt(p['t']):%Y-%m-%d %H:%M} · {where(p, plat)}。出现更高版本的崩溃时才换。"
    out += f"<h2>完整堆栈（{len(frames)} 帧）</h2><p>{E(src)}</p>"
    lines, left = [], MAX_FRAMES
    for head, fs in gs:
        lines.append(clean(head))
        lines += [f"  at {f.get('symbol') or '(无符号)'} {loc(f)}".rstrip() for f in fs[:left]]; left -= min(left, len(fs))
    if len(frames) > MAX_FRAMES: lines.append(f"  …（还有 {len(frames) - MAX_FRAMES} 帧，见 Crashlytics 控制台）")
    return out + code(lines)

def page_title(r):
    l = r["last"]; t = clean(l.get("subtitle") if r["plat"] == "ios" and l["error_type"] == "NON_FATAL" else l.get("title"))
    return f"{LABEL[r['plat']]} {r['issue_id'][:8]} 堆栈与处理记录 · {(t or '（无标题）')[:60]}"

def page_xml(r, notes, gone):
    ask = f"查 {LABEL[r['plat']]} issue {r['issue_id']} 最近几次事件的完整堆栈，并对照代码看是哪里触发的"
    return (f"<title>{E(page_title(r))}</title>" + sec_info(r) + f"<h2>{H_LOG}</h2><p>{E(HINT)}</p>" + sec_notes(notes, gone) + sec_stack(r)
            + f"<h2>{H_MORE}</h2><p>在「APP端研发部」群 @Dino AI App Assistant，后面粘贴这一句：</p>"
            + f'<pre lang="plaintext"><code>{E(ask)}</code></pre>'
            + f'<p>有 Firebase 权限的可以直接看全部事件：<a href="{E(console_url(r["plat"], r["issue_id"]))}">Crashlytics 控制台</a></p>')


# ── 飞书（一律经 bin/lib/lark.sh 的 lk：429 退避只有那一份实现）──────────────
class LarkError(Exception): pass

def lark(*args, content=None):
    with tempfile.TemporaryDirectory() as d:
        if content is not None:
            (pathlib.Path(d) / "c.xml").write_text(content); args += ("--content", "@c.xml")   # lark-cli 只收相对路径
        try: r = subprocess.run(["bash", "-c", '. "$1"; LK=(lark-cli); [ -z "$2" ] || LK=(lark-cli --profile "$2"); shift 2; lk "$@"', "_",
                            str(HERE / "lib/lark.sh"), os.environ.get("ISSUE_PAGES_LARK_PROFILE", ""), *args,
                            "--as", os.environ.get("CRASH_REPORT_LARK_AS", "bot"), "--format", "json"],
                           cwd=d, capture_output=True, text=True, stdin=subprocess.DEVNULL, timeout=LARK_TIMEOUT)
        except subprocess.TimeoutExpired: raise LarkError(f"lark-cli {' '.join(args[:2])}：{LARK_TIMEOUT} 秒没有返回") from None
    j = {}
    for raw in (r.stdout, r.stderr):   # 出错时 JSON 走 stderr；前面可能有进度行
        try: j = json.JSONDecoder().raw_decode(raw[raw.index("{"):])[0]; break
        except ValueError: pass
    if r.returncode or not j.get("ok"):
        e = (j.get("error") or {}).get("message") or (r.stderr or r.stdout)[-300:]
        raise LarkError(f"lark-cli {' '.join(args[:2])}：{e.strip()}")
    # ⛔ ok:true 不等于生效（F41）：写指令可能 result=failed 而文档一个字没改
    if (j.get("data") or {}).get("result", "success") != "success":
        raise LarkError(f"lark-cli {' '.join(args[:2])}：调用成功但文档没有变化 {j['data'].get('warnings') or ''}")
    return j.get("data") or {}

def top_blocks(token):
    """→ [(tag, 块 id, 文字)]，ul/ol 展开成 li（飞书里列表项才是块）。"""
    c = lark("docs", "+fetch", "--doc", token, "--detail", "with-ids")["document"]["content"]
    out = []
    for el in ET.fromstring(f"<r>{c}</r>"):
        for x in (list(el) if el.tag in ("ul", "ol") else [el]):
            out.append((x.tag, x.get("id"), "".join(x.itertext())))
    return out

def span(blocks, name):
    """要替换的那一段的首尾块 id。⛔ 找不到标记就报错，不猜、不退化成整份覆盖。"""
    at = lambda head: next((i for i, b in enumerate(blocks) if b[0] == "h2" and b[2].startswith(head)), None)
    lg, stk, more = at(H_LOG), at(H_STACK), at(H_MORE)
    if None in (lg, stk, more) or not lg < stk < more: raise LarkError("页面结构变了，找不到要更新的段落")
    if name == "info":
        ids = [b[1] for b in blocks[:lg] if b[0] == "table"][:1]
    elif name == "notes":
        hint = next((i for i in range(lg, stk) if blocks[i][2].startswith("✍️")), None)
        if hint is None: raise LarkError("页面结构变了，找不到「✍️ 要写记录」那一行")
        ids = [b[1] for b in blocks[hint + 1:stk]]
    else:
        ids = [b[1] for b in blocks[stk:more]]
    ids = [i for i in ids if i]
    if not ids: raise LarkError(f"页面结构变了，{name} 段是空的")
    return ids[0], ids[-1]

def replace(token, parts):
    """parts：{段名: 新内容}。从下往上换，前面的块 id 不受影响。"""
    blocks = top_blocks(token)
    for name in ("stack", "notes", "info"):
        if name in parts:
            a, b = span(blocks, name)
            sel = ("--block-id", a) if a == b else ("--start-block-id", a, "--end-block-id", b)
            lark("docs", "+update", "--command", "block_replace", "--doc", token, *sel, content=parts[name])


# ── Crashlytics note ─────────────────────────────────
class NoteError(Exception): pass
_token = None

def note_call(plat, iid, body=None, tail="/notes"):
    """tail="" 查 issue 本身。404 返回 None。"""
    global _token
    if _token is None:
        try: r = subprocess.run(["gcloud", "auth", "print-access-token"], capture_output=True, text=True, stdin=subprocess.DEVNULL, timeout=30)
        except (OSError, subprocess.TimeoutExpired) as e: raise NoteError(f"取不到 Firebase 登录（gcloud：{type(e).__name__}）") from None
        _token = r.stdout.strip()
        if r.returncode or not _token: _token = None; raise NoteError("取不到 Firebase 登录（gcloud auth print-access-token 失败）")
    url = f"{NOTES_API}/projects/{PROJECT}/apps/{APPS[plat]}/issues/{iid}{tail}" + ("?pageSize=100" if tail and not body else "")
    req = urllib.request.Request(url, data=json.dumps({"body": body}).encode() if body else None, method="POST" if body else "GET",
                                 headers={"Authorization": f"Bearer {_token}", "x-goog-user-project": PROJECT, "Content-Type": "application/json"})
    for wait in (0, 5, 20):
        time.sleep(wait)
        try:
            with urllib.request.urlopen(req, timeout=20) as f: return json.load(f)
        except urllib.error.HTTPError as e:
            if e.code == 404: return None
            err = f"HTTP {e.code}：{e.read()[:200]!r}"
            if e.code != 429: break       # 只有限流确定没执行，其余重试可能写出两条
        except (OSError, ValueError, http.client.HTTPException) as e:
            err = str(e) or type(e).__name__
            if body: break
    raise NoteError(err)

def notes_of(plat, iid):
    """→ (notes, gone)。notes 按时间从新到旧；gone = Crashlytics 已删掉这个 issue。
    ⛔ 不能看 note 接口的 404：issue 不存在时它回 200 空对象（2026-12-27 实测），要另查 issue 本身。"""
    raw = (note_call(plat, iid) or {}).get("notes")
    if not raw: return [], note_call(plat, iid, tail="") is None
    ns = sorted(raw, key=lambda n: n["createTime"], reverse=True)
    day = lambda s: (datetime.datetime.strptime(s[:19], "%Y-%m-%dT%H:%M:%S") + datetime.timedelta(hours=8)).strftime("%Y-%m-%d")
    return [{"date": day(n["createTime"]), "body": clean(n.get("body", "")).strip()} for n in ns], False

def notes_sig(notes, gone): return hashlib.sha256(json.dumps([NOTE_WRITE, HINT, gone, notes], ensure_ascii=False).encode()).hexdigest()[:12]

def keep_notes(rec, notes, gone):
    rec["notes_sig"] = notes_sig(notes, gone); rec["gone"] = gone
    rec["note"] = {"n": len(notes), **notes[0]} if notes else None

def fetch_notes(keys, secs):
    """并发取多个 issue 的 note → {键: (notes, gone)}；取不到、或超过 secs 秒还没轮到的不在结果里，下次更新时补。"""
    out, bad, end = {}, [], time.time() + secs
    def one(k):
        if time.time() > end: return k, None, "超过时间上限"
        try: return k, notes_of(*k.split("|")), None
        except NoteError as e: return k, None, e
    if keys:
        first = one(keys[0])   # 先单独取一个，把 token 取好，避免并发时重复取
        with concurrent.futures.ThreadPoolExecutor(4) as ex: rs = [first] + list(ex.map(one, keys[1:]))
        for k, v, e in rs:
            if e: bad.append(f"{k.split('|')[1][:8]}：{e}")
            else: out[k] = v
    if bad: log(f"  ⚠️ {len(bad)} 个 issue 的 note 没取到，例如 {bad[0]}")
    return out


# ── 子命令 ───────────────────────────────────────────
def linked(files):
    seen = {}
    for f in files:
        p = pathlib.Path(f)
        if p.is_file():
            for m in URL_RE.finditer(p.read_text()): seen[f"{m[1]}|{m[2]}"] = 1
    return list(seen)

def cmd_ids(a):
    st = load()
    for k in (st if a.all else [k for k in linked(a.files) if k not in st]): print(k.replace("|", "\t"))

def cmd_create(a):
    st = load(); rows = [r for r in json.loads(pathlib.Path(a.stacks).read_text()) if f"{r['plat']}|{r['issue_id']}" not in st]
    if not rows: return 0
    if not a.folder: log("  ⚠️ 没拿到「Issue 堆栈」目录，本轮不建页（建在根目录的页以后不会再挪）"); return 1
    t0 = time.time(); end = t0 + a.budget; mu = threading.Lock(); ok = late = 0; bad = []
    notes = fetch_notes([f"{r['plat']}|{r['issue_id']}" for r in rows], 60)
    def one(r):
        if time.time() > end: return None, "超时"
        ns, gone = notes.get(f"{r['plat']}|{r['issue_id']}", (None, False))
        try: doc = lark("docs", "+create", *(("--parent-token", a.folder) if a.folder else ()), content=page_xml(r, ns, gone))["document"]; doc["url"], doc["document_id"]
        except (LarkError, KeyError) as e: return None, f"{r['issue_id'][:8]}：{e!r}"
        rec = {"url": doc["url"], "token": doc["document_id"], "created": time.strftime("%Y-%m-%d"),
               "last_t": int(r["last"]["t"]), "stack_vk": stack_vk(r), "notes_sig": "", "note": None, "gone": False, "shared": False}
        if ns is not None: keep_notes(rec, ns, gone)
        with mu: st[f"{r['plat']}|{r['issue_id']}"] = rec; save(st)    # 建成一页记一页：中途被杀、权限失败都不该让下次又建一份
        return rec, None
    for r, (rec, err) in zip(rows, pool(one, rows)):
        if rec: ok += 1
        elif err == "超时": late += 1
        else: bad.append(err)
    new = [st[k] for r in rows if (k := f"{r['plat']}|{r['issue_id']}") in st]
    bad += [e for e in pool(lambda rec: share(rec, end), new) if e]; save(st)
    log(f"  📄 新建堆栈页 {ok} 个（{time.time() - t0:.0f}s）" + (f"；超过 {a.budget} 秒，剩 {late} 个下次再建" if late else "") + (f"；⚠️ 失败 {len(bad)}：{bad[0]}" if bad else ""))
    return 1 if bad else 0

def pool(fn, items):
    """并发 3 个：建页和更新每次 2–5 秒，串行时周报首次 80 页要 6 分钟；再高容易撞飞书限流。按原顺序逐个给出结果。"""
    with concurrent.futures.ThreadPoolExecutor(3) as ex: yield from ex.map(fn, items)

def share(rec, end):
    """公司内可看、可评论，关掉对外分享 → 失败原因或 None。没设成的 shared 仍是 false，refresh 时补。"""
    if time.time() > end: return f"超过时间上限，权限下次补 {rec['url']}"
    try:
        lark("drive", "permission.public", "patch", "--yes", "--params", json.dumps({"token": rec["token"], "type": "docx"}),
             "--data", json.dumps({"link_share_entity": "tenant_readable", "comment_entity": "anyone_can_view", "external_access": False, "share_entity": "same_tenant"}))
        rec["shared"] = True
    except LarkError as e: return f"权限没设成 {rec['url']}：{e}"

def note_cell(n):
    # 台账直接交 markdown 给飞书，成对的尖括号会被当标签吞掉：先换成 ‹› 再截断（与 render-ledger.sh 的 angle_text 同一写法）
    b, k = n["body"], 1
    while k: b, k = re.subn(r"<((?:->|[^<>])*)>", r"‹\1›", b)
    return f"📝 {n['n']} 条 note，最新 {n['date'][5:]}：{b[:60]}{'…' if len(b) > 60 else ''}".replace("|", "\\|").replace("\n", " ")

def cmd_rewrite(a):
    try: st, broken = load(), 0
    except (OSError, ValueError) as e: st, broken = {}, 1; log(f"  ⚠️ 状态文件读不出来（{e}），链接全部保留 Firebase")   # 只读不写，当成空也不会重建
    miss = [k for k in linked(a.files) if k not in st]; n = 0
    for f in a.files:
        p = pathlib.Path(f)
        if not p.is_file(): continue
        s = old = p.read_text()
        if a.ledger:   # 台账两张现状表：备注列（最后一列）补上最新一条 note。只改投递用的副本，本地 LEDGER.md 不动
            out = []
            for line in s.split("\n"):
                m = URL_RE.search(line) if line.startswith("| ") else None
                nt = (st.get(f"{m[1]}|{m[2]}") or {}).get("note") if m else None
                if nt and "📝" not in line and line.endswith("|"):
                    body = line[:-1].rstrip(); line = f"{body}{'' if body.endswith('|') else ' ·'} {note_cell(nt)} |"
                out.append(line)
            s = "\n".join(out)
        def sub(m):
            nonlocal n
            rec = st.get(f"{m[1]}|{m[2]}")
            if rec: n += 1
            return rec["url"] if rec else m[0]
        s = URL_RE.sub(sub, s)
        if p.name == "card.json" and (miss or "stack_page_miss" in s):   # 补投时先去掉上一次的提示
            c = json.loads(s); els = c["body"]["elements"]
            els[:] = [x for x in els if x.get("element_id") != "stack_page_miss"]
            if miss: els.insert(max(len(els) - 1, 0), {"tag": "markdown", "element_id": "stack_page_miss",
                                "content": f"⚠️ {len(miss)} 个 issue 没建成堆栈页，链接仍指向 Firebase（要有权限才打得开）"})
            s = json.dumps(c, ensure_ascii=False, indent=2) + "\n"
        if s != old: p.write_text(s)
    log(f"  🔗 issue 链接改指堆栈页 {n} 处" + (f"；{len(miss)} 个 issue 没有页，保留 Firebase 链接（{', '.join(k.split('|')[1][:8] for k in miss[:5])}）" if miss else ""))
    return broken

def cmd_refresh(a):
    st = load(); rows = {f"{r['plat']}|{r['issue_id']}": r for r in json.loads(pathlib.Path(a.stacks).read_text())}
    t0 = time.time(); end = t0 + a.budget; bad = [e for e in pool(lambda rec: share(rec, end), [v for v in st.values() if not v.get("shared")]) if e]
    notes = fetch_notes([k for k, v in st.items() if not v.get("gone") or k in rows], 120); todo = []
    for k, rec in st.items():
        r = rows.get(k); parts = {}
        if r and int(r["last"]["t"]) > rec["last_t"]: parts["info"] = sec_info(r)
        if r and stack_vk(r) > rec["stack_vk"]: parts["stack"] = sec_stack(r)
        if k in notes and notes_sig(*notes[k]) != rec["notes_sig"]: parts["notes"] = sec_notes(*notes[k])
        if parts: todo.append((k, parts))
    def one(x):
        k, parts = x
        if time.time() > end: return "超过时间上限，下次再更新"
        try: replace(st[k]["token"], parts)
        except (LarkError, ET.ParseError) as e: return f"{k.split('|')[1][:8]}：{e}"
    done = 0
    for (k, parts), err in zip(todo, pool(one, todo)):
        if err: bad.append(err); continue
        rec, r = st[k], rows.get(k)
        if "info" in parts: rec["last_t"] = int(r["last"]["t"])
        if "stack" in parts: rec["stack_vk"] = stack_vk(r)
        if "notes" in parts: keep_notes(rec, *notes[k])
        save(st); done += 1
    save(st)
    log(f"  ♻️ 堆栈页更新 {done} 个，{len(st) - len(todo)} 个没有变化（{time.time() - t0:.0f}s）" + (f"；⚠️ {len(bad)} 个没更新成：{bad[0]}" if bad else ""))
    return 1 if bad else 0

def paged(*args):
    items, page = [], None
    while True:
        d = lark(*args, "--page-size", "100", *(("--page-token", page) if page else ()))
        items += d.get("items") or []; page = d.get("page_token")
        if not d.get("has_more") or not page: return items

def read_comments(rec):
    """→ (评论列表, 失败原因)。回复多的评论，列表接口只带前面一部分，has_more 为真时另取全。"""
    try:
        items = paged("drive", "+list-comments", "--url", rec["url"], "--solved-status", "all")
        for c in items:
            if c.get("has_more"): c["reply_list"] = {"replies": paged("drive", "+list-replies", "--url", rec["url"], "--comment-id", c["comment_id"])}
        return items, None
    except LarkError as e: return [], str(e)

def comment_text(rp):
    """→ (文字, 有没有带别的东西)。文档链接展开成网址；@同事之类写进 note 只剩一处空白，由调用方退回。"""
    text, other = "", False
    for x in (rp.get("content") or {}).get("elements") or []:
        if x.get("text_run"): text += x["text_run"].get("text") or ""
        elif x.get("docs_link"): text += x["docs_link"].get("url") or ""
        else: other = True
    return text, other

def reply(rec, c, said, text):
    if c.get("is_whole") or c.get("is_solved"):   # 飞书不让回复整篇评论和已解决的评论，改成另发一条整篇评论
        args, text = ("+add-comment", "--full-comment", "--doc", rec["url"]), f"关于评论「{said[:30]}…」：{text}"
    else: args = ("+add-reply", "--url", rec["url"], "--comment-id", c["comment_id"])
    lark("drive", *args, "--content", json.dumps([{"type": "text", "text": text}], ensure_ascii=False))

def unsigned(body):
    while NOTE_SIGN.search(body): body = NOTE_SIGN.sub("", body)
    return body.strip()

_names = None
def signed(body, uid):
    """末尾写明是谁写的：Crashlytics 上的作者都是同一个登录账号。名字从日报群的成员里查（机器人没有通讯录权限）。"""
    global _names
    if _names is None:
        chat = os.environ.get("CRASH_REPORT_CHAT_ID", ""); _names = {}
        if chat.startswith("oc_"):
            try: _names = {u["member_id"]: re.sub(r"[（），]", "", clean(u["name"]))[:40] for u in lark("im", "+chat-members-list", "--chat-id", chat, "--page-all").get("users") or []}
            except LarkError as e: log(f"  ⚠️ 查不到群成员的名字，署名写「飞书评论」：{e}")
    return f"{body}（{_names.get(uid) or '飞书评论'} 写）"

def write_note(plat, iid, body, uid):
    """→ (回复给同事的话, 最新的 note 或 None, 要告警的问题)。⛔ 接口回了成功就算写过：读回对不上也不写第二遍，否则每小时多一条。"""
    same = lambda ns: any(unsigned(n["body"]) == unsigned(clean(body)) for n in ns)   # 只差署名的算同一条
    ns, gone = notes_of(plat, iid)
    if not gone and same(ns): return "Crashlytics 上已经有一条一样的 note，没有重复写。", ns, None
    if gone or note_call(plat, iid, signed(body, uid)) is None: return "没有写入：Crashlytics 上已经没有这个 issue（长期没有新事件会被 Firebase 删除）。", None, None
    try: ns, why = notes_of(plat, iid)[0], "读回来找不到这条"
    except NoteError as e: ns, why = [], f"没能读回核对（{e}）"
    if same(ns): return "已写入 Crashlytics。", ns, None
    return "已提交给 Crashlytics，但没能核对是否写成，请到控制台看一眼。这条不会再自动写第二遍。", None, f"note 已提交，{why}"

def handle_comments(st, k, items, n, bad):
    """处理一页的评论。n 是计数，bad 收失败原因。"""
    rec = st[k]; plat, iid = k.split("|"); done = rec.setdefault("comments", {})
    for c in items:
        for rp in (c.get("reply_list") or {}).get("replies") or []:
            said, other = comment_text(rp); m = NOTE_CMD.match(said); rid = rp["reply_id"]; old = done.get(rid)
            # 写成过的不再处理；被退回的，同事改了评论内容才再看一次
            if not m or (old and (old["ok"] or old["at"] == rp["update_time"])): continue
            body = m[1].strip(); n["seen"] += 1
            why = ("要写成一段，不能换行" if "\n" in body else "note 里不能 @同事，只能写文字和链接" if other else None if NOTE_OK.match(body)
                   else "开头要写成「<三段版本号> <类型>：」，类型只能是：修复、归因改进（非根因修复）、观察（非根因修复）")
            if DRY: log(f"  [dry-run] {iid[:8]} " + (f"退回：{why}" if why else f"会写入：{body}")); continue
            ns = problem = None
            if why: msg = f"没有写入：{why}。例如：{NOTE_EXAMPLE}　改好这条评论，下一个整点会再处理。"; n["rejected"] += 1
            else:
                try: msg, ns, problem = write_note(plat, iid, body, rp.get("user_id"))
                except NoteError as e: bad.append(f"{iid[:8]} 写 note 失败：{e}"); continue   # 不记账，下次再来
                n["wrote"] += msg.startswith("已")
            if problem: bad.append(f"{iid[:8]} {problem}")
            done[rid] = {"ok": not why, "at": rp["update_time"]}; save(st)   # 先记账再回复：回复失败也不会写第二遍、不会每小时再报一次
            try:
                reply(rec, c, said, msg)
                if ns is not None and notes_sig(ns, False) != rec["notes_sig"]:
                    replace(rec["token"], {"notes": sec_notes(ns)}); keep_notes(rec, ns, False); save(st)
            except (LarkError, ET.ParseError) as e: bad.append(f"{iid[:8]} 评论已处理，但回复或更新页面失败：{e}")

def cmd_comments(a):
    if not NOTE_WRITE: log("  评论写回没有打开（CRASH_REPORT_ISSUE_NOTE_WRITE=1 才处理）"); return 0
    st = load(); n = {"seen": 0, "wrote": 0, "rejected": 0}; bad = []
    for k, (items, err) in zip(st, pool(read_comments, list(st.values()))):
        if err: bad.append(f"{k.split('|')[1][:8]} 读评论失败：{err}"); continue
        try: handle_comments(st, k, items, n, bad)
        except Exception as e: bad.append(f"{k.split('|')[1][:8]} 评论数据看不懂：{e!r}")   # 一页有异常数据，不能挡住后面的页
    log(f"  💬 查了 {len(st)} 页评论：要写入的 {n['seen']} 条，写成 {n['wrote']}，退回 {n['rejected']}" + (f"；⚠️ 失败 {len(bad)}：{bad[0]}" if bad else ""))
    return 1 if bad else 0


def main():
    ap = argparse.ArgumentParser(); sub = ap.add_subparsers(dest="cmd", required=True)
    p = sub.add_parser("ids"); p.add_argument("--all", action="store_true"); p.add_argument("files", nargs="*"); p.set_defaults(f=cmd_ids)
    p = sub.add_parser("create"); p.add_argument("stacks"); p.add_argument("--folder", default=""); p.add_argument("--budget", type=int, default=240); p.set_defaults(f=cmd_create)
    p = sub.add_parser("rewrite"); p.add_argument("--ledger", action="store_true"); p.add_argument("files", nargs="+"); p.set_defaults(f=cmd_rewrite)
    p = sub.add_parser("refresh"); p.add_argument("stacks"); p.add_argument("--budget", type=int, default=420); p.set_defaults(f=cmd_refresh)
    p = sub.add_parser("comments"); p.set_defaults(f=cmd_comments)
    a = ap.parse_args()
    if a.f in (cmd_ids, cmd_rewrite): return a.f(a) or 0   # 只读状态文件（save 是整份替换），不用排队
    with open(STORE.with_suffix(".lock"), "w") as lk:   # 日报投递与每小时评论检查可能同时跑；进程死了锁自动放
        end = time.time() + LOCK_WAIT
        while True:
            try: fcntl.flock(lk, fcntl.LOCK_EX | fcntl.LOCK_NB); break
            except BlockingIOError:
                if time.time() > end: log(f"  ⚠️ 另一个堆栈页任务还在跑，等了 {LOCK_WAIT} 秒，本轮放弃"); return 1
                time.sleep(1)
        return a.f(a) or 0


if __name__ == "__main__":
    sys.exit(main())
