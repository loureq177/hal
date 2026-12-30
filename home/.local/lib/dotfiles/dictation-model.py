# Dictation's speech model, loaded while you speak and kept a minute (2 s to load, 0.3 to transcribe).
# On onnx-asr's own Python, which `dictation` takes from onnx-asr's shebang.
#
#   serve                         load it and answer on $XDG_RUNTIME_DIR/dictation.sock until a minute unasked
#   ask WAV                       print WAV's text; exit 1 when no model answers
#   watch WAV PIDFILE PID QUIET ME  stop/cancel ME once WAV stays quiet for QUIET seconds

import array
import contextlib
import math
import os
import signal
import socket
import sys
import time

RUN_DIR = os.environ.get("XDG_RUNTIME_DIR") or f"/run/user/{os.getuid()}"
SOCKET = os.path.join(RUN_DIR, "dictation.sock")
BANDS_FILE = os.path.join(RUN_DIR, "dictation_bands")
DATA = os.environ.get("XDG_DATA_HOME") or os.path.expanduser("~/.local/share")
MODEL = os.path.join(DATA, "parakeet", "parakeet-tdt-0.6b-v3-onnx")
VAD = os.path.join(DATA, "parakeet", "silero-vad")
IDLE = 60

# Voice-band Goertzel params (used by fallback VAD) and scrolling waveform timeline length.
SAMPLE_RATE = 16000
SPECTRUM_WINDOW = 512
WAVE_SAMPLES = 28
BAND_FREQS = (130, 190, 270, 380, 530, 740, 1020, 1400, 1900, 2550, 3350, 4300, 5400)
_HANN = tuple(0.5 * (1.0 - math.cos(2.0 * math.pi * i / (SPECTRUM_WINDOW - 1))) for i in range(SPECTRUM_WINDOW))
_GOERTZEL_COEFFS = tuple(2.0 * math.cos(2.0 * math.pi * f / SAMPLE_RATE) for f in BAND_FREQS)


# One thread a core: the SMT siblings made it slower (0.50 s against 0.37 for 11 s of speech).
def cores() -> int:
    base = "/sys/devices/system/cpu"
    seen = set()
    for cpu in os.listdir(base):
        with contextlib.suppress(OSError), open(f"{base}/{cpu}/topology/core_cpus_list") as f:
            seen.add(f.read().strip())
    return len(seen) or os.cpu_count() or 4


def _socket_alive() -> bool:
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as probe:
        try:
            probe.connect(SOCKET)
            return True
        except OSError:
            return False


def bind() -> socket.socket | None:
    sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    try:
        sock.bind(SOCKET)
    except OSError:
        # One answers already (or is loading), or a dead one left its socket behind.
        if _socket_alive():
            sock.close()
            return None
        with contextlib.suppress(FileNotFoundError):
            os.unlink(SOCKET)
        try:
            sock.bind(SOCKET)
        except OSError:
            sock.close()
            return None
    sock.listen(4)
    return sock


def _handle_conn(conn: socket.socket, model, use_vad: bool) -> None:
    with conn:
        conn.settimeout(10)
        try:
            path = conn.makefile("r", encoding="utf-8").readline().strip()
        except (OSError, TimeoutError, UnicodeDecodeError):
            return
        # An empty line is another `serve` checking that one runs.
        if not path:
            return
        try:
            text = (
                " ".join(s.text.strip() for s in model.recognize(path) if s.text.strip())
                if use_vad
                else model.recognize(path)
            )
            reply = f"ok\n{text}"
        except Exception as e:  # a bad file must not take the model down
            reply = f"error\n{e}"
        with contextlib.suppress(OSError):
            conn.sendall(reply.encode())


def serve() -> None:
    sock = bind()
    if sock is None:
        return
    # Stopped (logout, pkill): the socket goes with it.
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
    mine = os.stat(SOCKET).st_ino
    try:
        import onnx_asr
        import onnxruntime

        options = onnxruntime.SessionOptions()
        options.intra_op_num_threads = cores()
        # 1.0 GB held instead of 1.3, as fast.
        options.enable_cpu_mem_arena = False
        model = onnx_asr.load_model("nemo-parakeet-tdt-0.6b-v3", MODEL, quantization="int8", sess_options=options)
        use_vad = os.path.isfile(os.path.join(VAD, "silero_vad.onnx"))
        if use_vad:
            vad_opts = onnxruntime.SessionOptions()
            vad_opts.intra_op_num_threads = 1
            model = model.with_vad(onnx_asr.load_vad("silero", VAD, sess_options=vad_opts))
        sock.settimeout(IDLE)
        while True:
            try:
                conn, _ = sock.accept()
            except TimeoutError:
                break
            _handle_conn(conn, model, use_vad)
    finally:
        with contextlib.suppress(OSError):
            if os.stat(SOCKET).st_ino == mine:
                os.unlink(SOCKET)
        sock.close()


