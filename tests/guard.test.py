#!/usr/bin/env python3
"""Unit tests for bin/rex-guard (Agent-agnostic CLI dispatch guard)."""

from __future__ import annotations

import json
import os
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[1]
GUARD_BIN = REPO_ROOT / "bin" / "rex-guard"


FAKE_REX_PY = r"""#!/usr/bin/env python3
import json
import os
import sys
from pathlib import Path

log_path = Path(os.environ["FAKE_REX_LOG"])
with log_path.open("a", encoding="utf-8") as f:
    f.write(json.dumps(sys.argv[1:]) + "\n")

args = sys.argv[1:]
if len(args) >= 2 and args[0] == "block" and args[1] == "call":
    block_id = ""
    for i, a in enumerate(args):
        if a in ("-b", "--block") and i + 1 < len(args):
            block_id = args[i + 1]
        elif a.startswith("--block="):
            block_id = a.split("=", 1)[1]
    app_map = json.loads(os.environ.get("FAKE_REX_APPS", "{}"))
    app = app_map.get(block_id)
    if app:
        print(json.dumps({"records": [{"state": "done", "app": app, "effective_app": app}]}))
    else:
        print(json.dumps({"records": []}))
    sys.exit(0)

print("FORWARDED:" + json.dumps(args))
"""


class RexGuardTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.tmp_dir = Path(self.tmp.name)
        self.fake_bin_dir = self.tmp_dir / "real-bin"
        self.fake_bin_dir.mkdir(parents=True, exist_ok=True)
        self.fake_rex = self.fake_bin_dir / "rex"
        self.fake_rex.write_text(FAKE_REX_PY, encoding="utf-8")
        self.fake_rex.chmod(self.fake_rex.stat().st_mode | stat.S_IXUSR)

        self.guard_dir = self.tmp_dir / "guard-bin"
        self.guard_dir.mkdir(parents=True, exist_ok=True)
        self.guard_link = self.guard_dir / "rex"
        self.guard_link.symlink_to(GUARD_BIN)

        self.log_file = self.tmp_dir / "calls.jsonl"
        self.app_map = {
            "block:agy": "antigravity",
            "block:claude": "claude-code",
            "block:codex": "codex",
            "block:opencode": "opencode",
        }

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def run_guard(
        self, args: list[str], extra_env: dict[str, str] | None = None
    ) -> subprocess.CompletedProcess[str]:
        env = os.environ.copy()
        env["PATH"] = f"{self.guard_dir}:{self.fake_bin_dir}:/usr/bin:/bin"
        env.pop("REX_REAL_BIN", None)
        env.pop("REX_ALLOW_RAW_SEND", None)
        env.pop("REX_BLOCK", None)
        env["FAKE_REX_LOG"] = str(self.log_file)
        env["FAKE_REX_APPS"] = json.dumps(self.app_map)
        if extra_env:
            env.update(extra_env)
        return subprocess.run(
            [str(self.guard_link), *args],
            env=env,
            text=True,
            capture_output=True,
            timeout=10,
            check=False,
        )

    def test_fast_path_non_send_passes_through(self) -> None:
        res = self.run_guard(["ls", "--json"])
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertIn('FORWARDED:["ls", "--json"]', res.stdout)

    def test_refuses_raw_long_send_to_all_agent_apps(self) -> None:
        for block_id, app in self.app_map.items():
            with self.subTest(block_id=block_id, app=app):
                res = self.run_guard(
                    ["send", "-b", block_id, "Implement feature X and run tests"]
                )
                self.assertEqual(res.returncode, 2, res.stdout + res.stderr)
                self.assertIn("rex-guard: refused", res.stderr)
                self.assertIn(f"app={app}", res.stderr)
                self.assertIn("rex do agent_dispatch", res.stderr)

    def test_allows_shell_pane_short_confirm_and_explicit_newline(self) -> None:
        res_shell = self.run_guard(
            ["send", "-b", "block:shell", "echo hello from plain terminal"]
        )
        self.assertEqual(res_shell.returncode, 0, res_shell.stderr)

        res_short = self.run_guard(["send", "-b", "block:agy", "y"])
        self.assertEqual(res_short.returncode, 0, res_short.stderr)

        res_nl = self.run_guard(
            ["send", "-b", "block:claude", "Implement feature X\n"]
        )
        self.assertEqual(res_nl.returncode, 0, res_nl.stderr)

        res_help = self.run_guard(["send", "--help"])
        self.assertEqual(res_help.returncode, 0, res_help.stderr)

    def test_allows_explicit_override_flag_and_env(self) -> None:
        res_flag = self.run_guard(
            [
                "send",
                "--allow-raw-send",
                "-b",
                "block:codex",
                "Implement feature X and run tests",
            ]
        )
        self.assertEqual(res_flag.returncode, 0, res_flag.stderr)
        self.assertNotIn("--allow-raw-send", res_flag.stdout)

        res_env = self.run_guard(
            ["send", "-b", "block:agy", "Implement feature X and run tests"],
            extra_env={"REX_ALLOW_RAW_SEND": "1"},
        )
        self.assertEqual(res_env.returncode, 0, res_env.stderr)

    def test_refuses_env_rex_block_without_b_flag(self) -> None:
        res = self.run_guard(
            ["send", "Please inspect failing tests and report"],
            extra_env={"REX_BLOCK": "block:agy"},
        )
        self.assertEqual(res.returncode, 2)
        self.assertIn("block=block:agy", res.stderr)


if __name__ == "__main__":
    unittest.main(verbosity=2)
