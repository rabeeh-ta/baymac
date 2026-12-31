#!/usr/bin/env python3
"""Draws the outlined Baymac from the Android app (FaceView.kt) for the website and the app icon.

Writes baymac-codex/assets/robot.svg and robot-peek.svg, and the Android launcher's foreground.
"""
from math import cos, pi, sin
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
INK, SKIN, SHADE, WARM = "#0B0B0B", "#96C4FF", "#5B8FE0", "#FFD071"
T = 2.2  # outline; one unit is 1/100 of the robot's size


class Art:
    def __init__(self): self.shapes = []
    def path(self, d, fill=None, stroke=INK, width=T): self.shapes.append((d, fill, stroke, width))
    def disc(self, x, y, r, fill, width=T, stroke=INK):
        self.path(f"M{x-r:.2f},{y:.2f}a{r},{r} 0,1 0,{2*r} 0a{r},{r} 0,1 0,{-2*r} 0Z", fill, stroke if width else None, width)
    def box(self, l, t, r, b, c, fill, width=T):
        self.path(f"M{l+c:.2f},{t:.2f}H{r-c:.2f}A{c},{c} 0,0 1,{r:.2f} {t+c:.2f}V{b-c:.2f}A{c},{c} 0,0 1,{r-c:.2f} {b:.2f}"
                  f"H{l+c:.2f}A{c},{c} 0,0 1,{l:.2f} {b-c:.2f}V{t+c:.2f}A{c},{c} 0,0 1,{l+c:.2f} {t:.2f}Z", fill, INK if width else None, width)
    def line(self, x1, y1, x2, y2, color=INK, width=T): self.path(f"M{x1:.2f},{y1:.2f}L{x2:.2f},{y2:.2f}", None, color, width)

    def svg_body(self):
        return "".join(f'<path d="{d}" fill="{f or "none"}"' + (f' stroke="{s}" stroke-width="{w:.2f}" stroke-linecap="round" stroke-linejoin="round"' if s else "") + "/>"
                       for d, f, s, w in self.shapes)
    def vector(self):
        return "\n".join('        <path android:pathData="%s"%s%s />' % (d, f' android:fillColor="{f}"' if f else "",
            f' android:strokeColor="{s}" android:strokeWidth="{w:.2f}" android:strokeLineCap="round" android:strokeLineJoin="round"' if s else "")
            for d, f, s, w in self.shapes)


def head(art, look=(0, 0)):
    for side in (-1, 1): art.box(side*43-6, -11, side*43+6, 11, 5.5, SHADE)
    art.line(0, -19, 0, -34, INK, T*1.7); art.disc(0, -36.5, 4.2, WARM)
    art.box(-42, -21, 42, 20, 17, SKIN)
    for side in (-1, 1):
        x, y = side*17.2, -1.5
        px, py = x+look[0]*3.8, y+look[1]*3.4
        art.disc(x, y, 15.8, WARM); art.disc(x, y, 11.5, "#173A86", T*.9)
        art.disc(px, py, 7.2, "#07142F", 0)
        art.disc(px-3.4, py-3.8, 2.6, "#FFFFFF", 0); art.disc(px+3, py+3, 1.2, "#FFFFFF", 0)


def lower(art):
    for side in (-1, 1):
        l, r = side*27-10, side*27+10
        art.box(l, -33, r, 0, 7.5, "#6B4A2B")
        for i in range(5): art.line(l+2, -28+i*6.2, r-2, -28+i*6.2, INK, T*.8)
    art.box(-27, -53, 27, -10, 7, SHADE); art.box(-27, -53, 27, -40, 6, SKIN); art.box(-22.5, -36.5, 22.5, -13.5, 4, SKIN)
    for i in range(3): art.box(5+i*6, -48.5, 8.5+i*6, -44.5, 1.2, INK, 0)
    for x, y in ((-18.5, -33), (18.5, -33), (-18.5, -17)): art.disc(x, y, 1.3, INK, 0)
    art.disc(-18, -46.5, 2.6, WARM, T*.7)
    y = -21.5
    art.path(f"M13,{y+4.2}C5.5,{y-.5} 9,{y-6} 13,{y-2.2}C17,{y-6} 20.5,{y-.5} 13,{y+4.2}Z", WARM, INK, T*.7)
    neck(art, -53)


