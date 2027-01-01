"""Fails if a relative link in a Markdown file leads nowhere, to a file or to a heading."""

import re
import subprocess
import sys
from collections import Counter
from pathlib import Path
from urllib.parse import unquote

ROOT = Path(__file__).resolve().parents[1]
LINK = re.compile(r"(?<!!)\[[^\]]*\]\(([^)\s]+)\)|^\[[^\]]+\]:\s*(\S+)", re.M)


def text(file):
    """Without blocks of code, where a # is no heading."""
    return re.sub(r"^ *```.*?^ *```", "", file.read_text(), flags=re.S | re.M)


def anchors(file):
    """The anchors that GitHub gives the headings."""
    found, seen = [], Counter()
    for heading in re.findall(r"^#+ +(.+?) *$", text(file), re.M):
        heading = re.sub(r"\[([^\]]*)\]\([^)]*\)", r"\1", heading)
        anchor = re.sub(r"[^\w\- ]", "", heading.lower()).replace(" ", "-")
        # A heading that is there again gets a number.
        found.append(f"{anchor}-{seen[anchor]}" if seen[anchor] else anchor)
        seen[anchor] += 1
    return found


def problems(file):
    for match in LINK.finditer(re.sub(r"`[^`\n]*`", "", text(file))):
        link = match[1] or match[2]
        if re.match(r"[a-z]+:", link):
            continue
        path, _, anchor = unquote(link).partition("#")
        target = (file.parent / path).resolve() if path else file
        if not target.exists():
            yield link
        elif anchor and target.suffix == ".md" and anchor not in anchors(target):
            yield link


def main():
    command = ["git", "-C", ROOT, "ls-files", "-co", "--exclude-standard", "*.md"]
    names = subprocess.run(command, capture_output=True, text=True, check=True).stdout.splitlines()
    files = [ROOT / name for name in names if (ROOT / name).is_file()]
    broken = [f"{file.relative_to(ROOT)}: {link}" for file in files for link in problems(file)]
    print("\n".join(broken) or f"The links in {len(files)} files are fine.")
    sys.exit(bool(broken))


if __name__ == "__main__":
    main()
