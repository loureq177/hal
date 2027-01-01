"""Isolated headless Hyprland + Quickshell agent sandbox with live host peeking."""

from __future__ import annotations

import argparse
import contextlib
import dataclasses
import fcntl
import json
import os
import shutil
import signal
import struct
import subprocess
import sys
import tempfile
import time
import zlib
from collections.abc import Callable, Generator
from pathlib import Path
from typing import Any

from hal import HalError, health, ipc, system

DEFAULT_MONITORS = "1920x1080"
DEFAULT_SMOKE_MONITORS = "1920x1080@60@1.25,2560x1440@60@1.0"
DEFAULT_THEME = "catppuccin"
DEFAULT_WALLPAPER = ""
FALLBACK_WALLPAPER = "catppuccin.webp"
READY_TIMEOUT_SEC = 15.0
PEEK_MAP_TIMEOUT_SEC = 4.0
MARKER_NAME = "hal_sandbox"
LOCK_NAME = "hal-sandbox.lock"
PEEK_APP_CLASS = "hal.sandbox.peek"
SPECIAL_NAME = "sandbox"
RECORDING_RETENTION_DAYS = 30
RECORDING_FPS = 20

_SHIM_SCRIPTS: dict[str, str] = {
    "nmcli": "#!/usr/bin/env sh\nexit 0\n",
    "bluetoothctl": "#!/usr/bin/env sh\nexit 0\n",
    "tailscale": '#!/usr/bin/env sh\nprintf \'{"BackendState":"Stopped"}\\n\'\n',
    "brightnessctl": (
        "#!/usr/bin/env sh\n"
        'for arg in "$@"; do\n'
        '  [ "$arg" = "-m" ] && { printf "sandbox_bl0,backlight,180,70%%,255\\n"; exit 0; }\n'
        "done\n"
        "exit 0\n"
    ),
    "systemctl": (
        "#!/usr/bin/env sh\n"
        'for arg in "$@"; do\n'
        '  [ "$arg" = "is-active" ] && exit 3\n'
        "done\n"
        "exit 0\n"
    ),
}

_DBUS_CONF_TEMPLATE = """\
<!DOCTYPE busconfig PUBLIC "-//freedesktop//DTD D-Bus Bus Configuration 1.0//EN"
 "http://www.freedesktop.org/standards/dbus/1.0/busconfig.dtd">
<busconfig>
  <type>session</type>
  <listen>{address}</listen>
  <policy context="default">
    <allow send_destination="*" eavesdrop="true"/>
    <allow eavesdrop="true"/>
    <allow own="*"/>
  </policy>
</busconfig>
"""


def _opt_pid(raw: Any) -> int | None:
    if raw is None or raw == "":
        return None
    val = int(raw)
    return val if val > 1 else None


_STATE_FIELDS: tuple[tuple[str, str, Callable[[Any], Any]], ...] = (
    ("hyprland_pid", "hyprlandPid", lambda v: int(v or 0)),
    ("quickshell_pid", "quickshellPid", _opt_pid),
    ("dbus_pid", "dbusPid", _opt_pid),
    ("peek_pid", "peekPid", _opt_pid),
    ("recording_pid", "recordingPid", _opt_pid),
    ("recording_path", "recordingPath", lambda v: str(v) if v else None),
    ("wayland_display", "waylandDisplay", lambda v: str(v or "")),
    ("hyprland_signature", "hyprlandSignature", lambda v: str(v or "")),
    ("runtime_dir", "runtimeDir", lambda v: str(v or "")),
    ("root", "root", lambda v: str(v or "")),
    ("repo", "repo", lambda v: str(v or "")),
    ("monitors", "monitors", lambda v: [str(m) for m in (v or [])]),
    ("started_at", "startedAt", lambda v: float(v or 0.0)),
    ("env", "env", lambda v: {str(k): str(val) for k, val in (v or {}).items()}),
)


@dataclasses.dataclass(frozen=True)
class MonitorSpec:
    width: int
    height: int
    refresh_hz: int
    scale: float


@dataclasses.dataclass(frozen=True)
class SandboxPaths:
    root: Path
    home: Path
    runtime: Path
    config: Path
    cache: Path
    data: Path
    state: Path
    shims: Path
    logs: Path


@dataclasses.dataclass(frozen=True)
class SandboxState:
    hyprland_pid: int
    quickshell_pid: int | None
    dbus_pid: int | None
    peek_pid: int | None
    wayland_display: str
    hyprland_signature: str
    runtime_dir: str
    root: str
    repo: str
    monitors: list[str]
    started_at: float
    env: dict[str, str]
    recording_pid: int | None = None
    recording_path: str | None = None

    def to_json(self) -> dict[str, Any]:
        return {"pid": self.hyprland_pid, **{key: getattr(self, attr) for attr, key, _ in _STATE_FIELDS}}

    @classmethod
    def from_json(cls, data: dict[str, Any]) -> SandboxState | None:
        try:
            values = {attr: conv(data.get(key)) for attr, key, conv in _STATE_FIELDS}
            if not values["hyprland_pid"]:
                values["hyprland_pid"] = int(data.get("pid") or 0)
            return cls(**values) if values["hyprland_pid"] > 1 else None
        except (TypeError, ValueError):
            return None


def _find_wayland_socket(runtime_dir: Path) -> Path | None:
    return next(
        (p for p in sorted(runtime_dir.glob("wayland-*")) if not p.name.endswith(".lock") and p.is_socket()),
        None,
    )


def _spawn_logged(argv: list[str], env: dict[str, str], log_path: Path) -> subprocess.Popen[bytes]:
    with log_path.open("wb") as log:
        return subprocess.Popen(argv, env=env, stdout=log, stderr=subprocess.STDOUT, start_new_session=True)


def parse_monitors(raw: str) -> list[MonitorSpec]:
    specs: list[MonitorSpec] = []
    for item in (part.strip() for part in raw.split(",") if part.strip()):
        tokens = item.split("@")
        if len(tokens) > 3 or "x" not in tokens[0]:
            raise HalError(f"invalid monitor spec '{item}' (expected WxH[@Hz][@scale])", code=2)
        w_str, h_str = tokens[0].split("x", 1)
        try:
            width, height = int(w_str), int(h_str)
            refresh = int(tokens[1]) if len(tokens) >= 2 and tokens[1] else 60
            scale = float(tokens[2]) if len(tokens) == 3 and tokens[2] else 1.0
        except ValueError as exc:
            raise HalError(f"invalid numeric value in monitor spec '{item}'", code=2) from exc
        if width < 320 or height < 240 or refresh <= 0 or scale <= 0:
            raise HalError(f"out-of-range monitor spec '{item}'", code=2)
        specs.append(MonitorSpec(width=width, height=height, refresh_hz=refresh, scale=scale))
    if not specs:
        raise HalError("at least one monitor spec is required", code=2)
    return specs


def is_pid_alive(pid: int | None, expected_comm: str | tuple[str, ...] | None = None) -> bool:
    if pid is None or pid <= 1:
        return False
    stat = ipc.read_proc_stat(pid)
    if stat is None or stat[1] == "Z":
        return False
    if expected_comm is None:
        return True
    return stat[0] in expected_comm if isinstance(expected_comm, tuple) else stat[0] == expected_comm


