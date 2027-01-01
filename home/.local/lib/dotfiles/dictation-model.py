# Dictation's speech model (Cohere Transcribe 2 via transcribe-cpp), loaded while you speak
# and kept a minute. Runs in ~/.local/share/hal/dictation-venv.
#
#   serve                           load model and answer on $XDG_RUNTIME_DIR/dictation.sock
#   ask WAV                         print WAV's text via running daemon; exit 1 if none answers
#   transcribe WAV                  one-shot transcription fallback when daemon is not running
#   warmup                          compile/cache Vulkan shaders once at install time
#   recommend-model                 print 2b or nano for this hardware (or DICTATION_MODEL)
#   watch WAV PIDFILE PID QUIET ME  stop/cancel ME once WAV stays quiet for QUIET seconds

import array
import contextlib
import math
import os
import signal
import socket
import sys
import time
import wave

RUN_DIR = os.environ.get("XDG_RUNTIME_DIR") or f"/run/user/{os.getuid()}"
SOCKET = os.path.join(RUN_DIR, "dictation.sock")
BANDS_FILE = os.path.join(RUN_DIR, "dictation_bands")
DATA = os.environ.get("XDG_DATA_HOME") or os.path.expanduser("~/.local/share")
MODEL_DIR = os.path.join(DATA, "hal", "dictation")
VAD = os.path.join(MODEL_DIR, "silero-vad")
IDLE = 60
DGPU_POWER_POLL_S = 5.0

MODEL_FILES = {
    "2b": "cohere-transcribe-2.0-Q4_K_M.gguf",
    "nano": "cohere-transcribe-2.0-nano-Q8_0.gguf",
}
# Nominal 8 GB laptops with iGPU UMA carveout report ~6.5–7.7 GiB MemTotal.
MIN_RAM_2B_MIB = 6500
VRAM_HEADROOM_BYTES = 512 * 1024 * 1024
_VK_FILTER_VARS = ("VK_DRIVER_FILES", "VK_ICD_FILENAMES", "MESA_VK_DEVICE_SELECT")

# Voice-band Goertzel params (used by fallback VAD) and scrolling waveform timeline length.
SAMPLE_RATE = 16000
SPECTRUM_WINDOW = 512
WAVE_SAMPLES = 28
BAND_FREQS = (130, 190, 270, 380, 530, 740, 1020, 1400, 1900, 2550, 3350, 4300, 5400)
_HANN = tuple(0.5 * (1.0 - math.cos(2.0 * math.pi * i / (SPECTRUM_WINDOW - 1))) for i in range(SPECTRUM_WINDOW))
_GOERTZEL_COEFFS = tuple(2.0 * math.cos(2.0 * math.pi * f / SAMPLE_RATE) for f in BAND_FREQS)


# One thread per physical core: SMT siblings slow down CPU inference.
def cores() -> int:
    base = "/sys/devices/system/cpu"
    seen = set()
    with contextlib.suppress(OSError):
        for cpu in os.listdir(base):
            with contextlib.suppress(OSError), open(f"{base}/{cpu}/topology/core_cpus_list") as f:
                seen.add(f.read().strip())
    return len(seen) or os.cpu_count() or 4


def _read_sysfs(path: str) -> str:
    try:
        with open(path, encoding="utf-8") as f:
            return f.read().strip()
    except OSError:
        return ""


def on_ac_power(power_dir: str = "/sys/class/power_supply") -> bool:
    """Return True when plugged into AC/USB-PD power or on a desktop with no system battery."""
    try:
        entries = os.listdir(power_dir)
    except OSError:
        return True
    has_battery = False
    for name in entries:
        entry = os.path.join(power_dir, name)
        if _read_sysfs(os.path.join(entry, "scope")) == "Device":
            continue
        supply_type = _read_sysfs(os.path.join(entry, "type"))
        if supply_type == "Battery":
            has_battery = True
        elif (supply_type == "Mains" or supply_type.startswith("USB")) and _read_sysfs(
            os.path.join(entry, "online")
        ) == "1":
            return True
    return not has_battery


def mem_total_mib(meminfo: str = "/proc/meminfo") -> int:
    with contextlib.suppress(OSError), open(meminfo, encoding="utf-8") as f:
        for line in f:
            if line.startswith("MemTotal:"):
                return int(line.split()[1]) // 1024
    return 0


