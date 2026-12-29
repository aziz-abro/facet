#!/usr/bin/env python3
"""Mockbook: a made-up signed-in social site for testing Facet. Everyone and everything on it is invented; it listens on this Mac only.
It copies the *shape* of Facebook's traffic (form-encoded queries, streamed JSON lines, a push socket), not its code or branding."""
import email.parser, email.policy, http.cookies, json, os, re, secrets, sys, threading, time, urllib.parse
HERE = os.path.dirname(os.path.abspath(__file__)); sys.path.insert(0, os.path.dirname(HERE))
import struct, zlib
from server import H, S, TYPES, ROOT

USERS = {"ada": "Ada Example", "ben": "Ben Sample", "cleo": "Cleo Placeholder", "dev": "Dev Fixture", "eve": "Eve Testcase", "fay": "Fay Mockley"}
LOCK = threading.RLock(); SESS, SOCKS, KEYS, MAIL, FILES, NEWPOSTS, REACTS, SEEN = {}, {}, {}, {}, {}, [], {}, []
WORDS = "morning walk along the river found a quiet cafe with excellent pastry and spent an hour reading while the rain went past the window".split()
CHAT = {k: [{"id": f"{k}-{i}", "from": k if i % 3 else "ada", "text": f"{USERS[k].split()[0]} thread, message {i}" + (" with a longer line that has to wrap inside its bubble" if i % 5 == 0 else ""), "ts": 1766000000000 + i * 60000} for i in range(120)] for k in ("cleo", "dev", "eve")}

def text(i): n = 6 + (i * 17) % 60; return " ".join(WORDS[(i * 7 + k) % len(WORDS)] for k in range(n)).capitalize() + "."
def post(i):
    kind = ["photo", "text", "video", "album", "link", "text", "photo"][i % 7]; who = list(USERS)[1 + i % 5]
    return {"id": f"p{i}", "author": who, "name": USERS[who], "ts": f"{i + 1}h", "text": text(i), "kind": kind, "photos": [f"/photo/{i * 10 + k}.png" for k in range({"photo": 1, "album": 5}.get(kind, 0))], "video": "/clip.mp4" if kind == "video" else None, "likes": (i * 37) % 900, "mine": REACTS.get(f"p{i}"), "comments": (i * 11) % 40}
def picture(n, w=320, h=240):
    a, b = [(n * 37 + 40) % 256, (n * 91) % 256, (n * 53 + 90) % 256], [(n * 13) % 256, (n * 29 + 120) % 256, (n * 71) % 256]
    rows = b"".join(b"\0" + b"".join(bytes(int(p + (q - p) * ((x / w + y / h) / 2)) for p, q in zip(a, b)) for x in range(0, w, 8) for _ in range(8)) for y in range(h))
    ch = lambda t, d: struct.pack(">I", len(d)) + t + d + struct.pack(">I", zlib.crc32(t + d))
    return b"\x89PNG\r\n\x1a\n" + ch(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0)) + ch(b"IDAT", zlib.compress(rows)) + ch(b"IEND", b"")

def push(user, msg):
    with LOCK: l = list(SOCKS.get(user, []))
    for s in l:
        try:
            with s.wlock: s.ws_send(1, json.dumps(msg).encode())
        except OSError: pass
def later(sec, f, *a): t = threading.Timer(sec, f, a); t.daemon = True; t.start()

