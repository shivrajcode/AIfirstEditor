#!/usr/bin/env python3
"""Makes the web copies of docs/screenshots for the download page. Run it after changing a screenshot.

    python3 scripts/site-images.py      # needs Pillow: python3 -m pip install Pillow

Writes site/img and updates the width and height of each picture in site/index.html.
"""
import pathlib
import re

from PIL import Image

root = pathlib.Path(__file__).resolve().parent.parent
out = root / "site/img"
page = root / "site/index.html"
out.mkdir(exist_ok=True)
html = page.read_text()

for name in ("editor-with-chat", "main-window"):
    shot = Image.open(root / f"docs/screenshots/{name}.png").convert("RGB")
    for width in (2400, 1200):
        height = round(shot.height * width / shot.width)
        copy = shot.resize((width, height), Image.LANCZOS)
        path = out / f"{name}-{width}.webp"
        copy.save(path, quality=84, method=6)
        print(path.relative_to(root), f"{width}x{height}", f"{path.stat().st_size // 1000} KB")
    # The last size, 1200 wide, is the one the page names in src.
    html, n = re.subn(rf'(src="img/{name}-1200\.webp"\s+width=")\d+("\s+height=")\d+', rf"\g<1>{width}\g<2>{height}", html)
    assert n == 1, f"{name} should be on the page once, found {n}"
    if name == "editor-with-chat":
        # The picture shown when the page is shared: the top of the editor, 1200x630.
        copy.crop((0, 0, 1200, 630)).save(out / "share.jpg", quality=86, optimize=True, progressive=True)

page.write_text(html)
