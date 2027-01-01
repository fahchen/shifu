"""Run with `python3 .codex/hooks/load_rules_test.py`."""

import json
import re
import subprocess
import sys
import unittest
import uuid
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]


class LoadRulesTest(unittest.TestCase):
    def setUp(self):
        self.session = str(uuid.uuid4())

    def load(self, event, command="", **fields):
        event = {
            "hook_event_name": event,
            "session_id": self.session,
            "tool_input": {"command": command},
            **fields,
        }
        script = [sys.executable, ROOT / ".codex/hooks/load_rules.py"]
        run = subprocess.run(script, input=json.dumps(event), capture_output=True, text=True, check=True)
        return re.findall(r"Rules from docs/agents/(\w+)\.md", run.stdout)

    def test_rules_without_paths_are_loaded_at_the_start(self):
        self.assertEqual(self.load("SessionStart"), ["plan"])

    def test_a_file_loads_the_rules_for_its_folder(self):
        self.assertEqual(self.load("PostToolUse", f"cat {ROOT}/packages/shifu/lib/shifu.ex"), ["implement"])
        self.assertEqual(self.load("PostToolUse", "mix test test/examples/a_test.exs:1"), ["test"])

    def test_other_commands_load_nothing(self):
        self.assertEqual(self.load("PostToolUse", "cat README.md deps/a/lib/a.ex"), [])

    def test_rules_are_loaded_once_for_each_context(self):
        self.assertEqual(self.load("PostToolUse", "cat lib/shifu.ex"), ["implement"])
        self.assertEqual(self.load("PostToolUse", "cat lib/shifu.ex"), [])
        self.assertEqual(self.load("PostToolUse", "cat lib/shifu.ex", agent_id="a"), ["implement"])

    def test_rules_are_loaded_again_after_the_context_is_compacted(self):
        self.load("PostToolUse", "cat lib/shifu.ex")
        self.load("SessionStart", source="compact")
        self.assertEqual(self.load("PostToolUse", "cat lib/shifu.ex"), ["implement"])


if __name__ == "__main__":
    unittest.main()
