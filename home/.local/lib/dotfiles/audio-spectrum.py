#!/usr/bin/env python3
"""Stream 9 log-spaced PipeWire output frequency bands (0..1) for the top-bar equalizer."""

from __future__ import annotations

import array
import contextlib
import math
import signal
import subprocess
import sys

SAMPLE_RATE = 24000
WINDOW = 512
HOP_SAMPLES = 1200  # 50 ms (~20 Hz)
BAND_FREQS = (65, 130, 250, 480, 900, 1700, 3200, 5800, 9500)
_HANN = tuple(0.5 * (1.0 - math.cos(2.0 * math.pi * i / (WINDOW - 1))) for i in range(WINDOW))
_COEFFS = tuple(2.0 * math.cos(2.0 * math.pi * f / SAMPLE_RATE) for f in BAND_FREQS)
_SCALE = 1.0 / (32768.0 * (WINDOW / 2.0))


def compute_bands(samples: array.array) -> list[float]:
    """Return 9 normalized frequency-band amplitudes (bass -> treble) in 0..1."""
    if len(samples) < WINDOW:
        return [0.0] * len(BAND_FREQS)
    tail = samples[-WINDOW:]
    windowed = [tail[i] * _HANN[i] for i in range(WINDOW)]
    bands: list[float] = []
    for coeff in _COEFFS:
        s1 = s2 = 0.0
        for x in windowed:
            s0 = x + coeff * s1 - s2
            s2, s1 = s1, s0
        power = s1 * s1 + s2 * s2 - coeff * s1 * s2
        mag = math.sqrt(max(0.0, power)) * _SCALE
        # Log compression makes quiet highs and loud bass both readable in 14 px bar height.
        val = math.log1p(mag * 42.0) / math.log1p(42.0)
        bands.append(max(0.0, min(1.0, val)))
    return bands


PW_CAT_CMD = (
    "pw-cat", "--record", "--raw", "--rate", str(SAMPLE_RATE), "--channels", "1",
    "--format", "s16", "-P", "stream.capture.sink=true", "-",
)


def main() -> int:
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
    signal.signal(signal.SIGINT, lambda *_: sys.exit(0))
    try:
        proc = subprocess.Popen(PW_CAT_CMD, stdout=subprocess.PIPE)
    except OSError:
        return 1
    assert proc.stdout is not None
    smooth = [0.0] * len(BAND_FREQS)
    hop_bytes = HOP_SAMPLES * 2
    broken_pipe = False
    try:
        while True:
            raw = proc.stdout.read(hop_bytes)
            if len(raw) < hop_bytes:
                break
            samples = array.array("h")
            samples.frombytes(raw)
            cur = compute_bands(samples)
            smooth = [0.55 * c + 0.45 * prev for c, prev in zip(cur, smooth, strict=True)]
            sys.stdout.write(" ".join(f"{v:.2f}" for v in smooth) + "\n")
            sys.stdout.flush()
    except BrokenPipeError:
        broken_pipe = True
    finally:
        if proc.poll() is None:
            with contextlib.suppress(OSError):
                proc.terminate()
                proc.wait(timeout=1.0)
    return 0 if broken_pipe else (proc.returncode or 0)


if __name__ == "__main__":
    raise SystemExit(main())