_QS_COMMS = ("qs", "quickshell")
_PEEK_COMMS = ("python3", "python")
_REC_COMMS = ("wf-recorder",)


def _recordings_dir() -> Path:
    base = Path(os.environ.get("XDG_STATE_HOME") or Path.home() / ".local/state")
    return base / "hal/sandbox-recordings"


def _prune_old_recordings(directory: Path, now: float | None = None, retention_days: int = RECORDING_RETENTION_DAYS) -> int:
    if not directory.is_dir():
        return 0
    cutoff = (time.time() if now is None else now) - retention_days * 86400
    removed = 0
    for item in directory.glob("*.mp4"):
        with contextlib.suppress(OSError):
            if item.is_file() and item.stat().st_mtime < cutoff:
                item.unlink()
                removed += 1
    return removed


def _start_recording(inner_env: dict[str, str], logs_dir: Path, output_name: str) -> tuple[int | None, str | None]:
    recorder = shutil.which("wf-recorder")
    if not recorder:
        return None, None
    rec_dir = _recordings_dir()
    try:
        rec_dir.mkdir(parents=True, exist_ok=True)
    except OSError:
        return None, None
    _prune_old_recordings(rec_dir)
    stamp = time.strftime("%Y%m%d-%H%M%S", time.localtime())
    out_path = rec_dir / f"sandbox-{stamp}-{os.getpid()}.mp4"
    proc = _spawn_logged(
        [recorder, "-o", output_name, "-f", str(out_path), "-r", str(RECORDING_FPS)],
        inner_env,
        logs_dir / "recorder.log",
    )
    return proc.pid, str(out_path)


def _stop_recording(pid: int | None) -> None:
    if not is_pid_alive(pid, _REC_COMMS):
        return
    # SIGINT lets wf-recorder finalize the MP4 moov atom cleanly before Hyprland shuts down.
    _signal_pid(pid, _REC_COMMS, signal.SIGINT)
    if not ipc.wait_until(3.0, 0.05, lambda: not is_pid_alive(pid, _REC_COMMS)):
        _stop_pids([(pid, _REC_COMMS)])


def _marker_path(host_runtime: Path | None = None) -> Path:
    return (host_runtime if host_runtime is not None else ipc.runtime_dir()) / MARKER_NAME


def _write_state(state: SandboxState, host_runtime: Path | None = None) -> None:
    target = _marker_path(host_runtime)
    target.parent.mkdir(parents=True, exist_ok=True)
    tmp = target.with_name(f".{MARKER_NAME}.{os.getpid()}.tmp")
    tmp.write_text(json.dumps(state.to_json(), indent=2) + "\n", encoding="utf-8")
    tmp.replace(target)


def read_state(host_runtime: Path | None = None) -> SandboxState | None:
    path = _marker_path(host_runtime)
    if not path.is_file():
        return None
    try:
        raw = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return None
    return SandboxState.from_json(raw) if isinstance(raw, dict) else None


def _is_state_live(state: SandboxState) -> bool:
    return (
        is_pid_alive(state.hyprland_pid, "Hyprland")
        and bool(state.runtime_dir and state.wayland_display)
        and (Path(state.runtime_dir) / state.wayland_display).is_socket()
    )


@contextlib.contextmanager
def _sandbox_lock(host_runtime: Path | None = None) -> Generator[None, None, None]:
    base = host_runtime if host_runtime is not None else ipc.runtime_dir()
    base.mkdir(parents=True, exist_ok=True)
    with (base / LOCK_NAME).open("a+", encoding="utf-8") as lock_file:
        fcntl.flock(lock_file.fileno(), fcntl.LOCK_EX)
        try:
            yield
        finally:
            fcntl.flock(lock_file.fileno(), fcntl.LOCK_UN)


def _detect_repo(explicit: str | None) -> Path:
    repo = Path(explicit).expanduser().resolve() if explicit else Path(__file__).resolve().parents[4]
    if not (repo / "home/.config/hypr/hyprland.lua").is_file():
        raise HalError(f"not a hal repo checkout: {repo}")
    return repo


def _resolve_host_wayland(host_runtime: Path) -> Path:
    wl = os.environ.get("WAYLAND_DISPLAY", "")
    if wl:
        candidate = Path(wl) if os.path.isabs(wl) else host_runtime / wl
        if candidate.is_socket():
            return candidate
    if found := _find_wayland_socket(host_runtime):
        return found
    raise HalError(f"no active host Wayland socket found under {host_runtime}")


def _resolve_host_hypr_env(host_runtime: Path) -> dict[str, str]:
    wl = _resolve_host_wayland(host_runtime)
    env = dict(os.environ, XDG_RUNTIME_DIR=str(host_runtime), WAYLAND_DISPLAY=wl.name if wl.parent == host_runtime else str(wl))
    sig = env.get("HYPRLAND_INSTANCE_SIGNATURE", "")
    if (not sig or not (host_runtime / "hypr" / sig / ".socket.sock").is_socket()) and (found := ipc.latest_hypr_signature(host_runtime)):
        env["HYPRLAND_INSTANCE_SIGNATURE"] = found
    return env


def _make_paths(root: Path) -> SandboxPaths:
    paths = SandboxPaths(root, root / "h", root / "r", root / "c", root / "k", root / "d", root / "s", root / "b", root / "logs")
    for directory in dataclasses.astuple(paths):
        directory.mkdir(parents=True, exist_ok=True)
    paths.runtime.chmod(0o700)
    return paths


def _link_dir_entries(src_dir: Path, dst_dir: Path, *, skip: set[str] | None = None, recursive: bool = False) -> None:
    dst_dir.mkdir(parents=True, exist_ok=True)
    ignored = skip or set()
    for entry in sorted(src_dir.iterdir()):
        if entry.name in ignored:
            continue
        target = dst_dir / entry.name
        if recursive and entry.is_dir() and not entry.is_symlink():
            _link_dir_entries(entry, target, recursive=True)
        elif not target.exists() and not target.is_symlink():
            target.symlink_to(entry)


def _seed_shims(shims_dir: Path) -> None:
    for name, content in _SHIM_SCRIPTS.items():
        path = shims_dir / name
        path.write_text(content, encoding="utf-8")
        path.chmod(0o755)


def _read_icon_theme(config_dir: Path) -> str:
    try:
        return str(json.loads((config_dir / "quickshell/ui.json").read_text(encoding="utf-8")).get("theme", {}).get("icon") or "")
    except (OSError, ValueError):
        return ""


