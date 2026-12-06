"""Every core D-Bus member the shell names exists in the committed introspection XML, as the kind of member the shell uses and with the types it assumes, and every key it takes from the a{sv} of TransferUpdated and DeviceFound is in the committed list of payload keys. The C++ is read as text, by the forms its calls take: the name of an interface member in a form the test does not know fails, so a new form is added here instead of being skipped."""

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


PAYLOADS = ROOT / "src/core/dbus-payloads.txt"
QML = ROOT / "src/shell/qml"
# Keys the shell adds to the row of a transfer itself; the core never sends them.
SHELL_TRANSFER_KEYS = {"time"}
# Values, not keys, among the literals of the code that only handles payload maps.
TRANSFER_VALUES = {"inbound", "outbound"}
DEVICE_VALUES = {"lan"}
LOWER_LIT = re.compile(r'QStringLiteral\("([a-z_]+)"\)')
# How the rest of corebridge.cpp, which also handles other maps, reads and writes the keys of a transfer's map.
TRANSFER_KEY = re.compile(r'(?:\binfo\b|\.info|\binfo\(\w+\)|\bfirst\b|\brow\b)\.(?:value|contains|insert)\(QStringLiteral\("([a-z_]+)"\)')
# QML takes a transfer's map from transfers.info(id), directly or through a variable named info.
QML_TRANSFER_KEY = re.compile(r'(?:\btransfers\.info\([^)]*\)|\binfo)\.([a-z_]+)')


def payloads() -> dict[str, dict[str, str]]:
    keys: dict[str, dict[str, str]] = {}
    for line in PAYLOADS.read_text(encoding="utf-8").splitlines():
        signal, key, signature = line.split()
        keys.setdefault(signal, {})[key] = signature
    return keys


def function_body(text: str, start: str) -> str:
    """The definition that begins with `start`, up to its closing brace at the start of a line."""
    match = re.search(re.escape(start) + r".*?\n\}\n", text, re.S)
    assert match, f"{start} not found"
    return match.group(0)


class ShellPayloads(unittest.TestCase):
    """The keys the shell takes from the a{sv} of TransferUpdated and DeviceFound are keys the core sends: src/core/dbus-payloads.txt, which a test in src/core/dbus.rs keeps equal to what the core builds. TransferModel, CoreBridge::onTransferUpdated and CoreBridge::onDeviceFound handle only payload maps, so every literal in them must be a key or a declared value; the rest of corebridge.cpp is read by the forms above. docs/dbus-api.md lists the same keys and types."""

    @classmethod
    def setUpClass(cls) -> None:
        cls.keys = payloads()
        cls.bridge = (ROOT / "src/shell/corebridge.cpp").read_text(encoding="utf-8")
        cls.model = (ROOT / "src/shell/transfermodel.cpp").read_text(encoding="utf-8")
        cls.transfer_handler = function_body(cls.bridge, "void CoreBridge::onTransferUpdated(")
        cls.device_handler = function_body(cls.bridge, "void CoreBridge::onDeviceFound(")

    def unknown_transfer_keys(self, used: set[str]) -> list[str]:
        return sorted(used - self.keys["TransferUpdated"].keys() - SHELL_TRANSFER_KEYS)

    def test_the_payload_code_names_only_keys_the_core_sends(self) -> None:
        for name, text in (("transfermodel.cpp", self.model), ("CoreBridge::onTransferUpdated", self.transfer_handler)):
            with self.subTest(source=name):
                literals = set(LOWER_LIT.findall(text)) - TRANSFER_VALUES
                self.assertTrue(literals, f"no key literal in {name}")
                self.assertFalse(self.unknown_transfer_keys(literals), f"{name} names keys the core does not send (or a value: add it to TRANSFER_VALUES)")
        literals = set(LOWER_LIT.findall(self.device_handler)) - DEVICE_VALUES
        self.assertTrue(literals, "no key literal in CoreBridge::onDeviceFound")
        unknown = sorted(literals - self.keys["DeviceFound"].keys())
        self.assertFalse(unknown, f"CoreBridge::onDeviceFound names keys the core does not send (or a value: add it to DEVICE_VALUES): {unknown}")

    def test_the_rest_of_corebridge_uses_transfer_keys_the_core_sends(self) -> None:
        rest = self.bridge.replace(self.transfer_handler, "").replace(self.device_handler, "")
        used = set(TRANSFER_KEY.findall(rest))
        self.assertTrue(used, "no transfer key found in corebridge.cpp: add the form")
        self.assertFalse(self.unknown_transfer_keys(used), "corebridge.cpp uses transfer keys the core does not send")

    def test_the_qml_reads_transfer_keys_the_core_sends(self) -> None:
        readers = [p for p in sorted(QML.glob("*.qml")) if "transfers.info(" in p.read_text(encoding="utf-8")]
        self.assertTrue(readers, "no QML file reads transfers.info(): the check has nothing to read")
        for path in readers:
            with self.subTest(file=path.name):
                used = set(QML_TRANSFER_KEY.findall(path.read_text(encoding="utf-8")))
                self.assertTrue(used, f"{path.name} calls transfers.info() but no key read was found: add the form")
                self.assertFalse(self.unknown_transfer_keys(used), f"{path.name} reads transfer keys the core does not send")

    def test_the_docs_list_the_keys_and_types_the_core_sends(self) -> None:
        docs = (ROOT / "docs/dbus-api.md").read_text(encoding="utf-8")
        for signal in ("TransferUpdated", "DeviceFound"):
            with self.subTest(signal=signal):
                section = re.search(rf"^### {signal}\n(.*?)(?=^#)", docs, re.S | re.M)
                self.assertIsNotNone(section, f"no {signal} section in docs/dbus-api.md")
                rows = re.findall(r"^\| `([a-z_]+)` \| `([a-z{}]+)` \|", section.group(1), re.M)
                self.assertEqual(len(rows), len(dict(rows)), f"docs/dbus-api.md, {signal}: a key is listed twice")
                self.assertEqual(dict(rows), self.keys[signal], f"docs/dbus-api.md, {signal}: the keys and types (| `key` | `type` | rows) differ from src/core/dbus-payloads.txt")


if __name__ == "__main__":
    unittest.main()
