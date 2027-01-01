"""Tests for home/.local/libexec/hal/stop-screenshare."""

from __future__ import annotations

import json
import os
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

from _common import LIBEXEC_DIR, load_module

SCRIPT = LIBEXEC_DIR / "stop-screenshare"
MOD = load_module("stop_screenshare", SCRIPT)


def _write_exec(path: Path, body: str) -> None:
    path.write_text(body, encoding="utf-8")
    path.chmod(path.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)


class StopScreenshareTests(unittest.TestCase):
    def test_find_portal_screencast_nodes_filters_webcams_and_audio(self) -> None:
        objects = [
            {
                "id": 90,
                "type": "PipeWire:Interface:Client",
                "info": {"props": {"application.process.binary": "xdg-desktop-portal-hyprland"}},
            },
            {
                "id": 91,
                "type": "PipeWire:Interface:Client",
                "info": {"props": {"application.process.binary": "xdg-desktop-portal-wlr"}},
            },
            {
                "id": 83,
                "type": "PipeWire:Interface:Node",
                "info": {"props": {"media.class": "Video/Source", "node.name": "v4l2_input.usb-cam"}},
            },
            {
                "id": 107,
                "type": "PipeWire:Interface:Node",
                "info": {"props": {"media.class": "Audio/Sink", "node.name": "xdph-streaming-fake-audio"}},
            },
            {
                "id": 140,
                "type": "PipeWire:Interface:Node",
                "info": {"props": {"media.class": "Video/Source", "node.name": "xdph-streaming-abc123"}},
            },
            {
                "id": 141,
                "type": "PipeWire:Interface:Node",
                "info": {"props": {"media.class": "Video/Source", "node.name": "portal-stream", "client.id": 91}},
            },
        ]
        self.assertEqual(MOD.find_portal_screencast_nodes(objects), [140, 141])

    def test_cli_destroys_portal_nodes_and_restarts_wayvnc_service(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            bin_dir = Path(tmp) / "bin"
            bin_dir.mkdir()
            log = Path(tmp) / "calls.log"
            dump_payload = json.dumps(
                [
                    {
                        "id": 83,
                        "type": "PipeWire:Interface:Node",
                        "info": {"props": {"media.class": "Video/Source", "node.name": "v4l2_input.cam"}},
                    },
                    {
                        "id": 201,
                        "type": "PipeWire:Interface:Node",
                        "info": {"props": {"media.class": "Video/Source", "node.name": "xdph-streaming-42"}},
                    },
                ]
            )
            _write_exec(bin_dir / "pw-dump", f"#!/bin/sh\nprintf '%s' '{dump_payload}'\n")
            _write_exec(bin_dir / "pw-cli", f"#!/bin/sh\necho \"pw-cli $*\" >> '{log}'\n")
            _write_exec(
                bin_dir / "wayvncctl",
                f"""#!/bin/sh
echo "wayvncctl $*" >> '{log}'
if [ "$1" = "-j" ] && [ "$2" = "client-list" ]; then
    printf '[{{"id": 7}}]'
fi
""",
            )
            _write_exec(
                bin_dir / "systemctl",
                f"""#!/bin/sh
echo "systemctl $*" >> '{log}'
exit 0
""",
            )
            env = {**os.environ, "PATH": f"{bin_dir}:/usr/bin:/bin"}
            res = subprocess.run([str(SCRIPT)], env=env, capture_output=True, text=True, check=False)
            self.assertEqual(res.returncode, 0, res.stderr)
            calls = log.read_text(encoding="utf-8").splitlines()
            self.assertIn("pw-cli destroy 201", calls)
            self.assertNotIn("pw-cli destroy 83", calls)
            self.assertIn("wayvncctl client-disconnect 7", calls)
            self.assertIn("systemctl --user restart wayvnc.service", calls)

    def test_cli_detaches_manual_wayvnc_when_service_inactive(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            bin_dir = Path(tmp) / "bin"
            bin_dir.mkdir()
            log = Path(tmp) / "calls.log"
            _write_exec(bin_dir / "pw-dump", "#!/bin/sh\nprintf '[]'\n")
            _write_exec(bin_dir / "pw-cli", f"#!/bin/sh\necho \"pw-cli $*\" >> '{log}'\n")
            _write_exec(
                bin_dir / "systemctl",
                """#!/bin/sh
exit 3
""",
            )
            _write_exec(
                bin_dir / "wayvncctl",
                f"""#!/bin/sh
echo "wayvncctl $*" >> '{log}'
if [ "$1" = "-j" ] && [ "$2" = "client-list" ]; then
    printf '[]'
fi
""",
            )
            env = {**os.environ, "PATH": f"{bin_dir}:/usr/bin:/bin"}
            res = subprocess.run([str(SCRIPT)], env=env, capture_output=True, text=True, check=False)
            self.assertEqual(res.returncode, 0, res.stderr)
            calls = log.read_text(encoding="utf-8").splitlines()
            self.assertEqual(calls, ["wayvncctl -j client-list", "wayvncctl detach"])


if __name__ == "__main__":
    unittest.main()
