"""Every core D-Bus member the shell names exists in the committed introspection XML, as the kind of member the shell uses and with the types it assumes. The C++ is read as text, by the forms its calls take: the name of an interface member in a form the test does not know fails, so a new form is added here instead of being skipped."""

import re
import unittest
import xml.etree.ElementTree as ET
from collections.abc import Iterator
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
XML = ROOT / "src/core/io.github.the_beper.KuickShare1.xml"
IFACE = "io.github.the_beper.KuickShare1"
SOURCES = [ROOT / "src/shell" / name for name in ("corebridge.cpp", "corebridge.h", "instance.cpp")]

# Qt type names as D-Bus signatures, for the arguments of the slots that take the core's signals.
SLOT_TYPES = {"QString": "s", "QStringList": "as", "QVariantMap": "a{sv}", "bool": "b", "quint32": "u", "qint64": "x", "quint64": "t"}
# QtDBus sends a plain int as `i`, which the core refuses for these ("Signature mismatch: got `i`, expected u").
WRAPPERS = {"u": "quint32", "x": "qint64", "t": "quint64"}
LIT = r'QStringLiteral\("([A-Za-z]+)"\)'
METHOD_FORMS = [
    rf"methodCall\(iface,\s*{LIT}\)",
    rf"\bcall\({LIT},",
    r'startSend\((?:(?!;).)*?QStringLiteral\("([A-Z][A-Za-z]*)"\)',
    rf"createMethodCall\(coreService,[^;]*?(?:interfaceName|QStringLiteral\(\"{re.escape(IFACE)}\"\)),\s*{LIT}\)",
]
PROPERTY_FORMS = [
    rf"props\.value\({LIT}",
    rf"changed\.(?:value|contains)\({LIT}",
    rf"<< iface << {LIT};",
    rf"\bread\({LIT}\)",
    r'name == QLatin1String\("([A-Za-z]+)"\)',
]
WRITE_FORMS = [rf"<< iface << {LIT} <<"]
SETTER = rf"setRemoteProperty\({LIT},\s*([^;]*)\);"
SIGNAL_CONNECTION = rf"connect\(service, path, iface, {LIT}, this, SLOT\(\w+\(([^)]*)\)\)\)"
# The forms that pass arguments, each with the forms of its arguments: a call of the first kind whose arguments the
# second does not read fails, so no call goes unchecked.
ARGUMENT_FORMS = [
    (rf"\bcall\({LIT},", rf"\bcall\({LIT},\s*\{{([^}}]*)\}}\)"),
    (rf"auto msg = methodCall\(iface, {LIT}\);", rf"auto msg = methodCall\(iface, {LIT}\);\s*msg(?: << ([^;]*)|\.setArguments\(\{{([^}}]*)\}}\));"),
    (r'startSend\((?:(?!;).)*?QStringLiteral\("([A-Z][A-Za-z]*)"\)', r'startSend\((?:(?!;).)*?QStringLiteral\("([A-Z][A-Za-z]*)"\),\s*\{([^}]*)\}'),
]
Use = tuple[str, int, int, str, re.Match[str]]


def interface() -> tuple[dict[str, list[str]], dict[str, list[str]], dict[str, tuple[str, str]]]:
    node = ET.parse(XML).getroot().find(f"interface[@name='{IFACE}']")
    assert node is not None, f"no {IFACE} in {XML}"
    methods = {m.get("name"): [a.get("type") for a in m.findall("arg") if a.get("direction") == "in"] for m in node.findall("method")}
    signals = {s.get("name"): [a.get("type") for a in s.findall("arg")] for s in node.findall("signal")}
    properties = {p.get("name"): (p.get("type"), p.get("access")) for p in node.findall("property")}
    return methods, signals, properties


def argument_count(match: re.Match[str]) -> int:
    streamed, listed = (match.group(2), match.group(3)) if match.re.groups == 3 else (None, match.group(2))
    if streamed is not None:
        return len(streamed.split("<<"))
    return len(listed.split(",")) if listed.strip() else 0


