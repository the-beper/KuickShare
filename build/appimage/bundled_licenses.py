"""Puts the license notices of what the AppImage bundles into the AppDir, inside the Arch build container (build/build-appimage.sh runs it after quick-sharun, with the AppDir as its argument).

Every file of the AppDir is traced to the Arch Linux package that installed it (pacman -Qo on the path it came from), or to a reviewed entry of KNOWN for the files quick-sharun or the build wrote. Into share/licenses/io.github.the_beper.KuickShare/bundled/ go PACKAGES.txt (each package with its version, licenses, upstream and the Arch packaging repository at that version, where its PKGBUILD and patches are, and the offer of the sources), the packages' own /usr/share/licenses/<name>/ files, the SPDX texts their licenses name, and the tools' notices (build/appimage/appimage-tools.txt). It fails on a file it cannot trace, on a license whose text it cannot find, and on a package notice that is a dangling link.
"""

import fnmatch
import os
import re
import shutil
import subprocess
import sys
from pathlib import Path

APP = "io.github.the_beper.KuickShare"
HERE = Path(__file__).resolve().parent
SPDX = Path("/usr/share/licenses/spdx")
LICENSES = Path("/usr/share/licenses")
PACMAN_DB = Path("/var/lib/pacman/local")
MIME_PACKAGES = Path("/usr/share/mime/packages")
PACKAGING = "https://gitlab.archlinux.org/archlinux/packaging/packages"
ISSUES = "https://github.com/the-beper/KuickShare/issues"

# The files no package installed at the same path, each reviewed, and who owns them. "mime" means the database update-mime-database builds from the definitions of every package in /usr/share/mime/packages.
KNOWN = [
    ("shared/bin/kuickshare", "KuickShare"),
    ("shared/bin/kuickshared", "KuickShare"),
    ("bin/00-kuickshare.hook", "KuickShare"),
    ("share/locale/*/LC_MESSAGES/kuickshare.mo", "KuickShare"),
    (f"share/licenses/{APP}/*", "KuickShare"),
    (f"share/metainfo/{APP}.metainfo.xml", "KuickShare"),
    ("share/knotifications6/kuickshare.notifyrc", "KuickShare"),
    (f"share/icons/hicolor/*/apps/{APP}*.svg", "KuickShare"),
    (f"{APP}.desktop", "KuickShare"),
    (f"{APP}.svg", "KuickShare"),
    (".DirIcon", "KuickShare"),
    ("AppRun", "tools"),  # a copy of sharun
    ("lib/sharun-preload/anylinux.so", "tools"),
    ("lib/sharun-preload/cross-libc-dlopen.so", "tools"),
    ("lib/sharun-preload/egl-fwd.so", "tools"),
    ("lib/sharun-preload/gl-fwd.so", "tools"),
    ("lib/sharun-preload/gles-fwd.so", "tools"),
    ("AppRun.sh", "tools"),
    ("AppRun.lib", "tools"),
    (".env", "tools"),
    ("lib/lib.path", "tools"),
    ("bin/qt.conf", "tools"),
    ("dash", "tools"),
    ("share/licenses/dash-COPYING", "tools"),
    ("share/mime/*", "mime"),
    ("lib/locale/*", "glibc"),  # the locale localedef compiles from glibc's sources
    ("share/glib-2.0/schemas/gschemas.compiled", "glib2"),  # compiled from the schemas of the listed packages
]