class M(H):
    def user(self):
        c = http.cookies.SimpleCookie(self.headers.get("Cookie", "")); s = SESS.get(c["sid"].value) if "sid" in c else None; return s
    def go(self, to, extra=()): self.reply(303, b"", "text/plain", [("Location", to), *extra])
    def do_GET(self):
        u = urllib.parse.urlparse(self.path); p = u.path; me = self.user()
        if self.headers.get("Upgrade", "").lower() == "websocket": return self.socket(me) if me else self.reply(403, b"", "text/plain")
        if p.startswith("/photo/"):
            k = p[7:]
            if k in FILES: return self.reply(200, FILES[k][1], FILES[k][0])
            m = re.match(r"(\d+)\.png$", k); return self.reply(200, picture(int(m[1])), "image/png", [("Cache-Control", "max-age=600")]) if m else self.reply(404, b"", "text/plain")
        if p == "/clip.mp4": return super().do_GET()
        if p.startswith("/static/"):
            f = os.path.join(HERE, os.path.basename(p))
            if not os.path.isfile(f) or f.endswith(".py"): return self.reply(404, b"", "text/plain")
            return self.reply(200, open(f, "rb").read(), TYPES.get(os.path.splitext(f)[1], "text/plain"))
        if p == "/debug/seen": return self.reply(200, json.dumps(SEEN).encode(), "application/json")  # what the server could read of encrypted chats
        if p == "/login" or not me:
            if p != "/login": return self.go("/login?next=" + urllib.parse.quote(self.path))
            return self.reply(200, open(os.path.join(HERE, "login.html"), "rb").read(), TYPES[".html"])
        boot = {"me": me["user"], "name": USERS[me["user"]], "users": USERS, "token": me["token"]}
        self.reply(200, open(os.path.join(HERE, "index.html")).read().replace("__BOOT__", json.dumps(boot).replace("<", "\\u003c")).encode(), TYPES[".html"])
    def do_POST(self):
        u = urllib.parse.urlparse(self.path); body = self.rfile.read(int(self.headers.get("Content-Length", 0))); me = self.user()
        if u.path == "/login":
            q = urllib.parse.parse_qs(body.decode()); who = q.get("user", [""])[0]
            if who not in USERS: return self.go("/login?error=1")
            sid = secrets.token_hex(16); SESS[sid] = {"user": who, "token": secrets.token_hex(8)}; to = q.get("next", ["/"])[0]
            return self.go(to if to.startswith("/") and not to.startswith("//") else "/", [("Set-Cookie", f"sid={sid}; Path=/; HttpOnly; SameSite=Lax"), ("Set-Cookie", "theme=light; Path=/")])
        if not me: return self.reply(403, b"{}", "application/json")
        if u.path == "/logout": SESS.pop(http.cookies.SimpleCookie(self.headers["Cookie"])["sid"].value, None); return self.go("/login", [("Set-Cookie", "sid=; Path=/; Max-Age=0")])
        if self.headers.get("X-Token") != me["token"]: return self.reply(400, b'{"error":"bad token"}', "application/json")
        if u.path == "/upload":
            m = email.parser.BytesParser(policy=email.policy.HTTP).parsebytes(b"Content-Type: " + self.headers["Content-Type"].encode() + b"\r\n\r\n" + body); ids = []
            for part in m.iter_parts():
                if part.get_filename(): k = f"u{len(FILES)}"; FILES[k] = (part.get_content_type(), part.get_payload(decode=True)); ids.append({"id": k, "size": len(FILES[k][1]), "name": part.get_filename()})
            return self.reply(200, json.dumps(ids).encode(), "application/json")
        if u.path == "/api/graphql": q = {k: v[0] for k, v in urllib.parse.parse_qs(body.decode()).items()}; return self.query(me["user"], q["op"], json.loads(q.get("variables", "{}")))
        self.reply(404, b"", "text/plain")
    def lines(self, items, gap=0.02):  # one JSON object per line, streamed
        self.send_response(200); self.send_header("Content-Type", "application/json; charset=utf-8"); self.send_header("Transfer-Encoding", "chunked"); self.end_headers()
        for x in items: d = (json.dumps(x) + "\n").encode(); self.wfile.write(b"%x\r\n%s\r\n" % (len(d), d)); self.wfile.flush(); time.sleep(gap)
        self.wfile.write(b"0\r\n\r\n")
    def query(self, me, op, v):
        J = lambda x: self.reply(200, json.dumps(x).encode(), "application/json")
        if op == "Feed": a = v.get("after", 0); return self.lines((NEWPOSTS[::-1] if a == 0 else []) + [post(i) for i in range(a, a + 5)])
        if op == "Comments": return J([{"id": f"{v['post']}c{i}", "name": list(USERS.values())[1 + i % 5], "text": text(i + 3), "reply": i % 3 == 2} for i in range(6)])
        if op == "React":
            REACTS[v["post"]] = v["kind"]; return J({"ok": True})
        if op == "CreatePost":
            with LOCK: p = {"id": f"n{len(NEWPOSTS)}", "author": me, "name": USERS[me], "ts": "Just now", "text": v["text"], "kind": "photo" if v["photos"] else "text", "photos": ["/photo/" + x for x in v["photos"]], "video": None, "likes": 0, "mine": None, "comments": 0}; NEWPOSTS.append(p)
            later(0.4, push, me, {"t": "notify", "id": secrets.token_hex(4), "from": "Cleo Placeholder", "text": "Cleo Placeholder commented on your post.", "to": "/"}); return J(p)
        if op == "Reels": a = v.get("after", 0); return J([{"id": f"r{i}", "name": list(USERS.values())[1 + i % 5], "text": text(i), "video": "/clip.mp4", "likes": i * 13} for i in range(a, a + 4)])
        if op == "Notifications": return J([{"id": f"s{i}", "from": n, "text": f"{n} reacted to your photo.", "to": "/", "read": i > 1} for i, n in enumerate(list(USERS.values())[1:])])
        if op == "Threads": return J([{"id": k, "name": USERS[k], "last": m[-1]["text"], "sealed": False} for k, m in CHAT.items()] + [{"id": o, "name": USERS[o], "last": "End-to-end encrypted", "sealed": True} for o in (["ben"] if me == "ada" else ["ada"])])
        if op == "Messages": m = CHAT[v["thread"]]; e = v.get("before", len(m)); a = max(0, e - 20); time.sleep(0.05); return J({"items": m[a:e], "start": a})
        if op == "SetKey": KEYS[me] = v["key"]; return J({"ok": True})
        if op == "GetKey": return J({"key": KEYS.get(v["user"])})
        self.reply(400, b'{"error":"unknown op"}', "application/json")
    def socket(self, me):
        me = me["user"]; self.wlock = threading.Lock(); self.ws_open()
        with LOCK: SOCKS.setdefault(me, set()).add(self); wait = MAIL.pop(me, [])
        push(me, {"t": "hello"}); [push(me, x) for x in wait]
        try:
            while m := self.ws_recv():
                d = json.loads(m[1]); t = d["t"]
                if t == "send":
                    th = d["thread"]; x = {"id": d["id"], "from": me, "text": d["text"], "ts": int(time.time() * 1000)}
                    with LOCK: CHAT[th].append(x)
                    push(me, {"t": "ack", "thread": th, "id": d["id"]}); later(0.15, push, me, {"t": "typing", "thread": th, "on": True}); r = {"id": secrets.token_hex(4), "from": th, "text": f"You said: {d['text']}", "ts": x["ts"] + 1}
                    def answer(th=th, r=r): CHAT[th].append(r); push(me, {"t": "typing", "thread": th, "on": False}); push(me, {"t": "message", "thread": th, "m": r}); push(me, {"t": "read", "thread": th})
                    later(0.7, answer)
                elif t == "sealed":  # relayed as is; kept only so a test can prove it is unreadable
                    SEEN.append(d["box"]); x = {"t": "sealed", "from": me, "id": d["id"], "box": d["box"]}
                    if SOCKS.get(d["to"]): push(d["to"], x)
                    else: MAIL.setdefault(d["to"], []).append(x)
                elif t == "poke": push(me, {"t": "notify", "id": secrets.token_hex(4), "from": d.get("from", "Eve Testcase"), "text": d.get("text", "Eve Testcase mentioned you in a comment."), "to": d.get("to", "/")})
                elif t == "drop": break
        except OSError: pass
        finally:
            with LOCK: SOCKS[me].discard(self)
            try: self.connection.close()
            except OSError: pass

if __name__ == "__main__":
    s = S(("127.0.0.1", int(sys.argv[1]) if len(sys.argv) > 1 else 0), M); print(s.server_address[1], flush=True); s.serve_forever()
