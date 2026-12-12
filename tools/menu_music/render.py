#!/usr/bin/env python3
import subprocess
from functools import cache
from pathlib import Path
from tempfile import TemporaryDirectory

import numpy as np
import soundfile as sf
from scipy import signal as sig

HERE = Path(__file__).resolve().parent
OUTPUT = HERE.parents[1] / "assets/audio/select.ogg"
rng = np.random.RandomState(240)
R = 44100
B = R * 60 // 126
N = B * 64
S = B // 4  # Frames per sixteenth note.


pno, arp, strings, mel, dr, bass, fx = np.zeros((7, N, 2))


def filt(x, hz, mode="low", order=2):
    return sig.sosfilt(sig.butter(order, hz, mode, fs=R, output="sos"), x, axis=0)


def put(dst, unit, x, gain, pan=0, late=0):
    i = round(unit * S + late * R) % N
    if x.ndim == 1:
        x = x[:, None]
    x = x * gain * np.sqrt([1 - pan, 1 + pan])
    dst[i : min(i + len(x), N)] += x[: N - i]
    if i + len(x) > N:
        dst[: i + len(x) - N] += x[N - i :]


def env(x, attack=0.002, release=0.06):
    t = np.arange(len(x)) / R
    return x * (np.minimum(t / attack, 1) * np.minimum((len(x) / R - t) / release, 1))[:, None]


def rnd(v):
    return rng.uniform(-v, v)


@cache
def load(name):
    x, s = sf.read(HERE / "samples" / f"{name}.flac", always_2d=True)
    assert s == R and x.shape[1] == 2, name
    return x


@cache
def pitch(name, semi):
    x = load(name)
    if semi != 0:
        x = sig.resample_poly(x, 500, round(500 * 2 ** (semi / 12)), axis=0)
    return x


def note(dst, u, n, vol, dur, kind, pan=0, late=0, rr=1, vel="mf"):
    if kind == "p":
        k = min([36, 43, 48, 55, 60, 67, 72, 79, 84, 91], key=lambda k: abs(k - n))
        name = f"UR1_{'C' if k % 12 == 0 else 'G'}{k // 12 - 1}_{vel}_RR{rr}"
    elif kind == "h":
        k = min([65, 69, 72, 76, 79, 83, 86, 89], key=lambda k: abs(k - n))
        name = f"KSHarp_{'C D EF G A B'[k % 12]}{k // 12 - 1}_mf"
    elif kind == "s":
        keys = {
            57: "susvib_A2_v1_1",
            60: "susvib_C3_v1_1",
            65: "VlnEns_susVib_F#3_v1",
            69: "VlnEns_susVib_A3_v1",
            72: "VlnEns_susVib_C4_v1",
        }
        k = min(keys, key=lambda k: abs(n - k))
        name = keys[k]
    else:
        raise ValueError(kind)
    tuning = 0.11 if kind == "h" else (-1 if kind == "s" and k == 65 else 0)
    x = pitch(name, n - k + tuning)[: int(dur * S)]
    assert len(x) == int(dur * S), f"{name} needs a longer sample"
    ref = np.std(x[: int(0.26 * R)]) if kind != "s" else np.std(x)
    x = (
        env(x, 0.18 if kind == "s" else 0.0009, min(dur * S / R * 0.53, 0.52 if kind == "s" else 0.38))
        * vol
        / max(0.00001, ref)
    )
    x = filt(x, 100 if n > 53 else 33, "high")
    put(dst, u, x, 1, pan, late)


def drum(u, name, v, d=0.24, pan=0, tune=0, late=0, hp=120):
    x = filt(pitch(name, tune)[: int(d * R)], hp, "high")
    x = env(x, 0.00025, d * 0.72)
    put(dr, u, x, v / abs(x).max(), pan, late)


def kick(u, v):
    t = np.arange(int(0.305 * R)) / R
    p = 2 * np.pi * (51 * t + 2.23 * (1 - np.exp(-70 * t)) + 0.79 * (1 - np.exp(-17 * t)))
    x = np.tanh(1.74 * np.sin(p)) * np.exp(-10 * t) * np.minimum((t[-1] - t) / 0.06, 1)
    put(dr, u, x, v)
    drum(u, "BDrumNewhit_v5_rr1_Sum", v * 0.63, 0.154, 0, 1.8, hp=98)
    drum(u, "Conga-Tap1_v1_rr2_Sum", v * 0.13, 0.036, 0, -4, hp=1350)