def neck(art, base):
    for i in range(4):
        y = base-14.5*(i+.5)/4
        d = f"M-7.5,{y:.2f}a7.5,2.4 0,1 0,15 0a7.5,2.4 0,1 0,-15 0Z"
        art.path(d, None, INK, T*2.1); art.path(d, None, "#B98A5A", T*.9)


def flower(art, x, y, lean):
    a = lean*pi/180
    def at(px, py): return x+px*cos(a)-py*sin(a), y+px*sin(a)+py*cos(a)
    art.line(*at(0, 10), *at(0, -24), INK, T*2.2); art.line(*at(0, 10), *at(0, -24), "#7FB069", T)
    for side in (-1, 1):
        b = side*55*pi/180
        def leaf(u, v): return at(u*cos(b)-v*sin(b), -10+u*sin(b)+v*cos(b))
        p = [leaf(0, 0), leaf(3, -3), leaf(3, -6), leaf(0, -8.5), leaf(-3, -6), leaf(-3, -3)]
        f = lambda q: f"{q[0]:.2f},{q[1]:.2f}"
        art.path(f"M{f(p[0])}C{f(p[1])} {f(p[2])} {f(p[3])}C{f(p[4])} {f(p[5])} {f(p[0])}Z", "#7FB069", INK, T*.8)
    for i in range(6): art.disc(*at(sin(i*pi/3)*6.2, -27+cos(i*pi/3)*6.2), 3.6, WARM, T*.8)
    art.disc(*at(0, -27), 3.4, "#F2954A", T*.8)


def arm(art, side, angle, length, hold=False):
    sx, sy = side*29, -37
    hx, hy = sx+side*sin(angle)*length, sy+cos(angle)*length
    if hold: flower(art, hx, hy, 10)
    art.line(sx, sy, hx, hy, INK, 8.5+T*2); art.line(sx, sy, hx, hy, SHADE, 8.5)
    art.disc(sx, sy, 5.8, SKIN)
    ux, uy = side*sin(angle), cos(angle)
    for finger in (-1, 1):
        x, y = hx+uy*finger*4, hy-ux*finger*4
        art.line(x+ux*3, y+uy*3, x+ux*8, y+uy*8, INK, 5.2+T); art.line(x+ux*3, y+uy*3, x+ux*8, y+uy*8, SKIN, 5.2-T*.4)
    art.disc(hx, hy, 5.8, SKIN)


def svg(name, view, groups):
    body = "".join(f'<g transform="{t}">{a.svg_body()}</g>' if t else a.svg_body() for a, t in groups)
    (ROOT/"baymac-codex/assets"/name).write_text(f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="{view}">{body}</svg>\n')


low, top, arms = Art(), Art(), Art()
arm(low, -1, .6, 23); lower(low); head(top, (.35, -.15)); arm(arms, 1, 2.0, 30, hold=True)
svg("robot.svg", "-62 -133 136 135", [(low, ""), (top, "translate(0 -87.500) rotate(-5)"), (arms, "")])

peek, spring = Art(), Art()
head(peek, (0, .8)); neck(spring, 34)
svg("robot-peek.svg", "-52 -44 104 78", [(spring, ""), (peek, "")])

icon = Art(); head(icon, (.2, -.1))
(ROOT/"android/app/src/main/res/drawable/ic_launcher_front.xml").write_text(f'''<!-- Drawn by assets/draw-robot.py -->
<vector xmlns:android="http://schemas.android.com/apk/res/android" android:width="108dp" android:height="108dp" android:viewportWidth="108" android:viewportHeight="108">
    <group android:translateX="54" android:translateY="59" android:scaleX=".62" android:scaleY=".62">
{icon.vector()}
    </group>
</vector>
''')
(ROOT/"assets/robot-icon.svg").write_text(f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 108 108"><rect width="108" height="108" rx="26" fill="#2F6BFF"/><g transform="translate(54 61) scale(.86)">{icon.svg_body()}</g></svg>\n')
