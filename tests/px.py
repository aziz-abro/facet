#!/usr/bin/env python3
# Checks single pixels of an 8-bit RGB(A) PNG. Usage: px.py file x,y=rrggbb ...   (each channel may be off by 6)
import sys, zlib, struct
d = open(sys.argv[1], 'rb').read(); i = 8; z = b''
while i < len(d):
    n, t = struct.unpack('>I4s', d[i:i + 8]); b = d[i + 8:i + 8 + n]; i += 12 + n
    if t == b'IHDR': w, h, depth, kind = struct.unpack('>IIBB', b[:10])
    if t == b'IDAT': z += b
bpp = {2: 3, 6: 4}[kind] * depth // 8; r = zlib.decompress(z); st = w * bpp; rows = []; p = bytearray(st)
for y in range(h):
    f = r[y * (st + 1)]; c = bytearray(r[y * (st + 1) + 1:(y + 1) * (st + 1)])
    for x in range(st):
        a = c[x - bpp] if x >= bpp else 0; u = p[x]; q = p[x - bpp] if x >= bpp else 0
        if f == 1: v = a
        elif f == 2: v = u
        elif f == 3: v = (a + u) // 2
        elif f == 4: e = a + u - q; v = min((abs(e - a), 0, a), (abs(e - u), 1, u), (abs(e - q), 2, q))[2]
        else: v = 0
        c[x] = (c[x] + v) & 255
    rows.append(c); p = c
bad = 0
for s in sys.argv[2:]:
    at, want = s.split('='); x, y = map(int, at.split(',')); g = rows[y][x * bpp:x * bpp + 3] if depth == 8 else rows[y][x * bpp:x * bpp + 6:2]
    if any(abs(a - b) > 6 for a, b in zip(g, bytes.fromhex(want))): print('FAIL pixel', at, 'is', g.hex(), 'not', want); bad = 1
print('pixels: ok' if not bad else 'FAIL'); sys.exit(bad)