def slap(u, v, i, late):
    drum(u, f"Snare2-HitSN_v3_rr{i}_Sum", v * 0.79, 0.162, -0.09, -3, late, 156)
    drum(u, f"Snare2-HitNS_v3_rr{i}_Sum", v * 0.45, 0.105, 0.08, -1, late + 0.003, 185)
    drum(u, "Conga-Tap1_v1_rr1_Sum", v * 0.4, 0.098, 0.34, 0, late - 0.005, 800)
    drum(u, "Conga-Tap1_v1_rr2_Sum", v * 0.33, 0.084, -0.34, 1, late + 0.009, 990)


def low(u, n, v, d):
    t = np.arange(int(d * S)) / R
    p = 2 * np.pi * (440 * 2 ** ((n - 69) / 12) * t + 0.031 * (1 - np.exp(-35 * t)))
    x = np.sin(p) + (0.46 * np.sin(2 * p) + 0.18 * np.sin(3 * p) + 0.08 * np.sin(6 * p)) * np.exp(-5 * t)
    x *= np.minimum(1, t / 0.007) * np.minimum(1, (t[-1] - t) / 0.049) * np.exp(-1.67 * t)
    put(bass, u, x, v, late=0.004)
    note(bass, u, n, 0.015 * v, d, "p", late=0.011)


