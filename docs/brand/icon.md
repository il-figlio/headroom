# Headroom icon

Headroom's icon is an activity monitor: a cream screen showing a live pulse, on a dark green tile. It belongs to the Final duotone set, where each app is one familiar object drawn in solid cream on its tile, with details cut out. Tuck, the Ante apps, and the other side apps use the same style.

![Approved Headroom tile at 128 px](headroom-icon-approved-128.png)

## Colours and shapes

| Part | Value |
| --- | --- |
| Tile | `#2E4A35`, flat, with no gradient |
| Screen and pulse | `#F4EADA` (cream) |
| Screen opening | The tile green, cut out of the screen |

The tile is a rounded square with corners at about 23% of its width. The screen fills most of the tile and has a thicker bezel along the bottom. One pulse line crosses the screen as a flat baseline: a tall spike up, a deep spike down, a smaller spike up, then flat again. All of its ends and joints are rounded.

`headroom-icon-approved-128.png` is the approved tile, cut from the set's 128 px sheet. It's the reference that any full-size master must match.

## Building the app icon

The app icon comes from `Resources/Headroom.png`: a 1024 × 1024 PNG with the tile at 824 × 824, centred, and transparent outside it. To change the icon, replace that file and run `./scripts/build-icon.sh` on a Mac to regenerate `Resources/Headroom.icns`. The menu bar shows the same image at 18 pt.

After an icon change, re-export the images that show the app (the screenshots, the tour GIFs, and `social-preview.png`) so they show the new icon.