def find_model(model_dir: str = MODEL_DIR, override: str | None = None) -> str | None:
    choice = (override if override is not None else os.environ.get("DICTATION_MODEL", "")).strip()
    if choice:
        candidate = os.path.join(model_dir, MODEL_FILES[choice]) if choice in MODEL_FILES else choice
        return candidate if os.path.isfile(candidate) and os.path.getsize(candidate) > 0 else None
    for filename in MODEL_FILES.values():
        candidate = os.path.join(model_dir, filename)
        if os.path.isfile(candidate) and os.path.getsize(candidate) > 0:
            return candidate
    with contextlib.suppress(OSError):
        for name in sorted(os.listdir(model_dir)):
            if name.endswith(".gguf"):
                candidate = os.path.join(model_dir, name)
                if os.path.isfile(candidate) and os.path.getsize(candidate) > 0:
                    return candidate
    return None


def _import_transcribe(allow_dgpu: bool):
    if allow_dgpu:
        for var in _VK_FILTER_VARS:
            os.environ.pop(var, None)
    import transcribe_cpp

    return transcribe_cpp


def select_device(devices, *, ac_power: bool, model_bytes: int, override: str = "auto"):
    """Pick the fastest backend that fits the model without waking a dGPU on battery."""
    choice = (override or "auto").strip().lower()
    if choice == "cpu":
        return None
    min_mem = model_bytes + VRAM_HEADROOM_BYTES
    order = (choice,) if choice in ("gpu", "igpu") else (("gpu", "igpu") if ac_power else ("igpu",))
    for kind in order:
        for dev in devices:
            if dev.kind == "vulkan" and dev.device_type == kind and dev.memory_free >= min_mem:
                return dev
    return None


def recommend_model(
    *,
    override: str | None = None,
    mem_mib: int | None = None,
    cpu_cores: int | None = None,
    has_vulkan_gpu: bool | None = None,
) -> str:
    choice = (override if override is not None else os.environ.get("DICTATION_MODEL", "")).strip().lower()
    if choice in MODEL_FILES:
        return choice
    ram = mem_total_mib() if mem_mib is None else mem_mib
    if ram < MIN_RAM_2B_MIB:
        return "nano"
    if has_vulkan_gpu is None:
        try:
            tc = _import_transcribe(allow_dgpu=on_ac_power())
            has_vulkan_gpu = any(d.kind == "vulkan" and d.device_type in ("gpu", "igpu") for d in tc.backends())
        except (ImportError, OSError, RuntimeError):
            has_vulkan_gpu = False
    phys_cores = cores() if cpu_cores is None else cpu_cores
    return "2b" if (has_vulkan_gpu or phys_cores >= 4) else "nano"


def _read_wav_pcm(wav_path: str):
    import numpy as np

    with wave.open(wav_path, "rb") as w:
        nframes = w.getnframes()
        if nframes == 0:
            return np.zeros(0, dtype=np.float32)
        raw = w.readframes(nframes)
        channels = w.getnchannels()
    pcm = np.frombuffer(raw, dtype=np.int16).astype(np.float32) / 32768.0
    if channels > 1:
        pcm = pcm.reshape(-1, channels).mean(axis=1)
    return pcm


class _Engine:
    """Wraps a transcribe_cpp Model + Session with automatic CPU fallback on GPU errors."""

    def __init__(self, model_path: str, *, ac_power: bool, device_override: str = "auto") -> None:
        self.model_path = model_path
        self.device_type = "cpu"
        override_lc = device_override.strip().lower()
        allow_dgpu = override_lc == "gpu" or (ac_power and override_lc not in ("cpu", "igpu"))
        self._tc = _import_transcribe(allow_dgpu=allow_dgpu)
        self._model = None
        self._session = None
        self._load(ac_power=ac_power, device_override=device_override)

    def _load(self, *, ac_power: bool, device_override: str) -> None:
        model_bytes = os.path.getsize(self.model_path)
        chosen = select_device(
            self._tc.backends(), ac_power=ac_power, model_bytes=model_bytes, override=device_override
        )
        if chosen is not None:
            try:
                self._model = self._tc.Model(self.model_path, device=chosen)
                self._session = self._model.session(n_threads=cores())
                self.device_type = chosen.device_type
                return
            except (OSError, RuntimeError, ValueError):
                self.close()
        self._load_cpu()

    def _load_cpu(self) -> None:
        self.close()
        self._model = self._tc.Model(self.model_path, backend="cpu")
        self._session = self._model.session(n_threads=cores())
        self.device_type = "cpu"

    def run_pcm(self, pcm) -> str:
        if len(pcm) == 0:
            return ""
        if self._session is None:
            raise RuntimeError("dictation session not loaded")
        try:
            result = self._session.run(pcm, transcript_style="clean")
        except (OSError, RuntimeError, ValueError):
            if self.device_type == "cpu":
                raise
            self._load_cpu()
            if self._session is None:
                raise RuntimeError("dictation CPU session failed to load") from None
            result = self._session.run(pcm, transcript_style="clean")
        return result.text.strip()

    def transcribe_file(self, wav_path: str) -> str:
        return self.run_pcm(_read_wav_pcm(wav_path))

    def close(self) -> None:
        if self._session is not None:
            with contextlib.suppress(OSError, RuntimeError):
                self._session.close()
            self._session = None
        if self._model is not None:
            with contextlib.suppress(OSError, RuntimeError):
                self._model.close()
            self._model = None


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