class ShellDbusContract(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.methods, cls.signals, cls.properties = interface()
        cls.sources = {path.relative_to(ROOT).as_posix(): path.read_text(encoding="utf-8") for path in SOURCES}

    def uses(self, forms: list[str]) -> Iterator[Use]:
        """(file, line, offset, name, match) for every match of the forms in the shell's sources."""
        for source, text in self.sources.items():
            for form in forms:
                for match in re.finditer(form, text, re.S):
                    yield source, text.count("\n", 0, match.start(1)) + 1, match.start(1), match.group(1), match

    def test_the_sources_are_every_file_that_names_the_interface(self) -> None:
        naming = {p.relative_to(ROOT).as_posix() for p in (ROOT / "src/shell").rglob("*") if p.suffix in (".cpp", ".h") and IFACE in p.read_text(encoding="utf-8")}
        self.assertLessEqual(naming, set(self.sources), "a file of the shell names the interface: add it to SOURCES")

    def test_called_methods_exist(self) -> None:
        for source, line, _, member, _ in self.uses(METHOD_FORMS):
            with self.subTest(at=f"{source}:{line}"):
                self.assertIn(member, self.methods, f"{source}:{line} calls {member}, but the interface has no such method")

    def test_calls_pass_the_methods_number_of_arguments(self) -> None:
        for call_form, argument_form in ARGUMENT_FORMS:
            calls = {offset for _, _, offset, _, _ in self.uses([call_form])}
            for source, line, offset, member, match in self.uses([argument_form]):
                calls.discard(offset)
                types = self.methods.get(member, [])
                count = argument_count(match)
                with self.subTest(at=f"{source}:{line}"):
                    self.assertEqual(count, len(types), f"{source}:{line}: {member} takes {len(types)} arguments {types}, the call passes {count}")
            self.assertFalse(calls, f"calls whose arguments the test cannot read ({call_form}): add the form")

    def test_named_properties_exist(self) -> None:
        for source, line, _, member, _ in self.uses(PROPERTY_FORMS):
            with self.subTest(at=f"{source}:{line}"):
                self.assertIn(member, self.properties, f"{source}:{line} names {member}, but the interface has no such property")

    def test_written_properties_are_writable_with_their_type(self) -> None:
        writes = [(source, line, member, None) for source, line, _, member, _ in self.uses(WRITE_FORMS)]
        writes += [(source, line, member, match.group(2)) for source, line, _, member, match in self.uses([SETTER])]
        self.assertTrue(writes, "no property write found: add the form")
        for source, line, member, value in writes:
            with self.subTest(at=f"{source}:{line}"):
                self.assertIn(member, self.properties, f"{source}:{line} writes {member}, but the interface has no such property")
                signature, access = self.properties[member]
                self.assertEqual(access, "readwrite", f"{source}:{line} writes {member}, which is read-only")
                if value is not None and signature in WRAPPERS:
                    self.assertIn(WRAPPERS[signature], value, f"{source}:{line} writes {member} ({signature}) without {WRAPPERS[signature]}")

    def test_connected_signals_exist_with_the_slots_types(self) -> None:
        connections = list(self.uses([SIGNAL_CONNECTION]))
        self.assertTrue(connections, "no signal connection found: add the form")
        for source, line, _, member, match in connections:
            with self.subTest(at=f"{source}:{line}"):
                self.assertIn(member, self.signals, f"{source}:{line} connects to {member}, but the interface has no such signal")
                slot = [SLOT_TYPES.get(t.strip(), t.strip()) for t in match.group(2).split(",") if t.strip()]
                self.assertEqual(slot, self.signals[member], f"{source}:{line} the slot takes {slot}, {member} sends {self.signals[member]}")

    def test_every_member_name_is_in_a_known_form(self) -> None:
        names = set(self.methods) | set(self.signals) | set(self.properties)
        known = {(source, offset) for source, _, offset, _, _ in self.uses(METHOD_FORMS + PROPERTY_FORMS + WRITE_FORMS + [SETTER, SIGNAL_CONNECTION])}
        for source, text in self.sources.items():
            for match in re.finditer(r'"([A-Za-z]+)"', text):
                if match.group(1) in names:
                    line = text.count("\n", 0, match.start(1)) + 1
                    with self.subTest(at=f"{source}:{line}"):
                        self.assertIn((source, match.start(1)), known, f"{source}:{line} names {match.group(1)} in a form this test does not check: add the form")


if __name__ == "__main__":
    unittest.main()
