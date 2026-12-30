#!/usr/bin/env python3
"""Local fixture server: static files, a paged feed API with latency, byte ranges, and a WebSocket echo/push endpoint."""
import base64, hashlib, http.server, json, os, socketserver, struct, sys, time, urllib.parse
ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "fixtures")
TYPES = {".html": "text/html; charset=utf-8", ".js": "text/javascript", ".css": "text/css", ".mp4": "video/mp4", ".png": "image/png", ".wasm": "application/wasm"}

class H(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a): pass
    def reply(self, code, body, ctype, extra=()):
        self.send_response(code); self.send_header("Content-Type", ctype); self.send_header("Content-Length", str(len(body)))
        for k, v in extra: self.send_header(k, v)
        self.end_headers(); self.wfile.write(body)
    def do_GET(self):
        u = urllib.parse.urlparse(self.path); q = urllib.parse.parse_qs(u.query)
        if self.headers.get("Upgrade", "").lower() == "websocket": return self.websocket()
        if u.path == "/feed":
            time.sleep(0.03); a = int(q["after"][0]); return self.reply(200, json.dumps([{"id": i, "h": 160 + (i * 73) % 340, "video": i % 7 == 3} for i in range(a, a + 5)]).encode(), "application/json")
        if u.path.startswith("/img/"):  # a distinct 64x64 image per id
            import zlib
            n = int(u.path[5:].split(".")[0]); row = b"\0" + bytes([(n * 37) % 256, (n * 91) % 256, (n * 53) % 256]) * 64
            ch = lambda t, d: struct.pack(">I", len(d)) + t + d + struct.pack(">I", zlib.crc32(t + d))
            extra = [("Access-Control-Allow-Origin", q["acao"][0])] if "acao" in q else []
            return self.reply(200, b"\x89PNG\r\n\x1a\n" + ch(b"IHDR", struct.pack(">IIBBBBB", 64, 64, 8, 2, 0, 0, 0)) + ch(b"IDAT", zlib.compress(row * 64)) + ch(b"IEND", b""), "image/png", extra)
        if u.path == "/stream":
            self.send_response(200); self.send_header("Content-Type", "application/json"); self.send_header("Transfer-Encoding", "chunked"); self.end_headers()
            for i in range(3): d = b"part%d\n" % i; self.wfile.write(b"%x\r\n%s\r\n" % (len(d), d)); self.wfile.flush(); time.sleep(0.05)
            self.wfile.write(b"0\r\n\r\n"); return
        if u.path == "/echo": return self.reply(200, json.dumps({k.lower(): v for k, v in self.headers.items()}).encode(), "application/json", [("Access-Control-Allow-Origin", self.headers.get("Origin", "*")), ("Access-Control-Allow-Headers", "*")])
        if u.path == "/say":  # answers with whatever the query asks for: code, type, body and h.<Header>
            if (w := q.get("wait")): time.sleep(float(w[0]))
            return self.reply(int(q.get("code", ["200"])[0]), q.get("body", [""])[0].encode(), q.get("type", ["text/plain"])[0], [(k[2:], v[0]) for k, v in q.items() if k.startswith("h.")])
        p = os.path.realpath(os.path.join(ROOT, u.path.lstrip("/")))
        if not p.startswith(ROOT) or not os.path.isfile(p): return self.reply(404, b"not found", "text/plain")
        d = open(p, "rb").read(); t = TYPES.get(os.path.splitext(p)[1], "application/octet-stream"); r = self.headers.get("Range")
        if r and r.startswith("bytes="):
            a, _, b = r[6:].partition("-"); a = int(a or 0); b = min(int(b) if b else len(d) - 1, len(d) - 1)
            return self.reply(206, d[a:b + 1], t, [("Content-Range", f"bytes {a}-{b}/{len(d)}"), ("Accept-Ranges", "bytes")])
        self.reply(200, d, t, [("Accept-Ranges", "bytes")])
    def do_OPTIONS(self):
        u = urllib.parse.urlparse(self.path); q = urllib.parse.parse_qs(u.query)
        if u.path == "/say" and ("pcode" in q or any(k.startswith("p.") for k in q)):
            return self.reply(int(q.get("pcode", ["204"])[0]), b"", "text/plain", [(k[2:], v[0]) for k, v in q.items() if k.startswith("p.")])
        self.reply(204, b"", "text/plain", [("Access-Control-Allow-Origin", self.headers.get("Origin", "*")), ("Access-Control-Allow-Headers", "*"), ("Access-Control-Allow-Methods", "*")])
    def do_PUT(self):
        n = int(self.headers.get("Content-Length", 0))
        if n: self.rfile.read(n)
        u = urllib.parse.urlparse(self.path); q = urllib.parse.parse_qs(u.query)
        if u.path == "/say":
            return self.reply(int(q.get("code", ["200"])[0]), q.get("body", [""])[0].encode(), q.get("type", ["text/plain"])[0], [(k[2:], v[0]) for k, v in q.items() if k.startswith("h.")])
        if u.path == "/echo":
            return self.reply(200, json.dumps({k.lower(): v for k, v in self.headers.items()}).encode(), "application/json", [("Access-Control-Allow-Origin", self.headers.get("Origin", "*")), ("Access-Control-Allow-Headers", "*")])
        self.reply(404, b"not found", "text/plain")
    def do_POST(self):
        b = self.rfile.read(int(self.headers.get("Content-Length", 0))); self.reply(200, json.dumps({"len": len(b), "type": self.headers.get("Content-Type", ""), "body": b[:4000].decode("latin1")}).encode(), "application/json")
    def ws_open(self):
        k = base64.b64encode(hashlib.sha1((self.headers["Sec-WebSocket-Key"] + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").encode()).digest()).decode()
        self.send_response(101); self.send_header("Upgrade", "websocket"); self.send_header("Connection", "Upgrade"); self.send_header("Sec-WebSocket-Accept", k)
        if p := self.headers.get("Sec-WebSocket-Protocol"): self.send_header("Sec-WebSocket-Protocol", p.split(",")[0].strip())
        self.end_headers(); self.close_connection = True
    def ws_send(self, op, d): n = len(d); self.wfile.write(bytes([0x80 | op]) + (bytes([n]) if n < 126 else struct.pack(">BH", 126, n) if n < 65536 else struct.pack(">BQ", 127, n)) + d); self.wfile.flush()
    def ws_recv(self):
        """Next text or binary message as (op, data), or None once closed. Answers pings."""
        while True:
            h = self.rfile.read(2)
            if len(h) < 2: return None
            op, n = h[0] & 15, h[1] & 127
            if n == 126: n = struct.unpack(">H", self.rfile.read(2))[0]
            elif n == 127: n = struct.unpack(">Q", self.rfile.read(8))[0]
            m = self.rfile.read(4); d = bytes(c ^ m[i & 3] for i, c in enumerate(self.rfile.read(n)))
            if op == 8: self.ws_send(8, d); return None
            if op == 9: self.ws_send(10, d); continue
            return op, d
    def websocket(self):
        self.ws_open(); self.ws_send(1, json.dumps({"origin": self.headers.get("Origin")}).encode())
        while m := self.ws_recv(): self.ws_send(*m)

class S(socketserver.ThreadingMixIn, http.server.HTTPServer): daemon_threads = True; allow_reuse_address = True; request_queue_size = 128
if __name__ == "__main__":
    s = S(("127.0.0.1", int(sys.argv[1]) if len(sys.argv) > 1 else 0), H); print(s.server_address[1], flush=True); s.serve_forever()
