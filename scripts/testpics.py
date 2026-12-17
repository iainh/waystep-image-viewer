"""Writes the capture script's test pictures into the folder given: a
photo-like JPEG stored sideways with EXIF orientation 6 and camera data,
a landscape PNG, and a transparent white logo (which needs the darker
background)."""
import math
import sys

from PIL import Image, ImageDraw
from PIL.TiffImagePlugin import IFDRational

out = sys.argv[1]

# A gradient landscape with a sun, stored turned a quarter
# counter-clockwise so that orientation 6 shows it upright.
w, h = 1600, 1000
img = Image.new("RGB", (w, h))
px = img.load()
for y in range(h):
    for x in range(w):
        if y < h * 0.6:
            t = y / (h * 0.6)
            px[x, y] = (int(90 + 120 * t), int(150 + 70 * t), 235)
        else:
            t = (y - h * 0.6) / (h * 0.4)
            g = int(140 - 60 * t + 20 * math.sin(x / 40))
            px[x, y] = (60, g, 50)
d = ImageDraw.Draw(img)
d.ellipse((1150, 120, 1350, 320), fill=(255, 220, 90))
d.text((60, 60), "UP", fill=(0, 0, 0))
d.rectangle((40, 40, 140, 140), outline=(200, 0, 0), width=8)
stored = img.rotate(90, expand=True)
exif = Image.Exif()
exif[0x0112] = 6
exif[0x010F] = "Canon"
exif[0x0110] = "Canon EOS R6"
ifd = exif.get_ifd(0x8769)
ifd[0x829D] = IFDRational(28, 10)
ifd[0x829A] = IFDRational(1, 250)
ifd[0x8827] = 400
ifd[0x920A] = IFDRational(35, 1)
ifd[0x9003] = "2025:07:14 18:32:05"
stored.save(f"{out}/a-photo.jpg", quality=90, exif=exif)

# A plain PNG.
png = Image.new("RGB", (640, 480), (230, 230, 240))
d = ImageDraw.Draw(png)
for i in range(8):
    d.rectangle((40 + i * 70, 100, 90 + i * 70, 380), fill=(30 * i, 120, 255 - 30 * i))
png.save(f"{out}/b-bars.png")

# A white logo on transparency.
logo = Image.new("RGBA", (400, 400), (0, 0, 0, 0))
d = ImageDraw.Draw(logo)
d.ellipse((50, 50, 350, 350), fill=(255, 255, 255, 255))
d.ellipse((130, 130, 270, 270), fill=(0, 0, 0, 0))
logo.save(f"{out}/c-logo.png")
