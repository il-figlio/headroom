"""Builds docs/brand/social-preview.png (1280 x 640, GitHub's social card size)
from the app icon and a panel render. Runs on macOS, which has the SF Pro
font; needs Pillow (pip install pillow).

  ./scripts/screenshots.sh /tmp/renders --screenshot-variants --screenshot-scale 2
  python3 scripts/social-preview.py /tmp/renders/menubar-panel-v1.png
"""
import pathlib
import sys

from PIL import Image, ImageDraw, ImageFilter, ImageFont

ROOT = pathlib.Path(__file__).resolve().parent.parent
W, H = 1280, 640
TOP_LEFT, BOTTOM_RIGHT = (23, 27, 38), (34, 31, 54)
TITLE = 'Headroom'
LINES = ['How much room does your Mac', 'have left? Memory pressure,',
         'disk space, and per-app memory', 'from the notch or menu bar.']
FOOTER = 'Free and open source · macOS 13+'
PANEL_BOX = (935, 40, 1216, 576)  # left, top, right, bottom


def font(size, weight):
    face = ImageFont.truetype('/System/Library/Fonts/SFNS.ttf', size)
    face.set_variation_by_name(weight)
    return face


def background():
    # Diagonal gradient from the upper left to the lower right.
    small = Image.new('RGB', (W // 8, H // 8))
    px = small.load()
    for y in range(small.height):
        for x in range(small.width):
            k = (x / small.width + y / small.height) / 2
            px[x, y] = tuple(round(a + (b - a) * k) for a, b in zip(TOP_LEFT, BOTTOM_RIGHT))
    return small.resize((W, H), Image.BICUBIC).convert('RGBA')


def panel(render):
    left, top, right, bottom = PANEL_BOX
    image = Image.open(render).convert('RGBA')
    scale = (right - left) / image.width
    image = image.resize((right - left, round(image.height * scale)), Image.LANCZOS)
    image = image.crop((0, 0, image.width, min(image.height, bottom - top)))
    mask = Image.new('L', image.size, 0)
    ImageDraw.Draw(mask).rounded_rectangle([0, 0, image.width - 1, image.height - 1], 12, fill=255)
    return image, mask


def main():
    render = pathlib.Path(sys.argv[1])
    out = pathlib.Path(sys.argv[2]) if len(sys.argv) > 2 else ROOT / 'docs/brand/social-preview.png'
    card = background()

    # The app icon, 96 px tile. Resources/Headroom.png keeps its tile at
    # 896 px inside 1024, so scale the canvas to put the tile at 96.
    icon = Image.open(ROOT / 'Resources/Headroom.png').convert('RGBA')
    size = round(96 * 1024 / 896)
    pad = round(64 * size / 1024)
    card.alpha_composite(icon.resize((size, size), Image.LANCZOS), (84 - pad, 86 - pad))

    draw = ImageDraw.Draw(card)
    draw.text((72, 328), TITLE, font=font(66, 'Bold'), fill=(255, 255, 255), anchor='ls')
    body = font(24, 'Regular')
    for i, line in enumerate(LINES):
        draw.text((72, 374 + i * 30), line, font=body, fill=(214, 216, 224), anchor='ls')
    draw.text((72, 564), FOOTER, font=font(19, 'Medium'), fill=(150, 152, 165), anchor='ls')

    image, mask = panel(render)
    left, top = PANEL_BOX[:2]
    shadow = Image.new('RGBA', (W, H), (0, 0, 0, 0))
    ImageDraw.Draw(shadow).rounded_rectangle([left - 2, top + 10, left + image.width + 2, top + image.height + 22], 18,
                                             fill=(0, 0, 0, 150))
    card.alpha_composite(shadow.filter(ImageFilter.GaussianBlur(18)))
    card.paste(image, (left, top), mask)
    card.convert('RGB').save(out)
    print(f'Wrote {out}')


if __name__ == '__main__':
    main()
