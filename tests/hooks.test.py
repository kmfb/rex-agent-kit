#!/usr/bin/env python3
"""Unit tests for bin/rex-agy-status-hook (pure OSC 7501 protocol translator)."""

import base64
import importlib.machinery
import importlib.util
import json
import os
import subprocess
import sys
import unittest

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
HOOK_PATH = os.path.join(REPO_ROOT, "bin", "rex-agy-status-hook")

loader = importlib.machinery.SourceFileLoader("rex_agy_status_hook", HOOK_PATH)
spec = importlib.util.spec_from_loader(loader.name, loader)
hook = importlib.util.module_from_spec(spec)
loader.exec_module(hook)


class TestAgyStatusHook(unittest.TestCase):
    def test_pre_invocation_working_and_clears_drain(self):
        seqs = hook.compute_status_sequences(
            {
                "hookEventName": "PreInvocation",
                "invocationNum": 0,
                "lastUserInput": "Fix  bug\nin CI",
            }
        )
        self.assertEqual(
            seqs,
            [
                ("working", None, "Fix bug in CI", None),
                ("clear", None, None, "drain"),
            ],
        )
        self.assertEqual(
            hook.compute_status_sequences({"hookEventName": "PreInvocation", "invocationNum": 2}),
            [],
        )

    def test_ask_question_blocked_and_resumed(self):
        self.assertEqual(
            hook.compute_status_sequences(
                {"hookEventName": "PreToolUse", "toolCall": {"name": "ask_question"}}
            ),
            [("blocked", "question", "Waiting for user answer", None)],
        )
        self.assertEqual(
            hook.compute_status_sequences(
                {"hookEventName": "PostToolUse", "toolCall": {"name": "ask_question"}}
            ),
            [("working", None, None, None)],
        )

    def test_stop_fully_idle_done_and_clears_drain(self):
        seqs = hook.compute_status_sequences(
            {
                "hookEventName": "Stop",
                "terminationReason": "NO_TOOL_CALL",
                "fullyIdle": True,
            }
        )
        self.assertEqual(
            seqs,
            [
                ("done", None, "NO_TOOL_CALL", None),
                ("clear", None, None, "drain"),
            ],
        )

    def test_stop_not_fully_idle_emits_only_drain_child_record(self):
        seqs = hook.compute_status_sequences(
            {
                "hookEventName": "Stop",
                "terminationReason": "NO_TOOL_CALL",
                "fullyIdle": False,
            }
        )
        self.assertEqual(
            seqs,
            [("working", None, "awaiting-subagents", "drain")],
        )

    def test_stop_error_and_user_canceled(self):
        err_seqs = hook.compute_status_sequences(
            {
                "hookEventName": "Stop",
                "terminationReason": "MAX_TOKEN_BUDGET_EXCEEDED",
            }
        )
        self.assertEqual(err_seqs[0], ("error", None, "MAX_TOKEN_BUDGET_EXCEEDED", None))
        self.assertEqual(err_seqs[1], ("clear", None, None, "drain"))

        cancel_seqs = hook.compute_status_sequences(
            {"hookEventName": "Stop", "terminationReason": "USER_CANCELED"}
        )
        self.assertEqual(cancel_seqs[0], ("idle", None, None, None))
        self.assertEqual(cancel_seqs[1], ("clear", None, None, "drain"))

    def test_is_agy_proc_versioned_binary(self):
        self.assertTrue(hook.is_agy_proc("agy"))
        self.assertTrue(hook.is_agy_proc("/usr/local/bin/agy.1.5.30"))
        self.assertFalse(hook.is_agy_proc("zsh"))
        self.assertFalse(hook.is_agy_proc("python3"))

    def test_format_osc7501_with_record_id(self):
        wire = hook.format_osc7501("working", msg="awaiting-subagents", record_id="drain").decode("ascii")
        self.assertTrue(wire.startswith("\x1b]7501;state=working:app=agy:id=drain:msg="))
        self.assertTrue(wire.endswith("\x1b\\"))
        b64_msg = wire.split("msg=")[1][:-2]
        self.assertEqual(base64.b64decode(b64_msg).decode("utf-8"), "awaiting-subagents")

    def test_cli_fail_open_prints_empty_json(self):
        env = {k: v for k, v in os.environ.items() if k not in ("REX_BLOCK", "TERM_PROGRAM", "OSC7577_TOKEN")}
        res = subprocess.run(
            [sys.executable, HOOK_PATH],
            input=json.dumps({"hookEventName": "Stop", "terminationReason": "NO_TOOL_CALL"}),
            text=True,
            capture_output=True,
            env=env,
            check=False,
        )
        self.assertEqual(res.returncode, 0)
        self.assertEqual(res.stdout.strip(), "{}")


if __name__ == "__main__":
    unittest.main(verbosity=2)
