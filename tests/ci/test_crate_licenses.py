"""build/crate_licenses.py picks the license to ship for each crate and finds the crate's files for it."""

import importlib.util
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location("crate_licenses", ROOT / "build/crate_licenses.py")
crate_licenses = importlib.util.module_from_spec(spec)
spec.loader.exec_module(crate_licenses)
choose = crate_licenses.choose

MIT = "Copyright (c) 2020 Someone\n\nPermission is hereby granted, free of charge, to any person\n"
ISC = "Copyright 2015 Someone\n\nPermission to use, copy, modify, and/or distribute this software\n"
APACHE = "Apache License\nVersion 2.0\n"


class Choose(unittest.TestCase):
    def test_an_or_takes_the_cheapest(self) -> None:
        self.assertEqual(choose("MIT OR Apache-2.0"), {"Apache-2.0"})
        self.assertEqual(choose("Apache-2.0 OR MIT"), {"Apache-2.0"})
        self.assertEqual(choose("Unlicense OR MIT"), {"Unlicense"})
        self.assertEqual(choose("CC0-1.0 OR MIT-0 OR Apache-2.0"), {"CC0-1.0"})

    def test_mit_wins_over_bsd(self) -> None:
        self.assertEqual(choose("MIT OR BSD-3-Clause"), {"MIT"})
        self.assertEqual(choose("BSD-3-Clause OR MIT"), {"MIT"})
        self.assertEqual(choose("MPL-2.0 OR MIT"), {"MIT"})

    def test_an_and_takes_both(self) -> None:
        self.assertEqual(choose("Apache-2.0 AND ISC"), {"Apache-2.0", "ISC"})
        self.assertEqual(choose("(MIT OR Apache-2.0) AND Unicode-3.0"), {"Apache-2.0", "Unicode-3.0"})

    def test_old_slashes_and_exceptions(self) -> None:
        self.assertEqual(choose("MIT/Apache-2.0"), {"Apache-2.0"})
        self.assertEqual(choose("Apache-2.0 / MIT"), {"Apache-2.0"})
        self.assertEqual(choose("Apache-2.0 WITH LLVM-exception OR Apache-2.0 OR MIT"), {"Apache-2.0"})

    def test_an_unknown_license_is_passed_over_or_fails(self) -> None:
        self.assertEqual(choose("MIT OR Apache-2.0 OR LGPL-2.1-or-later"), {"Apache-2.0"})
        for expression in ("GPL-2.0-only", "LGPL-2.1-or-later OR GPL-2.0-only", "MIT AND Zlib"):
            with self.subTest(expression=expression), self.assertRaises(crate_licenses.LicenseError):
                choose(expression)

    def test_broken_expressions_fail(self) -> None:
        for expression in ("", "MIT OR", "(MIT", "MIT Apache-2.0", "AND MIT"):
            with self.subTest(expression=expression), self.assertRaises(crate_licenses.LicenseError):
                choose(expression)


