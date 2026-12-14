#!/usr/bin/env python3
"""Unit tests for rex-dispatch CLI and safety gates."""

import sys

sys.dont_write_bytecode = True

import json
import os
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
REX_DISPATCH = ROOT / "bin" / "rex-dispatch"

MOCK_REX_SCRIPT = r"""#!/usr/bin/env python3
import fcntl, json, os, sys, time
from pathlib import Path

ctrl_dir = Path(os.environ["MOCK_CTRL_DIR"])
args = sys.argv[1:]
with open(ctrl_dir / "calls.jsonl", "a+", encoding="utf-8") as f:
    fcntl.flock(f, fcntl.LOCK_EX)
    f.write(json.dumps({"bin": "rex", "args": args, "ts": time.time()}) + "\n")
    fcntl.flock(f, fcntl.LOCK_UN)

if args and args[0] == "capture":
    cap_file = ctrl_dir / "capture.txt"
    if cap_file.exists():
        sys.stdout.write(cap_file.read_text(encoding="utf-8"))
    sys.exit(0)
if args and args[0] in ("send", "send-key"):
    sys.exit(0)
sys.stderr.write(f"unexpected mock rex args: {args}\n")
sys.exit(2)
"""

MOCK_WATCH_SCRIPT = r"""#!/usr/bin/env python3
import fcntl, json, os, sys, time
from pathlib import Path

ctrl_dir = Path(os.environ["MOCK_CTRL_DIR"])
args = sys.argv[1:]
with open(ctrl_dir / "calls.jsonl", "a+", encoding="utf-8") as f:
    fcntl.flock(f, fcntl.LOCK_EX)
    f.write(json.dumps({"bin": "rex-watch", "args": args, "ts": time.time()}) + "\n")
    fcntl.flock(f, fcntl.LOCK_UN)

if args == ["status"]:
    armed = os.environ.get("MOCK_WATCH_ARMED", "1") == "1"
    sys.stdout.write(json.dumps({"armed": armed}) + "\n")
    sys.exit(0)
if args and args[0] == "add":
    sys.stdout.write(json.dumps({"watch_blocks": args[1:]}) + "\n")
    sys.exit(0)
sys.stderr.write(f"unexpected mock rex-watch args: {args}\n")
sys.exit(2)
"""


class RexDispatchTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.base = Path(self.tmp.name)
        self.mock_bin = self.base / "mock_bin"
        self.ctrl_dir = self.base / "ctrl"
        self.mock_bin.mkdir(parents=True, exist_ok=True)
        self.ctrl_dir.mkdir(parents=True, exist_ok=True)

        for name, content in (("rex", MOCK_REX_SCRIPT), ("rex-watch", MOCK_WATCH_SCRIPT)):
            p = self.mock_bin / name
            p.write_text(content, encoding="utf-8")
            p.chmod(p.stat().st_mode | stat.S_IXUSR)

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def run_dispatch(self, args, stdin_data=None, armed=True) -> subprocess.CompletedProcess:
        env = os.environ.copy()
        env["PATH"] = f"{self.mock_bin}{os.pathsep}{env.get('PATH', '')}"
        env["MOCK_CTRL_DIR"] = str(self.ctrl_dir)
        env["MOCK_WATCH_ARMED"] = "1" if armed else "0"
        env["PYTHONDONTWRITEBYTECODE"] = "1"
        return subprocess.run(
            [sys.executable, "-B", str(REX_DISPATCH), *args],
            input=stdin_data,
            env=env,
            capture_output=True,
            text=True,
            check=False,
        )

    def read_calls(self):
        p = self.ctrl_dir / "calls.jsonl"
        if not p.exists():
            return []
        return [json.loads(line) for line in p.read_text(encoding="utf-8").splitlines() if line.strip()]

    def set_capture(self, text: str) -> None:
        (self.ctrl_dir / "capture.txt").write_text(text, encoding="utf-8")

    def test_missing_or_invalid_mode_rejected(self) -> None:
        r_missing = self.run_dispatch(["--block", "block:b1", "--brief", "do work"])
        self.assertEqual(r_missing.returncode, 2)
        self.assertEqual(self.read_calls(), [])

        r_invalid = self.run_dispatch(["--block", "block:b1", "--mode", "auto", "--brief", "do work"])
        self.assertEqual(r_invalid.returncode, 2)
        self.assertEqual(self.read_calls(), [])

    def test_single_mode_requires_valid_reason(self) -> None:
        for bad_args in (
            ["--block", "block:b1", "--mode", "single", "--brief", "fix typo"],
            ["--block", "block:b1", "--mode", "single", "--reason", "      ", "--brief", "fix typo"],
            ["--block", "block:b1", "--mode", "single", "--reason", "short", "--brief", "fix typo"],
            ["--block", "block:b1", "--mode", "single", "--reason", "a    b", "--brief", "fix typo"],
        ):
            res = self.run_dispatch(bad_args)
            self.assertEqual(res.returncode, 2, bad_args)
            self.assertIn("--reason", res.stderr)
        self.assertEqual(self.read_calls(), [])

        for good_reason in ("single file tweak", "单个文件小修", "123456"):
            res_ok = self.run_dispatch([
                "--block", "block:b1",
                "--mode", "single",
                "--reason", good_reason,
                "--brief", "fix typo",
                "--dry-run",
            ])
            self.assertEqual(res_ok.returncode, 0, res_ok.stderr)
            plan = json.loads(res_ok.stdout)
            self.assertEqual(plan["reason"], good_reason)

    def test_single_mode_passthrough(self) -> None:
        brief = "Fix one line in README without /swarm"
        res = self.run_dispatch([
            "--block", "block:b1",
            "--mode", "single",
            "--reason", "single file edit",
            "--brief", brief,
            "--dry-run",
        ])
        self.assertEqual(res.returncode, 0, res.stderr)
        plan = json.loads(res.stdout)
        self.assertEqual(plan["payload"], brief)
        self.assertFalse(plan["prefix_added"])
        self.assertFalse(plan["reminder_added"])

    def test_swarm_mode_prefix_reminder_and_idempotency(self) -> None:
        r1 = self.run_dispatch(["--block", "block:b1", "--mode", "swarm", "--brief", "Implement feature X", "--dry-run"])
        self.assertEqual(r1.returncode, 0, r1.stderr)
        p1 = json.loads(r1.stdout)
        self.assertTrue(p1["payload"].startswith("/swarm Implement feature X"))
        self.assertIn("git status --porcelain", p1["payload"])
        self.assertIn("wip:", p1["payload"])
        self.assertTrue(p1["prefix_added"])
        self.assertTrue(p1["reminder_added"])

        # Feeding shaped payload back must be completely idempotent.
        r2 = self.run_dispatch(["--block", "block:b1", "--mode", "swarm", "--brief", p1["payload"], "--dry-run"])
        self.assertEqual(r2.returncode, 0, r2.stderr)
        p2 = json.loads(r2.stdout)
        self.assertEqual(p2["payload"], p1["payload"])
        self.assertFalse(p2["prefix_added"])
        self.assertFalse(p2["reminder_added"])

        # Existing /swarm prefix is kept without double-prefixing; reminder added when missing.
        r3 = self.run_dispatch(["--block", "block:b1", "--mode", "swarm", "--brief", "/swarm Refactor API", "--dry-run"])
        self.assertEqual(r3.returncode, 0, r3.stderr)
        p3 = json.loads(r3.stdout)
        self.assertFalse(p3["prefix_added"])
        self.assertTrue(p3["reminder_added"])
        self.assertTrue(p3["payload"].startswith("/swarm Refactor API"))
        self.assertFalse(p3["payload"].startswith("/swarm /swarm"))

        # Existing wip: or git status --porcelain skips reminder while still adding /swarm prefix if absent.
        for marker in ("wip: saved first", "checked git status --porcelain clean"):
            r4 = self.run_dispatch(["--block", "block:b1", "--mode", "swarm", "--brief", marker, "--dry-run"])
            self.assertEqual(r4.returncode, 0, r4.stderr)
            p4 = json.loads(r4.stdout)
            self.assertEqual(p4["payload"], f"/swarm {marker}")
            self.assertTrue(p4["prefix_added"])
            self.assertFalse(p4["reminder_added"])

    def test_newline_and_cr_rejection_across_sources(self) -> None:
        for bad_brief in ("line1\nline2", "line1\rline2", "trailing\n"):
            r = self.run_dispatch(["--block", "block:b1", "--mode", "swarm", "--brief", bad_brief, "--dry-run"])
            self.assertEqual(r.returncode, 2, repr(bad_brief))

        brief_file = self.base / "brief.txt"
        brief_file.write_text("Single line from file\n", encoding="utf-8")
        r_file_ok = self.run_dispatch(["--block", "block:b1", "--mode", "swarm", "--brief-file", str(brief_file), "--dry-run"])
        self.assertEqual(r_file_ok.returncode, 0, r_file_ok.stderr)
        self.assertTrue(json.loads(r_file_ok.stdout)["payload"].startswith("/swarm Single line from file"))

        for bad_content in ("Line1\nLine2\n", "Two trailing newlines\n\n", "CR line\r\n"):
            brief_file.write_text(bad_content, encoding="utf-8")
            r_file_bad = self.run_dispatch(["--block", "block:b1", "--mode", "swarm", "--brief-file", str(brief_file), "--dry-run"])
            self.assertEqual(r_file_bad.returncode, 2, repr(bad_content))

        r_stdin_ok = self.run_dispatch(
            ["--block", "block:b1", "--mode", "swarm", "--stdin", "--dry-run"],
            stdin_data="Single line from stdin\n",
        )
        self.assertEqual(r_stdin_ok.returncode, 0, r_stdin_ok.stderr)
        self.assertTrue(json.loads(r_stdin_ok.stdout)["payload"].startswith("/swarm Single line from stdin"))

        for bad_stdin in ("Line1\nLine2\n", "Line1\rLine2\n", "CR line\r\n"):
            r_stdin_bad = self.run_dispatch(
                ["--block", "block:b1", "--mode", "swarm", "--stdin", "--dry-run"],
                stdin_data=bad_stdin,
            )
            self.assertEqual(r_stdin_bad.returncode, 2, repr(bad_stdin))

    def test_dry_run_outputs_json_plan_without_calling_rex(self) -> None:
        res = self.run_dispatch([
            "--block", "block:demo1",
            "--mode", "swarm",
            "--brief", "smoke dry run",
            "--settle-sec", "2.5",
            "--verify-sec", "1.5",
            "--dry-run",
        ])
        self.assertEqual(res.returncode, 0, res.stderr)
        plan = json.loads(res.stdout)
        self.assertTrue(plan["dry_run"])
        self.assertEqual(plan["block"], "block:demo1")
        self.assertEqual(plan["mode"], "swarm")
        self.assertIn("/swarm smoke dry run", plan["payload"])
        self.assertTrue(len(plan["steps"]) >= 4)
        self.assertEqual(self.read_calls(), [])

    def test_mock_path_execution_order_and_tail_12(self) -> None:
        self.set_capture("\n".join(f"cap-line-{i}" for i in range(1, 21)) + "\n\n")
        res = self.run_dispatch([
            "--block", "block:target1",
            "--mode", "swarm",
            "--brief", "Ship feature Y",
            "--settle-sec", "0.08",
            "--verify-sec", "0.08",
        ], armed=True)
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertNotIn("WARNING:", res.stderr)

        calls = self.read_calls()
        self.assertEqual(
            [(c["bin"], c["args"][0]) for c in calls],
            [
                ("rex", "send"),
                ("rex", "send-key"),
                ("rex-watch", "status"),
                ("rex-watch", "add"),
                ("rex", "capture"),
            ],
        )
        self.assertEqual(calls[0]["args"][1:3], ["-b", "block:target1"])
        self.assertTrue(calls[0]["args"][3].startswith("/swarm Ship feature Y"))
        self.assertEqual(calls[1]["args"], ["send-key", "-b", "block:target1", "enter"])
        self.assertEqual(calls[3]["args"], ["add", "block:target1"])
        self.assertEqual(calls[4]["args"], ["capture", "-b", "block:target1"])
        self.assertGreaterEqual(calls[1]["ts"] - calls[0]["ts"], 0.06)
        self.assertGreaterEqual(calls[4]["ts"] - calls[3]["ts"], 0.06)

        out_lines = res.stdout.splitlines()
        self.assertEqual(out_lines, [f"cap-line-{i}" for i in range(9, 21)])

    def test_watch_disarmed_and_no_watch_zero_verify(self) -> None:
        self.set_capture("ok\n")
        r_disarmed = self.run_dispatch([
            "--block", "block:target2",
            "--mode", "single",
            "--reason", "fix small bug",
            "--brief", "patch one line",
            "--settle-sec", "0",
            "--verify-sec", "0.01",
        ], armed=False)
        self.assertEqual(r_disarmed.returncode, 0, r_disarmed.stderr)
        calls1 = self.read_calls()
        self.assertEqual(
            [(c["bin"], c["args"][0]) for c in calls1],
            [("rex", "send"), ("rex", "send-key"), ("rex-watch", "status"), ("rex", "capture")],
        )

        (self.ctrl_dir / "calls.jsonl").unlink()
        r_min = self.run_dispatch([
            "--block", "block:target2",
            "--mode", "single",
            "--reason", "fix small bug",
            "--brief", "patch one line",
            "--settle-sec", "0",
            "--no-watch",
            "--verify-sec", "0",
        ])
        self.assertEqual(r_min.returncode, 0, r_min.stderr)
        calls2 = self.read_calls()
        self.assertEqual([(c["bin"], c["args"][0]) for c in calls2], [("rex", "send"), ("rex", "send-key")])

    def test_stuck_input_bar_warning_detection(self) -> None:
        # 1. Payload trapped inside agy divider input box -> WARNING
        self.set_capture("\n".join([
            "Ready for instructions",
            "────────────────────────────────────────",
            "> /swarm Build module Z (verify git status --porcelain is clean before /swarm; make a wip: checkpoint commit if dirty)",
            "────────────────────────────────────────",
            "auto · Gemini",
        ]) + "\n")
        r_stuck = self.run_dispatch([
            "--block", "block:target3",
            "--mode", "swarm",
            "--brief", "Build module Z",
            "--settle-sec", "0",
            "--no-watch",
            "--verify-sec", "0.01",
        ])
        self.assertEqual(r_stuck.returncode, 0)
        self.assertIn("WARNING:", r_stuck.stderr)

        # 2. Submitted payload appears in transcript above dividers, input box is empty -> no WARNING
        self.set_capture("\n".join([
            "> /swarm Build module Z (verify git status --porcelain is clean before /swarm; make a wip: checkpoint commit if dirty)",
            "Thinking...",
            "────────────────────────────────────────",
            "> ",
            "────────────────────────────────────────",
            "working · Gemini",
        ]) + "\n")
        r_submitted = self.run_dispatch([
            "--block", "block:target3",
            "--mode", "swarm",
            "--brief", "Build module Z",
            "--settle-sec", "0",
            "--no-watch",
            "--verify-sec", "0.01",
        ])
        self.assertEqual(r_submitted.returncode, 0)
        self.assertNotIn("WARNING:", r_submitted.stderr)

        # 3. Simple non-divider prompt fallback -> WARNING
        self.set_capture("❯ /swarm Build module Z\n")
        r_simple = self.run_dispatch([
            "--block", "block:target3",
            "--mode", "swarm",
            "--brief", "Build module Z",
            "--settle-sec", "0",
            "--no-watch",
            "--verify-sec", "0.01",
        ])
        self.assertEqual(r_simple.returncode, 0)
        self.assertIn("WARNING:", r_simple.stderr)


if __name__ == "__main__":
    unittest.main(verbosity=2)