def _connect(timeout: float = 2.0) -> socket.socket | None:
    deadline = time.monotonic() + timeout
    while True:
        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        try:
            # Loading takes 2 s; a long recording's transcription a few more.
            sock.settimeout(120)
            sock.connect(SOCKET)
            return sock
        except (FileNotFoundError, ConnectionRefusedError):
            sock.close()
            if time.monotonic() >= deadline:
                return None
            time.sleep(0.05)
        except OSError:
            sock.close()
            return None


def ask(path: str, connect_timeout: float = 2.0) -> int:
    sock = _connect(connect_timeout)
    if sock is None:
        return 1
    with sock:
        try:
            sock.sendall((os.path.abspath(path) + "\n").encode())
            sock.shutdown(socket.SHUT_WR)
            reply = b""
            while chunk := sock.recv(65536):
                reply += chunk
        except OSError:
            return 1
    status, _, text = reply.decode(errors="replace").partition("\n")
    if status != "ok":
        print(text, file=sys.stderr)
        return 1
    print(text)
    return 0


def wav_data_offset(buf: bytes) -> int | None:
    if len(buf) < 44 or buf[:4] != b"RIFF" or buf[8:12] != b"WAVE":
        return None
    pos = 12
    while pos + 8 <= len(buf):
        size = int.from_bytes(buf[pos + 4 : pos + 8], "little")
        if buf[pos : pos + 4] == b"data":
            return pos + 8
        pos += 8 + size + (size & 1)
    return None


def _goertzel_mags(samples: array.array | list[int]) -> list[float]:
    """Raw Hann-windowed Goertzel magnitudes for BAND_FREQS (rejects DC and sub-100 Hz rumble)."""
    if len(samples) < SPECTRUM_WINDOW:
        return [0.0] * len(BAND_FREQS)
    window = samples[-SPECTRUM_WINDOW:]
    mean = sum(window) / SPECTRUM_WINDOW
    windowed = [(window[i] - mean) * _HANN[i] / 32768.0 for i in range(SPECTRUM_WINDOW)]
    scale = 2.0 / SPECTRUM_WINDOW
    mags: list[float] = []
    for coeff in _GOERTZEL_COEFFS:
        s0 = s1 = 0.0
        for x in windowed:
            s0, s1 = x + coeff * s0 - s1, s0
        mags.append(math.sqrt(max(0.0, s0 * s0 + s1 * s1 - coeff * s0 * s1)) * scale)
    return mags


def voice_level(samples: array.array | list[int]) -> float:
    """Compute a normalized perceptual voice amplitude (0..1) for one timeline slice."""
    n = len(samples)
    if n < 16:
        return 0.0
    mean = sum(samples) / n
    rms = math.sqrt(sum((x - mean) ** 2 for x in samples) / n) / 32768.0
    if rms <= 0.0:
        return 0.0
    # Perceptual cube-root compression with noise gate (~-51 dB floor).
    return round(max(0.0, min(1.0, (rms ** (1.0 / 3.0) - 0.14) / 0.42)), 3)


class _SileroVad:
    """Streaming Silero VAD on 512-sample (32 ms) 16 kHz chunks."""

    CHUNK = 512
    CONTEXT = 64
    THRESHOLD = 0.45

    def __init__(self, model_path: str) -> None:
        import numpy as np
        import onnxruntime as ort

        opts = ort.SessionOptions()
        opts.intra_op_num_threads = 1
        opts.enable_cpu_mem_arena = False
        self._np = np
        self._sess = ort.InferenceSession(model_path, sess_options=opts, providers=["CPUExecutionProvider"])
        self._state = np.zeros((2, 1, 128), dtype=np.float32)
        self._sr = np.array(SAMPLE_RATE, dtype=np.int64)
        self._ctx = np.zeros(self.CONTEXT, dtype=np.float32)
        self._pending = np.zeros(0, dtype=np.float32)
        self._streak = 0

    def feed(self, frame: array.array) -> tuple[bool, float]:
        np = self._np
        arr = np.asarray(frame, dtype=np.float32) / 32768.0
        self._pending = np.concatenate((self._pending, arr)) if self._pending.size else arr
        speech, elapsed = False, 0.0
        while self._pending.size >= self.CHUNK:
            chunk, self._pending = self._pending[: self.CHUNK], self._pending[self.CHUNK :]
            inp = np.concatenate((self._ctx, chunk))[None, :]
            self._ctx = chunk[-self.CONTEXT :]
            out, self._state = self._sess.run(None, {"input": inp, "state": self._state, "sr": self._sr})
            elapsed += self.CHUNK / SAMPLE_RATE
            if float(out[0, 0]) >= self.THRESHOLD:
                self._streak += 1
                # Require two consecutive speech chunks (64 ms) so isolated clicks do not reset silence.
                if self._streak >= 2:
                    speech = True
            else:
                self._streak = 0
        return speech, elapsed


