# Wi-Fi upgrade (transfers without a shared network)

> [!WARNING]
> Experimental and off by default (`WifiUpgrade`, Settings → Wi-Fi Direct). Tested only with a Pixel 7 and a Galaxy A55 (Samsung Quick Share, Android 16) on MT7922 adapters, and over the LAN with Quick Share for Windows; see [Verified](#verified) and [Limits and unverified](#limits-and-unverified). *(inferred)* marks a cause or claim taken from logs and code, not reproduced. Problems and fixes are welcome as issues and pull requests.

## Contents

- [What it does](#what-it-does)
- [Requirements](#requirements)
- [Checking the requirements](#checking-the-requirements)
- [Behaviour](#behaviour)
- [Timings and timeouts](#timings-and-timeouts)
- [Sending over GATT](#sending-over-gatt)
- [Known behaviours](#known-behaviours)
- [Verified](#verified)
- [Limits and unverified](#limits-and-unverified)
- [Why not a P2P group](#why-not-a-p2p-group)
- [Testing](#testing)
- [References](#references)

## What it does

Quick Share starts on a cheap medium and can switch to a faster one (the *bandwidth upgrade*). With the setting on, a phone with Wi-Fi off and the computer find each other over Bluetooth Low Energy (BLE), start the transfer there and move it to a Wi-Fi link. If any step fails the transfer stays on the first channel.

| Direction | Who hosts the Wi-Fi | KuickShare does |
|---|---|---|
| Receiving from a phone | Existing LAN when the BLE peer explicitly allows `WIFI_LAN`; otherwise KuickShare | Offers the current LAN address and ephemeral TCP port if available, without disconnecting Wi-Fi; for a text or link while the user is still deciding, so a tiny payload does not have to start over BLE. Otherwise starts a hotspot (NetworkManager serves DHCP) when the peer permits `WIFI_HOTSPOT`, unless it would replace a Wi-Fi connection in a trusted zone ([Trusted Wi-Fi](#requirements)). The LAN handover was verified with a Pixel 7 only ([Verified](#verified)) |
| Sending to a phone | The phone | Scans for the phone, connects over BLE (L2CAP, or GATT if no PSM or the L2CAP dial fails), joins the Wi-Fi Direct group or hotspot the phone offers as a normal WPA2 client and continues there |

```mermaid
sequenceDiagram
    participant P as Phone
    participant C as KuickShare
    P->>C: Session on the first medium (UKEY2, accept)
    alt Existing LAN and peer allows WIFI_LAN
        C->>P: UPGRADE_PATH_AVAILABLE (WIFI_LAN, ip, port)
        P->>C: TCP connect, CLIENT_INTRODUCTION
    else Hotspot permitted by peer
        C->>P: UPGRADE_PATH_AVAILABLE (WIFI_HOTSPOT, ssid, password, port, gateway)
        P->>C: Joins the hotspot, TCP connect, CLIENT_INTRODUCTION
    end
    C->>P: CLIENT_INTRODUCTION_ACK
    Note over P,C: LAST_WRITE, SAFE_TO_CLOSE on the first channel
    P->>C: Payloads on the new channel, same keys and counters
```

| Part | Where |
|---|---|
| Protocol: frames, hand-over state machine, timeouts, `WifiLink` trait | `third_party/rqs_lib/src/upgrade.rs`, handlers in `hdl/inbound.rs` and `hdl/outbound.rs` (see [THIRD_PARTY.md](../THIRD_PARTY.md)) |
| BLE receiver: `0xFEF3` advertisement, GATT "weave" service, bridge to a receive session | `third_party/rqs_lib/src/hdl/ble_receiver/` |
| BLE sender: windowed scan, L2CAP and GATT dial, central bridges | `hdl/ble_scan.rs`, `hdl/ble_send/` |
| Bluetooth devices in the app: `ble:` ids, `ScanBluetooth`, Send page | `src/core/app.rs`, `src/core/dbus.rs`, `src/shell/` (see [D-Bus API](dbus-api.md)) |
| NetworkManager backend (`NmLink`): volatile hotspot and join profiles, 5 GHz capability, existing-LAN port/zone handling and the guard that keeps a trusted Wi-Fi connection, over D-Bus | `src/core/link.rs` |
| Setting | `wifi_upgrade` in `settings.json`, D-Bus property `WifiUpgrade` (read-only); `RequestWifiUpgrade` sets it together with the firewall consent of the session (see [D-Bus API](dbus-api.md)) |

## Requirements

| Item | Detail |
|---|---|
| Network stack | NetworkManager with a Wi-Fi card that can run an access point; the `dnsmasq` package on the host (NetworkManager starts it for the `shared` IPv4 method). The [requirements check](#checking-the-requirements) looks for the binary at the standard paths (not in a Flatpak, see [In a Flatpak](#in-a-flatpak)), but cannot tell whether NetworkManager will start it: if the hotspot does not activate, the log carries only NetworkManager's reason code (`connection was deactivated (NetworkManager reason code N)`); a missing `dnsmasq` as the cause of such a failure is *(inferred)* |
| Medium | Receiving over BLE: prefer `WIFI_LAN` (existing network, only with explicit peer support), else `WIFI_HOTSPOT` (we host, only if the peer permits it). Sending: `WIFI_DIRECT` or `WIFI_HOTSPOT` as the phone offers. A P2P group on our side is not used, see [below](#why-not-a-p2p-group) |
| Privileges | None |
| Firewall | Before NetworkManager is touched, the upgrade port (TCP, random per transfer) is opened in firewalld's `nm-shared` zone through its D-Bus API; it is closed at the end (it also expires after 300 s). The profile is put in that zone, which otherwise allows only DHCP, DNS, ssh and ICMP. There is no automatic fallback to another zone. If the port cannot be opened (firewalld not running, or polkit refuses `org.fedoraproject.FirewallD1.config`, the action firewalld's `addPort` requires; Fedora's polkit rule allows active local `wheel` users; any other firewalld error counts as a refusal and is logged) the hotspot is refused, nothing is changed in NetworkManager and the transfer stays on Bluetooth; the core emits `WifiUpgradeBlocked` with `firewall_denied` (firewalld refused) or `firewall_missing` (not running). Other firewalls (ufw, plain nftables) cannot be changed without root, so there the hotspot is always refused unless the user consents |
| Existing-LAN firewall | Unlike the hotspot, a LAN offer opens a TCP port in the offered interface's firewalld zone and changes no NetworkManager profile. In a zone that already lets the port in (Fedora Workstation's opens 1025-65535) firewalld refuses the rule with `ALREADY_ENABLED`: the LAN is offered without one, and nothing is removed afterwards (a rule of ours left by a crash looks the same and then expires after its 300 s). The listener is bound to the offered address (`ip:0`); the (zone, port) pair is recorded before the port is opened. The port is closed as soon as the introduced peer connects or the 10 s accept window ends; firewalld's 300 s expiry is only a backstop. The zones `public`, `external`, `dmz`, `block` and `drop` are refused (no port, no LAN offer, an info log); `home`, `FedoraWorkstation`, `work` and `trusted` are fine. This rule (`zone_trusted`) also decides the [receive state](usage.md#receiving-on-your-network) shown to the user and the Trusted Wi-Fi guard below; **Trust This Network…** moves a network to `home`. A refusal skips the LAN path and the hotspot may still be tried. Without firewalld a LAN listener can be offered but another firewall may block it *(inferred)* |
| Firewall consent | The user can allow an open zone for the rest of the session (`RequestWifiUpgrade(true, true)`, [D-Bus API](dbus-api.md#methods)); the shell asks when the setting is turned on while firewalld is not running (`FirewallManaged`) and after a `WifiUpgradeBlocked`. With it, a firewalld refusal puts the profile in the `trusted` zone (the phone reaches every service of the computer) and a missing firewalld leaves the zone to NetworkManager (another firewall may still block the phone). The consent is kept in memory only and does not survive a restart of the daemon and is revoked by `ResetSettings` and by any `RequestWifiUpgrade` without the consent, turning the upgrade off included; revoking it takes down a hotspot that already runs in an open zone (the transfer goes on over its first channel) |
| Wi-Fi on the host | A `WIFI_LAN` BLE upgrade leaves the current association untouched and uses a temporary firewall port (see above). Hotspot/join profiles are `volatile` and activated with `bind-activation=dbus-client` (`AddAndActivateConnection2`; the option exists since NetworkManager 1.16, the release that added the method, so there is no retry without it), so NetworkManager deactivates them when the daemon loses its long-lived D-Bus connection; what NetworkManager does after a crash (`kill -9`) and whether the previous Wi-Fi autoconnects is *(inferred)* until hand-tested. With one radio a hotspot or join still drops the normal connection while active, restored at normal transfer end, unless the guard below keeps it. The daemon also sweeps `kuickshare-*` profiles at start and stop |
| Trusted Wi-Fi | Before a hotspot (after the Wi-Fi device is picked, before its port is opened) and before joining the phone's network for a send (after its credentials are checked), the core reads the device's active connection. A Wi-Fi station profile of the user's (not `kuickshare-*`) whose zone, as firewalld applies it, is not refused is never replaced: nothing changes in NetworkManager or firewalld, the core emits `WifiUpgradeBlocked` with `wifi_in_use`, and the transfer stays on its first channel; the session consent does not change that. The zone is read only after polkit says that `org.fedoraproject.FirewallD1.info` (the action firewalld requires for the zone of an interface and for the default zone) needs no prompt. No firewalld, a prompt, a read error or no answer within 1 s (`STATION_CHECK_TIMEOUT`) keep the old way: the connection is replaced and restored. An idle radio, Ethernet, a refused zone and [Join network](usage.md#receiving) are not affected |
| Flatpak | The manifest grants `--system-talk-name` for NetworkManager and `org.fedoraproject.FirewallD1`, which do the privileged work on the host, so only `dnsmasq` is needed there; and for `org.freedesktop.PolicyKit1`, which the [requirements check](#in-a-flatpak) only asks, without interaction, whether firewalld will accept the port, the receive state and the Trusted Wi-Fi guard whether firewalld's zones can be read, and the [firewall rules](architecture.md#firewall-and-trusted-networks) whether firewalld can be changed. Sending over Bluetooth also needs `--allow=bluetooth` (the L2CAP socket). Receiving was verified in the sandbox, and sending was tried there by hand, including one send over Bluetooth (see [Verified](#verified)) |

## Checking the requirements

The core reads what the upgrade needs from the computer, judges it, and reports it as a list of requirements and three capabilities (the JSON is in [D-Bus API](dbus-api.md#wi-fi-requirements-report); the shell shows it in Preferences and in the "System requirements" dialog, see the [user guide](usage.md#checking-the-requirements)). All the judging is in the core (`src/core/requirements/`); the shell only renders. The check says what to expect, not what will happen: see [what is never verified](#what-is-never-verified).

### The capabilities

| Capability | Meaning |
|---|---|
| Sending | This computer can send to a phone: scan over Bluetooth, dial, and join the Wi-Fi the phone offers |
| Receiving | A phone can send to this computer: it advertises over Bluetooth and hosts the hotspot |
| Join network | This computer can join a Wi-Fi network received from a phone ([Join network](usage.md#receiving)); it does not depend on the upgrade setting |

Every requirement names the capabilities it feeds (`Affects` below) and has a category: `critical` for all of them except `bluez.l2cap` (`warning`), the firewall and sandbox rows (`security`), and `wifi.dhcp` in a Flatpak (`info`, see [In a Flatpak](#in-a-flatpak)). An `info` row feeds no capability. A capability is, from the rows that feed it:

| Capability | When |
|---|---|
| Unavailable | A critical row is Blocked |
| Unknown | No critical row is Blocked and one is Unknown |
| Limited (`degraded` on the bus) | Otherwise: any row is a Warning, or a row that is not critical is Blocked or Unknown |
| Available | None of the above |

So a missing service blocks only what needs it, a switch that could not be read never makes a capability Unavailable, and the firewall (a security row) can lower Receiving to Limited but never to Unavailable. A row whose dependency is not Ready is not checked (`skipped`).

### The requirements

Any row can also be Unknown for a generic reason: `timeout` (the call or the whole check ran out of time), `bus_unreachable` (no system bus), `malformed_reply`, `query_failed`, or `skipped`. Unknown never turns into Blocked: what could not be observed is not a verdict. The table lists the codes specific to a row (`reason_code`); `S`, `R`, `J` are Sending, Receiving, Join network.

| Id | What it checks | Affects | Ready | Warning | Blocked | Unknown (specific) |
|---|---|---|---|---|---|---|
| `bluez.service` | `org.bluez` has an owner | S R | Running | Installed, not running (`not_running_activatable`) | Not running (`not_running`); Flatpak may not talk to it (`sandbox_denied`) | |
| `bluez.adapter` | An adapter exists: `hci0`, else the first by name (the rule `bluer` uses in the runtime, copied by hand in `rules.rs`) | S R | One found | | None (`no_adapter`) | |
| `bluez.powered` | `Powered` and `PowerState` of that adapter | S R | On | Off (`powered_off`) | Blocked by rfkill (`rfkill_blocked`) | |
| `bluez.le` | `Roles` of the adapter | S R | Central or peripheral | | No LE role (`no_le_roles`) | BlueZ gives no roles (`roles_unreported`) |
| `bluez.advertising` | `LEAdvertisingManager1` of the adapter | R | Manager present, a free slot | No free slot (`no_free_slot`) | Adapter on, no manager (`unsupported`) | |
| `bluez.scanning` | `Roles` and `GetDiscoveryFilters` | S | Filters read | | Roles listed, none central (`no_central_role`) | BlueZ gives no filters (`filters_unreported`) |
| `bluez.transport` | `GattManager1` of the adapter | R | Present | | Adapter on, absent (`no_gatt_manager`) | |
| `bluez.l2cap` | The kernel lists the `L2CAP` protocol; in a Flatpak, the Bluetooth permission | S | Listed | Flatpak without Bluetooth (`sandbox_denied`) | | Not listed, or not readable (`kernel_unreported`) |
| `nm.service` | NetworkManager has an owner (its version goes in `details`) | S R J | Running | Installed, not running (`not_running_activatable`) | Not running (`not_running`); `sandbox_denied` | |
| `nm.networking` | `NetworkingEnabled` | S R J | On | | Off (`disabled`) | |
| `nm.wifi_enabled` | `WirelessEnabled` | S R J | On | | Off (`disabled`) | |
| `nm.hardware_enabled` | `WirelessHardwareEnabled` | S R J | On | | Hardware switch off (`switch_off`) | |
| `nm.device` | A Wi-Fi device exists, picked by [the shared rule](#the-wi-fi-device) | S R J | One found; with several Wi-Fi devices still Ready (`ok_first_of_many`) | | None (`no_wifi_device`) | |
| `nm.managed` | `Managed` of that device | S R J | Managed | | Not managed (`unmanaged`) | |
| `nm.firmware` | `FirmwareMissing` of that device | S R J | Present | | Missing (`firmware_missing`) | |
| `nm.driver` | `NmPluginMissing` and `State` of that device | S R J | Plugin present, state not "unavailable" | State "unavailable" while the radio is not switched off (`unavailable`; the state reason is in `details`) | Plugin missing (`plugin_missing`) | |
| `nm.permissions` | `GetPermissions` (no interaction): `network-control` and `settings.modify.system` | S R J | Both `yes` | Any is `auth` (`auth_required`) | Any is `no` (`denied`) | |
| `wifi.client` | Derived: the NetworkManager rows above, and in a Flatpak the network permission | S J | None of them Blocked or Unknown | | One is Blocked (`prerequisite_blocked`); Flatpak without network (`sandbox_no_network`) | One is Unknown (`prerequisite_uncertain`) |
| `wifi.ap` | `WirelessCapabilities` of the device and the `wifi.share.protected` permission | R | AP mode, WPA2 (CCMP and RSN), a band, share permission `yes` | No capability bits reported (`caps_unreported`); share permission `auth` (`share_auth_required`) | No AP mode (`no_ap_mode`), no WPA2 (`no_wpa2`), no 2.4 or 5 GHz (`no_band`, only when the adapter says the band bits are valid), share permission `no` (`share_denied`); `sandbox_no_network` | |
| `wifi.dhcp` | A `dnsmasq` executable at the standard paths (`DNSMASQ_PATHS` in `system.rs`), or a hotspot that started this session | R | Found (`binary_present`), or a hotspot started this session (`worked_this_session`) | Not found (`not_found`); NetworkManager reported that sharing failed to start (`shared_start_failed`, from its state reason 18 or 19 *(inferred from the NetworkManager headers, not checked against a running system)*) | | In a Flatpak (`sandbox_unobservable`, category `info`) |
| `firewall.integration` | firewalld, its zone list and what polkit says about changing it | R | See [below](#the-firewall-row) | | | |
| `sandbox.permissions` | `/.flatpak-info` (rows exist in a Flatpak only) | none | Everything needed is granted | Network, Bluetooth, or the talk permission for BlueZ, NetworkManager, firewalld or polkit is missing (`missing`, listed in `details`); the whole file system is visible (`filesystem_host`) | | File not readable |

The shell groups the rows by component (Bluetooth, NetworkManager, Wi-Fi adapter, dnsmasq, firewall, Flatpak permissions; `componentOf` in `src/shell/requirementsreport.h`) and gives each row that needs attention, and each Ready row with a note (a reason other than `ok`), a plain-language text and, where one helps, a command to copy (never run); the codes above are the stable part.

#### The firewall row

`firewall.integration` is the only row that reads firewalld and polkit. It is a security row, so it can only lower Receiving to Limited.

| Status | When |
|---|---|
| Ready | firewalld runs, polkit allows its change action without asking, and the zone `nm-shared` is in the zone list; or a port was opened this session ([session evidence](#session-evidence)) |
| Warning | firewalld is not running or not installed, so another firewall is not looked at either (`not_running`); a Flatpak that cannot talk to it (`sandbox_denied`); no `nm-shared` zone (`zone_missing`); polkit would ask for authentication (`permission_auth`); the user allowed an open zone for this session (`consent_given`) |
| Blocked | polkit denies the change (`permission_denied`); or the firewall refused the port in this session and no consent was given (`denied_this_session`) |
| Unknown | The permission cannot be verified (`permission_unverifiable`): polkit is not running or is hidden (a Flatpak without its talk permission), the call failed, or the zone list could not be read because the read action was not allowed without asking |

The polkit action ids are `org.fedoraproject.FirewallD1.config`, which firewalld's `addPort` requires, and `org.fedoraproject.FirewallD1.info`, which guards `getZones` *(inferred from firewalld 2.5.2's D-Bus server code; no test runs against a real firewalld)*. The zone list is read only when the `info` action is allowed without interaction, because the call could otherwise prompt.

### What is never verified

These stay Unknown or Warning, or are not in the report at all, whatever the rows say:

| Not verified | What the report does instead |
|---|---|
| That a hotspot really starts | `wifi.ap` Ready means the adapter reports AP mode and WPA2 and the permission is `yes`, not that NetworkManager brings one up. Only a hotspot that started this session is evidence, and it settles `wifi.dhcp` only |
| The outcome of an authentication | A permission of `auth` (NetworkManager or polkit) is a Warning: whether the user is asked, or succeeds, is not tried |
| Activatable services | A service that is installed but not running is a Warning; the check never starts it and does not know whether it would start |
| Radio and regulation | Only the adapter's capability bits are read: not the regulatory domain, DFS, or whether the channel the hotspot asks for is allowed |
| Firewalls other than firewalld | ufw or plain nftables are not looked at; without firewalld the row is a Warning and the hotspot is refused unless the user consents (see [Firewall](#requirements)) |
| End to end | Nothing here sends a byte to a phone; see [Verified](#verified) for what ran with real devices |

### Read-only

The probes only read, by construction (`src/core/requirements/system.rs`): `NameHasOwner` and `ListActivatableNames` on the bus; `Get` and `GetAll` of properties; BlueZ's `GetManagedObjects` and `GetDiscoveryFilters`; NetworkManager's `GetDevices`, each device's `DeviceType` and `GetPermissions`; firewalld's `getZones`; polkit's `CheckAuthorization`; and the files `/.flatpak-info`, `/proc/net/protocols` and the `dnsmasq` paths. They never start a scan, switch a radio, open a port, save a profile, or ask for credentials.

- Every call to a service other than the bus daemon carries `NoAutoStart`, so asking about BlueZ, NetworkManager, firewalld or polkit never starts one that is installed but stopped.
- polkit is asked only when it is running, with flags 0 (no interaction). The subject is the daemon's own bus name, the one firewalld checks when the runtime calls it, so the answer is the one the runtime will get *(inferred: same subject, not compared on a real system, in or out of a Flatpak)*.
- firewalld's `getZones` is called only when polkit allows its `info` action without asking (see [the firewall row](#the-firewall-row)).
- Each call is limited to 2 s and a whole check to 6 s ([D-Bus API](dbus-api.md#methods)).

This was tested against fake D-Bus services in the unit tests, not hand-tested with real BlueZ, NetworkManager, firewalld or polkit, and no test ran against a real adapter or phone. That these calls are harmless on a real system is therefore by reading the code, not observed.

### The Wi-Fi device

NetworkManager can list several devices. The runtime uses **the first device of type Wi-Fi** (type 2; Wi-Fi P2P does not count) in `GetDevices` order, for the hotspot and for joining a network alike, and the report judges the same device: the rule is one function, `select_wifi_device` in `src/core/link.rs`. With more than one Wi-Fi device the others are ignored (`nm.device` says `ok_first_of_many`). The runtime reads the device types one at a time and stops at the first Wi-Fi device, and a device whose type cannot be read is skipped. The report reads every type and does not skip: if one cannot be read, the rows that depend on the device are Unknown, never judged on a different device than the runtime would use.

### When the report is refreshed

The core keeps the last report and serves it while it is fresh ([D-Bus API](dbus-api.md#methods) for the time to live and the 2 s rule for forced calls). A watcher with its own system bus connection (`watch.rs`) drops the cache when something changes that a row depends on:

| Event | Source |
|---|---|
| A service appears or vanishes | `NameOwnerChanged` for BlueZ, NetworkManager, firewalld (not polkit) |
| An adapter, or its advertising or GATT manager, appears or goes | BlueZ's object manager (device objects, which come and go with every scan, are ignored) |
| An adapter changes `Powered`, `PowerState` or `Roles` | BlueZ property changes |
| A device is added or removed; a switch, `Managed`, `State`, `FirmwareMissing` or `NmPluginMissing` changes | NetworkManager signals and property changes |
| The runtime learned something by acting | [session evidence](#session-evidence) |

After the last event the core waits 1.5 s (so a burst counts once) and runs one check, at most one run caused by events every 5 s; a check that ends after a newer event is not trusted and is followed by another. A new report that says something different is announced with `WifiRequirementsChanged`. There is no polling, and nothing is refreshed before a first report was asked for. If the system bus cannot be reached the watcher ends quietly and the report is then refreshed only by requests.

### Session evidence

Some things only show when the runtime acts. The core keeps them in memory for the life of the daemon (never saved, gone at restart) and folds them into the rows they concern:

| Evidence | Effect |
|---|---|
| A hotspot came up | `wifi.dhcp` is Ready (`worked_this_session`), and stays so |
| A hotspot did not come up | `wifi.ap` adds "the last hotspot attempt failed" to its `details` (the status is unchanged), unless one came up before |
| firewalld opened the upgrade port | `firewall.integration` is Ready, also if firewalld stops later, until a later attempt is refused. It is a fact of this session, not a check |
| The firewall refused the port | `firewall.integration` is Blocked (`denied_this_session`) for `firewall_denied` or `firewall_missing`, unless the user gave the [consent](#requirements) or the row is Ready anyway |
| The user gave or took back the consent | `firewall.integration` is a Warning (`consent_given`) while it is given and the firewall would not be Ready |

### In a Flatpak

`packaging` is `flatpak` when `/.flatpak-info` exists, else `appimage` when `APPIMAGE` or `APPDIR` is set, else `native`. In a Flatpak:

- The sandbox rows come from `/.flatpak-info`: the network, Bluetooth and system-bus talk permissions the sandbox has, user overrides included *(inferred from the file's content as the code reads it, not compared with a real override)*. A missing permission turns the service row into `sandbox_denied` and `sandbox.permissions` into a Warning.
- `dnsmasq` cannot be looked for on the host: Flatpak reserves `/usr` and only `--filesystem=host-os` shows the host's (flatpak-metadata(5)), and the manifest does not ask for it. `wifi.dhcp` is Unknown (`sandbox_unobservable`) with category `info`, so it does not lower Receiving; the shell reads "Checked when the first hotspot starts", and the line under the switch says "Some items could not be checked" instead of "Everything Wi-Fi Direct needs is available". A hotspot that comes up makes it Ready; NetworkManager's sharing failure makes it a critical Warning (`shared_start_failed`).
- polkit is asked as in a native install, through `--system-talk-name=org.freedesktop.PolicyKit1`. An override that removes it hides the name *(inferred: how the proxy answers `NameHasOwner`, as for the other services; not tested in a sandbox)*: `firewall.integration` is then Unknown (`permission_unverifiable`) and `sandbox.permissions` names `polkit`.

### The gate on turning the setting on

Turning **Receive and send without a shared network** on (it was off) is judged from Sending and Receiving, by `policy.rs`; turning it off is always allowed, and so is writing `true` while it is on. The stored setting only changes through that write: a service disappearing never turns it off.

| Sending / Receiving | Verdict |
|---|---|
| Both Unavailable | Refused: `RequirementsBlocked` ([errors](dbus-api.md#wi-fi-upgrade-errors)). The refusal needs a check that started after the request, not an old cached report |
| Both Available | Allowed |
| Either Unknown | Allowed; the result is uncertain |
| Otherwise (one direction usable, or Limited) | Allowed |

The shell applies the same rule to the last report: while both are Unavailable the switch is off and disabled (a setting that is already on stays enabled, so it can be turned off). The line under it, **Check System Requirements…**, says when only one direction works or something could not be checked. It is a gate on what is proven, not a promise: "allowed" does not mean the transfer will work.

## Behaviour

| Topic | Behaviour |
|---|---|
| Discovery | Over the LAN as usual. The mDNS `n` record and the BLE advertisement carry the same endpoint info (version, one 16-byte identity, name): a phone merges the two mediums of an endpoint only then, and picks the LAN first; a different endpoint info makes it forget one medium *(inferred; not verified on a phone)*. For a phone that is not on the LAN, the BLE receiver advertises the computer (under its device name, visible to anything in range) while the setting is on and the device is visible; nothing is sent without consent |
| LAN sessions | A transfer that **starts** on LAN never upgrades. A transfer that starts over BLE offers the existing `WIFI_LAN` address only if the peer lists `WIFI_LAN`, NetworkManager reports an activated Ethernet (type 1) or Wi-Fi (type 2) device with a private IPv4 address, and the firewalld zone is allowed ([firewall](#requirements)); the default-route source is preferred only among those devices. An address on a /31 or /32 is not offered (no neighbour could be the phone), and devices on different networks with the default route on neither are not guessed between: no LAN offer, the hotspot instead, and a warning in the log. Without NetworkManager there is no LAN offer. A text or link is prepared on the existing LAN as soon as its offer arrives, before the user consents, because the payload follows the accept at once; a failed LAN offer is not followed by a hotspot. A file starts after the accept, so a declined transfer brings up no hotspot either. The handover is the same as for a hotspot and the network is not disconnected. Any LAN failure (no address, `host_lan` refused, error or timeout, the 10 s accept window `LAN_ACCEPT_TIMEOUT` ending, the peer's `UPGRADE_FAILURE`, 3 wrong introductions, i.e. well-formed frames with the wrong id or type) releases the LAN lease and offers the hotspot once if the peer allows it; if that also fails the session stays on BLE. That Android accepts a second `UPGRADE_PATH_AVAILABLE` after a failed one is *(inferred)*. The `WIFI_LAN` offer worked with a Pixel 7 ([Verified](#verified)); other phones are *(inferred)*. A phone seen on the LAN and over Bluetooth is listed once, on the LAN |
| BLE speed | About 5 KB/s: a transfer over BLE is only useful if the upgrade succeeds |
| Network loss | When NetworkManager reports that the last connection is gone, LAN devices are dropped at once and one Bluetooth scan runs (nothing happens if another connection stays up). When a network comes back, discovery restarts (the list is kept), because the mDNS library checks for new interfaces only every 5 s. Not tested with a phone; the Wi-Fi that KuickShare brings up itself also triggers the restart, which is harmless |
| LAN search | A phone seen only over Bluetooth makes the mDNS search restart every 5 s, up to 8 times, until its LAN entry shows up (it shares the 5 s limit with the send-time lookup below). The Bluetooth scan and the list are not touched. A running search also starts over on its own every 20 s: its repeat queries back off to an hour, which would list a device that joined the LAN, or whose answer was missed, late or never |
| Route choice | A send to a LAN device first probes its TCP port (timeout in [Timings](#timings-and-timeouts)). The probe, the library's resolve probe and the send all connect over the interface that holds the device's subnet, the socket pinned to it with `SO_BINDTODEVICE` (`rqs_lib::net::lan_connect`: never a point-to-point tunnel, a physical interface before a bridge on the same subnet), so a VPN that owns the route cannot take the LAN traffic *(inferred: the pick is tested on made-up interfaces and the pinned connect on the loopback device only, not on a real LAN with a VPN)*; a device on a routed subnet takes the default route. If the probe fails the entry is dropped (`DeviceLost`) and the send goes to the single `ble:` entry with the same name and device type. If none is known, a Bluetooth scan window is started (or the running one is used) and the send waits for that entry (Bluetooth lookup in Timings); if it is not seen, or more than one matches, it fails with "The device is not reachable". A send to a `ble:` entry goes over the LAN instead when exactly one LAN entry has the same name and device type and its probe succeeds. If none is known, the send asks the LAN once: it restarts the mDNS search (the list is kept; at most every 5 s, only while discovery runs) and waits up to 1.5 s for that entry, else it stays on Bluetooth. Every decision is logged at info (`send stays on Bluetooth: ...`) without device ids or names; the ids are in the debug lines, which the hand-test scripts enable. The `TransferUpdated` events carry the id the user picked, whichever route was used (`Core::redirects`), and Cancel is mapped back the same way |
| BLE advertisement | When an adapter reports too little advertising capacity for the full extended receiver record, the receiver advertises a compact legacy header and keeps the full record in GATT slot 0. The legacy header is chosen when BlueZ reports a capacity too small for the extended record; with an unknown capacity the extended record is tried first and one retry with the legacy header follows an `InvalidArguments` refusal *(inferred)*; if even the legacy header does not fit, it is an error. Of the header's byte 0 only the version (2, bits 7..5) is established. We emit `0x41` (version 2, not extended, one slot; from rquickshare PR #8). The captured vector starts with `0x55`; reading `0x10` as the extended flag and the low nibble as the slot count (5) reproduces it *(inferred)*. The `advert_hash` formula is taken from PR #8 and not confirmed against the capture *(inferred)*. A send (never a list scan) reads slot 0 and validates the full record before using the device; **known limit:** a legacy-only phone is missing from the device list *(inferred; needs legacy-controller and phone hand tests)* |
| Sending | To a phone in Receive mode (visibility Everyone), found by a short BLE scan (Send page and refresh button). The phone must show Quick Share's Receive screen. The sender announces `WIFI_HOTSPOT` and `WIFI_DIRECT` (the Pixel offered `WIFI_DIRECT` by itself), waits up to 10 s for the offer, and follows the unencrypted frames the phone uses after the upgrade (`supports_disabling_encryption`). A send that fails is reported at once with a notification that says what to check. The Send page cannot start another transfer while one is live |
| Receive screen | Seen on a Pixel 7 (Android 17, Play services 26.40.32) in `NearbySharing`: `FOREGROUND` (Receive open) advertises `allowGattConnections=true` and `allowBleL2capConnections=true`; `BACKGROUND` and `SCREEN_OFF` advertise both `false`, even with visibility Everyone set permanently. The Galaxy A55 stops advertising when no Quick Share screen is open and draws a new endpoint id (see [Known behaviours](#known-behaviours)) |
| Trusted devices | Not available over Bluetooth: trust is keyed on the sender's MAC read from its IP, which a BLE session lacks, and the phone's MAC on the Wi-Fi link is not the LAN one *(inferred)*. Every Bluetooth transfer asks for consent; the trust button is hidden and pairing is refused |
| Cancel by the user | Sends the sharing Cancel frame and a Disconnection (after completing a frame the cancel cut in the middle); with a phone at safe-to-disconnect level 1 or more the Disconnection asks for the handshake and its answer is read first, unless a frame from the phone was cut in the middle; then it closes the write side (FIN), waits for the phone to close, all within 2 s, and only then ends the session so the Wi-Fi link is released. |
| Cancel by the phone | A cancel or disconnection frame, or a closed socket, is noticed while we write (a frame is read concurrently with the send; tested in memory only). Payload acks read meanwhile are taken at once; other frames (keep-alive, upgrade) are kept, up to 32, and handled in order after the send; the upgrade finishes before the chunks start in the runs seen |
| Delivery confirmation | Both sides declare safe-to-disconnect level 6 in the connection response. With a peer at 6 or more, the receiver acks each file once it is synced (`PAYLOAD_ACK`; texts and links are not acked), and the sender reports a send as finished only when every file is acked: a disconnect first, the receiver refusing a file, or no acks within `ACK_WAIT`, fails it. Level 6 includes the levels below it: every chunk carries its index, which a phone at level 4 (auto-resume) needs, or it keeps only the first chunk of each file; and the session ends with the safe-to-disconnect handshake (our Disconnection asks for it, the answer is awaited up to 2 s), without which the phone takes the end for a lost link and tries to reconnect, for 5 s after its own cancel. Auto-reconnect and auto-resume themselves (levels 3 to 5) are not implemented. Ported from crQuickShare; the Pixel 7 declares level 4 (see [Verified](#verified)), so the acks never ran with a phone |
| Receiver at level 0 | Quick Share for Windows declares safe-to-disconnect level 0 (seen in the debug log of a send to it), so it takes no part in the handshake. After the last chunk of the files or the text the sender writes no Disconnection and waits for the receiver to close, as upstream's sender does (`OutgoingShareSession::DelayComplete` in google/nearby): the receiver's Disconnection, or the end of the stream between two frames, finishes the send; a payload it stops (CONTROL `PAYLOAD_ERROR` or `PAYLOAD_CANCELED`) or no close within `RECEIVER_CLOSE_WAIT` fails the send. Unlike upstream, which takes any disconnect for a completion, a reset or a stream cut inside a frame fails it too, since at level 0 nothing else confirms the delivery; the log says how the receiver closed. |

## Timings and timeouts

| What | Value | Note |
|---|---|---|
| BLE scan window | 15 s for the list, 12 s for a send | The Pixel sends its full advertisement only about every 10 s, so a shorter window can miss it. A send interrupts a running list scan |
| No-PSM shortcut | The phone is dialled over GATT at its first sighting | Applies if it was heard without a PSM, first at least 10 s before (so a Pixel's full advertisement would have come), within the last 5 minutes, and no PSM has shown up since. Otherwise the scan waits out its window. |
| First frame of a send | L2CAP: up to 15 s (`DIAL_TIMEOUT`); GATT: 22 s; at most the 40 s budget in all | L2CAP gets min(15 s, 40 s budget - elapsed - 2 s first-frame reserve). After a failed L2CAP dial GATT runs only if at least 22 s GATT dial + 2 s reserve remain; otherwise the L2CAP error is returned with a warning (`fallback skipped`). A known PSM with no time left for L2CAP logs a warning. Budget `BLE_START_BUDGET` (the watchdog `BLE_START_TIMEOUT` in `src/core/app.rs`), shell timer 60 s in `corebridge.cpp`, started when the send is asked for, before the route is chosen; the watchdog starts after it |
| Legacy advertisement read | At most 2 per scan window, once per address, only during a send; each bounded by min(7 s, time left in the window) | Never in a list scan, and never for an address that already gave a full `0x48` advertisement. The connection is closed also when the read is dropped (`DisconnectOnDrop` in `hdl/ble_disconnect.rs`). A compact header cannot be used as an endpoint until its full record passes validation; not tested on a legacy controller |
| GATT dial | 22 s in all, 10 s per `connect` (the Galaxy needed 5.8 s once) | If BlueZ drops the device object after a cancelled connect, the dial lists it again with a short discovery (up to 5 s). |
| Worst case of a send | Over 40 s if it waits for BlueZ to stop a discovery (up to 2 s) before the dial | The UI then reports a failure while the send may go on *(inferred from the code, not seen)* |
| LAN send: probe | 1.5 s (`PROBE_TIMEOUT`) | TCP connect before the send; a failure means the phone is gone |
| Bluetooth lookup after a failed LAN probe | Up to 3 s (`BLE_LOOKUP_TIMEOUT`, polled every 100 ms) | Only with the Wi-Fi upgrade on and no `ble:` entry known; ends early on a match or on several matches |
| LAN send: connect, handshake | 8 s, 20 s | Enforced by the library, which reports the failure; watchdog `LAN_START_TIMEOUT` 40 s in `src/core/app.rs` is only a safety net |
| mDNS resolve probe | 3 s | The library checks that a resolved device answers before listing it |
| Join to the phone's network | 4 attempts of 4.5 s of scan polling, hidden-SSID attempts from the third, budget 15 s | NetworkManager's temporary client profile pins band/channel when the peer supplies a recognized frequency. The initial visibility/hidden-SSID behavior is unchanged pending a hand test. See [first join fails](#known-behaviours) |
| Trusted Wi-Fi check | 1 s (`STATION_CHECK_TIMEOUT` in `src/core/link.rs`) | Before a hotspot or a join would replace the Wi-Fi connection ([Trusted Wi-Fi](#requirements)); with no answer by then the connection is replaced as before |
| Receive state read | 5 s (`LAN_RECEIVE_READ_BOUND` in `src/core/app.rs`), one read at a time | Past it `LanReceive` is `unknown` ([D-Bus API](dbus-api.md#lanreceive)) |
| Network settle | 1 s (`LAN_RECEIVE_SETTLE` in `src/core/app.rs`) | The receive state is read again once NetworkManager and firewalld have sent no signal for that long, since one change comes as several signals |
| First encrypted frame over BLE | Waits 200 ms | See [Known behaviours](#known-behaviours). |
| Write stall (file send) | 30 s | The user's cancel works at once; on an upgraded stream a phone that vanishes without FIN or RST is noticed after about 10 s (next row) |
| Vanished peer on an upgraded stream | About 10 s (`PEER_USER_TIMEOUT` in `third_party/rqs_lib/src/net.rs`): keep-alive probes after 5 s idle, then every 2 s | Both ends of a Wi-Fi Direct, hotspot or LAN upgrade set `SO_KEEPALIVE` and `TCP_USER_TIMEOUT`; the next read or write fails and the transfer ends as disconnected, in a send and in a receive (see [Verified](#verified)). A session that was not upgraded keeps the 30 s write stall and the 60 s idle limit. A link that stalls for more than 10 s (a channel switch, a scan on the phone) or a phone that stops reading for more than 10 s (a zero receive window) also ends a transfer *(inferred: never seen)* |
| File acks after the last chunk | 60 s (`ACK_WAIT` in `hdl/outbound.rs`) | Only with a peer at level 6 or more ([Delivery confirmation](#behaviour)); keep-alives do not extend it, the user's cancel works at once |
| Receiver's close after the last chunk | 60 s (`RECEIVER_CLOSE_WAIT` in `hdl/outbound.rs`, upstream's `kOutgoingDisconnectionDelay`) | Only with a peer at level 0 ([Receiver at level 0](#behaviour)); keep-alives do not extend it; the user's cancel ends it within 2 s |
| Disconnect and cancel waits | 2 s each; GATT disconnect 5 s | |
| Engine stop at exit | 0.8 s in all (`SHUTDOWN_ENGINE_BOUND`, the wait for the `Core` lock included); inside it the library gets 0.5 s (`SHUTDOWN_STOP`) and the event forwarder 0.2 s | In `src/core/app.rs`. Runs first; on a timeout the log warns and the Wi-Fi cleanup still runs. A restart of the engine allows the library 3 s instead |
| Library wind-down at a stop | 400 ms (`STOP_WIND_DOWN` in `third_party/rqs_lib/src/manager.rs`) | An inbound session sends its Cancel and Disconnection frames, then a FIN, within 300 ms (`Limits::stop_close`) + 50 ms (`FIN_TIMEOUT` in `hdl/inbound.rs`); it stays below the engine bound above |
| Wi-Fi cleanup | 2 s at stop (`WIFI_STOP_CLEANUP_BOUND`), 5 s for the sweep at start (`WIFI_START_SWEEP_BOUND`), both in `src/core/app.rs` | Always runs after the engine stop. Engine stop (0.8 s) and cleanup (2 s) together stay within the shell's 3 s wait after SIGTERM (`corebridge.cpp`); on a timeout the log warns that a hotspot or an open firewall port may remain. Change one, check the others |

## Sending over GATT

A phone that advertises no PSM (the Galaxy A55 with Samsung Quick Share, whose advertisement ends after the token with no mask byte: the parser accepts that) is sent to as the GATT central of the Nearby "BLE socket", with the same send session as over L2CAP. `find_target` keeps scanning until the end of its window for a PSM and falls back to the sighting without one, unless the [shortcut](#timings-and-timeouts) applies; `BleScanner::send` picks `dial_l2cap` or `dial_gatt`; a failed or timed-out L2CAP dial falls back to GATT **before** any frame is sent, only if the [time left](#timings-and-timeouts) allows a whole GATT dial. GATT carries only the handshake and the upgrade offer, so its speed (a few KB/s) does not matter.

| Part | Where |
|---|---|
| Central side of weave (connection request, confirm, framing) | `ble_send/weave_central.rs`, reusing `Packetizer`/`Reassembler` of `ble_receiver/weave.rs` |
| Bridge between the GATT channels and the session stream | `ble_send/gatt_bridge.rs` (`GattCentralBridge`, `GattLink`); `send_over_gatt` in `ble_send/mod.rs` shares the session driving with `send_over_l2cap` |
| BlueZ dial: connect, find the service holding the Nearby characteristics, subscribe, write | `ble_send/gatt_dial.rs` (`dial_gatt`) |

The Galaxy A55 exposes two 0xFEF3 services, one with the five slot characteristics and one with `…1a11000101` (`write`, with response) and `…1a11000102` (`indicate`); ATT MTU 517, so packets of 509 bytes; it connects without pairing. `dial_gatt` picks the service that holds both Nearby characteristics, writes one packet at a time and subscribes with `StartNotify`, which also covers indications.

## Known behaviours

Causes marked *(inferred)* come from logs and code, not from a reproduction.

| Behaviour | Cause and handling |
|---|---|
| **First join fails** with `the access point was not found`, then the second attempt joins | On a laptop already associated to another network, the phone's group first appears in NetworkManager's list about 6 s after the offer (Pixel, 5805 MHz: offer 11:20:58.1, listed 11:21:04.3; sampled every 0.5 s with `nmcli device wifi list --rescan no`) because a scan of an associated radio visits the channels in turns. `RequestScan` takes no channel list, so the scan cannot be shortened; asking again every 1.5 s did nothing. The first attempt (4.5 s window) fails and the second joins at once, 6-8 s after the offer; a longer window would save only the 1 s retry pause and push the hidden attempts out of the budget. On the desktop (idle radio) the group is listed sooner |
| **`GattDial: disconnect timed out`** | Our timer (now 5 s) ran out; BlueZ sent the HCI disconnect 0.3-0.6 s later with status 0 and the Galaxy never closes the LE link. The link closes and the transfer is unaffected. No controller error appeared in `btmon`; the kernel log was not captured then, so a Bluetooth/Wi-Fi coexistence problem is not excluded (it did not recur) |
| **GATT handshake dropped by the phone** (2 of 3 sends to the Galaxy) | The phone parsed our first encrypted frame as a plain one (`invalid OfflineFrame`, then `Incorrect sequence number`); the frame arrived within about 10 ms of its own ConnectionResponse and the packets in `btmon` were identical to the good send *(inferred race on the phone)*. Over Bluetooth the first encrypted frame now waits 200 ms |
| **A phone draws a new BLE endpoint id** (the Galaxy: `ARWA` became `4IX7` after its screen was locked and unlocked) | A send to the old list entry never found it. When the id is not seen in the window but exactly one other sighting has the same advertised name (and the same device type, when the scan remembers the old one), the send uses that phone and logs `ble:ARWA is now ble:4IX7 (same name)`; the transfer keeps the list entry's id. Two phones with the same name are not guessed between and the error says so; a stranger's phone with the same default name and no other one around would be taken for it, but the phone still has to accept. |
| **A phone on the LAN is listed only over Bluetooth for seconds** | With both phones steady on the LAN and on the Receive screen, the mDNS record resolved 0.0-2.7 s after each of 5 starts of the search. The record appears and disappears with the phone's own advertising: the Pixel's `NearbySharing` log shows `Start advertising with mode FOREGROUND` at 14:25:11.75 and our `ServiceResolved` came at 14:25:11.83; its `ServiceRemoved` came when it stopped. In the `BACKGROUND`/midground modes it advertises over Bluetooth only, so a send to the `ble:` entry first asks the LAN (restarting the search, up to 1.5 s) and the list repeats that search every 5 s, up to 4 times, for a phone seen over Bluetooth without a LAN entry *(inferred cause: the phone's advertising mode, not a delay of the library)* |
| **The Galaxy appears late or not at all in the list** | Its Quick Share stops advertising when no Quick Share screen is open ("no scanning phone nearby and no receive surface in foreground") and in short bursts otherwise (37 s and 3 s in its `dumpsys bluetooth_manager`), and reopening the Receive screen did not always restart it; seen in `btmon` and its `logcat`, the cause is theirs. Not verified: whether the Galaxy sends its own socket introduction (the code tolerates both) |
| **"the discovery ended before the window did"** (3 sends in one session, 0.8-11.6 s into the window) | `bluetoothd` itself sent the mgmt Stop Discovery 6-15 ms before the error (ours takes 50 ms or more); no list scan was running and every scan has its own D-Bus connection, so the cause is not identified. In a later session the same error followed 20 ms and 3.3 s after a restart of the whole discovery (the Bluetooth advertisement is registered again and a new scan window starts), so a send to a Bluetooth entry now restarts only the mDNS search *(inferred)*. A send also scans the window once more when it happens. |
| **`mdns_sd` logs `Network is unreachable`** to 224.0.0.251 on the hotspot interface, as host (192.168.49.1) and as client (.5, .154) | No multicast route there *(inferred)*; mDNS now ignores the whole `192.168.49.0/24`, so a real LAN on that subnet loses mDNS (the same clash the fixed hotspot subnet has). (The error was absent in one later session.) On the laptop it still logs transient errors during and after a join (IPv4 `224.0.0.251`, IPv6 `ff02::fb` with `os error 99`) |
| **Benign log lines** | ATT "Attribute Not Found" probes after a GATT send, `Reject scan trigger since one is already pending`, `mdns_sd` closed-channel errors when the daemon exits, `hci0: Opcode 0x202d failed: -16` when advertising starts |
| **A phone that cancels by tearing the Wi-Fi Direct group down** (the Pixel's `WifiP2pService` dropped the group; no FIN or RST reached us) | A send or a receive fails after about 10 s, through the keep-alive and `TCP_USER_TIMEOUT` of the upgraded stream ([Timings](#timings-and-timeouts), [Verified](#verified)) |
| **BLE re-advertising and `Device::disconnect` side effects; the GATT notify race** (a rewrite with `CharacteristicNotifyMethod::Io` would bind the session to the subscriber); **phones on the LAN not rechecked** after the BLE scanner was removed | Weaknesses without a reproducible cause |
| **A phone connects over Bluetooth although it is on the LAN** | Two conditions with the Pixel 7. Tapped within 0.24 s of the share sheet opening, it knows the computer only from its Bluetooth advertisement (`Failed to generate wifi lan endpoint since connection info is not available`) and our mDNS record reaches it 0.2 s later *(inferred cause: the record was found again after our daemon restarted)*. On the same Wi-Fi, with its mDNS record resolved on the computer and the transfer port open, it also started over Bluetooth; the cause is unknown (it may prefer Bluetooth or not use our mDNS record). In a zone that is not refused the transfer then moves to the LAN through the `WIFI_LAN` upgrade, so only the start is slow; in a refused zone it moves to the hotspot, which takes over the Wi-Fi of a computer with one radio |
| **MT7922 reset once during a scan** (`LE Set Extended Scan Enable` timeout, USB reset, firmware reload) | The next attempt worked; the cause was not investigated |

## Verified

All with the MT7922 adapter; unless a row names another device, with a Pixel 7 and a Galaxy A55 (Samsung Quick Share 13.8.52.3, Android 16).

| Test | Result |
|---|---|
| Receive from the Pixel 7 (we host a hotspot) | OK |
| Send to the Pixel 7 (it hosts a Wi-Fi Direct group, we join as WPA2 client) | OK; a 328 MB file arrived intact at about 55 MB/s |
| Receive from the Galaxy A55 (BLE GATT, then it joins our 5 GHz hotspot) | OK; about 329 MB in about 16 s (about 20 MB/s), the file was not compared after the transfer |
| Send to the Galaxy A55 (BLE GATT, then the group it offers) | OK; a 329 MB video took about 5 s on the Wi-Fi leg (about 65 MB/s from the log timestamps), same SHA-256 as the original (checked with `sha256sum` on the phone through `adb`). GATT link up in 1.7 s, MTU 512 |
| Send over GATT to the Pixel 7, forced with `KS_TRANSPORT=gatt` (`send_small_file_to_phone`, 8 KB) | OK; link up in about 5 s, MTU 512. The phone then sends a weave error packet; the bridge reports it as `Protocol`, which does not fail the transfer |
| Whole send session over GATT with the upgrade, against our own receiver | In-memory loopback tests (`ble_send/gatt_tests.rs`), including 20-byte packets |
| Laptop (Fedora 45, NetworkManager 1.58, MT7922 associated to the home Wi-Fi) | Send to both phones and receive from both: OK; the home connection returned about 0.6 s after the transfer; no `kuickshare-*` profile left; the join took 6-8 s after the offer |
| Plain frames after the upgrade, the phone's `CLIENT_INTRODUCTION` endpoint id (the receiver checks it), an advertisement without the "RxInstantConnectionAdv" field | Work on both phones |
| NAT | While the hotspot is up NetworkManager adds `masquerade` for `192.168.49.0/24` leaving the subnet and forward rules limited to the hotspot interface and that subnet; gone afterwards. `net.ipv4.ip_forward` stays `0`, so nothing is routed to another network |
| Kernel log around transfers | No `btusb`/`mt79xx` reset or Wi-Fi timeout |
| Pixel 7 at safe-to-disconnect level 4 (Play services 26.45) | Send over the LAN, 20 MB, same SHA-256; receive of two files started over Bluetooth and moved to the LAN, one name already taken and numbered, both seen in the hidden staging folder until complete; send over Bluetooth then its Wi-Fi Direct group, same SHA-256; receive of 600 MB at about 60 MB/s; a cancel from the phone and one from the computer's notification left no partial file and no staging folder. With the handshake the phone logs `[safe disconnection]` at the end and shows its own cancel 0.4 s after the tap |
| Sends from the 2.0.0-rc.3 Flatpak (hand test on 2026-12-04) | Several files in one send to each of the Pixel 7, the Galaxy A55 and Quick Share for Windows: all arrived. An empty file to Quick Share for Windows and to one phone: both arrived. Not noted: how many files, which phone got the empty file, the transport, whether the contents were compared |
| Hand tests on 2026-12-04, after 2.0.0-rc.3 | A send over Bluetooth from the Flatpak, a file made to fail during a send to a phone, and the aarch64 Flatpak on an ARM device: all reported OK. Not noted: the devices, how the file was made to fail, and whether the ARM device transferred anything, over which transport |
| Quick Share for Windows over the LAN, at safe-to-disconnect level 0 (hand test on 2026-12-04, version not noted) | Five images, 4 MB in all, sent: all five arrived (contents not compared), and Windows closed with its own Disconnection 0.2 s after the last chunk. Without an `id` for each offered file it had kept one and answered `PAYLOAD_CANCELED` for at least the first one sent |
| The Pixel 7 and the Galaxy A55 tear their Wi-Fi Direct group down, once while we send and once while we receive (hand test on 2026-12-02, no logs kept) | The transfer failed after about 10 s each time, instead of 30 s for the send and 60 s for the receive; normal transfers both ways did not time out |
| Android and the hotspot | Android drops a network it validated as having no internet when joined from Settings; Nearby joins programmatically and no drop was seen in the logged transfers |
| Receive from the Pixel 7 over the LAN upgrade (laptop on its home Wi-Fi, the profile's zone set to `home` by hand with `nmcli`) | Started over Bluetooth; the `WIFI_LAN` offer was taken: the Pixel connected from the LAN within 0.3 s, introduced itself, and the transfer finished 1 s after the offer. NetworkManager logged no change on the Wi-Fi device, and the temporary port was closed afterwards |
| The same with the zone `public` (the firewall's default) | The LAN offer was refused (`... is in the public zone`) and the hotspot replaced the home Wi-Fi for the transfer |
| Quick Share for Windows sending to the laptop, default zone `public` | With the transfer port closed no connection reached the daemon; with the port opened in `public` at runtime by hand the transfer completed over TCP |

## Limits and unverified

No other phone is available, so these cannot be closed by the project:

| Limit | Detail |
|---|---|
| Other hardware | Other phones and Wi-Fi chips, two phones at once, DFS and regulatory domains (channel 36 with fallback to 2.4 GHz). Whether other phones need the Receive screen like these two do, and whether `MIDGROUND` (seen once on the Pixel) ever advertises GATT without L2CAP |
| `UPGRADE_PATH_REQUEST` | Receivers that do not offer an upgrade by themselves (the Pixel and the Galaxy do) would need the sender to request it. Not implemented, not testable without such a phone. A request from the peer is not parsed either (the vendored protocol has no such event) and is ignored |
| Our own group owner | Not implemented, see [below](#why-not-a-p2p-group); the hotspot is the supported way to receive |
| Firewalls | Only firewalld on Fedora was tried, and not since the consent rule above: the refusal, the consent and the zone choice are covered by tests with a fake NetworkManager and firewalld and were not hand-tested with a phone. With ufw or nftables the hotspot is refused unless the session consent is given; with it the zone is left to NetworkManager and their rules may block DHCP and DNS *(not tested)*. Polkit refusing the firewalld change was not tried; the confirmation check is not tested inside Flatpak or the AppImage |
| LAN upgrade from BLE | Requires the peer to list `WIFI_LAN`. Hand-tested with the Pixel 7 on one Wi-Fi network only ([Verified](#verified)). Not hand-tested: the Galaxy A55, Ethernet, the address selection and the refusal between several networks, the phone accepting a second offer (the hotspot) after a failed LAN one, and a WireGuard full tunnel owning the default route |
| Trusted networks | The receive state, **Trust This Network…**, **Don’t Trust**, **Stop Trusting This Network**, the rules that follow a port change or go at a Reset and their retry at start, the start on a random port when the fixed one is taken, and the Trusted Wi-Fi guard are tested against a fake NetworkManager and firewalld only: not against a real firewalld, NetworkManager or polkit, and not with a phone. *(inferred)*: that `Update2` without secrets keeps a Wi-Fi password NetworkManager stores; that NetworkManager announces `PrimaryConnection` and `ActiveConnections` through `PropertiesChanged`; the order in which firewalld moves the interface after `Update2` ([architecture.md](architecture.md#firewall-and-trusted-networks)); that writing `home` again to a profile that names it already moves an interface firewalld put in another zone (`firewall-cmd --change-interface`, for example), which NetworkManager may skip when the zone in the profile did not change; that the end of a hotspot, a join or a LAN offer brings a signal that reads the receive state again; and which of firewalld's polkit actions a user outside `wheel` is first asked for |
| Legacy BLE advertising | The compact header, full GATT slot-0 read and phone-side weave setup have not been tested with a legacy-only advertising controller, nor that a list scan with such a device makes no GATT connection (check in `btmon`). Extended advertisements remain the default |
| NM crash and 5 GHz | Daemon `kill -9` cleanup (profiles, firewall port) and previous-network reconnection, 2.4 GHz-only sender metadata, and a 2.4 GHz-only receiver phone have not been hand-tested; predicted outcomes are *(inferred)* |
| First join after frequency pin | Channel pinning is implemented; the first join has not been remeasured with Pixel 7 or Galaxy A55. Hidden-on-first-attempt is deliberately deferred |
| L2CAP dial failure to GATT | The fallback logic has a unit test, but a live failed L2CAP negotiation followed by a working GATT transfer has not been verified |
| Delivery confirmation | The Pixel 7 declares level 4, so it neither sends nor expects acks; the Galaxy A55's level is not known, so what a send to it waits for (acks at level 6, its close at level 0) was not seen. A file that fails while it is sent was tried by hand with a phone (which one not noted) and reported OK; whether the phone got our CONTROL `PAYLOAD_ERROR` and then the Disconnection, and what it showed, was not noted. What a phone does after a link that really drops (it may try to reconnect or resume instead of failing) is *(inferred)*, and so is the end of a send that the phone cancels: our last write may be cut mid-frame, so no handshake follows and the phone may try to reconnect |
| Payload checks and staged receive | Tested in memory and on a local file system only: whether a phone's file chunks always declare the offered size (the empty last chunk is exempt) is *(inferred)*, and NFS, CIFS, vfat, exFAT and the Flatpak's document portal were not tried with the hidden folder, its `flock` and `RENAME_NOREPLACE` |
| Fast and DCT advertisements | Parsed from hand-built bytes only; no phone advertisement in either form was ever captured. A DCT phone's id follows its rotating BLE address, and its name is at most 7 bytes, so it may not merge with its LAN entry *(inferred)* |
| Requirements check | Tested against fake probes and fake D-Bus services only. Not run against a real BlueZ, NetworkManager, firewalld or polkit, in or out of a Flatpak; whether its rows match what a real system does (for instance the NetworkManager reason codes and the polkit subject marked *(inferred)* above) is open |
| Keeping the Wi-Fi up while a laptop joins a phone | Needs a second Wi-Fi interface (the MT7922 reports `#{ managed, P2P-client } <= 2` on up to 2 channels), created with root; not planned. See [Second Wi-Fi interface](#second-wi-fi-interface-idea-not-planned) |

### Second Wi-Fi interface (idea, not planned)

Kept as a note, not worked on. A virtual interface (`iw dev <if> interface add <name> type managed`, root) would let the laptop stay on its network. What it would take: `select_wifi_device` (`link.rs`, [the shared rule](#the-wi-fi-device)) picks the **first** Wi-Fi device NetworkManager lists, without checking its state, connection or access-point capability, so a second interface is ignored today; the choice would have to prefer a device that is not carrying the active connection, check `WirelessCapabilities` when hosting, and skip `remember_previous` and the restore; the card must allow the combination; and the interface must be created outside the app. The Flatpak sandbox has no way to do that (no `org.freedesktop.Flatpak`, polkit only answers authorization checks, no `iw`, and NetworkManager's D-Bus API does not create Wi-Fi interfaces), and the tarball and AppImage installers install nothing privileged (no polkit rule, udev rule or unit): it would be the first privileged host piece and would end "Privileges: None".

## Why not a P2P group

Creating a real Wi-Fi Direct group owner through wpa_supplicant's D-Bus works at the driver level, but NetworkManager 1.56 adopts the new `p2p-<if>-N` supplicant interface and removes it about 80 ms later. Marking the interface or `p2p-dev-<if>` unmanaged did not prevent it. Reading `Group.SSID` on a destroyed group also crashes wpa_supplicant 2.11. The hotspot path avoids both.

Findings from the hand test (MT7922, Pixel 7): a NetworkManager AP-mode hotspot is visible to the phone and accepts WPA2. A DHCP server of our own had to answer by unicast to the client's MAC because the phone never accepted broadcast offers; NetworkManager's `dnsmasq` (`ipv4.method=shared`) works in both directions, so our server was removed.

## Testing

`cargo test -p rqs_lib` runs the hand-over (plain and encrypted), the Bluetooth receiver and sender and the scanner in memory and over loopback with a fake `WifiLink`; `cargo test --all-features` covers `link.rs` with a fake NetworkManager and firewalld. The requirements engine and its probes are covered with fake probes and fake D-Bus services (`src/core/requirements/`). Neither needs hardware. A send through a real adapter has no automated test (it would need a fake BlueZ inside `rqs_lib`); only the `#[ignore]` hardware tests, run by hand, cover it.

The real link needs a manual test (Wi-Fi card, Bluetooth adapter, phone, `adb logcat` and `btmon` captures): see [CONTRIBUTING.md](../CONTRIBUTING.md#hand-tests-with-a-phone-wi-fi-upgrade-and-bluetooth). The scripts in [`scripts/testing/`](../scripts/testing) (`run.sh`, `test-wifi.sh` for the desktop, `test-laptop.sh` for a laptop over ssh) are described in CONTRIBUTING.md. For a phone-side capture use `adb logcat -s NearbyConnections NearbyMediums NearbySharing WifiP2pService` (offered medium, `supports_disabling_encryption`, join latency, invalid frames, `allowBleL2capConnections`) together with the daemon log and `btmon -w`, also with a phone on another network and on the same LAN.

## References

| Project | Use here |
|---|---|
| [google/nearby](https://github.com/google/nearby) | Reference for frame order, timeouts and credentials (`bwu_manager.cc`) |
| [quickshare-direct](https://github.com/papshmeare/quickshare-direct) | Linux implementation of both directions, tested on a Pixel; source of the timing notes |
| [open-quickshare](https://github.com/ignotusbucius/open-quickshare) | Same idea over `nmcli`; client join and role switch |
| [Bada #256](https://github.com/kyujin-cho/Bada/issues/256) | For a send that starts on a slow medium the sender may have to request the upgrade itself *(not implemented)* |
