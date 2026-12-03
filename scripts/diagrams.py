#!/usr/bin/env python3
"""Extract the Mermaid diagrams of docs/architecture-diagrams.md.

docs/architecture-diagrams.md is the single source. This script writes, from it:
  docs/diagrams/NN-<slug>.mmd   one file per diagram, for editors and mermaid-cli
  docs/diagrams/index.html      a viewer (scripts/diagrams-viewer.html + the diagrams)

Usage:
  scripts/diagrams.py           regenerate the files
  scripts/diagrams.py --check   exit 1 if the generated files are out of date
"""
import html
import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SOURCE = ROOT / "docs" / "architecture-diagrams.md"
TEMPLATE = ROOT / "scripts" / "diagrams-viewer.html"
OUT_DIR = ROOT / "docs" / "diagrams"
PLACEHOLDER = "/*__DIAGRAMS__*/[]"

HEADING = re.compile(r"^## (\d+)\. (.+)$")
FENCE = re.compile(r"^```mermaid\n(.*?)^```\n", re.S | re.M)


def slugify(text: str) -> str:
    text = re.sub(r"[`()]", "", text.lower())
    return re.sub(r"[^a-z0-9]+", "-", text).strip("-")


def inline_md(text: str) -> str:
    """Minimal Markdown to HTML: code, bold and links. Relative links are rebased on docs/."""
    out = html.escape(text, quote=False)
    out = re.sub(r"`([^`]+)`", r"<code>\1</code>", out)
    out = re.sub(r"\*\*([^*]+)\*\*", r"<strong>\1</strong>", out)

    def link(m: "re.Match[str]") -> str:
        label, href = m.group(1), m.group(2)
        if not re.match(r"^(https?:|#)", href):
            href = "../" + href
        return '<a href="{}">{}</a>'.format(html.escape(href), label)

    return re.sub(r"\[([^\]]+)\]\(([^)]+)\)", link, out)


def table(block: str) -> str:
    rows = [[c.strip() for c in line.strip().strip("|").split("|")] for line in block.split("\n")]
    head, body = rows[0], [r for r in rows[2:]]  # rows[1] is the |---| separator
    th = "".join("<th>{}</th>".format(inline_md(c)) for c in head)
    trs = "".join("<tr>{}</tr>".format("".join("<td>{}</td>".format(inline_md(c)) for c in r)) for r in body)
    return "<table><thead><tr>{}</tr></thead><tbody>{}</tbody></table>".format(th, trs)


def paragraphs(text: str) -> list:
    """Each block becomes an HTML fragment: a <table> for a Markdown table, else a <p>."""
    out = []
    for b in (b.strip() for b in re.split(r"\n\s*\n", text)):
        if not b or b == "---":
            continue
        if all(line.lstrip().startswith("|") for line in b.split("\n")):
            out.append(table(b))
        else:
            out.append("<p>{}</p>".format(inline_md(" ".join(b.split("\n")))))
    return out


def parse(md: str) -> list:
    sections = re.split(r"^(?=## \d+\. )", md, flags=re.M)[1:]
    diagrams = []
    for sec in sections:
        first, _, body = sec.partition("\n")
        m = HEADING.match(first)
        fence = FENCE.search(body)
        if not m or not fence:
            sys.exit("diagrams.py: section without a heading or a mermaid block: " + first)
        num, title = int(m.group(1)), m.group(2).strip()
        diagrams.append({
            "num": num,
            "title": title,
            "titleHtml": inline_md(title),
            "file": "{:02d}-{}.mmd".format(num, slugify(title)),
            "before": paragraphs(body[: fence.start()]),
            "after": paragraphs(body[fence.end():]),
            "source": fence.group(1),
        })
    if [d["num"] for d in diagrams] != list(range(1, len(diagrams) + 1)):
        sys.exit("diagrams.py: sections must be numbered 1..N in order")
    return diagrams


def render(diagrams: list) -> dict:
    files = {d["file"]: d["source"] for d in diagrams}
    template = TEMPLATE.read_text()
    if PLACEHOLDER not in template:
        sys.exit("diagrams.py: placeholder missing from " + str(TEMPLATE))
    # "</" is escaped so a diagram can never close the <script> element.
    data = json.dumps(diagrams, ensure_ascii=False, indent=1).replace("</", "<\\/")
    files["index.html"] = template.replace(PLACEHOLDER, data)
    return files


def main() -> int:
    check = sys.argv[1:] == ["--check"]
    if sys.argv[1:] and not check:
        print(__doc__, file=sys.stderr)
        return 2
    files = render(parse(SOURCE.read_text()))
    existing = {p.name for p in OUT_DIR.glob("*.mmd")} | {"index.html"}
    stale = sorted(existing - set(files))
    changed = sorted(n for n, c in files.items()
                     if not (OUT_DIR / n).exists() or (OUT_DIR / n).read_text() != c)
    if check:
        if changed or stale:
            print("diagrams out of date (run scripts/diagrams.py): " + ", ".join(changed + stale))
            return 1
        print("DIAGRAMS OK ({} diagrams)".format(len(files) - 1))
        return 0
    OUT_DIR.mkdir(exist_ok=True)
    for name in stale:
        (OUT_DIR / name).unlink()
    for name, content in files.items():
        (OUT_DIR / name).write_text(content)
    print("wrote {} diagrams and index.html to {}".format(len(files) - 1, OUT_DIR.relative_to(ROOT)))
    return 0


if __name__ == "__main__":
    sys.exit(main())
