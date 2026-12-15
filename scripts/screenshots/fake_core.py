#!/usr/bin/env python3
"""Stand-in for kuickshared with made-up data, for screenshots. Run on a private session bus only
(demo.sh does that); on the real session bus it would try to take the name of the real core."""
import json, sys, time, tomllib
from pathlib import Path
from gi.repository import Gio, GLib

NAME = "io.github.the_beper.KuickShare"
PATH = "/io/github/the_beper/KuickShare"
IFACE = "io.github.the_beper.KuickShare1"

ROOT = Path(__file__).resolve().parents[2]
XML = (ROOT / "src/core/io.github.the_beper.KuickShare1.xml").read_text()
# A shell of another version quits an idle core (Instance::replaceStaleCore); version-bump.sh keeps the shell's version
# equal to Cargo.toml's.
VERSION = tomllib.loads((ROOT / "Cargo.toml").read_text())["package"]["version"]

V = GLib.Variant
props = {
    "DeviceName": V("s", "TuxDesktop"), "DownloadDir": V("s", "/home/tux/Downloads"),
    "StaticPort": V("u", 0), "Visible": V("b", True), "HistoryEnabled": V("b", True),
    "HistoryKeepDays": V("u", 30), "TrustedDevicesEnabled": V("b", True), "TrayIcon": V("b", True),
    "DolphinIntegration": V("b", True), "HideWhenDnd": V("b", True), "Suspended": V("b", False),
    "HideHistoryFilters": V("b", False), "WindowOpen": V("b", False), "TransferBusy": V("b", False),
    "VisibleUntil": V("x", 0), "WifiUpgrade": V("b", True), "WifiAutoJoin": V("b", False),
    "InsecureHotspotAllowed": V("b", False), "TrustedDevicesReset": V("b", False), "Version": V("s", VERSION),
    # A trusted network: no box above the pages.
    "LanReceive": V("a{ss}", {"state": "open", "network": "Home", "uuid": "u1", "zone": "home", "port": "29400",
                              "wired": "false"}),
}

DEVICES = [
    ("dev-pixel", "Tux Phone", "192.168.1.20", "Phone", "trusted"),
    ("dev-tab", "Tux Tablet", "192.168.1.31", "Tablet", ""),
    ("dev-lap", "Tux Laptop", "192.168.1.44", "Laptop", ""),
    ("dev-long", "Tux Chromebook in the living room with a very long name", "192.168.1.58", "Laptop", ""),
]

now = int(time.time())
HISTORY = [
    dict(uid=(now - 300) * 1000, time=now - 300, kind="inbound", state="Finished", device="Tux Phone",
         payload_kind="Files", files=["IMG_2041.jpg", "IMG_2042.jpg", "IMG_2043.jpg"], text="", total_bytes=9_400_000, trusted=True),
    dict(uid=(now - 2400) * 1000, time=now - 2400, kind="outbound", state="Finished", device="Tux Laptop",
         payload_kind="Url", files=[], text="https://kde.org/plasma-desktop/", total_bytes=0, trusted=False),
    dict(uid=(now - 7200) * 1000, time=now - 7200, kind="inbound", state="Finished", device="Tux Tablet",
         payload_kind="Files", files=["Quarterly report.pdf"], text="", total_bytes=2_100_000, trusted=False),
    dict(uid=(now - 90000) * 1000, time=now - 90000, kind="outbound", state="Rejected", device="Tux Tablet",
         payload_kind="Files", files=["holiday-video.mp4"], text="", total_bytes=412_000_000, trusted=False),
    dict(uid=(now - 200000) * 1000, time=now - 200000, kind="inbound", state="Finished", device="Tux Phone",
         payload_kind="Text", files=[], text="Meet me at the station at 6, platform 2", total_bytes=0, trusted=True),
]
# Every requirement met: the Settings page shows the upgrade as available both ways.
REQUIREMENT_IDS = ["bluez.service", "bluez.adapter", "bluez.powered", "bluez.le", "bluez.advertising",
                   "bluez.scanning", "bluez.transport", "nm.service", "nm.networking", "nm.wifi_enabled",
                   "nm.hardware_enabled", "nm.device", "nm.managed", "nm.firmware", "nm.driver",
                   "nm.permissions", "wifi.client", "wifi.ap", "wifi.dhcp", "firewall.integration"]
