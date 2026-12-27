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
import subprocess
import sys
import tempfile
import time
from collections.abc import Iterator
from pathlib import Path
from typing import Any

from hal import HalError, ipc

DEFAULT_MONITORS = "1920x1080"
DEFAULT_WALLPAPER = "dark-waters.jpg"
FALLBACK_WALLPAPER = "hyprland.webp"
READY_TIMEOUT_SEC = 15.0
PEEK_MAP_TIMEOUT_SEC = 4.0
MARKER_NAME = "hal_sandbox"
LOCK_NAME = "hal-sandbox.lock"
PEEK_APP_CLASS = "hal.sandbox.peek"
SPECIAL_NAME = "sandbox"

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

    def to_json(self) -> dict[str, Any]:
        return {
            "pid": self.hyprland_pid,
            "hyprlandPid": self.hyprland_pid,
            "quickshellPid": self.quickshell_pid,
            "dbusPid": self.dbus_pid,
            "peekPid": self.peek_pid,
            "waylandDisplay": self.wayland_display,
            "hyprlandSignature": self.hyprland_signature,
            "runtimeDir": self.runtime_dir,
            "root": self.root,
            "repo": self.repo,
            "monitors": self.monitors,
            "startedAt": self.started_at,
            "env": self.env,
        }

    @classmethod
    def from_json(cls, data: dict[str, Any]) -> SandboxState | None:
        try:
            hypr_pid = int(data.get("hyprlandPid") or data.get("pid") or 0)
            if hypr_pid <= 1:
                return None
            return cls(
                hyprland_pid=hypr_pid,
                quickshell_pid=_opt_pid(data.get("quickshellPid")),
                dbus_pid=_opt_pid(data.get("dbusPid")),
                peek_pid=_opt_pid(data.get("peekPid")),
                wayland_display=str(data.get("waylandDisplay") or ""),
                hyprland_signature=str(data.get("hyprlandSignature") or ""),
                runtime_dir=str(data.get("runtimeDir") or ""),
                root=str(data.get("root") or ""),
                repo=str(data.get("repo") or ""),
                monitors=[str(m) for m in (data.get("monitors") or [])],
                started_at=float(data.get("startedAt") or 0.0),
                env={str(k): str(v) for k, v in (data.get("env") or {}).items()},
            )
        except (TypeError, ValueError):
            return None


def _opt_pid(raw: Any) -> int | None:
    if raw is None or raw == "":
        return None
    val = int(raw)
    return val if val > 1 else None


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


def is_pid_alive(pid: int | None, expected_comm: str | None = None) -> bool:
    if pid is None or pid <= 1:
        return False
    stat_path = Path(f"/proc/{pid}/stat")
    try:
        stat_text = stat_path.read_text(encoding="utf-8", errors="replace")
    except OSError:
        return False
    start, end = stat_text.find("("), stat_text.rfind(")")
    if start < 0 or end <= start:
        return False
    comm = stat_text[start + 1 : end]
    state_tail = stat_text[end + 2 :].lstrip()
    if state_tail.startswith("Z"):
        return False
    return expected_comm is None or comm == expected_comm


def _marker_path(host_runtime: Path | None = None) -> Path:
    base = host_runtime if host_runtime is not None else ipc.runtime_dir()
    return base / MARKER_NAME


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
    if not isinstance(raw, dict):
        return None
    return SandboxState.from_json(raw)


def _is_state_live(state: SandboxState) -> bool:
    if not is_pid_alive(state.hyprland_pid, "Hyprland"):
        return False
    if not state.runtime_dir or not state.wayland_display:
        return False
    return (Path(state.runtime_dir) / state.wayland_display).is_socket()


@contextlib.contextmanager
def _sandbox_lock(host_runtime: Path | None = None) -> Iterator[None]:
    base = host_runtime if host_runtime is not None else ipc.runtime_dir()
    base.mkdir(parents=True, exist_ok=True)
    lock_file = (base / LOCK_NAME).open("a+", encoding="utf-8")
    try:
        fcntl.flock(lock_file.fileno(), fcntl.LOCK_EX)
        yield
    finally:
        fcntl.flock(lock_file.fileno(), fcntl.LOCK_UN)
        lock_file.close()


