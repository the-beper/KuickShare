"""build/appimage/shrink_icu_data.py keeps every collation and the locale and time-zone names of KuickShare's languages, and drops the rest."""

import importlib.util
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location("shrink_icu_data", ROOT / "build/appimage/shrink_icu_data.py")
shrink = importlib.util.module_from_spec(spec)
spec.loader.exec_module(shrink)

LANGS = {"en", "it", "pt"}


class Languages(unittest.TestCase):
    def test_regions_comments_and_blank_lines(self) -> None:
        self.assertEqual(shrink.languages("en\nit\n\n# comment\npt_BR\n"), {"en", "it", "pt"})

    def test_one_line_as_the_shell_reads_it(self) -> None:
        self.assertEqual(shrink.languages("en it  nl\ttr # four\n"), {"en", "it", "nl", "tr"})

    def test_the_repository_list_has_every_catalog(self) -> None:
        langs = shrink.languages((ROOT / "po/LINGUAS").read_text())
        catalogs = {po.stem.split("_")[0] for po in (ROOT / "po").glob("*.po")}
        self.assertTrue(catalogs)
        self.assertEqual(catalogs - langs, set())


class Required(unittest.TestCase):
    def test_every_required_item_is_kept(self) -> None:
        for item in shrink.REQUIRED:
            self.assertTrue(shrink.keep(item, set()), item)


class Keep(unittest.TestCase):
    def test_base_of_each_tree(self) -> None:
        for item in ("root.res", "pool.res", "res_index.res", "zone/root.res", "zone/pool.res", "zone/res_index.res"):
            self.assertTrue(shrink.keep(item, LANGS), item)

    def test_every_collation(self) -> None:
        for item in ("coll/root.res", "coll/sv.res", "coll/zh_Hant.res", "coll/ucadata.icu"):
            self.assertTrue(shrink.keep(item, LANGS), item)

    def test_locale_and_zone_names_of_our_languages_only(self) -> None:
        for item in ("it.res", "it_CH.res", "en_001.res", "pt_BR.res", "zone/it.res", "zone/en_GB.res"):
            self.assertTrue(shrink.keep(item, LANGS), item)
        for item in ("de.res", "sv_SE.res", "zone/de.res", "ita.res"):
            self.assertFalse(shrink.keep(item, LANGS), item)

    def test_time_zones_codec_aliases_and_normalization(self) -> None:
        for item in ("zoneinfo64.res", "metaZones.res", "timezoneTypes.res", "cnvalias.icu", "nfkc.nrm", "uts46.nrm"):
            self.assertTrue(shrink.keep(item, LANGS), item)

    def test_everything_else_goes(self) -> None:
        for item in ("ibm-1047_P100-1995.cnv", "curr/it.res", "unit/it.res", "lang/it.res", "region/it.res", "translit/root.res", "rbnf/it.res", "brkitr/it.res", "brkitr/cjdict.dict", "unames.icu", "rfc3491.spp"):
            self.assertFalse(shrink.keep(item, LANGS), item)


if __name__ == "__main__":
    unittest.main()
