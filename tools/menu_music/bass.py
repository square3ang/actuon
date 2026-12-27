import numpy as np
from engine import PI2, SR, STEP, add, amp, curve, fade, high, hz, seconds, stereo
from groove import KICKS

ROOTS = [33, 29, 36, 31]
SLIDES = {
    158: [(0, 0), (0.60, -1.64), (1.60, -3.98), (2, -4)],
    190: [(0, 0), (0.50, 1.75), (1.55, 3.6), (2, 4.4)],
    222: [(0, 0), (0.80, -1.52), (1.78, -3.54), (2, -4.4)],
    286: [(0, 0), (0.78, -2.4), (1.30, -4), (2, -4)],
    318: [(0, 0), (0.75, 1.35), (1.50, 3.4), (2, 5.6)],
    350: [(0, 0), (0.95, -1.5), (1.75, -2.75), (2, -3.7)],
    414: [(0, 0), (0.78, -1.96), (1.47, -4), (2, -4)],
    446: [(0, 0), (0.6, 1.5), (1.7, 3.5), (2, 4.45)],
    478: [(0, 0), (0.9, -0.95), (1.62, -1.58), (2, -2.72)],
}


def bassline():
    # Grid positions are sixteenths; the first two bass notes ring under the break.
    yield (32, 29, 18, -23.3, 0.0)
    yield (64, 36, 30, -22.8, 0.0)
    yield (96, 31, 4.55, -45.2, 0.15)
    for group in range(3):
        for k, n in enumerate(ROOTS):
            start = 128 * (1 + group) + k * 32
            level = [[-21.4, -23.0, -21.95, -22.8], [-21.95, -22.6, -22.2, -21.85], [-21.4, -21.95, -21.9, -22.1]][
                group
            ][k]
            yield (start, n, 5.97, level, 0.34)
            yield (start + 6, n, 3.84, level + 0.37, 0.84)
            yield (start + 10, n + 12, 2.48, -20.1 - (k % 2) * 0.7 - (group == 1) * 0.35, 1.0)
            yield (start + 13, n, 2.9 if not group else 1.98, level - 0.48, 0.73)
            if group:
                yield (start + 15, n, 1, level - 0.22, 0.79)
            if start == 480:
                yield (496, n, 16, -22.8, 0.2)
                continue
            yield (start + 16, n, 5.96, level - 0.12, 0.37)
            yield (start + 22, n, 1.7 if start == 128 else (2.26 if start == 160 else 2.98), level + 0.2, 0.84)
            if group or k > 1:
                yield (start + 25, n, 1, level - 1.25, 0.71)
            yield (start + 26, n, 1.99, level - 0.05, 0.35)
            yield (start + 28, n, 1.99, level - 0.65, 0.55)
            yield (start + 30, n, 2, level - 0.51, 0.47)
    yield from [
        (512, 33, 5.99, -21.85, 0.35),
        (518, 33, 2.29, -21.85, 0.55),
        (522, 43, 2.11, -20.85, 0.72),
        (525, 33, 2.17, -21.3, 0.65),
        (528, 33, 3.45, -23.7, 0.35),
        (538, 40, 2.15, -19.45, 0.76),
        (542, 43, 1.99, -20.4, 0.73),
        (544, 33, 5.99, -21.1, 0.32),
        (550, 33, 2.15, -21.1, 0.64),
        (554, 43, 2.08, -20.7, 0.78),
        (557, 33, 2.15, -22.8, 0.54),
        (560, 33, 17.17, -22.65, 0.31),
    ]