def _detect_repo(explicit: str | None) -> Path:
    if explicit:
        repo = Path(explicit).expanduser().resolve()
    else:
        repo = Path(__file__).resolve().parents[3]
    if not (repo / "home/.config/hypr/hyprland.lua").is_file():
        raise HalError(f"not a hal repo checkout: {repo}")
    return repo


def _resolve_host_wayland(host_runtime: Path) -> Path:
    wl = os.environ.get("WAYLAND_DISPLAY", "")
    if wl:
        candidate = Path(wl) if os.path.isabs(wl) else host_runtime / wl
        if candidate.is_socket():
            return candidate
    for candidate in sorted(host_runtime.glob("wayland-*")):
        if not candidate.name.endswith(".lock") and candidate.is_socket():
            return candidate
    raise HalError(f"no active host Wayland socket found under {host_runtime}")


def _resolve_host_hypr_env(host_runtime: Path) -> dict[str, str]:
    env = dict(os.environ)
    env["XDG_RUNTIME_DIR"] = str(host_runtime)
    wl = _resolve_host_wayland(host_runtime)
    env["WAYLAND_DISPLAY"] = wl.name if wl.parent == host_runtime else str(wl)
    sig = env.get("HYPRLAND_INSTANCE_SIGNATURE", "")
    hypr_dir = host_runtime / "hypr"
    if (not sig or not (hypr_dir / sig / ".socket.sock").is_socket()) and hypr_dir.is_dir():
        candidates = sorted(
            (d for d in hypr_dir.iterdir() if (d / ".socket.sock").is_socket()),
            key=lambda p: p.stat().st_mtime,
            reverse=True,
        )
        if candidates:
            env["HYPRLAND_INSTANCE_SIGNATURE"] = candidates[0].name
    return env


def _make_paths(root: Path) -> SandboxPaths:
    paths = SandboxPaths(
        root=root,
        home=root / "h",
        runtime=root / "r",
        config=root / "c",
        cache=root / "k",
        data=root / "d",
        state=root / "s",
        shims=root / "b",
        logs=root / "logs",
    )
    for directory in dataclasses.astuple(paths):
        directory.mkdir(parents=True, exist_ok=True)
    paths.runtime.chmod(0o700)
    return paths


def _link_dir_entries(
    src_dir: Path, dst_dir: Path, *, skip: set[str] | None = None, recursive: bool = False
) -> None:
    dst_dir.mkdir(parents=True, exist_ok=True)
    ignored = skip or set()
    for entry in sorted(src_dir.iterdir()):
        if entry.name in ignored:
            continue
        target = dst_dir / entry.name
        if recursive and entry.is_dir() and not entry.is_symlink():
            _link_dir_entries(entry, target, recursive=True)
            continue
        if not target.exists() and not target.is_symlink():
            target.symlink_to(entry)


def _seed_shims(shims_dir: Path) -> None:
    for name, content in _SHIM_SCRIPTS.items():
        path = shims_dir / name
        path.write_text(content, encoding="utf-8")
        path.chmod(0o755)


def _read_icon_theme(config_dir: Path) -> str:
    try:
        data = json.loads((config_dir / "quickshell/ui.json").read_text(encoding="utf-8"))
        return str(data.get("theme", {}).get("icon") or "")
    except (OSError, ValueError):
        return ""


def _base_env(paths: SandboxPaths) -> dict[str, str]:
    path_parts = [str(paths.shims), str(paths.home / ".local/bin"), os.environ.get("PATH", "/usr/bin")]
    env = {
        "PATH": ":".join(path_parts),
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
        "HYPRLAND_NO_SD_NOTIFY": "1",
        "HYPRLAND_NO_CRASHREPORTER": "1",
        "PYTHONDONTWRITEBYTECODE": "1",
    }
    icon_theme = _read_icon_theme(paths.config)
    if icon_theme:
        env["QS_ICON_THEME"] = icon_theme
    return env


