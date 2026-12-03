"""build/appimage/bundled_licenses.py reads pacman's license fields, finds where an AppDir file came from, and explains every file no package installed."""

import importlib.util
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location("bundled_licenses", ROOT / "build/appimage/bundled_licenses.py")
bundled = importlib.util.module_from_spec(spec)
spec.loader.exec_module(bundled)


class Expressions(unittest.TestCase):
    def test_lines_apply_together_unless_an_operator_stands_alone(self) -> None:
        self.assertEqual(bundled.expressions(["GPL-3.0-only", "LGPL-3.0-only"]), ["GPL-3.0-only", "LGPL-3.0-only"])
        self.assertEqual(bundled.expressions(["LGPL-2.1-only", "OR", "LGPL-3.0-only"]), ["LGPL-2.1-only OR LGPL-3.0-only"])
        self.assertEqual(bundled.expressions([]), [])

    def test_alternatives(self) -> None:
        self.assertEqual(bundled.alternatives("LGPL-2.1-only OR LGPL-3.0-only"), [["LGPL-2.1-only"], ["LGPL-3.0-only"]])
        self.assertEqual(bundled.alternatives("GPL-2.0-or-later AND 0BSD"), [["GPL-2.0-or-later", "0BSD"]])
        self.assertEqual(bundled.alternatives("GPL-3.0-or-later WITH GCC-exception-3.1"), [["GPL-3.0-or-later"]])

    def test_parentheses_are_refused(self) -> None:
        with self.assertRaises(bundled.BundleError):
            bundled.alternatives("(MIT OR Apache-2.0) AND Zlib")

    def test_arch_names_from_before_spdx(self) -> None:
        self.assertEqual(bundled.alternatives("GPL2"), [["GPL-2.0-only"]])
        self.assertEqual(bundled.alternatives("LGPL"), [["LGPL-2.1-or-later"]])

    def test_the_packaging_url_writes_the_epoch_with_a_dash(self) -> None:
        self.assertEqual(bundled.packaging_url("zlib", "1:1.4-1"), "https://gitlab.archlinux.org/archlinux/packaging/packages/zlib/-/tree/1-1.4-1")
        self.assertEqual(bundled.packaging_url("qt6-base", "6.12.0-5"), "https://gitlab.archlinux.org/archlinux/packaging/packages/qt6-base/-/tree/6.12.0-5")


class Paths(unittest.TestCase):
    def test_candidates(self) -> None:
        self.assertEqual(bundled.candidates("lib/libz.so.1"), ["/usr/lib/libz.so.1"])
        self.assertEqual(bundled.candidates("lib/qt6/plugins/x/y.so"), ["/usr/lib/qt6/plugins/x/y.so"])
        self.assertEqual(bundled.candidates("lib/qt6/translations/qt_it.qm"), ["/usr/share/qt6/translations/qt_it.qm"])
        self.assertEqual(bundled.candidates("share/X11/xkb/rules/evdev"), ["/usr/share/X11/xkb/rules/evdev"])
        self.assertEqual(bundled.candidates("etc/fonts/fonts.conf"), ["/etc/fonts/fonts.conf"])
        self.assertEqual(bundled.candidates("bin/kuickshare"), ["/usr/bin/kuickshare"])
        self.assertEqual(bundled.candidates("AppRun"), [])

    def test_known_files(self) -> None:
        self.assertEqual(bundled.known("shared/bin/kuickshared"), "KuickShare")
        self.assertEqual(bundled.known("share/locale/it/LC_MESSAGES/kuickshare.mo"), "KuickShare")
        self.assertEqual(bundled.known("lib/sharun-preload/anylinux.so"), "tools")
        self.assertEqual(bundled.known("share/mime/image/png.xml"), "mime")
        self.assertIsNone(bundled.known("lib/sharun-preload/other.so"))
        self.assertIsNone(bundled.known("lib/libsomething.so"))
        self.assertIsNone(bundled.known("share/locale/it/LC_MESSAGES/other.mo"))


class Owners(unittest.TestCase):
    def test_pacman_lines_are_keyed_by_the_resolved_path(self) -> None:
        output = "/usr/lib/libz.so.1 is owned by zlib 1:1.4-1\nerror: No package owns /x\n/usr/share/a b/c is owned by pkg 2.0-1\n"
        found = bundled.parse_owners(output)
        self.assertEqual(found["/usr/share/a b/c"], ("pkg", "2.0-1"))
        self.assertIn(("zlib", "1:1.4-1"), found.values())
        self.assertEqual(len(found), 2)

    def test_uncovered(self) -> None:
        self.assertEqual(bundled.uncovered({"lib/liblzma.so.5", "lib/other.so"}, {"lib/liblzma.so.*"}), {"lib/other.so"})
        self.assertEqual(bundled.uncovered({"lib/liblzma.so.5"}, {"lib/liblzma.so.*"}), set())


if __name__ == "__main__":
    unittest.main()
