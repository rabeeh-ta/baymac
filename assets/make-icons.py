"""Builds Baymac's app icon and menu bar glyph from one generated artwork, the way Parra's are made.

    python3 assets/make-icons.py assets/logo-source.jpg

Needs Pillow (a throwaway virtualenv is fine). Writes:
  Resources/Baymac.icns      app icon: the tile cut to its rounded shape on the macOS icon grid
                             (an 824 px body on a 1024 px canvas), every size a 256-colour palette PNG
  Resources/MenuBarIcon.png  the robot alone as a 72 px pixel-art template image (18 pt at 4x), no tile
  Resources/MenuBarIconBusy.png  the same, looking aside, shown while an agent is acting
  assets/logo.png            the 1024 px master, for the README and a site

The 16 and 32 px images go in the icns as ic04/ic05 (made by iconutil): macOS decodes PNGs in those
slots as noise on non-Retina screens. Larger sizes keep the palette PNGs, because iconutil
re-compresses them and triples the file.
"""
import os
import struct
import subprocess
import sys
import tempfile

from PIL import Image, ImageDraw

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
source = Image.open(sys.argv[1] if len(sys.argv) > 1 else os.path.join(ROOT, "assets", "logo-source.jpg")).convert("RGB")

# 1. Find the tile: everything that isn't the white page around it.
gray = source.convert("L")
not_white = gray.point(lambda v: 255 if v < 225 else 0)
tile = source.crop(not_white.getbbox())

# 2. Size it to the icon grid and cut it to a smooth rounded square, a little inside its own
#    pixelated corners so no white shows through.
BODY, CANVAS = 824, 1024
tile = tile.resize((BODY, BODY), Image.LANCZOS)
scale = 4
mask = Image.new("L", (BODY * scale, BODY * scale), 0)
ImageDraw.Draw(mask).rounded_rectangle((0, 0, BODY * scale - 1, BODY * scale - 1), radius=186 * scale, fill=255)
mask = mask.resize((BODY, BODY), Image.LANCZOS)
body = tile.convert("RGBA")
body.putalpha(mask)
master = Image.new("RGBA", (CANVAS, CANVAS), (0, 0, 0, 0))
master.paste(body, ((CANVAS - BODY) // 2, (CANVAS - BODY) // 2), body)
master.save(os.path.join(ROOT, "assets", "logo.png"), optimize=True)


def palette_png(image, path):
    """A 256-colour palette PNG that keeps soft alpha edges."""
    image.quantize(colors=256, method=Image.Quantize.FASTOCTREE, dither=Image.Dither.NONE).save(path, optimize=True)


# 3. The icns.
work = tempfile.mkdtemp()
iconset = os.path.join(work, "Baymac.iconset")
os.mkdir(iconset)
pngs = {}
for size in (16, 32, 64, 128, 256, 512, 1024):
    path = os.path.join(work, f"{size}.png")
    palette_png(master.resize((size, size), Image.LANCZOS), path)
    pngs[size] = path
names = {16: ["icon_16x16"], 32: ["icon_16x16@2x", "icon_32x32"], 64: ["icon_32x32@2x"],
         128: ["icon_128x128"], 256: ["icon_128x128@2x", "icon_256x256"],
         512: ["icon_256x256@2x", "icon_512x512"], 1024: ["icon_512x512@2x"]}
for size, list_ in names.items():
    for name in list_:
        # iconutil only needs real pixels for the small sizes it converts; full colour helps those.
        image = master.resize((size, size), Image.LANCZOS)
        image.save(os.path.join(iconset, name + ".png"))
packed = os.path.join(work, "iconutil.icns")
subprocess.run(["iconutil", "-c", "icns", iconset, "-o", packed], check=True)


def chunks(data):
    offset = 8
    while offset < len(data):
        kind, length = struct.unpack(">4sI", data[offset:offset + 8])
        yield kind, data[offset + 8:offset + length]
        offset += length


from_iconutil = dict(chunks(open(packed, "rb").read()))
order = [
    (b"ic04", from_iconutil[b"ic04"]), (b"ic05", from_iconutil[b"ic05"]),
    (b"ic11", open(pngs[32], "rb").read()), (b"ic12", open(pngs[64], "rb").read()),
    (b"ic07", open(pngs[128], "rb").read()), (b"ic13", open(pngs[256], "rb").read()),
    (b"ic08", open(pngs[256], "rb").read()), (b"ic14", open(pngs[512], "rb").read()),
    (b"ic09", open(pngs[512], "rb").read()), (b"ic10", open(pngs[1024], "rb").read()),
]
body_bytes = b"".join(struct.pack(">4sI", kind, len(data) + 8) + data for kind, data in order)
with open(os.path.join(ROOT, "Resources", "Baymac.icns"), "wb") as out:
    out.write(struct.pack(">4sI", b"icns", len(body_bytes) + 8) + body_bytes)

# 4. The menu bar glyph: the robot as a line icon, without its tile, like the other menu bar
#    icons. Drawn on a 24-unit grid with a 2-unit stroke (1.5 pt at 18 pt), at 16x and scaled
#    down to 72 px (18 pt at 4x) so the strokes stay crisp.
SCALE = 72 * 16 // 24  # pixels per unit while drawing


def draw_glyph(name, eye_shift=0.0):
    size = 24 * SCALE
    glyph = Image.new("L", (size, size), 0)
    draw = ImageDraw.Draw(glyph)
    stroke = 2 * SCALE

    def u(*points):
        return [round(v * SCALE) for v in points]

    def line(x1, y1, x2, y2):  # with round caps
        draw.line(u(x1, y1, x2, y2), fill=255, width=stroke)
        for x, y in ((x1, y1), (x2, y2)):
            draw.ellipse(u(x - 1, y - 1, x + 1, y + 1), fill=255)

    draw.rounded_rectangle(u(4, 8, 20, 20), radius=3 * SCALE, outline=255, width=stroke)  # head
    line(12, 8, 12, 4)       # antenna
    line(12, 4, 9, 4)
    line(2, 14, 4, 14)       # ears
    line(20, 14, 22, 14)
    line(9 + eye_shift, 13, 9 + eye_shift, 15)    # eyes
    line(15 + eye_shift, 13, 15 + eye_shift, 15)
    alpha = glyph.resize((72, 72), Image.LANCZOS)
    out = Image.new("RGBA", (72, 72), (0, 0, 0, 0))
    out.putalpha(alpha)
    out.save(os.path.join(ROOT, "Resources", name), optimize=True)


draw_glyph("MenuBarIcon.png")
# While an agent is acting, the eyes glance to the side, as if watching the work.
draw_glyph("MenuBarIconBusy.png", eye_shift=1.5)

for name in ("Resources/Baymac.icns", "Resources/MenuBarIcon.png", "assets/logo.png"):
    print(f"{name}: {os.path.getsize(os.path.join(ROOT, name)) // 1024} KB")
