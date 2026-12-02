"""build/license-files.txt names files that exist, under file names that do not clash, since every package installs them by name into one folder."""

import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
LIST = ROOT / "build/license-files.txt"


def entries(text: str) -> list[str]:
    return [line.strip() for line in text.splitlines() if line.strip() and not line.startswith("#")]


class LicenseFiles(unittest.TestCase):
    def test_the_list_names_existing_files_with_distinct_names(self) -> None:
        paths = entries(LIST.read_text(encoding="utf-8"))
        self.assertGreaterEqual(len(paths), 4, "the list lost its entries")
        self.assertEqual([p for p in paths if not (ROOT / p).is_file()], [], "a listed file does not exist")
        names = [Path(p).name for p in paths]
        self.assertEqual(sorted(n for n in set(names) if names.count(n) > 1), [], "two listed files share a name")
        self.assertEqual([p for p in paths if " " in p], [], "a listed path contains white space, which the shell readers split on")

    def test_the_parser(self) -> None:
        self.assertEqual(entries("# a comment\nA\n\n  \nb/C.txt\n"), ["A", "b/C.txt"])


if __name__ == "__main__":
    unittest.main()
