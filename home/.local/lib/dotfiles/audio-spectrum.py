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
# +3 dB/octave pink-noise tilt so treble bands dance alongside bass on real music and speech.
_WEIGHTS = tuple(math.sqrt(f / 130.0) for f in BAND_FREQS)
_SCALE = 1.0 / (32768.0 * (WINDOW / 2.0))
_LOG_GAIN = 95.0
_LOG_NORM = math.log1p(_LOG_GAIN)


def compute_bands(samples: array.array) -> list[float]:
    """Return 9 normalized frequency-band amplitudes (bass -> treble) in 0..1."""
    if len(samples) < WINDOW:
        return [0.0] * len(BAND_FREQS)
    tail = samples[-WINDOW:]
    windowed = [tail[i] * _HANN[i] for i in range(WINDOW)]
    bands: list[float] = []
    for coeff, weight in zip(_COEFFS, _WEIGHTS, strict=True):
        s1 = s2 = 0.0
        for x in windowed:
            s0 = x + coeff * s1 - s2
            s2, s1 = s1, s0
        power = s1 * s1 + s2 * s2 - coeff * s1 * s2
        mag = math.sqrt(max(0.0, power)) * _SCALE * weight
        # Log compression makes quiet highs and loud bass both readable in 14 px bar height.
        val = math.log1p(mag * _LOG_GAIN) / _LOG_NORM
        bands.append(max(0.0, min(1.0, val)))
    return bands


def _scale_frame(raw_bands: list[float], peak: float) -> tuple[list[float], float]:
    """Apply gentle adaptive gain so quiet speech and loud tracks both animate cleanly."""
    frame_max = max(raw_bands, default=0.0)
    next_peak = max(peak * 0.96, frame_max, 0.22)
    gain = 0.88 / next_peak
    return [min(1.0, v * gain) for v in raw_bands], next_peak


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
    peak = 0.35
    hop_bytes = HOP_SAMPLES * 2
    broken_pipe = False
    try:
        while True:
            raw = proc.stdout.read(hop_bytes)
            if len(raw) < hop_bytes:
                break
            samples = array.array("h")
            samples.frombytes(raw)
            cur, peak = _scale_frame(compute_bands(samples), peak)
            # Snappier attack than release so beats and speech syllables visibly jump.
            smooth = [
                (0.75 * c + 0.25 * prev) if c > prev else (0.45 * c + 0.55 * prev)
                for c, prev in zip(cur, smooth, strict=True)
            ]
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
