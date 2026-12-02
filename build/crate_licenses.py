"""Writes third_party/LICENSE-crates.txt, the license notices of the Rust crates linked into kuickshared on Linux.

Run it in the build image after a change to Cargo.lock, with the crate sources fetched: build/build-env.sh sh -c 'cargo fetch --locked && python3 build/crate_licenses.py'. With --check it writes nothing and fails when the file is not what it would write (build/check.sh runs it that way).

Where a crate offers a choice of licenses, the one with the least to ship is taken: no notice at all (FREE), then Apache-2.0 (one shared text, shipped as Apache-2.0.txt), then the licenses whose text each crate carries in its own files (OWN, copied here). Proc-macro crates and what only they depend on run in the compiler and are not linked, so they are left out, as are path dependencies (rqs_lib has its own notices). A license file in a subfolder of a crate, or a crate whose own file for a license is not the obvious one, needs a reviewed entry in NESTED or CLARIFY: the script fails until it has one.
"""

import argparse
import difflib
import json
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
OUTPUT = ROOT / "third_party/LICENSE-crates.txt"
TARGETS = ("x86_64-unknown-linux-gnu", "aarch64-unknown-linux-gnu")
ROOT_PACKAGE = "kuickshare-core"

# The terms of these licenses bind source copies only, or nothing.
FREE = {"Unlicense", "CC0-1.0", "MIT-0", "0BSD", "BSD-1-Clause"}
SHARED = {"Apache-2.0"}
# The licenses whose text goes into the file from the crate's own files: the token finds the file by name, the phrase checks that the file holds that license and is not a pointer to another file.
OWN = {
    "MIT": ("MIT", "permission is hereby granted"),
    "ISC": ("ISC", "permission to use, copy, modify"),
    "BSD-2-Clause": ("BSD", "redistribution and use"),
    "BSD-3-Clause": ("BSD", "redistribution and use"),
    "Unicode-3.0": ("UNICODE", "unicode"),
    "MPL-2.0": ("MPL", "mozilla public license"),
}
# On a tie the earlier operand of an OR wins; BSD costs more than MIT, whose text is shorter, and MPL-2.0 more for its source obligations.
COST = {**{name: 0 for name in FREE}, **{name: 1 for name in SHARED}, **{name: 2 for name in OWN}, "BSD-2-Clause": 3, "BSD-3-Clause": 3, "MPL-2.0": 3}
UNKNOWN_COST = 1000

# A crate's file for one of its licenses, where the name does not tell it.
CLARIFY = {
    ("ring", "ISC"): ["LICENSE-other-bits"],  # LICENSE only points to it
}
# License files in subfolders of a crate, each reviewed: copy it with the crate's notices, or say why not.
NESTED = {
    ("bluer", "bluetooth-numbers-database/LICENSE"): "ignore",  # Nordic's BSD-3-Clause notice, already in bluer's own LICENSE
    ("libdbus-sys", "vendor/dbus/COPYING"): "copy",  # libdbus itself, compiled into kuickshared on aarch64 (rqs_lib's vendored dbus)
    ("libdbus-sys", "vendor/dbus/cmake/modules/COPYING-CMAKE-SCRIPTS"): "ignore",  # build scripts, not compiled in
    ("regex-syntax", "src/unicode_tables/LICENSE-UNICODE"): "copy",  # the Unicode data the tables come from
    ("ring", "third_party/fiat/LICENSE"): "copy",  # Apache-2.0 with the fiat-crypto authors' copyright line
    ("ring", "src/polyfill/once_cell/LICENSE-APACHE"): "ignore",  # MIT OR Apache-2.0, covered by the shared Apache-2.0 text
    ("ring", "src/polyfill/once_cell/LICENSE-MIT"): "ignore",  # the other half of the same choice
    ("tracing-core", "src/spin/LICENSE"): "ignore",  # a copy of the spin crate's, which is linked and listed with its own text
}
SKIPPED_FOLDERS = {"tests", "test", "benches", "examples", "fuzz", ".github"}
LICENSE_FILE = re.compile(r"^(LICEN[CS]E|COPYING|COPYRIGHT|NOTICE|UNLICENSE)([-_.].*)?$", re.I)
GENERIC_FILE = re.compile(r"^(LICEN[CS]E|COPYING)(\.(md|txt))?$", re.I)
SEPARATOR = "=" * 78


class LicenseError(Exception):
    pass


def tokens(expression: str) -> list[str]:
    # Old crates write "MIT/Apache-2.0" for an OR.
    spaced = expression.replace("(", " ( ").replace(")", " ) ").replace("/", " OR ")
    return spaced.split()


