#!/usr/bin/env python3
"""Cuts the website's pictures out of docs/screenshots. Run it after changing a screenshot.

    python3 scripts/site-images.py      # needs Pillow: python3 -m pip install Pillow

Rewrites site/img, and sets the width and height of every picture in site/index.html to its real size.
"""
import pathlib
import re

from PIL import Image

root = pathlib.Path(__file__).resolve().parent.parent
out = root / "site/img"
page = root / "site/index.html"

# name: (screenshot, part of it as left, top, right, bottom in thousandths, widths to save)
PICTURES = {
    "editor": ("editor-with-chat", (0, 0, 1000, 1000), (2200, 1400, 900)),
    "chat": ("editor-with-chat", (751, 42, 1000, 606), (548,)),
    "transcript": ("transcript", (0, 0, 748, 640), (1645, 900)),
    "transcript-small": ("transcript", (32, 42, 240, 368), (458,)),
    "captions": ("captions", (0, 0, 748, 640), (1645, 900)),
    "captions-small": ("captions", (32, 372, 232, 640), (440,)),
    "vertical": ("vertical", (32, 42, 750, 640), (1580, 900)),
    "vertical-small": ("vertical", (316, 42, 674, 640), (788,)),
    "timeline": ("transcript", (0, 647, 1000, 958), (2200, 1200)),
    "timeline-small": ("transcript", (0, 647, 484, 958), (1065,)),
    "home": ("main-window", (0, 0, 1000, 1000), (2200, 1400, 900)),
    "home-small": ("main-window", (320, 80, 822, 530), (1100,)),
    "dark": ("transcript", (0, 0, 1000, 1000), (2200, 1400, 900)),
    "light": ("light", (0, 0, 1000, 1000), (2200, 1400, 900)),
}

out.mkdir(exist_ok=True)
for old in out.iterdir():
    old.unlink()


def part(shot, box):
    # The corners outside the window are transparent; the page rounds them itself, so drop the transparency.
    image = Image.open(root / f"docs/screenshots/{shot}.webp").convert("RGB")
    w, h = image.size
    return image.crop((round(box[0] * w / 1000), round(box[1] * h / 1000), round(box[2] * w / 1000), round(box[3] * h / 1000)))


def save(image, width, path, **options):
    image = image.resize((width, round(image.height * width / image.width)), Image.LANCZOS)
    image.save(path, **options)
    print(path.relative_to(root), f"{image.width}x{image.height}", f"{path.stat().st_size / 1000:.0f} KB")


for name, (shot, box, widths) in PICTURES.items():
    for width in widths:
        save(part(shot, box), width, out / f"{name}-{width}.webp", quality=82, method=6)
save(part("editor-with-chat", (252, 123, 738, 560)), 64, out / "glow.webp", quality=70, method=6)
save(part("editor-with-chat", (0, 0, 1000, 838)), 1200, out / "share.jpg", quality=86, optimize=True, progressive=True)


def measured(tag):
    file = re.search(r'src(?:set)?="(img/[^" ]+)', tag[0])
    if not file:
        return tag[0]
    w, h = Image.open(root / "site" / file[1]).size
    return re.sub(r' width="\d*" height="\d*"', f' width="{w}" height="{h}"', tag[0])


html = re.sub(r"<(?:img|source)\b[^>]*>", measured, page.read_text())
page.write_text(html)