# Older packages still use Arch's names from before SPDX: the texts those names stood for (Arch's old common licenses, from memory, not checked: GPL and LGPL were the GPL v2 and LGPL v2.1 texts).
LEGACY = {"GPL": "GPL-2.0-or-later", "GPL2": "GPL-2.0-only", "GPL3": "GPL-3.0-only", "LGPL": "LGPL-2.1-or-later", "LGPL2.1": "LGPL-2.1-only", "LGPL3": "LGPL-3.0-only"}
# Licenses whose terms ask for no text with a copy.
NO_TEXT = {"0BSD", "LicenseRef-Public-Domain", "LicenseRef-PublicDomain", "Unlicense", "CC0-1.0", "MIT-0"}
# A package's license that needs no text in the bundle, with the patterns of the bundled files the reason applies to.
REVIEWED = {
    ("e2fsprogs", "MIT"): ({"lib/libcom_err.so.*"}, "only libcom_err is bundled, whose permission notice (MIT Student Information Processing Board) asks for no notice in copies"),
}
# A package's notice in /usr/share/licenses that is a link to a file the image does not extract (NoExtract usr/share/doc/*), with the patterns of the bundled files the reason applies to.
DANGLING = {
    "xz": ({"lib/liblzma.so.*"}, "only liblzma is bundled, which is 0BSD and asks for no notice"),
    "systemd": ({"share/mime/*"}, "only its MIME definitions are bundled, in the database; the missing MIT-0 text asks for no notice"),
}


def uncovered(files: set[str], patterns: set[str]) -> set[str]:
    """The files no pattern matches."""
    return {f for f in files if not any(fnmatch.fnmatchcase(f, p) for p in patterns)}


class BundleError(Exception):
    pass


def candidates(relative: str) -> list[str]:
    """The system path an AppDir file was copied from."""
    if relative.startswith("lib/qt6/translations/"):
        return ["/usr/share/qt6/translations/" + relative.removeprefix("lib/qt6/translations/")]
    if relative.startswith(("lib/", "share/")):
        return ["/usr/" + relative]
    if relative.startswith("etc/"):
        return ["/" + relative]
    if relative.startswith("bin/"):
        return ["/usr/" + relative]
    return []


def known(relative: str) -> str | None:
    for pattern, owner in KNOWN:
        if fnmatch.fnmatchcase(relative, pattern):
            return owner
    return None


def expressions(field: list[str]) -> list[str]:
    """pacman's license field as expressions that all apply: one per line, unless a line is a bare operator (a PKGBUILD that wrote license=('A' 'OR' 'B')), which makes the lines one expression."""
    return [" ".join(field)] if any(line in ("AND", "OR") for line in field) else field


def alternatives(expression: str) -> list[list[str]]:
    """The license ids one may comply with instead of each other, for one expression: the operands of an OR, each the ids it joins with AND. An exception (WITH) only adds a permission and needs no text. Parentheses are refused: no bundled package uses them, and reading them as plain operators would choose wrongly."""
    if "(" in expression or ")" in expression:
        raise BundleError(f"a license expression with parentheses, which bundled_licenses.py does not read: {expression}")
    result: list[list[str]] = [[]]
    skip = False
    for token in expression.split():
        if skip:
            skip = False
        elif token == "WITH":
            skip = True
        elif token == "OR":
            result.append([])
        elif token != "AND":
            result[-1].append(LEGACY.get(token, token))
    return [ids for ids in result if ids]


def text_of(license_id: str) -> Path | None:
    for path in (SPDX / f"{license_id}.txt", SPDX / "exceptions" / f"{license_id}.txt"):
        if path.is_file():
            return path
    return None


def packaging_url(base: str, version: str) -> str:
    # Arch tags the packaging repositories with the version, the epoch's colon written as a dash.
    return f"{PACKAGING}/{base}/-/tree/{version.replace(':', '-')}"


def read_desc(name: str, version: str) -> dict[str, list[str]]:
    fields: dict[str, list[str]] = {}
    key = None
    for line in (PACMAN_DB / f"{name}-{version}" / "desc").read_text(encoding="utf-8").splitlines():
        if re.fullmatch(r"%[A-Z]+%", line):
            key = line.strip("%")
            fields[key] = []
        elif line and key:
            fields[key].append(line)
    return fields


