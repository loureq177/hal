import json
import os
import shlex
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

from _common import LIBEXEC_DIR, REPO, _read_json, _read_toml, load_module


class TestApplyApps(unittest.TestCase):
    def setUp(self):
        td = tempfile.TemporaryDirectory(prefix="test-apply-apps-")
        self.addCleanup(td.cleanup)
        self.tmp = Path(td.name)
        self.cfg = self.tmp / "config"
        self.cfg.mkdir(parents=True)
        shutil.copytree(REPO / "home/.config/apps", self.cfg / "apps")
        patcher = mock.patch.dict(os.environ, {"XDG_CONFIG_HOME": str(self.cfg)})
        patcher.start()
        self.addCleanup(patcher.stop)
        self.apps = load_module("apply_apps_unit", LIBEXEC_DIR / "apply-apps")

    def _read_toml(self, rel: str = "apps/apps.toml") -> dict:
        return _read_toml(self.cfg / rel)

    def _read_json(self, rel: str = "apps/apps.json"):
        return _read_json(self.cfg / rel)

    def run_apply_apps(self, *args: str, data_dir: Path | None = None) -> subprocess.CompletedProcess[str]:
        env = {**os.environ, "XDG_CONFIG_HOME": str(self.cfg)}
        if data_dir is not None:
            env["XDG_DATA_HOME"] = str(data_dir)
        return subprocess.run(
            [sys.executable, str(LIBEXEC_DIR / "apply-apps"), *args],
            env=env,
            capture_output=True,
            text=True,
            check=False,
        )

    def _apply_ok(self, *args: str, data_dir: Path | None = None) -> subprocess.CompletedProcess[str]:
        r = self.run_apply_apps(*args, data_dir=data_dir)
        self.assertEqual(r.returncode, 0, r.stderr)
        return r

    def test_save_and_load_choices_roundtrip(self):
        catalog = self._read_toml("apps/catalog.toml")
        choices = {
            "browser": catalog["browsers"][0]["id"],
            "special": [
                self.apps.special(catalog["category"][0], catalog["category"][0]["apps"][0], catalog["category"][0]["key"])
            ],
        }
        self.apps.save(choices)
        loaded = self.apps.load_choices(catalog)
        self.assertEqual(loaded["browser"], choices["browser"])
        self.assertEqual(len(loaded["special"]), 1)
        self.assertEqual(loaded["special"][0]["name"], choices["special"][0]["name"])

    def test_rendered_exes_reads_apps_json(self):
        catalog = self._read_toml("apps/catalog.toml")
        choices = {
            "browser": catalog["browsers"][0]["id"],
            "special": self.apps.standard(catalog) + [
                {"name": "music", "key": "S", "title": "Music", "app": "Spotify", "exec": "spotify", "class": "spotify", "app_icon": "spotify-client"},
            ],
        }
        self.apps.render(catalog, choices)
        exes = self.apps.rendered_exes()
        self.assertEqual(set(exes), {s["name"] for s in choices["special"]})
        self.assertTrue(all(isinstance(v, str) and v for v in exes.values()))
        by_name = {s["name"]: s for s in self._read_json()["specials"]}
        self.assertEqual(by_name["music"]["icon"], "")
        self.assertEqual(by_name["music"]["appIcon"], "spotify-client")
        self.assertIn("application/pdf=", (self.cfg / "hyprland-mimeapps.list").read_text(encoding="utf-8"))

    def test_render_preserves_user_pdf_default_in_mimeapps(self):
        catalog = self._read_toml("apps/catalog.toml")
        choices = {"browser": catalog["browsers"][0]["id"], "special": self.apps.standard(catalog)}
        (self.cfg / "mimeapps.list").write_text(
            "[Default Applications]\napplication/pdf=org.kde.okular.desktop\n",
            encoding="utf-8",
        )
        self.apps.render(catalog, choices)
        hypr_mime = (self.cfg / "hyprland-mimeapps.list").read_text(encoding="utf-8")
        self.assertNotIn("application/pdf=", hypr_mime)
        self.assertIn("text/html=", hypr_mime)

    def test_terminal_special_starts_in_its_dir_only_when_it_exists(self):
        there = {"name": "ai", "key": "A", "title": "AI", "app": "Agent", "term": "agent", "dir": str(self.tmp)}
        self.assertEqual(self.apps.hypr_special(there)["exe"], f"ghostty +new-window --working-directory={self.tmp} -e agent")
        gone = {**there, "dir": str(self.tmp / "missing")}
        self.assertEqual(self.apps.hypr_special(gone)["exe"], "ghostty +new-window -e agent")

    def test_load_choices_skips_legacy_url_entries(self):
        catalog = self._read_toml("apps/catalog.toml")
        self.apps.save(
            {
                "browser": "ardia",
                "special": [
                    {"name": "messages", "key": "W", "title": "Messages", "app": "WhatsApp", "url": "https://web.whatsapp.com"},
                    {"name": "music", "key": "S", "title": "Music", "app": "Spotify", "exec": "spotify"},
                ],
            }
        )
        loaded = self.apps.load_choices(catalog)
        self.assertEqual([s["name"] for s in loaded["special"]], ["music"])

    def test_desktop_entry_handles_leading_comments_and_empty_command(self):
        data_dir = self.tmp / "data"
        apps_dir = data_dir / "applications"
        apps_dir.mkdir(parents=True)
        (apps_dir / "sample-app.desktop").write_text(
            "# leading comment\n[Desktop Entry]\nName=Sample\nExec=/usr/bin/sample-app %u\nIcon=sample-icon\nStartupWMClass=SampleClass\n",
            encoding="utf-8",
        )
        with mock.patch.dict(os.environ, {"XDG_DATA_HOME": str(data_dir)}):
            self.assertEqual(self.apps.desktop_entry(""), {})
            found = self.apps.desktop_entry("sample-app")
            self.assertEqual(found["desktop"], "sample-app")
            self.assertEqual(found["app_icon"], "sample-icon")
            self.assertEqual(found["class"], "SampleClass")
            self.assertEqual(
                self.apps.clean_desktop_exec(
                    "/usr/bin/flatpak run --branch=stable --command=foo --file-forwarding org.example.Foo @@u %U @@"
                ),
                "/usr/bin/flatpak run --branch=stable --command=foo org.example.Foo",
            )
            self.assertEqual(self.apps.clean_desktop_exec("app --url=%u --flag 100%%"), "app --flag 100%")

    def test_cli_add_rebind_switch_app_and_remove_preserves_browser_and_custom_specials(self):
        # Seed apps.toml with a non-default browser and a custom hand-written special.
        self.apps.save(
            {
                "browser": "firefox",
                "special": [
                    {"name": "calendar", "key": "C", "title": "Calendar", "app": "Google Calendar", "exec": "gcal-pwa", "app_icon": "gcal"},
                    {"name": "scratch", "key": "Z", "title": "Scratch", "app": "MyTool", "exec": "mytool", "class": "MyTool", "icon": "terminal"},
                ],
            }
        )

        # --dump reports configured specials (including fixed activity), free keys, and unadded catalog presets.
        dump = json.loads(self._apply_ok("--dump").stdout)
        self.assertEqual(dump["browser"], "firefox")
        by_name = {s["name"]: s for s in dump["specials"]}
        self.assertEqual(by_name["calendar"]["key"], "C")
        self.assertFalse(by_name["calendar"]["fixed"])
        self.assertTrue(by_name["activity"]["fixed"])
        for taken in ("C", "Z", "R", "B"):  # configured, custom, fixed activity, reserved browser
            self.assertNotIn(taken, dump["freeKeys"])
        avail_ids = {c["id"] for c in dump["available"]}
        self.assertIn("files", avail_ids)
        self.assertNotIn("calendar", avail_ids)
        self.assertNotIn("activity", avail_ids)

        # --add-special adds a catalog preset with explicit app and default free key.
        self._apply_ok("--no-reload", "--add-special", "files", "--app", "Yazi")
        toml_after_add = self._read_toml()
        self.assertEqual(toml_after_add["browser"], "firefox")
        names_after_add = {s["name"]: s for s in toml_after_add["special"]}
        self.assertEqual(names_after_add["files"]["app"], "Yazi")
        self.assertEqual(names_after_add["files"]["key"], "F")
        self.assertEqual(names_after_add["scratch"]["exec"], "mytool")

        # --set-key rebinds lowercase input to uppercase and re-renders apps.lua + apps.json.
        self._apply_ok("--no-reload", "--set-key", "files", "u")
        json_by_name = {s["name"]: s for s in self._read_json()["specials"]}
        self.assertEqual(json_by_name["files"]["key"], "U")
        self.assertIn('key = "U"', (self.cfg / "apps/apps.lua").read_text(encoding="utf-8"))
        if shutil.which("luac"):
            self.assertEqual(subprocess.run(["luac", "-p", str(self.cfg / "apps/apps.lua")], capture_output=True, check=False).returncode, 0)

        # --set-app switches a category's app while keeping its custom key.
        self._apply_ok("--no-reload", "--set-app", "files", "Nautilus")
        files_entry = next(s for s in self._read_toml()["special"] if s["name"] == "files")
        self.assertEqual(files_entry["app"], "Nautilus")
        self.assertEqual(files_entry["key"], "U")

        # --remove-special drops only the target while preserving browser and remaining specials.
        self._apply_ok("--no-reload", "--remove-special", "files")
        toml_after_rm = self._read_toml()
        self.assertEqual(toml_after_rm["browser"], "firefox")
        self.assertEqual([s["name"] for s in toml_after_rm["special"]], ["calendar", "scratch"])
        self.assertNotIn("files", {s["name"] for s in self._read_json()["specials"]})

    def test_ensure_chromium_compositing_injects_flag_once(self):
        fn = self.apps.ensure_chromium_compositing
        wa = "ardia --ozone-platform=wayland --app=https://web.whatsapp.com"
        once = fn(wa)
        self.assertIn("--enable-prefer-compositing-to-lcd-text", once)
        self.assertEqual(fn(once), once)
        self.assertEqual(fn("/usr/lib/ardia/ardia --app=https://example.com").count("--enable-prefer-compositing-to-lcd-text"), 1)
        self.assertEqual(fn("firefox https://example.com"), "firefox https://example.com")

    def test_cli_validation_rejects_duplicate_reserved_fixed_and_unknown_inputs(self):
        self.apps.save(
            {
                "browser": "ardia",
                "special": [
                    {"name": "calendar", "key": "C", "title": "Calendar", "app": "Google Calendar", "exec": "gcal-pwa"},
                    {"name": "mail", "key": "E", "title": "Mail", "app": "Gmail", "exec": "gmail-pwa"},
                ],
            }
        )
        orig_toml = (self.cfg / "apps/apps.toml").read_text(encoding="utf-8")

        for bad_args in (
            ("--no-reload", "--set-key", "calendar", "E"),       # duplicate key
            ("--no-reload", "--set-key", "calendar", "B"),       # reserved key
            ("--no-reload", "--set-key", "calendar", "R"),       # fixed category key
            ("--no-reload", "--set-key", "calendar", "1"),       # non-letter
            ("--no-reload", "--set-key", "activity", "T"),       # fixed special
            ("--no-reload", "--set-key", "missing", "T"),        # unknown special
            ("--no-reload", "--add-special", "calendar"),        # duplicate name
            ("--no-reload", "--add-special", "activity"),        # fixed category
            ("--no-reload", "--add-special", "nonexistent"),     # unknown category
            ("--no-reload", "--add-special", "tasks", "--key", "C"),  # duplicate explicit key
            ("--no-reload", "--add-special", "tasks", "--app", "NoSuchApp"),
            ("--no-reload", "--remove-special", "activity"),     # fixed special
            ("--no-reload", "--remove-special", "nonexistent"),  # unknown special
            ("--no-reload", "--app", "Linear"),                  # --app without --add-special
        ):
            r = self.run_apply_apps(*bad_args)
            self.assertNotEqual(r.returncode, 0, f"expected failure for {bad_args}")
            self.assertEqual((self.cfg / "apps/apps.toml").read_text(encoding="utf-8"), orig_toml)

    def test_add_special_falls_back_to_free_key_when_catalog_default_taken_and_writes_atomically(self):
        # Occupy Files' default key "F" with calendar, and symlink apps.toml to verify symlink replacement.
        repo_target = self.tmp / "orig_apps.toml"
        repo_target.write_text(
            'browser = "ardia"\n\n[[special]]\nname = "calendar"\nkey = "F"\ntitle = "Calendar"\napp = "Google Calendar"\nexec = "gcal-pwa"\n',
            encoding="utf-8",
        )
        orig = repo_target.read_text(encoding="utf-8")
        (self.cfg / "apps/apps.toml").symlink_to(repo_target)

        self._apply_ok("--no-reload", "--add-special", "files")
        self.assertFalse((self.cfg / "apps/apps.toml").is_symlink())
        self.assertEqual(repo_target.read_text(encoding="utf-8"), orig)
        files_entry = next(s for s in self._read_toml()["special"] if s["name"] == "files")
        self.assertNotEqual(files_entry["key"], "F")
        self.assertRegex(files_entry["key"], r"^[A-Z]$")

    def test_add_desktop_pins_installed_app_or_pwa_with_native_icon(self):
        data_dir = self.tmp / "data"
        apps_dir = data_dir / "applications"
        apps_dir.mkdir(parents=True)
        (apps_dir / "pwa-linear.desktop").write_text(
            "[Desktop Entry]\nName=Linear\nExec=ardia --app=https://linear.app %U\nIcon=linear-pwa\nStartupWMClass=chrome-linear.app__-Default\n",
            encoding="utf-8",
        )
        self.apps.save({"browser": "ardia", "special": []})
        self._apply_ok("--no-reload", "--add-desktop", "pwa-linear", data_dir=data_dir)
        added = next(s for s in self._read_toml()["special"] if s["name"] == "linear")
        self.assertEqual(added["desktop"], "pwa-linear")
        self.assertEqual(added["app_icon"], "linear-pwa")
        self.assertEqual(added["exec"], "ardia --app=https://linear.app")
        self.assertIn("chrome-linear", added["class"])
        # Duplicate pin is rejected cleanly.
        self.assertNotEqual(self.run_apply_apps("--no-reload", "--add-desktop", "pwa-linear", data_dir=data_dir).returncode, 0)

    def test_add_desktop_converts_chromium_app_id_pwa_to_chromeless_app_url(self):
        data_dir = self.tmp / "data"
        apps_dir = data_dir / "applications"
        apps_dir.mkdir(parents=True)
        prof_dir = self.tmp / "chromium"
        ldb_dir = prof_dir / "Default/Sync Data/LevelDB"
        ldb_dir.mkdir(parents=True)
        app_id = "agimnkijcaahngcdmfeangaknmldooml"
        (ldb_dir / "000001.log").write_bytes(
            b"\x00\x01web_apps-dt-" + app_id.encode() + b"\x8c\x19\n%https://www.youtube.com/?feature=ytca\x12\x07YouTube"
        )
        (apps_dir / f"chrome-{app_id}-Default.desktop").write_text(
            f"[Desktop Entry]\nName=YouTube\n"
            f"Exec=/usr/lib/ardia/ardia --user-data-dir={prof_dir} --profile-directory=Default --app-id={app_id}\n"
            f"Icon=/tmp/yt.png\nStartupWMClass=chrome-{app_id}-Default\n",
            encoding="utf-8",
        )
        # Also test action-URL fallback when LevelDB has no record.
        other_id = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
        (apps_dir / f"chrome-{other_id}-Default.desktop").write_text(
            f"[Desktop Entry]\nName=FallbackApp\n"
            f"Exec=/usr/lib/ardia/ardia --user-data-dir={prof_dir} --profile-directory=Default --app-id={other_id}\n"
            f"Icon=/tmp/fb.png\nStartupWMClass=chrome-{other_id}-Default\n\n"
            f"[Desktop Action Home]\nName=Home\n"
            f'Exec=/usr/lib/ardia/ardia "--app-launch-url-for-shortcuts-menu-item=https://app.example.com/inbox"\n',
            encoding="utf-8",
        )
        self.apps.save({"browser": "ardia", "special": []})
        self._apply_ok("--no-reload", "--add-desktop", f"chrome-{app_id}-Default", data_dir=data_dir)
        yt = next(s for s in self._read_toml()["special"] if s["name"] == "youtube")
        self.assertIn("--app=https://www.youtube.com/?feature=ytca", yt["exec"])
        self.assertIn("--ozone-platform=wayland", yt["exec"])
        self.assertNotIn("--app-id=", yt["exec"])
        self.assertEqual(yt["class"], r"chrome-www\.youtube\.com__-Default")
        self.assertEqual(yt["app_icon"], "/tmp/yt.png")

        self._apply_ok("--no-reload", "--add-desktop", f"chrome-{other_id}-Default", data_dir=data_dir)
        fb = next(s for s in self._read_toml()["special"] if s["name"] == "fallbackapp")
        self.assertIn("--app=https://app.example.com/", fb["exec"])
        self.assertEqual(fb["class"], r"chrome-app\.example\.com__-Default")

    def test_set_webapp_browser_and_dump_roundtrip(self):
        self.apps.save({"browser": "ardia", "special": []})

        dump = json.loads(self._apply_ok("--dump").stdout)
        self.assertEqual(dump["webapp_browser"], "")
        self.assertIn({"id": "chromium", "name": "Chromium"}, dump["webappBrowsers"])
        self.assertNotIn("firefox", [b["id"] for b in dump["webappBrowsers"]])

        self._apply_ok("--no-reload", "--set-webapp-browser", "chromium")
        self.assertEqual(self._read_toml()["webapp_browser"], "chromium")
        self.assertEqual(json.loads(self._apply_ok("--dump").stdout)["webapp_browser"], "chromium")

        # Unknown and non-webapp browser IDs fail without modifying apps.toml.
        orig = (self.cfg / "apps/apps.toml").read_text(encoding="utf-8")
        self.assertNotEqual(self.run_apply_apps("--no-reload", "--set-webapp-browser", "no-such-browser").returncode, 0)
        self.assertNotEqual(self.run_apply_apps("--no-reload", "--set-webapp-browser", "firefox").returncode, 0)
        self.assertEqual((self.cfg / "apps/apps.toml").read_text(encoding="utf-8"), orig)

        # Clearing with "none" or "" removes webapp_browser from apps.toml.
        self._apply_ok("--no-reload", "--set-webapp-browser", "none")
        self.assertNotIn("webapp_browser", self._read_toml())
        self.assertEqual(json.loads(self._apply_ok("--dump").stdout)["webapp_browser"], "")

        self._apply_ok("--no-reload", "--set-webapp-browser", "chromium")
        self._apply_ok("--no-reload", "--set-webapp-browser", "")
        self.assertNotIn("webapp_browser", self._read_toml())

    def test_webapp_browser_rewrites_webapps_at_render_time_only(self):
        data_dir = self.tmp / "data"
        apps_dir = data_dir / "applications"
        apps_dir.mkdir(parents=True)
        prof_dir = self.tmp / "browser-prof"
        ldb_dir = prof_dir / "Default/Sync Data/LevelDB"
        ldb_dir.mkdir(parents=True)
        app_id = "agimnkijcaahngcdmfeangaknmldooml"
        (ldb_dir / "000001.log").write_bytes(
            b"\x00\x01web_apps-dt-" + app_id.encode() + b"\x8c\x19\n%https://www.youtube.com/?feature=ytca\x12\x07YouTube"
        )
        desktop_id = f"chrome-{app_id}-Default"
        (apps_dir / f"{desktop_id}.desktop").write_text(
            f"[Desktop Entry]\nName=YouTube\n"
            f"Exec=/usr/lib/some-browser/browser --user-data-dir={prof_dir} --profile-directory=Default --app-id={app_id}\n"
            f"StartupWMClass={desktop_id}\n",
            encoding="utf-8",
        )
        self.apps.save(
            {
                "browser": "ardia",
                "special": [
                    {"name": "files", "key": "F", "title": "Files", "app": "Nautilus", "exec": "nautilus --new-window", "class": "org.gnome.Nautilus"},
                    {"name": "music", "key": "S", "title": "Music", "app": "Spotify", "exec": "spotify", "class": "spotify"},
                    {"name": "linear", "key": "I", "title": "Linear", "app": "Linear", "exec": "other-browser --app=https://linear.app", "class": r"chrome-linear\.app__-Work"},
                    {
                        "name": "youtube",
                        "key": "Y",
                        "title": "YouTube",
                        "app": "YouTube",
                        "desktop": desktop_id,
                        "exec": f"/usr/lib/some-browser/browser --user-data-dir={prof_dir} --profile-directory=Default --app-id={app_id}",
                        "class": desktop_id,
                    },
                ],
            }
        )

        self._apply_ok("--no-reload", "--set-webapp-browser", "chromium", data_dir=data_dir)

        # Original special entries in apps.toml stay untouched.
        toml_by_name = {s["name"]: s for s in self._read_toml()["special"]}
        self.assertEqual(toml_by_name["linear"]["exec"], "other-browser --app=https://linear.app")
        self.assertIn(f"--app-id={app_id}", toml_by_name["youtube"]["exec"])

        # Rendered apps.json and apps.lua rewrite only browser webapps.
        json_by_name = {s["name"]: s for s in self._read_json()["specials"]}
        self.assertEqual(json_by_name["activity"]["exe"], "ghostty +new-window -e btop")
        self.assertEqual(json_by_name["files"]["exe"], "nautilus --new-window")
        self.assertEqual(json_by_name["music"]["exe"], "spotify")

        for name, expected_url in (
            ("linear", "--app=https://linear.app"),
            ("youtube", "--app=https://www.youtube.com/?feature=ytca"),
        ):
            exe = json_by_name[name]["exe"]
            self.assertTrue(exe.startswith("chromium "), exe)
            self.assertIn("--ozone-platform=wayland", exe)
            self.assertIn("--no-first-run", exe)
            self.assertIn("--no-default-browser-check", exe)
            self.assertIn(expected_url, exe)
            self.assertNotIn("--app-id=", exe)

        lua = (self.cfg / "apps/apps.lua").read_text(encoding="utf-8")
        self.assertIn(r'class = "chrome-linear\\.app__-Default"', lua)
        self.assertIn(r'class = "chrome-www\\.youtube\\.com__-Default"', lua)
        self.assertIn('class = "org.gnome.Nautilus"', lua)
        self.assertIn('class = "spotify"', lua)
        if shutil.which("luac"):
            self.assertEqual(subprocess.run(["luac", "-p", str(self.cfg / "apps/apps.lua")], capture_output=True, check=False).returncode, 0)

        # Clearing webapp_browser restores the original special exec on render.
        self._apply_ok("--no-reload", "--set-webapp-browser", "none", data_dir=data_dir)
        restored = {s["name"]: s for s in self._read_json()["specials"]}
        self.assertEqual(restored["linear"]["exe"], "other-browser --app=https://linear.app")

    def test_catalog_webapp_exec_isolates_ardia_webapps_and_respects_overrides(self):
        data_dir = self.tmp / "my data"
        apps_dir = data_dir / "applications"
        apps_dir.mkdir(parents=True)
        prof_dir = self.tmp / "ardia-gpui-prof"
        ldb_dir = prof_dir / "Default/Sync Data/LevelDB"
        ldb_dir.mkdir(parents=True)
        app_id = "agimnkijcaahngcdmfeangaknmldooml"
        (ldb_dir / "000001.log").write_bytes(
            b"\x00\x01web_apps-dt-" + app_id.encode() + b"\x8c\x19\n%https://www.youtube.com/?feature=ytca\x12\x07YouTube"
        )
        desktop_id = f"chrome-{app_id}-Default"
        (apps_dir / f"{desktop_id}.desktop").write_text(
            f"[Desktop Entry]\nName=YouTube\n"
            f"Exec=/usr/lib/ardia/ardia --user-data-dir={prof_dir} --profile-directory=Default --app-id={app_id}\n"
            f"StartupWMClass={desktop_id}\n",
            encoding="utf-8",
        )
        self.apps.save(
            {
                "browser": "ardia",
                "special": [
                    {"name": "calendar", "key": "C", "title": "Calendar", "app": "Google Calendar", "exec": "ardia --ozone-platform=wayland --app=https://calendar.google.com"},
                    {
                        "name": "youtube",
                        "key": "Y",
                        "title": "YouTube",
                        "app": "YouTube",
                        "desktop": desktop_id,
                        "exec": f"/usr/lib/ardia/ardia --user-data-dir={prof_dir} --profile-directory=Default --app-id={app_id}",
                        "class": desktop_id,
                    },
                    {"name": "docs", "key": "D", "title": "Docs", "app": "Ardia", "exec": "ardia https://example.com"},
                    {"name": "linear", "key": "I", "title": "Linear", "app": "Linear", "exec": "chromium --app=https://linear.app"},
                ],
            }
        )

        self._apply_ok("--no-reload", data_dir=data_dir)
        expected_dir = f"--user-data-dir={data_dir}/hal/ardia-webapps"

        # Original apps.toml stays clean; only rendered outputs isolate Ardia --app webapps.
        toml_by_name = {s["name"]: s for s in self._read_toml()["special"]}
        self.assertNotIn("--ardia-shell=webui", toml_by_name["calendar"]["exec"])
        self.assertIn(f"--app-id={app_id}", toml_by_name["youtube"]["exec"])

        json_by_name = {s["name"]: s for s in self._read_json()["specials"]}
        for name, expected_url in (
            ("calendar", "--app=https://calendar.google.com"),
            ("youtube", "--app=https://www.youtube.com/?feature=ytca"),
        ):
            tokens = shlex.split(json_by_name[name]["exe"])
            self.assertEqual(tokens[0], "ardia")
            self.assertIn("--ardia-shell=webui", tokens)
            self.assertIn(expected_dir, tokens)
            self.assertIn("--disable-features=DisableLoadExtensionCommandLineSwitch", tokens)
            self.assertTrue(any(t.startswith("--load-extension=") and t.endswith("webapp-link-handoff") for t in tokens))
            self.assertIn(expected_url, tokens)
            self.assertEqual(tokens.count("--enable-prefer-compositing-to-lcd-text"), 1)
            self.assertNotIn(f"--user-data-dir={prof_dir}", tokens)

        nmh_path = data_dir / "hal/ardia-webapps/NativeMessagingHosts/hal.link_handoff.json"
        self.assertTrue(nmh_path.is_file())
        nmh = json.loads(nmh_path.read_text(encoding="utf-8"))
        self.assertEqual(nmh["allowed_origins"], [f"chrome-extension://{self.apps._WEBAPP_EXT_ID}/"])
        self.assertTrue(Path(nmh["path"]).name == "webapp-link-handoff")

        # Non-webapp Ardia command, non-Ardia webapp, and main browser.exec stay untouched.
        self.assertNotIn("--ardia-shell=webui", json_by_name["docs"]["exe"])
        self.assertNotIn("--ardia-shell=webui", json_by_name["linear"]["exe"])
        lua = (self.cfg / "apps/apps.lua").read_text(encoding="utf-8")
        self.assertIn('exec = "ardia --enable-prefer-compositing-to-lcd-text"', lua)
        self.assertIn(r'class = "chrome-www\\.youtube\\.com__-Default"', lua)
        if shutil.which("luac"):
            self.assertEqual(subprocess.run(["luac", "-p", str(self.cfg / "apps/apps.lua")], capture_output=True, check=False).returncode, 0)

        # Explicit webapp_browser = "ardia" routes third-party webapps through Ardia's webapp_exec.
        self._apply_ok("--no-reload", "--set-webapp-browser", "ardia", data_dir=data_dir)
        linear_tokens = shlex.split({s["name"]: s for s in self._read_json()["specials"]}["linear"]["exe"])
        self.assertEqual(linear_tokens[0], "ardia")
        self.assertIn("--ardia-shell=webui", linear_tokens)
        self.assertIn(expected_dir, linear_tokens)
        self.assertIn("--app=https://linear.app", linear_tokens)

        # Explicit webapp_browser = "chromium" overrides Ardia's catalog webapp_exec.
        self._apply_ok("--no-reload", "--set-webapp-browser", "chromium", data_dir=data_dir)
        cal_tokens = shlex.split({s["name"]: s for s in self._read_json()["specials"]}["calendar"]["exe"])
        self.assertEqual(cal_tokens[0], "chromium")
        self.assertNotIn("--ardia-shell=webui", cal_tokens)

    def test_packages_includes_and_deduplicates_webapp_browser(self):
        self.apps.save({"browser": "firefox", "webapp_browser": "chromium", "special": []})
        lines = self._apply_ok("--packages").stdout.splitlines()
        self.assertIn("pacman firefox", lines)
        self.assertIn("pacman chromium", lines)

        self.apps.save({"browser": "chromium", "webapp_browser": "chromium", "special": []})
        dedup = self._apply_ok("--packages").stdout.splitlines()
        self.assertEqual(dedup.count("pacman chromium"), 1)

    def test_webapp_link_handoff_opens_http_and_rejects_unsafe_schemes(self):
        import struct

        host = REPO / "home/.local/libexec/hal/webapp-link-handoff"
        fake_bin = self.tmp / "fake-bin"
        fake_bin.mkdir()
        log_file = self.tmp / "opened.txt"
        xdg = fake_bin / "xdg-open"
        xdg.write_text(f'#!/bin/sh\nprintf "%s\\n" "$1" >> "{log_file}"\n', encoding="utf-8")
        xdg.chmod(0o755)
        env = {**os.environ, "PATH": f"{fake_bin}:{os.environ.get('PATH', '')}"}

        def send(payload):
            raw = json.dumps(payload).encode("utf-8")
            res = subprocess.run([str(host)], input=struct.pack("<I", len(raw)) + raw, capture_output=True, env=env, check=True)
            n = struct.unpack("<I", res.stdout[:4])[0]
            return json.loads(res.stdout[4 : 4 + n].decode("utf-8"))

        self.assertEqual(send({"url": "https://example.com/a?b=1"}), {"ok": True})
        self.assertEqual(send({"url": "javascript:alert(1)"}), {"ok": False})
        self.assertEqual(send({"url": "file:///etc/passwd"}), {"ok": False})
        self.assertEqual(log_file.read_text(encoding="utf-8").splitlines(), ["https://example.com/a?b=1"])

    def test_webapp_link_handoff_keeps_auth_in_app_and_closes_normal_tabs(self):
        ext_dir = REPO / "home/.local/lib/dotfiles/webapp-link-handoff"
        script = f"""
import assert from "node:assert/strict";
import fs from "node:fs";
import vm from "node:vm";

const rulesSrc = fs.readFileSync({str(ext_dir / "rules.js")!r}, "utf8");
const bgSrc = fs.readFileSync({str(ext_dir / "bg.js")!r}, "utf8");

const listeners = {{ onCreated: null, onUpdated: null, onRemoved: null, onMessage: null }};
const nativeCalls = [];
const updatedTabs = [];
const removedTabs = [];
const tabsById = {{ 10: {{ id: 10, url: "https://workspace.google.com/products/calendar/" }} }};
const winsById = {{ 1: {{ id: 1, type: "normal" }}, 2: {{ id: 2, type: "popup" }} }};

const ctx = vm.createContext({{
  URL,
  Set,
  importScripts: () => vm.runInContext(rulesSrc, ctx),
  chrome: {{
    runtime: {{
      lastError: null,
      sendNativeMessage: (_name, msg, cb) => {{ nativeCalls.push(msg.url); cb?.(); }},
      onMessage: {{ addListener: (fn) => {{ listeners.onMessage = fn; }} }},
    }},
    tabs: {{
      onCreated: {{ addListener: (fn) => {{ listeners.onCreated = fn; }} }},
      onUpdated: {{ addListener: (fn) => {{ listeners.onUpdated = fn; }} }},
      onRemoved: {{ addListener: (fn) => {{ listeners.onRemoved = fn; }} }},
      get: async (id) => tabsById[id],
      update: async (id, patch) => {{ updatedTabs.push([id, patch.url]); }},
      remove: async (id) => {{ removedTabs.push(id); }},
    }},
    windows: {{
      get: async (id) => winsById[id],
      remove: async () => {{}},
    }},
  }},
}});
vm.runInContext(bgSrc, ctx);

// Sign-in / auth / Google Workspace landing links stay in-app.
assert.equal(ctx.halShouldStayInApp("https://accounts.google.com/AccountChooser/signinchooser?service=cl", "https://workspace.google.com/products/calendar/"), true);
assert.equal(ctx.halShouldStayInApp("https://calendar.google.com/calendar/u/0/r", "https://workspace.google.com/products/calendar/"), true);
assert.equal(ctx.halShouldStayInApp("https://github.com/login/oauth/authorize?client_id=1", "https://legion.tail18c5d6.ts.net/"), true);
assert.equal(ctx.halShouldStayInApp("https://example.com/article", "https://web.whatsapp.com/"), false);
assert.equal(ctx.halShouldStayInApp("https://docs.google.com/document/d/1", "https://mail.google.com/mail/u/0/"), false);

// Background fallback redirects opener tab in place for sign-in and closes the spawned normal tab.
await listeners.onCreated({{ id: 21, windowId: 1, openerTabId: 10, pendingUrl: "https://accounts.google.com/ServiceLogin?service=cl" }});
await new Promise((r) => setTimeout(r, 10));
assert.deepEqual(updatedTabs, [[10, "https://accounts.google.com/ServiceLogin?service=cl"]]);
assert.deepEqual(removedTabs, [21]);
assert.deepEqual(nativeCalls, []);

// External URL in a spawned normal tab hands off to main browser and closes the spawned normal tab.
await listeners.onUpdated(22, {{ url: "https://example.com/docs" }}, {{ id: 22, windowId: 1, openerTabId: 10 }});
await new Promise((r) => setTimeout(r, 10));
assert.deepEqual(nativeCalls, ["https://example.com/docs"]);
assert.deepEqual(removedTabs, [21, 22]);

// Popup windows (type === "popup") are left untouched.
await listeners.onCreated({{ id: 23, windowId: 2, pendingUrl: "https://example.com/oauth-popup" }});
await new Promise((r) => setTimeout(r, 10));
assert.deepEqual(removedTabs, [21, 22]);
"""
        res = subprocess.run(["node", "--input-type=module", "-e", script], capture_output=True, text=True, check=False)
        self.assertEqual(res.returncode, 0, res.stderr)