def _base_env(paths: SandboxPaths) -> dict[str, str]:
    env = {
        "PATH": ":".join((str(paths.shims), str(paths.home / ".local/bin"), os.environ.get("PATH", "/usr/bin"))),
        "HOME": str(paths.home),
        "USER": os.environ.get("USER", "sandbox"),
        "LOGNAME": os.environ.get("LOGNAME", "sandbox"),
        "TERM": os.environ.get("TERM", "xterm-256color"),
        "LANG": os.environ.get("LANG", "C.UTF-8"),
        "XDG_RUNTIME_DIR": str(paths.runtime),
        "XDG_CONFIG_HOME": str(paths.config),
        "XDG_CACHE_HOME": str(paths.cache),
        "XDG_DATA_HOME": str(paths.data),
        "XDG_STATE_HOME": str(paths.state),
        "XDG_CURRENT_DESKTOP": "Hyprland",
        "XDG_SESSION_DESKTOP": "Hyprland",
        "XDG_SESSION_TYPE": "wayland",
        "QT_QPA_PLATFORM": "wayland",
        "HAL_SANDBOX": "1",
        "HAL_SANDBOX_LOG_DIR": str(paths.logs),
        "HYPRLAND_NO_SD_NOTIFY": "1",
        "HYPRLAND_NO_CRASHREPORTER": "1",
        "PYTHONDONTWRITEBYTECODE": "1",
    }
    if icon_theme := _read_icon_theme(paths.config):
        env["QS_ICON_THEME"] = icon_theme
    return env


def _seed_configs(repo: Path, paths: SandboxPaths, wallpaper: str, theme: str | None) -> None:
    repo_home, repo_cfg = repo / "home", repo / "home/.config"
    local_dir = paths.home / ".local"
    local_dir.mkdir(parents=True, exist_ok=True)
    for name in ("bin", "lib", "libexec"):
        if (src := repo_home / ".local" / name).exists():
            (local_dir / name).symlink_to(src)

    _link_dir_entries(repo_cfg, paths.config, skip={"hypr", "quickshell", "apps", "ui"}, recursive=True)
    _link_dir_entries(repo_cfg / "hypr", paths.config / "hypr", skip={"local.lua", "settings.lua", "displays.lua"})
    (paths.config / "hypr/settings.lua").write_text('return { ["misc:disable_watchdog_warning"] = true }\n', encoding="utf-8")
    _link_dir_entries(repo_cfg / "quickshell", paths.config / "quickshell", skip={"prefs.json", "ui.json"})
    (paths.config / "quickshell/prefs.json").write_text('{"barPosition": "top"}\n', encoding="utf-8")
    shutil.copytree(repo_cfg / "ui", paths.config / "ui")

    (paths.config / "apps").mkdir(parents=True, exist_ok=True)
    shutil.copy2(repo_cfg / "apps/catalog.toml", paths.config / "apps/catalog.toml")

    base_env = _base_env(paths)
    if (apply_apps := repo_home / ".local/libexec/hal/apply-apps").is_file():
        subprocess.run([str(apply_apps)], env=base_env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False)
    if (apply_ui := repo_home / ".local/libexec/hal/apply-ui").is_file():
        argv = [str(apply_ui), "--no-reload"]
        if theme:
            argv.insert(1, f"--set=theme.name={theme}")
        res = subprocess.run(argv, env=base_env, capture_output=True, text=True, check=False)
        if res.returncode != 0:
            raise HalError(f"failed to apply sandbox theme '{theme or 'default'}': {(res.stderr or res.stdout or '').strip() or f'exit {res.returncode}'}")

    _seed_wallpaper(paths, wallpaper, theme)


def _theme_wallpaper_stem(config_dir: Path, theme: str | None) -> str:
    if not theme:
        return ""
    try:
        import tomllib

        data = tomllib.loads((config_dir / "ui/themes" / f"{theme}.toml").read_text(encoding="utf-8"))
        return str(data.get("wallpaper") or "")
    except (OSError, ValueError):
        return ""


def _resolve_wallpaper(wp_dir: Path, name: str) -> Path:
    if name:
        direct = wp_dir / name
        if direct.is_file():
            return direct
        for ext in (".webp", ".jpg", ".jpeg", ".png"):
            cand = wp_dir / f"{name}{ext}"
            if cand.is_file():
                return cand
    return wp_dir / FALLBACK_WALLPAPER


def _seed_wallpaper(paths: SandboxPaths, wallpaper: str, theme: str | None = None) -> None:
    if wallpaper and wallpaper.lower() == "none":
        return
    wp_dir = paths.config / "hypr/wallpapers"
    wanted = wallpaper or _theme_wallpaper_stem(paths.config, theme)
    wp_path = _resolve_wallpaper(wp_dir, wanted)
    if wp_path.is_file():
        wp_cache = paths.cache / "wallpaper"
        wp_cache.mkdir(parents=True, exist_ok=True)
        (wp_cache / "current").write_text(f"{wp_path}\n", encoding="utf-8")


def _start_private_dbus(socket_path: Path) -> tuple[subprocess.Popen[bytes], str]:
    addr = f"unix:path={socket_path}"
    # Minimal bus config without standard_session_servicedirs prevents activating host portals
    # (e.g. xdg-desktop-portal-hyprland) inside the ephemeral sandbox.
    conf_path = socket_path.with_suffix(".conf")
    conf_path.write_text(_DBUS_CONF_TEMPLATE.format(address=addr), encoding="utf-8")
    proc = subprocess.Popen(
        [ipc.find_bin("dbus-daemon"), f"--config-file={conf_path}", "--nofork", "--nopidfile"],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        start_new_session=True,
    )

    def ready() -> bool:
        if proc.poll() is not None:
            raise HalError(f"private dbus-daemon exited early ({proc.returncode})")
        return socket_path.is_socket()

    if not ipc.wait_until(5.0, 0.05, ready):
        proc.terminate()
        raise HalError("timed out waiting for private dbus-daemon")
    return proc, addr


def _wait_hyprland(runtime_dir: Path, proc: subprocess.Popen[bytes]) -> tuple[str, str]:
    def ready() -> tuple[str, str] | None:
        if proc.poll() is not None:
            raise HalError(f"sandbox Hyprland exited early (code {proc.returncode})")
        sig, sock = ipc.latest_hypr_signature(runtime_dir), _find_wayland_socket(runtime_dir)
        return (sig, sock.name) if sig and sock else None

    result = ipc.wait_until(READY_TIMEOUT_SEC, 0.1, ready)
    if not result:
        raise HalError("timed out waiting for sandbox Hyprland socket")
    return result


def _configure_headless_monitors(specs: list[MonitorSpec], env: dict[str, str]) -> list[str]:
    hyprctl = ipc.find_bin("hyprctl")
    names: list[str] = []
    x_offset = 0
    for idx, spec in enumerate(specs, start=1):
        name = f"HEADLESS-{idx}"
        ipc.run([hyprctl, "output", "create", "headless", name], env=env, check=True)
        lua = f'hl.monitor({{ output = "{name}", mode = "{spec.width}x{spec.height}@{spec.refresh_hz}", position = "{x_offset}x0", scale = {spec.scale} }})'
        ipc.hypr_eval(lua, env=env)
        names.append(f"{name}:{spec.width}x{spec.height}@{spec.refresh_hz}@{spec.scale:g}")
        x_offset += round(spec.width / spec.scale)
    ipc.run([hyprctl, "output", "remove", "WAYLAND-1"], env=env)
    time.sleep(0.15)
    return names