def parse_owners(output: str) -> dict[str, tuple[str, str]]:
    """pacman -Qo's lines as the package name and version owning each path, by the path with its links resolved (the same file can be named through a linked folder)."""
    found: dict[str, tuple[str, str]] = {}
    for line in output.splitlines():
        match = re.fullmatch(r"(.+) is owned by (\S+) (\S+)", line)
        if match:
            found[os.path.realpath(match.group(1))] = (match.group(2), match.group(3))
    return found


def owners(paths: list[str]) -> dict[str, tuple[str, str]]:
    found: dict[str, tuple[str, str]] = {}
    for start in range(0, len(paths), 500):
        # pacman's messages are parsed: keep them in English.
        result = subprocess.run(["pacman", "-Qo", *paths[start:start + 500]], capture_output=True, text=True, env={**os.environ, "LC_ALL": "C"})
        found |= parse_owners(result.stdout)
    return found


def installed(name: str) -> str:
    result = subprocess.run(["pacman", "-Q", name], capture_output=True, text=True, env={**os.environ, "LC_ALL": "C"})
    if result.returncode:
        raise BundleError(f"pacman -Q {name}: {result.stderr.strip()}")
    return result.stdout.split()[1]


def trace(appdir: Path) -> dict[str, dict[str, set[str]]]:
    """For each package the AppDir's files come from, its version and those files; "tools" and "KuickShare" hold the files traced to KNOWN."""
    sharun = os.stat(appdir / "sharun")
    files = sorted(p.relative_to(appdir).as_posix() for p in appdir.rglob("*") if p.is_file() and not p.is_symlink())
    by_package: dict[str, dict[str, set[str]]] = {}

    def add(name: str, version: str, relative: str) -> None:
        by_package.setdefault(name, {"version": {version}, "files": set()})["files"].add(relative)

    pending = []
    for relative in files:
        info = os.stat(appdir / relative)
        if (info.st_dev, info.st_ino) == (sharun.st_dev, sharun.st_ino):
            add("tools", "", relative)  # sharun, linked under the name of every binary it starts
        else:
            pending.append(relative)
    paths = {relative: [c for c in candidates(relative) if os.path.lexists(c)] for relative in pending}
    found = owners(sorted({c for cands in paths.values() for c in cands}))
    unknown = []
    for relative in pending:
        owner = next((found[os.path.realpath(c)] for c in paths[relative] if os.path.realpath(c) in found), None)
        if owner:
            add(owner[0], owner[1], relative)
            continue
        kind = known(relative)
        if kind is None:
            unknown.append(relative)
        elif kind == "mime":
            for name, version in sorted(set(owners(sorted(str(p) for p in MIME_PACKAGES.glob("*.xml"))).values())):
                add(name, version, relative)
        elif kind in ("KuickShare", "tools"):
            add(kind, "", relative)
        else:
            add(kind, installed(kind), relative)
    if unknown:
        raise BundleError("files no package installed and KNOWN does not explain: " + ", ".join(unknown[:20]) + (" ..." if len(unknown) > 20 else ""))
    return by_package


def own_notices(name: str, files: set[str]) -> tuple[Path | None, list[Path]]:
    """The package's notice folder (resolved, so packages that link it to another's share one) and its files; a dangling link fails unless DANGLING covers it."""
    own = LICENSES / name
    if not own.exists() and not own.is_symlink():
        return None, []
    folder = own.resolve()
    entries = sorted(folder.rglob("*")) if folder.is_dir() else []
    dangling = [p for p in entries if p.is_symlink() and not p.exists()]
    if dangling:
        allowed, _ = DANGLING.get(name, (set(), ""))
        if not allowed or uncovered(files, allowed):
            raise BundleError(f"{name}: its notices {', '.join(p.name for p in dangling)} are links to files the image does not have: review them and add the package to DANGLING")
    return folder, [p for p in entries if p.is_file()]


