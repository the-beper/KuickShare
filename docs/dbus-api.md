# Core D-Bus API

The core daemon `kuickshared` exposes everything the shell does through one object on the session bus. Any other client can use it the same way. Design and security model: [architecture.md](architecture.md). End-user guide: [usage.md](usage.md).

## Contents

- [Trying it](#trying-it)
- [Methods](#methods)
- [Properties](#properties)
- [Signals](#signals)
- [Transfer states](#transfer-states)
- [JSON results](#json-results)
- [Behaviour](#behaviour)
- [How the shell uses it](#how-the-shell-uses-it)
- [Guaranteed by tests](#guaranteed-by-tests)

| | |
|---|---|
| Bus name | `io.github.the_beper.KuickShare` (session bus) |
| Object path | `/io/github/the_beper/KuickShare` |
| Interface | `io.github.the_beper.KuickShare1` |
| Introspection XML | `src/core/io.github.the_beper.KuickShare1.xml` |
| Payload keys | `src/core/dbus-payloads.txt`: the keys and types of the `a{sv}` of `TransferUpdated` and `DeviceFound` |

Errors are `org.freedesktop.DBus.Error.Failed` with a human-readable message (the outermost layer of the failure; the chain of causes goes to the core's log), unless stated otherwise. The shell shows its own sentence when the call got no answer or the error is `NotRunning`, and the message otherwise. Methods that start work (`SendFiles`, `PairWith`, ...) return when the work is queued; the outcome arrives as signals.

## Trying it

Against a running core (the shell starts it, or run `kuickshared`):

```sh
D="--dest io.github.the_beper.KuickShare --object-path /io/github/the_beper/KuickShare"
I=io.github.the_beper.KuickShare1

gdbus introspect --session $D
gdbus call --session $D --method $I.History
gdbus call --session $D --method $I.StartDiscovery
gdbus monitor --session --dest io.github.the_beper.KuickShare   # signals

busctl --user get-property io.github.the_beper.KuickShare /io/github/the_beper/KuickShare $I Visible
busctl --user set-property io.github.the_beper.KuickShare /io/github/the_beper/KuickShare $I DeviceName s "Desk"
```

On a private bus, so the desktop session and the real settings stay untouched (this is what `tests/core/dbus_api.rs` does):

```sh
T=$(mktemp -d); mkdir -p "$T/config" "$T/data"
ADDR=unix:path=$T/bus
cat > "$T/bus.conf" <<EOF
<busconfig><type>session</type><listen>$ADDR</listen><auth>EXTERNAL</auth>
<policy context="default"><allow send_destination="*" eavesdrop="true"/>
<allow eavesdrop="true"/><allow own="*"/></policy></busconfig>
EOF
dbus-daemon --config-file="$T/bus.conf" --nofork &

DBUS_SESSION_BUS_ADDRESS=$ADDR HOME=$T XDG_CONFIG_HOME=$T/config XDG_DATA_HOME=$T/data XDG_CACHE_HOME=$T/cache \
    cargo run --bin kuickshared &

gdbus call --address $ADDR --dest io.github.the_beper.KuickShare \
    --object-path /io/github/the_beper/KuickShare --method io.github.the_beper.KuickShare1.History
```

The private bus isolates D-Bus and files only: the daemon still advertises on the LAN through mDNS and listens on the trust port (see [Pairing](#pairing-and-the-trust-port)). The commands above were not run as written (unverified).

## Methods

IDs: a transfer `id` and a device `id` are both taken from `TransferUpdated` and `DeviceFound`.

| Id | Meaning |
|---|---|
| `ip:port` | A device on the network, or a transfer with it |
| `ble:<endpoint id>` (e.g. `ble:G483`) | A phone found over Bluetooth LE (`medium` `ble`); an outgoing transfer to it has the same id. Hex (`ble:0001ff41`) when the 4-byte endpoint id is not printable |
| `ble-<N>` | An incoming Bluetooth transfer; never a device id |

Bluetooth devices are listed only while `WifiUpgrade` is on, can be sent to but not paired with.

| Method | Signature | Description | Errors |
|---|---|---|---|
| `AnswerTransfer` | `(s id, t consent, s answer)` | Answer an incoming transfer waiting for consent. `consent` is the `consent` key of the latest `TransferUpdated` of that transfer (see [TransferUpdated](#transferupdated)); `answer` is `accept`, `accept_and_trust` or `decline`. `accept_and_trust` accepts and adds the sender to the [always-accepted list](#always-accepted-devices), bound to the MAC address read when the prompt opened. The consent is answered once: of several answers that race, one wins | The [answer errors](#answer-errors); an unknown `answer` word gives `InvalidArgs` |
| `Cancel` | `(s id)` | Cancel a running transfer, either direction. Also cancels a send that is still choosing its route (shown as "Starting"): it does not go out, and `Cancel` emits a final `Cancelled` for that id before it returns. No history entry is written for it. Never waits for the core lock | Service not running |
| `JoinNetwork` | `(s transfer_id)` | Join the Wi-Fi network received in a finished inbound transfer (`payload_kind` `WiFi`). Needs NetworkManager. The core keeps the password only in memory ([architecture.md](architecture.md#wi-fi-credentials-from-a-phone)); it is never on the bus. The network becomes a saved connection that reconnects by itself, and replaces the current Wi-Fi connection of the one Wi-Fi device. WPA/WPA2, WPA3-SAE and open networks only. On success the credentials are forgotten | Unknown, expired (10 minutes) or already used `transfer_id`; WEP or unknown security type; a WPA/WPA3 password that did not arrive; a transfer is in progress; the Wi-Fi link is busy (a transfer's temporary link or another join); no Wi-Fi device; the SSID starts with `kuickshare-`; the key is a 64-hex PSK (only 8 to 63 character passphrases are accepted); NetworkManager failed or did not connect within 15 s (the profile is removed and the previous connection restored). The error message is a short translated sentence (no password, network name or NetworkManager reason code; the cause goes to the daemon's log); the same sentence is the reason of the "Could Not Join Wi-Fi" notification. The join runs to the end even if the caller goes away. Like `AnswerTransfer`, any process of the same user on the session bus can call it for a transfer id that has stored credentials. A transfer started during the join (up to about 15 s) can lose its connection. If the SSID already has a NetworkManager profile, a second one is added (existing profiles are not looked up) |
| `StartDiscovery` | `()` | Start looking for nearby devices; reported by `DeviceFound` / `DeviceLost`. When it is already on, the mDNS search starts over (its queries go out at once) and one Bluetooth scan window runs, so a device that came up meanwhile is listed at once | Service not running |
| `FirewallManaged` | `() -> b` | Whether firewalld is running on the system bus. When it is not, the core cannot open the one port of the hotspot and refuses the hotspot (`WifiUpgradeBlocked`, `firewall_missing`) unless the session consent was given; the shell asks before turning the setting on when this is `false`. It says nothing about whether firewalld will accept the change (polkit) | none |
| `RequestWifiUpgrade` | `(b enabled, b allow_insecure_hotspot)` | The one call that sets `WifiUpgrade` together with the firewall consent. `enabled` is saved. `allow_insecure_hotspot` lets the computer's hotspot use an open firewall zone when its port cannot be opened (firewalld refused: `trusted` zone; firewalld missing: the zone is left to NetworkManager, so another firewall may still block the phone), for this session only: it is kept in memory and shown by `InsecureHotspotAllowed`. Any other change of the upgrade takes it back: this call without the consent, `ResetSettings`, a restart of the daemon. Taking it back also takes down a hotspot that runs in an open zone (the transfer goes on over its first channel). Turning the setting on (it was off) is judged by the [requirements report](#wi-fi-requirements-report): when sending and receiving are both `unavailable` it is refused, but only if a check that started after the request says so too (an old cached report is never enough to refuse); when one direction works, or something could not be checked, it is saved. Turning it off is never refused. The stored value is written only by this call and `ResetSettings`: it never changes because NetworkManager or BlueZ appears or disappears | `InvalidArgs` for `(false, true)` (consent without the upgrade); `io.github.the_beper.KuickShare1.Error.RequirementsBlocked` when turning on while both directions are proven blocked (see [Wi-Fi upgrade errors](#wi-fi-upgrade-errors)). Nothing changed in both cases |
| `WifiRequirements` | `(b force_refresh) -> s` | What the Wi-Fi upgrade needs from this computer, as JSON ([report](#wi-fi-requirements-report)). It only reads: it starts no hotspot, scan or prompt and changes nothing in Bluetooth, Wi-Fi or the firewall (what is probed: [wifi-direct.md](wifi-direct.md#checking-the-requirements)). `false` returns the cached report while it is younger than its `ttl_ms` (30 s) and no event has dropped it, otherwise a new check runs. `true` runs a new check, except that the report of a check that ended less than 2 s ago, if still fresh, is returned as it is. A check already running is joined, never doubled. Each D-Bus call of a check is limited to 2 s and the whole check to 6 s. What could not be observed (a service that does not answer, a call refused, a malformed reply, the system bus out of reach) is an `unknown` row with a reason code, not an error. Any client of the session bus can call it and so make the core probe the system services: the 2 s rule keeps forced calls to one run per 2 s | `Failed` only if the document would pass 64 KiB (not expected) |
| `ScanBluetooth` | `()` | Run one more Bluetooth LE scan window (a few seconds) for phones in Receive mode; results arrive as `DeviceFound`. The scan starts at once, then LAN devices that fail two TCP connection attempts of 1.5 s each are dropped (`DeviceLost`) before the call returns, so it can take about 3 s. Nothing is scanned or dropped when discovery is not running. Does nothing without `WifiUpgrade`, a Bluetooth adapter, while a scan or Bluetooth send runs, or within 4 seconds of the previous window | Service not running; discovery is not running |
| `StopDiscovery` | `()` | Stop looking and forget the devices found so far, so sending to one needs a new `StartDiscovery` | none |
| `SendFiles` | `(s device_id, as paths)` | Send files to a discovered device. A Bluetooth device is scanned for again first (up to 12 seconds) | Empty list; a path that cannot be read; unknown device; Bluetooth device while `WifiUpgrade` is off; service stopped (`The sharing service is not running`, or `The sharing service stopped while sending. Try again` when it stops during the send); `The sharing service restarted. Try again` when the engine was rebuilt while the send chose its route; `Too many sends are starting. Wait a moment and try again` when the library's queue is full |
| `SendText` | `(s device_id, s text, s kind)` | Send text. `kind` `"url"` sends a link, any other value sends plain text | Blank text; unknown device; Bluetooth device while `WifiUpgrade` is off; the same service and queue errors as `SendFiles` (`The sharing service restarted. Try again`, `The sharing service is not running`, `Too many sends are starting. Wait a moment and try again`) |
| `History` | `() -> s` | Finished transfers, newest first, JSON (see [History](#history)). Applies the retention first | none |
| `HistorySize` | `() -> t` | Size of the history file in bytes (0 if never written) | none |
| `RemoveHistory` | `(t uid)` | Delete one entry; an unknown `uid` is ignored | none |
| `ClearHistory` | `()` | Delete all entries | none |
| `SetPairing` | `(b open)` | Let other KuickShare computers start a pairing with this one. `true` opens a 5 minute window, `false` closes it | none |
| `PairWith` | `(s device_id)` | Start pairing with a discovered computer; progress arrives as `PairingCode` / `PairingFinished` | Unknown device; a `ble:` id |
| `ConfirmPairing` | `(b accept)` | Answer to `PairingCode`: do both screens show the same code? Ignored if no pairing waits | none |
| `Unpair` | `(s fingerprint)` | Forget a paired computer and void its announced intent that was not used yet; emits `TrustedChanged` even if the fingerprint is unknown | none |
| `TrustedDevices` | `() -> s` | Paired computers, JSON (see [Paired computers](#paired-computers)) | none |
| `AcknowledgeTrustedDevicesReset` | `()` | The user saw the notice of `TrustedDevicesReset`: the property becomes `false` and the settings are saved | none |
| `ForgetAllowed` | `(s name, s mac)` | Remove an entry from the list; unknown entries are ignored | none |
| `AllowedDevices` | `() -> s` | Always-accepted devices, JSON (see [Always-accepted devices](#always-accepted-devices)) | none |
| `MakeVisibleFor` | `(u seconds)` | Be visible for `seconds` even when `Visible` is false (capped at 24 h; 0 cancels). Not persisted; setting `Visible`, `ResetSettings` or a core restart ends it. `VisibleUntil` reports the end. The window keeps running while `Suspended` (the computer stays hidden) | none |
| `TrustNetwork` | `(s uuid, b trusted)` | Trust the current network for receiving (`true`), or keep it public (`false`). `uuid` is the one of [`LanReceive`](#lanreceive); the network is read again and must still be that one. `true` fixes a port when `StaticPort` is `0` (`StaticPort` changes and sharing restarts), opens the transfer port and 47891 in firewalld's `home` zone and writes `home` as the profile's zone. `false` writes `public` to the profile and leaves the rules, which other networks in `home` may use. Steps, records and ordering: [architecture.md](architecture.md#firewall-and-trusted-networks). firewalld and NetworkManager may each show a polkit prompt; the call is bounded at 100 s and a restart for the fixed port is never cut, so the reply waits for it. Afterwards, after an error too, `LanReceive` and `StaticPort` are read again and announced when they changed. The `LanReceive` of the reply can still show the old state: `PropertiesChanged` brings the new one. Any client of the session bus can call it ([threat model](architecture.md#threat-model)) | [Trust errors](#trust-errors) |
| `ResetSettings` | `()` | Put every persisted property back to its default and restart sharing. This also takes back the firewall consent (`InsecureHotspotAllowed` becomes `false`), and removes the firewall rules KuickShare recorded (`firewall_rules`) in a task of its own, which the call does not wait for; one that cannot be removed is logged and stays recorded, as for a `StaticPort` of `0`. Networks stay in the zone `TrustNetwork` wrote. `LanReceive` is read again for the new port before the call returns. The always-accepted list and the `TrustedDevicesReset` notice are kept; `Suspended` follows Do Not Disturb again (`HideWhenDnd`) | A transfer is in progress; restart failed (settings are put back) |
| `Quit` | `()` | Stop the service the way a SIGTERM reaches it: the engine first, then the Wi-Fi cleanup, then the process ends and the bus name goes. The shell asks before it quits itself, so the tray disappears with the whole app | none |

`Cancel` only fails when the service is not running; an unknown or already finished `id` is not reported as an error (inferred from the code, which has no check for it).

### Answer errors

`AnswerTransfer` fails with these errors, named `io.github.the_beper.KuickShare1.Error.<Name>`; the message is human-readable.

| Name | Meaning | Does the transfer still wait? |
|---|---|---|
| `NotWaiting` | No transfer waits for `id`: unknown, already answered, moved on, or gone | no |
| `Expired` | The time to answer is over; an accept this late declines the transfer | no |
| `StaleToken` | `consent` is not the one of the transfer that waits: the id was reused by a newer transfer, which the stale prompt must not answer | the newer one does |
| `DeviceChanged` | `accept_and_trust` only: the address of the sender now belongs to another MAC address | yes |
| `NoMac` | `accept_and_trust` only: no MAC address was read when the prompt opened (other network, IPv6, Bluetooth), or it cannot be read now | yes |
| `NoName` | `accept_and_trust` only: the sender has no name | yes |
| `NotRunning` | The Quick Share service is stopped | no |
| `InvalidArgs` | `AnswerTransfer` only: `answer` is none of the three words | not applicable |

After the last three, the user can still accept without trusting.

The `consent` value is a guard against stale prompts, not a secret: every client on the session bus can read it from `TransferUpdated` and answer with it ([architecture.md](architecture.md#consent-and-the-guard)).

### Wi-Fi upgrade errors

`RequestWifiUpgrade` fails with these errors; in all cases nothing changed. Only turning the setting on while it is off is ever refused for its requirements: turning it off, and turning it on while it is already on, never are.

| Error | From | Meaning |
|---|---|---|
| `io.github.the_beper.KuickShare1.Error.RequirementsBlocked` | `RequestWifiUpgrade` | The [requirements report](#wi-fi-requirements-report) proves that neither sending nor receiving can work on this computer now (both capabilities `unavailable`, confirmed by a check that started after the request). The message is human-readable |
| `org.freedesktop.DBus.Error.InvalidArgs` | `RequestWifiUpgrade` | The firewall consent was asked for without turning the upgrade on (`(false, true)`) |

One direction usable, or something that could not be checked, is not an error: the setting is saved and the shell shows a warning.

### Trust errors

`TrustNetwork` fails with these errors. The message is the core's English sentence; the shell shows its own translated one for the five names under `io.github.the_beper.KuickShare1.Error`.

| Error | Meaning | Left changed |
|---|---|---|
| `io.github.the_beper.KuickShare1.Error.NetworkChanged` | `uuid` is not the current network's, or there is none: no network to judge, or a hotspot or temporary link | nothing |
| `io.github.the_beper.KuickShare1.Error.NoPassword` | `true` for an open Wi-Fi network (no key, or Enhanced Open), which anyone can set up under the same name, or a WEP one, static or dynamic (`key-mgmt` `none` or `ieee8021x`), whose keys can be broken | nothing |
| `io.github.the_beper.KuickShare1.Error.Busy` | `true` with `StaticPort` `0` while a transfer runs: fixing the port would restart sharing | nothing |
| `io.github.the_beper.KuickShare1.Error.FirewallDenied` | polkit, or the user at its prompt, refused a change of firewalld, or the read of the saved zone before it, which needs the same action (`org.fedoraproject.FirewallD1.config`) | a port fixed by the call and the rules added before the refusal (recorded); the profile is untouched |
| `io.github.the_beper.KuickShare1.Error.ProfileDenied` | polkit, or the user at its prompt, refused writing the profile | the rules, recorded, in `home`, where every network already in that zone gets them |
| `org.freedesktop.DBus.Error.InvalidArgs` | A profile NetworkManager does not keep (flagged volatile or external; an unsaved or generated one is saved to disk by `Update2`) or a `kuickshare-*` one; or `true` while `home` is the firewall's default zone, where every network without a zone of its own would accept transfers | nothing |
| `org.freedesktop.DBus.Error.Failed` | Anything else: no answer within 100 s, `settings.json` cannot be written (checked before a port is fixed and before each new rule is looked up in the saved zone), no free port in 29400-29449, a fixed `StaticPort` the service could not bind at start (`port` of `LanReceive` differs), a read or a change that failed; a saved rule left by a failed runtime add whose undo failed too stays recorded | what was done before the failure; `LanReceive` shows the result |

## Properties

All properties are read-write except `VisibleUntil`, `WifiUpgrade`, `InsecureHotspotAllowed`, `TrustedDevicesReset`, `TransferBusy`, `LanReceive` and `Version`. Persisted ones are saved to `~/.config/kuickshare/settings.json` (JSON keys in snake case, e.g. `history_keep_days`); a partial or missing file falls back to the defaults, an unparsable one is moved to `settings.json.bak`.

| Property | Type | Default | Persisted | Effect and errors |
|---|---|---|---|---|
| `DeviceName` | `s` | machine hostname (`Unknown device` if unreadable) | yes | Name shown to other devices. Trimmed and cut to 64 bytes (at a character boundary); empty restores the default. Restarts sharing; fails during a transfer. A value equal to the current one does nothing |
| `DownloadDir` | `s` | `""` (the library default, the XDG download directory) | yes | Trimmed; created if missing (fails if it cannot be). Applied immediately, no restart |
| `StaticPort` | `u` | `0` (random port at each start) | yes | `0` or 1024-65535, else an error. Restarts sharing; fails during a transfer, or if the port cannot be bound (settings go back to the previous value). `LanReceive` is read again for the new port before the write returns. After a change, in a task of its own, the firewall rules KuickShare recorded move to a new fixed port (opened first in every zone with a recorded rule, 47891's included) and are removed with `0`, 47891's included; one that cannot be moved is logged and stays recorded, and is retried later ([when](architecture.md#ports-and-retries)). When the service starts, or restarts for another setting, a fixed port that cannot be bound (in use, or not allowed) gives a random one and a warning in the log; `port` of `LanReceive` then differs from this value, the shell shows a warning and disables Trust, and `TrustNetwork` fails. `TrustNetwork` sets it when it is `0` |
| `LanReceive` | `a{ss}` | `state` `none`, `port` `0` | no | Read-only. Whether devices on the LAN can send to this computer, as read without a prompt: see [LanReceive](#lanreceive). Read again when the service starts or restarts, 1 s after NetworkManager or firewalld last announced a change, after the rules moved, and before `TrustNetwork`, a `StaticPort` write and `ResetSettings` return; not while a hotspot, a join or a LAN offer of KuickShare holds the link, so a reply given then carries the earlier value, and the read follows once the link is free. Announced with `PropertiesChanged` when it changes |
| `Visible` | `b` | `true` | yes | Visible to nearby devices. The effective state is `(Visible or a temporary visibility) and not Suspended` |
| `VisibleUntil` | `x` | `0` | no | Unix seconds when the temporary visibility from `MakeVisibleFor` ends; `0` when none is active. Read-only, not persisted. The window keeps running while `Suspended` |
| `Suspended` | `b` | `false` | no | Hides the computer without changing `Visible`. The core sets it while Do Not Disturb is on and `HideWhenDnd` too |
| `HideWhenDnd` | `b` | `true` | yes | Applied by the core's own watch of the notification service: it sets `Suspended` while Do Not Disturb is on |
| `WindowOpen` | `b` | `false` | no | The shell sets it while its window shows. The core keeps the end-of-transfer notifications off then: they would sit behind the window's toast. The core sets it back to `false` when the shell (`org.kde.kuickshare`) leaves the bus |
| `TransferBusy` | `b` | `false` | no | Read-only. `true` while a transfer is running, starting (a send still scanning or dialing) or waiting for its consent. The shell reads it right before it asks to quit: a window started later knows nothing of the transfers already running |
| `Version` | `s` | the package version | no | Read-only. A shell of another version quits an idle core that reports a different one (see [who starts whom](architecture.md#who-starts-whom)) |
| `HistoryEnabled` | `b` | `true` | yes | Off: new transfers are not recorded (`history_uid` stays 0); entries already saved stay |
| `HistoryKeepDays` | `u` | `0` (keep for ever) | yes | Entries older than this are deleted, immediately and each time the history is read or written |
| `HideHistoryFilters` | `b` | `false` | yes | Stored only; the shell hides the search filters of the history list |
| `TrayIcon` | `b` | `true` | yes | Whether the service shows the tray item at all (the shell's "Keep running in the background" switch); off keeps the item Passive |
| `DolphinIntegration` | `b` | `true` | yes | Stored only; the shell adds or removes the Dolphin entry |
| `TrustedDevicesEnabled` | `b` | `true` | yes | Whether the [always-accepted list](#always-accepted-devices) is honoured |
| `WifiUpgrade` | `b` | `false` | yes | Read-only. Whether transfers may move to a temporary Wi-Fi hotspot (see [Wi-Fi upgrade](wifi-direct.md)); needs NetworkManager. It changes only through `RequestWifiUpgrade` and `ResetSettings` ([errors](#wi-fi-upgrade-errors)); a `Set` fails with `org.freedesktop.DBus.Error.UnknownProperty` and changes nothing |
| `WifiAutoJoin` | `b` | `false` | yes | Join a Wi-Fi network shared by a phone without asking first. When on, the desktop joins a finished inbound Wi-Fi transfer through the same path as `JoinNetwork` and shows a "Wi-Fi Network Joined" or "Could Not Join Wi-Fi" notification; a failure leaves the credentials stored for `JoinNetwork`. Off by default: joining replaces the current Wi-Fi connection |
| `InsecureHotspotAllowed` | `b` | `false` | no | Read-only. The user allowed the hotspot an open firewall zone for this session (see `RequestWifiUpgrade`). Never saved: `false` after every start, and after `ResetSettings` or any `RequestWifiUpgrade` without the consent |
| `TrustedDevicesReset` | `b` | `false` | yes | Read-only. `true` from the start after an upgrade that deleted the trusted devices of an older version (once, only if there were any: they were recognised by name and address alone, which can be copied), until `AcknowledgeTrustedDevicesReset`. Kept in `settings.json`, so a restart before the user saw the notice does not lose it |

`ResetSettings` emits `PropertiesChanged` for every property it resets *(not run against a real client)*.

### LanReceive

The network judged is the one a LAN upgrade would be offered on: an activated Ethernet or Wi-Fi device with a private IPv4 address (the rule is under LAN sessions in [wifi-direct.md](wifi-direct.md#behaviour)). The zone is read from firewalld only after polkit says `org.fedoraproject.FirewallD1.info` and `org.fedoraproject.FirewallD1.config.info` need no prompt, and each read is bounded at 5 s. All six keys are always there.

| Key | Meaning |
|---|---|
| `state` | One of the states below |
| `network` | Name of the NetworkManager profile (`connection.id`), plain text: control and invisible format characters and `<` `>` removed, at most 64 characters. Empty with `none` |
| `uuid` | The profile's uuid, the argument of `TrustNetwork`. Empty with `none` |
| `zone` | The firewalld zone that applies to the device (the profile's own, else the default zone); empty when it was not read |
| `port` | The TCP port the service listens on, in decimal |
| `wired` | `true` for an Ethernet profile, which can serve every wired network the computer is plugged into; else `false` |

| `state` | Meaning |
|---|---|
| `none` | No network of the user's to judge: no network, several on different networks with the default route on none, a hotspot or temporary link of KuickShare, an access-point, ad-hoc or mesh profile, or the service is not running |
| `open` | The zone lets the port in: its target is `ACCEPT`, or a TCP port or range of its runtime settings holds the port. Services in the zone are not looked at |
| `port_closed` | The zone is not refused but does not let the port in |
| `undecided` | The zone is refused (`public`, `external`, `dmz`, `block`, `drop`) and the profile names no zone of its own: the default zone applies |
| `untrusted` | The zone is refused and written in the profile |
| `no_firewalld` | firewalld is not running, or a Flatpak sandbox hides it. Another firewall is not looked at |
| `unknown` | polkit would ask before the zones can be read (`network` and `uuid` are set, and `TrustNetwork` may still be called), or a read failed or took more than 5 s |

More states may be added: treat an unknown one as `unknown`.

## Signals

| Signal | Signature | Emitted when |
|---|---|---|
| `TransferUpdated` | `(s id, a{sv} info)` | Every event of a transfer, in both directions; see [TransferUpdated](#transferupdated) |
| `DeviceFound` | `(s id, a{sv} info)` | A device is announced or announced again, and once more when the KuickShare check finishes; see [DeviceFound](#devicefound) |
| `DeviceLost` | `(s id)` | A device has not been seen for 4 seconds after it disappeared (for Bluetooth: after a scan window no longer saw it). Android changes its announced name every few seconds, so this grace period hides the lost/found flicker. Also sent at once for a LAN entry replaced by a new announcement with the same address, name and type (a restarted app), and by `ScanBluetooth` for an entry that no longer answers |
| `PairingCode` | `(s code, s peer)` | A pairing needs confirmation. `code` is 8 digits formatted `1234 5678`, derived from the handshake; compare it with the other screen, then call `ConfirmPairing` |
| `PairingFinished` | `(b ok, s peer, s message)` | A pairing ended. `message` is empty on success |
| `TrustedChanged` | `()` | The paired computers list changed (pairing completed or `Unpair`) |
| `WifiUpgradeBlocked` | `(s reason)` | The transfer stays on its first channel (Bluetooth, very slow). `reason`: `firewall_denied` (firewalld is running but refused to open the port of the computer's hotspot, or failed in another way), `firewall_missing` (firewalld is not running or not reachable), or `wifi_in_use` (the hotspot, or joining the phone's network for a send, would replace the computer's Wi-Fi connection: [Trusted Wi-Fi](wifi-direct.md#requirements)). More codes may be added, so treat an unknown one as a refusal. The first two are not emitted when the session consent let the hotspot start in an open zone; the shell offers that consent in a box ([wifi-direct.md](wifi-direct.md#requirements)), not for `wifi_in_use`, which no consent changes |
| `WifiRequirementsChanged` | `(s report_json)` | A check of `WifiRequirements` ended with a different result: the capabilities, the rows, `packaging`, `core_version` or `ttl_ms` differ from the previous report; the time of the check does not count, so a repeat of the same result is silent. `report_json` is the same document `WifiRequirements` returns. A check starts by itself, after a pause, when a service the report looks at appears or vanishes, a Bluetooth or Wi-Fi state changes, or the hotspot or firewall showed how they work ([what triggers it](wifi-direct.md#when-the-report-is-refreshed)). Not emitted for the first report the core builds (whoever asked for it has it), and nothing refreshes before a first report was asked for, so a client that starts later reads the current one with `WifiRequirements` |

A restart of sharing (name, port, reset, `TrustNetwork` fixing a port) forgets the discovered devices without emitting `DeviceLost`; discovery continues if it was on.

### TransferUpdated

`info` is a fixed set of 16 keys. Later events of the same transfer often carry less than earlier ones (no device, no file names, zero sizes), so clients should keep the last non-empty value of each key.

| Key | Type | Meaning |
|---|---|---|
| `kind` | `s` | `inbound` or `outbound` |
| `state` | `s` | Library state name, see [Transfer states](#transfer-states); may be empty |
| `device` | `s` | Name of the other device; empty if not known yet |
| `pin` | `s` | Quick Share PIN to compare on both devices; empty if none |
| `preview` | `s` | Short description of the payload as the library gives it |
| `total_bytes` | `t` | Total size |
| `ack_bytes` | `t` | Bytes transferred so far |
| `payload_kind` | `s` | `Files`, `Text`, `Url` or `WiFi`; empty if not known yet |
| `files` | `s` | File names (inbound) or paths, one per line; empty for text |
| `saved_paths` | `s` | Inbound files, one path per line; empty otherwise. While receiving, the planned final paths (a name taken meanwhile still gets a number); a file that is complete has its real path, so `Finished` carries the real ones. The data of a file in progress is in a hidden folder next to them |
| `text` | `s` | Text or link; for `WiFi`, only the network name, never the password |
| `trusted` | `s` | Set when the transfer was accepted without asking: the paired computer's name, or the device name for an always-accepted device. Empty otherwise |
| `always_accepted` | `s` | Device name when the sender is on the always-accepted list; empty for a paired computer |
| `history_uid` | `t` | `uid` of the history entry written when the transfer ended; 0 on every other event and when the history is off |
| `consent` | `t` | Token of the consent that waits for an answer: the `consent` argument of `AnswerTransfer`. Non-zero while an inbound transfer is in `WaitingForUserConsent` and nobody has answered it; 0 otherwise, also when it was accepted automatically. A new transfer under a reused id gets a new token, so a prompt of the old one cannot answer it. Not a secret (see [Answer errors](#answer-errors)). Unlike the other keys, do not keep an older non-zero value: the latest event decides |
| `reason` | `s` | Why the library refused an incoming offer, empty otherwise; see [Refusal reasons](#refusal-reasons) |

#### Refusal reasons

The library checks an offer before the user is asked and refuses it with a reason; the sender is told with a protocol status (`UnsupportedAttachmentType` or `NotEnoughSpace`), the transfer ends and the codes below reach `reason`. More codes may be added. The limits are in [architecture.md](architecture.md#receive-limits).

| `reason` | Refused because |
|---|---|
| `bad_name` | A file name that cannot be saved as is (empty, `.`, `..`, over 255 bytes, `/`, `\`, control or invisible characters) |
| `too_many_files` | More files in one offer than the limit; the offer is refused whole, never cut short |
| `bad_size` | A negative declared size, or sizes whose sum overflows |
| `duplicate_id` | Two files with the same payload id |
| `not_enough_space` | The declared total plus the reserve does not fit in the free space of the download folder |
| `destination` | The download folder cannot be used: missing, not writable, or replaced since the offer |
| `unsupported` | The offer is not one of: files only, one text or link, one Wi-Fi network ([receive limits](architecture.md#receive-limits)) |

### DeviceFound

`info` has 7 keys: six strings and the boolean `pairing`. The same device is usually reported twice: first as announced, then again after the core has checked whether it runs KuickShare.

| Key | Type | Meaning |
|---|---|---|
| `name` | `s` | Advertised name |
| `ip` | `s` | Address; empty for Bluetooth |
| `port` | `s` | Quick Share port; empty for Bluetooth |
| `device_type` | `s` | `Unknown`, `Phone`, `Tablet` or `Laptop`; empty if not announced |
| `medium` | `s` | `lan` (mDNS) or `ble` (Bluetooth LE) |
| `trust` | `s` | `""` other device, `kuickshare` runs KuickShare, `trusted` paired with this computer (both sides). Only addresses on the local network (private, link-local, loopback, IPv6 ULA) are checked, each at most once every 20 seconds (the computers already known as KuickShare every 4 seconds while this computer's pairing window is open) |
| `pairing` | `b` | The other computer runs KuickShare and has its pairing window open. `false` for other devices and until the first check; `true` for a KuickShare computer whose version does not report it (the pairing attempt then says whether it was refused) |

## Transfer states

`state` is the library's state name. The states that end a transfer:

| State | Final | Meaning |
|---|---|---|
| `Finished` | yes | Completed. For received files only after every file has its declared size and was synced; a file that is not complete is removed instead |
| `Cancelled` | yes | Cancelled by either side |
| `Rejected` | yes | Declined |
| `Disconnected` | yes | Connection lost |
| `WaitingForUserConsent` | no | Inbound transfer waits for `AnswerTransfer`; `consent` is non-zero |
| `ReceivingFiles`, `SendingFiles` | no | Data is moving |
| `Initial`, `ReceivedConnectionRequest`, `SentUkeyServerInit`, `SentUkeyClientInit`, `SentUkeyClientFinish`, `SentPairedKeyEncryption`, `ReceivedUkeyClientFinish`, `SentConnectionResponse`, `SentPairedKeyResult`, `SentIntroduction`, `ReceivedPairedKeyResult` | no | Handshake steps of the protocol |

The library itself emits `Disconnected` for a send that fails before the transfer starts *(inferred from the library code, not reproduced)*. If a send hangs and no event comes for 40 seconds (`BLE_START_TIMEOUT`, `LAN_START_TIMEOUT` in `src/core/app.rs`), the core emits `Disconnected` for that id (outbound, no history entry).

Only the first final state of a transfer is recorded in the history. `Finished` can be followed by `Disconnected`; that second event has `history_uid` 0.

```mermaid
sequenceDiagram
    participant P as Phone
    participant C as Core
    participant S as Shell
    P->>C: connects, offers files
    C-->>S: TransferUpdated (inbound, handshake states)
    C-->>S: TransferUpdated (WaitingForUserConsent, pin, files)
    S->>C: AnswerTransfer(id, consent, "accept")
    C-->>S: TransferUpdated (ReceivingFiles, ack_bytes grows)
    C-->>S: TransferUpdated (Finished, history_uid)
    S->>C: RemoveHistory(history_uid) (optional)
```

## JSON results

### History

`History()` returns an array, newest first. The file is `~/.local/share/kuickshare/history.json`.

```json
[{"uid":1760795000123,"time":1760795000,"kind":"inbound","state":"Finished","device":"Pixel","payload_kind":"Files","files":["a.jpg"],"text":"","total_bytes":482113,"trusted":false}]
```

| Field | Type | Meaning |
|---|---|---|
| `uid` | number | Identifier: Unix time in milliseconds, made unique. Entries saved before it existed get one derived from `time` |
| `time` | number | Unix time in seconds when the transfer ended |
| `kind` | string | `inbound` or `outbound` |
| `state` | string | Final state: `Finished`, `Cancelled`, `Rejected` or `Disconnected` |
| `device` | string | Name of the other device |
| `payload_kind` | string | `Files`, `Text`, `Url`, `WiFi` or empty |
| `files` | array of strings | At most 200 names kept |
| `text` | string | Text or link (at most 10 000 characters kept), or the Wi-Fi network name |
| `total_bytes` | number | Size |
| `trusted` | boolean | Accepted without asking (paired computer or always-accepted device) |

### Paired computers

`TrustedDevices()`; stored in `~/.local/share/kuickshare/peers.json`.

```json
[{"name":"desk","fingerprint":"9f2c...","public_key":"04ab...","paired_at":1760795000}]
```

| Field | Type | Meaning |
|---|---|---|
| `name` | string | Name the other computer had when pairing |
| `fingerprint` | string | SHA-256 of the public key, hex; the argument of `Unpair` |
| `public_key` | string | Hex |
| `paired_at` | number | Unix time in seconds |

### Always-accepted devices

`AllowedDevices()`; stored in `settings.json` as `allowed_devices`.

```json
[{"name":"Pixel","mac":"aa:bb:cc:dd:ee:01"}]
```

| Field | Type | Meaning |
|---|---|---|
| `name` | string | Advertised device name |
| `mac` | string | Lowercase, colon separated; read from `/proc/net/arp` |

An incoming transfer is accepted without asking only if `TrustedDevicesEnabled` is on and both the advertised name and the MAC the kernel has for the sender's address, read once when the prompt opened, match an entry. A different MAC, an unknown MAC (other network, IPv6) or an empty name means the user is asked as usual. No signal is emitted when the list changes. Name and MAC can be copied by anyone on the same network ([architecture.md](architecture.md#trusted-devices-by-name-and-mac)); the lists of older versions were deleted once for that reason (`TrustedDevicesReset`).

### Wi-Fi requirements report

`WifiRequirements()` and `WifiRequirementsChanged` carry one JSON object, schema version 1 (the field names are snake case). The meaning of each requirement and how its status is judged is in [wifi-direct.md](wifi-direct.md#checking-the-requirements); this is the shape. Shortened example, a real report lists every row:

```json
{"schema_version":1,"generated_at_ms":1760795000123,"ttl_ms":30000,"packaging":"native","core_version":"1.0.0","capabilities":{"sending":"available","receiving":"degraded","join_network":"available"},"requirements":[{"id":"wifi.dhcp","status":"warning","category":"critical","reason_code":"not_found","details":"dnsmasq","device":null,"verification":"dnsmasq at the standard paths (not looked for in a Flatpak), or a hotspot that started this session","affects":["receiving"]}]}
```

| Field | Type | Meaning |
|---|---|---|
| `schema_version` | number | `1`. A change that old readers cannot ignore raises it; a reader should refuse another value |
| `generated_at_ms` | number | Wall clock of the core when the check ended, milliseconds since the Unix epoch. Not an order: it can go back if the clock does |
| `ttl_ms` | number | How long the core serves this report from its cache, in milliseconds (see `WifiRequirements`); readers take it as the time after which the report is out of date |
| `packaging` | string | `flatpak`, `appimage` or `native`: how the daemon is installed, which decides which sandbox rows exist |
| `core_version` | string | Version of the daemon |
| `capabilities` | object | `sending`, `receiving`, `join_network`, each `available`, `degraded` (works with a limit), `unavailable` or `unknown` |
| `requirements` | array | The rows, in a fixed order (BlueZ, NetworkManager, Wi-Fi, firewall, sandbox) |

A row:

| Field | Type | Meaning |
|---|---|---|
| `id` | string | Stable id such as `bluez.adapter`; the list is in [wifi-direct.md](wifi-direct.md#the-requirements) |
| `status` | string | `ready`, `warning`, `blocked` or `unknown`. `checking` is accepted by readers but the core never emits it |
| `category` | string | `critical`, `warning`, `security` or `info`: how much the row weighs in the capabilities |
| `reason_code` | string | Stable code such as `rfkill_blocked`; `ok` (or another success word such as `binary_present`) for a ready row. More codes may be added: treat an unknown one as "no more information" |
| `details` | string | Fixed words, numbers and version strings (for example `network-control=auth`); possibly empty |
| `device` | string or `null` | An interface or adapter name only |
| `verification` | string | How the row was checked, in fixed words |
| `affects` | array of strings | The capabilities the row feeds: `sending`, `receiving`, `join_network`; empty for a row that feeds none. An `info` row lists the capability it is about but feeds none |

Limits, kept by the core when it writes and checked again by the shell when it reads: at most 64 rows and 64 KiB for the document (the shell treats more of either as an unreadable report); `details` and `verification` at most 200 characters, `device` at most 32 (the shell cuts longer text). The core removes control characters, invisible format characters and `<` `>` from the text fields. `details` and `device` never carry SSIDs, MAC addresses, IP addresses, passwords or names of remote devices; an interface name that contains a run of twelve or more hexadecimal digits (such as `wlx` followed by a MAC address) has the run replaced by an ellipsis.

## Behaviour

| Topic | Behaviour |
|---|---|
| Consent | Every way of answering an incoming transfer (`AnswerTransfer`, the automatic accepts, the timeout) goes through one book in the core; each consent has a token, a deadline, and the name, address and MAC address seen when it opened, and is answered once. A transfer nobody answers is declined ([consent timeout](architecture.md#consent-and-the-guard)); too many waiting at once (in all, from one address, or over the network) are declined at once |
| Unsafe file names | An inbound transfer with an empty name, `.`, `..`, a name over 255 bytes, or a name with `/`, `\`, control characters or invisible text-direction characters is declined before anything can accept it, whatever the trust rules say; the zero-width joiners U+200C and U+200D are allowed. The core and the library apply the same rule. No error reaches the caller; the transfer ends like a decline |
| Offers the library refuses | More than the allowed files, bad sizes, not enough free space and the like are refused before the user is asked; `reason` says why ([Refusal reasons](#refusal-reasons)) |
| Unpair | A paired computer's announced intent, not yet used, is void after `Unpair` |
| Settings that restart sharing | `DeviceName`, `StaticPort` and `ResetSettings` stop and rebuild the service; discovered devices are forgotten, discovery resumes if it was on. They fail with `Wait for the current transfer to finish before changing this setting` while a transfer is in flight or a send is still starting (choosing its route, or queued and not yet heard from). At the restart, and at exit, each transfer that had not ended gets a final `Disconnected` and no history entry |
| Stale transfers | A transfer with no event for 600 seconds counts as over when checking the previous point, so a lost final event cannot block those settings for ever. Such a transfer never reaches the history |
| Failed restart | The previous settings are restored and the service is started again with them |
| History limits | 200 file names and 10 000 text characters per entry; the newest 1000 entries; entries older than `HistoryKeepDays` days are removed when the history is read, written, or the property changes |
| Automatic acceptance | Paired computers (announced over the trust port) and always-accepted devices are accepted by the core itself, through the same consent book, and the event carries `trusted` |

### Pairing and the trust port

Pairing and paired-computer checks use a separate fixed TCP port (see [architecture.md](architecture.md#paired-computers)), Noise XX channel. If it cannot be bound, the core logs a warning and keeps working without paired computers.

| Rule | Value |
|---|---|
| One pairing at a time | A second attempt while one is waiting is refused with `Another pairing is in progress` and no `PairingFinished` is emitted for it |
| Code confirmation | `Nobody confirmed the code in time` when the time runs out |
| Pairing window | Opened by `SetPairing(true)`; the other computer must also have a non-empty name |
| Times and limits | See [Limits on the trust port](architecture.md#limits-on-the-trust-port) |

## How the shell uses it

The core owns the desktop legs (tray, notifications, Do Not Disturb), so the shell uses little of the interface (`src/shell/corebridge.cpp`):

- Start and connection: starts `kuickshared` detached (through the Flatpak portal or `startDetached`), watches the bus name for owner changes, reads all properties and the three JSON lists when the core appears, and subscribes to all the signals. Its `Start service` button kills a stuck core by its pid file and starts a new one, and whole-app quits end with a `Quit` call.
- Transfers: the Transfers page rows and the toast use `AnswerTransfer` with the `consent` of the latest event, and get `answerRefused`/`answerNotApplied` back when an answer cannot apply. It calls `HistorySize` after a transfer ends to warn about a big history.
- Notices and boxes: shows the `TrustedDevicesReset` notice until `AcknowledgeTrustedDevicesReset`, and a box on `WifiUpgradeBlocked` that offers the session consent through `RequestWifiUpgrade` (not for `wifi_in_use`).
- Receiving on the network: follows `LanReceive` through `PropertiesChanged` (a box for `undecided` and `port_closed`, a row in Preferences, Trust disabled while `port` differs from a non-zero `StaticPort`) and calls `TrustNetwork` ([shell side](architecture.md#inside-the-shell)).
- Wi-Fi requirements: asks `WifiRequirements` without `force_refresh` when the Preferences page opens or the core appears, after a change of the switch, and when the requirements dialog opens with no report or an out-of-date one; with it on the dialog's Refresh button. It applies `WifiRequirementsChanged` at once, reads the document with its own limits, never judges the services itself, and treats `RequirementsBlocked` as a refusal of the switch.
- Other: reloads the paired computers on `TrustedChanged`, sets `WindowOpen` while the window shows, and stops discovery 30 seconds after the Send page is left.

The prompts, the notices and the Do Not Disturb state are handled inside the core (see the [process model](architecture.md#process-model)); the shell only carries what a user reads and clicks in its own window.

## Guaranteed by tests

`tests/core/dbus_api.rs` runs the daemon on a private bus and checks:

- default values of `Visible`, `HistoryEnabled`, `TrayIcon`, `DolphinIntegration`, `TrustedDevicesEnabled`, `WifiUpgrade`, `WifiAutoJoin`, `HistoryKeepDays`, `HideHistoryFilters`, and that `History` and `AllowedDevices` start as `[]`
- history and integration properties take effect and are written to `settings.json`
- `ResetSettings` restores defaults, including a renamed device and `Visible`
- history retention removes old entries from the answer and from the file; `HistorySize`, `RemoveHistory` and `ClearHistory` work; entries without `uid` get one
- `ForgetAllowed` accepts an unknown entry; `Accept`, `Decline` and `AllowDevice` fail as unknown methods; a write to `WifiUpgrade` fails and changes nothing
- `JoinNetwork` fails for a transfer id without stored credentials
- against fake NetworkManager, firewalld and polkit services: `LanReceive` is read in the background with polkit checks that cannot prompt and no write; `TrustNetwork` with another `uuid` fails with `NetworkChanged` and changes nothing; with the current one it fixes a port, adds both ports to `home`, writes `home` with `Update2` and records both rules in `settings.json`; `LanReceive` is still `undecided` when the call returns, and becomes `open` in `home` after the fake firewalld emits `ZoneOfInterfaceChanged`
- a `StaticPort` write returns with `port` of `LanReceive` already on the new port
- the live introspection of the interface equals the committed XML (members and their order, argument names, signatures, access, annotations); a mismatch names the first differing line and the command that rewrites the file

`ScanBluetooth` and the refusal of `ble:` ids for pairing and sending are checked, but the tests cannot do Bluetooth. Transfers, discovery and pairing are not exercised through D-Bus by these tests; pairing has loopback tests in `src/core/trust.rs`.

`tests/ci/test_shell_dbus_contract.py` reads the shell's C++ (`corebridge.cpp`, `corebridge.h`, `instance.cpp`, `transfermodel.cpp`), the QML that calls `transfers.info()` and this page as text and checks that:

- every method called, property read or written and signal connected is in the XML as that kind of member
- written properties are `readwrite`, and a `setRemoteProperty` value for a `u`, `x` or `t` property is wrapped in `quint32`, `qint64` or `quint64` (the core refuses the `i` QtDBus sends for a plain int)
- every call passes as many arguments as the method takes; their types are not checked
- the slot of a connected signal takes the signal's arguments, with the same types
- the keys `CoreBridge`, `TransferModel` and the QML take from the `a{sv}` of `TransferUpdated` and `DeviceFound` are in `src/core/dbus-payloads.txt` (`time`, which the shell adds to a row itself, aside), and the tables of [TransferUpdated](#transferupdated) and [DeviceFound](#devicefound) list exactly its keys and types

The test also fails on the name of an interface member written in a form it does not know, so a new form is added to it, and on any `QStringLiteral` of lowercase letters and underscores in `TransferModel`, `onTransferUpdated` or `onDeviceFound` that is neither a payload key nor a value it declares.

A test in `src/core/dbus.rs` keeps `src/core/dbus-payloads.txt` equal to the keys and types the core puts in the two payloads.

`tests/shell/corebridge_contract_test.cpp` runs `CoreBridge` against a fake core built from the same XML, which fails the test on an unknown member, on a call whose argument types differ from the XML (the static check above counts arguments, not types), and on a Set with another type or of a read-only property. It also checks what the shell does with the replies, errors and signals the fake sends, and that the payloads its fake sends (`thePayloadsAreTheCores`) have exactly the keys and types of `src/core/dbus-payloads.txt`.

`tests/shell/corebridge_daemon_test.cpp` runs `CoreBridge` against the real daemon and checks that the JSON of `History`, `TrustedDevices`, `AllowedDevices` and `WifiRequirements`, the `a{ss}` of `LanReceive` (without a system bus, so only its types and a state that offers nothing) and the error names of `AnswerTransfer` are what the shell parses and classifies, and that the core accepts every property write of the bridge. The error names of `TrustNetwork` are checked in `src/core/dbus.rs` and, on the shell's side, against the fake core. The values of the `a{sv}` payloads of `TransferUpdated` and `DeviceFound` are not checked against the daemon, which only sends them for a phone or a peer on the network; their keys and types are checked against the code that builds them, through `src/core/dbus-payloads.txt`, as described above.
