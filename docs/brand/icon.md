# Headroom icon

Headroom's icon is a white pixel monitor with a live green pulse, on a near-black tile. It belongs to the Roguelite Labs set, where each app is one familiar object in white pixels with one part lit in the app's color. Tuck, Sort, Spotlight, TestFleet and the other apps use the same style. The full set is at [roguelitelabs.xyz/brand](https://roguelitelabs.xyz/brand).

![Headroom tile at 128 px](headroom-icon-128.png)

## Colours and shapes

| Part | Value |
| --- | --- |
| Tile | `#111111`, flat, with no gradient |
| Screen and stand | `#FFFFFF` |
| Pulse | `#62D08D` |

The drawing is a 12 × 12 grid centred on a 16 × 16 tile. `GRID` in `scripts/draw-icon.py` is the source. Use a whole number of pixels per cell when resizing it. The tile is a rounded square on Tuck's grid (corner radius 196 of an 896 tile, about 22%).

## Building the app icon

`scripts/draw-icon.py` draws the tile from that grid. It writes the app icon to `Resources/Headroom.png`, the menu bar mark to `Resources/HeadroomMenu.png` and `@2x`, and `headroom-icon-512.png` and `headroom-icon-256.png` to this folder. Every master uses Tuck's macOS grid: an 896 px tile (56 px per cell) with a 196 px corner radius, centred in a 1024 px canvas and transparent outside it. Run `./scripts/build-icon.sh` on a Mac afterwards to regenerate `Resources/Headroom.icns`.

The menu bar shows `HeadroomMenu.png` (18 px) and `@2x` (36 px): a simpler monitor and pulse in black, with the screen opening transparent. The app marks it as a template image, so macOS tints it to match light and dark menu bars, as it does for Tuck and Sort. The notch, the panel, About and Welcome keep the full-colour icon.

After an icon change, re-export the images that show the app (the screenshots, the tour GIFs, and `social-preview.png`) so they show the new icon.
