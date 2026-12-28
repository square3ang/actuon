import bass
import groove
import numpy as np
import soundfile as sf
import voices
from engine import PI2, SR, add, amp, bp, fade, high, hz, ib, low, pan, sample, seconds, space


def strike(root, decay, metal):
    # The very short, inharmonic partials keep rapid scrolling distinct from the arpeggio.
    t = seconds(0.115)
    phase = PI2 * hz(root) * (t + 0.00059 * (1 - np.exp(-t * 490)))
    body = np.sin(phase) + 0.55 * np.sin(phase * 3.42 + 0.6) * np.exp(-t * 55)
    edge = np.sin(phase * metal) + 0.51 * np.sin(phase * (metal + 3.7) + 0.4)
    tick = bp(groove.snare(False, 1)[: len(t)], 1950, 6200)
    wood = 0.85 * body + (0.52 * edge + 3.05 * groove.rim(2) + 8.9 * tick) * np.exp(-t * 45)
    x = pan(wood * np.exp(-t / decay) * fade(t, 0.00038, 0.028), 0)
    hat = groove.hat(1, "ghost")
    add(x, hat * np.exp(-np.arange(len(hat)) / SR * 150), 0, gain=4.3)
    return np.tanh(0.64 * (x + groove.early(x, 1400, 0.35))) / 0.64


def button(name, rate, length, cutoff):
    t = seconds(length)
    click = bp(sample(name, len(t), rate), 120, cutoff)
    body = bp(sample("drum_snare_soft", len(t), 1.04), 130, 480) * np.exp(-t * 36)
    x = np.tanh(2 * (click + 0.85 * body))
    x = pan(x, 0) + groove.early(x, 1200, 0.19)
    return x + space(x, 0.15, 0.005, 330, 4800, -22, 77)


def start_attack():
    t = seconds(0.31)
    phase = PI2 * (110 * t + 0.86 * (1 - np.exp(-t * 44)))
    x = pan((np.sin(phase) + 0.13 * np.sin(phase * 3)) * np.exp(-t * 27) * fade(t, 0.001, 0.05), 0)
    add(x, strike(57, 0.009, 12), 0, gain=0.52)
    snap = bp(groove.snare(False, 2), 1280, 6400)
    add(x, snap * np.exp(-np.arange(len(snap)) / SR * 24), 0, gain=1.8)
    rand = np.random.default_rng(89)
    for i, note in enumerate([76, 81]):
        tone = voices.spark(388, note, -11, rand)
        tone *= np.exp(-np.arange(len(tone)) / SR * 25)
        add(x, tone, i * 0.375, p=(i - 0.5) * 0.38)
    add(x, groove.hat(2, "normal"), 0.375, gain=2.25)
    add(x, strike(64, 0.009, 10), 0.375, gain=0.63)
    x = np.tanh(x * 1.22)
    return x + space(x, 0.33, 0.009, 420, 6200, -18.5, 77)


def flourish(name, length, chords, plucks, downbeat, root):
    x = np.zeros((round(length * SR), 2))
    rand = np.random.default_rng(126)
    if name == "start":
        add(x, start_attack(), 0, gain=0.26)
        swell = voices.solo(256, 76, 2, -21, 0.145, rand)[: ib(2)]
        add(x, swell[::-1], 0)
        add(x, groove.hat(1, "open")[::-1], 0, gain=0.52)
    for at, notes in chords:
        for i, n in enumerate(notes):
            add(x, voices.chord(256, n, 3.5, -19, "key", rand), at, delay=i * 0.003)
            pad = voices.chord(256, n, 3.2 if at == 0 else 4.5, -26, "pad", rand)
            add(x, pad, at)
    for i, (at, note, level) in enumerate(plucks):
        add(x, voices.spark(388, note, level, rand), at, p=(-1) ** i * 0.21)
    add(x, groove.kick(), downbeat, gain=0.68)
    add(x, bass.tone(128, root, 4, -23, 0.45, rand), downbeat)
    if name != "fail":
        add(x, groove.hat(2, "open"), downbeat, gain=0.65)
        add(x, bp(groove.snare(True, 3), 960, 8700), downbeat, gain=0.59)
        add(x, voices.solo(256, 76 if name == "start" else 84, 3.4, -19, 0.37, rand), downbeat + 0.05)
        x += voices.delay(x, [(3, -17, -0.54, 0.9), (6, -25, 0.61, 1.5)], 420, 5000)
    else:
        x = low(x, 2150)
        add(x, bp(groove.rim(0), 1250, 7800), 0, gain=0.56)
        add(x, bp(groove.hat(3, "ghost"), 2800, 8400), 0, gain=0.43)
    x += space(x, 1.53, 0.021, 220, 5980, -11, 123)
    return np.tanh(x * (1.42 if name == "fail" else 2.95))


def write(folder):
    move = strike(57, 0.0085, 12)[: round(0.082 * SR)]
    adjust = strike(53, 0.012, 11)
    add(adjust, high(strike(64, 0.007, 11), 465), 0.125, gain=1.27)
    start = flourish("start", 1.32, [(2, [57, 64, 71, 72])], [(2, 76, -14), (3, 81, -24)], 2, 33)
    clear = flourish(
        "clear",
        2.12,
        [(0, [53, 69, 72, 76]), (4, [55, 60, 64, 67, 69, 72])],
        [(0, 72, -18), (1, 76, -21), (2, 81, -19), (4, 79, -15), (5, 84, -18)],
        4,
        36,
    )
    fail = flourish(
        "fail", 1.58, [(0, [52, 57, 60, 64]), (2, [52, 59, 71])], [(0, 72, -15), (2, 71, -18), (3, 64, -21)], 0, 33
    )
    for name, sound, peak in [
        ("move", move, -13.4),
        ("adjust", adjust, -10.6),
        ("confirm", button("switch16", 0.78, 0.16, 5600), -9.7),
        ("back", button("switch17", 0.49, 0.105, 3700), -11.5),
        ("start", start, -6.6),
        ("clear", clear, -6.0),
        ("fail", fail, -8.8),
    ]:
        x = high(sound, 32)
        t = np.arange(len(x)) / SR
        x *= fade(t, 0.00027, t[-1] * 0.25)[:, None]
        x *= amp(peak) / abs(x).max()
        assert 0.15 < abs(x).max() < 0.6 and abs(x[: SR // 100]).max() > 0.01
        assert abs(x[-1]).max() < 0.001
        sf.write(folder / f"{name}.flac", x, SR, subtype="PCM_16")