def choose(expression: str) -> set[str]:
    """The licenses to comply with: every AND operand, and for an OR the cheapest operand. A license unknown here is never chosen over a known one, and fails when no known license is left to choose."""
    items = tokens(expression)
    pos = 0

    def peek() -> str | None:
        return items[pos] if pos < len(items) else None

    def take() -> str:
        nonlocal pos
        if pos >= len(items):
            raise LicenseError(f"incomplete license expression: {expression!r}")
        pos += 1
        return items[pos - 1]

    def factor() -> set[str]:
        item = take()
        if item == "(":
            inner = disjunction()
            if take() != ")":
                raise LicenseError(f"unbalanced license expression: {expression!r}")
            return inner
        if item in ("AND", "OR", "WITH", ")"):
            raise LicenseError(f"bad license expression: {expression!r}")
        if peek() == "WITH":
            take()
            take()  # an exception only relaxes the license it follows
        return {item}

    def cost(option: set[str]) -> int:
        return sum(COST.get(name, UNKNOWN_COST) for name in option)

    def conjunction() -> set[str]:
        result = factor()
        while peek() == "AND":
            take()
            result |= factor()
        return result

    def disjunction() -> set[str]:
        options = [conjunction()]
        while peek() == "OR":
            take()
            options.append(conjunction())
        return min(options, key=cost)

    result = disjunction()
    if pos != len(items):
        raise LicenseError(f"bad license expression: {expression!r}")
    unknown = sorted(result - COST.keys())
    if unknown:
        raise LicenseError(f"license {', '.join(unknown)} is unknown to build/crate_licenses.py: add it to FREE, SHARED or OWN after reading its terms")
    return result


def nested_files(name: str, directory: Path) -> list[Path]:
    """The license files in the crate's subfolders that NESTED says to copy; an unreviewed one fails."""
    copied = []
    for path in sorted(directory.rglob("*")):
        relative = path.relative_to(directory)
        if len(relative.parts) < 2 or not path.is_file() or not LICENSE_FILE.match(path.name) or set(relative.parts[:-1]) & SKIPPED_FOLDERS:
            continue
        decision = NESTED.get((name, relative.as_posix()))
        if decision is None:
            raise LicenseError(f"{name}: {relative.as_posix()} is a license file in a subfolder: review it and add it to NESTED")
        if decision == "copy":
            copied.append(path)
    return copied


def license_files(name: str, directory: Path, licenses: set[str]) -> list[Path]:
    """The crate's files for the licenses that need their own text, its NOTICE files and the nested files to copy."""
    present = sorted(p for p in directory.iterdir() if p.is_file() and LICENSE_FILE.match(p.name))
    chosen = [p for p in present if p.name.upper().startswith("NOTICE")]
    for license_id in sorted(licenses & OWN.keys()):
        token, phrase = OWN[license_id]
        if (name, license_id) in CLARIFY:
            matching = [directory / relative for relative in CLARIFY[(name, license_id)]]
            missing = [p.name for p in matching if not p.is_file()]
            if missing:
                raise LicenseError(f"{name}: CLARIFY names {', '.join(missing)}, which this version does not have: update CLARIFY")
        else:
            matching = [p for p in present if token in p.name.upper()] or [p for p in present if GENERIC_FILE.match(p.name)]
        if not matching:
            raise LicenseError(f"{name}: no file with the {license_id} text among {[p.name for p in present]}: add it to CLARIFY")
        for path in matching:
            if phrase not in " ".join(path.read_text(encoding="utf-8", errors="replace").lower().split()):
                raise LicenseError(f"{name}: {path.name} does not hold the {license_id} text: add the right file to CLARIFY")
        chosen += [p for p in matching if p not in chosen]
    return chosen + [p for p in nested_files(name, directory) if p not in chosen]


def is_proc_macro(package: dict) -> bool:
    """Whether the package is a proc-macro crate, which runs in the compiler and is not linked."""
    return any("proc-macro" in target["kind"] for target in package["targets"])