class _VoiceBandVad:
    """Pure-stdlib fallback VAD using voice-band Goertzel energy (190..3350 Hz).

    Rejects sub-100 Hz laptop rumble / DC startup pops and caps floor adaptation so
    continuous speech from t=0 can never raise the noise floor above the speaker's voice.
    """

    FLOOR_CAP = 0.0012
    MIN_THRESH = 0.0010

    def __init__(self) -> None:
        self._floor: float | None = None
        self._streak = 0

    def feed(self, frame: array.array) -> tuple[bool, float]:
        mags = _goertzel_mags(frame)
        # Bands 1..10 span 190..3350 Hz (speech formants), excluding DC/rumble and HF hiss.
        voice = math.sqrt(sum(m * m for m in mags[1:11]) / 10.0)
        if self._floor is None:
            self._floor = min(voice, self.FLOOR_CAP)
        elif voice < self._floor:
            self._floor = 0.7 * self._floor + 0.3 * voice
        elif voice < 1.8 * self._floor:
            self._floor = min(self.FLOOR_CAP, 0.96 * self._floor + 0.04 * voice)
        self._streak = self._streak + 1 if voice > max(2.8 * self._floor, self.MIN_THRESH) else 0
        return self._streak >= 2, len(frame) / SAMPLE_RATE


def _make_vad() -> _SileroVad | _VoiceBandVad:
    model_path = os.path.join(VAD, "silero_vad.onnx")
    if os.path.isfile(model_path):
        with contextlib.suppress(Exception):
            return _SileroVad(model_path)
    return _VoiceBandVad()


def _write_wave(path: str, seq: int, samples: list[float]) -> None:
    tmp = f"{path}.tmp.{os.getpid()}"
    try:
        with open(tmp, "w", encoding="utf-8") as f:
            f.write(f"{seq} " + " ".join(f"{v:.2f}" for v in samples) + "\n")
        os.replace(tmp, path)
    except OSError:
        with contextlib.suppress(OSError):
            os.unlink(tmp)


def _pid_matches(pidfile: str, pid: str) -> bool:
    try:
        with open(pidfile) as f:
            return f.read().strip() == pid
    except OSError:
        return False


def _rec_alive(pid: str) -> bool:
    try:
        os.kill(int(pid), 0)
        return True
    except (OSError, ValueError):
        return False


def _read_wav_frame(wav: str, pos: int | None, frame_bytes: int) -> tuple[int | None, bytes]:
    try:
        with open(wav, "rb") as f:
            if pos is None:
                pos = wav_data_offset(f.read(4096))
                if pos is None:
                    return None, b""
            f.seek(pos)
            return pos, f.read(frame_bytes)
    except OSError:
        return pos, b""


def _finish_watch(me: str, pid: str, spoke: bool) -> None:
    with contextlib.suppress(OSError):
        os.unlink(BANDS_FILE)
    os.execv(me, [me, "stop" if spoke else "cancel", "--pid", str(pid)])


# Reads the recording as it grows in 50 ms frames (16 kHz s16 mono): streams a rolling
# waveform history for the top-bar timeline visualizer and tracks silence via Silero VAD
# (with a voice-band energy fallback when ONNX Runtime or the VAD model is unavailable).
def watch(wav: str, pidfile: str, pid: str, quiet: float, me: str) -> None:
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
    pos: int | None = None
    frame_bytes = 2240  # 1120 s16 samples = 70 ms at 16 kHz (calmer, wider scroll cadence)
    vad = _make_vad()
    history = [0.0] * WAVE_SAMPLES
    seq, spoke, still = 0, False, 0.0
    try:
        while _pid_matches(pidfile, pid):
            if not _rec_alive(pid):
                _finish_watch(me, pid, spoke)
            pos, data = _read_wav_frame(wav, pos, frame_bytes)
            if pos is None or len(data) < frame_bytes:
                time.sleep(0.04 if pos is None else 0.03)
                continue
            pos += frame_bytes
            frame = array.array("h", data)
            history = [*history[1:], voice_level(frame)]
            seq += 1
            _write_wave(BANDS_FILE, seq, history)
            is_speech, dt = vad.feed(frame)
            spoke, still = (True, 0.0) if is_speech else (spoke, still + dt)
            if still >= quiet:
                _finish_watch(me, pid, spoke)
    finally:
        with contextlib.suppress(OSError):
            os.unlink(BANDS_FILE)


if __name__ == "__main__":
    if len(sys.argv) == 2 and sys.argv[1] == "serve":
        serve()
    elif len(sys.argv) == 3 and sys.argv[1] == "ask":
        sys.exit(ask(sys.argv[2]))
    elif len(sys.argv) == 7 and sys.argv[1] == "watch":
        watch(sys.argv[2], sys.argv[3], sys.argv[4], float(sys.argv[5]), sys.argv[6])
    else:
        print("usage: dictation-model.py serve | ask WAV | watch WAV PIDFILE PID QUIET ME", file=sys.stderr)
        sys.exit(2)
