# Actuon — Select

The player embeds `assets/audio/select.ogg` and seven FLAC effects. Normal
builds use the checked-in files. To change the sounds, run from the repo root:

```sh
python3 tools/menu_music/render.py
blood test packages/client -k 'menu music' -k 'menu effects'
blood build actuon_client.main --release -o actuon
```

The offline renderer replaces all eight files. The release mix used Python
3.14.10, NumPy 2.4.6, SciPy 1.18.0, SoundFile 0.14.0 and FFmpeg 9.1 with
libvorbis. See the [build instructions](../../README.md#quick-start) for the
player's native dependencies.

The loop runs for 36 bars of 4/4 at 126 BPM. Positions and note lengths are
in sixteenths starting at zero. Edit `notes.py` for the keyboard, pluck and
lead parts, `voices.py` for their synths, `bass.py` for the bass and slides,
and `groove.py` for percussion. `effects.py` uses the same instruments for
move, adjust, start, clear and fail. Confirm and back combine two different
switch recordings with the low end of the soft snare.

`render.py` wraps the last 1.1 seconds of decay under the first bar and
resamples the 48 kHz mix to 44.1 kHz. At that rate the loop is exactly
3,024,000 stereo frames. Its loudness is −19.5 LUFS. Effects stay at 48 kHz.

[Sample manifest](samples/samples_used.json) lists the source URLs, licenses
and SHA-256 hashes for the 14 percussion samples and two switch recordings.
The switch hashes refer to the WAV files inside the archive. See [credits](../../docs/licenses.md).
