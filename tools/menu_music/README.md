# Actuon — Select

Run `python3 tools/menu_music/render.py` from the repository root to rebuild
`assets/audio/select.ogg`. Run `zig build` to embed it in the player. Normal
builds use the existing Ogg and do not need the music tools.

The render uses Python 3, NumPy, SciPy, SoundFile and FFmpeg with libvorbis.
The original mix used NumPy 2.4.6, SciPy 1.18.0 and SoundFile 0.14.0.

The score in `render.py` runs for 16 bars at 126 BPM. `voicings`, `roots`,
`pattern` and `lead` hold the harmony, bass notes, arpeggio and melody.
Positions and durations in `stabs` are in sixteenth notes. The drums enter
in bar 5 and the lead in bar 9. Note tails wrap across the loop boundary.

`samples/` contains the lossless excerpts used in the arrangement, trimmed
from [VSCO 2 Community Edition](https://github.com/sgossner/VSCO-2-CE/tree/440300901dfe9275fd84e0b7763af1f8443ae62e)
([CC0 1.0](https://creativecommons.org/publicdomain/zero/1.0/)). The filenames
retain the original sample names so longer takes can be found in that library.
