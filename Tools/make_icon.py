"""Generates the app icon (original artwork) into an asset catalog. Pure standard library."""
import json, math, os, struct, zlib

SIZE = 1024
OUT = os.path.join("Sources", "Assets.xcassets")
ICON_DIR = os.path.join(OUT, "AppIcon.appiconset")


def rrect(px, py, cx, cy, hx, hy, r):
    qx = abs(px - cx) - (hx - r)
    qy = abs(py - cy) - (hy - r)
    ox, oy = max(qx, 0.0), max(qy, 0.0)
    return math.hypot(ox, oy) + min(max(qx, qy), 0.0) - r


def tri(px, py, pts):
    # signed distance (approx) for a convex, clockwise-or-not triangle
    area = (pts[1][0]-pts[0][0])*(pts[2][1]-pts[0][1]) - (pts[2][0]-pts[0][0])*(pts[1][1]-pts[0][1])
    sign = 1.0 if area > 0 else -1.0
    d = -1e9
    for i in range(3):
        ax, ay = pts[i]
        bx, by = pts[(i + 1) % 3]
        ex, ey = bx - ax, by - ay
        ln = math.hypot(ex, ey)
        nx, ny = ey / ln * sign, -ex / ln * sign
        d = max(d, (px - ax) * nx + (py - ay) * ny)
    return d


def cov(d):
    return min(1.0, max(0.0, 0.5 - d))


def mix(a, b, t):
    return tuple(a[i] + (b[i] - a[i]) * t for i in range(3))


TOP, BOT = (150, 95, 255), (88, 40, 200)
WHITE = (255, 255, 255)
PLAY = (110, 60, 225)
TAIL = [(300, 700), (470, 700), (270, 830)]
PLAYPTS = [(450, 360), (450, 600), (650, 480)]

rows = []
for y in range(SIZE):
    row = bytearray([0])
    base = mix(TOP, BOT, y / (SIZE - 1))
    for x in range(SIZE):
        px, py = x + 0.5, y + 0.5
        bubble = min(rrect(px, py, 512, 480, 320, 250, 110), tri(px, py, TAIL))
        c = mix(base, WHITE, cov(bubble))
        c = mix(c, PLAY, cov(tri(px, py, PLAYPTS)) * cov(bubble + 30))
        row += bytes(int(round(v)) for v in c)
    rows.append(bytes(row))


def chunk(tag, data):
    body = tag + data
    return struct.pack(">I", len(data)) + body + struct.pack(">I", zlib.crc32(body) & 0xFFFFFFFF)


png = b"\x89PNG\r\n\x1a\n"
png += chunk(b"IHDR", struct.pack(">IIBBBBB", SIZE, SIZE, 8, 2, 0, 0, 0))
png += chunk(b"IDAT", zlib.compress(b"".join(rows), 9))
png += chunk(b"IEND", b"")

os.makedirs(ICON_DIR, exist_ok=True)
with open(os.path.join(ICON_DIR, "icon.png"), "wb") as f:
    f.write(png)
with open(os.path.join(ICON_DIR, "Contents.json"), "w") as f:
    json.dump({"images": [{"filename": "icon.png", "idiom": "universal",
                           "platform": "ios", "size": "1024x1024"}],
               "info": {"author": "xcode", "version": 1}}, f, indent=2)
with open(os.path.join(OUT, "Contents.json"), "w") as f:
    json.dump({"info": {"author": "xcode", "version": 1}}, f, indent=2)
print("icon written")