def _wait_quickshell(env: dict[str, str], proc: subprocess.Popen[bytes]) -> None:
    qs_bin = ipc.find_bin("qs")

    def ready() -> bool:
        if proc.poll() is not None:
            raise HalError(f"sandbox Quickshell exited early (code {proc.returncode})")
        return ipc.run([qs_bin, "ipc", "call", "hal", "state"], env=env, timeout=3.0).returncode == 0

    if not ipc.wait_until(READY_TIMEOUT_SEC, 0.15, ready):
        raise HalError("timed out waiting for sandbox Quickshell IPC")


def _signal_pid(pid: int | None, expected_comm: str | tuple[str, ...] | None, sig: int) -> None:
    if not is_pid_alive(pid, expected_comm):
        return
    assert pid is not None
    with contextlib.suppress(ProcessLookupError, PermissionError):
        # Processes spawned with start_new_session=True lead their own process group;
        # signal the group so background children cannot outlive sandbox teardown.
        pgid = os.getpgid(pid)
        os.killpg(pgid, sig) if pgid == pid else os.kill(pid, sig)


def _stop_pids(targets: list[tuple[int | None, str | tuple[str, ...] | None]]) -> None:
    for pid, comm in targets:
        _signal_pid(pid, comm, signal.SIGTERM)
    if not ipc.wait_until(2.0, 0.05, lambda: not any(is_pid_alive(pid, comm) for pid, comm in targets)):
        for pid, comm in targets:
            _signal_pid(pid, comm, signal.SIGKILL)


def _cleanup_state(state: SandboxState | None, host_runtime: Path) -> None:
    if state is not None:
        _stop_recording(state.recording_pid)
        _stop_pids([(state.peek_pid, _PEEK_COMMS), (state.quickshell_pid, _QS_COMMS), (state.dbus_pid, "dbus-daemon")])
        # Hyprland 0.57.x segfaults inside Lua teardown (~CHLWorkspace) on SIGTERM/exit and triggers
        # systemd-coredump; once all sandbox clients and D-Bus have exited, SIGKILL avoids spurious cores.
        _signal_pid(state.hyprland_pid, "Hyprland", signal.SIGKILL)
        ipc.wait_until(2.0, 0.05, lambda: not is_pid_alive(state.hyprland_pid, "Hyprland"))
        if state.root and Path(state.root).name.startswith("hs-"):
            shutil.rmtree(state.root, ignore_errors=True)
    _marker_path(host_runtime).unlink(missing_ok=True)


def _launch_sandbox(args: argparse.Namespace, specs: list[MonitorSpec], repo: Path, host_runtime: Path) -> SandboxState:
    host_wayland = _resolve_host_wayland(host_runtime)
    root = Path(tempfile.mkdtemp(prefix="hs-", dir="/tmp"))
    paths = _make_paths(root)
    dbus_proc = hypr_proc = qs_proc = None
    try:
        _seed_shims(paths.shims)
        _seed_configs(repo, paths, args.wallpaper, args.theme)
        env = _base_env(paths)

        dbus_proc, env["DBUS_SESSION_BUS_ADDRESS"] = _start_private_dbus(paths.runtime / "bus")
        hypr_proc = _spawn_logged(
            [ipc.find_bin("Hyprland"), "--config", str(paths.config / "hypr/hyprland.lua")],
            dict(env, WAYLAND_DISPLAY=str(host_wayland)),
            paths.logs / "hyprland.log",
        )
        sig, sock = _wait_hyprland(paths.runtime, hypr_proc)
        inner_env = dict(env, HYPRLAND_INSTANCE_SIGNATURE=sig, WAYLAND_DISPLAY=sock)
        monitors = _configure_headless_monitors(specs, inner_env)

        if not args.no_shell:
            qs_proc = _spawn_logged(
                [ipc.find_bin("qs"), "-p", str(paths.config / "quickshell/shell.qml")],
                inner_env,
                paths.logs / "quickshell.log",
            )
            _wait_quickshell(inner_env, qs_proc)

        rec_pid, rec_path = (None, None)
        if not getattr(args, "no_record", False) and monitors:
            rec_pid, rec_path = _start_recording(inner_env, paths.logs, monitors[0].split(":", 1)[0])

        return SandboxState(
            hyprland_pid=hypr_proc.pid,
            quickshell_pid=qs_proc.pid if qs_proc is not None else None,
            dbus_pid=dbus_proc.pid,
            peek_pid=None,
            recording_pid=rec_pid,
            recording_path=rec_path,
            wayland_display=sock,
            hyprland_signature=sig,
            runtime_dir=str(paths.runtime),
            root=str(paths.root),
            repo=str(repo),
            monitors=monitors,
            started_at=time.time(),
            env=inner_env,
        )
    except Exception:
        _stop_pids([(qs_proc.pid if qs_proc else None, _QS_COMMS), (dbus_proc.pid if dbus_proc else None, "dbus-daemon")])
        _signal_pid(hypr_proc.pid if hypr_proc else None, "Hyprland", signal.SIGKILL)
        shutil.rmtree(root, ignore_errors=True)
        raise


def _start_sandbox(args: argparse.Namespace) -> dict[str, Any]:
    if os.environ.get("HAL_SANDBOX") == "1":
        raise HalError("already running inside a HAL sandbox")
    specs, repo, host_runtime = parse_monitors(args.monitors), _detect_repo(args.repo), ipc.runtime_dir()
    with _sandbox_lock(host_runtime):
        if (existing := read_state(host_runtime)) is not None:
            if _is_state_live(existing):
                if args.reuse:
                    return _status_payload(existing, host_runtime)
                raise HalError(f"sandbox already running (pid {existing.hyprland_pid})", tip="run 'hal sandbox stop' or pass '--reuse'")
            _cleanup_state(existing, host_runtime)
        state = _launch_sandbox(args, specs, repo, host_runtime)
        _write_state(state, host_runtime)
        if not getattr(args, "no_peek", False):
            state = _prewarm_peek(state, host_runtime)
        return _status_payload(state, host_runtime)


def _stop_sandbox() -> dict[str, Any]:
    host_runtime = ipc.runtime_dir()
    with _sandbox_lock(host_runtime):
        state = read_state(host_runtime)
        was_running = state is not None and _is_state_live(state)
        alerts: list[dict[str, Any]] = []
        if state is not None and state.root:
            log_dir = Path(state.root) / "logs"
            if log_dir.is_dir():
                rt = health._scan_runtime_errors(False, log_dir=str(log_dir))
                alerts = list(rt.get("recent") or [])
        _cleanup_state(state, host_runtime)
        payload: dict[str, Any] = {"stopped": True, "wasRunning": was_running}
        if alerts:
            payload["alerts"] = alerts
        return payload


def _status_payload(state: SandboxState | None, host_runtime: Path) -> dict[str, Any]:
    if state is None:
        return {"running": False}
    return {
        "running": True,
        "hyprlandPid": state.hyprland_pid,
        "quickshellPid": state.quickshell_pid if is_pid_alive(state.quickshell_pid, _QS_COMMS) else None,
        "waylandDisplay": state.wayland_display,
        "hyprlandSignature": state.hyprland_signature,
        "runtimeDir": state.runtime_dir,
        "monitors": state.monitors,
        "peeking": is_pid_alive(state.peek_pid, _PEEK_COMMS),
        "recording": state.recording_path,
        "repo": state.repo,
        "logDir": str(Path(state.root) / "logs"),
        "marker": str(_marker_path(host_runtime)),
    }