voicings = [[57, 64, 69, 72], [53, 60, 65, 69], [55, 60, 64, 67], [55, 62, 67, 71]]
roots = [33, 29, 36, 31]
pattern = [0, 2, 3, 1, 2, 3, 0, 2, 1, 3, 2, 0, 3, 1, 2, 3]
# MIDI pitches in beats; zero is a rest.
lead = (
    [76, 0, 72, 0, 0, 69, 0, 72]
    + [72, 0, 0, 69, 0, 65, 0, 0]
    + [79, 0, 76, 0, 0, 72, 0, 76]
    + [74, 0, 0, 71, 0, 67, 0, 0]
)
stabs = [
    [(0, 7.8, 1), (6, 4, 0.53), (10, 4, 0.72), (16, 6.1, 0.86), (22, 4, 0.68), (26, 4, 0.47)],
    [
        (0, 6.2, 0.94),
        (3, 2, 0.42),
        (6, 7, 0.73),
        (13, 3.4, 0.62),
        (16, 5.8, 0.85),
        (22, 5.1, 0.71),
        (28, 4.7, 0.84),
    ],
    [
        (0, 5, 1),
        (3, 3.2, 0.53),
        (6, 6, 0.9),
        (10, 4, 0.79),
        (13, 3, 0.59),
        (16, 5.3, 0.86),
        (19, 2, 0.57),
        (22, 5, 0.84),
        (26, 3, 0.62),
        (28, 5, 0.74),
    ],
    [
        (0, 4.7, 0.96),
        (3, 3, 0.57),
        (6, 5, 0.87),
        (10, 3, 0.73),
        (13, 3.1, 0.54),
        (16, 6.2, 0.88),
        (22, 5.9, 0.77),
    ],
]
for i in range(8):
    chord = voicings[i % 4]
    root = roots[i % 4]
    u = i * 32
    for j, (pos, dur, weight) in enumerate(stabs[i % 4] if i < 4 or i == 7 else stabs[2]):
        if i == 3 and pos == 22:
            dur = 11.4
        if i == 7 and pos == 22:
            dur = 8.5
        if i == 4:
            dur += 1.15
        for a, n in enumerate(chord):
            if j % 3 == 1 and a in [0, 3]:
                continue
            if i >= 4 and a == 3 and j % 2 == 0:
                continue
            note(
                pno,
                u + pos,
                n,
                0.036 * weight * (1 + rnd(0.12)),
                dur,
                "p",
                (a - 1.5) * 0.128,
                late=0.004 * a + rnd(0.007),
                rr=1 + (i + j + a) % 2,
                vel="pp" if weight < 0.68 or i == 0 else "mf",
            )
    for j in range(32):
        strength = [1, 0.5, 0.78, 0.38, 0.64, 0.86, 0.48, 0.61, 0.82, 0.42, 0.86, 0.3, 0.72, 0.4, 0.76, 0.45][
            j % 16
        ]
        if (i in [3, 7] and j > 25) or (i >= 4 and j % 8 in (0, 1, 5)):
            continue
        if 25 <= u + j < 48:
            strength = max(strength, 0.59) * 1.17
        # The five added pickup notes must not shift the timing of the rest of the take.
        if i == 1 and j == 11:
            arp_state = rng.get_state()
        if i > 3:
            strength *= 0.49
        n = chord[pattern[j % 16]]
        note(
            arp,
            u + j,
            n + 12,
            0.024 * strength,
            2.9 + rnd(0.45),
            "h",
            -0.38 + 0.15 * pattern[j % 16],
            0.004 + rnd(0.005) + 0.006 * (j % 2),
        )
        if j % 4 in (0, 2) or j in (5, 13, 19):
            note(
                arp,
                u + j,
                n + 24,
                0.009 * strength,
                2.5,
                "p",
                0.39,
                0.011 + rnd(0.005),
                vel="pp",
                rr=1 + (j // 4) % 2,
            )
        elif 29 <= u + j < 48:
            note(arp, u + j, n + 24, 0.006 * strength, 2.5, "p", 0.39, 0.010, vel="pp", rr=1 + (j // 4) % 2)
        if i == 1 and j == 15:
            rng.set_state(arp_state)
    if i == 3:
        for a, n in enumerate(chord):
            note(
                pno,
                u + 28,
                n,
                0.023 if a in (1, 3) else 0.017,
                6.1,
                "p",
                (a - 1.5) * 0.128,
                late=0.004 * a,
                rr=1 + a % 2,
                vel="pp",
            )
        for j in (26, 28, 30):
            n = chord[pattern[j % 16]]
            note(arp, u + j, n + 12, 0.014 if j == 26 else 0.010, 4.6, "h", -0.19, 0.004)
            note(arp, u + j, n + 24, 0.005, 3.8, "p", 0.39, 0.010, vel="pp", rr=1 + (j // 4) % 2)
    if i == 7:
        for a, n in enumerate(chord):
            note(
                pno,
                u + 28,
                n,
                0.021 if a == 1 else 0.016,
                5.95 - 0.34 * a,
                "p",
                (a - 1.5) * 0.128,
                0.004 * a,
                rr=1 + a % 2,
                vel="pp",
            )
        for j, weight in enumerate([0.66, 0.5, 0.74, 0.46, 0.91, 0.64, 0.93, 0.62], 24):
            p = pattern[j % 16]
            n = chord[p]
            note(arp, u + j, n + 12, 0.024 * weight, 3.18, "h", -0.38 + 0.15 * p, 0.004 + 0.006 * (j % 2))
            if j % 2 == 0 or j == 29:
                note(arp, u + j, n + 24, 0.009 * weight, 2.75, "p", 0.39, 0.011, vel="pp", rr=1 + (j // 4) % 2)
    for a, n in enumerate(chord):
        if i == 0 and a > 1:
            continue
        if i == 7 and a == 3:
            continue
        start = [14, 5, 0, 0, 0, 3, 0, 0][i] + 2 * a
        note(
            strings,
            u + start,
            n,
            0.011 if i < 3 else 0.016,
            32.7 - start + (2 if i == 7 else 0),
            "s",
            [-0.34, 0.26, -0.28, 0.44][a],
            late=-0.13,
        )
    if i == 0:
        low(u, root, 0.184, 7.86)
        low(u + 8, root, 0.133, 5.75)
        low(u + 16, root, 0.137, 7.4)
        low(u + 26, root + 7, 0.102, 3.4)
    elif i == 1:
        low(u, root, 0.178, 11.2)
        low(u + 16, root, 0.137, 7.4)
        low(u + 26, root + 7, 0.102, 3.4)
    else:
        for pos, trans, v, d in [
            (0, 0, 1, 5.8),
            (6, 0, 0.86, 3.6),
            (10, 7, 0.65, 2.6),
            (13, 12, 0.5, 2.2),
            (16, 0, 0.92, 5.9),
            (22, 0, 0.87, 3.5),
            (26, 7, 0.64, 1.7),
            (28, 0, 0.75, 3.6),
        ]:
            if i == 7 and pos == 26:
                v = 0.53
            if i == 7 and pos == 28:
                v, d = 0.71, 4.02
            if i == 6 and pos == 13:
                continue
            if i == 3 and pos == 28:
                d = 4
            if i == 4 and pos < 16:
                d = {0: 6, 6: 4, 10: 3, 13: 3}[pos]
                if pos == 13:
                    trans, v = 0, 0.72
            low(u + pos, root + trans, 0.214 * v, d)
for i, n in enumerate(lead):
    if not n:
        continue
    u = 128 + i * 4
    v = [1, 0.93, 0.76, 0.63, 0.91, 0.78, 0.96, 0.71][i % 8]
    d = 5.3 if i % 8 == 7 else (10.7 if i % 8 in [0, 5] else 7.2)
    sustain = max(d * 1.29, 13.6) if i in (2, 5, 11) else d * 1.29
    note(mel, u, n, 0.089 * v, sustain, "p", 0.025, rnd(0.009), rr=1 + i % 2)
    note(mel, u, n + 12, 0.032 * v, d * 0.95, "p", -0.16, 0.008 + rnd(0.005), rr=2 - i % 2)
    note(mel, u, n + 12, 0.015 * v, 4.9, "h", 0.17, 0.016)
    if i % 8 != 7:
        note(mel, u + 3, n, 0.013 * v, 4.4, "h", 0.58, 0.017)
# Preserve the take's timing after cutting the first four bars of drums.
rng.random_sample(32)
for i in range(4, 16):
    u = i * 16
    hits = [0, 6, 8] if i % 2 == 0 else [0, 8, 10]
    if i in (7, 15):
        hits = [0, 8]
    for pos in hits:
        kick(u + pos, {0: 0.48, 6: 0.274, 8: 0.421, 10: 0.30}[pos] * (0.56 if i == 15 and pos == 8 else 1))
    for pos in (4, 12):
        if i == 15 and pos == 12:
            continue
        if i == 8 or (i == 7 and pos == 12):
            slap(u + pos, 0.345 if i == 8 else 0.27, 1 + (i + pos // 8) % 2, 0.002)
        else:
            slap(u + pos, 0.245 if i == 15 else 0.345, 1 + (i + pos // 8) % 2, 0.002 + rnd(0.001))
    if i % 4 == 1:
        slap(u + 7, 0.078, 1, 0.003)
    if i in [6, 11, 14]:
        slap(u + 15, 0.13, 2, 0.002)
    for j in range(16):
        if i in [7, 15] and j > 8:
            break
        if j % 2 == 1 and (j + i) % 3:
            continue
        v = [0.075, 0.048, 0.166, 0.085, 0.084, 0.047, 0.135, 0.063][j % 8]
        drum(
            u + j,
            f"susCymb1-hitstick_pp_rr{1 + j // 4 % 2}",
            v * 0.79,
            0.085 if j % 2 == 0 else 0.049,
            0.27,
            7.4 + rnd(0.42),
            0.001 * (j % 2) + 0.001 + rnd(0.001),
            5900,
        )
        if j % 4 == 2:
            drum(u + j, f"Sleighbells_Hit_v1_rr{1 + j // 4 % 2}_Mid", v * 0.43, 0.11, -0.28, 2, 0.002, 6500)
    if i in [5, 9, 12, 14]:
        for pos in (9, 11, 14):
            drum(
                u + pos,
                "Conga-HitN_v2_rr1_Sum",
                0.108 if pos != 11 else 0.064,
                0.13,
                -0.43,
                -1 if pos == 14 else 3.5,
                0.003 + rnd(0.0015),
                130,
            )
    if i in [4, 8, 12]:
        drum(u, "susCymb1-hitstick_mp_rr2", 0.10, 1.39, -0.26, 2, 0, 3200)


def ambience(x, t):
    y = np.zeros_like(x)
    for ch in range(2):
        ts = np.arange(int(t * R)) / R
        ir = rng.randn(len(ts)) * np.exp(-ts * 6.4 / t) * np.minimum(ts / 0.058, 1)
        ir[: int(R * 0.017)] = 0
        ir = filt(filt(ir, 310, "high"), 6500)
        ir /= np.linalg.norm(ir)
        w = sig.fftconvolve(x[:, ch], ir)
        y[:, ch] = w[:N]
        y[: len(w) - N, ch] += w[N:]
    return y


def loopf(x, hz, mode="low", order=2):
    return filt(np.concatenate((x[-R:], x)), hz, mode, order)[R:]


for bar, beats in {6: [13], 7: [11], 9: [13, 15], 11: [2, 3], 13: [9, 11], 15: [6]}.items():
    for j, pos in enumerate(beats):
        drum(
            16 * bar + pos,
            f"Snare2-HitSN_v3_rr{1 + j % 2}_Sum",
            0.105 + 0.03 * j,
            0.086,
            -0.19 + 0.2 * j,
            3 - j * 1.6,
            0.002,
            430,
        )
for bar in [3, 7, 11, 15]:
    x = load("susCymb1-hitstick_mp_rr2")[: 7 * S][::-1]
    x = env(filt(x, 2200, "high"), 0.55, 0.018)
    put(fx, (bar + 1) * 16 - 7, x, (0.032 if bar == 15 else 0.107) / abs(x).max(), 0.22)
assert not dr[: 64 * S].any() and dr[64 * S : 65 * S].any()
strings = loopf(strings, 3600)
string_env = np.interp(
    np.arange(N) / S,
    [0, 28, 32, 60, 69, 92, 104, 121, 128, 152, 159, 186, 192, 219, 236, 253, 256],
    [0.16, 0.72, 0.51, 0.84, 0.17, 0.88, 0.57, 1, 0.16, 0.16, 0.45, 0.74, 0.32, 0.66, 0.91, 0.25, 0.16],
)
strings *= string_env[:, None] * 0.88
pno = loopf(pno, 175, "high")
arp = loopf(loopf(arp, 355, "high"), 5650)
mel = loopf(mel, 210, "high")
mel += np.roll(loopf(mel[:, ::-1], 2400), 3 * S, axis=0) * 0.18
room = ambience(0.225 * pno + 0.32 * arp + 0.31 * mel + 0.21 * strings + 0.051 * dr, 1.64)
music = pno + arp + strings + mel + room + fx
control = sig.hilbert(loopf(dr, 98), axis=0)
duck = np.minimum(abs(control).mean(1), 0.62)
duck = loopf(duck, 9, order=1)
out = music * (1 - 0.62 * duck[:, None]) + bass * (1 - 0.59 * duck[:, None]) + dr * 0.81
out = loopf(out, 29, "high")
out = np.tanh(out * 1.56)
out *= 0.51 / abs(out).max()
with TemporaryDirectory(dir=OUTPUT.parent) as directory:
    wav = Path(directory) / "select.wav"
    ogg = wav.with_suffix(".ogg")
    sf.write(wav, out, R, subtype="PCM_24")
    subprocess.run(
        [
            "ffmpeg",
            "-loglevel",
            "error",
            "-i",
            wav,
            "-c:a",
            "libvorbis",
            "-q:a",
            "7",
            "-fflags",
            "+bitexact",
            "-metadata",
            "title=Actuon — Select",
            "-metadata",
            "comment=Actuon original theme. Instruments: VSCO 2 CE (CC0), Sam Gossner, Simon Dalzell and Elan Hickler.",
            ogg,
        ],
        check=True,
    )
    audio, rate = sf.read(ogg)
    assert rate == R and audio.shape == (N, 2)
    assert abs(audio).max() < 0.65 and abs(audio[0] - audio[-1]).max() < 0.02
    ogg.replace(OUTPUT)
print(f"{OUTPUT}: {N} frames, {R} Hz")