def _seed_configs(repo: Path, paths: SandboxPaths, wallpaper: str, theme: str | None) -> None:
    repo_home = repo / "home"
    local_dir = paths.home / ".local"
    local_dir.mkdir(parents=True, exist_ok=True)
    for name in ("bin", "lib", "libexec"):
        src = repo_home / ".local" / name
        if src.exists():
            (local_dir / name).symlink_to(src)

    repo_cfg = repo_home / ".config"
    _link_dir_entries(repo_cfg, paths.config, skip={"hypr", "quickshell", "apps", "ui"}, recursive=True)

    _link_dir_entries(repo_cfg / "hypr", paths.config / "hypr", skip={"local.lua", "settings.lua", "displays.lua"})
    (paths.config / "hypr/settings.lua").write_text('return { ["misc:disable_watchdog_warning"] = true }\n', encoding="utf-8")
    _link_dir_entries(repo_cfg / "quickshell", paths.config / "quickshell", skip={"prefs.json", "ui.json"})
    shutil.copy2(repo_cfg / "quickshell/ui.json", paths.config / "quickshell/ui.json")
    (paths.config / "quickshell/prefs.json").write_text('{"barPosition": "top"}\n', encoding="utf-8")
    shutil.copytree(repo_cfg / "ui", paths.config / "ui")

    apps_cfg = paths.config / "apps"
    apps_cfg.mkdir(parents=True, exist_ok=True)
    shutil.copy2(repo_cfg / "apps/catalog.toml", apps_cfg / "catalog.toml")

    base_env = _base_env(paths)
    apply_apps = repo_home / ".local/libexec/hal/apply-apps"
    if apply_apps.is_file():
        subprocess.run([str(apply_apps)], env=base_env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False)

    if theme:
        apply_ui = repo_home / ".local/libexec/hal/apply-ui"
        if apply_ui.is_file():
            res = subprocess.run(
                [str(apply_ui), f"--set=theme.name={theme}", "--no-reload"],
                env=base_env,
                capture_output=True,
                text=True,
                check=False,
            )
            if res.returncode != 0:
                detail = (res.stderr or res.stdout or "").strip() or f"exit {res.returncode}"
                raise HalError(f"failed to apply sandbox theme '{theme}': {detail}")

    _seed_wallpaper(paths, wallpaper)


def _seed_wallpaper(paths: SandboxPaths, wallpaper: str) -> None:
    if not wallpaper or wallpaper.lower() == "none":
        return
    wp_dir = paths.config / "hypr/wallpapers"
    wp_path = wp_dir / wallpaper
    if not wp_path.is_file():
        wp_path = wp_dir / FALLBACK_WALLPAPER
    if wp_path.is_file():
        wp_cache = paths.cache / "wallpaper"
        wp_cache.mkdir(parents=True, exist_ok=True)
        (wp_cache / "current").write_text(f"{wp_path}\n", encoding="utf-8")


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
    deadline = time.monotonic() + 5.0
    while time.monotonic() < deadline:
        if proc.poll() is not None:
            raise HalError(f"private dbus-daemon exited early ({proc.returncode})")
        if socket_path.is_socket():
            return proc, addr
        time.sleep(0.05)
    proc.terminate()
    raise HalError("timed out waiting for private dbus-daemon")


def _wait_hyprland(runtime_dir: Path, proc: subprocess.Popen[bytes]) -> tuple[str, str]:
    deadline = time.monotonic() + READY_TIMEOUT_SEC
    hypr_dir = runtime_dir / "hypr"
    while time.monotonic() < deadline:
        if proc.poll() is not None:
            raise HalError(f"sandbox Hyprland exited early (code {proc.returncode})")
        sig = ""
        if hypr_dir.is_dir():
            for entry in hypr_dir.iterdir():
                if (entry / ".socket.sock").is_socket():
                    sig = entry.name
                    break
        sock = next(
            (p.name for p in sorted(runtime_dir.glob("wayland-*")) if not p.name.endswith(".lock") and p.is_socket()),
            "",
        )
        if sig and sock:
            return sig, sock
        time.sleep(0.1)
    raise HalError("timed out waiting for sandbox Hyprland socket")


