from functools import lru_cache
from pathlib import Path

import numpy as np
import scipy.signal as ss
import soundfile as sf

HERE = Path(__file__).resolve().parent
SR = 48000
BPM = 126
STEP = 15 / BPM
BARS = 36
NSTEP = BARS * 16
END = round(NSTEP * STEP * SR)
LEN = END + 5 * SR
PI2 = 2 * np.pi


def db(x):
    return 20 * np.log10(np.maximum(1e-10, x))


def amp(x):
    return 10.0 ** (np.asarray(x) / 20.0)


def hz(n):
    return 440 * 2.0 ** ((n - 69) / 12.0)


def rms(x, axis=None):
    return np.sqrt(np.mean(x * x, axis=axis))


def seconds(length):
    return np.arange(round(length * SR)) / SR


def ib(grid):
    return round(grid * STEP * SR)


def stereo():
    return np.zeros((LEN, 2), dtype="float32")


def mono(a):
    return np.mean(a, axis=1) if a.ndim == 2 else a


def pan(x, p):
    a = np.pi * 0.25 * (1 + p)
    return x[:, None] * np.array([np.cos(a), np.sin(a)]) * np.sqrt(2)


def wid(x, w):
    m = mono(x)
    return w * x + (1 - w) * m[:, None]


def add(track, x, step, delay=0.0, gain=1.0, p=0):
    i = ib(step) + round(SR * delay)
    a = max(0, -i)
    b = min(len(x), len(track) - i)
    if b <= a:
        return
    y = x[a:b]
    if track.ndim == 2 and y.ndim == 1:
        y = pan(y, p) if p else y[:, None]
    track[i + a : i + b] += y * gain


def filt(x, freq, kind="low", order=2):
    return ss.sosfilt(ss.butter(order, freq, btype=kind, output="sos", fs=SR), x, axis=0)


def low(x, freq, order=2):
    return filt(x, freq, "low", order)


def high(x, freq, order=2):
    return filt(x, freq, "high", order)


def bp(x, lo, hi, order=2):
    return filt(x, (lo, hi), "band", order)


def shelf(x, hz, gain):
    k = np.tan(np.pi * hz / SR)
    v = amp(gain)
    a = np.array([1 + 2**0.5 * k + k * k, 2 * (k * k - 1), 1 - 2**0.5 * k + k * k])
    b = np.array([v + (2 * v) ** 0.5 * k + k * k, 2 * (k * k - v), v - (2 * v) ** 0.5 * k + k * k])
    return ss.lfilter(b, a, x, axis=0)


def space(x, decay, pre, lo, hi, level, seed):
    rand = np.random.default_rng(seed)
    t = seconds(decay * 1.25)
    ir = bp(rand.normal(size=(len(t), 2)), lo, hi, 2)
    ir *= (smooth(t / min(0.07, decay * 0.19)) * np.exp(-t * 6.91 / decay))[:, None]
    out = np.zeros_like(x)
    n = round(pre * SR)
    for c in (0, 1):
        out[n:, c] = ss.oaconvolve(x[:, c] * 0.7 + x[:, 1 - c] * 0.3, ir[:, c])[: len(x) - n]
    return out * (amp(level) * rms(x) / max(rms(out), 1e-10))


def curve(t, knots):
    xs, ys = zip(*knots)
    return np.interp(t, xs, ys)


def smooth(x):
    a = np.clip(x, 0, 1)
    return (3 - 2 * a) * a * a


def fade(t, a, d):
    return smooth(t / max(a, 0.00001)) * smooth((t[-1] - t) / max(d, 0.00001))


def loadkit(name):
    f = next((HERE / "samples").glob(name + ".*"))
    x, sr = sf.read(f, always_2d=True)
    y = ss.resample_poly(mono(x), SR, sr)
    y = y / np.max(abs(y))
    return y[np.argmax(abs(y) > 0.022) :]


@lru_cache(None)
def sample(name, n, rate=1.0, trim=0.0):
    y = loadkit(name)
    return np.interp(np.arange(n) * rate + SR * trim, np.arange(len(y)), y, left=0, right=0)


def match(x, level, lo=0, hi=0.03):
    return x * (amp(level) / rms(x[round(lo * SR) : round(hi * SR)]))