def _status_sandbox() -> dict[str, Any]:
    host_runtime = ipc.runtime_dir()
    with _sandbox_lock(host_runtime):
        state = read_state(host_runtime)
        if state is not None and not _is_state_live(state):
            _cleanup_state(state, host_runtime)
            state = None
        return _status_payload(state, host_runtime)


def _require_live_state(host_runtime: Path, *, locked: bool = False) -> SandboxState:
    if (state := read_state(host_runtime)) is not None and _is_state_live(state):
        return state
    if state is not None:
        with contextlib.nullcontext() if locked else _sandbox_lock(host_runtime):
            if (fresh := read_state(host_runtime)) is not None and _is_state_live(fresh):
                return fresh
            if fresh is not None:
                _cleanup_state(fresh, host_runtime)
    raise HalError("no running agent sandbox", tip="start one with 'hal sandbox start'")


def _exec_sandbox(cmd: list[str]) -> int:
    clean = cmd[1:] if cmd and cmd[0] == "--" else cmd
    if not clean:
        raise HalError("sandbox exec requires a command", code=2, tip="example: hal sandbox exec hal panel open actions")
    state = _require_live_state(ipc.runtime_dir())
    try:
        return subprocess.run(clean, env=state.env, check=False).returncode
    except FileNotFoundError as exc:
        raise HalError(f"command not found in sandbox: {clean[0]}") from exc


def _capture_sandbox(args: argparse.Namespace) -> dict[str, Any]:
    state = _require_live_state(ipc.runtime_dir())
    output = Path(args.output or f"/tmp/hal-sandbox-{int(time.time())}.png").expanduser()
    output.parent.mkdir(parents=True, exist_ok=True)
    cmd = system._grim_args([ipc.find_bin("grim")], args.geom, args.monitor, str(output))
    ipc.run(cmd, env=state.env, timeout=10.0, check=True)
    return {"path": str(output), "bytes": output.stat().st_size, "monitor": args.monitor or "all"}


def _peek_script_path() -> Path:
    for candidate in (Path(__file__).resolve().parents[1] / "dotfiles/sandbox-peek.py", Path.home() / ".local/lib/dotfiles/sandbox-peek.py"):
        if candidate.is_file():
            return candidate
    raise HalError("sandbox peek viewer not found: .local/lib/dotfiles/sandbox-peek.py")


def _host_special_call(fn: str, host_env: dict[str, str]) -> None:
    with contextlib.suppress(HalError):
        ipc.hypr_dispatch(f'function() require("hyprland.quickapps").{fn}("{SPECIAL_NAME}") end', env=host_env)


def _has_mapped_peek(host_env: dict[str, str]) -> bool:
    try:
        clients = ipc.hypr_json("clients", timeout=3.0, env=host_env)
    except (HalError, ValueError):
        return False
    return isinstance(clients, list) and any(c.get("class") == PEEK_APP_CLASS and c.get("mapped") for c in clients)


def _wait_peek_window(host_env: dict[str, str], proc: subprocess.Popen[bytes]) -> bool:
    def check() -> bool | str:
        if proc.poll() is not None:
            return "exited"
        return _has_mapped_peek(host_env)

    return ipc.wait_until(PEEK_MAP_TIMEOUT_SEC, 0.08, check) is True


def _prewarm_peek(state: SandboxState, host_runtime: Path) -> SandboxState:
    """Spawn the read-only peek viewer silently on special:sandbox so SUPER+SHIFT+A opens instantly."""
    try:
        host_env = _resolve_host_hypr_env(host_runtime)
        peek_script = _peek_script_path()
    except HalError:
        return state
    peek_log_path = Path(state.root) / "logs/peek.log"
    proc = _spawn_logged(
        [sys.executable, str(peek_script), "--state", str(_marker_path(host_runtime))],
        host_env,
        peek_log_path,
    )
    updated = dataclasses.replace(state, peek_pid=proc.pid)
    _write_state(updated, host_runtime)
    return updated


def _peek_sandbox(close_only: bool) -> dict[str, Any]:
    host_runtime = ipc.runtime_dir()
    with _sandbox_lock(host_runtime):
        state = _require_live_state(host_runtime, locked=True)
        host_env = _resolve_host_hypr_env(host_runtime)
        if close_only:
            _stop_pids([(state.peek_pid, _PEEK_COMMS)])
            _write_state(dataclasses.replace(state, peek_pid=None), host_runtime)
            return {"peeking": False, "closed": True}

        if is_pid_alive(state.peek_pid, _PEEK_COMMS):
            if _has_mapped_peek(host_env):
                _host_special_call("toggle", host_env)
                return {"peeking": True, "toggled": True, "pid": state.peek_pid}
            if ipc.wait_until(
                PEEK_MAP_TIMEOUT_SEC,
                0.05,
                lambda: _has_mapped_peek(host_env) or (False if is_pid_alive(state.peek_pid, _PEEK_COMMS) else "exited"),
            ) is True:
                _host_special_call("show", host_env)
                return {"peeking": True, "started": True, "pid": state.peek_pid}

        _stop_pids([(state.peek_pid, _PEEK_COMMS)])
        peek_log_path = Path(state.root) / "logs/peek.log"
        proc = _spawn_logged(
            [sys.executable, str(_peek_script_path()), "--state", str(_marker_path(host_runtime))],
            host_env,
            peek_log_path,
        )
        _write_state(dataclasses.replace(state, peek_pid=proc.pid), host_runtime)
        if not _wait_peek_window(host_env, proc):
            _stop_pids([(proc.pid, _PEEK_COMMS)])
            _write_state(dataclasses.replace(state, peek_pid=None), host_runtime)
            raise HalError("sandbox peek viewer failed to open", tip=f"inspect {peek_log_path}")
        _host_special_call("show", host_env)
        return {"peeking": True, "started": True, "pid": proc.pid}


