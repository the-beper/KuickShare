# Architecture

How KuickShare is put together and what it does and does not protect against. For the D-Bus members see [dbus-api.md](dbus-api.md); for day-to-day use see [usage.md](usage.md); for reporting a vulnerability see [SECURITY.md](../SECURITY.md).

## Contents

- [Process model](#process-model)
- [Transfer data flow](#transfer-data-flow)
- [Transfer lifecycle](#transfer-lifecycle)
- [Files on disk](#files-on-disk)
- [Firewall and trusted networks](#firewall-and-trusted-networks)
- [Trust model](#trust-model)
- [Threat model](#threat-model)
- [Display of remote names](#display-of-remote-names)
- [Testing](#testing)
- [Packaging](#packaging)

## Process model

Two processes talk over the session D-Bus (`io.github.the_beper.KuickShare`, interface `...KuickShare1`).

| Process | Source | Language | Job |
| --- | --- | --- | --- |
| `kuickshared` (core) | `src/core/` | Rust, tokio, zbus | Quick Share protocol through `rqs_lib` (vendored path dependency, see [THIRD_PARTY.md](../THIRD_PARTY.md)), discovery, trust channel, settings, history, tray icon, notifications, Do Not Disturb |
| `kuickshare` (shell) | `src/shell/` | C++20, Qt 6, KF 6, Kirigami | The window: pages, dialogs, toasts, Dolphin entry |

The background is headless: the core runs alone, with the tray item ([StatusNotifierItem through `ksni`]), the notifications and the Do Not Disturb watch in its own tasks, so receiving works (and shows) while no Qt process is alive. The shell creates its window and QML engine only while the window is shown and destroys both, and exits, on hide: a Qt process exists only while the user works with the window, which keeps the background at the size of one Rust process. The core answers its actions (opening the window at a page, asking to quit) by starting the shell again with an argument. The shell holds no protocol state: after a reconnect it reloads everything from the core.

```mermaid
flowchart LR
    subgraph core["kuickshared (core)"]
        SVC["D-Bus service"]
        CORE["Core: settings, history"]
        DESK["Desktop: tray, notifications, DND"]
        RQS["rqs_lib: Quick Share + mDNS"]
        TR["Trust: Noise XX listener"]
        SVC --- CORE
        CORE --- RQS
        CORE --- TR
        DESK --- CORE
    end
    subgraph shell["kuickshare (shell)"]
        QML["QML window"]
        CB["CoreBridge"]
        QML --- CB
    end
    CB <-->|"session D-Bus: methods, properties, signals"| SVC
    DESK -->|"StatusNotifierItem"| TRAY["Plasma tray"]
    DESK -->|"freedesktop notifications"| NS["Plasma notifications"]
    DOL["Dolphin service menu"] -->|"kuickshare FILES"| shell
    RQS <-->|"mDNS + TCP (random or static port)"| PHONE["Phone / other Quick Share device"]
    TR <-->|"TCP 47891, Noise XX"| PEER["Other KuickShare computer"]
```

[StatusNotifierItem through `ksni`]: https://docs.rs/ksni/ "the only Rust crate that implements the tray protocol; it brings its own zbus (an older major version) next to the project's"

### Who starts whom

- The shell starts the core, detached: at startup `CoreBridge` checks whether the bus name is owned. If it is, the shell attaches to that core. If not, it starts `kuickshared` from its own directory (in a Flatpak through the portal's `Spawn`, otherwise `startDetached`) and leaves the child alone: the owner of the background is now detached.
- The core starts the shell for actions that need the window (a menu entry, a notification action): it spawns `kuickshare` next to itself with an argument (`--open-files`, `--clipboard`, `--transfer <id>`, `--page settings`, or `--request-quit`), through the portal in a Flatpak or detached elsewhere, and a single-instance shell (`KDBusService::Unique`) hands those arguments to the running window when one exists.
- A launch of a different version, or with `--replace`, first asks the running shell to `quit()` over D-Bus, asks the core to `Quit` too (its tray goes with it), waits for both to leave the bus (`src/shell/instance.cpp`), then starts normally. With no shell on the bus, a core that reports another version (`Version`) is asked to `Quit` the same way, unless a transfer is in flight (`TransferBusy`); a core that does not answer is left alone. An update takes over both sides; a transfer running in the old shell is lost.
- `UpdateWatcher` (`src/shell/updatewatcher.cpp`) notices an update installed under a running Flatpak (portal update monitor) or AppImage (the `$APPIMAGE` file replaced, after 5 s without changes). Once no transfer is active and the window is closed, `main.cpp` returns from `app.exec()` as any window close does, and the replacement it started (`kuickshare --replace --background`, portal `Spawn` in a Flatpak) replaces both the old shell and its core. With the window open, a banner offers "Restart", which starts the replacement the same way without `--background`, so the new version's window comes up. While a replacement is starting, further triggers are ignored for 15 s. The tarball installer restarts the app itself. Both watchers are unverified on a real desktop *(inferred from the portal specification)*.
- On exit, the shell leaves the core running (that is the point of the split). A user quit (Ctrl+Q or the quit dialog of the window, which `--request-quit` opens), or the closing of the last window with "Keep running in the background" off, ends with a `Quit` call; the core stops the engine, releases the Wi-Fi within 2 s and takes its bus name and pid file away. The core stops itself on SIGTERM or Ctrl+C, and the same way on a tray `Quit` while idle.
- Autostart is a `.desktop` file in `~/.config/autostart` that runs `kuickshare --background`: a shell that starts the core if missing, then exits. What is left running is the headless core with its tray. In the Flatpak the Background portal writes that file (`portalautostart.*`).

Measured on the author's Fedora 46 + Plasma 6 (SMAPS PSS): the background of 1.7.2 was a hidden shell plus its child core, about 30 MB of PSS in two processes. The headless core of this change is one Flatpak sandbox process, about 15-18 MB of RSS and 13-15 MB of PSS (measured both on a bare run and through the Flatpak); the window process adds its usual amount only while it is open (the release Flatpak shell, about 97 MB PSS in an offscreen run).

### When the core is down

`CoreBridge` watches the bus name. When the owner disappears it marks itself disconnected and clears the device list, and the window shows an error banner with a "Start service" button. Nothing is restarted automatically. The button kills a core that is running but not on the bus: the pid file at `${XDG_CACHE_HOME}/kuickshare/kuickshared.pid` names it, and the kill happens only for a process of the same pid namespace whose name really is `kuickshared` (inside a Flatpak the core runs in its own sandbox, so `Start service` there just starts a fresh one). It waits up to about 3 s for that core to exit before starting a fresh one, and the window does not respond meanwhile. When the name reappears the shell reloads properties, history, paired devices and the allowed list, and drops its transfer rows. A transfer in progress when the core died is lost; the core's own notifications say so in more detail than the shell shows.

### Inside the core

| Module | Role |
| --- | --- |
| `main.rs` | Loads settings, history and trust, serves D-Bus, starts the engine and the desktop, writes the pid file, waits for a signal, a `Quit` or a tray quit |
| `app.rs` | `Core`: owns the `rqs_lib` engine and the settings. Settings that change the device name or port rebuild the engine, and the old values are restored if that fails. Also `window_open`, which keeps the end-of-transfer notifications off while the shell shows its toast, and the receive state of the LAN with `trust_network` and the rule moves ([Firewall and trusted networks](#firewall-and-trusted-networks)) |
| `dbus.rs` | The D-Bus interface (`WindowOpen`, `Quit` included), plus forwarder tasks that turn library events into signals and take each incoming transfer through the consent book (name guard, open, auto-accept). The transfer forwarder also feeds the desktop the merged snapshot of each event |
| `desktop.rs` | The state machine behind the tray and the notifications: prompts for consents (re-shown after a daemon change or a refused trust), notices for how a transfer ended, clipboard and open calls through portals (files and folders by `OpenFile` with the file descriptor, links by `OpenURI`), window spawns, and the pid file stays out of its way. What a press opens gets the press's activation token, so the window that opens can take the focus *(inferred, not tried on Plasma)* |
| `notify.rs` | The freedesktop notifications client: texts and actions of every notice, the presses (with their activation tokens) and dismissals of one pump task, and the owner watch that re-listens when the daemon changes |
| `tray.rs` | The StatusNotifierItem and its menu, a snapshot of the core state (visible until, waiting, busy) that the desktop task swaps in |
| `i18n.rs` | gettext at runtime for the strings the core shows: reads the same `po/<lang>.po` catalogs as the shell (`kuickshare.mo`), `%1`-style placeholders |
| `consent.rs` | `Consents`: the one book of incoming transfers that wait for an answer, see [Consent and the guard](#consent-and-the-guard). It has its own lock and never takes the `Core` lock |
| `link.rs` | `NmLink`: NetworkManager Wi-Fi AP and client links, including volatile profiles bound to its long-lived D-Bus connection; existing-LAN upgrade address and transient firewalld port, and adapter band capability. The hotspot opens only its own port or requires the `HotspotPolicy` open-zone consent; see [Wi-Fi upgrade](wifi-direct.md). Also the NetworkManager and firewalld side of [trusted networks](#firewall-and-trusted-networks): `zone_trusted`, `lan_receive`, `network_to_trust`, `set_network_trust`, `open_receive_port`, `close_receive_port`, and `watch_network` |
| `trust.rs` | Noise XX channel on TCP 47891: probe, announce, pairing |
| `allowed.rs` | Trusted devices by name and MAC |
| `safety.rs` | The file name rule, re-exported from `rqs_lib::safety` so that the core's guard and the library cannot disagree |
| `ratelimit.rs` | Per-address connection limit for the trust port |
| `wifi_credentials.rs` | In-memory store of received Wi-Fi credentials for "Join network" |
| `persist.rs` | The one way files are written, see [Files on disk](#files-on-disk) |
| `history.rs`, `settings.rs` | JSON persistence |
| `requirements/` | The Wi-Fi requirements engine: `facts` (what the probes saw), `rules` (rows and capabilities, pure), `policy` (the gate on turning the upgrade on), `engine` (runs the probes with time limits, caches, joins concurrent callers), `system` (the read-only probe on the system bus), `watch` (drops the cache when a service or device changes), `model` (the JSON report). One engine serves `WifiRequirements`, `WifiRequirementsChanged` and the gate in `change_wifi_upgrade`; it never takes the `Core` lock. See [Checking the requirements](wifi-direct.md#checking-the-requirements) |

Besides the session bus, the core holds two connections to the system bus for the requirements: the probe's (kept between runs, dropped when the bus is gone) and the watcher's (match rules only, no polling). Both are read-only and idle until the first report is asked for; the Wi-Fi link has its own connection.

Settings that restart the engine (device name, static port, reset, and `TrustNetwork` when it fixes a port) are refused while a transfer is active. A transfer with no event for 600 s counts as over, so a lost final event cannot block them forever.

At start the core removes leftover `kuickshare-*` NetworkManager profiles (unconditionally, bounded at 5 s) before it takes its D-Bus name; at stop it releases the Wi-Fi link within 2 s ([timings](wifi-direct.md#timings-and-timeouts)). Temporary AP and join activations are bound to that long-lived system-bus client and should also be removed if the daemon crashes *(inferred until a kill -9 test)*. A BLE receive session offers `WIFI_LAN` first when the phone lists it, through the `WifiLink` methods `lan_address`, `host_lan(ip, port)`, `close_lan` and `release`, with a temporary firewalld port instead of disrupting the current Wi-Fi, and falls back to the hotspot, subject to the Trusted Wi-Fi guard; see [Behaviour](wifi-direct.md#behaviour) and [Requirements](wifi-direct.md#requirements).

The core is behind one lock, but a send holds it only briefly: to take a snapshot at the start and to queue the send at the end. Choosing the route (the LAN probe, the mDNS restart, the Bluetooth lookup, see the timeouts in `choose_route`) and the announce to a paired computer run without it, so other D-Bus calls do not wait for them; if the engine restarted meanwhile, the send fails with "The sharing service restarted. Try again". Answering a transfer (`AnswerTransfer`) and `Cancel` do not take the lock either: answers go through the consent book (only `accept_and_trust` takes it afterwards, to store the device), and a Cancel marks a send that is still choosing its route so it is dropped before it is queued and ends as `Cancelled` (a Cancel in the instant between queuing and the library taking the send can still be lost; it is sent twice to narrow that window). A restart still holds the lock while the old engine stops (bounded: the library first, then the final events are drained; unfinished transfers end as `Disconnected`). At exit the engine stop is bounded to 0.8 s and the Wi-Fi cleanup always runs after it (2 s), within the shell's 3 s wait.

### Inside the shell

| Part | Role |
| --- | --- |
| `main.cpp` | Window, single instance, starts the core detached, window-open flag, whole-app quits |
| `corebridge.*` | `CoreBridge`: D-Bus client and the QML-facing state; `transferBusy` is true while a transfer is live and not just awaiting approval; also the detached starts of the core and the pid-file kill of a stuck one (`stalecore.h`), followed by a wait for its exit |
| `coreerror.h` | Classifies a D-Bus failure: no answer (no core, or none in time), the core reporting its engine stopped (`NotRunning`), or anything else. The shell shows its own sentence for the first two |
| `transfermodel.*` | `TransferModel`: live and history rows; `beginPending`/`failPending` show a send before the core reports it; `busy` and `transferEnded` feed the Send page and the toasts |
| `transferfiltermodel.*` | `TransferFilterModel`: `TransferModel` narrowed by direction, status group and search text for the Transfers page |
| `devicemodel.*` | Nearby devices |
| `autostart.*`, `portalautostart.*`, `integration.*`, `dolphinmenu.*`, `launcher.h`, `execquote.h` | Autostart entry (through the Background portal in the Flatpak) and Dolphin entry, first-launch question, `Exec` quoting, AppImage and Flatpak path detection |
| `requirementsreport.h` | Parses and validates the requirements report (schema, size and row limits, text cleaned) and formats the diagnostic report |
| `qml/` | Pages (Send, Transfers, Settings, Help), dialogs (`WifiRequirementsDialog.qml` among them), and `ToastStack.qml`: transient messages shown on whatever page is open |

`TrustNetwork` is called with the `uuid` read when the Trust dialog opened. The shell waits for it up to 120 s (`trustNetworkTimeoutMs` in `corebridge.cpp`), shows "Waiting for authorization…" meanwhile, and reads the properties again afterwards, also after an error.

UI only renders: the shell parses and validates the requirements report, turns reason codes into texts, and never checks a service itself; a report older than its time to live, or from before a core restart, is shown as out of date.

## Transfer data flow

Transfer ids are `ip:port` of the remote side, or `ble:<endpoint>` for a phone found over Bluetooth. Event and method names below are shortened; see [dbus-api.md](dbus-api.md).

```mermaid
sequenceDiagram
    participant P as Remote device
    participant L as rqs_lib
    participant C as Core (dbus.rs)
    participant D as Core (desktop.rs)
    participant U as User
    participant SH["Window (kuickshare)"]

    Note over P,U: Incoming
    P->>L: connection request, file names, size
    L->>L: offer within the receive limits? else refuse with a reason
    L->>C: event WaitingForUserConsent
    C->>C: unsafe file name? then decline
    C->>C: open the consent (token, 300 s, MAC read now)
    C->>C: intent from paired peer, or allowed name+MAC? then accept
    C->>D: merged snapshot of the event (the shell used to get this over the bus)
    D->>U: notification: Accept / Accept and Trust / Decline
    U->>D: Accept
    D->>C: consent book: resolve(id, token, accept)
    C->>L: ConsentAccept
    L->>P: reserve the files, receive them into the download folder
    L->>C: events ReceivingFiles ... Finished
    C->>C: write history entry
    C->>D: merged snapshot (final, history_uid)
    D->>U: notification: Files received, open file or folder

    Note over P,U: Outgoing
    U->>+SH: pick files and a device on the window
    SH->>C: SendFiles(device, paths)
    C->>C: check paths exist, look up device
    opt device is a paired KuickShare computer
        C->>P: announce over Noise (2 s limit)
    end
    C->>L: SendInfo
    L->>P: connection request
    P->>L: accepted or rejected
    L->>C: events SendingFiles ... Finished
    C->>D: merged snapshot
    D->>-SH: tray Active on the way there; the window toast says how it ended
```

An announce that fails only logs a message. The transfer still goes out and the receiver asks its user.

### Over Bluetooth (experimental)

With the Wi-Fi upgrade setting on, a phone that shares no network with the computer takes the same path through `rqs_lib`, `Core` and the shell; only the first channel and the move to Wi-Fi differ. Details and status: [wifi-direct.md](wifi-direct.md).

```mermaid
sequenceDiagram
    participant P as Phone
    participant L as rqs_lib
    participant C as Core
    participant N as NetworkManager

    Note over P,N: Incoming
    P->>L: finds the BLE advertisement, GATT connection
    L->>L: GATT bridge feeds a normal receive session
    P->>L: UKEY2, connection request (same events as above)
    L->>C: WaitingForUserConsent (always asks, no trust)
    L->>C: link.host() asks for a hotspot
    C->>N: open the port in firewalld (refused without it, unless allowed for the session), then AddAndActivateConnection2 (AP, IPv4 shared: dnsmasq serves DHCP)
    L->>P: UPGRADE_PATH_AVAILABLE (ssid, password)
    P->>L: joins, TCP connect, files continue there

    Note over P,N: Outgoing
    C->>L: ScanBluetooth, then SendInfo with a ble: id
    L->>P: rescan, L2CAP dial, UKEY2, connection request
    P->>L: accepts and offers WIFI_DIRECT
    L->>C: link.join(ssid, password)
    C->>N: connect as a WPA2 client
    L->>P: TCP connect, files continue there (plain frames)
```

If the move fails, the transfer stays on the Bluetooth channel (about 5 KB/s). The core reports a send that never starts within 40 s as a failed transfer (see [dbus-api.md](dbus-api.md#transfer-states)).

## Transfer lifecycle

The state names come from `rqs_lib` and are passed through unchanged as strings. The core only interprets a few.

| State | Meaning for KuickShare |
| --- | --- |
| `WaitingForUserConsent` (inbound) | Opens the consent (token, deadline, MAC read); the only state where auto-accept is evaluated. Any later state closes it |
| `SendingFiles`, `ReceivingFiles` | Counts as busy: Active in the tray, the "Quit?" dialog of the shell, and the settings that restart the service are refused |
| `Finished`, `Cancelled`, `Rejected`, `Disconnected` | Final. The transfer leaves the active set and is written to the history, except the final events the core itself emits without a history entry (see below) |

- The first final state wins. `Finished` may be followed by `Disconnected`; the second is ignored in the core and in the shell's `TransferModel`.
- Later events often carry less data than earlier ones, so the core merges events and keeps known fields.
- The library reports a refusal by the remote side as `Disconnected`. The core's desktop shows "not accepted" when an outgoing transfer ends that way before any data moved.
- The core's guard may decline an inbound transfer at any non-final event that lists file names, not only at the consent request.
- When the engine stops for a restart (settings that rebuild it, `ResetSettings`) or at exit, each transfer that had no final event gets a final `Disconnected` from the core. It has no history entry.
- A `Cancel` of a send that is still choosing its route ends it with a `Cancelled` emitted before `Cancel` returns, also without a history entry.
- The whole-service stop is now asked by `Quit` or a tray `Quit` of its own; the bound (engine 0.8 s, then the Wi-Fi cleanup 2 s) covers a caller that waited up to 8 s for the name to go ([timings](wifi-direct.md#timings-and-timeouts)). At a stop an inbound session sends Cancel and Disconnection, then a FIN, within 300 ms + 50 ms, so the phone is told before the socket closes.

## Files on disk

Paths follow the XDG variables; defaults are shown. All four JSON files are written through one helper (`persist.rs`): the bytes go to a uniquely named temporary file `.<name>.<16 hex digits>.tmp` in the same folder, created exclusively with mode 0600, synced, renamed over the target, and the folder synced. `settings.json`, `history.json` and `peers.json` are therefore 0600 after their next save; `identity.json` is written only when it is created, so one made by an older version keeps its mode. At start, leftover temporary files of our own pattern (and the old `<name>.tmp`) are removed. A file that cannot be read or parsed is moved aside to `<name>.bak`, or `<name>.bak.1`, `.bak.2`… when one exists (a backup is never overwritten), and defaults are used. If it cannot be moved, saving that file is refused for the run, so it is never overwritten.

| File | Location | Contents | If unreadable or invalid |
| --- | --- | --- | --- |
| `settings.json` | `~/.config/kuickshare/` | All preferences, including the allowed (trusted by name and MAC) list, and the firewalld rules KuickShare added (`firewall_rules`) | Moved aside to `settings.json.bak` (see above), defaults used |
| `identity.json` | `~/.local/share/kuickshare/` | Long-term Noise key pair, mode 0600, created on first start | The core refuses to start; the file is not touched |
| `peers.json` | `~/.local/share/kuickshare/` | Paired computers: name, public key, SHA-256 fingerprint, pairing time | Moved aside to `peers.json.bak` (see above), no paired computers |
| `history.json` | `~/.local/share/kuickshare/` | Finished transfers, newest first | Moved aside to `history.json.bak` (see above), treated as empty |
| Received files | Setting `download_dir`, else the library default (XDG download dir) | Written by `rqs_lib` into a hidden folder `.kuickshare-incoming-<16 hex>` inside it, at most one file open at a time, and moved to its final name only when complete and synced (never overwriting: `name (1).ext`); see [Receive limits](#receive-limits) | An incomplete file is removed on cancel, decline, error, disconnect and timeout; after a crash, SIGKILL or power loss the hidden folder stays until a later receive into that folder finds it untouched for an hour |
| Clipboard images | `<cache>/clipboard/` | PNGs saved to send a pasted image; the shell deletes those older than 1 h at startup | |
| Autostart entry | `~/.config/autostart/io.github.the_beper.KuickShare.desktop` | Written by the shell setting. In the Flatpak the Background portal writes it and the app keeps the on/off state in `~/.var/app/<id>/config/kuickshare/autostart`. Outside the Flatpak, an entry added from Plasma's Autostart page is rewritten to the same hidden start (a disabled one stays disabled) | |
| Installation | `~/.local/share/kuickshare/bin/`, `.desktop`, icons, `.mo`, service menu | See [Packaging](#packaging) | |

`--uninstall` keeps the first four rows; `--uninstall --purge` deletes them: the installer removes the whole `kuickshare` folders under the config and data directories, so backups (`.bak`, `.bak.N`) and leftover temporary files go too. No uninstall removes the firewalld rules or the zones of trusted networks ([usage.md](usage.md#removing-the-rules)).

## Firewall and trusted networks

Devices on the LAN reach the transfer port and the trust port (47891) only when the firewall lets them in. The core reads what firewalld lets in on the current network and shows it as `LanReceive`; on the user's request (`TrustNetwork`) it opens both ports in firewalld's `home` zone and moves the network there. What the user sees: [usage.md](usage.md#receiving-on-your-network); the members: [dbus-api.md](dbus-api.md#lanreceive).

| Rule | Detail |
| --- | --- |
| One zone policy | `link::zone_trusted`: every zone except `public`, `external`, `dmz`, `block` and `drop`, as firewalld applies it. It decides the receive state, the `WIFI_LAN` offer and the guard that keeps a Wi-Fi connection ([Trusted Wi-Fi](wifi-direct.md#requirements)) |
| One store | The profile's `connection.zone`, the field Plasma's connection editor writes. KuickShare keeps no list of networks; `firewall_rules` in `settings.json` only records which firewalld rules it added |
| Reads in the background | Only reads, never a prompt: the device and its profile from NetworkManager, then firewalld's zone of the interface, its default zone and the zone's runtime settings (`getZoneSettings2`), only after polkit, asked with flags 0, allows `org.fedoraproject.FirewallD1.info` and `.config.info`. One read at a time and at most one more waiting, 5 s each at most, without the `Core` lock. Done when the service starts or restarts, 1 s after the last of NetworkManager's `PrimaryConnection` and `ActiveConnections` changes and firewalld's `Reloaded`, `DefaultZoneChanged`, `InterfaceAdded`, `InterfaceRemoved`, `ZoneOfInterfaceChanged`, `PortAdded`, `PortRemoved` and owner changes, after the rules moved, and before `TrustNetwork`, a `StaticPort` write and `ResetSettings` return. A signal that cannot be watched is logged and skipped, and the others still count. No read while a hotspot, a join or a LAN offer of KuickShare holds the link: a read skipped then is done once the link is free, checked every second, since a LAN offer ends without a signal of its own |
| Writes | TCP ports in `home`, saved (`config.zone.addPort`) then at runtime (`addPort`, no timeout), and their removal, for `TrustNetwork` and for the rule moves after a port change, a reset and at start; `home` or `public` as the profile's zone (`Update2`, saved to disk), for `TrustNetwork` only. The move at start runs only when rules are recorded and polkit, asked with flags 0, allows `org.fedoraproject.FirewallD1.config`, so nothing prompts at login; otherwise the records wait for the next port change or reset. Both outcomes are logged. A port is never opened in a refused zone or in the default zone, checked again at every add; no other zone name is ever written. Profile names are shown as plain text (`rules::sanitize`) |
| Exit and sandbox | Nothing runs at exit. NetworkManager, firewalld and polkit are the grants the Wi-Fi upgrade already has |

```mermaid
sequenceDiagram
    participant S as Shell
    participant C as Core
    participant N as NetworkManager
    participant F as firewalld
    S->>C: TrustNetwork(uuid, true)
    C->>N: current network: uuid, type, key, flags
    C->>F: default zone (refused if it is home)
    opt StaticPort is 0
        C->>C: fix a port of 29400-29449, restart the service
    end
    loop transfer port, then 47891
        C->>F: does home's saved configuration let the port in?
        opt it does not
            C->>C: record the rule, save settings.json
        end
        C->>F: add the port to home, saved, then at runtime
    end
    C->>N: Update2 connection.zone = home (unless the profile and firewalld have home already)
    C-->>S: reply, PropertiesChanged (LanReceive, StaticPort)
    N->>F: move the interface to home
    F-->>C: ZoneOfInterfaceChanged
    C-->>S: PropertiesChanged (LanReceive), 1 s later
```

polkit may prompt at each firewalld and NetworkManager change; what a refusal or another failure leaves behind is in [Trust errors](dbus-api.md#trust-errors). That firewalld moves the interface only after `Update2` returned, so that the reply still carries the old state, is *(inferred)*; the fake firewalld of the tests works that way.

### Which rules are KuickShare's

1. Before a rule is added, the saved zone is asked whether it lets the port in already (`config.zone.queryPort`, which matches ranges too). Such a rule is the user's and is not recorded.
2. Any other rule is recorded, and `settings.json` saved, before it is added. A file that cannot be written stops the call before the query.
3. When the add answers `ALREADY_ENABLED` after all, or fails without leaving a saved rule, the record goes again. A record made earlier stays, and a rule the user removed between the query and the add is recorded after it.
4. When the runtime add fails, the saved rule the call added is taken back. If that fails too, the record stays.
5. A record goes only after its rule is removed, and a rule already missing counts as removed.

A crash or the deadline in the middle therefore leaves at worst a record of a missing rule, never a rule without a record, and never a user's rule recorded as KuickShare's.

### Ports and retries

- A permanent rule needs a fixed port. Trust pins the first free one of 29400-29449, below the kernel's ephemeral range (32768-60999 by default), so it stays free across restarts.
- A new fixed port is opened first in every zone with a recorded rule, 47891's included, then the old main port's rules go. With no rule recorded (both ports were open before Trust) nothing is opened, and the box asks again.
- A random port or a reset removes every rule, 47891's too. A failure is logged and the record stays for the next move, the one at start included (see Writes above). Until then a removed port stays open and a new fixed port stays closed.
- When the service starts, or restarts for the name, a fixed port that cannot be bound gives a random one with a warning in the log, which `LanReceive` shows as another `port`. The core then refuses Trust, and the shell shows a warning in Preferences and disables it until the port is changed or sharing restarts on it.

### Ordering and deadlines

- `FIREWALL_WRITES`, a tokio mutex in `app.rs`, orders `TrustNetwork` and the rule moves. The `Core` lock is held only for snapshots and the settings write, never across a firewalld, NetworkManager or polkit call.
- `TrustNetwork` has one 100 s deadline (`TRUST_DEADLINE`: two polkit prompts for a user outside `wheel`, and firewalld waits up to 60 s for one). With the read of `LanReceive` that follows (5 s) it stays below the shell's 120 s, which a test in `app.rs` checks.
- Pinning the port runs in a task of its own, which the deadline does not cancel, so a restart is never cut half-way. When the deadline falls during it, the reply also waits for the restart.

## Trust model

KuickShare takes part in ordinary Quick Share, where the sender is anonymous and every transfer needs the user's consent. On top of that it has two optional ways to skip the prompt. They are independent and can be switched off in the settings (trusted devices) or by not pairing.

| | Paired computer | Trusted device |
| --- | --- | --- |
| Works with | Another KuickShare installation | Any Quick Share sender, e.g. a phone |
| Identity | Noise static public key | Advertised name plus MAC address |
| Set up by | Pairing with a code compared on both screens | "Accept and Trust" on a notification |
| Strength | Cryptographic for the announcement; the transfer itself is matched by IP | Weak: both values can be copied by a LAN attacker |

### Paired computers

The trust channel is a Noise XX handshake (`Noise_XX_25519_ChaChaPoly_BLAKE2s`, crate `snow`) over TCP 47891. The port is fixed so a peer can be reached knowing only its IP. The core listens on all interfaces. Both sides send their device name in the handshake payload. Frames are length-prefixed (2 bytes) and every read or write has a 10 s timeout. After the handshake the initiator sends one of three requests:

| Request | Effect |
| --- | --- |
| Probe | Answered for anyone. Says whether the caller's key is paired and whether the pairing window is open. Used during discovery to label cards "KuickShare" or "trusted" and to enable the card in the pairing dialog. That the window is open is therefore visible to anyone on the LAN, who could see it by trying to pair anyway |
| Intent | Accepted only from a paired key. Stores the peer's name for its IP for the intent lifetime ([limits](#limits-on-the-trust-port)), once |
| Pair | Accepted only while the user has opened the pairing window and the peer sent a non-empty name |

Pairing:

1. Both sides derive an 8-digit code (shown as `1234 5678`) from the first 4 bytes of the Noise handshake hash. A man in the middle would have to find a key pair that gives the same code on both sides; the source comment says 6 digits could be searched in under a minute and 8 digits cannot in the time the user has (estimate by the author, unverified).
2. Each user compares the codes and confirms or cancels within the confirmation time ([limits](#limits-on-the-trust-port)).
3. Each side sends its answer. Only if both said yes does each store the other's public key in `peers.json`.

Only one pairing may run at a time, so another host cannot take over the code on screen. Two computers count as trusted for sending only if each has the other's key; the probe checks both directions.

Receiving: when an inbound transfer asks for consent, the core looks for a still valid intent from the same source IP. If there is one, it accepts. The match is by IP address, not by key, so the transfer itself is not authenticated to the Noise identity (see [SECURITY.md](../SECURITY.md)). An intent not yet used is void after `Unpair`.

Sending: the core announces only to computers it saw as `trusted` in a probe.

### Trusted devices by name and MAC

"Accept and trust" on a consent notification (`AnswerTransfer` with `accept_and_trust`) stores the sender's name and its MAC address in the allowed list. The MAC is read from the kernel ARP table (`/proc/net/arp`) for the transfer's source IP **once, when the consent opens**, and stored with it; the answer binds that MAC, so it cannot be swapped between the prompt and the click. It fails, leaving the transfer waiting, if no MAC was read then (an incomplete entry, another network, IPv6, Bluetooth), if the address now has a different MAC, or if the sender has no name; the user can still accept without trusting.

A later transfer is accepted without asking if the option is on, the name is non-empty and both name and MAC (read when its consent opened) match an entry. The MAC is looked up only when the option is on.

Older versions recognised a device by name and address alone. Because both can be copied, their lists were deleted once on upgrade, and the shell shows a notice until the user acknowledges it (`TrustedDevicesReset`, `AcknowledgeTrustedDevicesReset`). The feature stays: it is optional and now bound to the MAC read at the prompt, which still does not authenticate the sender.

> [!WARNING]
> Name and MAC are both set by the sender. Anyone on the same network who copies them is accepted without a prompt. The file name guard and the receive limits still apply, but the files are written to the download folder. Use this only on networks you trust.

### Consent and the guard

- **One consent book** (`consent.rs`). Every incoming transfer that waits for the user has an entry with a random token, a 300 s deadline, and the device name, address and MAC address seen when it opened. Every way of accepting it goes through `Consents::resolve`: `AnswerTransfer`, the notification buttons, the paired-computer and the trusted-device auto-accept. The entry is removed before the answer is sent, so a consent is answered once even when answers race, an expired consent is never accepted (an accept after the deadline declines it), and a prompt that outlived its transfer cannot answer a new one under the same id: the token (`consent` in `TransferUpdated`, the argument of `AnswerTransfer`) differs, as does a new PIN under the same id. Restarting the service clears the book, and events of the stopped engine are ignored.
- **The token is not a secret.** It travels in a signal every client of the session bus can read, and a client that read it can answer with it: it guards against a stale prompt, not against another process of the same user (see the threat model).
- **Caps.** At most 32 transfers wait at once, at most 4 from one network address, and 8 of the 32 places are kept for Bluetooth senders (`ble-N`), so a flood over the network cannot get the one phone that sends over Bluetooth declined. Past a cap the transfer is declined and the refusal is logged at most once in 10 s.
- **Consent timeout.** An inbound transfer waiting for an answer is declined after 300 s, by one ticker in the core. The library has its own ceiling of 330 s on the wait, for a core that missed the event (see [Receive limits](#receive-limits)).
- **File name guard** (`safety.rs`). The names are checked in the library (`rqs_lib::safety`, also when the files are created) and the core re-uses the same rule, so a transfer is declined for a name that is empty, `.` or `..`, longer than 255 bytes, or contains `/`, `\`, a control character or an invisible or direction-changing character (U+200B, U+200E and U+200F, U+202A to U+202E, U+2060 to U+2064, U+2066 to U+2069, U+FEFF). The zero-width joiners U+200C and U+200D are allowed: Persian text and emoji sequences need them. The core's check runs before consent and before auto-accept, so no rule can bypass it.

### Receive limits

`rqs_lib` checks an offer before the user is asked and bounds what an unknown sender can make a session do (`Limits` in `third_party/rqs_lib/src/safety.rs`; a refusal reaches the app as `reason`, see [dbus-api.md](dbus-api.md#refusal-reasons)).

| Limit | Value |
| --- | --- |
| Files in one offer | 10,000; a larger offer is refused whole |
| Declared sizes | Negative sizes and sums that overflow are refused; two files with one payload id are refused |
| Kinds in one offer | Files, or one text or link, or one Wi-Fi network. Files mixed with a text or a network, several texts or networks, a text of an unknown type and an empty offer are refused whole (`unsupported`), before anything is written |
| Free space | The offer must fit with 32 MiB left over; the download folder must be usable, and is not created by the offer |
| In-memory payloads (text, URLs, Wi-Fi, sharing frames) | 5 MiB each; 1 open before the accept, 4 after |
| Frame length | 5 MiB; a body is read as it arrives, not allocated from the announced length |
| Handshake | 90 s from the start of a session to the offer |
| Without a byte from the sender | 60 s; not counted while the user decides nor during a Wi-Fi upgrade |
| Wait for the user | 330 s in the library; the core's 300 s comes first |
| Frame writes | Each has a deadline; a stream whose write failed is not written again |
| LAN sessions at once | 32, and 4 from one address (the LAN listener only; the Bluetooth receiver takes one session at a time) |
| Files open at once | 1, and only while its data arrives |

What a session does with files:

- Nothing is written before consent: file data and text sent before the accept are refused.
- At accept the session makes a hidden folder `.kuickshare-incoming-<random>` (mode 0700, locked with `flock`) inside the download folder opened at the offer, and reserves each file in it (`O_CREAT | O_EXCL | O_NOFOLLOW`). A partial file never has its final name: a complete, synced file is moved to the download folder with `renameat2(RENAME_NOREPLACE)`, numbered `name (1).ext` if the name is taken, so a transfer never overwrites a file; a folder replaced since the offer is refused. The hidden folder goes with the last file. One left by a dead session (no session holds its `flock`, nothing in it changed for an hour) is swept at the next accept into that folder, or by an offer that does not fit the free space: the files directly in it are removed, never following a symlink, then the folder; a subfolder put in it stays. On a file system without `flock`, or one shared by two machines (the lock is per machine), only the age tells, so a folder in use is kept.
- A chunk whose header declares another total than the offer (FILE) or than its first chunk (`Bytes`) ends the session, and so does a `Bytes` payload with the id of an offered file.
- `Finished` comes only after every file has its declared size and was synced.
- A file that is not finished is removed on cancel, decline, error, disconnect, timeout and panic. Only SIGKILL and power loss can leave one behind.
- The memory a session can hold before consent is about 10 MiB (one frame and one in-memory payload, 5 MiB each) *(inferred from the two limits, not measured)*.

### Limits on the trust port

| Limit | Value |
| --- | --- |
| Connections per address | 30 per 60 s; refused attempts do not extend the block |
| Open connections per address | 4 |
| Open connections in total | 32 |
| Idle time per read or write | 10 s |
| Intent lifetime | 60 s, used once |
| Pairing window | 5 min, opened by the user |
| Pairing confirmation | 120 s |

Refused connections are closed without a reply.

### History caps

| Cap | Value |
| --- | --- |
| Files kept per entry | 200 |
| Text kept per entry | 10,000 characters |
| Age | `history_keep_days` (0 keeps everything); applied on load, on add and on read |
| Number of entries | 1000 (`MAX_ENTRIES` in `src/core/history.rs`), the oldest go first; applied on load, on add and on read |
| Off switch | `history_enabled`; when off nothing is recorded |

Wi-Fi credentials are recorded by network name only, never the password. The password lives only in the short-lived memory store described in [Wi-Fi credentials from a phone](#wi-fi-credentials-from-a-phone).

### Wi-Fi credentials from a phone

A phone can share a Wi-Fi network with the computer. `rqs_lib` hands the core the password inside the transfer metadata; the core keeps it only for "Join network".

| Rule | Detail |
|---|---|
| Where | `Store` in `src/core/wifi_credentials.rs`, keyed by the transfer id used on D-Bus; memory only |
| Stored when | An inbound transfer with a Wi-Fi payload reaches `Finished` |
| Password payload | Decoded as the protocol's `WifiCredentials` message (password in field 1; the optional `hidden_ssid` in field 2 may be absent, and fields may come in any order). A missing or empty password is an error, not an empty key: `JoinNetwork` then says the password did not arrive instead of complaining about its length |
| Dropped when | A join succeeds; the transfer is rejected or cancelled; 10 minutes pass; the service restarts; the daemon exits. At most 8 are kept, the oldest go first |
| Never in | D-Bus signals or properties (`TransferUpdated` has the network name in `text` only), the history, the settings, logs (`Debug` of `TransferPayload` and of the store entries prints `<redacted>`; the library's Wi-Fi parser errors no longer quote the payload) |
| Joinable | WPA/WPA2 and WPA3-SAE passphrases (8 to 63 characters; a 64-hex PSK is refused) and open networks; WEP and unknown security types are kept without a password and `JoinNetwork` refuses them. SSIDs starting with `kuickshare-` are refused: the sweep of temporary profiles would delete them |
| Join | `NmLink::join_saved` in `link.rs`: one NetworkManager profile named after the SSID, saved to disk, autoconnect on, normal routing and DNS (unlike the temporary upgrade profile `kuickshare-join`, which is memory-only and never takes the default route). `key-mgmt` is `wpa-psk` for WPA/WPA2 and `sae` for WPA3. On failure the profile is removed and the previous connection restored. A profile that already exists for the SSID is not looked up, so a second one is added *(inferred)*. The join runs in its own task, so it ends (and frees the link) even if the D-Bus caller goes away; worst case about 15 s |
| Automatic join | Off by default (`wifi_auto_join`, the shell's "Join shared networks automatically"). When on, the desktop joins a finished inbound Wi-Fi transfer in a task of its own through the same `join_saved` path and shows "Wi-Fi Network Joined" or "Could Not Join Wi-Fi" instead of the generic "Text Received" notice. A failure keeps the credentials stored, so the row's Join network button and `JoinNetwork` still work. The generic guard applies: a transfer that starts first makes the attempt fail |
| Guard | Refused while a transfer is in flight (the core's active-transfer list) or while the Wi-Fi link is busy: the temporary link of a transfer or another join (`NmLink` allows one session at a time) |
| Errors | `join_received` in `wifi_credentials.rs` is the one sequence both joins run: it takes the core lock only to get the handles of the `NmLink` and of the credentials `Store` (`Core::wifi_join_parts`, which refuses while a transfer is in flight), then reads the credentials and calls `join_saved` without it. The cause goes to the log at debug level and its `io::ErrorKind` at info level (never the password); the sentence shown to the user does not repeat it. `JoinNetwork` returns the sentence and the automatic join shows it in its notification |

`JoinError` maps the `io::ErrorKind` of `join_saved` to a translated sentence: `WouldBlock` means the Wi-Fi link is busy (a transfer's temporary link or another join), `InvalidInput` that the network is not joinable, `NotFound` that there is no Wi-Fi adapter, anything else a NetworkManager failure.

The shell shows the button from the transfer row alone (payload kind `WiFi`, inbound, finished, live row), not from a D-Bus key; if the credentials expired, `JoinNetwork` answers with an error.

### What the core never does

- Accept a transfer with an unsafe file name, or with no consent, intent or allowed-list match.
- Pair without the window open, with an unnamed computer, or without both users confirming.
- Connect to a non-local address because an mDNS advert named one. Probes go only to private, link-local and loopback addresses, at most once per 20 s per address.
- Write a Wi-Fi password to disk, put it on D-Bus or in a log (it is kept in memory only, for at most 10 minutes: see [Wi-Fi credentials from a phone](#wi-fi-credentials-from-a-phone)), or send the private key anywhere.
- Open links or run received files. The shell opens a link only when the user clicks.
- Read the contents of the files being sent, apart from handing their paths to the library.

What `rqs_lib` itself does on the network is not audited here (unverified).

## Threat model

Assumes the attacker is on the same LAN, or a malicious app runs as the same user. A passive observer of the Quick Share connection is a protocol matter and out of scope.

| Threat | Mitigation | Residual risk |
| --- | --- | --- |
| Sender uses a path in a file name to write outside the download folder | Name guard declines the transfer | Names that are valid but misleading (long, unusual Unicode) still pass |
| Sender hides the real extension with direction characters | Guard rejects them in file names; the shell neutralises markup in names | The shell does not strip direction characters from device names |
| Unknown sender floods the user with requests | Each request needs consent and expires after the consent timeout; at most 32 wait at once (4 per address, 8 kept for Bluetooth), the rest are declined; the library holds at most 32 LAN sessions and 4 per address | Many addresses can hold the 32 LAN slots until the handshake and idle limits expire (90 s, 60 s); each session can hold about 10 MiB before consent |
| Partial files, no disk space check, any size | The library refuses an offer that is too large, has too many files or does not fit the free space with a reserve; files are received into a hidden folder, published only when complete, never overwritten, and removed when not finished | A crash, SIGKILL or power loss can leave the hidden folder with a partial file until the next receive into that folder; a sender can still fill the disk up to the free space minus the reserve with a transfer the user accepts |
| A stale prompt answers a newer transfer under the same id, or two answers race | One consent book: token per transfer, answered once, the entry removed before the answer is sent | The token is readable by any client of the session bus, so another process of the same user is not stopped by it |
| Man in the middle during pairing | Noise XX plus an 8-digit code compared by both users | The user confirms without comparing |
| Stranger starts a pairing | Pairing window must be opened by the user, expires, one at a time, needs both confirmations | While open, anyone on the LAN can make a code appear; the user must decline |
| Copy of name and MAC of a trusted device | MAC from the ARP table read when the prompt opened, same link only, option can be turned off; the lists of older versions (name and address only) were deleted once, with a notice | A LAN attacker can set both and is accepted silently |
| Hijack of the intent window of a paired computer | Intent needs a paired key, short-lived, used once, void after `Unpair` | Matched by source IP, so a host that can take that IP and reach the Quick Share port in that time is accepted |
| Flood of the trust port | Per-address rate limit, per-address and global caps, 10 s timeouts | Many addresses can fill the 32 slots and delay probes and pairing; transfers by consent still work |
| mDNS advert makes the core connect to an outside host | Probe only to local addresses | Any local address can be probed (a TCP connect to the trust port) |
| Theft of the identity key | File mode 0600, written through a private temp file | Not encrypted; another process of the same user can read it |
| Other process on the session bus calls the API (accept, trust, send, allow the open firewall zone, trust the current network) | None seen in the interface code: no check of the caller. The consent token only guards against stale prompts; `RequestWifiUpgrade` can grant the firewall consent to any caller. `TrustNetwork` still goes through polkit for each firewalld and NetworkManager change, and refuses open and WEP Wi-Fi, profiles NetworkManager does not save and `home` as the default zone | Same trust boundary as the user's session. Where polkit lets the user change firewalld without a password (an administrator at the computer on Fedora *(inferred)*), any program of the user can open the two ports in `home` through `TrustNetwork`, as it could by calling firewalld itself |
| A stranger sends from a trusted network, or from another network in the `home` zone | Every transfer still needs consent, a paired computer or a trusted device, and the receive limits apply. Trust refuses open and WEP Wi-Fi, its dialog asks for a network the user controls and warns that a wired profile can serve every wired network. In the background KuickShare only reads, apart from the rule moves at start, which run only when they need no prompt | The ports are open in `home`, not for one network: every network in it accepts connections. A wired profile trusted once covers every wired network it serves. A Wi-Fi network whose password is known can be copied under the same name, and the copy is trusted too *(inferred)*. A rule whose removal failed (a random port or a reset with firewalld stopped or its prompt refused) stays open until a start where it can be removed without a prompt, or the next port change or reset |
| A session client makes the core probe the system services (`WifiRequirements`) | The probes are read-only (`NoAutoStart`, polkit without interaction), one check runs at a time and forced calls are held to one run per 2 s; the report carries no SSIDs, MACs, IPs or device names | Any client of the session bus can still cause a probe and read the report, which says which services are missing. Read-only is by the code and fake-service tests, not observed on real services |
| Huge metadata bloats the history | Caps on files and text per entry | Entry count is bounded only by age |
| Rich-text or HTML injection through a remote name or text | Shell escapes names and text in notifications, labels use plain text | See next section |
| Leak of Wi-Fi password through the history, D-Bus or logs | Only the network name is kept; the password is never written to disk and stays in a bounded in-memory store (`wifi_credentials.rs`) whose `Debug` output is redacted, also in `rqs_lib` | The password is in the core's memory for up to 10 minutes (a process of the same user could read it) |
| Another process on the session bus joins the computer to a phone's network | None: `JoinNetwork` does not check the caller, like `AnswerTransfer`; it needs a transfer id with stored credentials, and the password is never sent to the caller | Same trust boundary as the user's session. A transfer started during the join (up to about 15 s) can lose its connection |
| Forged "trusted" display on a card | The trust label comes from the core's probe, not from the advert | Depends on the probe being correct |
| A nearby device uses the Bluetooth receiver (setting on) to read or cut a session | Only the device that opens the session with a valid connection request can write to it; one session at a time, new ones refused while one is live; a transfer still needs the user's consent and is never auto-accepted (ids `ble-N`) | A device can claim the slot in the instant between the phone's subscribe and its first write, and hold it while it keeps writing |
| A peer's upgrade offer points the computer at a hostile network | SSID and password are validated, the gateway must be a private address, the profile never takes the default route or DNS and is kept in memory | The computer joins a network chosen by the peer |
| The access point on the user's radio | Random 32-character key, profiles deleted afterwards and at start (unconditionally, before the D-Bus name is taken); NetworkManager's `dnsmasq` serves DHCP, so the daemon holds no extra privilege. The upgrade port is opened in firewalld's `nm-shared` zone first; if that fails the hotspot is refused before NetworkManager is touched and the transfer stays on Bluetooth (`WifiUpgradeBlocked`) | Only the upgrade port is open to whoever joined. With the user's consent for the session (memory only, revoked by a restart, `ResetSettings`, or any `RequestWifiUpgrade` without the consent, turning the upgrade off included; revoking tears down an open-zone hotspot) a firewalld refusal uses the `trusted` zone and every port is open, and a missing firewalld leaves the zone to NetworkManager, where another firewall may still block the phone or leave the ports open. Cleanup at stop is bounded at 2 s, so after a timeout or a crash a hotspot or a port may remain until the next start. Not hand-tested with a phone |

## Display of remote names

Remote names are data chosen by the sender. The shell handles them in three places:

- `CoreBridge::plain()` replaces `<` and `>` with the single angle quotes U+2039 and U+203A, so a name cannot be read as rich text by a label. It is applied to device names, file lists, trusted and allowed device names, and pairing peer names and messages, whether they come from live signals or from the history.
- The core's notifications (`src/core/notify.rs`) pass device name, PIN and text preview through `plain()`, which replaces `<` and `>` with the same angle quotes as `CoreBridge::plain()`. The preview is shortened first (200 characters).
- The text preview and the history text in the transfers page use `Text.PlainText`.

Not done: direction and zero-width characters are not removed from names shown in the UI. The core's guard covers file names only, so a device name can still contain them.

The "Open link" action appears only for received text that is a single `http://` or `https://` URL without spaces.

## Testing

Everything below runs in CI (`.github/workflows/ci.yml`), through `build/check.sh` in the Fedora 45 build image except the shell D-Bus check (the `lint` job), with `QT_QPA_PLATFORM=offscreen`, together with `cargo fmt --check`, Clippy with `-D warnings` and `qmllint` (see [CONTRIBUTING.md](../CONTRIBUTING.md#checks)).

| Layer | Where | Covers |
| --- | --- | --- |
| Rust unit tests | `#[cfg(test)]` in `src/core/*.rs` | Name guard, rate limiter, ARP parsing and the trusted-sender rule, settings round trip and defaults, history, stale transfer cleanup, event merging, local-address filter, final states, code format. `trust.rs` tests run two real nodes over loopback: pairing, declined pairing, strangers refused, unnamed computer, unpair, per-address and global connection limits. The keys and types of the `a{sv}` of `TransferUpdated` and `DeviceFound` equal `src/core/dbus-payloads.txt`. The zone policy, the receive state, `TrustNetwork`, the rule moves and their retry at start, the Trusted Wi-Fi guard (a guard read that never answers included), the watched signals and the 1 s settle run against a fake NetworkManager and firewalld (`link.rs`) or a fake of the link (`app.rs`) |
| Rust integration | `tests/core/dbus_api.rs` | Starts the real `kuickshared` binary and drives its D-Bus API as the shell does: default settings, persistence, reset, history remove, clear and expiry, legacy entries without an id, forgetting an unknown device, the removed methods and the read-only `WifiUpgrade`; the interface equals its committed introspection XML. Against fake BlueZ, NetworkManager, firewalld and polkit services on a private system bus (`tests/core/fake_services.rs`): the requirements report, and `LanReceive` read in the background without a write or a prompting polkit check, then `TrustNetwork` with its firewalld and NetworkManager calls in order and `LanReceive` following firewalld's signal afterwards. Without a system bus: a `StaticPort` write returns with `LanReceive` on the new port |
| Shell D-Bus calls | `tests/ci/test_shell_dbus_contract.py` (Python, in the `lint` job) | Reads `corebridge.cpp`, `corebridge.h`, `instance.cpp`, `transfermodel.cpp` and the QML as text and checks the members they name against the committed introspection XML, and the `a{sv}` keys they take against `src/core/dbus-payloads.txt` (see [Guaranteed by tests](dbus-api.md#guaranteed-by-tests)) |
| `CoreBridge` contract | `tests/shell/corebridge_contract_test.cpp`, run by `ctest` | `CoreBridge` against `tests/shell/fakecore.cpp`, a core built from the committed introspection XML that answers on its own thread and fails the test on anything the XML does not allow (unknown member, wrong argument or property type, Set of a read-only property). Covers what the shell reads (every property of `GetAll`, history, trusted and allowed devices, requirements reports, `TransferBusy`), what it writes (setters, sends, answers with their token, pairing, Wi-Fi upgrade, visibility), the error names it classifies, and a core that leaves, returns or is missing (the bridge then starts a stub `kuickshared`). The payloads its fake sends have the keys and types of `src/core/dbus-payloads.txt` |
| `CoreBridge` against the daemon | `tests/shell/corebridge_daemon_test.cpp`, run by `ctest` | `CoreBridge` against the real `kuickshared` (the binary `cargo` builds, named by `KUICKSHARE_TEST_DAEMON`; the test fails when it is missing), one daemon per case, on settings, history and paired computers written to a temp home and no system bus. Covers what the fake cannot: the JSON of `History`, `TrustedDevices`, `AllowedDevices` and `WifiRequirements` through the parsers of the shell, the types of the `a{ss}` of `LanReceive`, the `NotWaiting` and `InvalidArgs` error names, every property the bridge writes, with its wire type, `PropertiesChanged` of `VisibleUntil`, `TrustedChanged` after `Unpair`, the trusted-devices notice, `Quit`, and the pid file the core writes where `killStaleCore` reads it |
| Qt tests | `tests/shell/`, run by `ctest` | `TransferModel` (merging, final-state handling, history rows), `TransferFilterModel`, `DeviceModel`, Dolphin menu entry writing, Exec quoting, `CoreError` classification |
| `rqs_lib` | `cargo test -p rqs_lib` (not part of the root run: it is not a workspace member) | The upgrade hand-over, plain and encrypted, the Bluetooth receiver and sender and the scanner, in memory and over loopback, with a fake `WifiLink` |
| Hardware | `#[ignore]` tests in `rqs_lib` (`hdl::ble_scan`, `hdl::ble_send::dial`) | Scan, dial and send with a real adapter and phone, run by hand outside the container; see [Wi-Fi upgrade](wifi-direct.md) |

The integration tests never touch the desktop's bus. Each test starts its own `dbus-daemon` with a generated config (no service activation) and a socket in a temp directory, and runs the core with `DBUS_SESSION_BUS_ADDRESS`, `HOME`, `XDG_CONFIG_HOME`, `XDG_DATA_HOME` and `XDG_CACHE_HOME` pointing into the same directory. `dbus-daemon` must be installed. The Qt tests that need a bus (`corebridge_contract_test`, `corebridge_daemon_test`, `portalautostart_test`) start their own `dbus-daemon` the same way through `tests/shell/privatebus.h`, once per executable; the two `CoreBridge` tests share their process setup (`tests/shell/bridgetest.h`, which points `HOME` and the XDG directories into a temp directory) and build into `contract/` of the build folder next to a stub `kuickshared`, because the one in the build folder itself is a link to the real daemon. The daemon test starts the real one as a child, with the same environment as `tests/core/dbus_api.rs` gives it (the system bus points at a path that does not exist; one case gives it the test's own `XDG_CACHE_HOME`), and stops it after each case.

Not covered by automated tests:

- Real Quick Share transfers (with a phone or between two instances): the consent book and `consent_step` (consent, auto-accept, name guard) are tested with events made by hand and a fake MAC reader, and the library's receive limits and file handling with in-memory sessions; none of that ran against a phone. BLE, Wi-Fi and NetworkManager have no automated test with a real device: the firewall refusal and consent of the hotspot, the receive state, `TrustNetwork` and the Trusted Wi-Fi guard are tested against a fake NetworkManager and firewalld only, never against a real firewalld, NetworkManager or polkit.
- Pairing between two real computers; it is tested over loopback only.
- The desktop side of `CoreBridge` (clipboard, opening files and links, starting the core through the Flatpak portal or from the AppImage's `bin/`), the stop of discovery after its 30 s timer, notifications and the QML UI, beyond `qmllint`. The D-Bus side of `CoreBridge` is covered by the contract test against a fake core and, for the JSON replies, the error names and the signals listed above, by the daemon test. The values of the `a{sv}` of `TransferUpdated` and `DeviceFound`: the daemon only sends these signals for a phone or a peer on the network. Their keys and types are checked through `src/core/dbus-payloads.txt` (see [Guaranteed by tests](dbus-api.md#guaranteed-by-tests)).
- The Flatpak: only the headless smoke test above. Notifications, the file chooser and Dolphin reading the entry are unverified.
- The AppImage: `build/appimage/test-appimage.sh` is a headless smoke test in bare containers (Debian, Alpine, NixOS, and Ubuntu 22.04 under Xvfb without Wayland: the main window appears within 10 s). Following the desktop theme, tray, notifications, file dialogs, GPU rendering, Wayland and the first-launch dialog are unverified on a real desktop. The tarball installer: `build/test-tarball.sh`, also headless.

## Packaging

Three formats ship the same sources:

| | AppImage | Tarball | Flatpak |
|---|---|---|---|
| Libraries | Its own (Arch, Qt 6 and KF6, with ld.so and libc): runs on any distribution | System Qt 6 / KF6 | `org.kde.Platform` 6.11 |
| Build | `build/build-appimage.sh` | `build/build-tarball.sh` | `build/flatpak/build-flatpak.sh` |
| Distribution | GitHub release, with `.zsync` update information | GitHub release | Release asset (bundle) and a signed OSTree repository on GitHub Pages |
| Dolphin entry, autostart | Written by the app when you say so, with `$APPIMAGE` as `Exec` | Written by the installer and the app | Dolphin entry written by the app into the host's folder, autostart entry by the Background portal, both with `flatpak run` as `Exec` |

Outside the AppImage, every settings refresh runs `DolphinMenu::sync`, which makes the user's Dolphin entry match `dolphin_integration`: it writes it when on and no copy exists in the home or in a system data folder, and removes it when off. A copy in a system data folder such as `/usr/share/kio/servicemenus` is never touched, so turning the setting off does not hide it *(inferred, not tried on Plasma)*. The AppImage skips the write, so the first-start question stays the only way to add the entry.

```mermaid
flowchart LR
    H["build/build-host-payload.sh<br/>Fedora container: host-linked binaries,<br/>data, install.sh"] --> T["tarball"]
    R["Arch container: cargo + cmake<br/>quick-sharun bundle"] --> A["AppImage + .zsync"]
    T -->|"install.sh"| I["copy into ~/.local"]
```

### AppImage

Built the [Anylinux](https://github.com/pkgforge-dev/Anylinux-AppImages) way, in the Arch image `build/appimage/Containerfile.arch`, with `quick-sharun` (pinned by commit and SHA-256 in the Containerfile; it pins and checks `sharun`, `appimagetool` and the other helpers it downloads).

| Bundle | Content |
| --- | --- |
| Binaries | `kuickshare`, `kuickshared` |
| Runtime | The dynamic loader and libc, Qt 6 and KF6, the Qt and KF6 plugins (of the platform plugins only xcb, wayland, offscreen and minimal); Qt's own translations only into the languages of `po/LINGUAS`; of ICU's data, every collation and the locale and time-zone names of those languages, no legacy text codecs (`build/appimage/shrink_icu_data.py`) |
| QML | Only the modules the UI imports (`DEPLOY_QML=1` would copy about 450 MB), without the parts it never loads: Qt Virtual Keyboard, `Qt.labs.StyleKit`, and the Material, Universal, Imagine and FluentWinUI3 Controls styles |
| GPU drivers | None; the host's are used |
| Size | About 56 MiB |

- **Direct run.** The hook `build/appimage/anylinux.hook` (installed as `bin/00-kuickshare.hook`) lets a plain start run the bundled `kuickshare`. It sets `QT_QPA_PLATFORMTHEME=kde` (the bundle holds the Plasma platform theme and Breeze icons) so the app follows the host's theme, read from the host's `~/.config`.
- **Core.** The shell starts `kuickshared` through its `sharun` link `$APPDIR/bin/kuickshared`, so the core uses the bundled libc. Outside the bundle the shell starts it from its own folder.
- **`$APPIMAGE`.** The AppImage runs from a temporary mount, so `Launcher::inAppImage()` (`src/shell/launcher.h`) makes the Dolphin, autostart and menu entries point at the `$APPIMAGE` file.
  - Detection: `APPIMAGE` names an existing file and the program is inside `APPDIR`. A tarball installation started from a terminal that inherited `APPIMAGE` is therefore not taken for the AppImage.
  - Nothing is written by itself: the first start asks once (`src/shell/integration.cpp`, an information box in `Main.qml`), and the Preferences toggles write entries on demand.
- **Updates.** `appimagetool` embeds `gh-releases-zsync|the-beper|KuickShare|latest|KuickShare-x86_64.AppImage.zsync` (the tag of a release candidate instead of `latest`) and writes the `.zsync` file, which the release publishes.
- **Notices.** `build/appimage/bundled_licenses.py` traces every file to its Arch package and writes `share/licenses/io.github.the_beper.KuickShare/bundled/` (versions, licenses, notices and Arch packaging sources of about 140 packages, the written offer of the GPL and LGPL sources, and the tools' notices); it fails on a file or a license it cannot account for ([THIRD_PARTY.md](../THIRD_PARTY.md#system-software-and-bundled-libraries)).
- **Cache.** The Podman volume `kuickshare-appimage` keeps the cargo registry; each build uses a fresh `TMPDIR` because `quick-sharun` does not re-check cached files.
- **Test.** `build/appimage/test-appimage.sh` runs the AppImage with `--appimage-extract-and-run` (no FUSE):
  - Where: bare Debian, Alpine and `nixos/nix` containers with only `dbus`, plus Ubuntu 22.04 with Xvfb and no Wayland (the main window appears within 10 s).
  - Checks: the license files and the notices of the bundled packages are inside (a full `--appimage-extract` into a temporary folder), the core answers on D-Bus, no QML or plugin errors, only its own data is written, and a second launch hands its files over.

### Tarball

Built in three steps:

1. `build/build-host-payload.sh` builds `kuickshare` and `kuickshared` against the system's Qt 6 / KF6 in the Fedora image (`build/Containerfile`, started by `build/build-env.sh`, with rustup and the toolchain of `rust-toolchain.toml` kept in Podman volumes; the host needs no development packages).
2. The same script stages them in `dist/tmp/host` with the data files, the compiled translations (`msgfmt --check-format`, so a broken format string fails the build), the license files and `build/appimage/install.sh`.
3. `build/build-tarball.sh` packs that folder with a top-level `install.sh` into a reproducible `.tar.gz`.

- **Host libraries.** Qt 6 and KF6 are not bundled in the payload ([THIRD_PARTY.md](../THIRD_PARTY.md) lists them). The installer checks with `ldd` for missing libraries and for the QML modules `org/kde/kirigami` and `org/kde/kirigamiaddons/formcard`, and prints the `dnf` or `pacman` command if something is missing.
- **Install.** Binaries are copied to a `.new` file and moved into place, so an update does not hit "text file busy". A running instance is stopped first (SIGTERM, then SIGKILL after 5 s) and restarted afterwards. The Dolphin entry is not reinstalled if `dolphin_integration` is `false` in the settings. `~/.local/bin/kuickshare` is linked only if it is missing or already ours. The translations go to `~/.local/share/locale/<lang>/LC_MESSAGES/kuickshare.mo`, where KDE looks for them.
- **Uninstall.** `~/.local/share/kuickshare/uninstall.sh` removes the files above. User data stays unless `--purge` is given.
- **Test.** `build/test-tarball.sh` installs, updates and uninstalls (`--purge`) in the Fedora image with a throw-away `HOME`.

### Flatpak

The manifest is [`build/flatpak/io.github.the_beper.KuickShare.yml`](../build/flatpak/io.github.the_beper.KuickShare.yml): one module for the Rust core (offline, with `cargo-sources.json` generated from `Cargo.lock` by `flatpak-cargo-generator`) and one CMake module for the shell.

```mermaid
flowchart LR
    A["build/flatpak/build-flatpak.sh"] -->|"runs in"| B["podman image, Fedora 45 (build/flatpak/Containerfile)"]
    B --> C["flatpak-builder: KDE 6.11 SDK, rust-stable"]
    C --> D["OSTree repo + dist/KuickShare-{x86_64,aarch64}.flatpak"]
    D -->|"release.yml: prepare, sign, finish; publish-repo.sh"| E["GitHub Pages: repo/, .flatpakrepo, .flatpakref"]
```

- **Arches.** The build is for the host's arch, x86_64 or aarch64, each with its own pinned SDK, runtime and Rust commits (Flathub builds the arches separately). CI and the release build and smoke-test both on native runners, and the release publishes both in one signed repository, with one bundle per arch.
- **Build environment.** The container runs in rootless podman (the scripts refuse a rootful one) with `--security-opt unmask=ALL --cap-add SYS_ADMIN --cap-add NET_ADMIN` instead of `--privileged`: bwrap needs `/proc` unmasked to mount its own and those two capabilities to create namespaces (they hold inside the container's user namespace only). Runtimes and the build cache live in the podman volume `kuickshare-flatpak`, not on the host.
- **Sandbox holes.** The permissions are listed in the [usage guide](usage.md#flatpak). The shell must own `org.kde.kuickshare` (`KDBusService`; the app does not start without it). The tray item registers with its connection name, so it needs no name of its own (tested against a fake watcher).
- **Paths.** Inside the sandbox `XDG_*` point to `~/.var/app/<id>`, so `src/shell/launcher.h` finds the host's folder for the Dolphin entry in `/proc/self/mountinfo`.
  - Flatpak mounts the granted `kio/servicemenus` folder there at its host path. If it is not found, the default is `$HOME/.local/share`. The autostart entry needs no folder: the Background portal writes it.
  - `Exec` becomes `flatpak run --file-forwarding <id> @@ %F @@`, which hands the files to the sandbox through the document portal.
  - A download folder is accepted only under a mount that is not one of the sandbox's private ones (`/tmp`, `/run`, `/usr`, ...), or under a portal document or `/run/media`; otherwise files written there would be lost with the sandbox. This check is covered by unit tests on sample mount tables, not yet in a real sandbox.
- **Repository.** `release.yml` builds the commits unsigned and exports them on top of a clone of the `gh-pages` branch. Four jobs then make the signed site: `prepare-flatpak` (no key) adds them to the published repository, and `build/flatpak/publish-repo.sh` prunes it and writes the summary, `kuickshare.flatpakrepo` and `kuickshare.flatpakref` with the public key; `check-flatpak` (no key, another machine) checks what `prepare-flatpak` made and archives it; `sign-flatpak` (the only job with the secret `FLATPAK_GPG_PRIVATE_KEY`, approved once the checks are green) unpacks that archive against the hashes of `check-flatpak`, `prepare-flatpak` and `build-flatpak`, signs the new commits and the summary (ostree and flatpak still parse the commit objects and the config with the key at hand, content that was checked before) and makes no commit, appstream data or delta; `finish-flatpak` (no key) checks the result as a client with only the public key. There are no static deltas. The branch is replaced by a single commit each release so OSTree objects do not pile up in the git history. How to run and recover a release: [CONTRIBUTING.md](../CONTRIBUTING.md#releases); the checks of each step are in the header of its script in `build/release/`.
- **Test.** `build/flatpak/test-flatpak.sh` installs the bundle in a container with offscreen Qt, a private session bus, non-default `XDG_*` folders, a fake `StatusNotifierWatcher` and the document portal. It checks that:
  - every catalog of `po/LINGUAS` is inside the app (`separate-locales: false` in the manifest: a bundle carries no `.Locale` extension);
  - the sandbox grants exactly what [`build/flatpak/sandbox-permissions.txt`](../build/flatpak/sandbox-permissions.txt) lists (the manifest's `finish-args` plus what the KDE runtime adds), so a grant changes only together with that file;
  - the core answers on D-Bus;
  - the tray item registers;
  - the Dolphin entry lands in the host folder;
  - a file is forwarded to the sandbox;
  - a second launch hands over to the running instance.

  Notifications, the file chooser and Dolphin itself need a real Plasma session and are untested.
