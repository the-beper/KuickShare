"""The links and images of the Markdown documents point at files and headings that exist, and stay inside the checkout."""

import os
import re
import unittest
import urllib.parse
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
DOCUMENTS = sorted([*ROOT.glob("*.md"), *ROOT.glob("docs/*.md"), *ROOT.glob(".github/*.md")])

# https:, mailto: and the like; a path on Windows would match too, which no document of this repository has.
SCHEME = re.compile(r"^(?:[A-Za-z][A-Za-z0-9+.-]*:|//)")
INLINE_CODE = re.compile(r"(`+)(?!`)(?:(?!\n[ \t]*\n).)*?(?<!`)\1(?!`)", re.S)
MARKDOWN_TARGET = r"""\(\s*<?([^)\s>]+)>?(?:\s+(?:"[^"]*"|'[^']*'))?\s*\)"""
MARKDOWN_IMAGE = re.compile(r"!\[[^\]]*\]" + MARKDOWN_TARGET)
MARKDOWN_LINK = re.compile(r"\[[^\]]*\]" + MARKDOWN_TARGET)
# `[label]: target "title"`; a footnote (`[^1]: text`) has no target.
REFERENCE_DEFINITION = re.compile(r"^ {0,3}\[(?!\^)[^\]]+\]:[ \t]*<?([^\s>]+)>?(?:[ \t]+.*)?$", re.M)
HTML_LINK = re.compile(r"""\bhref=["']([^"']+)["']""")
HTML_IMAGE = re.compile(r"""\bsrc=["']([^"']+)["']""")
HTML_SRCSET = re.compile(r"""\bsrcset=["']([^"']+)["']""")


def strip_code_blocks(text: str) -> str:
    """The text without its fenced code blocks (the lines become empty, so the other lines keep their place)."""
    lines: list[str] = []
    fence: tuple[str, int] | None = None
    for line in text.splitlines():
        marker = re.match(r"^ {0,3}(`{3,}|~{3,})(.*)$", line)
        if fence is None:
            if marker and not (marker.group(1)[0] == "`" and "`" in marker.group(2)):
                fence = (marker.group(1)[0], len(marker.group(1)))
            else:
                lines.append(line)
                continue
        elif marker and marker.group(1)[0] == fence[0] and len(marker.group(1)) >= fence[1] and not marker.group(2).strip():
            fence = None
        lines.append("")
    return "\n".join(lines)


def prose(text: str) -> str:
    """What the reader sees as text: without code blocks, inline code and comments."""
    text = re.sub(r"<!--.*?-->", "", strip_code_blocks(text), flags=re.S)
    return INLINE_CODE.sub("", text)


def heading_text(heading: str) -> str:
    """A heading as it reads once rendered: links by their text, no HTML tags, no closing hashes."""
    heading = re.sub(r"\s+#+\s*$", "", heading)
    heading = re.sub(r"!?\[([^\]]*)\]\([^)]*\)", r"\1", heading)
    return re.sub(r"<[^>]+>", "", heading)


def slug(heading: str) -> str:
    """The anchor GitHub makes of a heading: lowercase, anything but letters, digits, hyphens, underscores and spaces dropped, spaces as hyphens."""
    return re.sub(r"[^\w\- ]", "", heading_text(heading).lower()).replace(" ", "-")


def heading_anchors(text: str) -> set[str]:
    """The anchors of the headings of a Markdown text. A heading that repeats gets -1, -2 and so on (github-slugger)."""
    occurrences: dict[str, int] = {}
    anchors: set[str] = set()
    for heading in re.findall(r"^ {0,3}#{1,6}[ \t]+(.+?)[ \t]*$", re.sub(r"<!--.*?-->", "", strip_code_blocks(text), flags=re.S), flags=re.M):
        original = slug(heading)
        anchor = original
        while anchor in occurrences:
            occurrences[original] += 1
            anchor = f"{original}-{occurrences[original]}"
        occurrences[anchor] = 0
        anchors.add(anchor)
    return anchors


def links_of(text: str) -> list[str]:
    """The targets of the links of a document, not of its images."""
    text = prose(text)
    without_images = MARKDOWN_IMAGE.sub("", text)
    return [*MARKDOWN_LINK.findall(without_images), *REFERENCE_DEFINITION.findall(text), *HTML_LINK.findall(text)]


def images_of(text: str) -> list[str]:
    text = prose(text)
    srcsets = [part.split()[0] for target in HTML_SRCSET.findall(text) for part in target.split(",") if part.strip()]
    return [*MARKDOWN_IMAGE.findall(text), *HTML_IMAGE.findall(text), *srcsets]


def local(target: str) -> bool:
    return not SCHEME.match(target)