def _parse_subargs(prog: str, specs: tuple[tuple[str, dict[str, Any]], ...], rest: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(prog=prog, add_help=True)
    for flag, kwargs in specs:
        parser.add_argument(flag, **kwargs)
    try:
        return parser.parse_args(rest)
    except SystemExit as exc:
        if exc.code == 0:
            raise
        raise HalError(f"invalid arguments for '{prog}'", code=2) from exc


_START_ARGS: tuple[tuple[str, dict[str, Any]], ...] = (
    ("--monitors", {"default": DEFAULT_MONITORS, "help": "Comma-separated WxH[@Hz][@scale] virtual monitors"}),
    ("--repo", {"default": None, "help": "Path to hal checkout (defaults to current install)"}),
    ("--wallpaper", {"default": DEFAULT_WALLPAPER, "help": "Bundled wallpaper filename/stem, 'none', or empty for theme default"}),
    ("--theme", {"default": DEFAULT_THEME, "help": f"Theme name to apply inside the sandbox (default: {DEFAULT_THEME})"}),
    ("--no-shell", {"action": "store_true", "help": "Start isolated Hyprland without Quickshell"}),
    ("--no-peek", {"action": "store_true", "help": "Skip pre-warming the hidden host peek viewer"}),
    ("--no-record", {"action": "store_true", "help": "Disable default MP4 session recording"}),
    ("--reuse", {"action": "store_true", "help": "Return existing running sandbox instead of failing"}),
)
_CAPTURE_ARGS: tuple[tuple[str, dict[str, Any]], ...] = (
    ("output", {"nargs": "?", "default": None, "help": "Output PNG path"}),
    ("--monitor", {"default": None, "help": "Virtual monitor name (e.g. HEADLESS-1)"}),
    ("--geom", {"default": None, "help": "Region geometry 'X,Y WxH'"}),
)
_SMOKE_ARGS: tuple[tuple[str, dict[str, Any]], ...] = (
    ("--monitors", {"default": DEFAULT_SMOKE_MONITORS, "help": "Virtual monitors for smoke (default: 2-monitor fractional scale)"}),
    ("--repo", {"default": None, "help": "Path to hal checkout (defaults to current install)"}),
    ("--keep", {"action": "store_true", "help": "Keep sandbox running after smoke tour finishes"}),
    ("--reuse", {"action": "store_true", "help": "Run against an already-running sandbox if present"}),
    ("--visual-dir", {"default": None, "help": "Offline PNG visual-diff baseline directory (8 deterministic views)"}),
    ("--update-baselines", {"action": "store_true", "help": "Write/overwrite PNG baselines inside --visual-dir"}),
    ("--ssim-min", {"type": float, "default": 0.98, "help": "Minimum structural SSIM score for --visual-dir checks"}),
)
_SMOKE_VISUAL_VIEWS: tuple[tuple[str, str, str], ...] = (
    ("desktop", "", ""), ("launcher", "launcher", ""), ("launcher_settings", "launcher", "settings"),
    ("actions", "actions", ""), ("actions_sound", "actions", "sound"), ("notifications", "notifications", ""),
    ("look", "look", ""), ("power", "power", ""),
)
_SMOKE_PANELS: tuple[tuple[str, str], ...] = (
    ("launcher", ""),
    ("launcher", "emoji"),
    ("launcher", "clipboard"),
    ("launcher", "settings"),
    ("launcher", "keys"),
    ("actions", ""),
    ("actions", "network"),
    ("actions", "bluetooth"),
    ("actions", "sound"),
    ("actions", "record"),
    ("notifications", ""),
    ("weather", ""),
    ("agents", ""),
    ("look", ""),
    ("power", ""),
)


def _smoke_hal_json(env: dict[str, str], *argv: str) -> Any:
    res = ipc.run(["hal", *argv, "--json"], env=env, timeout=10.0, check=True)
    try:
        return json.loads(res.stdout.decode(errors="replace"))
    except json.JSONDecodeError as exc:
        raise HalError(f"hal {' '.join(argv)} returned invalid JSON") from exc


def _smoke_panels(env: dict[str, str]) -> list[str]:
    checked: list[str] = []
    for panel, mode in _SMOKE_PANELS:
        argv = ("panel", "open", panel, *([mode] if mode else ()))
        _smoke_hal_json(env, *argv)
        if not ipc.wait_until(2.0, 0.05, lambda p=panel: _smoke_hal_json(env, "panel", "status").get("active") == p):
            raise HalError(f"sandbox smoke: panel '{panel}' ({mode or 'default'}) failed to open")
        checked.append(f"{panel}:{mode}" if mode else panel)
    _smoke_hal_json(env, "panel", "close")
    return checked


def _smoke_notifications(env: dict[str, str]) -> bool:
    if not shutil.which("notify-send") or not shutil.which("gdbus"):
        return False
    proc = subprocess.Popen(
        ["notify-send", "-a", "Smoke", "-A", "copy=Copy", "Smoke title", "Smoke body"],
        env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
    )
    try:
        nid: int | None = None

        def _has_action() -> bool:
            nonlocal nid
            items = _smoke_hal_json(env, "notifications", "list").get("items") or []
            for item in items:
                if item.get("app") == "Smoke" and any(a.get("id") == "copy" for a in (item.get("actions") or [])):
                    nid = int(item["id"])
                    return True
            return False

        if not ipc.wait_until(3.0, 0.08, _has_action) or nid is None:
            raise HalError("sandbox smoke: notification action button did not appear")

        ipc.run(
            [
                "gdbus", "call", "--session",
                "--dest", "org.freedesktop.Notifications",
                "--object-path", "/org/freedesktop/Notifications",
                "--method", "org.freedesktop.Notifications.CloseNotification",
                str(nid),
            ],
            env=env, timeout=5.0, check=True,
        )

        def _cleared() -> bool:
            items = _smoke_hal_json(env, "notifications", "list").get("items") or []
            return any(int(item.get("id", -1)) == nid and not (item.get("actions") or []) for item in items)

        if not ipc.wait_until(3.0, 0.08, _cleared):
            raise HalError("sandbox smoke: stale notification action button did not clear on CloseNotification")
        _smoke_hal_json(env, "notifications", "clear")
        return True
    finally:
        with contextlib.suppress(OSError):
            proc.terminate()
            proc.wait(timeout=1.0)


_DUMMY_WIN_PY = (
    "import gi, signal; gi.require_version('Gtk', '4.0'); from gi.repository import Gtk; "
    "app = Gtk.Application(application_id='hal.sandbox.dummy'); "
    "app.connect('activate', lambda a: Gtk.ApplicationWindow(application=a, title='SmokeWin').present()); "
    "signal.signal(signal.SIGTERM, lambda *_: app.quit()); app.run(None)"
)


def _wait_or_fail(timeout: float, pred: Callable[[], Any], msg: str) -> Any:
    if (res := ipc.wait_until(timeout, 0.05, pred)):
        return res
    raise HalError(f"sandbox smoke: {msg}")


def _wait_layers_on(env: dict[str, str], names: list[str], min_each: int = 1) -> dict[str, int]:
    counts: dict[str, int] = {}

    def _ready() -> bool:
        raw = ipc.hypr_json("layers", timeout=5.0, env=env)
        counts.clear()
        for mon, info in (raw if isinstance(raw, dict) else {}).items():
            counts[str(mon)] = sum(1 for es in ((info or {}).get("levels") or {}).values() for x in (es or []) if x.get("namespace") == "quickshell")
        return all(counts.get(n, 0) >= min_each for n in names)

    _wait_or_fail(4.0, _ready, f"expected >={min_each} quickshell layer(s) on {names}, got {counts}")
    return counts


def _smoke_launcher_keys(env: dict[str, str]) -> bool:
    _smoke_hal_json(env, "panel", "open", "launcher", "settings")
    _wait_or_fail(2.0, lambda: _smoke_hal_json(env, "panel", "status").get("active") == "launcher", "launcher failed to open")
    if not (wtype := shutil.which("wtype")):
        _smoke_hal_json(env, "panel", "close")
        return False
    for argv in ([wtype, "j", "k", "l", "h"], [wtype, "/", "font"], [wtype, "-k", "Escape"], [wtype, "-k", "Escape"]):
        ipc.run(argv, env=env, timeout=3.0)
        time.sleep(0.05)
    if not ipc.wait_until(1.2, 0.05, lambda: _smoke_hal_json(env, "panel", "status").get("active") == ""):
        _smoke_hal_json(env, "panel", "close")
    return True


def _smoke_settings_and_theme(env: dict[str, str]) -> dict[str, bool]:
    for act, val, expect in (("set", "bottom", "bottom"), ("reset", "", "top")):
        _smoke_hal_json(env, "prefs", act, "barPosition", *([val] if val else ()))
        if _smoke_hal_json(env, "prefs", "get", "barPosition").get("value") != expect:
            raise HalError(f"sandbox smoke: prefs {act} barPosition failed")
    _smoke_hal_json(env, "look", "set", "rounding.window=16")
    _smoke_hal_json(env, "look", "reset", "rounding.window")
    for theme in ("dracula", DEFAULT_THEME):
        _smoke_hal_json(env, "look", "theme", theme)
        _wait_or_fail(4.0, lambda t=theme: _smoke_hal_json(env, "look", "status").get("theme") == t, f"theme switch '{theme}' failed")
    return {"prefsReset": True, "themeSwitched": True}


def _smoke_quickapp_fullscreen_osd(env: dict[str, str], mon_names: list[str]) -> dict[str, Any]:
    win_proc = subprocess.Popen([sys.executable, "-c", _DUMMY_WIN_PY], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
    try:
        addr = _wait_or_fail(4.0, lambda: next((str(w["address"]) for w in _smoke_hal_json(env, "window", "list") if w.get("class") == "hal.sandbox.dummy"), None), "test window did not map")
        _smoke_hal_json(env, "window", "move", "special:activity", addr)
        for mon in mon_names:
            ipc.hypr_dispatch(f'hl.dsp.focus({{ monitor = "{mon}" }})', env=env)
            _smoke_hal_json(env, "workspace", "special", "toggle", "activity")
            time.sleep(0.06)
        _smoke_hal_json(env, "workspace", "special", "toggle", "activity")
        _smoke_hal_json(env, "window", "move", "1", addr)
        _smoke_hal_json(env, "window", "fullscreen", addr)
        _wait_or_fail(2.0, lambda: bool((_smoke_hal_json(env, "window", "active") or {}).get("fullscreen")), "fullscreen did not activate")
        _smoke_hal_json(env, "brightness", "step", "+5")
        layers = _wait_layers_on(env, mon_names, min_each=1)
        _smoke_hal_json(env, "window", "fullscreen", addr)
        return {"monitorsWithLayers": layers, "fullscreenVerified": True}
    finally:
        _signal_pid(win_proc.pid, None, signal.SIGTERM)
        with contextlib.suppress(subprocess.TimeoutExpired):
            win_proc.wait(timeout=2.0)


def _smoke_monitor_hotplug(env: dict[str, str], specs: list[MonitorSpec]) -> bool:
    if len(specs) < 2:
        return False
    hyprctl = ipc.find_bin("hyprctl")
    ipc.run([hyprctl, "output", "remove", "HEADLESS-2"], env=env, check=True)
    _wait_or_fail(3.0, lambda: len(_smoke_hal_json(env, "monitor", "list").get("monitors") or []) == 1, "HEADLESS-2 unplug failed")
    s1, s2 = specs[0], specs[1]
    ipc.run([hyprctl, "output", "create", "headless", "HEADLESS-2"], env=env, check=True)
    ipc.hypr_eval(f'hl.monitor({{ output = "HEADLESS-2", mode = "{s2.width}x{s2.height}@{s2.refresh_hz}", position = "{round(s1.width / s1.scale)}x0", scale = {s2.scale} }})', env=env)
    _wait_or_fail(4.0, lambda: (o := _smoke_hal_json(env, "monitor", "layout")) and len(o.get("monitors") or []) == len(specs) and bool((o.get("layout") or {}).get("valid")), "HEADLESS-2 replug failed")
    _wait_layers_on(env, [f"HEADLESS-{i}" for i in range(1, len(specs) + 1)], min_each=1)
    return True


def _write_png_rgb(path: Path, w: int, h: int, rgb: bytes | bytearray) -> None:
    def chunk(tag: bytes, data: bytes) -> bytes:
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)

    raw = b"".join(b"\x00" + bytes(rgb[y * w * 3 : (y + 1) * w * 3]) for y in range(h))
    ihdr = struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0)
    path.write_bytes(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b""))


