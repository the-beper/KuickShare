"""Shrinks the ICU data library the AppImage bundles, inside the Arch build container (build/build-appimage.sh runs it on the AppDir's libicudata.so.NN.N, with po/LINGUAS).

Only libQt6Core links ICU, and Qt uses it for collation, locale-specific case mapping, time-zone names and legacy text codecs. The library holds the locale data of every language (about 33 MB; about 4.5 MB after this). This keeps the base locale data, every collation (file names sort by the user's language in the KDE file dialog), and the locale and time-zone names of the languages KuickShare is translated to. Everything else goes: the legacy codecs (the only change Qt shows for the locales tried), the names of currencies, units, languages and regions, transliteration, spell-out rules and break dictionaries. A locale without its data falls back to the root locale.

ICU's own tools do the work: icupkg removes the items (it refuses a package where a kept item lacks one it depends on), and the result is linked back into a library under the same data symbol and soname. The script fails if an item it means to keep is missing from ICU's list (a later ICU may rename one). icuinfo then checks that the system's ICU libraries, which are the bundled ones, load the new data; it reads none of the items.
"""

import os
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

BASE = ("res_index", "pool", "root")
ALWAYS = {"metaZones.res", "timezoneTypes.res", "zoneinfo64.res", "cnvalias.icu"}
REQUIRED = ALWAYS | {f"{tree}{stem}.res" for tree in ("", "zone/") for stem in BASE} | {"coll/root.res", "coll/ucadata.icu"}


class ShrinkError(Exception):
    pass


def languages(linguas: str) -> set[str]:
    """The languages of po/LINGUAS (separated by any white space, # starts a comment), without their region (pt_BR keeps pt and every pt_*)."""
    return {word.split("_")[0] for line in linguas.splitlines() for word in line.split("#")[0].split()}


def keep(item: str, langs: set[str]) -> bool:
    """Whether a data item (as icupkg -l lists it) stays."""
    if item in ALWAYS or item.endswith(".nrm") or item.startswith("coll/"):
        return True
    tree, _, name = item.rpartition("/")
    if tree not in ("", "zone") or not name.endswith(".res"):
        return False
    stem = name.removesuffix(".res")
    return stem in BASE or stem.split("_")[0] in langs


def run(*args: str, env: dict[str, str] | None = None) -> str:
    result = subprocess.run(args, capture_output=True, text=True, env=env)
    if result.returncode != 0:
        raise ShrinkError(f"{' '.join(args)} failed: {(result.stderr or result.stdout).strip()}")
    return result.stdout


def data_blob(lib: Path) -> tuple[str, bytes]:
    """The exported data symbol of the library and its bytes."""
    symbol = None
    for line in run("readelf", "--dyn-syms", "-W", str(lib)).splitlines():
        fields = line.split()
        if len(fields) == 8 and re.fullmatch(r"icudt\d+_dat", fields[7]):
            symbol, address, size, section = fields[7], int(fields[1], 16), int(fields[2], 0), int(fields[6])
    if symbol is None:
        raise ShrinkError(f"{lib}: no icudtNN_dat symbol")
    for line in run("readelf", "-S", "-W", str(lib)).splitlines():
        index, _, rest = line.partition("]")
        if index.strip(" [").isdigit() and int(index.strip(" [")) == section:
            fields = rest.split()
            start = address - int(fields[2], 16) + int(fields[3], 16)
            with lib.open("rb") as f:
                f.seek(start)
                blob = f.read(size)
            if len(blob) != size:
                raise ShrinkError(f"{lib}: {symbol} runs past the end of the file")
            return symbol, blob
    raise ShrinkError(f"{lib}: section {section} of {symbol} not found")


def shrink(lib: Path, langs: set[str]) -> tuple[int, int]:
    """Replaces lib with a library holding the kept items; returns the item counts before and after."""
    soname = re.search(r"\(SONAME\).*\[(.*)\]", run("readelf", "-d", str(lib)))
    if soname is None:
        raise ShrinkError(f"{lib}: no SONAME")
    symbol, blob = data_blob(lib)
    package = symbol.removesuffix("_dat") + "l"  # icupkg names the package after the file: version, then l for little-endian
    with tempfile.TemporaryDirectory() as tmp:
        work = Path(tmp)
        for d in ("full", "small", "ld"):
            (work / d).mkdir()
        full, small = work / "full" / f"{package}.dat", work / "small" / f"{package}.dat"
        full.write_bytes(blob)
        items = run("icupkg", "-l", str(full)).split()
        missing = REQUIRED - set(items)
        if missing:
            raise ShrinkError(f"the ICU data has no {', '.join(sorted(missing))}: check the items keep() names against this ICU")
        removed = [item for item in items if not keep(item, langs)]
        (work / "remove.txt").write_text("\n".join(removed) + "\n")  # icupkg reads a list only from a .txt file
        run("icupkg", "-r", str(work / "remove.txt"), str(full), str(small))
        (work / "data.s").write_text(
            f'.section .rodata\n.balign 16\n.globl {symbol}\n.type {symbol}, @object\n{symbol}:\n.incbin "{small}"\n.size {symbol}, . - {symbol}\n'
            '.section .note.GNU-stack, "", @progbits\n'
        )
        built = work / "ld" / soname.group(1)
        run("cc", "-shared", "-nostdlib", f"-Wl,-soname,{soname.group(1)}", "-o", str(built), str(work / "data.s"))
        info = subprocess.run(["icuinfo"], capture_output=True, text=True, env={**os.environ, "LD_LIBRARY_PATH": str(work / "ld")})
        if "ICU Initialization returned: U_ZERO_ERROR" not in info.stdout + info.stderr:
            raise ShrinkError(f"ICU does not load the shrunk data: {(info.stdout + info.stderr).strip()}")
        shutil.copyfile(built, lib)
    return len(items), len(items) - len(removed)


def main() -> int:
    if len(sys.argv) != 3:
        print("usage: shrink_icu_data.py LIBICUDATA LINGUAS", file=sys.stderr)
        return 2
    lib = Path(sys.argv[1])
    try:
        before, after = shrink(lib, languages(Path(sys.argv[2]).read_text()))
    except (ShrinkError, OSError) as error:
        print(f"shrink_icu_data: {error}", file=sys.stderr)
        return 1
    print(f"shrink_icu_data: {lib.name} keeps {after} of {before} items, {lib.stat().st_size} bytes")
    return 0


if __name__ == "__main__":
    sys.exit(main())
