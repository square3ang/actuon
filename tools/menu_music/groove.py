from functools import lru_cache

import numpy as np
from engine import (
    PI2,
    SR,
    STEP,
    add,
    amp,
    bp,
    curve,
    db,
    fade,
    high,
    low,
    match,
    mono,
    pan,
    rms,
    sample,
    seconds,
    shelf,
    space,
    stereo,
)
from scipy.interpolate import PchipInterpolator

KICKS = [
    32,
    38,
    64,
    70,
    94,
    96,
    102,
    122,
    128,
    134,
    136,
    144,
    154,
    160,
    166,
    168,
    176,
    179,
    186,
    192,
    198,
    200,
    208,
    218,
    224,
    230,
    232,
    240,
    243,
    246,
    250,
    256,
    262,
    264,
    272,
    282,
    288,
    294,
    296,
    304,
    307,
    314,
    320,
    326,
    328,
    336,
    346,
    352,
    358,
    360,
    368,
    371,
    374,
    378,
    384,
    390,
    392,
    400,
    410,
    416,
    422,
    424,
    432,
    435,
    442,
    448,
    454,
    456,
    464,
    474,
    480,
    486,
    488,
    496,
    512,
    518,
    520,
    528,
    538,
    544,
    550,
    552,
    557,
    560,
]
KLEVEL = [
    -12.8,
    -13.2,
    -12.6,
    -12.8,
    -19.7,
    -12.5,
    -12.5,
    -11.8,
    -11.3,
    -13.9,
    -11.7,
    -11.6,
    -12.3,
    -12,
    -14.1,
    -12.2,
    -11.8,
    -16.1,
    -11.6,
    -11.8,
    -14.5,
    -11.9,
    -12.1,
    -12,
    -12.4,
    -13.9,
    -12.5,
    -12.6,
    -16.7,
    -12.4,
    -12.1,
    -11.9,
    -14.2,
    -12.7,
    -12.2,
    -12.6,
    -12.5,
    -13.3,
    -12,
    -12.2,
    -15,
    -11.7,
    -12.4,
    -14.7,
    -12.3,
    -11.4,
    -11.8,
    -11.9,
    -13.7,
    -11.7,
    -11.5,
    -14.7,
    -13.7,
    -11.3,
    -10.7,
    -12.7,
    -11.5,
    -11.3,
    -11.7,
    -11.5,
    -12.9,
    -11.6,
    -11.4,
    -15.1,
    -11.4,
    -11.4,
    -13.6,
    -11.2,
    -11.3,
    -12.3,
    -11.7,
    -14,
    -11.8,
    -11.2,
    -11.9,
    -13.5,
    -12,
    -11.9,
    -12.1,
    -11.3,
    -12.2,
    -11.6,
    -13.7,
    -12.4,
]
assert len(KICKS) == len(KLEVEL)


