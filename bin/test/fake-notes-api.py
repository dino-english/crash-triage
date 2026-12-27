#!/usr/bin/env python3
"""假的 Crashlytics note 接口（fn-issue-pages.sh 用）。用法：fake-notes-api.py <数据文件.json> <端口文件> [lose]
数据文件：{"<issue id>": [{"createTime":…,"body":…}]}。没有的 issue：查 note 回 200 空对象、查 issue 本身才回 404（2026-12-27 对真接口实测）。lose = 新增时回成功但不存（测「读回核对」）。
请求逐行记进 <数据文件>.log。"""
import http.server, json, pathlib, sys
DB, PORT = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2]); LOSE = sys.argv[3:] == ["lose"]


class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass

    def do(self, body=None):
        iid = self.path.split("/issues/")[1].split("/")[0]; db = json.loads(DB.read_text())
        with open(f"{DB}.log", "a") as f: f.write(json.dumps([self.command, iid, body], ensure_ascii=False) + "\n")
        listing = self.command == "GET" and "/notes" in self.path
        out, code = {"notes": db[iid]} if db.get(iid) else {}, 200 if iid in db or listing else 404
        if body is not None and code == 200:
            out = {"createTime": f"2026-12-27T03:00:{len(db[iid]):02d}Z", "body": body["body"]}
            if not LOSE: db[iid].append(out); DB.write_text(json.dumps(db, ensure_ascii=False))
        raw = json.dumps(out, ensure_ascii=False).encode()
        self.send_response(code); self.send_header("Content-Length", str(len(raw))); self.end_headers(); self.wfile.write(raw)

    def do_GET(self): self.do()
    def do_POST(self): self.do(json.loads(self.rfile.read(int(self.headers["Content-Length"]))))


s = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
PORT.write_text(str(s.server_port)); s.serve_forever()