def _configure_headless_monitors(specs: list[MonitorSpec], env: dict[str, str]) -> list[str]:
    names: list[str] = []
    x_offset = 0
    for idx, spec in enumerate(specs, start=1):
        name = f"HEADLESS-{idx}"
        subprocess.run(["hyprctl", "output", "create", "headless", name], env=env, check=True, stdout=subprocess.DEVNULL)
        mode = f"{spec.width}x{spec.height}@{spec.refresh_hz}"
        pos = f"{x_offset}x0"
        lua = (
            f'hl.monitor({{ output = "{name}", mode = "{mode}", '
            f'position = "{pos}", scale = {spec.scale} }})'
        )
        subprocess.run(["hyprctl", "eval", lua], env=env, check=True, stdout=subprocess.DEVNULL)
        names.append(f"{name}:{spec.width}x{spec.height}@{spec.refresh_hz}@{spec.scale:g}")
        x_offset += round(spec.width / spec.scale)
    subprocess.run(["hyprctl", "output", "remove", "WAYLAND-1"], env=env, check=False, stdout=subprocess.DEVNULL)
    time.sleep(0.15)
    return names


def _wait_quickshell(env: dict[str, str], proc: subprocess.Popen[bytes]) -> None:
    deadline = time.monotonic() + READY_TIMEOUT_SEC
    while time.monotonic() < deadline:
        if proc.poll() is not None:
            raise HalError(f"sandbox Quickshell exited early (code {proc.returncode})")
        res = subprocess.run(
            ["qs", "ipc", "call", "hal", "state"],
            env=env,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            timeout=3.0,
            check=False,
        )
        if res.returncode == 0:
            return
        time.sleep(0.15)
    raise HalError("timed out waiting for sandbox Quickshell IPC")


def _signal_pid(pid: int | None, expected_comm: str | None, sig: int) -> None:
    if not is_pid_alive(pid, expected_comm):
        return
    assert pid is not None
    with contextlib.suppress(ProcessLookupError, PermissionError):
        # Processes spawned with start_new_session=True lead their own process group;
        # signal the group so background children cannot outlive sandbox teardown.
        pgid = os.getpgid(pid)
        if pgid == pid:
            os.killpg(pgid, sig)
        else:
            os.kill(pid, sig)


def _stop_pids(targets: list[tuple[int | None, str | None]]) -> None:
    for pid, comm in targets:
        _signal_pid(pid, comm, signal.SIGTERM)
    deadline = time.monotonic() + 2.0
    while time.monotonic() < deadline:
        if not any(is_pid_alive(pid, comm) for pid, comm in targets):
            return
        time.sleep(0.05)
    for pid, comm in targets:
        _signal_pid(pid, comm, signal.SIGKILL)


def _cleanup_state(state: SandboxState | None, host_runtime: Path) -> None:
    if state is not None:
        _stop_pids([(state.peek_pid, None), (state.quickshell_pid, None), (state.dbus_pid, "dbus-daemon")])
        # Hyprland 0.57.x segfaults inside Lua teardown (~CHLWorkspace) on SIGTERM/exit and triggers
        # systemd-coredump; once all sandbox clients and D-Bus have exited, SIGKILL avoids spurious cores.
        _signal_pid(state.hyprland_pid, "Hyprland", signal.SIGKILL)
        deadline = time.monotonic() + 2.0
        while time.monotonic() < deadline and is_pid_alive(state.hyprland_pid, "Hyprland"):
            time.sleep(0.05)
        if state.root and Path(state.root).name.startswith("hs-"):
            shutil.rmtree(state.root, ignore_errors=True)
    _marker_path(host_runtime).unlink(missing_ok=True)


