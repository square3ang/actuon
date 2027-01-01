# Skins

Set `skin` in `config.json`, or in settings, to a folder. The file whose declared type matches the mode is used. Files reload
when they change, including during play.

Select a chart and press **F3**, or choose **Live Skin Settings** from Song Actions (Tab) or Shortcuts (F1).
The chart loops in autoplay without recording. Use Up/Down to select an option and Left/Right to change it.
Changes save immediately. Tab moves the panel to the other side. Esc returns to the selected chart.

UE charts (4K and 6K) can use other play skins. osu!mania uses the nearest key count when an exact section
is missing. LR2 and beatoraja skins spread the notes across the first player's key area, excluding scratch.
Decorations baked into images keep their original layout.

For the built-in play skin, open **Settings → Skin → Options** beside the key mode, or select the row and press **O**.
Use Left/Right to adjust a value. Each mode saves its own choices. Height controls move the judgment, combo, FAST/SLOW,
timing meter, judgment counts and timer in steps of 5 pixels at 720p. Negative values move up. Set a height to zero
to restore its default position. The available space limits movement near the judge line and on narrow screens.

| Format | Files | Reference |
| --- | --- | --- |
| osu!mania | `skin.ini` | `[Mania]` section for the key count |
| LR2 | `.lr2skin` (CSV) | `#INFORMATION` type, LR2 numeric ids |
| beatoraja JSON | `.json` | lr2oraja-endlessdream `JsonSkinLoader` |
| beatoraja Lua | `.luaskin` | same objects, returned from a script |

The built-in timing meter shows each hit as a vertical line colored by judgment. The triangle below marks the
average offset of the displayed hits. Lift and lane cover leave the judgment text and meter in place.

For osu!mania, **Settings → Skin → Options** lets you hide the progress pie beside accuracy and adjust the timing meter's
width, range and history. Early hits appear left of center, late hits to the right. The arrow marks the average offset.

**Writing a new skin:** there is no separate actuon format. Use the beatoraja JSON format for declarations and Lua for logic:
both already support hot reload, and they keep skins usable in other players. Lua runs sandboxed, without file access, with
only part of `os`.

What is not implemented is listed in [compat.md](compat.md).