REQUIREMENTS = dict(
    schema_version=1, generated_at_ms=now * 1000, ttl_ms=30000, packaging="native", core_version="demo",
    capabilities=dict(sending="available", receiving="available", join_network="available"),
    requirements=[dict(id=i, status="ready", category="critical", reason_code="ok", details="", device=None,
                       verification="demo", affects=["sending", "receiving"]) for i in REQUIREMENT_IDS],
)
PEERS = [dict(name="Tux Phone", fingerprint="ab12" * 16, public_key="00" * 32, paired_at=now - 86400 * 20)]
ALLOWED = [dict(name="Tux Chromebook in the living room with a very long name", mac="aa:bb:cc:dd:ee:ff")]

conn = None
IFACE_INFO = Gio.DBusNodeInfo.new_for_xml(XML).lookup_interface(IFACE)
if IFACE_INFO is None:
    sys.exit(f"fake_core.py: no {IFACE} interface in the XML")


def emit(name, params):
    conn.emit_signal(None, PATH, IFACE, name, params)


def info(**kw):
    d = dict(kind="", state="", device="", pin="", preview="", payload_kind="Files", files="", text="",
             trusted="", always_accepted="")
    d.update({k: v for k, v in kw.items() if isinstance(v, str)})
    out = {k: V("s", v) for k, v in d.items()}
    out["total_bytes"] = V("t", kw.get("total_bytes", 0))
    out["ack_bytes"] = V("t", kw.get("ack_bytes", 0))
    out["consent"] = V("t", kw.get("consent", 0))
    out["history_uid"] = V("t", 0)
    return out


def send_devices():
    for did, name, ip, kind, trust in DEVICES:
        emit("DeviceFound", V("(sa{sv})", (did, {"name": V("s", name), "ip": V("s", ip), "port": V("s", "5200"),
                                               "device_type": V("s", kind), "trust": V("s", trust)})))


def send_transfers():
    for tid, kw in [
        ("t1", dict(kind="inbound", state="WaitingForUserConsent", device="Tux Tablet", pin="4821",
                    files="Holiday photos.zip\nitinerary.pdf", total_bytes=48_300_000, consent=1)),
        ("t2", dict(kind="outbound", state="SendingFiles", device="Tux Laptop", files="/home/tux/Documents/slides.odp",
                    total_bytes=24_000_000, ack_bytes=15_000_000)),
    ]:
        emit("TransferUpdated", V("(sa{sv})", (tid, info(**kw))))


seen = {"history": False}


def on_call(c, sender, path, iface, method, params, inv):
    if method == "History":
        inv.return_value(V("(s)", (json.dumps(HISTORY),)))
        if not seen["history"]:
            seen["history"] = True
            GLib.timeout_add(700, lambda: send_transfers() or False)
        return
    if method == "StartDiscovery":
        GLib.timeout_add(300, lambda: send_devices() or False)
    out = {"HistorySize": V("(t)", (4_200_000,)), "TrustedDevices": V("(s)", (json.dumps(PEERS),)),
           "AllowedDevices": V("(s)", (json.dumps(ALLOWED),)),
           "WifiRequirements": V("(s)", (json.dumps(REQUIREMENTS),)),
           "FirewallManaged": V("(b)", (True,))}.get(method)
    inv.return_value(out)


def on_get(c, sender, path, iface, name):
    return props[name]


def on_set(c, sender, path, iface, name, value):
    props[name] = value
    return True


def on_bus(c, name):
    global conn
    conn = c
    c.register_object(PATH, IFACE_INFO, on_call, on_get, on_set)


for prop in IFACE_INFO.properties:
    if prop.name not in props:
        sys.exit(f"fake_core.py: property {prop.name} of the interface XML is not served")
    served = props[prop.name].get_type_string()
    if served != prop.signature:
        sys.exit(f"fake_core.py: property {prop.name} is served as {served} but the interface XML says {prop.signature}")

loop = GLib.MainLoop()
Gio.bus_own_name(Gio.BusType.SESSION, NAME, Gio.BusNameOwnerFlags.NONE, on_bus, None, lambda *a: loop.quit())
loop.run()