def _start_sandbox(args: argparse.Namespace) -> dict[str, Any]:
    if os.environ.get("HAL_SANDBOX") == "1":
        raise HalError("already running inside a HAL sandbox")
    specs = parse_monitors(args.monitors)
    repo = _detect_repo(args.repo)
    host_runtime = ipc.runtime_dir()

    with _sandbox_lock(host_runtime):
        existing = read_state(host_runtime)
        if existing is not None:
            if _is_state_live(existing):
                if args.reuse:
                    return _status_payload(existing, host_runtime)
                raise HalError(
                    f"sandbox already running (pid {existing.hyprland_pid})",
                    tip="run 'hal sandbox stop' or pass '--reuse'",
                )
            _cleanup_state(existing, host_runtime)

        host_wayland = _resolve_host_wayland(host_runtime)
        root = Path(tempfile.mkdtemp(prefix="hs-", dir="/tmp"))
        paths = _make_paths(root)
        dbus_proc: subprocess.Popen[bytes] | None = None
        hypr_proc: subprocess.Popen[bytes] | None = None
        qs_proc: subprocess.Popen[bytes] | None = None
        try:
            _seed_shims(paths.shims)
            _seed_configs(repo, paths, args.wallpaper, args.theme)
            env = _base_env(paths)

            dbus_proc, dbus_addr = _start_private_dbus(paths.runtime / "bus")
            env["DBUS_SESSION_BUS_ADDRESS"] = dbus_addr

            hypr_env = dict(env, WAYLAND_DISPLAY=str(host_wayland))
            with (paths.logs / "hyprland.log").open("wb") as hypr_log:
                hypr_proc = subprocess.Popen(
                    [ipc.find_bin("Hyprland"), "--config", str(paths.config / "hypr/hyprland.lua")],
                    env=hypr_env,
                    stdout=hypr_log,
                    stderr=subprocess.STDOUT,
                    start_new_session=True,
                )

            sig, sock = _wait_hyprland(paths.runtime, hypr_proc)
            inner_env = dict(env, HYPRLAND_INSTANCE_SIGNATURE=sig, WAYLAND_DISPLAY=sock)
            monitors = _configure_headless_monitors(specs, inner_env)

            if not args.no_shell:
                with (paths.logs / "quickshell.log").open("wb") as qs_log:
                    qs_proc = subprocess.Popen(
                        [ipc.find_bin("qs"), "-p", str(paths.config / "quickshell/shell.qml")],
                        env=inner_env,
                        stdout=qs_log,
                        stderr=subprocess.STDOUT,
                        start_new_session=True,
                    )
                _wait_quickshell(inner_env, qs_proc)

            state = SandboxState(
                hyprland_pid=hypr_proc.pid,
                quickshell_pid=qs_proc.pid if qs_proc is not None else None,
                dbus_pid=dbus_proc.pid,
                peek_pid=None,
                wayland_display=sock,
                hyprland_signature=sig,
                runtime_dir=str(paths.runtime),
                root=str(paths.root),
                repo=str(repo),
                monitors=monitors,
                started_at=time.time(),
                env=inner_env,
            )
            _write_state(state, host_runtime)
            return _status_payload(state, host_runtime)
        except Exception:
            _stop_pids([
                (qs_proc.pid if qs_proc else None, None),
                (dbus_proc.pid if dbus_proc else None, "dbus-daemon"),
            ])
            _signal_pid(hypr_proc.pid if hypr_proc else None, "Hyprland", signal.SIGKILL)
            shutil.rmtree(root, ignore_errors=True)
            raise


def _stop_sandbox() -> dict[str, Any]:
    host_runtime = ipc.runtime_dir()
    with _sandbox_lock(host_runtime):
        state = read_state(host_runtime)
        was_running = state is not None and _is_state_live(state)
        _cleanup_state(state, host_runtime)
        return {"stopped": True, "wasRunning": was_running}


