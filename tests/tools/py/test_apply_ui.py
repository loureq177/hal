import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

from _common import LIBEXEC_DIR, REPO, _read_json, _read_toml, load_module


class TestApplyUi(unittest.TestCase):
    def setUp(self):
        td = tempfile.TemporaryDirectory(prefix="test-apply-ui-")
        self.addCleanup(td.cleanup)
        self.tmp = Path(td.name)
        self.cfg = self.tmp / "config"
        self.state = self.tmp / "state"
        shutil.copytree(REPO / "home/.config/ui", self.cfg / "ui")
        self.env = {
            **os.environ,
            "XDG_CONFIG_HOME": str(self.cfg),
            "XDG_STATE_HOME": str(self.state),
        }
        self.env.pop("ARDIA_CONFIG_HOME", None)

    def run_apply_ui(self, *args: str, env: dict[str, str] | None = None) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            [sys.executable, str(LIBEXEC_DIR / "apply-ui"), *args],
            env=self.env if env is None else env,
            capture_output=True,
            text=True,
            check=False,
        )

    def _apply_ok(self, *args: str, env: dict[str, str] | None = None) -> subprocess.CompletedProcess[str]:
        r = self.run_apply_ui(*args, env=env)
        self.assertEqual(r.returncode, 0, r.stderr)
        return r

    def _read_toml(self, rel: str = "ui/ui.toml") -> dict:
        return _read_toml(self.cfg / rel)

    def _read_json(self, path: Path):
        return _read_json(path)

    def _make_stub_bin(self, *, with_ardia: bool = False) -> tuple[Path, Path]:
        fakebin = self.tmp / f"bin-{'ardia' if with_ardia else 'no-ardia'}"
        fakebin.mkdir(exist_ok=True)
        log = self.tmp / "ardia.log"
        # Stub out live desktop binaries so reload-path tests stay isolated from the host session.
        for name, code in (("pgrep", 1), ("pkill", 1), ("dconf", 0), ("hyprctl", 0)):
            stub = fakebin / name
            stub.write_text(f"#!/bin/sh\nexit {code}\n", encoding="utf-8")
            stub.chmod(0o755)
        if with_ardia:
            ardia = fakebin / "ardia"
            ardia.write_text(
                f"""#!{sys.executable}
import json, pathlib, sys
log = pathlib.Path({str(log)!r})
with log.open("a", encoding="utf-8") as f:
    f.write(json.dumps(sys.argv[1:]) + "\\n")
if sys.argv[1:3] == ["call", "profiles.list"]:
    print(json.dumps([{{"id": "default", "name": "Personal"}}, {{"id": "work", "name": "Work"}}]))
""",
                encoding="utf-8",
            )
            ardia.chmod(0o755)
        return fakebin, log

    def test_dump_returns_valid_json_with_expected_sections(self):
        data = json.loads(self._apply_ok("--dump").stdout)
        self.assertIn("values", data)
        sections = {entry["section"] for entry in data["values"]}
        for section in ("colors", "spacing", "rounding", "border", "opacity", "animation", "font", "theme"):
            self.assertIn(section, sections)
        themes = data["choices"]["theme.name"]
        self.assertGreaterEqual(len(themes), 8)
        for theme in themes:
            self.assertEqual(len(theme["palette"]), 7)
            self.assertTrue(theme["wallpaper"])

        fast = json.loads(self._apply_ok("--dump-values").stdout)
        self.assertEqual(fast["values"], data["values"])
        self.assertEqual(fast["accents"], data["choices"]["accents"])
        self.assertNotIn("choices", fast)

    def test_all_themes_define_full_color_palette(self):
        valid_accents = {"blue", "teal", "green", "yellow", "orange", "red", "pink", "purple", "slate"}
        wall_stems = {p.stem for p in (REPO / "home/.config/hypr/wallpapers").iterdir() if p.is_file()}
        required = set(self._read_toml()["colors"])
        seen_walls: set[str] = set()
        for path in sorted((self.cfg / "ui/themes").glob("*.toml")):
            parsed = _read_toml(path)
            self.assertTrue(parsed.get("name"), f"{path.name} missing name")
            wall = parsed.get("wallpaper")
            assert isinstance(wall, str)
            self.assertIn(wall, wall_stems, f"{path.name} wallpaper missing from repo")
            self.assertNotIn(wall, seen_walls, f"{path.name} shares wallpaper {wall!r} with another theme")
            seen_walls.add(wall)
            self.assertIn(parsed.get("accent"), valid_accents, f"{path.name} invalid GTK accent")
            missing = required - set(parsed.get("colors", {}))
            self.assertFalse(missing, f"{path.name} missing colors: {sorted(missing)}")

    def test_set_and_reset_roundtrip_updates_toml_and_before_json(self):
        self._apply_ok("--no-reload", "--set=spacing.gaps_in=12")
        self.assertEqual(self._read_toml()["spacing"]["gaps_in"], 12)

        before = self._read_json(self.state / "ui/before.json")
        self.assertIn("spacing.gaps_in", before)

        self._apply_ok("--no-reload", "--reset=spacing.gaps_in")
        self.assertEqual(self._read_toml()["spacing"]["gaps_in"], before["spacing.gaps_in"])

    def test_theme_switch_and_reset_all(self):
        self._apply_ok("--no-reload", "--set=theme.name=gruvbox")
        self.assertEqual(self._read_toml()["theme"]["name"], "gruvbox")
        self.assertEqual(self._read_json(self.cfg / "quickshell/ui.json")["theme"]["name"], "gruvbox")
        self.assertIn('local theme = "gruvbox"', (self.cfg / "nvim/after/plugin/ui.lua").read_text(encoding="utf-8"))

        self._apply_ok("--no-reload", "--reset-all")
        self.assertEqual(self._read_toml()["theme"]["name"], "github")
        self.assertIn('local theme = "github"', (self.cfg / "nvim/after/plugin/ui.lua").read_text(encoding="utf-8"))
        before_path = self.state / "ui/before.json"
        if before_path.exists():
            self.assertEqual(self._read_json(before_path), {})

    def test_reset_all_prunes_stale_keys_missing_from_ui_toml(self):
        self._apply_ok("--no-reload", "--set=spacing.gaps_in=14")
        before_path = self.state / "ui/before.json"
        before = self._read_json(before_path)
        orig_gaps = before["spacing.gaps_in"]
        before_path.write_text(json.dumps({"theme.mode": "dark", **before}), encoding="utf-8")

        self._apply_ok("--no-reload", "--reset-all")
        self.assertEqual(self._read_toml()["spacing"]["gaps_in"], orig_gaps)
        self.assertEqual(self._read_json(before_path), {})

    def test_rejects_unknown_flags_and_invalid_numbers(self):
        self.assertNotEqual(self.run_apply_ui("--no-such-flag").returncode, 0)
        self.assertNotEqual(self.run_apply_ui("--no-reload", "--set=opacity.active=nan").returncode, 0)
        self.assertNotEqual(self.run_apply_ui("--no-reload", "--set=spacing.gaps_in=abc").returncode, 0)

    def test_rejects_invalid_hex_color_without_corrupting_toml(self):
        orig = (self.cfg / "ui/ui.toml").read_text(encoding="utf-8")
        for bad in ("not_a_color", "#123", "#gggggg", "58a6ff"):
            r = self.run_apply_ui("--no-reload", f"--set=colors.accent_blue={bad}")
            self.assertNotEqual(r.returncode, 0)
            self.assertIn("invalid hex color", r.stderr)
        self.assertEqual((self.cfg / "ui/ui.toml").read_text(encoding="utf-8"), orig)

        self._apply_ok("--no-reload", "--set=colors.accent_blue= #112233 ")
        self.assertEqual(self._read_toml()["colors"]["accent_blue"], "#112233")

    def test_set_value_handles_backslashes(self):
        self._apply_ok("--no-reload", r"--set=font.family=Foo\1Bar")
        self.assertEqual(self._read_toml()["font"]["family"], r"Foo\1Bar")

    def test_theme_switch_replaces_symlinks_without_dirtying_target(self):
        repo_target = self.tmp / "repo_ui.toml"
        repo_target.write_text((self.cfg / "ui/ui.toml").read_text(encoding="utf-8"), encoding="utf-8")
        orig = repo_target.read_text(encoding="utf-8")
        (self.cfg / "ui/ui.toml").unlink()
        (self.cfg / "ui/ui.toml").symlink_to(repo_target)

        self._apply_ok("--no-reload", "--set=theme.name=nord")
        self.assertFalse((self.cfg / "ui/ui.toml").is_symlink())
        self.assertEqual(repo_target.read_text(encoding="utf-8"), orig)
        self.assertEqual(self._read_toml()["theme"]["name"], "nord")

    def test_preview_and_restore_leave_ui_toml_untouched(self):
        orig_toml = (self.cfg / "ui/ui.toml").read_text(encoding="utf-8")
        self._apply_ok("--no-reload", "--preview=kanagawa")
        self.assertEqual((self.cfg / "ui/ui.toml").read_text(encoding="utf-8"), orig_toml)
        self.assertIn('local theme = "kanagawa"', (self.cfg / "nvim/after/plugin/ui.lua").read_text(encoding="utf-8"))
        self.assertIn("background = #1f1f28", (self.cfg / "ghostty/ui.conf").read_text(encoding="utf-8"))

        self._apply_ok("--no-reload", "--preview-restore")
        self.assertIn('local theme = "github"', (self.cfg / "nvim/after/plugin/ui.lua").read_text(encoding="utf-8"))
        self.assertIn("background = #0d1117", (self.cfg / "ghostty/ui.conf").read_text(encoding="utf-8"))

    def test_edge_gaps_toggle_controls_effective_gaps_out(self):
        self._apply_ok("--no-reload", "--set=spacing.edge_gaps=false", "--set=spacing.gaps_out=20")
        self.assertEqual(self._read_json(self.cfg / "quickshell/ui.json")["derived"]["gaps_out"], 0)
        self.assertIn("gaps_out = 0,", (self.cfg / "hypr/ui.lua").read_text(encoding="utf-8"))

        self._apply_ok("--no-reload", "--set=spacing.edge_gaps=true")
        self.assertEqual(self._read_json(self.cfg / "quickshell/ui.json")["derived"]["gaps_out"], 20)
        self.assertIn("gaps_out = 20,", (self.cfg / "hypr/ui.lua").read_text(encoding="utf-8"))

    def test_apply_gtk_hides_hidden_files_in_gtk3_and_gtk4(self):
        apply_ui = load_module("apply_ui_unit", LIBEXEC_DIR / "apply-ui")
        cfg = self._read_toml()
        calls: list[tuple[list[str], str]] = []

        def fake_run(cmd, **kwargs):
            calls.append((cmd, kwargs.get("input", "")))
            return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

        with mock.patch.object(apply_ui, "THEMES_DIR", self.cfg / "ui/themes"), mock.patch.object(
            apply_ui.subprocess, "run", side_effect=fake_run
        ):
            apply_ui.apply_gtk(cfg)

        self.assertEqual(len(calls), 1)
        cmd, blob = calls[0]
        self.assertEqual(cmd, ["dconf", "load", "/"])
        sections: dict[str, dict[str, str]] = {}
        current = None
        for line in blob.splitlines():
            if line.startswith("[") and line.endswith("]"):
                current = line[1:-1]
                sections[current] = {}
            elif "=" in line and current is not None:
                k, v = line.split("=", 1)
                sections[current][k] = v
        for schema in ("org/gtk/settings/file-chooser", "org/gtk/gtk4/settings/file-chooser"):
            self.assertEqual(sections[schema]["show-hidden"], "false")

    def test_ardia_sync_writes_theme_preserves_config_and_updates_profiles(self):
        fakebin, log = self._make_stub_bin(with_ardia=True)
        ardia_cfg_dir = self.cfg / "ardia" / "config"
        ardia_cfg_dir.mkdir(parents=True)
        (ardia_cfg_dir / "config.json").write_text(
            json.dumps({"sidebarSide": "right", "shortcuts": {"newTab": "ctrl+t"}}),
            encoding="utf-8",
        )
        self._apply_ok("--set=theme.name=gruvbox", env={**self.env, "PATH": str(fakebin)})

        theme = self._read_json(ardia_cfg_dir / "themes" / "hal.json")
        for invalid_role in ("surface", "ink", "border"):
            self.assertNotIn(invalid_role, theme["dark"])
        self.assertEqual(theme["dark"]["panel"], "#282828")
        self.assertEqual(theme["dark"]["popoverFill"], "#3c3836")
        self.assertEqual(theme["dark"]["accent"], "#83a598")
        self.assertEqual(theme["dark"]["textPrimary"], "#ebdbb2")
        self.assertEqual(theme["dark"]["panelBorder"], "#665c54")
        self.assertEqual(theme["dark"]["destructive"], "#fb4934")

        self.assertEqual(
            self._read_json(ardia_cfg_dir / "config.json"),
            {"sidebarSide": "right", "shortcuts": {"newTab": "ctrl+t"}, "theme": "hal"},
        )
        calls = [json.loads(line) for line in log.read_text(encoding="utf-8").splitlines()]
        self.assertEqual(calls[0][:3], ["call", "profiles.list", "--json"])
        look_params = [json.loads(c[c.index("--params") + 1]) for c in calls[1:] if c[:2] == ["call", "profiles.setLook"]]
        self.assertEqual(
            look_params,
            [{"profile": "default", "theme": "#282828"}, {"profile": "work", "theme": "#282828"}],
        )

    def test_ardia_preview_and_restore_sync_and_respect_no_reload(self):
        fakebin, log = self._make_stub_bin(with_ardia=True)
        env = {**self.env, "PATH": str(fakebin)}

        self._apply_ok("--no-reload", "--set=theme.name=gruvbox", env=env)
        self.assertFalse(log.exists())
        self.assertFalse((self.cfg / "ardia").exists())

        self._apply_ok("--preview=nord", env=env)
        self.assertEqual(self._read_json(self.cfg / "ardia/config/themes/hal.json")["dark"]["accent"], "#88c0d0")

        self._apply_ok("--preview-restore", env=env)
        self.assertEqual(self._read_json(self.cfg / "ardia/config/themes/hal.json")["dark"]["accent"], "#83a598")

    def test_ardia_sync_noops_when_missing_and_preserves_malformed_config(self):
        fakebin_missing, _ = self._make_stub_bin(with_ardia=False)
        self._apply_ok("--set=theme.name=nord", env={**self.env, "PATH": str(fakebin_missing)})
        self.assertFalse((self.cfg / "ardia").exists())

        fakebin_ardia, _ = self._make_stub_bin(with_ardia=True)
        ardia_cfg_dir = self.cfg / "ardia" / "config"
        ardia_cfg_dir.mkdir(parents=True)
        (ardia_cfg_dir / "config.json").write_text("{broken json", encoding="utf-8")

        self._apply_ok("--set=theme.name=catppuccin", env={**self.env, "PATH": str(fakebin_ardia)})
        self.assertEqual((ardia_cfg_dir / "config.json").read_text(encoding="utf-8"), "{broken json")
        self.assertEqual(self._read_json(ardia_cfg_dir / "themes" / "hal.json")["dark"]["panel"], "#1e1e2e")

    def test_concurrent_apply_ui_preview_and_commit_serialize_cleanly(self):
        cmds = [f"--preview={name}" for name in ("nord", "gruvbox", "catppuccin")] + ["--set=theme.name=nord"]
        procs = [
            subprocess.Popen(
                [sys.executable, str(LIBEXEC_DIR / "apply-ui"), "--no-reload", flag],
                env=self.env,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
            )
            for flag in cmds
        ]
        for p in procs:
            _, err = p.communicate(timeout=15)
            self.assertEqual(p.returncode, 0, err)
        # ui.json and ui.toml remain valid and uncorrupted under parallel preview + commit.
        self.assertEqual(self._read_json(self.cfg / "quickshell/ui.json")["theme"]["name"], "nord")
        self.assertEqual(self._read_toml()["theme"]["name"], "nord")

    def test_minor_tweaks_use_live_hypr_eval_and_structural_changes_reload(self):
        fakebin, _ = self._make_stub_bin(with_ardia=False)
        hypr_log = self.tmp / "hyprctl.log"
        (fakebin / "pgrep").write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
        (fakebin / "hyprctl").write_text(
            f"""#!/bin/sh
printf '%s\\n' "$*" >> {str(hypr_log)!r}
if [ "$1" = "eval" ] && [ "${{FAKE_EVAL_FAIL:-0}}" = "1" ]; then
    echo "error: failed"
fi
exit 0
""",
            encoding="utf-8",
        )
        (fakebin / "hyprctl").chmod(0o755)
        env = {**self.env, "PATH": str(fakebin)}

        # Minor look/spacing tweaks update live via hyprctl eval without wiping Focus dim via reload.
        self._apply_ok("--set=spacing.gaps_in=10", env=env)
        calls = hypr_log.read_text(encoding="utf-8").splitlines()
        self.assertEqual(calls, ['eval require("hyprland.look").apply_ui()'])

        # Structural workspace-rule toggle (fill_single) and bare apply-ui use full hyprctl reload.
        hypr_log.write_text("", encoding="utf-8")
        self._apply_ok("--set=spacing.fill_single=false", env=env)
        calls = hypr_log.read_text(encoding="utf-8").splitlines()
        self.assertIn("reload", calls)

        hypr_log.write_text("", encoding="utf-8")
        self._apply_ok(env=env)
        self.assertIn("reload", hypr_log.read_text(encoding="utf-8").splitlines())

        # Failed eval falls back cleanly to hyprctl reload.
        hypr_log.write_text("", encoding="utf-8")
        self._apply_ok("--set=rounding.window=8", env={**env, "FAKE_EVAL_FAIL": "1"})
        calls = hypr_log.read_text(encoding="utf-8").splitlines()
        self.assertEqual(calls[0], 'eval require("hyprland.look").apply_ui()')
        self.assertIn("reload", calls)

    def test_font_mono_renders_into_ghostty_and_reloads_live(self):
        self._apply_ok("--no-reload")
        ghostty = (self.cfg / "ghostty/ui.conf").read_text(encoding="utf-8")
        self.assertIn("font-family =\nfont-family = BlexMono Nerd Font Mono\nfont-family = Noto Sans CJK JP\n", ghostty)
        self.assertIn('fixed="BlexMono Nerd Font Mono,12"', (self.cfg / "qt6ct/qt6ct.conf").read_text(encoding="utf-8"))
        self.assertIn("font_family_monospace = BlexMono Nerd Font Mono", (self.cfg / "hypr/hyprtoolkit.conf").read_text(encoding="utf-8"))
        self.assertEqual(self._read_json(self.cfg / "quickshell/ui.json")["font"]["family"], "BlexMono Nerd Font Propo")

        fakebin, _ = self._make_stub_bin(with_ardia=False)
        pkill_log = self.tmp / "pkill.log"
        (fakebin / "pkill").write_text(f"#!/bin/sh\nprintf '%s\\n' \"$*\" >> {str(pkill_log)!r}\nexit 0\n", encoding="utf-8")
        (fakebin / "pkill").chmod(0o755)
        self._apply_ok("--set=font.mono=Custom Mono", env={**self.env, "PATH": str(fakebin)})

        ghostty = (self.cfg / "ghostty/ui.conf").read_text(encoding="utf-8")
        self.assertIn("font-family =\nfont-family = Custom Mono\nfont-family = Noto Sans CJK JP\n", ghostty)
        self.assertIn("-USR2 -x ghostty", pkill_log.read_text(encoding="utf-8").splitlines())