class Files(unittest.TestCase):
    def crate(self, files: dict[str, str]) -> Path:
        directory = Path(self.enterContext(tempfile.TemporaryDirectory()))
        for name, text in files.items():
            (directory / name).parent.mkdir(parents=True, exist_ok=True)
            (directory / name).write_text(text)
        (directory / "Cargo.toml").write_text("")
        return directory

    def names(self, name: str, directory: Path, licenses: set[str]) -> list[str]:
        return [p.relative_to(directory).as_posix() for p in crate_licenses.license_files(name, directory, licenses)]

    def test_the_file_named_for_the_license_wins(self) -> None:
        directory = self.crate({"LICENSE-APACHE": APACHE, "LICENSE-MIT": MIT})
        self.assertEqual(self.names("a", directory, {"MIT"}), ["LICENSE-MIT"])

    def test_a_generic_file_otherwise(self) -> None:
        self.assertEqual(self.names("a", self.crate({"LICENSE.txt": ISC}), {"ISC"}), ["LICENSE.txt"])

    def test_notice_files_always_and_nothing_for_apache(self) -> None:
        self.assertEqual(self.names("a", self.crate({"LICENSE-APACHE": APACHE, "NOTICE": "Notice\n"}), {"Apache-2.0"}), ["NOTICE"])
        self.assertEqual(self.names("a", self.crate({"LICENSE-APACHE": APACHE}), {"Apache-2.0"}), [])

    def test_a_missing_text_fails(self) -> None:
        with self.assertRaises(crate_licenses.LicenseError):
            crate_licenses.license_files("a", self.crate({"LICENSE-APACHE": APACHE}), {"MIT"})

    def test_a_pointer_file_fails_and_clarify_names_the_real_one(self) -> None:
        directory = self.crate({"LICENSE": "See LICENSE-other-bits for the text.\n", "LICENSE-other-bits": ISC})
        with self.assertRaises(crate_licenses.LicenseError):
            crate_licenses.license_files("pointer", directory, {"ISC"})
        with mock.patch.dict(crate_licenses.CLARIFY, {("pointer", "ISC"): ["LICENSE-other-bits"]}):
            self.assertEqual(self.names("pointer", directory, {"ISC"}), ["LICENSE-other-bits"])

    def test_a_clarified_file_that_is_gone_fails_with_the_crate_name(self) -> None:
        with mock.patch.dict(crate_licenses.CLARIFY, {("pointer", "ISC"): ["LICENSE-other-bits"]}):
            with self.assertRaisesRegex(crate_licenses.LicenseError, "^pointer: CLARIFY names LICENSE-other-bits"):
                crate_licenses.license_files("pointer", self.crate({"LICENSE": ISC}), {"ISC"})

    def test_a_phrase_wrapped_over_two_lines_is_found(self) -> None:
        directory = self.crate({"LICENSE-MIT": "Copyright (c) 2020 Someone\n\nPermission is hereby\n  granted, free of charge\n"})
        self.assertEqual(self.names("a", directory, {"MIT"}), ["LICENSE-MIT"])

    def test_nested_files_need_a_review(self) -> None:
        directory = self.crate({"LICENSE-MIT": MIT, "vendor/lib/COPYING": "vendored\n", "tests/data/LICENSE": "fixture\n"})
        with self.assertRaises(crate_licenses.LicenseError):
            crate_licenses.license_files("nest", directory, {"MIT"})
        with mock.patch.dict(crate_licenses.NESTED, {("nest", "vendor/lib/COPYING"): "copy"}):
            self.assertEqual(self.names("nest", directory, {"MIT"}), ["LICENSE-MIT", "vendor/lib/COPYING"])
        with mock.patch.dict(crate_licenses.NESTED, {("nest", "vendor/lib/COPYING"): "ignore"}):
            self.assertEqual(self.names("nest", directory, {"MIT"}), ["LICENSE-MIT"])

    def package(self, name: str, version: str, license_expression: str, directory: Path, repository: str | None = None) -> dict:
        return {"name": name, "version": version, "license": license_expression, "manifest_path": str(directory / "Cargo.toml"), "repository": repository}

    def test_render_lists_every_crate_and_copies_only_what_is_needed(self) -> None:
        mit = self.crate({"LICENSE-MIT": MIT, "LICENSE-APACHE": APACHE})
        dual = self.crate({"LICENSE-APACHE": APACHE, "LICENSE-MIT": MIT})
        packages = {
            "zeta": [self.package("zeta", "1.0.0", "MIT", mit, "https://example.org/zeta")],
            "alpha": [self.package("alpha", "2.0.0", "MIT OR Apache-2.0", dual)],
        }
        text = crate_licenses.render(packages)
        self.assertIn("alpha: Apache-2.0\nzeta: MIT (text below)\n", text)
        self.assertIn("zeta (MIT), https://example.org/zeta\n--- LICENSE-MIT ---\nCopyright (c) 2020 Someone", text)
        self.assertNotIn("Apache License", text)

    def test_versions_of_one_name_are_merged_and_kept_once(self) -> None:
        old = self.crate({"LICENSE-MIT": MIT})
        new = self.crate({"LICENSE-MIT": MIT.replace("2020", "2025")})
        same = self.crate({"LICENSE-MIT": MIT})
        packages = {"zbus": [self.package("zbus", "5.0.0", "MIT", old), self.package("zbus", "6.0.0", "MIT", new), self.package("zbus", "6.1.0", "MIT", same)]}
        text = crate_licenses.render(packages)
        self.assertEqual(text.count("--- LICENSE-MIT"), 2)
        self.assertLess(text.index("2020"), text.index("2025"))

    def test_an_error_names_the_crate(self) -> None:
        packages = {"broken": [self.package("broken", "0.1.0", "", self.crate({}))]}
        with self.assertRaisesRegex(crate_licenses.LicenseError, "^broken 0.1.0: "):
            crate_licenses.render(packages)

    def test_normalize(self) -> None:
        self.assertEqual(crate_licenses.normalize("\r\n\nA  \r\nB\t\n\n\n"), "A\nB")

    def test_proc_macros_are_recognised(self) -> None:
        self.assertTrue(crate_licenses.is_proc_macro({"targets": [{"kind": ["proc-macro"]}, {"kind": ["test"]}]}))
        self.assertFalse(crate_licenses.is_proc_macro({"targets": [{"kind": ["lib"]}]}))


if __name__ == "__main__":
    unittest.main()