def shape(x, pairs, block=0.008):
    # Keep the attack; fit broad RMS changes between articulation points.
    n = round(block * SR)
    times = (np.arange(len(x) // n) + 0.5) * block
    v = db(rms(x[: len(times) * n].reshape(len(times), n), 1))
    levels = curve(times * 1000, pairs)
    corr = np.clip(levels - v, -85, 5)
    t = np.arange(len(x)) / SR
    return x * amp(np.interp(t, times, corr)) * fade(t, 0.00017, 0.008)


def kick():
    t = seconds(0.204)
    times = [
        0,
        0.8,
        2,
        3.8,
        5.4,
        8,
        12,
        16,
        20,
        24,
        28,
        33,
        39,
        46,
        54,
        63,
        72,
        81,
        90,
        101,
        112,
        125,
        138,
        153,
        172,
        204,
    ]
    freqs = [
        1430,
        859,
        542,
        358,
        231,
        173,
        148,
        137,
        125,
        109,
        96,
        83,
        76,
        68.9,
        61.7,
        57.6,
        53.6,
        51.1,
        49.2,
        46.5,
        44.5,
        42.8,
        39,
        37,
        35,
        34,
    ]
    f = PchipInterpolator(times, freqs)(t * 1000)
    phase = PI2 * np.cumsum(f) / SR
    gain = amp(
        curve(
            t * 1000,
            [
                (0, -36),
                (1, -21.5),
                (2, -16.5),
                (4, -10.2),
                (7, -10.1),
                (15, -9.08),
                (25, -9.04),
                (40, -7.53),
                (48, -7.75),
                (60, -8.22),
                (78, -9.28),
                (92, -10.6),
                (100, -11.96),
                (112, -15.1),
                (126, -19.8),
                (137, -26.2),
                (150, -37.1),
                (168, -54),
                (186, -71),
                (204, -92),
            ],
        )
    )
    y = np.sin(phase) * gain
    y = np.tanh(1.035 * y * 1.24) / 1.20
    top = high(sample("bd_haus", len(t)), 1050, 2)
    y += match(top, -27.9, 0, 0.005) * np.exp(-t * 241)
    y += 0.055 * np.sin(PI2 * (1140 * t - 16840 * t * t)) * np.exp(-t * 215)
    y += 0.047 * np.sin(PI2 * (632 * t - 6110 * t * t) + 0.72) * np.exp(-t * 146)
    y += 0.057 * np.sin(PI2 * (795 * t - 12460 * t * t) + 1.12) * np.exp(-t * 170)
    return high(y * fade(t, 0.00022, 0.016), 22, 2)


@lru_cache(None)
def rim(idx):
    r = [1.0, 0.977, 1.017, 0.993][idx]
    t = seconds(0.115)
    n = len(t)
    a = bp(sample("drum_snare_hard", n, 0.97 * r), 360, 2260, 2)
    b = bp(sample("elec_mid_snare", n, 0.96 * r), 450, 3540, 2)
    th = t * PI2 * r
    air = bp(sample("classic-01", n, 1.12 * r), 670, 3850)
    knock = np.sin(th * 593 + np.sin(t * 160) * 0.69) + 0.37 * np.sin(th * 1081 + 0.8) + 0.28 * np.sin(th * 751)
    x = match(a, -26, 0, 0.012) + match(b, -26.8, 0, 0.012) + match(knock, -25, 0, 0.012) + match(air, -30, 0, 0.012)
    x += 0.083 * np.sin(th * 458 + 0.9) * np.exp(-t * 82)
    x += 0.069 * np.sin(th * 965 + 2.1) * np.exp(-t * 168)
    return high(
        shape(
            x,
            [
                (2, -17.43),
                (10, -19.75),
                (18, -27.8),
                (27, -33.2),
                (36, -38.1),
                (48, -45.3),
                (60, -55.1),
                (88, -69),
                (112, -90),
            ],
            0.006,
        ),
        298,
        3,
    )


@lru_cache(None)
def snare(late, idx):
    t = seconds(0.16)
    n = len(t)
    r = [1, 1.008, 0.995, 1.014][idx]
    base = bp(sample("sn_dolf", n, (0.97 if late else 0.943) * r), 125, 350, 3)
    base = shape(
        base,
        [
            (4, -54),
            (12, -29),
            (20, -17.2),
            (26, -15.6),
            (38, -20),
            (48, -21.7),
            (60, -26),
            (72, -29 if late else -34),
            (80, -36),
            (96, -47),
            (111, -58),
            (136, -79),
        ],
        0.008,
    )
    f0 = (188 if late else 185) * r
    ph = PI2 * ((f0 - 11) * t + 178 * t * t + 0.083 * np.exp(-t * 170))
    body = (np.sin(ph) + 0.297 * np.sin(t * PI2 * 149 + 3.36)) * amp(
        curve(
            t * 1000,
            [
                (0, -68),
                (4, -35),
                (10, -15.8),
                (17, -11.45),
                (23, -12.1),
                (30, -13.57),
                (38, -16.83),
                (45, -22.55),
                (54, -24.65),
                (71, -27.4 if late else -32),
                (86, -37.5),
                (111, -58),
                (152, -86),
            ],
        )
    )
    base = 0.12 * base + body * 0.83
    base *= amp(
        curve(t, [(0, -5.1), (0.011, -1.7), (0.022, 0.55), (0.033, 0.83), (0.05, -0.77), (0.07, -3.35), (0.11, -6)])
    )
    skin = bp(sample("drum_snare_soft", n, 0.901 * r), 286, 623, 3)
    skin = shape(
        skin,
        [(5, -22), (11, -19.2), (18, -24.5), (26, -28), (38, -33.5), (48, -37.5), (62, -43), (100, -60), (127, -77)],
    )
    hit = np.sin(t * PI2 * r * 528) + 0.52 * np.sin(t * PI2 * r * 1047 + 0.53)
    skin += (
        hit
        * amp(
            curve(t, [(0, -53), (0.001, -21), (0.004, -15.6), (0.009, -21.1), (0.018, -42), (0.035, -65), (0.05, -96)])
        )
        * fade(t, 0.0005, 0.003)
    )
    skin += np.sin(PI2 * (330 * r * t - 292 * t * t) + 0.31) * amp(
        curve(t, [(0, -85), (0.005, -29), (0.011, -20.4), (0.019, -23.5), (0.033, -34), (0.066, -61), (0.103, -95)])
    )
    skin += 0.064 * np.sin(PI2 * (917 * r * t + 613 * t * t) + 0.69) * np.exp(-t * 125) * fade(t, 0.00043, 0.016)
    skin += 0.053 * np.sin(PI2 * (598 * r * t + 581 * t * t) + 1.3) * np.exp(-t * 107) * fade(t, 0.001, 0.016)
    skin += 0.051 * np.sin(PI2 * (1289 * r * t + 900 * t * t) + 1.4) * np.exp(-t * 87) * fade(t, 0.00031, 0.016)
    skin *= curve(t, [(0, 0.83), (0.004, 1.05), (0.007, 0.88), (0.013, 0.70), (0.026, 0.77), (0.059, 0.65)])
    skin += 0.036 * np.sin(PI2 * (251 * r * t + 19 * t * t) + 1.1) * fade(t, 0.012, 0.123) * np.exp(-t * 17.5)
    skin += 0.04 * np.sin(PI2 * (414 * r * t + 24 * t * t) + 2.2) * fade(t, 0.014, 0.13) * np.exp(-t * 24)
    wire = high(sample("drum_snare_hard", n, r * 0.991), 1670, 2)
    air = high(sample("sn_dolf", n, 0.965 * r), 3760)
    snap = bp(sample("classic-01", n, 1.11 * r), 1300, 6500)
    wire = (
        0.63 * match(wire, -21, 0.01, 0.06) + 0.68 * match(air, -21, 0.01, 0.06) + 0.33 * match(snap, -21, 0.01, 0.06)
    )
    wire = shape(
        wire,
        [
            (3, -25.9),
            (12, -26.1),
            (24, -24.6),
            (40, -26.2),
            (54, -28.7),
            (63, -31),
            (74, -33),
            (92, -37.5 if late else -40),
            (110, -48),
            (125, -58),
            (150, -86),
        ],
    )
    wire = shelf(high(wire, 1890), 9280, 6.64)
    wire -= 0.215 * bp(wire, 4350, 7970)
    wire += bp(wire, 2170, 3390) * curve(t, [(0, 0.61), (0.008, 0.47), (0.017, 0.16), (0.037, 0.08), (0.069, -0.11)])
    wire *= amp(
        curve(t, [(0, 0.9), (0.004, 0.54), (0.023, 0.02), (0.046, -0.04), (0.068, 0.05), (0.088, 0.22), (0.104, -1.98)])
    )
    wire += 0.22 * bp(snap, 890, 2170) * np.exp(-t * 111)
    wire += 0.075 * np.sin(PI2 * r * 2040 * t + 0.38) * np.exp(-t * 199) * fade(t, 0.00022, 0.013)
    wire += 0.049 * np.sin(PI2 * r * 1186 * t + 0.24) * np.exp(-t * 78) * fade(t, 0.00028, 0.012)
    short = fade(t, 0.00175, 0.009) * np.exp(-t * 165)
    wire += short * (0.089 * np.sin(PI2 * 758 * r * t - 0.54) + 0.081 * np.sin(PI2 * 925 * r * t + 1.45))
    wire += short * (0.064 * np.sin(PI2 * 2165 * r * t + 1) + 0.052 * np.sin(PI2 * 2916 * r * t + 2.7))
    wire *= curve(
        t, [(0, 0.74), (0.002, 1.12), (0.005, 1.16), (0.008, 0.89), (0.013, 1.0), (0.056, 1.0), (0.082, 0.93)]
    )
    edge = np.pad(rim(idx), (0, n - len(rim(idx)))) * np.exp(-t * 19.0)
    return base + skin + wire + edge * 0.49


@lru_cache(None)
def hat(variant, kind):
    rate = [1.0, 0.969, 1.035, 1.013, 0.988, 0.956][variant]
    n = round(0.24 * SR) if kind == "open" else round(0.126 * SR)
    if kind == "open":
        x = 0.85 * sample("hat_cats", n, rate) + 0.88 * sample("open-03", n, 0.91 * rate)
        return shape(
            bp(x, 3500, 16750),
            [(3, -29.6), (14, -29.9), (34, -33.2), (65, -36.5), (122, -39.1), (180, -42.8), (222, -47), (239, -62)],
        )
    if kind == "ghost":
        x = 0.58 * sample("hat_mess", n, rate) + 0.82 * sample("closed-09", n, 0.95 * rate)
        return shape(bp(x, 4400, 17100), [(3, -31), (12, -31.8), (21, -36), (36, -43), (48, -49), (63, -57), (98, -83)])
    if variant in (1, 3, 4):
        x = 0.82 * sample("hat_mess", n, rate) + 0.58 * sample("closed-01", n, 0.92 * rate)
    else:
        x = 0.9 * sample("drum_cymbal_closed", n, rate) + 0.53 * sample("closed-08", n, 0.93 * rate)
    x = shape(
        bp(x, 2560, 16400),
        [
            (3, -30.65),
            (11, -30.14),
            (18, -31.8),
            (27, -35.5),
            (40, -39.98),
            (54, -46.1),
            (78, -58),
            (96, -66),
            (120, -80),
        ],
    )
    t = np.arange(n) / SR
    x += 0.0078 * np.sin(PI2 * 1168 * rate * t) * np.exp(-t * 83) * fade(t, 0.00065, 0.007)
    return x


def early(x, lo, level):
    # Short, opposite reflections add width without moving the hit in mono.
    a = high(mono(x), lo)
    z = np.zeros_like(a)
    for n, gain in [(47, 0.68), (103, -0.46), (185, 0.37), (325, 0.32), (508, -0.24)]:
        z[n:] += gain * a[:-n]
    return (z * level)[:, None] * np.array([1.0, -1.0])


def build():
    rand = np.random.default_rng(126)
    k = stereo()
    s = stereo()
    h = stereo()
    fx = stereo()
    y = kick()
    for g, level in zip(KICKS, KLEVEL):
        add(k, y, g, gain=amp(level + (12.04 if g < 94 else 11.8)))
    for j, g in enumerate([30, 30.5, 31, 31.5]):
        add(s, low(rim(j), 1150 + j * 125), g, 0.001, [0.068, 0.094, 0.12, 0.195][j])
    for j, g in enumerate([36, 44, 68, 76, 84, 92, 100, 108, 116, 124, 500, 508]):
        gain = [0.74, 0.39, 0.65, 0.94, 0.85, 1.02, 0.81, 0.96, 0.98, 1.08, 1.0, 0.82][j]
        x = rim(j % 4)
        if g >= 500:
            x = low(x, 1850, 3)
        else:
            t = np.arange(len(x)) / SR
            x = x + high(x, 1830) * curve(t, [(0, -0.21), (0.012, 0.04), (0.025, 0.24), (0.049, 0.42)])
        if g == 124:
            x = np.pad(x, (0, len(snare(False, 0)) - len(x))) + 0.30 * snare(False, 0)
        add(s, x, g, -0.0008 + rand.uniform(-0.00065, 0.00065), gain)
    for g in range(132, 557, 8):
        if 496 <= g < 512:
            continue
        idx = int(rand.integers(4))
        gain = amp(
            curve(
                g,
                [
                    (132, -0.3),
                    (240, -0.7),
                    (279, -1.1),
                    (315, 0),
                    (380, 0.5),
                    (388, 0.9),
                    (485, 0.65),
                    (516, 0),
                    (556, -0.35),
                ],
            )
            + rand.uniform(-0.34, 0.34)
        )
        x = snare(g >= 308, idx)
        if g >= 512:
            x = x + 0.165 * high(x, 624) * np.exp(-np.arange(len(x)) / (0.012 * SR))
        add(s, x, g, -0.00035 + rand.uniform(-0.00055, 0.00065), gain)
    for i, g in enumerate(
        [
            119,
            121,
            151,
            183,
            185,
            215,
            217,
            247,
            249,
            279,
            281,
            311,
            313,
            343,
            345,
            375,
            377,
            407,
            409,
            439,
            441,
            471,
            473,
            537,
        ]
    ):
        x = high(snare(g >= 280, i % 4), 258, 2)
        x *= np.exp(-np.arange(len(x)) / SR * 20.0)
        level = 0.22 if g == 119 else 0.142 if g == 121 else 0.105 if g < 265 else 0.118
        gain = level * rand.uniform(0.87, 1.1)
        add(s, x, g, 0.003 + rand.uniform(-0.001, 0.001), gain, (-1) ** i * 0.1)
    for j, g in enumerate([239, 319, 367, 383, 447, 495, 495.5, 535, 559]):
        a = high(snare(True, j % 4), 1180, 3)
        a *= np.exp(-np.arange(len(a)) / SR * 22)
        add(s, a, g, 0.0015, [0.32, 0.4, 0.36, 0.53, 0.33, 0.5, 0.29, 0.53, 0.3][j], 0.09 * (-1) ** j)
    for i in range(0, 560, 2):
        if 496 <= i < 512 or i == 126:
            continue
        opened = i in [186, 190, 250, 254, 314, 318, 378, 382, 442, 446]
        if i < 64:
            target = {
                0: -61,
                4: -65,
                8: -62,
                12: -60,
                16: -57,
                18: -69,
                20: -53,
                22: -63,
                24: -52,
                26: -60,
                28: -49,
                32: -42,
                34: -50,
                36: -40,
                38: -49,
                40: -42,
                42: -55,
                44: -51,
                46: -62,
                48: -53,
                50: -57,
                52: -51,
                54: -56,
                56: -53,
                58: -55,
                60: -50,
                62: -61,
            }.get(i)
            if not target:
                continue
        elif i < 128:
            target = curve(i, [(64, -36), (80, -37), (92, -35), (120, -33), (124, -32)]) + (-3 if i % 4 else 0)
        elif i % 4 == 0:
            if i % 8 == 4:
                target = -34.6
            elif i % 16 == 8:
                target = -30 if i not in KICKS else (-32 if i < 256 else -35.4)
            else:
                target = -32.5 if i < 256 else -35.4
        else:
            target = (-33.6 if i < 256 else -31.7) + (-1.4 if i in KICKS else 0)
        if opened:
            target = -35.7 if i in KICKS else -32
        y = hat((i // 2 + i // 16 * 3) % 6, "open" if opened else "normal")
        trim = -1.91 if i < 64 else 0.54 if i < 125 else 0.53 if i >= 512 else 0.07 if i < 320 else 0.53
        if 64 <= i < 128 and i % 8 == 4:
            trim += 1.32
        gain = amp(target + 32 + rand.uniform(-0.7, 0.65) + trim)
        add(h, y, i, 0.00035 + rand.uniform(-0.0008, 0.0008), gain, -0.013 + 0.036 * (-1) ** (i // 2))
    for i in (*range(131, 496, 2), *range(515, 560, 2)):
        if i in [
            151,
            183,
            185,
            187,
            191,
            215,
            217,
            239,
            247,
            249,
            251,
            255,
            279,
            281,
            311,
            313,
            315,
            319,
            343,
            345,
            367,
            375,
            377,
            379,
            383,
            407,
            409,
            439,
            441,
            443,
            447,
            471,
            473,
            495,
            535,
            537,
            559,
        ]:
            continue
        target = (-49 if 256 < i < 496 else -55.8) + (-1.8 if i % 4 == 1 else 1.8)
        if i % 16 == 15:
            target += 2.3
        gain = amp(target + 32 + rand.uniform(-1.5, 1.5))
        add(h, hat(i % 6, "ghost"), i, 0.0035 + rand.uniform(-0.001, 0.001), gain, -0.162)
    for g, rise, top, decay in [
        (128, 25, -41.7, 11),
        (256, 13, -38.2, 17),
        (384, 15, -36.8, 15),
        (448, 8, -43, 13),
        (512, 0, -48.8, 8),
    ]:
        if rise:
            t = seconds(STEP * rise)
            lin = t / t[-1]
            z = np.column_stack([rand.normal(size=len(t)) for _ in range(3)])
            noise = z[:, 0:1] + 0.38 * z[:, 1:]
            sw = bp(noise, 4800, 17200, 2) * lin[:, None] ** 2 + bp(noise, 1650, 10500, 2) * lin[:, None] ** 5 * 0.42
            sw *= amp(curve(lin, [(0, -25), (0.44, -12), (0.77, -4), (0.84, -2.8), (0.973, 0), (1, -2)]))[:, None]
            sw *= fade(t, 0.08, 0.012)[:, None]
            add(fx, sw, g - rise, gain=amp(top - 0.2) / rms(sw[-7000:]))
        t = seconds(decay * STEP)
        live = sample("crash-01", len(t), rate=0.994 if g == 256 else 1.08)
        wave = bp(rand.normal(size=len(t)), 4400, 16600)
        dry = bp(live, 2060, 15700, 2)
        a = match(dry, -4, 0.0, 0.25) + match(wave, -0.2, 0.0, 0.25)
        y = pan(a, 0.08)
        y[:, 0] += 0.43 * np.roll(dry, 341) / rms(dry[:10000])
        y[:, 1] += 0.43 * np.roll(dry, 513) / rms(dry[:10000])
        y *= (
            amp(curve(t / t[-1], [(0, 1), (0.065, 0), (0.31, -6), (0.67, -17), (1, -38)]))[:, None]
            * fade(t, 0.002, 0.06)[:, None]
        )
        add(fx, y, g, gain=amp(top + 0.3) / rms(y[:5000]))
    k += early(k, 625, 0.166)
    s += early(s, 548, 0.154)
    s += space(s, 0.166, 0.003, 410, 9000, -20.6, 163)
    s[:] = 0.755 * np.tanh(s / 0.755)
    s += high(s, 1280) * np.array([0.044, -0.044])
    h += early(h, 2430, 0.242)
    h += space(h, 0.18, 0.004, 1600, 11900, -21.8, 82)
    h[:] = low(shelf(h, 10500, 2.49), 18330, 5)
    return high(k + s + h + fx, 20, 1)
