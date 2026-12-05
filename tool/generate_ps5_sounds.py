#!/usr/bin/env python3
"""Synthesizes the Big Screen shell sounds into assets/audio/.

big_screen_boot.wav follows the intro timeline in
lib/widgets/ps5_big_screen_intro.dart: the four edge-on passes of the
tumbling ring, the face-on stop, the ring breaking open, the dot's approach,
the lock and the resolving chord. Change cue times on both sides together.

ui_tick / ui_confirm / ui_back reuse the same soft sine palette: rounded
attacks, no energy above a few kHz, and a short room tail.

Usage: python3 tool/generate_ps5_sounds.py
"""

import math
import random
import struct
import wave
from pathlib import Path

RATE = 44100
OUT_DIR = Path(__file__).resolve().parent.parent / 'assets' / 'audio'

# Intro timeline (seconds), mirrored from the Dart painter.
TUMBLE_START = 0.250
FACE_ON = 1.650
OPEN_START = 1.700
DOT_START = 1.880
LOCK = 2.150
EDGE_ON = tuple(
    TUMBLE_START + (FACE_ON - TUMBLE_START) * math.acos(1 - 2 * v) / math.pi
    for v in (1 / 8, 3 / 8, 5 / 8, 7 / 8))


def clamp(v, lo=0.0, hi=1.0):
    return max(lo, min(hi, v))


def bump(u, centre, width):
    return math.exp(-((u - centre) / width) ** 2)


class Track:
    def __init__(self, seconds):
        self.n = int(RATE * seconds)
        self.left = [0.0] * self.n
        self.right = [0.0] * self.n

    def add(self, i, value, pan):
        if 0 <= i < self.n:
            a = (clamp(pan, -1.0, 1.0) + 1.0) * math.pi / 4.0
            self.left[i] += value * math.cos(a)
            self.right[i] += value * math.sin(a)


def tone(tr, start, freq, peak, tau, pan=0.0, attack=0.003, glide=None,
         partials=((1.0, 1.0, 1.0),)):
    """Exponentially decaying sine stack; glide=(target, tau) bends the pitch."""
    i0 = int(start * RATE)
    phases = [0.0] * len(partials)
    length = int((attack + tau * 8) * RATE)
    for k in range(length):
        t = k / RATE
        f = freq
        if glide:
            f = glide[0] + (freq - glide[0]) * math.exp(-t / glide[1])
        env = min(1.0, t / attack) * math.exp(-max(0.0, t - attack) / tau)
        v = 0.0
        for j, (ratio, weight, tau_scale) in enumerate(partials):
            phases[j] += 2 * math.pi * f * ratio / RATE
            v += weight * math.exp(-t / (tau * tau_scale)) * math.sin(phases[j])
        tr.add(i0 + k, peak * env * v, pan)


BELL = ((1.0, 1.0, 1.0), (2.0, 0.22, 0.45), (3.01, 0.07, 0.25))


def biquad(kind, fc, q):
    w = 2 * math.pi * clamp(fc, 20.0, RATE * 0.45) / RATE
    alpha = math.sin(w) / (2 * q)
    cw = math.cos(w)
    if kind == 'lowpass':
        b = ((1 - cw) / 2, 1 - cw, (1 - cw) / 2)
    elif kind == 'highpass':
        b = ((1 + cw) / 2, -(1 + cw), (1 + cw) / 2)
    else:
        b = (alpha, 0.0, -alpha)
    a0 = 1 + alpha
    return (b[0] / a0, b[1] / a0, b[2] / a0, -2 * cw / a0, (1 - alpha) / a0)


def noise(tr, start, dur, kind, fc_fn, gain_fn, pan_fn, q=1.5, seed=1):
    rng = random.Random(seed)
    i0 = int(start * RATE)
    count = int(dur * RATE)
    x1 = x2 = y1 = y2 = 0.0
    coeffs = None
    for k in range(count):
        u = k / max(1, count - 1)
        if k % 32 == 0:
            coeffs = biquad(kind, fc_fn(u), q)
        b0, b1, b2, a1, a2 = coeffs
        x = rng.uniform(-1.0, 1.0)
        y = b0 * x + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
        x2, x1, y2, y1 = x1, x, y1, y
        tr.add(i0 + k, gain_fn(u) * y, pan_fn(u))


