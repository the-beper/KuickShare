"""The cppcheck gate of build/check.sh fails on any finding, and the ids it switches off are the ones CONTRIBUTING.md explains."""

import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
TABLE_HEADER = "| Id | Where | Why it is off |"


def cppcheck_runs(script: str) -> list[str]:
    """The cppcheck command lines of a shell script, with their continuation lines joined."""
    joined = script.replace("\\\n", " ")
    return [line.strip() for line in joined.splitlines() if line.strip().startswith("cppcheck ")]


def switched_off(run: str) -> set[tuple[str, str]]:
    """The (id, where) pairs a cppcheck command line suppresses; where is "everywhere" or the scope of the pattern."""
    pairs = set()
    for name, scope in re.findall(r"--suppress=(\w+)(?::([^'\s]+))?", run):
        pairs.add((name, scope.removesuffix("*") if scope else "everywhere"))
    return pairs


def documented(guide: str) -> set[tuple[str, str]]:
    """The (id, where) pairs of the CONTRIBUTING table; a row may list several ids."""
    table = guide[guide.index(TABLE_HEADER):].split("\n\n", 1)[0].splitlines()[2:]
    pairs = set()
    for row in table:
        ids, where = row.split("|")[1:3]
        pairs |= {(name, where.strip().strip("`")) for name in re.findall(r"`(\w+)`", ids)}
    return pairs


class CppcheckGate(unittest.TestCase):
    def test_one_run_fails_on_any_finding(self) -> None:
        runs = cppcheck_runs((ROOT / "build/check.sh").read_text(encoding="utf-8"))
        self.assertEqual(len(runs), 1, runs)
        for flag in ("--enable=style", "--error-exitcode=1", "--inline-suppr"):
            self.assertIn(flag, runs[0])

    def test_the_switched_off_ids_are_documented(self) -> None:
        run = cppcheck_runs((ROOT / "build/check.sh").read_text(encoding="utf-8"))[0]
        guide = (ROOT / "CONTRIBUTING.md").read_text(encoding="utf-8")
        self.assertTrue(switched_off(run), "the parser no longer finds the --suppress flags")
        self.assertEqual(switched_off(run), documented(guide))

    def test_the_parsers(self) -> None:
        run = "cppcheck -q --suppress=a --suppress=b '--suppress=c:tests/*' src"
        self.assertEqual(switched_off(run), {("a", "everywhere"), ("b", "everywhere"), ("c", "tests/")})
        guide = f"x\n\n{TABLE_HEADER}\n|---|---|---|\n| `a`, `b` | everywhere | why |\n| `c` | `tests/` | why |\n\nafter | `d` | x |\n"
        self.assertEqual(documented(guide), {("a", "everywhere"), ("b", "everywhere"), ("c", "tests/")})


if __name__ == "__main__":
    unittest.main()
