"""REUSE.toml gives crQuickShare's license to the files that THIRD_PARTY.md says hold code ported from crQuickShare, and no file outside REUSE.toml carries a tag that reuse would read."""

import re
import subprocess
import tomllib
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
LIBRARY = "third_party/rqs_lib/"
SECTION = "### Changes to `rqs_lib`"
CRQUICKSHARE = "GPL-3.0-only AND BSD-3-Clause"
# What reuse reads as a tag in any file; written here so that this file does not match it.
TAG = re.compile("SPDX" + r"-(?:License-Identifier|FileCopyrightText)[ \t]*:")


def change_rows(third_party: str) -> list[list[str]]:
    """The cells of the table rows of the "Changes to rqs_lib" section, header and separator included."""
    section = third_party[third_party.index(SECTION) + len(SECTION):]
    section = re.split(r"^#", section, maxsplit=1, flags=re.M)[0]
    # A cell may hold an escaped pipe (`O_DIRECTORY\|O_NOFOLLOW`).
    return [[cell.strip() for cell in re.split(r"(?<!\\)\|", line.strip())[1:-1]] for line in section.splitlines() if line.startswith("|")]


def ported_files(third_party: str) -> set[str]:
    """The `src/` paths, prefixed with third_party/rqs_lib/, of the change rows whose first cell names crQuickShare."""
    files = set()
    for cells in change_rows(third_party):
        if "crQuickShare" in cells[0]:
            files |= {LIBRARY + path for path in re.findall(r"`(src/[^`]+)`", cells[1])}
    return files


def paths(annotation: dict) -> list[str]:
    path = annotation["path"]
    return [path] if isinstance(path, str) else path


def matches(pattern: str, path: str) -> bool:
    """The forms REUSE.toml uses: "**", "dir/**" and an exact path."""
    if pattern == "**":
        return True
    if pattern.endswith("/**"):
        return path.startswith(pattern[:-2])
    return pattern == path


def license_of(reuse: dict, path: str) -> str | None:
    """The license expression of the last annotation that matches the path, as reuse picks it."""
    found = None
    for annotation in reuse["annotations"]:
        if any(matches(pattern, path) for pattern in paths(annotation)):
            found = annotation["SPDX-License-Identifier"]
    return found


class Reuse(unittest.TestCase):
    def setUp(self) -> None:
        self.reuse = tomllib.loads((ROOT / "REUSE.toml").read_text(encoding="utf-8"))
        self.third_party = (ROOT / "THIRD_PARTY.md").read_text(encoding="utf-8")

    def test_every_pattern_is_a_form_the_test_understands(self) -> None:
        for annotation in self.reuse["annotations"]:
            for pattern in paths(annotation):
                self.assertTrue(pattern == "**" or "*" not in pattern.removesuffix("/**"), pattern)

    def test_every_change_row_has_two_cells(self) -> None:
        rows = change_rows(self.third_party)
        self.assertGreater(len(rows), 20, "the section is no longer found")
        self.assertEqual([cells for cells in rows if len(cells) != 2], [])

    def test_the_ported_files_have_crquickshares_license(self) -> None:
        ported = ported_files(self.third_party)
        self.assertGreater(len(ported), 10, "the crQuickShare rows are no longer found")
        self.assertEqual(sorted(path for path in ported if not (ROOT / path).is_file()), [], "a crQuickShare row names a file that does not exist")
        without = {path: license_of(self.reuse, path) for path in ported if "BSD-3-Clause" not in re.findall(r"[\w.+-]+", license_of(self.reuse, path) or "")}
        self.assertEqual(without, {})

    def test_only_ported_files_have_crquickshares_license(self) -> None:
        listed = {path for annotation in self.reuse["annotations"] if annotation["SPDX-License-Identifier"] == CRQUICKSHARE for path in paths(annotation)}
        self.assertEqual(sorted(listed - ported_files(self.third_party)), [])

    def test_no_tracked_file_carries_a_tag(self) -> None:
        """A docs-only pull request skips the gates job, so a tag typed into a Markdown file would fail only on main."""
        tracked = subprocess.run(["git", "ls-files", "-z"], cwd=ROOT, check=True, capture_output=True).stdout.decode().split("\0")
        tagged = []
        for name in tracked:
            # reuse does not read a LICENSE* file, and this one holds the crates' license texts copied verbatim, so a tag in one of them must not fail the test.
            if not name or name in ("REUSE.toml", "third_party/LICENSE-crates.txt") or name.startswith("LICENSES/"):
                continue
            try:
                text = (ROOT / name).read_text(encoding="utf-8")
            except (UnicodeDecodeError, FileNotFoundError, IsADirectoryError):
                continue
            if TAG.search(text):
                tagged.append(name)
        self.assertGreater(len(tracked), 100)
        self.assertEqual(tagged, [])

    def test_the_parsers(self) -> None:
        table = (
            "## Origin\n\n| A | B | C |\n| --- | --- | --- |\n| crQuickShare | `src/x.rs` | y |\n\n"
            f"{SECTION}\n\n| Change | Files |\n| --- | --- |\n"
            "| After crQuickShare `X`, `a\\|b` | `src/a.rs`, `src/b/` (new), `Cargo.toml` |\n"
            "| Ours | `src/c.rs` |\n\n## Next\n\n| crQuickShare | `src/d.rs` |\n"
        )
        self.assertEqual(ported_files(table), {LIBRARY + "src/a.rs", LIBRARY + "src/b/"})
        reuse = {"annotations": [{"path": "**", "SPDX-License-Identifier": "MIT"}, {"path": ["x/**"], "SPDX-License-Identifier": "A"}, {"path": "x/y", "SPDX-License-Identifier": "B"}]}
        self.assertEqual(license_of(reuse, "z"), "MIT")
        self.assertEqual(license_of(reuse, "x/z"), "A")
        self.assertEqual(license_of(reuse, "x/y"), "B")
        self.assertTrue(TAG.search("# " + "SPDX" + "-License-Identifier: MIT"))


if __name__ == "__main__":
    unittest.main()