def pad(tr, start, dur, freqs, gain_fn, trem_hz, pitch_fn=lambda u: 1.0, pan=0.0):
    """Sustained sines with a gentle tremolo."""
    i0 = int(start * RATE)
    count = int(dur * RATE)
    phases = [0.0] * len(freqs)
    for k in range(count):
        u = k / max(1, count - 1)
        t = k / RATE
        pitch = pitch_fn(u)
        v = 0.0
        for j, (f, a) in enumerate(freqs):
            phases[j] += 2 * math.pi * f * pitch / RATE
            v += a * math.sin(phases[j])
        trem = 0.65 + 0.35 * math.sin(2 * math.pi * trem_hz * t)
        tr.add(i0 + k, gain_fn(u) * trem * v, pan)


def rumble(tr, start, dur, gain_fn, seed=3):
    noise(tr, start, dur, 'lowpass', lambda u: 150.0, lambda u: 0.9 * gain_fn(u),
          lambda u: 0.0, q=0.707, seed=seed)
    i0 = int(start * RATE)
    count = int(dur * RATE)
    for k in range(count):
        u = k / max(1, count - 1)
        tr.add(i0 + k, 0.35 * gain_fn(u) * math.sin(2 * math.pi * 52.0 * k / RATE), 0.0)


def reverb(signal, delays, feedback, wet):
    combs = [[0.0] * d for d in delays[:4]]
    idx = [0] * 4
    out = [0.0] * len(signal)
    for i, x in enumerate(signal):
        acc = 0.0
        for k in range(4):
            buf = combs[k]
            y = buf[idx[k]]
            buf[idx[k]] = x + feedback * y
            idx[k] = (idx[k] + 1) % len(buf)
            acc += y
        out[i] = acc * 0.25
    for d in delays[4:]:
        buf = [0.0] * d
        j = 0
        for i, x in enumerate(out):
            y = buf[j]
            v = x + 0.5 * y
            buf[j] = v
            out[i] = y - 0.5 * v
            j = (j + 1) % d
    return [s + wet * r for s, r in zip(signal, out)]


def write(tr, name, peak, room, mono=False, fade_from=None):
    scale, feedback, wet = room
    left = reverb(tr.left, [int(d * scale) for d in (1557, 1617, 1491, 1422, 225, 556)],
                  feedback, wet)
    right = reverb(tr.right, [int(d * scale) for d in (1580, 1640, 1514, 1445, 248, 579)],
                   feedback, wet)
    if mono:
        left = right = [(a + b) * 0.5 for a, b in zip(left, right)]
    top = max(max(abs(v) for v in left), max(abs(v) for v in right))
    gain = peak / top
    n = len(left)
    fade_i = int(fade_from * RATE) if fade_from is not None else n
    frames = bytearray()
    for i in range(n):
        fade = 1.0
        if i > fade_i:
            fade = 0.5 * (1 + math.cos(math.pi * (i - fade_i) / max(1, n - fade_i)))
        for v in ((left[i],) if mono else (left[i], right[i])):
            s = math.tanh(v * gain * fade * 1.1) / math.tanh(1.1)
            frames += struct.pack('<h', int(clamp(s, -1.0, 1.0) * 32767))
    path = OUT_DIR / name
    with wave.open(str(path), 'wb') as w:
        w.setnchannels(1 if mono else 2)
        w.setsampwidth(2)
        w.setframerate(RATE)
        w.writeframes(bytes(frames))
    print(f'wrote {path}')


