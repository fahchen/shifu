"""Prints the lines that no test has run, from the HTML that `mix test --cover` writes to cover/."""

import html
import pathlib
import re

for file in sorted(pathlib.Path("cover").glob("*.html")):
    for row in re.findall(r'<tr class="miss">(.*?)</tr>', file.read_text(), re.S):
        cells = [html.unescape(re.sub("<[^>]+>", "", cell)) for cell in re.findall(r"<td[^>]*>(.*?)</td>", row, re.S)]
        print(f"{file.stem}:{cells[0].strip()}: {cells[-1].strip()}")