def _handle_conn(conn: socket.socket, engine: _Engine) -> None:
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
            reply = f"ok\n{engine.transcribe_file(path)}"
        except (OSError, RuntimeError, ValueError, wave.Error) as e:  # a bad file must not take the model down
            reply = f"error\n{e}"
        with contextlib.suppress(OSError):
            conn.sendall(reply.encode())


def serve() -> None:
    model_path = find_model()
    if model_path is None:
        return
    sock = bind()
    if sock is None:
        return
    # Stopped (logout, pkill): the socket goes with it.
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
    mine = os.stat(SOCKET).st_ino
    engine: _Engine | None = None
    try:
        device_override = os.environ.get("DICTATION_DEVICE", "auto")
        engine = _Engine(model_path, ac_power=on_ac_power(), device_override=device_override)
        poll_s = DGPU_POWER_POLL_S if engine.device_type == "gpu" else float(IDLE)
        sock.settimeout(poll_s)
        last_activity = time.monotonic()
        while True:
            try:
                conn, _ = sock.accept()
            except TimeoutError:
                if time.monotonic() - last_activity >= IDLE:
                    break
                if engine.device_type == "gpu" and not on_ac_power():
                    break
                continue
            _handle_conn(conn, engine)
            last_activity = time.monotonic()
            if engine.device_type == "gpu" and not on_ac_power():
                break
    finally:
        if engine is not None:
            engine.close()
        with contextlib.suppress(OSError):
            if os.stat(SOCKET).st_ino == mine:
                os.unlink(SOCKET)
        sock.close()


def transcribe_once(path: str) -> int:
    model_path = find_model()
    if model_path is None:
        print("dictation model not found", file=sys.stderr)
        return 1
    engine = _Engine(model_path, ac_power=on_ac_power(), device_override=os.environ.get("DICTATION_DEVICE", "auto"))
    try:
        print(engine.transcribe_file(path))
        return 0
    finally:
        engine.close()


def warmup() -> int:
    """Pre-compile persistent Vulkan shader pipelines once so first dictation has no stall."""
    model_path = find_model()
    if model_path is None:
        return 0
    import numpy as np

    silence = np.zeros(SAMPLE_RATE // 2, dtype=np.float32)
    engine = _Engine(model_path, ac_power=on_ac_power(), device_override=os.environ.get("DICTATION_DEVICE", "auto"))
    try:
        if engine.device_type in ("gpu", "igpu"):
            engine.run_pcm(silence)
    finally:
        engine.close()
    return 0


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
        with contextlib.suppress(ImportError, OSError, RuntimeError, ValueError):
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


def main(argv: list[str]) -> int:
    if len(argv) == 2 and argv[1] == "serve":
        serve()
        return 0
    if len(argv) == 3 and argv[1] == "ask":
        return ask(argv[2])
    if len(argv) == 3 and argv[1] == "transcribe":
        return transcribe_once(argv[2])
    if len(argv) == 2 and argv[1] == "warmup":
        return warmup()
    if len(argv) == 2 and argv[1] == "recommend-model":
        print(recommend_model())
        return 0
    if len(argv) == 7 and argv[1] == "watch":
        watch(argv[2], argv[3], argv[4], float(argv[5]), argv[6])
        return 0
    print(
        "usage: dictation-model.py serve | ask WAV | transcribe WAV | warmup | recommend-model"
        " | watch WAV PIDFILE PID QUIET ME",
        file=sys.stderr,
    )
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
