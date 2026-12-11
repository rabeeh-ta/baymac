"""Draws Baymac's app icon: a soft white robot head on a dark tile. Original artwork."""
import sys
from PIL import Image, ImageDraw, ImageFilter, ImageChops

SS = 4                      # supersampling
N = 1024 * SS
def s(v): return int(round(v * SS))

def vgrad(w, h, top, bottom):
    g = Image.new("RGB", (1, h))
    for y in range(h):
        t = y / max(1, h - 1)
        g.putpixel((0, y), tuple(int(top[i] + (bottom[i] - top[i]) * t) for i in range(3)))
    return g.resize((w, h))

def mask_rr(box, r, size=(N, N)):
    m = Image.new("L", size, 0)
    ImageDraw.Draw(m).rounded_rectangle([s(v) for v in box], radius=s(r), fill=255)
    return m

def blur(m, px): return m.filter(ImageFilter.GaussianBlur(s(px)))

# Tile: charcoal with a soft top light and faint rays; make-icons.py rounds and sizes it.
canvas = vgrad(N, N, (46, 49, 55), (20, 21, 25)).convert("RGBA")
light = Image.new("L", (N, N), 0)
ImageDraw.Draw(light).ellipse([s(150), s(-250), s(874), s(560)], fill=70)
canvas = Image.composite(Image.new("RGBA", (N, N), (120, 128, 140, 255)), canvas, blur(light, 90))
rays = Image.new("L", (N, N), 0)
d = ImageDraw.Draw(rays)
import math
cx, cy = 512, 540
for i in range(24):
    a0 = i * 2 * math.pi / 24
    a1 = a0 + math.pi / 48
    d.polygon([(s(cx), s(cy)), (s(cx + 1400 * math.cos(a0)), s(cy + 1400 * math.sin(a0))),
               (s(cx + 1400 * math.cos(a1)), s(cy + 1400 * math.sin(a1)))], fill=8)
canvas = Image.composite(Image.new("RGBA", (N, N), (255, 255, 255, 255)), canvas, blur(rays, 3))

def paste_fill(base, fill_img, mask):
    return Image.composite(fill_img, base, mask)

# Head geometry
head = (262, 360, 762, 760)
R = 150

# Shadow under the robot
sh = mask_rr((head[0] + 10, head[1] + 60, head[2] - 10, head[3] + 50), R)
canvas = Image.composite(Image.new("RGBA", (N, N), (0, 0, 0, 255)), canvas, blur(sh, 34).point(lambda v: int(v * 0.55)))

# Ear pods (behind head)
for x0 in (212, 732):
    m = mask_rr((x0, 500, x0 + 80, 640), 34)
    canvas = paste_fill(canvas, vgrad(N, N, (226, 230, 236), (176, 182, 192)).convert("RGBA"), m)

# Antenna: up from the centre, bending left, with a round tip
stem = Image.new("L", (N, N), 0)
ad = ImageDraw.Draw(stem)
w = 30
ad.rounded_rectangle([s(512 - w / 2), s(250), s(512 + w / 2), s(380)], radius=s(w / 2), fill=255)
ad.rounded_rectangle([s(440), s(250), s(512 + w / 2), s(250 + w)], radius=s(w / 2), fill=255)
canvas = paste_fill(canvas, vgrad(N, N, (250, 251, 253), (200, 205, 214)).convert("RGBA"), stem)
tip = Image.new("L", (N, N), 0)
ImageDraw.Draw(tip).ellipse([s(412), s(236), s(470), s(294)], fill=255)
canvas = paste_fill(canvas, vgrad(N, N, (255, 255, 255), (196, 202, 212)).convert("RGBA"), tip)

# Head: soft white with a gentle vertical falloff
hm = mask_rr(head, R)
canvas = paste_fill(canvas, vgrad(N, N, (255, 255, 255), (214, 219, 227)).convert("RGBA"), hm)
# Inner shading at the bottom edge and a soft highlight at the top, clipped to the head
inner = ImageChops.subtract(hm, blur(mask_rr((head[0] + 20, head[1] - 30, head[2] - 20, head[3] - 40), R), 30))
canvas = Image.composite(Image.new("RGBA", (N, N), (150, 158, 172, 255)), canvas, inner.point(lambda v: int(v * 0.55)))
hl = Image.new("L", (N, N), 0)
ImageDraw.Draw(hl).ellipse([s(330), s(380), s(694), s(520)], fill=255)
hl = ImageChops.multiply(blur(hl, 40), hm)
canvas = Image.composite(Image.new("RGBA", (N, N), (255, 255, 255, 255)), canvas, hl.point(lambda v: int(v * 0.8)))

# Face plate: a subtle recessed panel
fp = mask_rr((322, 470, 702, 680), 100)
canvas = Image.composite(Image.new("RGBA", (N, N), (205, 211, 221, 255)), canvas, blur(fp, 8).point(lambda v: int(v * 0.35)))

# Eyes: matte charcoal pills, no glow
for ex in (430, 594):
    em = mask_rr((ex - 25, 528, ex + 25, 624), 25)
    canvas = paste_fill(canvas, vgrad(N, N, (52, 56, 64), (34, 37, 43)).convert("RGBA"), em)
    dot = Image.new("L", (N, N), 0)
    ImageDraw.Draw(dot).ellipse([s(ex - 11), s(540), s(ex + 3), s(554)], fill=150)
    canvas = Image.composite(Image.new("RGBA", (N, N), (255, 255, 255, 255)), canvas, blur(dot, 1.5))

out = canvas.resize((1024, 1024), Image.LANCZOS).convert("RGB")
# Pad with white so make-icons.py can find the tile
framed = Image.new("RGB", (1100, 1100), "white")
framed.paste(out, (38, 38))
framed.save(sys.argv[1], quality=95)
