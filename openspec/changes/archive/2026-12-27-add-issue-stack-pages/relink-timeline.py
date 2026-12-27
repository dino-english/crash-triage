#!/usr/bin/env python3
"""一次性：把飞书台账「变更时间线」里已有的 Firebase 链接换成堆栈页链接。周报只往时间线追加、不回头改旧条目，所以上线时补这一次。

用法：CRASH_REPORT_STATE_DIR=<有 issue-pages.json 的目录> ISSUE_PAGES_LARK_PROFILE=<profile> python3 relink-timeline.py <台账 URL> [--apply]
不带 --apply 只数数。没有堆栈页的 issue 保留原链接。现状表由周报整表替换，这里不动。可以重复跑。
"""
import importlib.util, pathlib, re, sys, xml.etree.ElementTree as ET

ROOT = next(p for p in pathlib.Path(__file__).resolve().parents if (p / "bin/issue-pages.py").exists())
spec = importlib.util.spec_from_file_location("issue_pages", ROOT / "bin/issue-pages.py")
ip = importlib.util.module_from_spec(spec); spec.loader.exec_module(ip)

def body(url): return ET.fromstring("<r>" + ip.lark("docs", "+fetch", "--doc", url, "--detail", "with-ids")["document"]["content"] + "</r>")
def text(root): return ["".join(e.itertext()) for e in root if e.tag != "table"]
def xml(el):
    for e in el.iter(): e.attrib.pop("id", None)
    el.tail = None
    return ET.tostring(el, encoding="unicode")

url, apply = sys.argv[1], "--apply" in sys.argv
pages = {k: v["url"] for k, v in ip.load().items()}
root = body(url); before = text(root); todo = []; hit = miss = 0
for el in root:
    if el.tag == "table": continue
    n = 0
    for a in el.iter("a"):
        m = ip.URL_RE.fullmatch(a.get("href", ""))
        if not m: continue
        new = pages.get(f"{m[1]}|{m[2]}")
        if new: a.set("href", new); n += 1
        else: miss += 1
    if n:
        ids = [x.get("id") for x in (list(el) if el.tag in ("ul", "ol") else [el])]
        todo.append((ids[0], ids[-1], xml(el))); hit += n
print(f"可换 {hit} 处（{len(todo)} 段），没有堆栈页、保留原链接 {miss} 处")
if apply:
    for a, b, x in reversed(todo):   # 从下往上，前面的块 id 不受影响
        ip.lark("docs", "+update", "--command", "block_replace", "--doc", url, *(("--block-id", a) if a == b else ("--start-block-id", a, "--end-block-id", b)), content=x)
    after = text(body(url))
    if after != before: sys.exit("⛔ 换完后正文和之前不一致，用飞书的历史版本恢复")
    print(f"已换 {hit} 处，正文逐段一致")