def resolve(document: Path, target: str) -> tuple[Path, str]:
    """The file a local target names (lexically: `..` is folded, symbolic links are not followed) and its fragment."""
    path, _, fragment = target.partition("#")
    path = urllib.parse.unquote(path.partition("?")[0])
    base = ROOT if path.startswith("/") else document.parent
    return Path(os.path.normpath(base / path.lstrip("/"))) if path else document, urllib.parse.unquote(fragment)


class HeadingAnchors(unittest.TestCase):
    def test_lowercase_punctuation_dropped_spaces_as_hyphens(self) -> None:
        text = "# Making a release\n## D-Bus API\n### `kuickshared` & the shell\n#### What's new (1.0)?\n##### Snake_case name\n"
        self.assertEqual(heading_anchors(text), {"making-a-release", "d-bus-api", "kuickshared--the-shell", "whats-new-10", "snake_case-name"})

    def test_a_repeated_heading_gets_a_counter(self) -> None:
        self.assertEqual(heading_anchors("# Setup\n## Setup\n### Setup\n## Setup 1\n"), {"setup", "setup-1", "setup-2", "setup-1-1"})

    def test_a_link_in_a_heading_is_its_text_and_closing_hashes_are_no_text(self) -> None:
        self.assertEqual(heading_anchors("## See [the guide](guide.md) ##\n## <b>Bold</b> title\n"), {"see-the-guide", "bold-title"})

    def test_code_blocks_and_comments_have_no_headings(self) -> None:
        text = "# Real\n```sh\n# comment\n```\n~~~\n## Also a comment\n~~~\n<!-- ## Hidden -->\n````\n```\n# Still code\n````\n## After\n"
        self.assertEqual(heading_anchors(text), {"real", "after"})

    def test_a_hash_without_a_space_is_no_heading(self) -> None:
        self.assertEqual(heading_anchors("#nospace\n#\n# Heading\n"), {"heading"})


class LinkExtraction(unittest.TestCase):
    def test_links_images_references_and_html(self) -> None:
        text = (
            "A [link](docs/a.md#top) and [titled](b.md \"Title\") and <c href=\"d.md\">.\n"
            "![shot](img/s.png) and [![badge](img/b.svg)](https://example.com/x)\n"
            "[ref]: e.md \"Title\"\n[^1]: a footnote, not a target\n"
            "<img src=\"f.png\"> <img srcset=\"g.png 1x, h.png 2x\">\n"
        )
        self.assertEqual(links_of(text), ["docs/a.md#top", "b.md", "https://example.com/x", "e.md", "d.md"])
        self.assertEqual(images_of(text), ["img/s.png", "img/b.svg", "f.png", "g.png", "h.png"])

    def test_code_is_not_searched(self) -> None:
        text = "`[x](inline.md)` and ``[y](double.md)``\n```\n[z](block.md)\n![i](block.png)\n```\n[real](real.md)\n"
        self.assertEqual(links_of(text), ["real.md"])
        self.assertEqual(images_of(text), [])

    def test_local_targets(self) -> None:
        self.assertEqual([t for t in ("a.md", "https://x", "mailto:a@b.c", "//cdn/x", "#top", "/docs/a.md") if local(t)], ["a.md", "#top", "/docs/a.md"])


class DocumentLinks(unittest.TestCase):
    def test_the_documents_are_found(self) -> None:
        names = {path.relative_to(ROOT).as_posix() for path in DOCUMENTS}
        self.assertLessEqual({"README.md", "CONTRIBUTING.md", "docs/architecture.md", ".github/pull_request_template.md"}, names)

    def test_local_links_resolve_to_a_file_and_a_heading(self) -> None:
        broken = []
        for document in DOCUMENTS:
            for target in links_of(document.read_text(encoding="utf-8")):
                if not local(target):
                    continue
                resolved, fragment = resolve(document, target)
                if not resolved.exists():
                    broken.append(f"{document.relative_to(ROOT)} -> {target}: no such file")
                elif fragment and resolved.suffix == ".md" and fragment not in heading_anchors(resolved.read_text(encoding="utf-8")):
                    broken.append(f"{document.relative_to(ROOT)} -> {target}: no such heading")
        self.assertEqual(broken, [])

    def test_images_exist(self) -> None:
        missing = []
        for document in DOCUMENTS:
            for target in images_of(document.read_text(encoding="utf-8")):
                if local(target) and not resolve(document, target)[0].is_file():
                    missing.append(f"{document.relative_to(ROOT)} -> {target}")
        self.assertEqual(missing, [])

    def test_no_link_leaves_the_checkout(self) -> None:
        outside = []
        for document in DOCUMENTS:
            text = document.read_text(encoding="utf-8")
            for target in [*links_of(text), *images_of(text)]:
                if local(target) and not resolve(document, target)[0].is_relative_to(ROOT):
                    outside.append(f"{document.relative_to(ROOT)} -> {target}")
        self.assertEqual(outside, [])


if __name__ == "__main__":
    unittest.main()
