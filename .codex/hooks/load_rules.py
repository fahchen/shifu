"""Gives Codex and pi the rules in docs/agents, as .claude/rules does for Claude Code.

Rules without `paths` are loaded when a session starts, the others when a command or a patch
names a file that they are for.
"""

import hashlib
import json
import re
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]


def rules():
    """Each file with rules, and the folders that it is for."""
    for file in sorted((ROOT / "docs/agents").glob("*.md")):
        _, front, text = re.match(r"(---\n(.*?)---\n)?(.*)", file.read_text(), re.S).groups()
        # shortcut: only the folder before the first wildcard counts, until a rule needs more
        folders = [glob.split("*")[0] for glob in re.findall(r'^  - "(.+)"$', front or "", re.M)]
        yield file.name, folders, text


def files(command):
    """The Elixir files that a command or a patch names, relative to the repository."""
    names = re.findall(r"[\w./-]+\.exs?\b", command)
    return [name.removeprefix(f"{ROOT}/").removeprefix("./") for name in names]


def inside(folder):
    """The folder as a command names it that runs in the project."""
    return folder.rstrip("/").split("/")[-1] + "/"


def select(event):
    if event["hook_event_name"] == "SessionStart":
        return [(name, text) for name, folders, text in rules() if not folders]
    named = files(event["tool_input"]["command"])
    return [
        (name, text)
        for name, folders, text in rules()
        if any(file.startswith((folder, inside(folder))) for file in named for folder in folders)
    ]


def main():
    event = json.load(sys.stdin)
    # A subagent has the session id of its parent, but a context of its own.
    context = f"{ROOT} {event['session_id']} {event.get('agent_id')}"
    seen = Path(tempfile.gettempdir(), "shifu-rules", hashlib.sha256(context.encode()).hexdigest())
    if event["hook_event_name"] == "SessionStart":
        seen.unlink(missing_ok=True)

    loaded = seen.read_text().split() if seen.exists() else []
    new = [(name, text) for name, text in select(event) if name not in loaded]
    if not new:
        return

    seen.parent.mkdir(exist_ok=True)
    seen.write_text(" ".join(loaded + [name for name, _ in new]))
    text = "\n".join(f"Rules from docs/agents/{name}:\n\n{text}" for name, text in new)
    output = {"hookEventName": event["hook_event_name"], "additionalContext": text}
    print(json.dumps({"hookSpecificOutput": output}))


if __name__ == "__main__":
    main()