def _status_payload(state: SandboxState | None, host_runtime: Path) -> dict[str, Any]:
    if state is None:
        return {"running": False}
    return {
        "running": True,
        "hyprlandPid": state.hyprland_pid,
        "quickshellPid": state.quickshell_pid if is_pid_alive(state.quickshell_pid) else None,
        "waylandDisplay": state.wayland_display,
        "hyprlandSignature": state.hyprland_signature,
        "runtimeDir": state.runtime_dir,
        "monitors": state.monitors,
        "peeking": is_pid_alive(state.peek_pid),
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
    state = read_state(host_runtime)
    if state is not None and _is_state_live(state):
        return state
    if state is not None:
        if locked:
            _cleanup_state(state, host_runtime)
        else:
            with _sandbox_lock(host_runtime):
                fresh = read_state(host_runtime)
                if fresh is not None and _is_state_live(fresh):
                    return fresh
                if fresh is not None:
                    _cleanup_state(fresh, host_runtime)
    raise HalError("no running agent sandbox", tip="start one with 'hal sandbox start'")


def _exec_sandbox(cmd: list[str]) -> int:
    clean = cmd[1:] if cmd and cmd[0] == "--" else cmd
    if not clean:
        raise HalError("sandbox exec requires a command", code=2, tip="example: hal sandbox exec hal panel open actions")
    host_runtime = ipc.runtime_dir()
    state = _require_live_state(host_runtime)
    try:
        res = subprocess.run(clean, env=state.env, check=False)
    except FileNotFoundError as exc:
        raise HalError(f"command not found in sandbox: {clean[0]}") from exc
    return res.returncode


def _capture_sandbox(args: argparse.Namespace) -> dict[str, Any]:
    host_runtime = ipc.runtime_dir()
    state = _require_live_state(host_runtime)
    output = Path(args.output or f"/tmp/hal-sandbox-{int(time.time())}.png").expanduser()
    output.parent.mkdir(parents=True, exist_ok=True)
    cmd = [ipc.find_bin("grim")]
    if args.monitor:
        cmd.extend(["-o", args.monitor])
    if args.geom:
        cmd.extend(["-g", args.geom])
    cmd.append(str(output))
    res = subprocess.run(cmd, env=state.env, capture_output=True, timeout=10.0, check=False)
    if res.returncode != 0:
        detail = (res.stderr or res.stdout).decode(errors="replace").strip()
        raise HalError(detail or f"grim failed inside sandbox ({res.returncode})")
    return {"path": str(output), "bytes": output.stat().st_size, "monitor": args.monitor or "all"}


def _peek_script_path() -> Path:
    sibling = Path(__file__).resolve().parents[1] / "dotfiles/sandbox-peek.py"
    if sibling.is_file():
        return sibling
    fallback = Path.home() / ".local/lib/dotfiles/sandbox-peek.py"
    if fallback.is_file():
        return fallback
    raise HalError("sandbox peek viewer not found: .local/lib/dotfiles/sandbox-peek.py")


def _host_hypr_clients(host_env: dict[str, str]) -> list[dict[str, Any]]:
    res = subprocess.run(["hyprctl", "clients", "-j"], env=host_env, capture_output=True, timeout=3.0, check=False)
    if res.returncode != 0:
        return []
    try:
        data = json.loads(res.stdout.decode(errors="replace"))
        return data if isinstance(data, list) else []
    except ValueError:
        return []


def _host_special_call(fn: str, host_env: dict[str, str]) -> None:
    lua = f'function() require("hyprland.specials").{fn}("{SPECIAL_NAME}") end'
    subprocess.run(["hyprctl", "dispatch", lua], env=host_env, capture_output=True, timeout=3.0, check=False)


def _wait_peek_window(host_env: dict[str, str], proc: subprocess.Popen[bytes]) -> bool:
    deadline = time.monotonic() + PEEK_MAP_TIMEOUT_SEC
    while time.monotonic() < deadline:
        if proc.poll() is not None:
            return False
        if any(c.get("class") == PEEK_APP_CLASS and c.get("mapped") for c in _host_hypr_clients(host_env)):
            return True
        time.sleep(0.08)
    return False


def _peek_sandbox(close_only: bool) -> dict[str, Any]:
    host_runtime = ipc.runtime_dir()
    with _sandbox_lock(host_runtime):
        state = _require_live_state(host_runtime, locked=True)
        host_env = _resolve_host_hypr_env(host_runtime)
        if close_only:
            _stop_pids([(state.peek_pid, None)])
            updated = dataclasses.replace(state, peek_pid=None)
            _write_state(updated, host_runtime)
            return {"peeking": False, "closed": True}

        has_client = any(c.get("class") == PEEK_APP_CLASS and c.get("mapped") for c in _host_hypr_clients(host_env))
        if is_pid_alive(state.peek_pid) and has_client:
            _host_special_call("toggle", host_env)
            return {"peeking": True, "toggled": True, "pid": state.peek_pid}

        _stop_pids([(state.peek_pid, None)])
        peek_script = _peek_script_path()
        peek_log_path = Path(state.root) / "logs/peek.log"
        with peek_log_path.open("wb") as peek_log:
            proc = subprocess.Popen(
                [sys.executable, str(peek_script), "--state", str(_marker_path(host_runtime))],
                env=host_env,
                stdout=peek_log,
                stderr=subprocess.STDOUT,
                start_new_session=True,
            )
        updated = dataclasses.replace(state, peek_pid=proc.pid)
        _write_state(updated, host_runtime)
        mapped = _wait_peek_window(host_env, proc)
        if not mapped:
            _stop_pids([(proc.pid, None)])
            _write_state(dataclasses.replace(state, peek_pid=None), host_runtime)
            raise HalError("sandbox peek viewer failed to open", tip=f"inspect {peek_log_path}")
        _host_special_call("show", host_env)
        return {"peeking": True, "started": True, "pid": proc.pid}


def _build_start_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(prog="hal sandbox start", add_help=True)
    p.add_argument("--monitors", default=DEFAULT_MONITORS, help="Comma-separated WxH[@Hz][@scale] virtual monitors")
    p.add_argument("--repo", default=None, help="Path to hal checkout (defaults to current install)")
    p.add_argument("--wallpaper", default=DEFAULT_WALLPAPER, help="Bundled wallpaper filename or 'none'")
    p.add_argument("--theme", default=None, help="Optional theme name to apply inside the sandbox")
    p.add_argument("--no-shell", action="store_true", help="Start isolated Hyprland without Quickshell")
    p.add_argument("--reuse", action="store_true", help="Return existing running sandbox instead of failing")
    return p


def _build_capture_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(prog="hal sandbox capture", add_help=True)
    p.add_argument("output", nargs="?", default=None, help="Output PNG path")
    p.add_argument("--monitor", default=None, help="Virtual monitor name (e.g. HEADLESS-1)")
    p.add_argument("--geom", default=None, help="Region geometry 'X,Y WxH'")
    return p


def _parse_subargs(parser: argparse.ArgumentParser, rest: list[str]) -> argparse.Namespace:
    try:
        return parser.parse_args(rest)
    except SystemExit as exc:
        if exc.code == 0:
            raise
        raise HalError(f"invalid arguments for '{parser.prog}'", code=2) from exc


def op_sandbox(argv: list[str]) -> tuple[Any, int | None]:
    """Dispatch `hal sandbox <action> [args...]`. Returns (result_data, raw_exit_code_or_None)."""
    if not argv or argv[0] in {"-h", "--help"}:
        return _status_sandbox(), None
    action = argv[0].lower()
    rest = argv[1:]
    if action == "status":
        return _status_sandbox(), None
    if action == "start":
        return _start_sandbox(_parse_subargs(_build_start_parser(), rest)), None
    if action == "stop":
        return _stop_sandbox(), None
    if action == "exec":
        return None, _exec_sandbox(rest)
    if action == "capture":
        return _capture_sandbox(_parse_subargs(_build_capture_parser(), rest)), None
    if action == "peek":
        close_only = "--close" in rest
        return _peek_sandbox(close_only=close_only), None
    raise HalError(
        f"unknown sandbox action: {action}",
        code=2,
        tip="expected one of: start, stop, status, exec, capture, peek",
    )
