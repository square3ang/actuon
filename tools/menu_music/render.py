#!/usr/bin/env python3
import subprocess
from pathlib import Path
from tempfile import TemporaryDirectory

import bass
import effects
import groove
import numpy as np
import soundfile as sf
import voices
from engine import BARS, BPM, END, SR, amp, smooth
from scipy.ndimage import maximum_filter1d
from scipy.signal import resample_poly

OUTPUT = Path(__file__).resolve().parents[2] / "assets/audio"
# At 44.1 kHz a beat is exactly 21,000 frames, so rounding happens only at the device.
RATE = 44100
FRAMES = RATE * BARS * 4 * 60 // BPM


def music():
    mix = groove.build()
    mix += bass.build()
    mix += voices.build_keys()
    mix += voices.build_pluck()
    mix += voices.build_lead()

    # Share the gain across channels to keep the stereo image steady on kick transients.
    peak = maximum_filter1d(abs(mix).max(axis=1), size=1921)
    gain = np.minimum(amp(0.15), amp(-2.08) / np.maximum(peak, 1e-9))
    gain = np.convolve(np.pad(gain, 600, mode="edge"), np.hanning(1201) / 600, mode="valid")
    mix *= gain[:, None]

    # Continue the last release under the first pluck without shortening the loop.
    pre, post = round(0.25 * SR), round(1.10 * SR)
    t = np.arange(-pre, post) / SR
    release = (1 - 0.34 * smooth((t + 0.25) / 0.28)) * (1 - smooth((t - 0.035) / 1.065))
    mix[END - pre : END + post] *= release[:, None]
    mix[:post] += mix[END : END + post]
    # Start close to a zero crossing even when playing from silence.
    start = END - 96 + abs(mix[END - 96 : END]).max(axis=1).argmin()
    return np.roll(mix[:END], -start, axis=0)


def encode(path, loop):
    # Match the previous built-in track's -19.5 LUFS without changing player settings.
    track = resample_poly(loop, RATE, SR, axis=0, padtype="wrap", window=("kaiser", 10))[:FRAMES] * amp(-3.63)
    subprocess.run(
        [
            "ffmpeg",
            "-loglevel",
            "error",
            "-f",
            "f32le",
            "-ar",
            str(RATE),
            "-ac",
            "2",
            "-i",
            "-",
            "-c:a",
            "libvorbis",
            "-q:a",
            "8",
            "-fflags",
            "+bitexact",
            "-metadata",
            "title=Actuon — Select",
            "-metadata",
            "comment=126 BPM. Percussion: Octal house-core and Sonic Pi (CC0).",
            path,
        ],
        input=track.astype("<f4").tobytes(),
        check=True,
    )
    audio, rate = sf.read(path)
    assert rate == RATE and audio.shape == (FRAMES, 2)
    assert 0.4 < abs(audio).max() < 0.65 and abs(audio[0] - audio[-1]).max() < 0.02


if __name__ == "__main__":
    with TemporaryDirectory(dir=OUTPUT) as tmp:
        stage = Path(tmp)
        effects.write(stage)
        encode(stage / "select.ogg", music())
        for path in sorted(stage.iterdir()):
            path.replace(OUTPUT / path.name)
            print(path.name)