def boot():
    tr = Track(3.8)
    rumble(tr, 0.0, 2.2, lambda u: 0.15 + 0.5 * u * u + 0.5 * sum(
        bump(u, m / 2.2, 0.06) for m in EDGE_ON))
    for i, m in enumerate(EDGE_ON):
        peak = (0.30, 0.50, 0.55, 0.38)[i]
        pan = (-0.55, 0.55, -0.50, 0.40)[i]
        noise(tr, m - 0.22, 0.44, 'bandpass',
              lambda u: 350 + 1700 * bump(u, 0.5, 0.35),
              lambda u, p=peak: p * bump(u, 0.5, 0.25),
              lambda u, p=pan: p * (u - 0.5) * 2.2, q=1.2, seed=10 + i)
    pad(tr, 0.2, 1.95, ((659.25, 0.5), (880.0, 0.55)),
        lambda u: 0.14 * u ** 1.5, 7.0, lambda u: 1 + 0.03 * u)
    # Face-on stop.
    tone(tr, FACE_ON, 1318.51, 0.06, 0.08)
    tone(tr, FACE_ON, 120.0, 0.2, 0.06)
    # The ring breaks open.
    noise(tr, OPEN_START - 0.02, 0.3, 'bandpass', lambda u: 900 + 2600 * u,
          lambda u: 0.25 * math.sin(math.pi * u), lambda u: 0.3, q=2.0, seed=20)
    # The dot sweeps in from the right.
    noise(tr, DOT_START, LOCK - DOT_START, 'bandpass', lambda u: 1600 + 2200 * u,
          lambda u: 0.3 * u * u, lambda u: 0.8 - 0.8 * u, q=1.6, seed=21)
    # Lock: the only sharp transient.
    noise(tr, LOCK, 0.03, 'highpass', lambda u: 2500.0, lambda u: 0.9 * (1 - u),
          lambda u: 0.0, q=0.707, seed=22)
    for i, f in enumerate((2637.0, 3520.0, 4186.0, 5274.0)):
        tone(tr, LOCK + i * 0.012, f, 0.05, 0.09, pan=(i - 1.5) * 0.25)
    tone(tr, LOCK, 70.0, 0.55, 0.25, glide=(44.0, 0.06))
    # Thin arcs whipping around.
    noise(tr, LOCK + 0.02, 0.7, 'bandpass', lambda u: 2600 - 1900 * u,
          lambda u: 0.18 * (1 - u), lambda u: math.sin(u * 7), q=2.0, seed=23)
    pad(tr, LOCK, 1.6, ((293.66, 0.32), (369.99, 0.22), (440.0, 0.20), (587.33, 0.12)),
        lambda u: 0.22 * min(1.0, u / 0.04) * (1 - u) ** 1.4, 8.0)
    rumble(tr, LOCK, 1.6, lambda u: 0.6 * min(1.0, u / 0.05) * (1 - u) ** 2, seed=24)
    write(tr, 'big_screen_boot.wav', 0.89, (1.0, 0.78, 0.32), fade_from=3.3)


def ui_tick():
    tr = Track(0.22)
    tone(tr, 0.0, 880.0, 0.5, 0.028, attack=0.004,
         partials=((1.0, 1.0, 1.0), (2.0, 0.12, 0.5)))
    tone(tr, 0.0, 220.0, 0.18, 0.02, attack=0.004)
    write(tr, 'ui_tick.wav', 0.22, (0.45, 0.55, 0.10), mono=True)


def ui_confirm():
    tr = Track(0.55)
    tone(tr, 0.0, 587.33, 0.45, 0.07, attack=0.005, partials=BELL)
    tone(tr, 0.045, 880.0, 0.5, 0.11, attack=0.005, partials=BELL)
    tone(tr, 0.0, 110.0, 0.28, 0.06, attack=0.004, glide=(70.0, 0.05))
    noise(tr, 0.0, 0.09, 'bandpass', lambda u: 800 + 1700 * u,
          lambda u: 0.06 * math.sin(math.pi * u), lambda u: 0.0, q=1.4, seed=30)
    write(tr, 'ui_confirm.wav', 0.35, (0.6, 0.62, 0.18), mono=True)


def ui_back():
    tr = Track(0.5)
    tone(tr, 0.0, 880.0, 0.4, 0.06, attack=0.005, partials=BELL)
    tone(tr, 0.045, 587.33, 0.45, 0.10, attack=0.005, partials=BELL)
    noise(tr, 0.0, 0.11, 'bandpass', lambda u: 2400 - 1600 * u,
          lambda u: 0.05 * math.sin(math.pi * u), lambda u: 0.0, q=1.4, seed=31)
    write(tr, 'ui_back.wav', 0.27, (0.6, 0.62, 0.16), mono=True)


if __name__ == '__main__':
    boot()
    ui_tick()
    ui_confirm()
    ui_back()
