#!/usr/bin/env python3
"""The app icon for Linux, as an SVG: the same numbers as packaging/make-icon.swift draws on the Mac
(the Enso in the brand gradient with three coral dots, Bocka's staircase and brush tick inside the ring,
on a sheet of recycled paper). No image file is checked in; the install runs this.

    python3 packaging/linux/make-icon.py com.xyntetik.bocka.svg
"""
import math
import sys

SIZE = 512.0
MARGIN = SIZE * 0.09
BOX = SIZE - 2 * MARGIN
RADIUS = BOX * 0.225
MARK = BOX * 0.62
ORIGIN = MARGIN + (BOX - MARK) / 2
SCALE = MARK / 100
DOTS = [(70.5, 14.9, 5.4, "FF7A5C"), (77.8, 9.2, 2.7, "FF9A80"), (82.6, 4.8, 1.6, "FFBBA8")]


def point(x, y):
    return ORIGIN + x * SCALE, ORIGIN + y * SCALE


def flecks():
    """The fibre flecks, from the Mac's fixed seed, so both platforms get the same sheet."""
    state = 0x9E3779B97F4A7C15

    def nxt():
        nonlocal state
        state = (state * 6364136223846793005 + 1442695040888963407) & 0xFFFFFFFFFFFFFFFF
        return (state >> 33) / float(1 << 31)

    out = []
    for _ in range(220):
        x, y = MARGIN + nxt() * BOX, MARGIN + nxt() * BOX
        long, wide = (0.8 + nxt() * 2.2) * SIZE / 100, (0.5 + nxt() * 0.6) * SIZE / 100
        alpha = 0.06 + nxt() * 0.1
        out.append('<ellipse cx="%.2f" cy="%.2f" rx="%.2f" ry="%.2f" fill="#6B5E48" fill-opacity="%.3f"/>'
                   % (x + long / 2, y + wide / 2, long / 2, wide / 2, alpha))
    return "\n".join(out)


def enso():
    """From the upper left (245 degrees) the long way round to the upper right (300), a degree at a time."""
    points = []
    for degrees in range(245, -61, -1):
        a = math.radians(degrees)
        points.append("%.2f,%.2f" % point(50 + 40 * math.cos(a), 50 + 40 * math.sin(a)))
    return " ".join(points)


def taper_path(f, t):
    fx, fy, fw = f
    tx, ty, tw = t
    a = math.atan2(ty - fy, tx - fx)
    steps = 24
    pts = []
    for i in range(steps + 1):
        angle = a - math.pi / 2 + math.pi * i / steps
        pts.append(point(tx + (tw / 2) * math.cos(angle), ty + (tw / 2) * math.sin(angle)))
    for i in range(steps + 1):
        angle = a + math.pi / 2 + math.pi * i / steps
        pts.append(point(fx + (fw / 2) * math.cos(angle), fy + (fw / 2) * math.sin(angle)))
    d = "M%.2f,%.2f " % pts[0] + " ".join("L%.2f,%.2f" % p for p in pts[1:]) + " Z"
    return '<path d="%s" fill="#14609F"/>' % d


def svg():
    g0, g1 = point(10, 0)[0], point(90, 0)[0]
    s1 = point(24.0, 27.5)
    s2 = point(32.0, 40.5)
    parts = [
        '<svg xmlns="http://www.w3.org/2000/svg" width="%d" height="%d" viewBox="0 0 %d %d">' % (SIZE, SIZE, SIZE, SIZE),
        "<defs>",
        '<linearGradient id="paper" x1="0" y1="0" x2="1" y2="1"><stop offset="0" stop-color="#F1EDE3"/>'
        '<stop offset="1" stop-color="#E3DED1"/></linearGradient>',
        '<linearGradient id="teal" gradientUnits="userSpaceOnUse" x1="%.2f" y1="0" x2="%.2f" y2="0">'
        '<stop offset="0" stop-color="#159A89"/><stop offset="1" stop-color="#2FD0B9"/></linearGradient>' % (g0, g1),
        '<clipPath id="sheet"><rect x="%.2f" y="%.2f" width="%.2f" height="%.2f" rx="%.2f"/></clipPath>'
        % (MARGIN, MARGIN, BOX, BOX, RADIUS),
        '<filter id="shadow" x="-10%%" y="-10%%" width="120%%" height="120%%"><feDropShadow dx="0" dy="%.2f" '
        'stdDeviation="%.2f" flood-color="#000000" flood-opacity="0.35"/></filter>' % (SIZE * 0.012, SIZE * 0.015),
        "</defs>",
        '<rect x="%.2f" y="%.2f" width="%.2f" height="%.2f" rx="%.2f" fill="#ECE7DB" filter="url(#shadow)"/>'
        % (MARGIN, MARGIN, BOX, BOX, RADIUS),
        '<g clip-path="url(#sheet)">',
        '<rect x="%.2f" y="%.2f" width="%.2f" height="%.2f" fill="url(#paper)"/>' % (MARGIN, MARGIN, BOX, BOX),
        flecks(),
        '<polyline points="%s" fill="none" stroke="url(#teal)" stroke-width="%.2f" stroke-linecap="round" '
        'stroke-linejoin="round"/>' % (enso(), 9 * SCALE),
        '<rect x="%.2f" y="%.2f" width="%.2f" height="%.2f" rx="%.2f" fill="#14609F" fill-opacity="0.45"/>'
        % (s1[0], s1[1], 24.0 * SCALE, 9.5 * SCALE, 2.5 * SCALE),
        '<rect x="%.2f" y="%.2f" width="%.2f" height="%.2f" rx="%.2f" fill="#14609F" fill-opacity="0.70"/>'
        % (s2[0], s2[1], 24.0 * SCALE, 9.5 * SCALE, 2.5 * SCALE),
        taper_path((40.5, 57.0, 4.8), (49.0, 67.5, 7.4)),
        taper_path((49.0, 67.5, 7.4), (70.5, 43.0, 2.4)),
    ]
    for x, y, r, color in DOTS:
        cx, cy = point(x, y)
        parts.append('<circle cx="%.2f" cy="%.2f" r="%.2f" fill="#%s"/>' % (cx, cy, r * SCALE, color))
    parts += ["</g>", "</svg>", ""]
    return "\n".join(parts)


if __name__ == "__main__":
    target = sys.argv[1] if len(sys.argv) > 1 else "com.xyntetik.bocka.svg"
    with open(target, "w") as f:
        f.write(svg())
    print("wrote %s" % target)
