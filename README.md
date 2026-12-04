# KuickShare

<p align="center">
  <img src="data/icons/hicolor/scalable/apps/io.github.the_beper.KuickShare.svg" width="112" alt="KuickShare icon" />
</p>

<p align="center">
  <b>Native KDE Plasma 6 app to send files, text and links to Android phones with Quick Share.</b><br>
  Send and receive with phones and other Quick Share devices on the same Wi-Fi network, with a Breeze interface, tray icon, Plasma notifications and a Dolphin menu entry.
</p>

<p align="center">
  <a href="https://github.com/the-beper/KuickShare/releases"><img src="https://img.shields.io/badge/Download-Flatpak-3b7086?logo=flatpak&logoColor=white" alt="Flatpak" /></a>
  <a href="https://github.com/the-beper/KuickShare/releases"><img src="https://img.shields.io/badge/Download-AppImage-16a085?logo=linux&logoColor=white" alt="AppImage" /></a>
  <a href="https://github.com/the-beper/KuickShare/actions/workflows/ci.yml"><img src="https://github.com/the-beper/KuickShare/actions/workflows/ci.yml/badge.svg" alt="CI" /></a>
  <img src="https://img.shields.io/badge/License-GPL--3.0--or--later-blue" alt="License" />
</p>

<table>
  <tr>
    <td>
      <picture>
        <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/dark/send-files.png">
        <img src="docs/screenshots/send-files.png" alt="The Send page with files ready to send">
      </picture>
    </td>
    <td>
      <picture>
        <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/dark/transfers.png">
        <img src="docs/screenshots/transfers.png" alt="The Transfers page with the history">
      </picture>
    </td>
  </tr>
</table>

## Why

[Packet](https://github.com/nozwock/packet) is a good Quick Share client, but it is a GTK4 + libadwaita app built for GNOME. KuickShare started from it and keeps its protocol work, with an interface written for Plasma.

KDE Connect would be the natural choice, but its data transfer has been unreliable on my machine. The problems seem related to `wpa_supplicant`, and switching to `iwd` would make my Wi-Fi card stop working.

## What it does

**Send and receive**
- Files, text and links with phones and other Quick Share devices on the same Wi-Fi network.
- Drag and drop, clipboard paste and **Send With KuickShare** in Dolphin.
- Accept or decline incoming transfers from a notification or from the Transfers page.

**Devices and history**
- Trusted devices (matched by name and MAC address) and paired KuickShare computers (8-digit code) can send without asking.
- History of past transfers, with automatic cleanup.

**Desktop integration**
- Tray icon, start at login, Do Not Disturb aware.
- English, Italian, Dutch and Turkish interface.

**Experimental, off by default**
- Send to and receive from a phone that shares no network with the computer, over Bluetooth and a temporary Wi-Fi link. See [Wi-Fi upgrade](docs/wifi-direct.md).

> [!NOTE]
> AirDrop cannot be supported. It needs Apple's AWDL Wi-Fi link, which on Linux works only with a few Wi-Fi chips that allow monitor mode and packet injection. Google's AirDrop support in Quick Share on Pixel phones relies on Android-side code and does not change the Quick Share protocol KuickShare speaks.

## Install

Three formats, all for KDE Plasma 6:

| Format | For | How |
|---|---|---|
| Flatpak | Any distribution, x86_64 and aarch64 (the aarch64 build was hand-tested on an ARM device, details not noted) | Install with the command below; updates arrive through the software center |
| AppImage | Any distribution | Download [`KuickShare-x86_64.AppImage`](https://github.com/the-beper/KuickShare/releases/latest/download/KuickShare-x86_64.AppImage) (stable link to the latest release), make it executable and run it. It brings its own libraries and installs nothing; use it with an AppImage manager such as [Gear Lever](https://github.com/mijorus/gearlever), [AM / AppMan](https://github.com/ivan-hc/AM) or [soar](https://github.com/pkgforge/soar) |
| Tarball | Fedora 45; other distributions with Qt 6.11 and KDE Frameworks 6, untested | Download `KuickShare-x86_64.tar.gz`, extract it and run `install.sh`: it installs into `~/.local` and uses the system libraries |

```sh
flatpak install --user https://the-beper.github.io/KuickShare/kuickshare.flatpakref
```

The KDE runtime comes from [Flathub](https://flathub.org/setup). Adding the repository separately, updating, uninstalling and the requirements are in the [usage guide](docs/usage.md).

## Documentation

- [Usage](docs/usage.md): install, update, uninstall, everyday use, trusted and paired devices.
- [Architecture](docs/architecture.md): design, security model, packaging.
- [Wi-Fi upgrade](docs/wifi-direct.md): transfers without a shared network (experimental), how it works, requirements, limits.
- [D-Bus API](docs/dbus-api.md): the interface of the background service.
- [Contributing](CONTRIBUTING.md): build, tests, translations, releases.
- [Security](SECURITY.md): reporting a vulnerability, known limits.

## Credits

KuickShare is derived from [Packet](https://github.com/nozwock/packet) and uses [`rqs_lib`](https://github.com/nozwock/rquickshare) for the Quick Share protocol. Dependencies are listed in [THIRD_PARTY.md](THIRD_PARTY.md).

## License

GPL-3.0-or-later. See [LICENSE](LICENSE), and [THIRD_PARTY.md](THIRD_PARTY.md) for the third-party code and data it uses. [`REUSE.toml`](REUSE.toml) gives the license of each file.

*KuickShare is an independent open-source project, not affiliated with or endorsed by Google.*

## AI disclosure
Generative AI assisted me in writing the code and drafting the documentation.