def linked_packages() -> dict[str, list[dict]]:
    """The registry crates reachable from the root package through normal dependencies on any of the targets, by name, every version of a name in version order."""
    found: dict[str, dict] = {}
    for target in TARGETS:
        try:
            out = subprocess.run(["cargo", "metadata", "--format-version", "1", "--locked", "--offline", "--filter-platform", target], cwd=ROOT, check=True, capture_output=True, text=True).stdout
        except subprocess.CalledProcessError as error:
            raise LicenseError(f"cargo metadata failed (are the crates fetched? cargo fetch --locked): {error.stderr.strip()}") from error
        metadata = json.loads(out)
        packages = {p["id"]: p for p in metadata["packages"]}
        nodes = {n["id"]: n for n in metadata["resolve"]["nodes"]}
        start = [p["id"] for p in metadata["packages"] if p["name"] == ROOT_PACKAGE]
        if not start:
            raise LicenseError(f"no package {ROOT_PACKAGE} in cargo metadata")
        seen, stack = set(), start
        while stack:
            current = stack.pop()
            if current in seen or is_proc_macro(packages[current]):
                continue
            seen.add(current)
            for dep in nodes[current]["deps"]:
                if any(kind["kind"] is None for kind in dep["dep_kinds"]):
                    stack.append(dep["pkg"])
        for package_id in seen:
            if packages[package_id]["source"]:
                found[package_id] = packages[package_id]
    by_name: dict[str, list[dict]] = {}
    for package in sorted(found.values(), key=lambda p: (p["name"], [(0, int(x), "") if x.isdigit() else (1, 0, x) for x in re.split(r"[.+-]", p["version"])])):
        by_name.setdefault(package["name"], []).append(package)
    return by_name


def normalize(text: str) -> str:
    lines = [line.rstrip() for line in text.replace("\r\n", "\n").replace("\r", "\n").split("\n")]
    while lines and not lines[-1]:
        lines.pop()
    while lines and not lines[0]:
        lines.pop(0)
    return "\n".join(lines)


def render(packages: dict[str, list[dict]]) -> str:
    rows, sections = [], []
    for name in sorted(packages):
        licenses: set[str] = set()
        texts: dict[str, str] = {}  # file content, by its first label, across the versions of the name
        link = None
        for package in packages[name]:
            try:
                chosen = choose(package["license"] or "")
                files = license_files(name, Path(package["manifest_path"]).parent, chosen)
            except LicenseError as error:
                raise LicenseError(f"{name} {package['version']}: {error}") from error
            licenses |= chosen
            for path in files:
                text = normalize(path.read_text(encoding="utf-8", errors="replace"))
                if text not in texts.values():
                    file_label = path.relative_to(Path(package["manifest_path"]).parent).as_posix()
                    if file_label in texts:
                        file_label += f" ({package['version']})"
                    texts[file_label] = text
            link = link or package.get("repository")
        label = " AND ".join(sorted(licenses))
        rows.append(f"{name}: {label}" + (" (text below)" if texts else ""))
        if texts:
            body = ["", SEPARATOR, f"{name} ({label}), {link or 'https://crates.io/crates/' + name}"]
            for file_label, text in texts.items():
                body += [f"--- {file_label} ---", text]
            sections.append("\n".join(body))
    head = [
        "License notices of the Rust crates linked into kuickshared on Linux (x86_64 and aarch64), from Cargo.lock. Generated by build/crate_licenses.py: do not edit; run it again after a change to Cargo.lock.",
        "",
        "Each crate is used under the license listed for it. Apache-2.0: the text is in Apache-2.0.txt next to this file. " + ", ".join(sorted(FREE)) + " ask for no notice with a binary. For the others the crate's own license files follow. The source of every crate is on crates.io under its name; its version is in the Cargo.lock of the same KuickShare release (in the source tarball on GitHub).",
        "",
        "On aarch64 libdbus-sys compiles libdbus (AFL-2.1 OR GPL-2.0-or-later, its COPYING below) into kuickshared; KuickShare takes it under GPL-2.0-or-later, as part of its GPL-3.0 work.",
        "",
    ]
    return "\n".join(head + rows + sections) + "\n"


def main() -> int:
    parser = argparse.ArgumentParser(description="Write or check third_party/LICENSE-crates.txt.")
    parser.add_argument("--check", action="store_true", help="fail if the file is out of date, write nothing")
    args = parser.parse_args()
    try:
        text = render(linked_packages())
    except (LicenseError, OSError) as error:
        print(f"crate_licenses: {error}", file=sys.stderr)
        return 1
    if args.check:
        current = OUTPUT.read_text(encoding="utf-8") if OUTPUT.is_file() else ""
        if current != text:
            diff = list(difflib.unified_diff(current.splitlines(), text.splitlines(), "committed", "generated", lineterm="", n=1))
            print("\n".join(diff[:40]), file=sys.stderr)
            print("crate_licenses: third_party/LICENSE-crates.txt is out of date: run build/build-env.sh sh -c 'cargo fetch --locked && python3 build/crate_licenses.py'", file=sys.stderr)
            return 1
        return 0
    try:
        OUTPUT.write_text(text, encoding="utf-8")
    except OSError as error:
        print(f"crate_licenses: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
