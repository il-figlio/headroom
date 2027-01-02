# Draws Headroom's app icon and its menu bar mark.
# The app icon is a white pixel monitor with a green pulse on a near-black
# tile, from the Roguelite Labs icon set: a 12 x 12 drawing centered on a
# 16 x 16 tile. Masters use Tuck's macOS grid: an 896 px tile (56 px per cell)
# with a 196 px corner radius, centred in a 1024 canvas, transparent outside it.
# The menu bar mark is a separate vector drawing in a 128-unit square.
# Needs Pillow (pip install pillow). Usage:
#   python3 scripts/draw-icon.py                  Resources/Headroom.png and the menu bar mark
#                                                 (Resources/HeadroomMenu.png, @2x), plus the
#                                                 512 and 256 masters in docs/brand/
#   python3 scripts/draw-icon.py tile OUT.png N   full-bleed tile at N px
# Then run scripts/build-icon.sh to regenerate Resources/Headroom.icns.
import pathlib
import sys
from PIL import Image, ImageDraw

TILE = (17, 17, 17, 255)      # #111111
WHITE = (255, 255, 255, 255)
GREEN = (98, 208, 141, 255)   # #62D08D
# "#" is white, "o" is the lit pulse, "." is the tile.
GRID = (
    "############",
    "#..........#",
    "#...o......#",
    "#...oo.....#",
    "#..o.o..o..#",
    "#oo..o.o.oo#",
    "#.....oo...#",
    "#.....o....#",
    "############",
    ".....##.....",
    "...######...",
    "............",
)

# The menu bar mark, in 128-unit space.
SCREEN = (14, 21.75, 113.75, 106, 13)    # outer bezel: x0, y0, x1, y1, radius
GLASS = (23, 30.75, 104.75, 90.75, 5.25)  # cut-out: x0, y0, x1, y1, radius
PULSE = [(31, 63.75), (44.75, 63.75), (52.5, 46.5), (62.5, 79.25), (71.75, 54), (78, 63.75), (97, 63.75)]
STROKE = 6.6

def draw_tile(size, radius=3.5):
    """The tile at any size; `radius` is in cells. Use a multiple of 16 for crisp pixels."""
    cells = Image.new("RGBA", (16, 16), TILE)
    for y, row in enumerate(GRID):
        for x, cell in enumerate(row):
            if cell != ".":
                cells.putpixel((x + 2, y + 2), WHITE if cell == "#" else GREEN)
    whole = max(1, -(-size // 16)) * 16
    img = cells.resize((whole, whole), Image.NEAREST)
    if whole != size:
        img = img.resize((size, size), Image.LANCZOS)
    mask = Image.new("L", (size * 8, size * 8), 0)
    edge = size * 8
    ImageDraw.Draw(mask).rounded_rectangle([0, 0, edge - 1, edge - 1], radius * edge / 16, fill=255)
    img.putalpha(mask.resize((size, size), Image.LANCZOS))
    return img

def master(size):
    """Tuck's macOS grid: 896/1024 tile, 196/1024 corner radius, centred."""
    canvas = Image.new("RGBA", (1024, 1024), (0, 0, 0, 0))
    canvas.paste(draw_tile(896), (64, 64))
    return canvas if size == 1024 else canvas.resize((size, size), Image.LANCZOS)


def draw_mark(n):
    """The screen and pulse in black, with the screen opening transparent."""
    k = n / 128
    img = Image.new("RGBA", (n, n), (0, 0, 0, 0)); d = ImageDraw.Draw(img)
    box = lambda x0, y0, x1, y1: [x0 * k, y0 * k, x1 * k, y1 * k]
    x0, y0, x1, y1, r = SCREEN; d.rounded_rectangle(box(x0, y0, x1, y1), r * k, fill=(0, 0, 0, 255))
    x0, y0, x1, y1, r = GLASS; d.rounded_rectangle(box(x0, y0, x1, y1), r * k, fill=(0, 0, 0, 0))
    w = STROKE * k
    d.line([(x * k, y * k) for x, y in PULSE], fill=(0, 0, 0, 255), width=round(w), joint="curve")
    for x, y in PULSE:  # round caps and joins
        d.ellipse([x * k - w / 2, y * k - w / 2, x * k + w / 2, y * k + w / 2], fill=(0, 0, 0, 255))
    return img


def menu_mark(size):
    """Black template mark for the menu bar: the screen and pulse only, the
    screen opening transparent, cropped to the mark with a little room."""
    big = draw_mark(8192).resize((1024, 1024), Image.LANCZOS)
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