def bundle(appdir: Path) -> int:
    by_package = trace(appdir)
    out = appdir / "share/licenses" / APP / "bundled"
    if out.exists():
        shutil.rmtree(out)
    (out / "spdx").mkdir(parents=True)
    shutil.copy(HERE / "appimage-tools.txt", out / "TOOLS.txt")
    rows, missing, only_own = [], [], []
    copied: dict[Path, str] = {}
    for name in sorted(set(by_package) - {"KuickShare", "tools"}):
        version = min(by_package[name]["version"])
        files = by_package[name]["files"]
        desc = read_desc(name, version)
        folder, own_files = own_notices(name, files)
        notices = None
        if own_files:
            if folder in copied:
                notices = copied[folder]
            else:
                notices = copied[folder] = name
                for path in own_files:
                    target = out / name / path.relative_to(folder)
                    target.parent.mkdir(parents=True, exist_ok=True)
                    shutil.copyfile(path, target)
        field = expressions(desc.get("LICENSE", []))
        if not field:
            missing.append(f"{name} (no license declared)")
        for expression in field:
            for ids in alternatives(expression):
                texts = [text_of(i) for i in ids]
                lacking = [i for i, t in zip(ids, texts) if t is None and i not in NO_TEXT and not (name, i) in REVIEWED]
                for license_id in ids:
                    if (name, license_id) in REVIEWED and uncovered(files, REVIEWED[(name, license_id)][0]):
                        raise BundleError(f"{name}: REVIEWED covers {license_id} for {sorted(REVIEWED[(name, license_id)][0])}, but the AppImage also bundles {sorted(uncovered(files, REVIEWED[(name, license_id)][0]))[:5]}")
                for text in texts:
                    if text:
                        shutil.copyfile(text, out / "spdx" / text.name)
                if not lacking:
                    break
                if own_files:
                    only_own.append(f"{name} ({', '.join(lacking)})")
                    break
            else:
                missing.append(f"{name} ({expression})")
        base = desc.get("BASE", [name])[0]
        rows.append(f"{name} {version}\n  licenses: {' | '.join(field) or '(none declared)'}\n  upstream: {desc.get('URL', ['-'])[0]}\n  source: {packaging_url(base, version)}" + (f"\n  notices: {notices}/" if notices else ""))
    if missing:
        raise BundleError("no license text for: " + ", ".join(missing))
    head = [
        "Libraries, plugins and data that the KuickShare AppImage bundles, taken from Arch Linux packages when the AppImage was built. The libraries are separate files inside the AppImage (--appimage-extract) and can be replaced.",
        "",
        "Each entry has: the package and its version; licenses: as the Arch packager declared them, the lines of that field separated by | (the field does not say whether separate lines mean AND or OR, so KuickShare ships the text of each); upstream: the project's address; source: the Arch Linux packaging repository at that version, whose PKGBUILD names the upstream source and holds the patches applied (makepkg builds the package from it; https://archive.archlinux.org/ keeps the built package); notices: the folder next to this file with the package's own notices. The texts of the GPL, LGPL, MPL and Apache licenses named are in spdx/; the MIT, BSD and other notices, with their copyright lines, are in the packages' folders.",
        "",
        f"Written offer: for three years from the date of the KuickShare release this AppImage belongs to, its maintainer will give anyone who asks the complete corresponding source code of the GPL and LGPL parts listed here, at no charge beyond the cost of the medium. Ask at {ISSUES}.",
        "",
        "TOOLS.txt lists what quick-sharun adds besides the packages.",
        "",
    ]
    (out / "PACKAGES.txt").write_text("\n".join(head) + "\n" + "\n\n".join(rows) + "\n", encoding="utf-8")
    print(f"bundled_licenses: {len(rows)} packages, {len(list((out / 'spdx').iterdir()))} license texts in {out.relative_to(appdir)}")
    if only_own:
        print("bundled_licenses: covered only by the package's own notices (check when this list changes): " + "; ".join(only_own))
    return 0


def main() -> int:
    if len(sys.argv) != 2:
        print("usage: bundled_licenses.py APPDIR", file=sys.stderr)
        return 2
    try:
        return bundle(Path(sys.argv[1]))
    except (BundleError, OSError) as error:
        print(f"bundled_licenses: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
