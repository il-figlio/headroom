# Draws Headroom's app icon: the Headroom tile from the Final duotone set, an
# activity monitor (a cream screen with a live pulse) on a dark green tile.
# The shapes were measured on the approved 128 px tile
# (docs/brand/headroom-icon-approved-128.png); coordinates are in 128-unit
# tile space. Masters use Tuck's macOS grid: an 896 px tile with a 196 px
# corner radius, centred in a 1024 canvas, transparent outside it.
# Needs Pillow (pip install pillow). Usage:
#   python3 scripts/draw-icon.py                  Resources/Headroom.png and the menu bar mark
#                                                 (Resources/HeadroomMenu.png, @2x), plus the
#                                                 512 and 256 masters in docs/brand/
#   python3 scripts/draw-icon.py tile OUT.png N   full-bleed tile at N px, to compare with the reference
# Then run scripts/build-icon.sh to regenerate Resources/Headroom.icns.
import pathlib
import sys
from PIL import Image, ImageDraw

GREEN = (46, 74, 53, 255)     # #2E4A35
CREAM = (244, 234, 218, 255)  # #F4EADA
TILE_RADIUS = 29.25
SCREEN = (14, 21.75, 113.75, 106, 13)    # outer bezel: x0, y0, x1, y1, radius
GLASS = (23, 30.75, 104.75, 90.75, 5.25)  # cut-out: x0, y0, x1, y1, radius
PULSE = [(31, 63.75), (44.75, 63.75), (52.5, 46.5), (62.5, 79.25), (71.75, 54), (78, 63.75), (97, 63.75)]
STROKE = 6.6

def draw_tile(size, supersample=8, radius=TILE_RADIUS, tile=True, mark=CREAM, cutout=GREEN):
    n = size * supersample; k = n / 128
    img = Image.new("RGBA", (n, n), (0, 0, 0, 0)); d = ImageDraw.Draw(img)
    box = lambda x0, y0, x1, y1: [x0 * k, y0 * k, x1 * k, y1 * k]
    if tile:
        d.rounded_rectangle(box(0, 0, 128, 128), radius * k, fill=GREEN)
    x0, y0, x1, y1, r = SCREEN; d.rounded_rectangle(box(x0, y0, x1, y1), r * k, fill=mark)
    x0, y0, x1, y1, r = GLASS; d.rounded_rectangle(box(x0, y0, x1, y1), r * k, fill=cutout)
    w = STROKE * k
    d.line([(x * k, y * k) for x, y in PULSE], fill=mark, width=round(w), joint="curve")
    for x, y in PULSE:  # round caps and joins
        d.ellipse([x * k - w / 2, y * k - w / 2, x * k + w / 2, y * k + w / 2], fill=mark)
    return img.resize((size, size), Image.LANCZOS)

def master(size):
    """Tuck's macOS grid: 896/1024 tile, 196/1024 corner radius, centred."""
    tile = round(size * 896 / 1024)
    canvas = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    canvas.alpha_composite(draw_tile(tile, radius=128 * 196 / 896), ((size - tile) // 2, (size - tile) // 2))
    return canvas


def menu_mark(size):
    """Black template mark for the menu bar: the screen and pulse only, the
    screen opening transparent, cropped to the mark with a little room."""
    big = draw_tile(1024, tile=False, mark=(0, 0, 0, 255), cutout=(0, 0, 0, 0))
    x0, y0, x1, y1 = big.getbbox()
    side = max(x1 - x0, y1 - y0) + 32
    square = Image.new("RGBA", (side, side), (0, 0, 0, 0))
    square.alpha_composite(big.crop((x0, y0, x1, y1)), ((side - (x1 - x0)) // 2, (side - (y1 - y0)) // 2))
    return square.resize((size, size), Image.LANCZOS)


if __name__ == "__main__":
    root = pathlib.Path(__file__).resolve().parent.parent
    if len(sys.argv) > 1 and sys.argv[1] == "tile":
        draw_tile(int(sys.argv[3])).save(sys.argv[2])
    else:
        master(1024).save(root / "Resources/Headroom.png")
        for size in (512, 256):
            master(size).save(root / f"docs/brand/headroom-icon-{size}.png")
        for size, suffix in ((18, ""), (36, "@2x")):
            menu_mark(size).save(root / f"Resources/HeadroomMenu{suffix}.png")
