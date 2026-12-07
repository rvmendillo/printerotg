"""Draws the app icon: a document being written, feeding into a printer."""
from PIL import Image, ImageDraw
import sys

S = 1024
BLUE = (0, 150, 136)
DARK = (0, 96, 100)
img = Image.new("RGB", (S, S), BLUE)
d = ImageDraw.Draw(img)
# Soft diagonal gradient.
for y in range(S):
    t = y / S
    d.line([(0, y), (S, y)], fill=tuple(int(BLUE[i] * (1 - t) + DARK[i] * t) for i in range(3)))

# Page, folded corner.
px0, py0, px1, py1 = 292, 150, 732, 700
fold = 110
d.polygon([(px0, py0), (px1 - fold, py0), (px1, py0 + fold), (px1, py1), (px0, py1)], fill="white")
d.polygon([(px1 - fold, py0), (px1 - fold, py0 + fold), (px1, py0 + fold)], fill=(190, 228, 224))
# Pen writing a heading, then text lines.
d.rounded_rectangle([(360, 290), (560, 330)], radius=20, fill=BLUE)
d.polygon([(600, 330), (690, 240), (720, 270), (630, 360), (590, 372)], fill=(255, 167, 38))
d.polygon([(590, 372), (600, 330), (630, 360)], fill=(60, 60, 60))
for i, w in enumerate([300, 300, 240, 300, 180]):
    y = 420 + i * 52
    d.rounded_rectangle([(360, y), (360 + w, y + 22)], radius=11, fill=(170, 214, 208))

# Printer body over the bottom of the page.
d.rounded_rectangle([(170, 640), (854, 880)], radius=60, fill=(245, 247, 252))
d.rounded_rectangle([(270, 610), (754, 660)], radius=20, fill=(225, 231, 244))  # paper slot
d.rounded_rectangle([(250, 760), (774, 800)], radius=20, fill=(205, 214, 235))  # output tray
d.ellipse([(750, 690), (790, 730)], fill=(46, 204, 113))                      # ready light

img.save(sys.argv[1])
