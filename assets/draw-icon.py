"""Draws Baymac's app icon: a soft white robot head on Parra's pixel-metal tile.

    python3 assets/draw-icon.py assets/logo-source.jpg   # then: python3 assets/make-icons.py

The tile's metal bezel is taken from assets/tile.png (Parra's icon, so the two apps match);
its dark interior with rays and the robot are drawn here. Original artwork.
"""
import math
import os
import sys
from PIL import Image, ImageChops, ImageDraw, ImageFilter

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SS = 4                      # supersampling for the robot
N = 1024 * SS


def s(v):
    return int(round(v * SS))


def vgrad(w, h, top, bottom):
    g = Image.new("RGB", (1, h))
    for y in range(h):
        t = y / max(1, h - 1)
        g.putpixel((0, y), tuple(int(top[i] + (bottom[i] - top[i]) * t) for i in range(3)))
    return g.resize((w, h))


def mask_rr(box, r, size=(N, N), scale=SS):
    m = Image.new("L", size, 0)
    ImageDraw.Draw(m).rounded_rectangle([int(round(v * scale)) for v in box], radius=int(round(r * scale)), fill=255)
    return m


def blur(m, px, scale=SS):
    return m.filter(ImageFilter.GaussianBlur(px * scale))


# 1. The tile: Parra's bezel, with a freshly drawn interior (its microphone removed).
tile = Image.open(os.path.join(ROOT, "assets", "tile.png")).convert("RGBA")   # 1024 x 1024, Parra's layout
inner = (154, 130, 868, 884)                       # the dark area inside the bezel
cx, cy = (inner[0] + inner[2]) / 2, (inner[1] + inner[3]) / 2
interior = Image.new("RGB", (1024, 1024), (27, 28, 32))
rays = Image.new("L", (1024, 1024), 0)
d = ImageDraw.Draw(rays)
for i in range(28):
    a0 = i * 2 * math.pi / 28
    a1 = a0 + math.pi / 28
    d.polygon([(cx, cy), (cx + 900 * math.cos(a0), cy + 900 * math.sin(a0)), (cx + 900 * math.cos(a1), cy + 900 * math.sin(a1))], fill=255)
interior = Image.composite(Image.new("RGB", (1024, 1024), (40, 42, 47)), interior, blur(rays, 1.2, 1))
# Darker towards the bezel, like a recessed panel.
vignette = Image.new("L", (1024, 1024), 0)
ImageDraw.Draw(vignette).rounded_rectangle([inner[0] + 70, inner[1] + 70, inner[2] - 70, inner[3] - 70], radius=120, fill=255)
vignette = blur(vignette, 70, 1)
interior = Image.composite(interior, Image.new("RGB", (1024, 1024), (14, 15, 17)), vignette)
inner_mask = mask_rr(inner, 140, (1024, 1024), 1)
tile.paste(interior, (0, 0), inner_mask)

# 2. The robot, drawn at 4x on its own layer.
robot = Image.new("RGBA", (N, N), (0, 0, 0, 0))


def fill(mask, colour_or_image, layer=None):
    layer = layer or robot
    src = colour_or_image if isinstance(colour_or_image, Image.Image) else Image.new("RGBA", (N, N), colour_or_image)
    layer.paste(src, (0, 0), mask)


head = (262, 360, 762, 760)
R = 150
fill(blur(mask_rr((head[0] + 10, head[1] + 60, head[2] - 10, head[3] + 50), R), 34).point(lambda v: int(v * 0.6)), (0, 0, 0, 255))
for x0 in (212, 732):                                                        # ear pods
    fill(mask_rr((x0, 500, x0 + 80, 640), 34), vgrad(N, N, (214, 218, 224), (170, 176, 186)).convert("RGBA"))
stem = Image.new("L", (N, N), 0)                                             # antenna
ad = ImageDraw.Draw(stem)
w = 30
ad.rounded_rectangle([s(512 - w / 2), s(250), s(512 + w / 2), s(380)], radius=s(w / 2), fill=255)
ad.rounded_rectangle([s(440), s(250), s(512 + w / 2), s(250 + w)], radius=s(w / 2), fill=255)
fill(stem, vgrad(N, N, (236, 238, 242), (196, 201, 210)).convert("RGBA"))
tip = Image.new("L", (N, N), 0)
ImageDraw.Draw(tip).ellipse([s(412), s(236), s(470), s(294)], fill=255)
fill(tip, vgrad(N, N, (240, 242, 245), (194, 199, 208)).convert("RGBA"))
hm = mask_rr(head, R)                                                        # head: satin, not glossy
fill(hm, vgrad(N, N, (242, 243, 246), (210, 214, 221)).convert("RGBA"))
edge = ImageChops.subtract(hm, blur(mask_rr((head[0] + 20, head[1] - 30, head[2] - 20, head[3] - 40), R), 30))
fill(edge.point(lambda v: int(v * 0.4)), (150, 157, 170, 255))
sheen = Image.new("L", (N, N), 0)
ImageDraw.Draw(sheen).ellipse([s(310), s(370), s(714), s(540)], fill=255)
fill(ImageChops.multiply(blur(sheen, 60), hm).point(lambda v: int(v * 0.25)), (255, 255, 255, 255))
fill(blur(mask_rr((322, 470, 702, 680), 100), 8).point(lambda v: int(v * 0.3)), (200, 205, 214, 255))   # face plate
for ex in (430, 594):                                                        # matte eyes
    fill(mask_rr((ex - 25, 528, ex + 25, 624), 25), vgrad(N, N, (52, 56, 64), (34, 37, 43)).convert("RGBA"))
    dot = Image.new("L", (N, N), 0)
    ImageDraw.Draw(dot).ellipse([s(ex - 10), s(541), s(ex + 2), s(553)], fill=70)
    fill(blur(dot, 1.5), (255, 255, 255, 255))

# 3. The robot sits in the tile's interior, at the size it had on a full-bleed tile.
robot = robot.resize((1024, 1024), Image.LANCZOS)
scale = (inner[2] - inner[0] + 90) / 1024 * 1.27   # ears to ears, it spans most of the panel
size = int(1024 * scale)
robot = robot.resize((size, size), Image.LANCZOS)
tile.alpha_composite(robot, (int(cx - size / 2), int(cy - size / 2 + 12)))

# make-icons.py looks for the tile on white.
framed = Image.new("RGB", (1024, 1024), "white")
framed.paste(tile, (0, 0), tile)
framed.save(sys.argv[1] if len(sys.argv) > 1 else os.path.join(ROOT, "assets", "logo-source.jpg"), quality=95)