def contour(g, u):
    if g == 32:
        knots = [
            (0, -3),
            (0.9, 0),
            (5.86, 0.1),
            (6.01, -4.1),
            (7, 0.3),
            (9, 0.1),
            (11, -1),
            (12, -2.2),
            (14, -7),
            (16, -13),
            (17.9, -27),
        ]
    elif g == 64:
        knots = [
            (0, -6.6),
            (0.9, -0.8),
            (2, 0.4),
            (5.84, 0.4),
            (6, -7),
            (7.2, -1),
            (8.5, 0.1),
            (12, -3.2),
            (16, -6.7),
            (20, -14),
            (24, -24),
            (26, -32),
            (29, -55),
        ]
    elif g == 96:
        knots = [(0, -28), (0.73, -5), (1.78, 0.2), (2.54, -1.2), (3.5, -8), (4.45, -29)]
    elif g == 496:
        knots = [(0, -10), (0.57, -8), (1.7, 0.12), (3, 0.22), (5, -3.2), (8, -4.2), (12, -8.3), (16, -9.1)]
    elif g == 560:
        knots = [
            (0, -9),
            (0.51, -6.6),
            (1.23, -1.2),
            (2.74, 0.3),
            (5, -0.6),
            (8, -2.4),
            (13, -4.6),
            (16, -5.7),
            (16.35, -10.8),
            (16.8, -27.5),
            (17.15, -53),
        ]
    elif g in [512, 544]:
        knots = [(0, -9.1), (0.5, -6.7), (1.35, -0.7), (2.8, 0), (3.95, 0.1), (4.45, -2.6), (6, -2.3)]
    elif g == 528:
        knots = [(0, -7.5), (0.52, -5.4), (1.1, 0), (2.75, -1.15), (3.4, -12)]
    elif g in (518, 550, 557):
        first = {518: -8.1, 550: -5.7, 557: -4.1}[g]
        knots = [(0, first), (0.55, first * 0.64), (1.25, 0), (1.92, 0.15), (2.02, -6.8), (2.21, -27)]
    elif g == 538:
        knots = [(0, -4.75), (0.55, -2.6), (1.25, 0.2), (1.93, 0.3), (2.02, -6), (2.15, -28)]
    elif g in [522, 554]:
        knots = [(0, -1), (0.24, 0.2), (1.84, -0.2), (1.97, -2.6), (2.07, -29)]
    elif g >= 512:
        knots = [(0, -1), (0.24, 0.2), (1.85, -0.2)]
    elif g % 16 == 0:
        start = -6.55 if g < 219 else -8.53
        last = {144: -33, 208: -30, 256: -16, 272: -19, 320: -18, 336: -19, 432: -6, 464: -14}.get(g, -9.8)
        knots = [
            (0, start),
            (0.28, start + 0.19),
            (0.71, -3.1),
            (1.32, -0.1),
            (2.4, 0.18),
            (3.65, 0.42 if g >= 352 else -0.1),
            (3.97, -0.65),
            (4.19, max(-14, last * 0.76)),
            (4.72, last * 0.82),
            (5.72, last),
            (6, last - 2),
        ]
        if g == 144:
            knots[-4:] = [(4.24, -18), (4.7, -24), (6, -40)]
        elif 256 <= g < 496 and g != 432:
            knots[4:6] = [(3.65, 0.28), (3.97, -1.66)]
            knots[6] = (4.15, last * 0.94)
    elif g % 32 == 6:
        knots = [
            (0, -2.6),
            (0.37, -1.4),
            (1.2, 0.3),
            (1.92, 0),
            (2.19, -7.6),
            (2.84, -11.7),
            (3.84, -15 if g < 256 else -21),
        ]
        if g >= 256:
            knots[-3:] = [(2.2, -10), (2.84, -15), (3.84, -19 if g < 384 else -22)]
        if g in (326, 454):
            knots[-3:] = [(2.11, -13), (2.75, -22), (3.84, -38)]
    elif g % 32 == 10:
        knots = [
            (0, -1.4),
            (0.24, 0.18),
            (1.13, -0.28),
            (1.85, -0.44),
            (1.97, -1.2),
            (2.15, -12),
            (2.32, -26),
            (2.48, -34),
        ]
    elif g % 32 == 13:
        knots = [
            (0, -1.65),
            (0.46, 0.42),
            (1.35, 0.02),
            (1.97, -1.1),
            (2.67, -6.15 if g in (141, 205) else -17),
            (2.9, -18),
        ]
    elif g % 32 == 22:
        if g in (406, 438):
            return curve(u, [(0, -1.1), (0.63, 0.4), (1.6, -0.2), (3, -5)])
        if g == 150:
            return curve(u, [(0, -2), (0.63, 0.3), (1.1, 0.1), (1.62, -9)])
        if g == 182:
            return curve(u, [(0, -0.2), (0.55, 1.6), (1.08, 1.1), (1.94, -0.7), (2.15, -22)])
        if g in [214, 278, 342, 470]:
            return curve(u, [(0, -0.62), (0.52, -0.1), (1.37, 0.3), (1.96, 0), (2.24, -14), (2.96, -18)])
        knots = [(0, -2.5 if g in KICKS else -0.45), (0.52, -0.8), (1.25, 0.2), (1.91, 0.05), (2.24, -7), (2.94, -15)]
    elif g % 32 == 26:
        knots = [(0, -6.25), (0.5, -4.38), (1.25, -0.25), (1.88, 0.45)]
    elif g % 32 == 28:
        knots = [(0, -2.8), (0.46, -0.6), (0.98, -0.32), (1.93, 0.25)]
    else:
        knots = [(0, -1.26), (0.35, 0.1), (1.4, -0.13), (2, -0.6)]
    return curve(u, knots)


