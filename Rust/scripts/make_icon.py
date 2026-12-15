"""Turn assets/icon-source.png (square art on black corners) into a macOS
app icon: rounded-rect mask, 824 px body on a 1024 canvas, soft shadow.
Writes assets/Wimm.icns. Usage: python3 scripts/make_icon.py"""
import os, subprocess, sys, tempfile
from PIL import Image, ImageDraw, ImageFilter

root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
src = Image.open(os.path.join(root, "assets/icon-source.png")).convert("RGBA")

# The art's own rounded square spans ~10..1014; crop to it so the mask hides the black corners.
src = src.crop((10, 10, 1014, 1014))
body, canvas = 824, 1024
art = src.resize((body, body), Image.LANCZOS)
mask = Image.new("L", (body, body), 0)
ImageDraw.Draw(mask).rounded_rectangle((0, 0, body - 1, body - 1), radius=int(body * 0.225), fill=255)
art.putalpha(mask)

off = (canvas - body) // 2
shadow = Image.new("RGBA", (canvas, canvas), (0, 0, 0, 0))
sm = Image.new("L", (canvas, canvas), 0)
ImageDraw.Draw(sm).rounded_rectangle((off, off + 12, off + body, off + body + 12), radius=int(body * 0.225), fill=110)
shadow.putalpha(sm.filter(ImageFilter.GaussianBlur(14)))
icon = Image.alpha_composite(shadow, Image.new("RGBA", (canvas, canvas)))
icon.alpha_composite(art, (off, off))
icon.save(os.path.join(root, "assets/icon-1024.png"))

with tempfile.TemporaryDirectory() as tmp:
    iconset = os.path.join(tmp, "Wimm.iconset")
    os.mkdir(iconset)
    for size in (16, 32, 128, 256, 512):
        for scale in (1, 2):
            px = size * scale
            name = f"icon_{size}x{size}{'@2x' if scale == 2 else ''}.png"
            icon.resize((px, px), Image.LANCZOS).save(os.path.join(iconset, name))
    subprocess.run(["iconutil", "-c", "icns", iconset, "-o", os.path.join(root, "assets/Wimm.icns")], check=True)
print("assets/Wimm.icns")
