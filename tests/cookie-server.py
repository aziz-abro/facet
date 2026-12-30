#!/usr/bin/env python3
"""Local cookie-context fixture server. Use two loopback host names on one port."""
import json
import sys
import urllib.parse
from server import H, S


class CookieHandler(H):
    def do_GET(self):
        path = urllib.parse.urlparse(self.path).path
        if path == "/cookie/set":
            return self.reply(200, b"set", "text/plain", [
                ("Set-Cookie", "httpOnly=secret; Path=/; HttpOnly; SameSite=Strict"),
                ("Set-Cookie", "strict=one; Path=/; SameSite=Strict"),
                ("Set-Cookie", "lax=two; Path=/; SameSite=Lax"),
                ("Set-Cookie", "default=three; Path=/"),
                ("Set-Cookie", "invalid=bad; Path=/; SameSite=None"),
                ("Set-Cookie", "wrong=bad; Domain=example.org; Path=/"),
            ])
        if path == "/cookie/echo":
            return self.reply(200, json.dumps({"cookie": self.headers.get("Cookie", "")}).encode(),
                              "application/json", [
                                  ("Access-Control-Allow-Origin", self.headers.get("Origin", "null")),
                                  ("Access-Control-Allow-Credentials", "true"),
                                  ("Vary", "Origin"),
                              ])
        if path == "/cookie/nav":
            data = json.dumps(self.headers.get("Cookie", "")).replace("<", "\\u003c")
            return self.reply(200, ("<!doctype html><title>cookie navigation</title>"
                                    "<script>window.received=" + data + "</script>").encode(), "text/html")
        return super().do_GET()


if __name__ == "__main__":
    server = S(("127.0.0.1", int(sys.argv[1]) if len(sys.argv) > 1 else 0), CookieHandler)
    print(server.server_address[1], flush=True)
    server.serve_forever()