def tone(g, n, length, level, bite, rand):
    t = seconds(length * STEP)
    u = t / STEP
    pitch = hz(n)
    bend = curve(u, SLIDES[g]) if g in SLIDES else 0
    # Phase-locked sub with a plucked, slightly spread upper oscillator.
    freq = pitch * 2 ** ((bend + 0.05 * np.exp(-t * 38) + 0.008 * np.sin(PI2 * t * 3)) / 12)
    ph = PI2 * np.cumsum(freq) / SR + rand.uniform(0, PI2)
    group = min(4, g // 128)
    if g == 496:
        group = 4
    octup = n > 36
    dark = group == 4
    if octup:
        ratios = np.array([1, 0.48, 0.16, 0.129, 0.061, 0.026, 0.018, 0.021, 0.009, 0.011])
        if n == 48:
            ratios[1:5] = [0.37, 0.12, 0.059, 0.036]
        if dark:
            ratios[1:5] = [0.24, 0.064, 0.031, 0.021]
        if g == 202:
            ratios[1:5] = [0.24, 0.081, 0.037, 0.026]
        elif g == 330:
            ratios[2:5] = [0.224, 0.111, 0.055]
        elif g == 522:
            ratios[1:4] = [0.16, 0.075, 0.046]
        elif n == 41:
            ratios[1] *= 0.76
            ratios[3:] *= 1.42
            if g == 170:
                ratios[2] *= 0.6
            if g == 298:
                ratios[4] *= 1.68
        elif n == 45:
            ratios[1] *= 0.756
            ratios[2:4] *= 1.24
            if g == 266:
                ratios[7] *= 1.85
        elif n == 43:
            ratios[1] *= 0.84 if group != 3 else 1.08
        if g == 362:
            ratios[1] *= 0.82
            ratios[2:5] *= 1.47
        if g == 490:
            ratios[1] *= 1.17
            ratios[5:] *= 1.32
    else:
        ratios = np.array([1, 0.865, 0.179, 0.157, 0.078, 0.058, 0.031, 0.045, 0.021, 0.014, 0.01, 0.007])
        if n == 29:
            ratios[:5] = [0.874, 1, 0.196, 0.318, 0.137]
        if n == 31:
            ratios[:5] = [1, 0.913, 0.21, 0.217, 0.102]
        if n == 36:
            ratios[:5] = [1, 0.791, 0.22, 0.138, 0.076]
        if group == 2:
            ratios[1] *= 0.94
            ratios[3:] *= 1.43
        if group == 3:
            ratios[1] *= 0.92
            ratios[3] *= 1.66
        if n == 36 and group >= 2:
            ratios[2] *= 1.58
        if n == 31 and group == 3:
            ratios[1] *= 0.71
        if g == 32:
            ratios[:5] = [0.69, 1, 0.167, 0.712, 0.104]
        if g == 96:
            ratios[:5] = [0.91, 0.37, 1.0, 0.79, 0.11]
        if dark:
            ratios[1] *= 0.89
            ratios[2:] *= 0.59
        if g == 496:
            ratios[1] *= 0.58
        if g == 560:
            ratios[2] *= 2.1
        if n == 29 and 128 <= g < 480:
            ratios[3] *= 0.82
            ratios[5:] *= 1.67
        if n in (33, 31) and 128 <= g < 448:
            ratios[5:] *= 1.19
        if n == 36 and group == 3:
            ratios[2] *= 0.74
        if group == 2 and n == 33:
            ratios[3] *= 1.32
            ratios[5] *= 1.32
        if group == 3 and n == 33:
            ratios[3] *= 1.21
            ratios[2] *= 1.29
        if group == 3 and n == 29:
            ratios[0] *= 1.26
        if group == 1 and n == 36:
            ratios[2:] *= 0.79
        if group == 1 and n == 31:
            ratios[2:] *= 1.21
        if group >= 2 and n == 29 and not dark:
            ratios[3] *= 0.8
        if group in (1, 2, 3):
            ratios[4] *= 0.816
            ratios[6] *= 0.667
        if g in (156, 188, 190, 141):
            level += 0.85
        if g in (271, 397):
            level += 0.72
        if g in (399, 409, 414):
            level -= 0.75
        if g % 16 == 0 and g >= 128 and g < 496:
            level += 0.36
        if g in (352, 368, 384, 400):
            level += 0.32
    if g < 224 and g >= 128:
        level += 0.29
    if g >= 128 and not dark:
        ratios = np.r_[ratios, [0.009, 0.0076, 0.0062, 0.0053, 0.0043, 0.0038, 0.0031, 0.0026, 0.0022, 0.0018]]
    ratios[2:] *= rand.uniform(0.85, 1.16, len(ratios) - 2)
    a = np.zeros_like(t)
    side = np.zeros_like(t)
    norm = np.zeros_like(t)
    width = curve(
        g,
        [
            (32, 0.093),
            (64, 0.19),
            (96, 0.17),
            (128, 0.28),
            (184, 0.31),
            (211, 0.31),
            (246, 0.39),
            (254, 0.5),
            (273, 0.51),
            (310, 0.474),
            (333, 0.438),
            (351, 0.43),
            (373, 0.315),
            (385, 0.37),
            (412, 0.345),
            (438, 0.32),
            (463, 0.275),
            (480, 0.241),
            (496, 0.27),
            (512, 0.15),
            (534, 0.135),
            (544, 0.119),
            (560, 0.185),
        ],
    )
    if 224 <= g < 351 or 384 <= g < 476:
        width *= 1.13
    if 512 <= g < 560:
        width *= 1.73
    if 288 <= g < 320 or 416 <= g < 448:
        width *= 1.14
    if g in SLIDES and g <= 190:
        width *= 0.35
    for i, v in enumerate(ratios):
        h = i + 1
        offset = [0, 2.77, -0.14, 0.86, -0.65, 1.6, 1.2, -1.7, 1.2, 0.13, 2.0, -0.9][i % 12] + rand.normal(0, 0.18)
        articulation = 1.0
        if i >= 2 or (i == 1 and octup):
            depth = (1.6 if octup else 2.15) if h not in (3, 5) else 0.99
            tau = 0.038 + 0.19 / max(2, h)
            articulation = 0.57 + 0.32 * np.exp(-t * 3.2) + depth * bite * np.exp(-t / tau)
            if g < 128:
                articulation = 0.45 + 0.62 * np.exp(-t * 0.86)
            if g in (496, 560):
                articulation *= 0.75
            if h >= 6 and not octup:
                articulation *= 1.12
            if h * pitch >= 450 and g >= 128:
                articulation *= 0.61 + 0.65 * np.exp(-t * 17.6)
                if h * pitch < 1150:
                    articulation *= 1.0 + (0.36 if octup else 0.27) * np.exp(-t * 26)
                else:
                    articulation *= 0.66 if octup else 0.85
                if dark:
                    articulation *= 0.66
            if h * pitch >= 190 and g >= 128 and not octup:
                articulation *= 1.0 + (0.54 if g in KICKS else 0.33) * np.exp(-t * 79)
            if g in SLIDES and h >= 6:
                articulation *= 0.64
            if 128 <= g < 496 and not octup:
                if 175 <= h * pitch < 380:
                    articulation *= 1.094
                if g % 16 == 0 and h * pitch >= 320:
                    articulation *= 0.92 + 0.52 * np.exp(-(((t - 0.032) / 0.029) ** 2))
                if h * pitch > 730:
                    articulation *= 0.82 + 0.18 * np.exp(-t * 20)
            if octup and h * pitch > 330:
                articulation *= 0.91 + 0.31 * np.exp(-t * 54)
            if octup and h * pitch > 780:
                articulation *= 0.78 if dark else 0.89
        if h == 2 and not octup:
            articulation = 0.72 + 0.28 * np.exp(-t * 2.1) if length > 8 else 1.0
            if g == 64:
                articulation *= curve(u, [(0, 1), (7, 0.92), (15, 0.58), (24, 0.23)])
        gain = v * articulation
        wave = np.sin(h * ph + offset + 0.11 * np.sin(t * PI2 * 2.4) * min(1, i / 3))
        if h * pitch > 93:
            d1 = width * curve(
                h * pitch, [(93, 0.08), (111, 0.18), (135, 0.32), (160, 0.53), (205, 1.03), (370, 1.04), (880, 0.9)]
            )
            if g in (496, 560) and h == 2:
                d1 = 0.337 if g == 496 else 0.208
            if g >= 384 and g < 416 and h == 2:
                d1 = 0.182
            shift = PI2 * (0.23 + 0.085 * h) * t + offset + g * 0.13
            side += gain * d1 * np.sin(h * ph + offset + 1.5 + 0.87 * np.sin(shift))
            wave *= np.sqrt(1 - 0.54 * d1**2)
        norm += gain * gain * 0.5
        a += gain * wave
    env = (
        amp(level + contour(g, u))
        * fade(t, 0.0024 if g not in KICKS else 0.0038, 0.007 if length < 5 else 0.014)
        / np.sqrt(norm)
    )
    y = np.column_stack((a + side, a - side)) * env[:, None]
    if g >= 128 and g not in SLIDES and g != 496:
        # A very short, pitched filter pluck brings out the rhythm on small speakers.
        pt = t[: round(0.075 * SR)]
        f0 = curve(n, [(29, 660), (33, 571), (36, 665), (41, 839), (48, 890)])
        w = PI2 * f0 * (pt + 0.00072 * (1 - np.exp(-pt * 330)))
        color = 0.61 if octup else 0.93
        tap = np.sin(w) + color * (
            0.52 * np.sin(1.61 * w + 0.9) + 0.29 * np.sin(2.47 * w + 0.36) + 0.13 * np.sin(3.35 * w)
        )
        a0 = -30.9 if octup else -34.45 if bite > 0.6 else -37
        if dark:
            a0 -= 5.6
        decay = 0.0056 if group == 2 else 0.0059 if g in KICKS and not dark else 0.0044
        tap *= amp(a0) * np.exp(-np.maximum(pt - 0.002, 0) / decay) * fade(pt, 0.0011, 0.012)
        y[: len(pt)] += tap[:, None]
    return y


def build():
    bass = stereo()
    rand = np.random.default_rng(447)
    for g, n, length, level, bite in bassline():
        y = tone(g, n, length, level, bite, rand)
        add(bass, y, g)
    return high(bass, 24)
