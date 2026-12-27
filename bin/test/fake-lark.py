#!/usr/bin/env python3
"""假 lark-cli（fn-issue-pages.sh 用）：把飞书文档存在 $FAKE_LARK/docs/<token>.xml，每次调用记一行进 $FAKE_LARK/log。
$FAKE_LARK/fail 里每行一个子串，命令行（含正文）里出现就报错；noop 里的子串命中则回 ok:true + result=failed（F41）。
评论放在 $FAKE_LARK/comments/<token>.json；某条评论的全部回复放在 comments/<评论 id>.replies.json。"""
import json, os, pathlib, re, sys
D = pathlib.Path(os.environ["FAKE_LARK"]); a = sys.argv[1:]
if a[:1] == ["--profile"]: a = a[2:]
opt = lambda k: a[a.index(k) + 1] if k in a else ""
c = opt("--content"); c = open(c[1:]).read() if c.startswith("@") else c
tok = lambda s: s.rsplit("/", 1)[-1]
line = " ".join(a) + " " + c.replace("\n", "\\n")
with open(D / "log", "a") as f: f.write(line + "\n")
hit = lambda n: (D / n).exists() and any(x and x in line for x in (D / n).read_text().split("\n"))
if hit("fail"):
    print(json.dumps({"ok": False, "error": {"message": "假的失败"}}), file=sys.stderr); sys.exit(1)
def out(d): print(json.dumps({"ok": True, "data": d}, ensure_ascii=False)); sys.exit(0)
def number(x):   # 给每个块编一个全局唯一的 id（带进程号：建页是并发的）
    seq = iter(range(1, 10 ** 6))
    return re.sub(r"<(table|h2|p|li|pre)((?: [^>]*)?)>", lambda m: f'<{m[1]} id="b{os.getpid()}n{next(seq)}"{m[2]}>', x)
cmd = " ".join(a[:3])
if cmd.startswith("docs +create"):
    t = f"doc{len(list((D / 'docs').glob('*.xml'))) + 1}x{os.getpid()}"; (D / "docs" / f"{t}.xml").write_text(number(c))
    out({"document": {"document_id": t, "url": f"https://t.larksuite.com/docx/{t}"}})
if cmd.startswith("docs +fetch"): out({"document": {"content": (D / "docs" / f"{tok(opt('--doc'))}.xml").read_text()}})
if cmd.startswith("docs +update"):
    if hit("noop"): out({"result": "failed", "warnings": ["no document changes"]})
    f = D / "docs" / f"{tok(opt('--doc'))}.xml"; s = f.read_text()
    b, e = opt("--block-id") or opt("--start-block-id"), opt("--block-id") or opt("--end-block-id")
    m1 = re.search(rf'<(\w+) id="{b}"', s); m2 = re.search(rf'<(\w+) id="{e}"', s); i, j = m1.start(), s.index(f"</{m2[1]}>", m2.start()) + len(m2[1]) + 3
    if m2[1] == "li": j = s.index("</ul>", j) + 5
    f.write_text(s[:i] + number(c) + s[j:]); out({"result": "success"})
if cmd.startswith("drive +list-comments"):
    f = D / "comments" / f"{tok(opt('--url'))}.json"; out({"items": json.loads(f.read_text()) if f.exists() else [], "has_more": False})
if cmd.startswith("im +chat-members-list"): out({"users": [{"member_id": "ou_1", "name": "王 小明（iOS）"}], "bots": []})
if cmd.startswith("drive +list-replies"): out({"items": json.loads((D / "comments" / f"{opt('--comment-id')}.replies.json").read_text()), "has_more": False})
out({})