def _read_png_rgb(path: Path) -> tuple[int, int, bytes]:
    data = path.read_bytes()
    if data[:8] != b"\x89PNG\r\n\x1a\n":
        raise HalError(f"invalid PNG: {path.name}")
    pos, w, h, ct, idat = 8, 0, 0, 0, bytearray()
    while pos + 8 <= len(data):
        n, tag = struct.unpack(">I4s", data[pos : pos + 8])
        body, pos = data[pos + 8 : pos + 8 + n], pos + 12 + n
        if tag == b"IHDR":
            w, h, depth, ct, _, _, ilace = struct.unpack(">IIBBBBB", body)
            if depth != 8 or ct not in (2, 6) or ilace:
                raise HalError(f"unsupported PNG {path.name}: depth={depth} color={ct}")
        elif tag == b"IDAT":
            idat.extend(body)
    bpp, raw = (3 if ct == 2 else 4), zlib.decompress(bytes(idat))
    stride, prev, out = w * bpp, bytearray(w * bpp), bytearray()
    for y in range(h):
        flt, row = raw[y * (stride + 1)], bytearray(raw[y * (stride + 1) + 1 : (y + 1) * (stride + 1)])
        if flt:
            for i in range(stride):
                a, b, c = (row[i - bpp] if i >= bpp else 0), prev[i], (prev[i - bpp] if i >= bpp else 0)
                p = a + b - c
                paeth = a if abs(p - a) <= abs(p - b) and abs(p - a) <= abs(p - c) else (b if abs(p - b) <= abs(p - c) else c)
                row[i] = (row[i] + (0, a, b, (a + b) >> 1, paeth)[flt]) & 0xFF
        prev = row
        out.extend(row if bpp == 3 else bytearray(v for j, v in enumerate(row) if j % 4 != 3))
    return w, h, bytes(out)


