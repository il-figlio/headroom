# Headroom icon

Headroom's icon is an activity monitor: a cream screen showing a live pulse, on a dark green tile. It belongs to the Final duotone set, where each app is one familiar object drawn in solid cream on its tile, with details cut out. Tuck, the Ante apps, and the other side apps use the same style.

![Approved Headroom tile at 128 px](headroom-icon-approved-128.png)

## Colours and shapes

| Part | Value |
| --- | --- |
| Tile | `#2E4A35`, flat, with no gradient |
| Screen and pulse | `#F4EADA` (cream) |
| Screen opening | The tile green, cut out of the screen |

The tile is a rounded square on Tuck's grid (corner radius 196 of an 896 tile, about 22%). The screen fills most of the tile and has a thicker bezel along the bottom. One pulse line crosses the screen as a flat baseline: a tall spike up, a deep spike down, a smaller spike up, then flat again. All of its ends and joints are rounded.

`headroom-icon-approved-128.png` is the approved tile, cut from the set's 128 px sheet. It's the reference that any full-size master must match.

## Building the app icon

`scripts/draw-icon.py` draws the tile from the shapes above. It writes the app icon to `Resources/Headroom.png`, the menu bar mark to `Resources/HeadroomMenu.png` and `@2x`, and `headroom-icon-512.png` and `headroom-icon-256.png` to this folder. Every master uses Tuck's macOS grid: an 896 px tile with a 196 px corner radius, centred in a 1024 px canvas and transparent outside it. Run `./scripts/build-icon.sh` on a Mac afterwards to regenerate `Resources/Headroom.icns`.

The menu bar shows `HeadroomMenu.png` (18 px) and `@2x` (36 px): the mark alone in black, with the screen opening transparent. The app marks it as a template image, so macOS tints it to match light and dark menu bars, as it does for Tuck and Sort. The notch, the panel, About and Welcome keep the full-colour icon.

After an icon change, re-export the images that show the app (the screenshots, the tour GIFs, and `social-preview.png`) so they show the new icon.
