#!/usr/bin/env python3
"""Unit tests for rex-watch and rex-agy-status-hook autopilot integration."""

import sys

sys.dont_write_bytecode = True

import concurrent.futures
import importlib.machinery
import importlib.util
import json
import os
import stat
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
REX_WATCH = ROOT / "bin" / "rex-watch"
STATUS_HOOK = ROOT / "bin" / "rex-agy-status-hook"


def load_hook_module():
    loader = importlib.machinery.SourceFileLoader("rex_agy_status_hook", str(STATUS_HOOK))
    spec = importlib.util.spec_from_loader("rex_agy_status_hook", loader)
    mod = importlib.util.module_from_spec(spec)
    loader.exec_module(mod)
    return mod


HOOK_MOD = load_hook_module()

FAKE_REX_SCRIPT = r"""#!/usr/bin/env python3
import fcntl, json, os, sys, time
from pathlib import Path

ctrl_dir = Path(os.environ["FAKE_REX_DIR"])
args = sys.argv[1:]
if args[:3] == ["window", "ls", "--json"]:
    sys.stdout.write((ctrl_dir / "windows.json").read_text(encoding="utf-8"))
    sys.exit(0)
if args and args[0] in ("send", "send-key"):
    record = {"cmd": args[0], "args": args[1:], "ts": time.time()}
    with open(ctrl_dir / "calls.jsonl", "a+", encoding="utf-8") as f:
        fcntl.flock(f, fcntl.LOCK_EX)
        f.write(json.dumps(record) + "\n")
        fcntl.flock(f, fcntl.LOCK_UN)
    sys.exit(0)
sys.stderr.write(f"unexpected fake-rex args: {args}\n")
sys.exit(2)
"""


class RexWatchTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.base = Path(self.tmp.name)
        self.state_dir = self.base / "state"
        self.fake_dir = self.base / "fake_rex"
        self.fake_dir.mkdir(parents=True, exist_ok=True)
        self.fake_bin = self.base / "fake-rex"
        self.fake_bin.write_text(FAKE_REX_SCRIPT, encoding="utf-8")
        self.fake_bin.chmod(self.fake_bin.stat().st_mode | stat.S_IXUSR)
        self.set_windows([
            ("radar", "block:coord111"),
            ("feat:alpha", "block:watch111"),
            ("feat:beta", "block:watch222"),
            ("fix:gamma", "block:watch333"),
        ])

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def set_windows(self, specs) -> None:
        windows = []
        for idx, (label, bid) in enumerate(specs):
            windows.append({
                "window_id": f"window:{idx}",
                "label": label,
                "focused_block_id": bid,
                "layers": [{"kind": "tiled", "blocks": [{"block_id": bid, "label": "shell"}]}],
            })
        (self.fake_dir / "windows.json").write_text(
            json.dumps({"session_id": "session:1", "windows": windows}),
            encoding="utf-8",
        )

    def make_env(self, settle: str = "0", extra=None) -> dict:
        env = os.environ.copy()
        env.update({
            "REX_WATCH_STATE_DIR": str(self.state_dir),
            "REX_WATCH_REX_BIN": str(self.fake_bin),
            "REX_WATCH_SETTLE_SEC": settle,
            "REX_WATCH_BIN": str(REX_WATCH),
            "FAKE_REX_DIR": str(self.fake_dir),
            "PYTHONDONTWRITEBYTECODE": "1",
        })
        if extra:
            env.update(extra)
        return env

    def run_watch(self, args, settle: str = "0", extra=None) -> subprocess.CompletedProcess:
        return subprocess.run(
            [sys.executable, "-B", str(REX_WATCH), *args],
            env=self.make_env(settle=settle, extra=extra),
            capture_output=True,
            text=True,
            check=False,
        )

    def read_calls(self):
        p = self.fake_dir / "calls.jsonl"
        if not p.exists():
            return []
        return [json.loads(line) for line in p.read_text(encoding="utf-8").splitlines() if line.strip()]

    def read_state(self):
        p = self.state_dir / "radar-watch.json"
        return json.loads(p.read_text(encoding="utf-8")) if p.exists() else None

    def test_arm_status_add_remove_disarm_lifecycle(self) -> None:
        res0 = self.run_watch(["status"])
        self.assertEqual(res0.returncode, 0)
        self.assertEqual(json.loads(res0.stdout), {"armed": False})
        self.assertFalse((self.state_dir / "radar-watch.json").exists())

        res_arm = self.run_watch([
            "arm", "--coordinator", "block:coord111",
            "--watch", "block:coord111", "block:watch111",
            "--max-turns", "5", "--ttl", "1h", "--mode", "overnight", "--debounce", "15",
        ])
        self.assertEqual(res_arm.returncode, 0, res_arm.stderr)
        armed = json.loads(res_arm.stdout)
        self.assertEqual(armed["watch_blocks"], ["block:watch111"])
        self.assertEqual(armed["remaining_turns"], 5)
        self.assertEqual(armed["mode"], "overnight")

        res_add = self.run_watch(["add", "block:coord111", "block:watch222"])
        self.assertEqual(res_add.returncode, 0, res_add.stderr)
        self.assertEqual(json.loads(res_add.stdout)["watch_blocks"], ["block:watch111", "block:watch222"])

        res_rm = self.run_watch(["remove", "block:watch111"])
        self.assertEqual(res_rm.returncode, 0, res_rm.stderr)
        self.assertEqual(json.loads(res_rm.stdout)["watch_blocks"], ["block:watch222"])

        st = json.loads(self.run_watch(["status"]).stdout)
        self.assertTrue(st["armed"])
        self.assertGreater(st["ttl_remaining_sec"], 0)

        self.assertEqual(self.run_watch(["disarm"]).returncode, 0)
        self.assertEqual(json.loads(self.run_watch(["status"]).stdout), {"armed": False})
        self.assertEqual(self.run_watch(["disarm"]).returncode, 0)

    def test_concurrent_flock_serial_delivery_no_interleave(self) -> None:
        self.assertEqual(
            self.run_watch([
                "arm", "--coordinator", "block:coord111",
                "--watch", "block:watch111", "block:watch222", "block:watch333",
                "--max-turns", "10", "--debounce", "0",
            ]).returncode,
            0,
        )

        def fire(bid: str):
            return self.run_watch(
                ["notify", "--block", bid, "--state", "done", "--msg", f"finished {bid}"],
                settle="0.12",
            )

        with concurrent.futures.ThreadPoolExecutor(max_workers=3) as pool:
            futs = [pool.submit(fire, b) for b in ("block:watch111", "block:watch222", "block:watch333")]
            for fut in futs:
                self.assertEqual(fut.result().returncode, 0)

        calls = self.read_calls()
        self.assertEqual([c["cmd"] for c in calls], ["send", "send-key", "send", "send-key", "send", "send-key"])
        for i in range(0, 6, 2):
            send_call, key_call = calls[i], calls[i + 1]
            self.assertEqual(send_call["args"][0:2], ["-b", "block:coord111"])
            self.assertEqual(key_call["args"], ["-b", "block:coord111", "enter"])
            self.assertGreaterEqual(key_call["ts"] - send_call["ts"], 0.10)
            self.assertIn("[WATCH-EVENT]", send_call["args"][2])
        self.assertEqual(self.read_state()["remaining_turns"], 7)
        log_lines = (self.state_dir / "radar-watch.log").read_text(encoding="utf-8").splitlines()
        notify_lines = [ln for ln in log_lines if "action=notify" in ln]
        self.assertEqual(len(notify_lines), 3)

    def test_self_loop_and_unwatched_ignored(self) -> None:
        bad_arm = self.run_watch(["arm", "--coordinator", "block:coord111", "--watch", "block:coord111"])
        self.assertNotEqual(bad_arm.returncode, 0)

        self.assertEqual(
            self.run_watch(["arm", "--coordinator", "block:coord111", "--watch", "block:watch111"]).returncode,
            0,
        )
        # Even if radar-watch.json were tampered with to include coordinator, notify still blocks self-loop.
        st = self.read_state()
        st["watch_blocks"].append("block:coord111")
        (self.state_dir / "radar-watch.json").write_text(json.dumps(st), encoding="utf-8")

        self.assertEqual(self.run_watch(["notify", "--block", "block:coord111", "--state", "done"]).returncode, 0)
        self.assertEqual(self.run_watch(["notify", "--block", "block:other999", "--state", "done"]).returncode, 0)
        self.assertEqual(self.read_calls(), [])
        self.assertEqual(self.read_state()["remaining_turns"], 20)

    def test_debounce_15s_per_block(self) -> None:
        self.assertEqual(
            self.run_watch([
                "arm", "--coordinator", "block:coord111",
                "--watch", "block:watch111", "block:watch222",
                "--debounce", "15",
            ]).returncode,
            0,
        )
        self.assertEqual(self.run_watch(["notify", "--block", "block:watch111", "--state", "done", "--msg", "one"]).returncode, 0)
        self.assertEqual(self.run_watch(["notify", "--block", "block:watch111", "--state", "error", "--msg", "two"]).returncode, 0)
        self.assertEqual(self.run_watch(["notify", "--block", "block:watch222", "--state", "done", "--msg", "b2"]).returncode, 0)

        calls = self.read_calls()
        self.assertEqual(len(calls), 4)
        self.assertIn("block=block:watch111", calls[0]["args"][2])
        self.assertIn("block=block:watch222", calls[2]["args"][2])

        # Backdate watch111 last_notified past 15s and verify it delivers again
        st = self.read_state()
        st["last_notified"]["block:watch111"] = time.time() - 16.0
        (self.state_dir / "radar-watch.json").write_text(json.dumps(st), encoding="utf-8")
        self.assertEqual(self.run_watch(["notify", "--block", "block:watch111", "--state", "done", "--msg", "three"]).returncode, 0)
        self.assertEqual(len(self.read_calls()), 6)

    def test_remaining_turns_zero_auto_disarm(self) -> None:
        self.assertEqual(
            self.run_watch([
                "arm", "--coordinator", "block:coord111",
                "--watch", "block:watch111",
                "--max-turns", "2", "--debounce", "0",
            ]).returncode,
            0,
        )
        self.assertEqual(self.run_watch(["notify", "--block", "block:watch111", "--state", "done", "--msg", "first"]).returncode, 0)
        self.assertIsNotNone(self.read_state())
        self.assertEqual(self.read_state()["remaining_turns"], 1)

        self.assertEqual(self.run_watch(["notify", "--block", "block:watch111", "--state", "done", "--msg", "second"]).returncode, 0)
        self.assertIsNone(self.read_state())

        calls = self.read_calls()
        self.assertEqual(len(calls), 4)
        self.assertIn("state=done rem=1/2", calls[0]["args"][2])
        self.assertIn("state=budget_exhausted rem=0/2", calls[2]["args"][2])

        self.assertEqual(self.run_watch(["notify", "--block", "block:watch111", "--state", "done", "--msg", "third"]).returncode, 0)
        self.assertEqual(len(self.read_calls()), 4)

    def test_ttl_expired_auto_disarm(self) -> None:
        self.assertEqual(
            self.run_watch(["arm", "--coordinator", "block:coord111", "--watch", "block:watch111", "--ttl", "1h"]).returncode,
            0,
        )
        st = self.read_state()
        st["expires_at"] = time.time() - 5.0
        (self.state_dir / "radar-watch.json").write_text(json.dumps(st), encoding="utf-8")

        self.assertEqual(self.run_watch(["notify", "--block", "block:watch111", "--state", "done"]).returncode, 0)
        self.assertIsNone(self.read_state())
        self.assertEqual(self.read_calls(), [])
        log_txt = (self.state_dir / "radar-watch.log").read_text(encoding="utf-8")
        self.assertIn("reason=ttl_expired", log_txt)

    def test_coordinator_gone_auto_disarm(self) -> None:
        self.assertEqual(
            self.run_watch(["arm", "--coordinator", "block:coord111", "--watch", "block:watch111"]).returncode,
            0,
        )
        self.set_windows([("feat:alpha", "block:watch111")])

        self.assertEqual(self.run_watch(["notify", "--block", "block:watch111", "--state", "done"]).returncode, 0)
        self.assertIsNone(self.read_state())
        self.assertEqual(self.read_calls(), [])
        log_txt = (self.state_dir / "radar-watch.log").read_text(encoding="utf-8")
        self.assertIn("reason=coordinator_gone", log_txt)

    def test_single_line_sanitization_and_short_block_match(self) -> None:
        self.assertEqual(
            self.run_watch(["arm", "--coordinator", "coord111", "--watch", "watch111"]).returncode,
            0,
        )
        self.assertEqual(
            self.run_watch(["notify", "--block", "block:watch111", "--state", "error", "--msg", "line1\nline2\r\t\x07end"]).returncode,
            0,
        )
        calls = self.read_calls()
        self.assertEqual(len(calls), 2)
        sent = calls[0]["args"][2]
        self.assertNotIn("\n", sent)
        self.assertNotIn("\r", sent)
        self.assertIn("label=feat:alpha", sent)
        self.assertIn("msg=line1 line2 end", sent)

    def test_hook_event_mapping_unit(self) -> None:
        cwe = HOOK_MOD.compute_watch_event
        self.assertIsNone(cwe({"hookEventName": "PreInvocation", "invocationNum": 0}))
        self.assertIsNone(cwe({"hookEventName": "PostToolUse", "toolCall": {"name": "ask_question"}}))
        self.assertIsNone(cwe({"hookEventName": "PreToolUse", "toolCall": {"name": "run_command"}}))
        self.assertEqual(cwe({"hookEventName": "PreToolUse", "toolCall": {"name": "ask_question"}})[0], "blocked")

        self.assertIsNone(cwe({"hookEventName": "Stop", "fullyIdle": False}))
        self.assertIsNone(cwe({"hookEventName": "Stop", "fullyIdle": False, "error": "boom"}))
        self.assertIsNone(cwe({"hookEventName": "Stop", "terminationReason": "USER_CANCELED"}))

        self.assertIsNone(cwe({"hookEventName": "Stop", "fullyIdle": True}))
        self.assertIsNone(cwe({"hookEventName": "Stop", "fullyIdle": False, "terminationReason": "NO_TOOL_CALL"}))
        for ignored_reason in ("TERMINAL_CUSTOM_HOOK", "TERMINAL_STEP_TYPE", "INJECTED_RESPONSE"):
            self.assertIsNone(cwe({"hookEventName": "Stop", "fullyIdle": True, "terminationReason": ignored_reason}))
        self.assertEqual(cwe({"hookEventName": "Stop", "fullyIdle": True, "terminationReason": "NO_TOOL_CALL"}), ("done", "NO_TOOL_CALL"))
        for reason in ("ERROR", "MAX_INVOCATIONS", "MAX_FORCED_INVOCATIONS", "MAX_TOKEN_BUDGET_EXCEEDED"):
            self.assertEqual(cwe({"hookEventName": "Stop", "terminationReason": reason}), ("error", reason))
        self.assertEqual(cwe({"hookEventName": "Stop", "error": "bad\nnews"}), ("error", "bad news"))

    def test_compute_status_stop_ssot_matches_watch_event(self) -> None:
        cs = HOOK_MOD.compute_status
        cwe = HOOK_MOD.compute_watch_event
        cls = HOOK_MOD.classify_stop
        wait_msg = HOOK_MOD.WORKING_WAIT_MSG

        # USER_CANCELED -> idle in OSC 7501, ignored by rex-watch
        cancel_payload = {"hookEventName": "Stop", "terminationReason": "USER_CANCELED"}
        self.assertEqual(cls(cancel_payload), ("idle", None))
        self.assertEqual(cs(cancel_payload), ("idle", None, None))
        self.assertIsNone(cwe(cancel_payload))

        # TERMINAL_CUSTOM_HOOK (SwarmWait / exit_plan_mode) -> working in OSC 7501, None in rex-watch
        for payload in (
            {"hookEventName": "Stop", "fullyIdle": True, "terminationReason": "TERMINAL_CUSTOM_HOOK"},
            {"hookEventName": "Stop", "terminationReason": "TERMINAL_CUSTOM_HOOK"},
        ):
            self.assertEqual(cls(payload), ("working", wait_msg))
            status = cs(payload)
            self.assertEqual(status, ("working", None, wait_msg))
            self.assertNotEqual(status[0], "done")
            self.assertIsNone(cwe(payload))
        self.assertEqual(
            cs({"terminationReason": "TERMINAL_CUSTOM_HOOK"}, event_override="Stop"),
            ("working", None, wait_msg),
        )

        # fullyIdle=False -> working in OSC 7501, None in rex-watch
        for payload in (
            {"hookEventName": "Stop", "fullyIdle": False},
            {"hookEventName": "Stop", "fullyIdle": False, "terminationReason": "NO_TOOL_CALL"},
        ):
            self.assertEqual(cls(payload), ("working", wait_msg))
            self.assertEqual(cs(payload), ("working", None, wait_msg))
            self.assertIsNone(cwe(payload))

        # WATCH_ERR (4 items) and error field -> error in both, matching message
        for reason in ("ERROR", "MAX_INVOCATIONS", "MAX_FORCED_INVOCATIONS", "MAX_TOKEN_BUDGET_EXCEEDED"):
            payload = {"hookEventName": "Stop", "terminationReason": reason}
            self.assertEqual(cls(payload), ("error", reason))
            status = cs(payload)
            wev = cwe(payload)
            self.assertEqual(status, ("error", None, reason))
            self.assertEqual(wev, ("error", reason))
            self.assertEqual(status[0], wev[0])
            self.assertEqual(status[2], wev[1])

        err_payload = {"hookEventName": "Stop", "error": "bad\nnews"}
        self.assertEqual(cs(err_payload), ("error", None, "bad news"))
        self.assertEqual(cwe(err_payload), ("error", "bad news"))

        # NO_TOOL_CALL (fullyIdle not False) -> done in both
        for payload in (
            {"hookEventName": "Stop", "fullyIdle": True, "terminationReason": "NO_TOOL_CALL"},
            {"hookEventName": "Stop", "terminationReason": "NO_TOOL_CALL"},
        ):
            self.assertEqual(cls(payload), ("done", "NO_TOOL_CALL"))
            status = cs(payload)
            wev = cwe(payload)
            self.assertEqual(status, ("done", None, None))
            self.assertEqual(wev, ("done", "NO_TOOL_CALL"))
            self.assertEqual(status[0], wev[0])

        # Unlisted / unknown intermediate termination reasons -> None in both (never false done)
        for payload in (
            {"hookEventName": "Stop", "fullyIdle": True, "terminationReason": "TERMINAL_STEP_TYPE"},
            {"hookEventName": "Stop", "fullyIdle": True, "terminationReason": "INJECTED_RESPONSE"},
            {"hookEventName": "Stop", "fullyIdle": True, "terminationReason": "UNKNOWN_INTERMEDIATE"},
            {"hookEventName": "Stop", "fullyIdle": True},
        ):
            self.assertIsNone(cls(payload))
            self.assertIsNone(cs(payload))
            self.assertIsNone(cwe(payload))

    def test_hook_subprocess_nonblocking_and_filters(self) -> None:
        self.assertEqual(
            self.run_watch(["arm", "--coordinator", "block:coord111", "--watch", "block:watch111", "--debounce", "0"]).returncode,
            0,
        )
        env = self.make_env(settle="1.0", extra={"REX_BLOCK": "block:watch111", "TERM_PROGRAM": "rex"})

        # Ignored events must not spawn delivery
        for payload in (
            {"hookEventName": "Stop", "fullyIdle": False},
            {"hookEventName": "Stop", "terminationReason": "USER_CANCELED"},
            {"hookEventName": "Stop", "fullyIdle": True, "terminationReason": "TERMINAL_CUSTOM_HOOK"},
            {"hookEventName": "Stop", "fullyIdle": True, "terminationReason": "TERMINAL_STEP_TYPE"},
            {"hookEventName": "Stop", "fullyIdle": True, "terminationReason": "INJECTED_RESPONSE"},
        ):
            r = subprocess.run([sys.executable, "-B", str(STATUS_HOOK)], input=json.dumps(payload), env=env, capture_output=True, text=True, check=False)
            self.assertEqual(r.returncode, 0)
            self.assertEqual(r.stdout.strip(), "{}")
        time.sleep(0.1)
        self.assertEqual(self.read_calls(), [])

        # Valid Stop event must return well before detached child finishes settle (1.0s)
        t0 = time.monotonic()
        r_ok = subprocess.run(
            [sys.executable, "-B", str(STATUS_HOOK)],
            input=json.dumps({"hookEventName": "Stop", "fullyIdle": True, "terminationReason": "NO_TOOL_CALL"}),
            env=env,
            capture_output=True,
            text=True,
            check=False,
        )
        elapsed = time.monotonic() - t0
        self.assertEqual(r_ok.returncode, 0)
        self.assertEqual(r_ok.stdout.strip(), "{}")
        self.assertLess(elapsed, 0.75)

        deadline = time.monotonic() + 5.0
        while time.monotonic() < deadline and len(self.read_calls()) < 2:
            time.sleep(0.05)
        calls = self.read_calls()
        self.assertEqual(len(calls), 2)
        self.assertEqual(calls[0]["cmd"], "send")
        self.assertIn("state=done", calls[0]["args"][2])
        self.assertEqual(calls[1]["cmd"], "send-key")


if __name__ == "__main__":
    unittest.main(verbosity=2)