def _compare_png_ssim(baseline_path: Path, actual_path: Path, diff_path: Path) -> tuple[float, float]:
    bw, bh, a = _read_png_rgb(baseline_path)
    aw, ah, b = _read_png_rgb(actual_path)
    if (bw, bh) != (aw, ah):
        raise HalError(f"visual diff size mismatch for {baseline_path.name}: {(bw, bh)} != {(aw, ah)}")
    n, vis, diff_count = bw * bh, bytearray(b), 0
    la, lb = [0.0] * n, [0.0] * n
    for p in range(n):
        i = p * 3
        la[p] = 0.299 * a[i] + 0.587 * a[i + 1] + 0.114 * a[i + 2]
        lb[p] = 0.299 * b[i] + 0.587 * b[i + 1] + 0.114 * b[i + 2]
        if abs(a[i] - b[i]) > 8 or abs(a[i + 1] - b[i + 1]) > 8 or abs(a[i + 2] - b[i + 2]) > 8:
            diff_count += 1
            vis[i : i + 3] = b"\xff\x30\x50"
    c1, c2, ssim_sum, blocks = (0.01 * 255) ** 2, (0.03 * 255) ** 2, 0.0, 0
    for by in range(0, (bh // 8) * 8, 8):
        for bx in range(0, (bw // 8) * 8, 8):
            sa = sb = saa = sbb = sab = 0.0
            for dy in range(8):
                off = (by + dy) * bw + bx
                for dx in range(8):
                    va, vb = la[off + dx], lb[off + dx]
                    sa += va
                    sb += vb
                    saa += va * va
                    sbb += vb * vb
                    sab += va * vb
            ma, mb = sa / 64.0, sb / 64.0
            va, vb, cov = max(0.0, saa / 64.0 - ma * ma), max(0.0, sbb / 64.0 - mb * mb), sab / 64.0 - ma * mb
            ssim_sum += ((2 * ma * mb + c1) * (2 * cov + c2)) / ((ma * ma + mb * mb + c1) * (va + vb + c2))
            blocks += 1
    ssim = ssim_sum / blocks if blocks else 1.0
    if ssim < 1.0 and diff_count:
        _write_png_rgb(diff_path, aw, ah, vis)
    return round(ssim, 4), round(diff_count / n if n else 0.0, 4)


def _smoke_visual_diff(env: dict[str, str], visual_dir: str, update: bool, ssim_min: float, monitor: str) -> list[dict[str, Any]]:
    base_dir, grim, results = Path(visual_dir).expanduser().resolve(), ipc.find_bin("grim"), []
    base_dir.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="hal-vis-") as td:
        for view, panel, mode in _SMOKE_VISUAL_VIEWS:
            _smoke_hal_json(env, "panel", *(["open", panel, *([mode] if mode else ())] if panel else ["close"]))
            if panel:
                ipc.wait_until(2.0, 0.05, lambda p=panel: _smoke_hal_json(env, "panel", "status").get("active") == p)
            time.sleep(0.25)
            shot, baseline = Path(td) / f"{view}.png", base_dir / f"{view}.png"
            ipc.run([grim, "-o", monitor, str(shot)], env=env, timeout=10.0, check=True)
            if update:
                shutil.copy2(shot, baseline)
                results.append({"view": view, "updated": True})
            elif not baseline.is_file():
                raise HalError(f"missing visual baseline: {baseline}", tip="run with --update-baselines first")
            else:
                ssim, ratio = _compare_png_ssim(baseline, shot, base_dir / f"{view}.diff.png")
                results.append({"view": view, "ssim": ssim, "diffRatio": ratio, "ok": ssim >= ssim_min})
                if ssim < ssim_min:
                    raise HalError(f"visual regression in '{view}': SSIM {ssim} < {ssim_min} (diffRatio={ratio})")
    _smoke_hal_json(env, "panel", "close")
    return results


def _smoke_sandbox(args: argparse.Namespace) -> dict[str, Any]:
    t0, host_runtime, mon_str = time.monotonic(), ipc.runtime_dir(), getattr(args, "monitors", DEFAULT_SMOKE_MONITORS)
    specs = parse_monitors(mon_str)
    was_running = (prev := read_state(host_runtime)) is not None and _is_state_live(prev)
    if not (was_running and args.reuse):
        _start_sandbox(argparse.Namespace(monitors=mon_str, repo=args.repo, wallpaper=DEFAULT_WALLPAPER, theme=DEFAULT_THEME, no_shell=False, no_peek=not args.keep, no_record=True, reuse=args.reuse))
    try:
        state = _require_live_state(host_runtime)
        mon_names = [m.split(":", 1)[0] for m in state.monitors]
        layout = _smoke_hal_json(state.env, "monitor", "layout")
        if len(layout.get("monitors") or []) != len(specs) or not (layout.get("layout") or {}).get("valid"):
            raise HalError(f"sandbox smoke: invalid monitor layout: {layout}")
        _wait_layers_on(state.env, mon_names, min_each=1)
        panels, launcher_keys = _smoke_panels(state.env), _smoke_launcher_keys(state.env)
        settings_theme, quickapp_osd = _smoke_settings_and_theme(state.env), _smoke_quickapp_fullscreen_osd(state.env, mon_names)
        notif_ok, hotplug_ok = _smoke_notifications(state.env), _smoke_monitor_hotplug(state.env, specs)
        vdir = getattr(args, "visual_dir", None)
        visual = _smoke_visual_diff(state.env, vdir, bool(getattr(args, "update_baselines", False)), float(getattr(args, "ssim_min", 0.98)), mon_names[0]) if vdir else None
        health_out = _smoke_hal_json(state.env, "health")
        rt = health_out.get("runtimeErrors") or {}
        rt_errs, rt_warns = int(rt.get("errors", 0)), int(rt.get("warnings", 0))
        if not health_out.get("healthy") or rt_errs > 0 or rt_warns > 0:
            raise HalError(f"sandbox smoke failed health check (issues={health_out.get('issues')}, runtimeErrors={rt_errs}, warnings={rt_warns})")
        out: dict[str, Any] = {
            "ok": True, "elapsedSec": round(time.monotonic() - t0, 2), "monitors": state.monitors,
            "panelsChecked": len(panels), "launcherKeysChecked": launcher_keys, "settingsTheme": settings_theme,
            "quickappOsd": quickapp_osd, "notificationsChecked": notif_ok, "hotplugChecked": hotplug_ok,
            "health": {"healthy": True, "runtimeErrors": rt_errs, "warnings": rt_warns},
        }
        return {**out, "visual": visual} if visual is not None else out
    finally:
        if not args.keep and not (was_running and args.reuse):
            _stop_sandbox()


def op_sandbox(argv: list[str]) -> tuple[Any, int | None]:
    """Dispatch `hal sandbox <action> [args...]`. Returns (result_data, raw_exit_code_or_None)."""
    if not argv:
        return _status_sandbox(), None
    action, rest = argv[0].lower(), argv[1:]
    if action == "exec":
        return None, _exec_sandbox(rest)
    handlers: dict[str, Callable[[], Any]] = {
        "status": _status_sandbox,
        "start": lambda: _start_sandbox(_parse_subargs("hal sandbox start", _START_ARGS, rest)),
        "stop": _stop_sandbox,
        "capture": lambda: _capture_sandbox(_parse_subargs("hal sandbox capture", _CAPTURE_ARGS, rest)),
        "peek": lambda: _peek_sandbox(close_only="--close" in rest),
        "smoke": lambda: _smoke_sandbox(_parse_subargs("hal sandbox smoke", _SMOKE_ARGS, rest)),
    }
    if (handler := handlers.get(action)) is not None:
        return handler(), None
    raise HalError(
        f"unknown sandbox action: {action}",
        code=2,
        tip="expected one of: start, stop, status, exec, capture, peek, smoke",
    )
