//! `WifiLink` on top of NetworkManager's D-Bus API.
//!
//! Hosting creates an AP-mode WPA2 profile whose `shared` IPv4 method makes NetworkManager run
//! the DHCP server (its own `dnsmasq`, which must be installed); joining
//! connects to the phone's network as a client. All NetworkManager access goes
//! through the small `NmApi` trait so tests can fake it. The Wi-Fi key only
//! travels over D-Bus (never in a command line).
//!
//! It also judges what the LAN lets in for receiving (`lan_receive`) and, only on the user's request, opens the receive port in firewalld and writes the profile's zone (`open_receive_port`, `set_network_trust`).
//!
//! Flatpak: no `nmcli` is needed; the sandbox needs `--system-talk-name` for `org.freedesktop.NetworkManager`, and for `org.fedoraproject.FirewallD1` and `org.freedesktop.PolicyKit1` for the firewall.

use std::{
    collections::HashMap,
    io,
    net::Ipv4Addr,
    sync::Mutex as StdMutex,
    time::{Duration, Instant},
};

use rand::{RngExt, distr::Alphanumeric};
use rqs_lib::upgrade::{BoxFuture, WifiCredentials, WifiLink};
use tokio::{
    sync::{Mutex, MutexGuard, mpsc::UnboundedSender},
    time::sleep,
};

use crate::requirements::RuntimeEvidence;

const AP_PROFILE: &str = "kuickshare-ap";
const JOIN_PROFILE: &str = "kuickshare-join";
/// firewalld zone NetworkManager uses for connection sharing: it allows DHCP and DNS only, so the
/// upgrade port is opened in it for the transfer.
const SHARED_ZONE: &str = "nm-shared";
/// Used only with the user's consent for this session, when firewalld refuses to open the port:
/// every port is reachable by the phone that joined.
const OPEN_ZONE: &str = "trusted";
/// Used only with the user's consent for this session, when firewalld is not there: the zone is
/// left to NetworkManager (another firewall may still block the phone).
const DEFAULT_ZONE: &str = "";
/// The port opening expires by itself if the daemon dies before closing it.
const PORT_OPEN_SECS: i32 = 300;
/// Every profile we create starts with this; used to sweep leftovers.
const PROFILE_PREFIX: &str = "kuickshare-";

/// firewalld zones of networks that are not the user's own: a port opened there would be reachable by everyone on the network. No port is opened in them and the LAN is not offered; the hotspot may then take over the Wi-Fi device for the transfer and restore it afterwards (`HotspotPolicy` covers only the hotspot's firewall port, not that drop). Read only through `zone_trusted`.
const REFUSED_LAN_ZONES: &[&str] = &["public", "external", "dmz", "block", "drop"];

/// The only zones KuickShare writes to a profile: `home` when the user trusts the network, `public` when the user keeps it public.
pub const HOME_ZONE: &str = "home";
pub const PUBLIC_ZONE: &str = "public";

/// Whether `zone`, as firewalld applies it (never a profile's empty one), is one of the user's networks: the one policy for the LAN offer, the receive state and the hotspot guard.
pub fn zone_trusted(zone: &str) -> bool {
    !REFUSED_LAN_ZONES.contains(&zone)
}

const FIREWALLD: &str = "org.fedoraproject.FirewallD1";
/// firewalld's polkit action for reading a zone's settings (`getZoneSettings2`), from firewalld 2.5.2's D-Bus server.
const FIREWALL_CONFIG_INFO_ACTION: &str = "org.fedoraproject.FirewallD1.config.info";
/// polkit answers a check that may not ask anybody at once; a slower answer counts as a no.
const POLKIT_CHECK_TIMEOUT: Duration = Duration::from_secs(1);
/// The hotspot guard's reads (normally a few milliseconds); past this the Wi-Fi is taken over as before, so the phone's short join window is barely touched.
const STATION_CHECK_TIMEOUT: Duration = Duration::from_secs(1);
/// NM_SETTINGS_CONNECTION_FLAG_VOLATILE | _EXTERNAL: a profile NetworkManager deletes when it goes down, or one it made up for a connection set up outside it. An unsaved or generated one (0x1, 0x2) is fine: `Update2` with `UPDATE2_TO_DISK` saves it, as an edit in Plasma does.
const PROFILE_NOT_SAVED: u32 = 0x4 | 0x8;
/// NM_SETTINGS_UPDATE2_FLAG_TO_DISK, what libnm's `commit_changes(save_to_disk)` sends when firewalld writes a profile's zone.
const UPDATE2_TO_DISK: u32 = 0x1;
/// Profile names longer than this are cut for display.
const MAX_NETWORK_NAME: usize = 64;

/// An IPv4 address of a network device and the interface that owns it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct LanEndpoint {
    ip: Ipv4Addr,
    prefix: u8,
    iface: String,
}

/// The address to offer among the candidates (already limited to physical devices). An address on
/// a /31 or /32 has no neighbour that could be the phone, so it is never offered. The default
/// route's source is preferred only if it is one of the rest: a full-tunnel VPN owns the default
/// route, but its address is not a candidate. Without it, the first one is taken only if all of
/// them are on one network; otherwise the phone may be on either and `None` leaves the offer to the
/// hotspot rather than guessing.
fn select_lan_endpoint(candidates: &[LanEndpoint], route: Option<Ipv4Addr>) -> Option<LanEndpoint> {
    let usable: Vec<_> = candidates
        .iter()
        .filter(|e| e.ip.is_private() && e.prefix <= 30)
        .collect();
    if let Some(found) = route.and_then(|ip| usable.iter().copied().find(|e| e.ip == ip)) {
        return Some(found.clone());
    }
    let apart = usable.iter().enumerate().find_map(|(i, a)| {
        usable[i + 1..]
            .iter()
            .find(|b| !on_one_network(a, b))
            .map(|b| (a, b))
    });
    if let Some((a, b)) = apart {
        tracing::warn!(
            "LAN offer: {} and {} are on different networks and the default route uses neither; not guessing",
            a.iface,
            b.iface
        );
        return None;
    }
    usable.first().copied().cloned()
}

/// Whether each address is inside the other's subnet, by its own prefix.
fn on_one_network(a: &LanEndpoint, b: &LanEndpoint) -> bool {
    let inside = |of: &LanEndpoint, ip: Ipv4Addr| {
        let mask = (u64::from(u32::MAX) << (32 - of.prefix)) as u32;
        u32::from(of.ip) & mask == u32::from(ip) & mask
    };
    inside(a, b.ip) && inside(b, a.ip)
}

/// The source address the kernel picks for a public destination. Connecting a UDP socket sends
/// nothing; it only makes the kernel choose the route.
fn route_source() -> Option<Ipv4Addr> {
    use std::net::{IpAddr, UdpSocket};
    let socket = UdpSocket::bind("0.0.0.0:0").ok()?;
    socket.connect("8.8.8.8:53").ok()?;
    match socket.local_addr().ok()?.ip() {
        IpAddr::V4(ip) => Some(ip),
        IpAddr::V6(_) => None,
    }
}

// A fixed subnet can clash with a local network that uses 192.168.49.0/24.
const GATEWAY: Ipv4Addr = Ipv4Addr::new(192, 168, 49, 1);

/// The phone accepts a join attempt for only ~4-5 s, so a few short attempts.
const JOIN_ATTEMPTS: u32 = 4;
const JOIN_BUDGET: Duration = Duration::from_secs(15);
const JOIN_RETRY_DELAY: Duration = Duration::from_secs(1);
/// Attempts before the SSID is also tried as hidden.
const HIDDEN_AFTER: u32 = 2;
/// Per attempt: scan results are polled this many times, `AP_POLL_DELAY` apart. The Galaxy's
/// Wi-Fi Direct group was missing from the old 2.5 s window in every run (it showed up about 4 s
/// after the offer, inferred from the retry), hence 4.5 s.
const AP_POLLS: u32 = 10;
const AP_POLL_DELAY: Duration = Duration::from_millis(500);
/// Polls for the IPv4 address after the connection is up.
const IP_POLLS: u32 = 5;
const ACTIVATE_AP_TIMEOUT: Duration = Duration::from_secs(10);
const ACTIVATE_JOIN_TIMEOUT: Duration = Duration::from_secs(5);
/// A saved network is joined once, with the user waiting: no phone-side window to race.
/// Worst case of `join_saved`: this wait, plus the D-Bus calls before it (device, active
/// connection, add) and the teardown after a failure (deactivate, delete, re-activate the previous
/// connection), each normally a few milliseconds. It must stay well under the shell's 25 s D-Bus
/// timeout, hence 15 s.
const ACTIVATE_SAVED_TIMEOUT: Duration = Duration::from_secs(15);

const MIN_PSK: usize = 8;
const MAX_PSK: usize = 63;
const MAX_SSID: usize = 32;
/// 32 alphanumerics are ~190 bits, far out of reach of an offline attack on the handshake.
const PSK_LEN: usize = 32;

#[derive(Clone, Copy, Debug)]
pub struct Band {
    nm_name: &'static str,
    channel: u32,
    mhz: u32,
}

const BAND_5GHZ: Band = Band {
    nm_name: "a",
    channel: 36,
    mhz: 5180,
};
const BAND_2GHZ: Band = Band {
    nm_name: "bg",
    channel: 6,
    mhz: 2437,
};

// ---------------------------------------------------------------------------
// Connection settings (what is sent to NetworkManager)
// ---------------------------------------------------------------------------

/// Wi-Fi key that never shows up in `Debug` output.
#[derive(Clone)]
pub struct Secret(pub String);

impl std::fmt::Debug for Secret {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("Secret(<redacted>)")
    }
}

/// How a saved network authenticates; NetworkManager's `key-mgmt` follows from it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SavedSecurity {
    Open,
    WpaPsk,
    /// WPA3-SAE, which newer phones may report for a network.
    Sae,
}

#[derive(Clone, Copy, Debug)]
pub enum Kind {
    Ap(Band),
    Client {
        hidden: bool,
    },
    /// A network the user chose to join for good: saved, autoconnect, normal routing.
    Saved {
        security: SavedSecurity,
    },
}

/// Where NetworkManager keeps the profile: our own temporary ones never reach the disk.
fn persist_mode(kind: Kind) -> &'static str {
    match kind {
        Kind::Saved { .. } => "disk",
        Kind::Ap(_) | Kind::Client { .. } => "volatile",
    }
}

/// The `a{sv}` options of `AddAndActivateConnection2`. `bind-activation` ties a temporary
/// activation to our D-Bus connection: when the daemon exits NetworkManager drops it.
fn activation_options(kind: Kind) -> HashMap<&'static str, zbus::Variant<'static>> {
    let mut options = HashMap::from([("persist", zbus::Variant::from(persist_mode(kind)))]);
    if !matches!(kind, Kind::Saved { .. }) {
        options.insert("bind-activation", zbus::Variant::from("dbus-client"));
    }
    options
}

#[derive(Clone, Debug)]
pub struct ConnSettings {
    id: String,
    iface: String,
    ssid: Vec<u8>,
    psk: Secret,
    kind: Kind,
    /// The offered Wi-Fi Direct frequency, only for temporary client profiles.
    client_band: Option<Band>,
    /// firewalld zone of an access point; empty leaves the choice to NetworkManager.
    zone: &'static str,
}

fn invalid(msg: &str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidInput, msg)
}

impl ConnSettings {
    /// Rejects an SSID or key WPA/WPA3 cannot carry (the error never quotes either).
    fn new(id: &str, iface: &str, ssid: &str, psk: &str, kind: Kind) -> io::Result<Self> {
        if ssid.is_empty() || ssid.len() > MAX_SSID {
            return Err(invalid("Wi-Fi SSID must be 1..=32 bytes"));
        }
        if !(MIN_PSK..=MAX_PSK).contains(&psk.len()) {
            return Err(invalid("Wi-Fi key must be 8..=63 bytes"));
        }
        Ok(Self {
            id: id.to_owned(),
            iface: iface.to_owned(),
            ssid: ssid.as_bytes().to_vec(),
            psk: Secret(psk.to_owned()),
            kind,
            client_band: None,
            zone: "",
        })
    }

    /// A saved profile named after the network; `psk` is `None` only for an open network.
    fn saved(
        iface: &str,
        ssid: &str,
        security: SavedSecurity,
        psk: Option<&str>,
    ) -> io::Result<Self> {
        // The sweep of leftover temporary profiles would delete a saved one with such a name.
        if ssid.starts_with(PROFILE_PREFIX) {
            return Err(invalid(
                "Networks whose name starts with \"kuickshare-\" cannot be joined from here",
            ));
        }
        match (security, psk) {
            (SavedSecurity::WpaPsk | SavedSecurity::Sae, Some(psk)) => {
                Self::new(ssid, iface, ssid, psk, Kind::Saved { security })
            }
            (SavedSecurity::WpaPsk | SavedSecurity::Sae, None) => {
                Err(invalid("Wi-Fi key must be 8..=63 bytes"))
            }
            (SavedSecurity::Open, Some(_)) => Err(invalid("an open network has no key")),
            (SavedSecurity::Open, None) => {
                if ssid.is_empty() || ssid.len() > MAX_SSID {
                    return Err(invalid("Wi-Fi SSID must be 1..=32 bytes"));
                }
                Ok(Self {
                    id: ssid.to_owned(),
                    iface: iface.to_owned(),
                    ssid: ssid.as_bytes().to_vec(),
                    psk: Secret(String::new()),
                    kind: Kind::Saved {
                        security: SavedSecurity::Open,
                    },
                    client_band: None,
                    zone: "",
                })
            }
        }
    }
}

mod wire {
    use std::collections::HashMap;

    use zbus::Variant;

    use super::{ConnSettings, GATEWAY, Kind, SavedSecurity};

    pub type Dict = HashMap<&'static str, HashMap<&'static str, Variant<'static>>>;

    fn section<const N: usize>(
        entries: [(&'static str, Variant<'static>); N],
    ) -> HashMap<&'static str, Variant<'static>> {
        entries.into_iter().collect()
    }

    fn strings(items: &[&str]) -> Variant<'static> {
        Variant::from(items.iter().map(|s| (*s).to_owned()).collect::<Vec<_>>())
    }

    /// The `a{sa{sv}}` argument of `AddAndActivateConnection2`.
    pub fn dict(s: &ConnSettings) -> Dict {
        let mut conn = vec![
            ("id", Variant::from(s.id.clone())),
            ("type", Variant::from("802-11-wireless")),
            (
                "autoconnect",
                Variant::from(matches!(s.kind, Kind::Saved { .. })),
            ),
            ("interface-name", Variant::from(s.iface.clone())),
        ];
        let mut wireless = vec![("ssid", Variant::from(s.ssid.clone()))];
        let key_mgmt = match s.kind {
            Kind::Saved {
                security: SavedSecurity::Sae,
            } => "sae",
            _ => "wpa-psk",
        };
        let mut security = vec![
            ("key-mgmt", Variant::from(key_mgmt)),
            ("psk", Variant::from(s.psk.0.clone())),
        ];
        let (ipv4, ipv6);
        match s.kind {
            Kind::Ap(band) => {
                if !s.zone.is_empty() {
                    conn.push(("zone", Variant::from(s.zone)));
                }
                wireless.extend([
                    ("mode", Variant::from("ap")),
                    ("band", Variant::from(band.nm_name)),
                    ("channel", Variant::from(band.channel)),
                ]);
                security.extend([
                    ("proto", strings(&["rsn"])),
                    ("pairwise", strings(&["ccmp"])),
                    ("group", strings(&["ccmp"])),
                ]);
                let address = section([
                    ("address", Variant::from(GATEWAY.to_string())),
                    ("prefix", Variant::from(24u32)),
                ]);
                ipv4 = section([
                    ("method", Variant::from("shared")),
                    ("address-data", Variant::from(vec![address])),
                ]);
                ipv6 = section([("method", Variant::from("disabled"))]);
            }
            Kind::Client { hidden } => {
                wireless.extend([
                    ("mode", Variant::from("infrastructure")),
                    ("hidden", Variant::from(hidden)),
                ]);
                if let Some(band) = s.client_band {
                    wireless.extend([
                        ("band", Variant::from(band.nm_name)),
                        ("channel", Variant::from(band.channel)),
                    ]);
                }
                // The AP is not trusted: it must not provide the default route or DNS.
                ipv4 = section([
                    ("method", Variant::from("auto")),
                    ("never-default", Variant::from(true)),
                    ("ignore-auto-dns", Variant::from(true)),
                ]);
                ipv6 = section([("method", Variant::from("disabled"))]);
            }
            Kind::Saved { .. } => {
                // The user's own choice, like Plasma's "Connect": normal routing and DNS.
                wireless.push(("mode", Variant::from("infrastructure")));
                ipv4 = section([("method", Variant::from("auto"))]);
                ipv6 = section([("method", Variant::from("auto"))]);
            }
        }
        let mut dict = HashMap::from([
            ("connection", conn.into_iter().collect()),
            ("802-11-wireless", wireless.into_iter().collect()),
            ("802-11-wireless-security", security.into_iter().collect()),
            ("ipv4", ipv4),
            ("ipv6", ipv6),
        ]);
        // An open network has no security section at all.
        if matches!(
            s.kind,
            Kind::Saved {
                security: SavedSecurity::Open
            }
        ) {
            dict.remove("802-11-wireless-security");
        }
        dict
    }
}

// ---------------------------------------------------------------------------
// NetworkManager access
// ---------------------------------------------------------------------------

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct WifiDevice {
    /// D-Bus object path.
    path: String,
    iface: String,
}

/// A profile added by `add_and_activate` and its active connection (object paths).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Created {
    settings: String,
    active: String,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum NetworkKind {
    /// A Wi-Fi network this computer joined as a station.
    Wifi,
    Ethernet,
    /// A Wi-Fi access point, ad-hoc or mesh network this computer runs, or another type.
    Other,
}

/// The NetworkManager profile active on a LAN interface.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct LanNetwork {
    /// Settings object path.
    pub settings: String,
    pub uuid: String,
    /// The profile's name (`connection.id`), as Plasma shows it.
    pub id: String,
    /// The profile's own `connection.zone`; empty: the firewall's default zone applies.
    pub zone: String,
    /// Not open Wi-Fi: wired, or Wi-Fi with WPA. An open or OWE network can be cloned by anyone, and WEP, static or dynamic (`ieee8021x`), counts as open: its keys are broken.
    pub secured: bool,
    /// A profile `Update2` can save to disk: not volatile, not external.
    pub saved: bool,
    pub kind: NetworkKind,
}

impl LanNetwork {
    /// A network of the user's: a Wi-Fi station or wired connection that KuickShare did not create.
    fn is_users(&self) -> bool {
        self.kind != NetworkKind::Other && !self.id.starts_with(PROFILE_PREFIX)
    }
}

/// A profile as `GetSettings` returns it: sections, keys and values, without the secrets.
type SettingsDict = HashMap<String, HashMap<String, zbus::OwnedVariant>>;

fn setting<'a>(dict: &'a SettingsDict, section: &str, key: &str) -> Option<&'a str> {
    dict.get(section)?
        .get(key)
        .and_then(|v| <&str>::try_from(v).ok())
}

fn lan_network(settings: String, dict: &SettingsDict, flags: u32) -> LanNetwork {
    let text =
        |section: &str, key: &str| setting(dict, section, key).unwrap_or_default().to_owned();
    let wifi = setting(dict, "connection", "type") == Some("802-11-wireless");
    let kind = match setting(dict, "connection", "type") {
        Some("802-11-wireless")
            if matches!(
                setting(dict, "802-11-wireless", "mode"),
                None | Some("infrastructure")
            ) =>
        {
            NetworkKind::Wifi
        }
        Some("802-3-ethernet") => NetworkKind::Ethernet,
        _ => NetworkKind::Other,
    };
    LanNetwork {
        settings,
        uuid: text("connection", "uuid"),
        id: text("connection", "id"),
        zone: text("connection", "zone"),
        secured: !wifi
            || setting(dict, "802-11-wireless-security", "key-mgmt")
                .is_some_and(|k| !matches!(k, "owe" | "none" | "ieee8021x")),
        saved: flags & PROFILE_NOT_SAVED == 0,
        kind,
    }
}

/// What a firewalld zone lets in at runtime, as far as one TCP port is concerned.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct ZoneView {
    /// `default`, `ACCEPT`, `REJECT` or `DROP`.
    pub target: String,
    /// (port or range, protocol), such as (`1025-65535`, `tcp`).
    pub ports: Vec<(String, String)>,
}

/// Whether the zone lets TCP `port` in: its target accepts everything, or a tcp port or range holds it.
fn lets_in(view: &ZoneView, port: u16) -> bool {
    let holds = |spec: &str| match spec.split_once('-') {
        Some((low, high)) => match (low.parse::<u16>(), high.parse::<u16>()) {
            (Ok(low), Ok(high)) => (low..=high).contains(&port),
            _ => false,
        },
        None => spec.parse::<u16>() == Ok(port),
    };
    view.target == "ACCEPT"
        || view
            .ports
            .iter()
            .any(|(spec, protocol)| protocol == "tcp" && holds(spec))
}

/// The `getZoneSettings2` answer; empty entries may be left out.
fn zone_view_from(mut settings: HashMap<String, zbus::OwnedVariant>) -> zbus::Result<ZoneView> {
    let target = settings
        .remove("target")
        .map(String::try_from)
        .transpose()?
        .unwrap_or_default();
    let ports = settings
        .remove("ports")
        .map(Vec::<(String, String)>::try_from)
        .transpose()?
        .unwrap_or_default();
    Ok(ZoneView { target, ports })
}

/// Where a firewalld rule lives.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Layer {
    /// The saved configuration: kept across reloads and reboots.
    Permanent,
    /// The running firewall: applied at once, lost at the next reload.
    Runtime,
}

/// Whose a receive port rule is, after `open_receive_port`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PortRule {
    /// Added for KuickShare: removed when the port changes or the settings are reset.
    Ours,
    /// The saved zone already let the port in (the port, or a range holding it): never removed.
    AlreadyThere,
}

/// A failed `open_receive_port`. `saved_left`: the saved rule the call added could not be taken back, so it stays and is KuickShare's.
#[derive(Debug)]
pub struct OpenFailed {
    pub error: io::Error,
    pub saved_left: bool,
}

impl From<io::Error> for OpenFailed {
    fn from(error: io::Error) -> Self {
        Self {
            error,
            saved_left: false,
        }
    }
}

/// What this process asks firewalld, each behind polkit actions of its own (firewalld 2.5.2's D-Bus server).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum FirewallAccess {
    /// The zone of an interface and the default zone (`.info`).
    Zones,
    /// Those and the settings of a zone (`.info` and `.config.info`).
    ZoneSettings,
    /// Changes of its configuration, saved or at runtime (`.config`).
    Config,
}

impl FirewallAccess {
    fn actions(self) -> &'static [&'static str] {
        use crate::requirements::system::{FIREWALL_ACTION, FIREWALL_INFO_ACTION};
        match self {
            Self::Zones => &[FIREWALL_INFO_ACTION],
            Self::ZoneSettings => &[FIREWALL_INFO_ACTION, FIREWALL_CONFIG_INFO_ACTION],
            // The sync reads before it writes (`getZoneByName`, `queryPort`, `getDefaultZone`): every action it uses, so that none of them prompts.
            Self::Config => &[
                FIREWALL_ACTION,
                FIREWALL_INFO_ACTION,
                FIREWALL_CONFIG_INFO_ACTION,
            ],
        }
    }
}

/// The NetworkManager operations `NmLink` needs. Objects are D-Bus paths.
pub trait NmApi: Send + Sync {
    /// First Wi-Fi (not Wi-Fi P2P) device.
    fn wifi_device(&self) -> impl Future<Output = io::Result<WifiDevice>> + Send;
    /// Bit flags of `WirelessCapabilities` on that same Wi-Fi device.
    fn wifi_capabilities(&self, dev: &WifiDevice) -> impl Future<Output = io::Result<u32>> + Send;
    /// Settings objects whose id starts with `kuickshare-`.
    fn stale_profiles(&self) -> impl Future<Output = io::Result<Vec<String>>> + Send;
    /// Settings object of the connection active on the device, if any.
    fn current_profile(
        &self,
        dev: &WifiDevice,
    ) -> impl Future<Output = io::Result<Option<String>>> + Send;
    /// Adds the profile and starts activating it, pinned to `ap` when given.
    fn add_and_activate(
        &self,
        dev: &WifiDevice,
        ap: Option<&str>,
        settings: &ConnSettings,
    ) -> impl Future<Output = io::Result<Created>> + Send;
    /// Waits until the active connection is ACTIVATED; errors if it fails or times out.
    fn wait_activated(
        &self,
        active: &str,
        timeout: Duration,
    ) -> impl Future<Output = io::Result<()>> + Send;
    fn request_scan(&self, dev: &WifiDevice) -> impl Future<Output = io::Result<()>> + Send;
    /// Access point currently visible with exactly this SSID.
    fn find_ap(
        &self,
        dev: &WifiDevice,
        ssid: &[u8],
    ) -> impl Future<Output = io::Result<Option<String>>> + Send;
    fn ipv4(&self, dev: &WifiDevice) -> impl Future<Output = io::Result<Option<Ipv4Addr>>> + Send;
    fn deactivate(&self, active: &str) -> impl Future<Output = io::Result<()>> + Send;
    fn delete(&self, settings: &str) -> impl Future<Output = io::Result<()>> + Send;
    /// Opens a TCP port in the `nm-shared` firewalld zone until `close_port` (or a timeout).
    fn open_port(&self, port: u16) -> impl Future<Output = io::Result<()>> + Send;
    fn close_port(&self, port: u16) -> impl Future<Output = io::Result<()>> + Send;
    /// IPv4 addresses of the activated Ethernet and Wi-Fi devices: no bridge, tunnel, VPN or VM
    /// adapter. NetworkManager decides, not the interface name.
    fn lan_candidates(&self) -> impl Future<Output = io::Result<Vec<LanEndpoint>>> + Send;
    /// The source address of the default route, if known.
    fn route_source(&self) -> Option<Ipv4Addr>;
    /// The firewalld zone of the interface (the default zone if it has none); `None` means
    /// firewalld is absent.
    fn lan_zone(&self, iface: &str) -> impl Future<Output = io::Result<Option<String>>> + Send;
    /// Opens a TCP port in `zone` until `close_lan_port` (or a timeout). `AlreadyExists` when
    /// the zone already lets the port in (a range, as Fedora Workstation's zone opens
    /// 1025-65535): the port is reachable and there is nothing to close.
    fn open_lan_port(&self, zone: &str, port: u16) -> impl Future<Output = io::Result<()>> + Send;
    /// A port that is not open is not an error.
    fn close_lan_port(&self, zone: &str, port: u16) -> impl Future<Output = io::Result<()>> + Send;
    /// Activates an existing profile on the device.
    fn activate(
        &self,
        dev: &WifiDevice,
        settings: &str,
    ) -> impl Future<Output = io::Result<()>> + Send;
    /// The profile active on the interface, if any.
    fn network_of(
        &self,
        iface: &str,
    ) -> impl Future<Output = io::Result<Option<LanNetwork>>> + Send;
    /// `None`: firewalld is not running. Otherwise whether polkit grants this process `access` without asking the user; asks nobody itself.
    fn firewall_allows(
        &self,
        access: FirewallAccess,
    ) -> impl Future<Output = io::Result<Option<bool>>> + Send;
    /// The runtime settings of `zone`; only after `firewall_allows` said yes.
    fn zone_view(&self, zone: &str) -> impl Future<Output = io::Result<ZoneView>> + Send;
    fn default_zone(&self) -> impl Future<Output = io::Result<String>> + Send;
    /// Whether the saved configuration of `zone` has TCP `port` (the port, or a range holding it), so that adding it there would answer `AlreadyExists`.
    fn saved_port(&self, zone: &str, port: u16) -> impl Future<Output = io::Result<bool>> + Send;
    /// Adds TCP `port` to `zone` in `layer` (at runtime with no timeout). `AlreadyExists` when the layer already lets it in (the port, or a range holding it).
    fn add_receive_port(
        &self,
        layer: Layer,
        zone: &str,
        port: u16,
    ) -> impl Future<Output = io::Result<()>> + Send;
    /// A port the layer does not have is not an error.
    fn remove_receive_port(
        &self,
        layer: Layer,
        zone: &str,
        port: u16,
    ) -> impl Future<Output = io::Result<()>> + Send;
    /// Writes the saved profile's `connection.zone`, keeping everything else; NetworkManager applies it to the active connection at once. `PermissionDenied` when polkit refused.
    fn set_profile_zone(
        &self,
        settings: &str,
        zone: &str,
    ) -> impl Future<Output = io::Result<()>> + Send;
}

mod proxies {
    use std::collections::HashMap;

    use zbus::{ObjectPath, OwnedObjectPath, OwnedVariant, Variant, proxy};

    #[proxy(
        interface = "org.fedoraproject.FirewallD1.zone",
        default_service = "org.fedoraproject.FirewallD1",
        default_path = "/org/fedoraproject/FirewallD1"
    )]
    pub trait FirewallZone {
        #[zbus(name = "addPort")]
        fn add_port(
            &self,
            zone: &str,
            port: &str,
            protocol: &str,
            timeout: i32,
        ) -> zbus::Result<String>;
        #[zbus(name = "removePort")]
        fn remove_port(&self, zone: &str, port: &str, protocol: &str) -> zbus::Result<String>;
        #[zbus(name = "getZoneOfInterface")]
        fn get_zone_of_interface(&self, iface: &str) -> zbus::Result<String>;
        #[zbus(name = "getZoneSettings2")]
        fn get_zone_settings2(&self, zone: &str) -> zbus::Result<HashMap<String, OwnedVariant>>;
    }

    #[proxy(
        interface = "org.fedoraproject.FirewallD1",
        default_service = "org.fedoraproject.FirewallD1",
        default_path = "/org/fedoraproject/FirewallD1"
    )]
    pub trait Firewall {
        #[zbus(name = "getDefaultZone")]
        fn get_default_zone(&self) -> zbus::Result<String>;
    }

    #[proxy(
        interface = "org.fedoraproject.FirewallD1.config",
        default_service = "org.fedoraproject.FirewallD1",
        default_path = "/org/fedoraproject/FirewallD1/config"
    )]
    pub trait FirewallConfig {
        #[zbus(name = "getZoneByName")]
        fn get_zone_by_name(&self, zone: &str) -> zbus::Result<OwnedObjectPath>;
    }

    /// A zone's saved configuration, at the path `getZoneByName` gives.
    #[proxy(
        interface = "org.fedoraproject.FirewallD1.config.zone",
        default_service = "org.fedoraproject.FirewallD1"
    )]
    pub trait FirewallConfigZone {
        #[zbus(name = "addPort")]
        fn add_port(&self, port: &str, protocol: &str) -> zbus::Result<()>;
        #[zbus(name = "removePort")]
        fn remove_port(&self, port: &str, protocol: &str) -> zbus::Result<()>;
        #[zbus(name = "queryPort")]
        fn query_port(&self, port: &str, protocol: &str) -> zbus::Result<bool>;
    }

    #[proxy(
        interface = "org.freedesktop.NetworkManager",
        default_service = "org.freedesktop.NetworkManager",
        default_path = "/org/freedesktop/NetworkManager"
    )]
    pub trait Manager {
        fn get_devices(&self) -> zbus::Result<Vec<OwnedObjectPath>>;

        fn get_device_by_ip_iface(&self, iface: &str) -> zbus::Result<OwnedObjectPath>;

        fn add_and_activate_connection2(
            &self,
            connection: HashMap<&str, HashMap<&str, Variant<'_>>>,
            device: &ObjectPath<'_>,
            specific_object: &ObjectPath<'_>,
            options: HashMap<&str, Variant<'_>>,
        ) -> zbus::Result<(
            OwnedObjectPath,
            OwnedObjectPath,
            HashMap<String, OwnedVariant>,
        )>;

        fn activate_connection(
            &self,
            connection: &ObjectPath<'_>,
            device: &ObjectPath<'_>,
            specific_object: &ObjectPath<'_>,
        ) -> zbus::Result<OwnedObjectPath>;

        fn deactivate_connection(&self, active_connection: &ObjectPath<'_>) -> zbus::Result<()>;
    }

    #[proxy(
        interface = "org.freedesktop.NetworkManager.Settings",
        default_service = "org.freedesktop.NetworkManager",
        default_path = "/org/freedesktop/NetworkManager/Settings"
    )]
    pub trait Settings {
        fn list_connections(&self) -> zbus::Result<Vec<OwnedObjectPath>>;
    }

    #[proxy(
        interface = "org.freedesktop.NetworkManager.Settings.Connection",
        default_service = "org.freedesktop.NetworkManager"
    )]
    pub trait Profile {
        fn get_settings(&self) -> zbus::Result<HashMap<String, HashMap<String, OwnedVariant>>>;
        fn delete(&self) -> zbus::Result<()>;
        fn update2(
            &self,
            settings: HashMap<String, HashMap<String, OwnedVariant>>,
            flags: u32,
            args: HashMap<&str, Variant<'_>>,
        ) -> zbus::Result<HashMap<String, OwnedVariant>>;
        /// `NMSettingsConnectionFlags`.
        #[zbus(property)]
        fn flags(&self) -> zbus::Result<u32>;
    }

    #[proxy(
        interface = "org.freedesktop.NetworkManager.Connection.Active",
        default_service = "org.freedesktop.NetworkManager"
    )]
    pub trait ActiveConn {
        /// Named apart from the `StateChanged` signal's stream.
        #[zbus(property, name = "State")]
        fn current_state(&self) -> zbus::Result<u32>;

        #[zbus(signal)]
        fn state_changed(&self, state: u32, reason: u32) -> zbus::Result<()>;
    }

    #[proxy(
        interface = "org.freedesktop.NetworkManager.Device",
        default_service = "org.freedesktop.NetworkManager"
    )]
    pub trait Device {
        #[zbus(property)]
        fn device_type(&self) -> zbus::Result<u32>;
        /// `NMDeviceState`.
        #[zbus(property, name = "State")]
        fn device_state(&self) -> zbus::Result<u32>;
        #[zbus(property)]
        fn interface(&self) -> zbus::Result<String>;
        #[zbus(property)]
        fn active_connection(&self) -> zbus::Result<OwnedObjectPath>;
        #[zbus(property)]
        fn ip4_config(&self) -> zbus::Result<OwnedObjectPath>;
    }

    #[proxy(
        interface = "org.freedesktop.NetworkManager.Device.Wireless",
        default_service = "org.freedesktop.NetworkManager"
    )]
    pub trait Wireless {
        fn request_scan(&self, options: HashMap<&str, Variant<'_>>) -> zbus::Result<()>;
        #[zbus(property)]
        fn wireless_capabilities(&self) -> zbus::Result<u32>;
        #[zbus(property)]
        fn access_points(&self) -> zbus::Result<Vec<OwnedObjectPath>>;
    }

    #[proxy(
        interface = "org.freedesktop.NetworkManager.AccessPoint",
        default_service = "org.freedesktop.NetworkManager"
    )]
    pub trait AccessPoint {
        #[zbus(property)]
        fn ssid(&self) -> zbus::Result<Vec<u8>>;
    }

    #[proxy(
        interface = "org.freedesktop.NetworkManager.IP4Config",
        default_service = "org.freedesktop.NetworkManager"
    )]
    pub trait Ip4Config {
        #[zbus(property)]
        fn address_data(&self) -> zbus::Result<Vec<HashMap<String, OwnedVariant>>>;
    }
}

use proxies::*;
use zbus::{Connection, ObjectPath, proxy::CacheProperties};

/// NM_DEVICE_TYPE_ETHERNET / _WIFI
const DEVICE_TYPE_ETHERNET: u32 = 1;
const DEVICE_TYPE_WIFI: u32 = 2;
/// NM_DEVICE_STATE_ACTIVATED
const DEVICE_STATE_ACTIVATED: u32 = 100;
/// NM_ACTIVE_CONNECTION_STATE_ACTIVATED / _DEACTIVATED
const STATE_ACTIVATED: u32 = 2;
const STATE_DEACTIVATED: u32 = 4;
const NO_OBJECT: &str = "/";
/// NM_WIFI_DEVICE_CAP_FREQ_VALID / FREQ_2GHZ / FREQ_5GHZ.
const FREQ_VALID: u32 = 0x100;
#[cfg(test)]
const FREQ_2GHZ: u32 = 0x200;
const FREQ_5GHZ: u32 = 0x400;

/// Only a connected Ethernet or Wi-Fi device is a LAN the phone can share with us.
fn is_lan_device(device_type: u32, state: u32) -> bool {
    matches!(device_type, DEVICE_TYPE_ETHERNET | DEVICE_TYPE_WIFI)
        && state == DEVICE_STATE_ACTIVATED
}

/// The address and prefix length of one NetworkManager `AddressData` entry. A missing prefix, or
/// one above 32, counts as a host address (32).
fn address_entry(mut entry: HashMap<String, zbus::OwnedVariant>) -> Option<(Ipv4Addr, u8)> {
    let ip = entry
        .remove("address")
        .and_then(|v| String::try_from(v).ok())
        .and_then(|s| s.parse().ok())?;
    let prefix = entry
        .remove("prefix")
        .and_then(|v| u32::try_from(v).ok())
        .and_then(|p| u8::try_from(p).ok())
        .filter(|p| *p <= 32)
        .unwrap_or(32);
    Some((ip, prefix))
}

/// The first address with room for a neighbour (prefix 30 or shorter), else the first one: a
/// /32 listed before the device's /24 must not hide the device from the LAN offer.
fn preferred_address(
    mut addresses: impl Iterator<Item = (Ipv4Addr, u8)>,
) -> Option<(Ipv4Addr, u8)> {
    let first = addresses.next()?;
    if first.1 <= 30 {
        return Some(first);
    }
    Some(addresses.find(|(_, prefix)| *prefix <= 30).unwrap_or(first))
}

/// `None` means NM did not report valid band information; keep legacy behavior then.
fn supports_5ghz(flags: u32) -> Option<bool> {
    (flags & FREQ_VALID != 0).then_some(flags & FREQ_5GHZ != 0)
}

/// The Wi-Fi Direct offer may carry 0/-1 or invalid channels. Pin only known channels.
fn band_from_frequency(mhz: u32) -> Option<Band> {
    if (2412..=2472).contains(&mhz) && (mhz - 2412).is_multiple_of(5) {
        return Some(Band {
            nm_name: "bg",
            channel: (mhz - 2407) / 5,
            mhz,
        });
    }
    if mhz > 5000 && (mhz - 5000).is_multiple_of(5) {
        let channel = (mhz - 5000) / 5;
        if (36..=64).contains(&channel) && (channel - 36).is_multiple_of(4)
            || (100..=144).contains(&channel) && (channel - 100).is_multiple_of(4)
            || (149..=177).contains(&channel) && (channel - 149).is_multiple_of(4)
        {
            return Some(Band {
                nm_name: "a",
                channel,
                mhz,
            });
        }
    }
    None
}

fn io_err(e: impl std::fmt::Display) -> io::Error {
    io::Error::other(format!("NetworkManager: {e}"))
}

/// What a failed firewalld call says about the firewall.
#[derive(Debug, PartialEq, Eq)]
enum FirewallFault {
    /// firewalld is not there: nobody owns its name, or the system bus cannot be reached.
    Missing,
    /// firewalld (or the bus policy, or polkit) refused the change.
    Denied,
    /// Any other error; handled like a refusal, and logged.
    Other,
}

fn classify_firewall_error(e: &zbus::Error) -> FirewallFault {
    use zbus::fdo::Error as Fdo;
    match e {
        zbus::Error::FDO(f) => match **f {
            Fdo::ServiceUnknown(_)
            | Fdo::NameHasNoOwner(_)
            | Fdo::Disconnected(_)
            | Fdo::NoServer(_)
            | Fdo::SpawnExecFailed(_)
            | Fdo::SpawnForkFailed(_)
            | Fdo::SpawnChildExited(_)
            | Fdo::SpawnChildSignaled(_)
            | Fdo::SpawnFailed(_)
            | Fdo::SpawnFailedToSetup(_)
            | Fdo::SpawnConfigInvalid(_) => FirewallFault::Missing,
            Fdo::AccessDenied(_) | Fdo::AuthFailed(_) => FirewallFault::Denied,
            _ => FirewallFault::Other,
        },
        zbus::Error::InputOutput(_) | zbus::Error::Address(_) => FirewallFault::Missing,
        // firewalld's own refusal (polkit): its error carries NOT_AUTHORIZED, or asks for an
        // interactive authorization that nobody can give here.
        zbus::Error::MethodError(name, detail, _)
            if name.as_str().ends_with("InteractiveAuthorizationRequired")
                || detail
                    .as_deref()
                    .is_some_and(|d| d.contains("NOT_AUTHORIZED")) =>
        {
            FirewallFault::Denied
        }
        _ => FirewallFault::Other,
    }
}

/// An error of the firewalld call. `NotFound` means firewalld is not there and `PermissionDenied` that it (or polkit) refused; anything else is a failure of firewalld itself. All but `NotFound` stop an unconsented hotspot.
fn firewall_err(e: zbus::Error) -> io::Error {
    let kind = match classify_firewall_error(&e) {
        FirewallFault::Missing => io::ErrorKind::NotFound,
        FirewallFault::Denied => io::ErrorKind::PermissionDenied,
        FirewallFault::Other => {
            tracing::warn!("unexpected error from firewalld, taken as a refusal: {e:?}");
            io::ErrorKind::Other
        }
    };
    io::Error::new(kind, format!("firewalld: {e}"))
}

/// An error of NetworkManager's settings. `PermissionDenied` when polkit (or the user at its prompt) refused.
fn profile_err(e: zbus::Error) -> io::Error {
    let denied = match &e {
        zbus::Error::FDO(f) => matches!(
            **f,
            zbus::fdo::Error::AccessDenied(_) | zbus::fdo::Error::AuthFailed(_)
        ),
        zbus::Error::MethodError(name, ..) => name.as_str().ends_with("PermissionDenied"),
        _ => false,
    };
    if denied {
        io::Error::new(
            io::ErrorKind::PermissionDenied,
            format!("NetworkManager: {e}"),
        )
    } else {
        io_err(e)
    }
}

fn path(p: &str) -> zbus::Result<ObjectPath<'_>> {
    ObjectPath::try_from(p)
}

/// The error of a call on an object, or a connection, that no longer exists. `UnknownMethod` is
/// not one: it also says the object is not what we think it is.
fn is_gone(e: &zbus::Error) -> bool {
    match e {
        zbus::Error::FDO(f) => matches!(**f, zbus::fdo::Error::UnknownObject(_)),
        zbus::Error::MethodError(name, ..) => ["UnknownConnection", "UnknownObject"]
            .iter()
            .any(|suffix| name.as_str().ends_with(suffix)),
        _ => false,
    }
}

/// firewalld's answer to `addPort` for a port the zone already lets in.
fn is_port_already_enabled(e: &zbus::Error) -> bool {
    matches!(e, zbus::Error::MethodError(_, Some(detail), _) if detail.contains("ALREADY_ENABLED"))
}

/// firewalld's answer to `removePort` for a port that is not open.
fn is_port_not_enabled(e: &zbus::Error) -> bool {
    matches!(e, zbus::Error::MethodError(_, Some(detail), _) if detail.contains("NOT_ENABLED"))
}

/// Real implementation on the system bus.
pub struct DbusNm {
    conn: tokio::sync::OnceCell<Connection>,
}

macro_rules! proxy_at {
    ($proxy:ident, $c:expr, $path:expr) => {
        $proxy::builder($c)
            .path($path)
            .cache_properties(CacheProperties::No)
            .build()
            .await?
    };
}

/// Which of the devices (in `GetDevices` order, by `DeviceType`) the runtime uses for the hotspot
/// and for joining: the first Wi-Fi (not Wi-Fi P2P) one. The one place this is decided: the
/// requirements report judges the same device (`requirements::system`).
pub(crate) fn select_wifi_device(types: &[u32]) -> Option<usize> {
    types.iter().position(|t| *t == DEVICE_TYPE_WIFI)
}

/// The first Wi-Fi device of `paths` (in `GetDevices` order): the types are read one by one and
/// reading stops as soon as `select_wifi_device` finds one, so a device that comes after it (a
/// veth, a bridge or a USB adapter that vanishes meanwhile) is never touched. A device whose type
/// cannot be read is skipped.
async fn first_wifi<P, F, Fut>(paths: Vec<P>, mut kind: F) -> Option<P>
where
    P: std::fmt::Display + Clone,
    F: FnMut(P) -> Fut,
    Fut: std::future::Future<Output = zbus::Result<u32>>,
{
    let mut types = Vec::new();
    let mut read = Vec::new();
    for p in paths {
        match kind(p.clone()).await {
            Ok(t) => {
                types.push(t);
                read.push(p);
            }
            Err(e) => {
                tracing::debug!("skipping device {p}: {e}");
                continue;
            }
        }
        if select_wifi_device(&types).is_some() {
            break;
        }
    }
    select_wifi_device(&types).and_then(|i| read.into_iter().nth(i))
}

impl DbusNm {
    fn new() -> Self {
        Self {
            conn: tokio::sync::OnceCell::new(),
        }
    }

    async fn conn(&self) -> zbus::Result<&Connection> {
        self.conn.get_or_try_init(Connection::system).await
    }

    async fn wifi_device_z(&self) -> zbus::Result<Option<WifiDevice>> {
        let c = self.conn().await?;
        let paths = ManagerProxy::new(c).await?.get_devices().await?;
        let Some(path) = first_wifi(paths, |p: zbus::OwnedObjectPath| async move {
            proxy_at!(DeviceProxy, c, p.as_str()).device_type().await
        })
        .await
        else {
            return Ok(None);
        };
        Ok(Some(WifiDevice {
            iface: proxy_at!(DeviceProxy, c, path.as_str()).interface().await?,
            path: path.to_string(),
        }))
    }

    async fn stale_profiles_z(&self) -> zbus::Result<Vec<String>> {
        let c = self.conn().await?;
        let mut stale = Vec::new();
        for p in SettingsProxy::new(c).await?.list_connections().await? {
            let profile = proxy_at!(ProfileProxy, c, p.as_str());
            let mut settings = match profile.get_settings().await {
                Ok(s) => s,
                Err(e) => {
                    tracing::debug!("skipping unreadable profile {p}: {e}");
                    continue;
                }
            };
            let id = settings
                .remove("connection")
                .and_then(|mut s| s.remove("id"))
                .and_then(|v| String::try_from(v).ok());
            if id.is_some_and(|id| id.starts_with(PROFILE_PREFIX)) {
                stale.push(p.to_string());
            }
        }
        Ok(stale)
    }

    /// Settings object of the connection active on the device at `device`, if any.
    async fn profile_at(&self, device: &str) -> zbus::Result<Option<String>> {
        let c = self.conn().await?;
        let active = proxy_at!(DeviceProxy, c, device)
            .active_connection()
            .await?;
        if active.as_str() == NO_OBJECT {
            return Ok(None);
        }
        let profile = proxy_at!(ActiveConnProxy, c, active.as_str())
            .inner()
            .get_property::<zbus::OwnedObjectPath>("Connection")
            .await?;
        Ok(Some(profile.to_string()))
    }

    async fn network_of_z(&self, iface: &str) -> zbus::Result<Option<LanNetwork>> {
        let c = self.conn().await?;
        let device = ManagerProxy::new(c)
            .await?
            .get_device_by_ip_iface(iface)
            .await?;
        let Some(settings) = self.profile_at(device.as_str()).await? else {
            return Ok(None);
        };
        let (flags, dict) = {
            let profile = proxy_at!(ProfileProxy, c, settings.as_str());
            (profile.flags().await?, profile.get_settings().await?)
        };
        Ok(Some(lan_network(settings, &dict, flags)))
    }

    /// Whether firewalld owns its name, then whether polkit allows each action of `access` without a prompt.
    async fn firewall_allows_z(&self, access: FirewallAccess) -> zbus::Result<Option<bool>> {
        use crate::requirements::{
            engine::Budget,
            facts::{Obs, PolkitVerdict},
            system::check_authorization,
        };
        let c = self.conn().await?;
        let running = zbus::fdo::DBusProxy::new(c)
            .await?
            .name_has_owner(zbus::names::BusName::try_from(FIREWALLD)?)
            .await?;
        if !running {
            return Ok(None);
        }
        let budget = Budget {
            per_call: POLKIT_CHECK_TIMEOUT,
            deadline: tokio::time::Instant::now() + 2 * POLKIT_CHECK_TIMEOUT,
        };
        for &action in access.actions() {
            let verdict = check_authorization(c, &budget, action).await;
            if !matches!(verdict, Obs::Got(PolkitVerdict::Authorized)) {
                tracing::debug!("polkit does not allow {action} without asking: {verdict:?}");
                return Ok(Some(false));
            }
        }
        Ok(Some(true))
    }

    async fn add_and_activate_z(
        &self,
        dev: &WifiDevice,
        ap: Option<&str>,
        settings: &ConnSettings,
    ) -> zbus::Result<Created> {
        let c = self.conn().await?;
        let dict = wire::dict(settings)
            .into_iter()
            .map(|(k, v)| (k, v.into_iter().collect()))
            .collect();
        // The long-lived OnceCell D-Bus connection owns the temporary activation. When the daemon
        // exits, NM drops it, restores normal autoconnect and deletes the volatile profile
        // *(inferred)*: the effect is not yet observed with a `kill -9` (see the hand tests).
        // `bind-activation` needs no fallback for old NetworkManager: it came with
        // `AddAndActivateConnection2` itself (1.16; its `nm-manager.c` already accepts
        // `dbus-client`, whereas the API docs of 1.16 to 1.36 wrongly say `dbus-name`).
        let options = activation_options(settings.kind);
        let (settings, active, _) = ManagerProxy::new(c)
            .await?
            .add_and_activate_connection2(
                dict,
                &path(&dev.path)?,
                &path(ap.unwrap_or(NO_OBJECT))?,
                options,
            )
            .await?;
        Ok(Created {
            settings: settings.to_string(),
            active: active.to_string(),
        })
    }

    async fn wait_activated_z(&self, active: &str, limit: Duration) -> zbus::Result<()> {
        use futures_util::StreamExt;

        let c = self.conn().await?;
        let conn = proxy_at!(ActiveConnProxy, c, active);
        // Subscribe first, then read the current state: no transition is missed.
        let mut changes = conn.receive_state_changed().await?;
        let mut state = conn.current_state().await?;
        // The reason NetworkManager gave for the latest change (none for the state read above).
        let mut reason = None;
        let wait = async {
            loop {
                match state {
                    STATE_ACTIVATED => return Ok(()),
                    STATE_DEACTIVATED => {
                        // The raw `NMActiveConnectionStateReason`, logged as it is: no guess at
                        // the cause (such as a missing dnsmasq) is made from it.
                        return Err(zbus::Error::Failure(match reason {
                            Some(r) => format!(
                                "connection was deactivated (NetworkManager reason code {r})"
                            ),
                            None => "connection was deactivated".into(),
                        }));
                    }
                    _ => {}
                }
                let Some(signal) = changes.next().await else {
                    return Err(zbus::Error::Failure("signal stream ended".into()));
                };
                let args = signal.args()?;
                state = args.state;
                reason = Some(args.reason);
            }
        };
        tokio::time::timeout(limit, wait)
            .await
            .unwrap_or_else(|_| Err(zbus::Error::Failure("activation timed out".into())))
    }

    async fn find_ap_z(&self, dev: &WifiDevice, ssid: &[u8]) -> zbus::Result<Option<String>> {
        let c = self.conn().await?;
        let wireless = proxy_at!(WirelessProxy, c, dev.path.as_str());
        for p in wireless.access_points().await? {
            let ap = proxy_at!(AccessPointProxy, c, p.as_str());
            // An AP can vanish between the listing and this read.
            if ap.ssid().await.is_ok_and(|s| s == ssid) {
                return Ok(Some(p.to_string()));
            }
        }
        Ok(None)
    }

    async fn ipv4_z(&self, dev: &WifiDevice) -> zbus::Result<Option<Ipv4Addr>> {
        Ok(self.ipv4_at(&dev.path).await?.map(|(ip, _)| ip))
    }

    /// The IPv4 address of the device at `device`, with its prefix length (see
    /// `preferred_address`).
    async fn ipv4_at(&self, device: &str) -> zbus::Result<Option<(Ipv4Addr, u8)>> {
        let c = self.conn().await?;
        let cfg = proxy_at!(DeviceProxy, c, device).ip4_config().await?;
        if cfg.as_str() == NO_OBJECT {
            return Ok(None);
        }
        let entries = proxy_at!(Ip4ConfigProxy, c, cfg.as_str())
            .address_data()
            .await?;
        Ok(preferred_address(
            entries.into_iter().filter_map(address_entry),
        ))
    }

    async fn lan_candidates_z(&self) -> zbus::Result<Vec<LanEndpoint>> {
        let c = self.conn().await?;
        let mut found = Vec::new();
        for p in ManagerProxy::new(c).await?.get_devices().await? {
            let device = proxy_at!(DeviceProxy, c, p.as_str());
            // A device can vanish while the list is read.
            let (Ok(kind), Ok(state)) = (device.device_type().await, device.device_state().await)
            else {
                continue;
            };
            if !is_lan_device(kind, state) {
                continue;
            }
            if let (Ok(iface), Ok(Some((ip, prefix)))) =
                (device.interface().await, self.ipv4_at(p.as_str()).await)
            {
                found.push(LanEndpoint { ip, prefix, iface });
            }
        }
        Ok(found)
    }
}

impl NmApi for DbusNm {
    async fn wifi_device(&self) -> io::Result<WifiDevice> {
        self.wifi_device_z()
            .await
            .map_err(io_err)?
            .ok_or_else(|| io::Error::new(io::ErrorKind::NotFound, "no Wi-Fi device found"))
    }

    async fn wifi_capabilities(&self, dev: &WifiDevice) -> io::Result<u32> {
        async {
            let conn = self.conn().await?;
            proxy_at!(WirelessProxy, conn, dev.path.as_str())
                .wireless_capabilities()
                .await
        }
        .await
        .map_err(io_err)
    }

    async fn stale_profiles(&self) -> io::Result<Vec<String>> {
        self.stale_profiles_z().await.map_err(io_err)
    }

    async fn current_profile(&self, dev: &WifiDevice) -> io::Result<Option<String>> {
        self.profile_at(&dev.path).await.map_err(io_err)
    }

    async fn add_and_activate(
        &self,
        dev: &WifiDevice,
        ap: Option<&str>,
        settings: &ConnSettings,
    ) -> io::Result<Created> {
        self.add_and_activate_z(dev, ap, settings)
            .await
            .map_err(io_err)
    }

    async fn wait_activated(&self, active: &str, timeout: Duration) -> io::Result<()> {
        self.wait_activated_z(active, timeout).await.map_err(io_err)
    }

    async fn request_scan(&self, dev: &WifiDevice) -> io::Result<()> {
        async {
            let c = self.conn().await?;
            proxy_at!(WirelessProxy, c, dev.path.as_str())
                .request_scan(Default::default())
                .await
        }
        .await
        .map_err(io_err)
    }

    async fn find_ap(&self, dev: &WifiDevice, ssid: &[u8]) -> io::Result<Option<String>> {
        self.find_ap_z(dev, ssid).await.map_err(io_err)
    }

    async fn ipv4(&self, dev: &WifiDevice) -> io::Result<Option<Ipv4Addr>> {
        self.ipv4_z(dev).await.map_err(io_err)
    }

    async fn deactivate(&self, active: &str) -> io::Result<()> {
        async {
            let c = self.conn().await?;
            ManagerProxy::new(c)
                .await?
                .deactivate_connection(&path(active)?)
                .await
        }
        .await
        .map_err(io_err)
    }

    async fn delete(&self, settings: &str) -> io::Result<()> {
        async {
            let c = self.conn().await?;
            proxy_at!(ProfileProxy, c, settings).delete().await
        }
        .await
        .map_err(|e| {
            // With `persist=volatile` NM can remove the profile during deactivation.
            // A deletion of an already-removed object is successful cleanup.
            if is_gone(&e) {
                io::Error::new(io::ErrorKind::NotFound, "volatile profile already removed")
            } else {
                io_err(e)
            }
        })
    }

    async fn open_port(&self, port: u16) -> io::Result<()> {
        async {
            let c = self.conn().await?;
            FirewallZoneProxy::new(c)
                .await?
                .add_port(SHARED_ZONE, &port.to_string(), "tcp", PORT_OPEN_SECS)
                .await
                .map(drop)
        }
        .await
        .map_err(firewall_err)
    }

    async fn close_port(&self, port: u16) -> io::Result<()> {
        async {
            let c = self.conn().await?;
            FirewallZoneProxy::new(c)
                .await?
                .remove_port(SHARED_ZONE, &port.to_string(), "tcp")
                .await
                .map(drop)
        }
        .await
        .map_err(|e| io::Error::other(format!("firewalld: {e}")))
    }

    async fn lan_candidates(&self) -> io::Result<Vec<LanEndpoint>> {
        self.lan_candidates_z().await.map_err(io_err)
    }

    fn route_source(&self) -> Option<Ipv4Addr> {
        route_source()
    }

    async fn lan_zone(&self, iface: &str) -> io::Result<Option<String>> {
        let result = async {
            let c = self.conn().await?;
            let zone = FirewallZoneProxy::new(c)
                .await?
                .get_zone_of_interface(iface)
                .await?;
            if zone.is_empty() {
                FirewallProxy::new(c).await?.get_default_zone().await
            } else {
                Ok(zone)
            }
        }
        .await;
        match result {
            Ok(zone) => Ok(Some(zone)),
            Err(e) if classify_firewall_error(&e) == FirewallFault::Missing => Ok(None),
            Err(e) => Err(firewall_err(e)),
        }
    }

    async fn open_lan_port(&self, zone: &str, port: u16) -> io::Result<()> {
        async {
            let c = self.conn().await?;
            FirewallZoneProxy::new(c)
                .await?
                .add_port(zone, &port.to_string(), "tcp", PORT_OPEN_SECS)
                .await
                .map(drop)
        }
        .await
        .map_err(|e| {
            if is_port_already_enabled(&e) {
                io::Error::new(io::ErrorKind::AlreadyExists, format!("firewalld: {e}"))
            } else {
                firewall_err(e)
            }
        })
    }

    async fn close_lan_port(&self, zone: &str, port: u16) -> io::Result<()> {
        async {
            let conn = self.conn().await?;
            FirewallZoneProxy::new(conn)
                .await?
                .remove_port(zone, &port.to_string(), "tcp")
                .await
                .map(drop)
        }
        .await
        .or_else(|e| {
            if is_port_not_enabled(&e) {
                Ok(())
            } else {
                Err(e)
            }
        })
        .map_err(firewall_err)
    }

    async fn activate(&self, dev: &WifiDevice, settings: &str) -> io::Result<()> {
        async {
            let c = self.conn().await?;
            ManagerProxy::new(c)
                .await?
                .activate_connection(&path(settings)?, &path(&dev.path)?, &path(NO_OBJECT)?)
                .await
                .map(drop)
        }
        .await
        .map_err(io_err)
    }

    async fn network_of(&self, iface: &str) -> io::Result<Option<LanNetwork>> {
        self.network_of_z(iface).await.map_err(io_err)
    }

    async fn firewall_allows(&self, access: FirewallAccess) -> io::Result<Option<bool>> {
        // Not `firewall_err`: a bus error here is no answer of firewalld's, and the hotspot guard asks at every transfer.
        self.firewall_allows_z(access)
            .await
            .map_err(|e| io::Error::other(format!("firewalld or polkit: {e}")))
    }

    async fn zone_view(&self, zone: &str) -> io::Result<ZoneView> {
        async {
            let c = self.conn().await?;
            FirewallZoneProxy::new(c)
                .await?
                .get_zone_settings2(zone)
                .await
                .and_then(zone_view_from)
        }
        .await
        .map_err(firewall_err)
    }

    async fn default_zone(&self) -> io::Result<String> {
        async {
            let c = self.conn().await?;
            FirewallProxy::new(c).await?.get_default_zone().await
        }
        .await
        .map_err(firewall_err)
    }

    async fn saved_port(&self, zone: &str, port: u16) -> io::Result<bool> {
        async {
            let c = self.conn().await?;
            let at = FirewallConfigProxy::new(c)
                .await?
                .get_zone_by_name(zone)
                .await?;
            proxy_at!(FirewallConfigZoneProxy, c, at.as_str())
                .query_port(&port.to_string(), "tcp")
                .await
        }
        .await
        .map_err(firewall_err)
    }

    async fn add_receive_port(&self, layer: Layer, zone: &str, port: u16) -> io::Result<()> {
        let port = port.to_string();
        async {
            let c = self.conn().await?;
            match layer {
                Layer::Runtime => FirewallZoneProxy::new(c)
                    .await?
                    .add_port(zone, &port, "tcp", 0)
                    .await
                    .map(drop),
                Layer::Permanent => {
                    let at = FirewallConfigProxy::new(c)
                        .await?
                        .get_zone_by_name(zone)
                        .await?;
                    proxy_at!(FirewallConfigZoneProxy, c, at.as_str())
                        .add_port(&port, "tcp")
                        .await
                }
            }
        }
        .await
        .map_err(|e| {
            if is_port_already_enabled(&e) {
                io::Error::new(io::ErrorKind::AlreadyExists, format!("firewalld: {e}"))
            } else {
                firewall_err(e)
            }
        })
    }

    async fn remove_receive_port(&self, layer: Layer, zone: &str, port: u16) -> io::Result<()> {
        let port = port.to_string();
        async {
            let c = self.conn().await?;
            match layer {
                Layer::Runtime => FirewallZoneProxy::new(c)
                    .await?
                    .remove_port(zone, &port, "tcp")
                    .await
                    .map(drop),
                Layer::Permanent => {
                    let at = FirewallConfigProxy::new(c)
                        .await?
                        .get_zone_by_name(zone)
                        .await?;
                    proxy_at!(FirewallConfigZoneProxy, c, at.as_str())
                        .remove_port(&port, "tcp")
                        .await
                }
            }
        }
        .await
        .or_else(|e| {
            if is_port_not_enabled(&e) {
                Ok(())
            } else {
                Err(e)
            }
        })
        .map_err(firewall_err)
    }

    async fn set_profile_zone(&self, settings: &str, zone: &str) -> io::Result<()> {
        async {
            let c = self.conn().await?;
            let profile = proxy_at!(ProfileProxy, c, settings);
            // The settings come without secrets, and NetworkManager keeps the stored ones when an update carries none: libnm's `commit_changes`, which firewalld uses for this same edit, sends the same (inferred from both sources, not seen on a running NetworkManager).
            let mut dict = profile.get_settings().await?;
            dict.entry("connection".to_owned()).or_default().insert(
                "zone".to_owned(),
                zbus::OwnedVariant::try_from(zbus::Variant::from(zone.to_owned()))?,
            );
            profile
                .update2(dict, UPDATE2_TO_DISK, HashMap::new())
                .await
                .map(drop)
        }
        .await
        .map_err(profile_err)
    }
}

// ---------------------------------------------------------------------------
// The link
// ---------------------------------------------------------------------------

struct Timing {
    retry_delay: Duration,
    poll_delay: Duration,
    budget: Duration,
}

/// What `host` or `join` set up. Empty (default) means the link is free.
#[derive(Default)]
struct State {
    busy: bool,
    dev: Option<WifiDevice>,
    /// Profile added by us and not yet removed.
    created: Option<Created>,
    /// Profile the device had active before we took it over.
    previous: Option<String>,
    /// Set before the first profile is sent to NetworkManager.
    touched: bool,
    /// Port opened in the firewall zone and not yet closed.
    open_port: Option<u16>,
    /// LAN listener's transient firewalld rule. The LAN connection itself is not touched.
    lan_port: Option<(String, u16)>,
    /// The hotspot runs in an open (or default) zone, on the user's consent for this session.
    open_zone: bool,
}

/// What the hotspot may do to the firewall when the one port it needs cannot be opened.
/// Kept in memory only (never written to a file); the user's consent lasts until the daemon stops.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum HotspotPolicy {
    /// Open the upgrade port in the sharing zone; if that fails, do not host at all.
    #[default]
    TargetedPortOnly,
    /// As above, but if the port cannot be opened host anyway in an open zone (firewalld refused)
    /// or in the default zone (firewalld absent).
    AllowOpenZone,
}

/// Why the Wi-Fi upgrade was not made.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum BlockReason {
    /// firewalld is running but refused to open the port (no permission, or an error).
    FirewallDenied,
    /// firewalld is not running (or not reachable).
    FirewallMissing,
    /// The Wi-Fi device is on one of the user's networks, which the hotspot or the phone's network would replace for the whole transfer.
    WifiInUse,
}

impl BlockReason {
    /// The stable code carried by the `WifiUpgradeBlocked` D-Bus signal.
    pub fn code(self) -> &'static str {
        match self {
            Self::FirewallDenied => "firewall_denied",
            Self::FirewallMissing => "firewall_missing",
            Self::WifiInUse => "wifi_in_use",
        }
    }
}

/// What the LAN the daemon would receive on lets in.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum ReceiveState {
    /// No LAN of the user's to judge: none, more than one, or one KuickShare or this computer hosts.
    #[default]
    NoNetwork,
    /// The zone lets the receive port in.
    Open,
    /// A trusted zone that does not let the port in.
    PortClosed,
    /// A refused zone that the profile does not name: the firewall's default zone applies.
    Undecided,
    /// A refused zone written in the profile.
    Untrusted,
    NoFirewalld,
    /// polkit would ask before the zone can be read, or a read failed.
    Unknown,
}

impl ReceiveState {
    /// The stable code of the `state` field of the `LanReceive` D-Bus property.
    pub fn code(self) -> &'static str {
        match self {
            Self::NoNetwork => "none",
            Self::Open => "open",
            Self::PortClosed => "port_closed",
            Self::Undecided => "undecided",
            Self::Untrusted => "untrusted",
            Self::NoFirewalld => "no_firewalld",
            Self::Unknown => "unknown",
        }
    }
}

/// Whether devices on the LAN can reach the receive port.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct LanReceive {
    pub state: ReceiveState,
    /// The profile's name, as plain text; empty with `NoNetwork`.
    pub network: String,
    pub uuid: String,
    /// The zone firewalld applies to the network, when it was read.
    pub zone: String,
    pub port: u16,
    /// A wired profile, which NetworkManager reuses on every wired network.
    pub wired: bool,
}

/// Why a request to trust the current network, or to keep it public, was refused before anything changed.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum TrustRefusal {
    /// The request names another network than the current one, or there is none now.
    Changed,
    /// Wi-Fi without a password: anyone can set up a network with the same name.
    NoPassword,
    /// A volatile or external profile, which NetworkManager does not keep, or one of KuickShare's own.
    NotSaved,
    /// `home` is the firewall's default zone: every network without a zone of its own would accept transfers.
    HomeIsDefault,
}

impl std::fmt::Display for TrustRefusal {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(match self {
            Self::Changed => "the network changed",
            Self::NoPassword => "a network without a password can't be trusted",
            Self::NotSaved => "NetworkManager does not keep this network's profile",
            Self::HomeIsDefault => {
                "home is the firewall's default zone: every network without a zone of its own would accept transfers"
            }
        })
    }
}

impl std::error::Error for TrustRefusal {}

/// Something the link tells the rest of the daemon.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum LinkNotice {
    /// The hotspot was not started, or the phone's network not joined (see `BlockReason`); the transfer stays on its first channel.
    WifiUpgradeBlocked(BlockReason),
    /// Something the runtime learned by acting, for the requirements report.
    Evidence(RuntimeEvidence),
}

pub struct NmLink<A = DbusNm> {
    api: A,
    timing: Timing,
    state: Mutex<State>,
    /// Plain mutex: read and written without I/O, never held across an await.
    policy: StdMutex<HotspotPolicy>,
    notices: Option<UnboundedSender<LinkNotice>>,
}

impl NmLink {
    pub fn new() -> Self {
        Self::with_parts(
            DbusNm::new(),
            Timing {
                retry_delay: JOIN_RETRY_DELAY,
                poll_delay: AP_POLL_DELAY,
                budget: JOIN_BUDGET,
            },
        )
    }

    /// Sends the notices to `notices` (see `LinkNotice`).
    pub fn with_notices(mut self, notices: UnboundedSender<LinkNotice>) -> Self {
        self.notices = Some(notices);
        self
    }
}

/// `NM_STATE_DISCONNECTED` and below: no network at all (Wi-Fi off and nothing else connected).
const NM_STATE_DISCONNECTED: u32 = 20;
/// `NM_STATE_CONNECTED_LOCAL` and above: a network is up.
const NM_STATE_CONNECTED: u32 = 50;

#[derive(Debug, PartialEq, Eq)]
pub enum NetworkEvent {
    /// The last connection is gone.
    Lost,
    /// A network came up after there was none.
    Gained,
    /// The primary or an active connection changed, or firewalld changed what may decide what the LAN lets in (it came or went, reloaded, changed the default zone or a port, or added, removed or moved an interface).
    Changed,
}

/// What the change from `previous` to `now` means. The first state seen has no `previous`: a
/// connected one is the normal case at start and says nothing.
fn network_event(previous: Option<u32>, now: u32) -> Option<NetworkEvent> {
    if now <= NM_STATE_DISCONNECTED && previous.is_none_or(|p| p > NM_STATE_DISCONNECTED) {
        Some(NetworkEvent::Lost)
    } else if now >= NM_STATE_CONNECTED && previous.is_some_and(|p| p < NM_STATE_CONNECTED) {
        Some(NetworkEvent::Gained)
    } else {
        None
    }
}

/// Which signal a message of `watch_network` came through.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Watched {
    /// NetworkManager's overall state (`NMState`).
    NmState,
    /// Properties of NetworkManager's main object.
    NmProperties,
    Firewall,
}

const NM_NAME: &str = "org.freedesktop.NetworkManager";
const NM_PATH: &str = "/org/freedesktop/NetworkManager";

/// The firewalld signals are those of firewalld 2.5.2's D-Bus server; that NetworkManager announces `PrimaryConnection` and `ActiveConnections` through `PropertiesChanged` is inferred from its API documentation, not seen in a test.
fn network_rules() -> Vec<(zbus::Result<zbus::MatchRule<'static>>, Watched)> {
    let signal = || zbus::MatchRule::builder().msg_type(zbus::message::Type::Signal);
    let mut rules = vec![
        (
            signal()
                .sender(NM_NAME)
                .interface(NM_NAME)
                .member("StateChanged")
                .path(NM_PATH)
                .build(),
            Watched::NmState,
        ),
        (
            signal()
                .sender(NM_NAME)
                .interface("org.freedesktop.DBus.Properties")
                .member("PropertiesChanged")
                .path(NM_PATH)
                .arg(0, NM_NAME)
                .build(),
            Watched::NmProperties,
        ),
        (
            signal()
                .sender("org.freedesktop.DBus")
                .interface("org.freedesktop.DBus")
                .member("NameOwnerChanged")
                .arg(0, FIREWALLD)
                .build(),
            Watched::Firewall,
        ),
    ];
    const ZONE: &str = "org.fedoraproject.FirewallD1.zone";
    for (interface, member) in [
        (FIREWALLD, "Reloaded"),
        (FIREWALLD, "DefaultZoneChanged"),
        (ZONE, "InterfaceAdded"),
        (ZONE, "InterfaceRemoved"),
        (ZONE, "ZoneOfInterfaceChanged"),
        (ZONE, "PortAdded"),
        (ZONE, "PortRemoved"),
    ] {
        rules.push((
            signal()
                .sender(FIREWALLD)
                .interface(interface)
                .member(member)
                .build(),
            Watched::Firewall,
        ));
    }
    rules
}

/// Reports every loss and gain of the network that NetworkManager announces, and every `Changed`, until the receiver is dropped. Returns at once, quietly, when the system bus cannot be reached.
pub async fn watch_network(events: tokio::sync::mpsc::UnboundedSender<NetworkEvent>) {
    use futures_util::{Stream, StreamExt, stream::select_all};
    type Tagged =
        std::pin::Pin<Box<dyn Stream<Item = (Watched, zbus::Result<zbus::Message>)> + Send>>;
    let watch = async {
        let connection = Connection::system().await?;
        let mut streams: Vec<Tagged> = Vec::new();
        for (rule, watched) in network_rules() {
            // Skipped alone: the other signals keep `Lost` and `Gained` working.
            let rule = match rule {
                Ok(rule) => rule,
                Err(e) => {
                    tracing::warn!("cannot watch a {watched:?} signal: {e}");
                    continue;
                }
            };
            let queue = std::num::NonZeroUsize::new(32);
            match zbus::MessageStream::for_match_rule(rule, &connection, queue).await {
                Ok(stream) => streams.push(Box::pin(stream.map(move |m| (watched, m)))),
                // Expected in a sandbox that hides the name.
                Err(e) => tracing::debug!("not watching {watched:?}: {e}"),
            }
        }
        let mut all = select_all(streams);
        let mut previous = None;
        while let Some((watched, message)) = all.next().await {
            let Ok(message) = message else {
                continue;
            };
            let event = match watched {
                Watched::NmState => {
                    let Ok(state) = message.body().deserialize::<u32>() else {
                        continue;
                    };
                    let event = network_event(previous, state);
                    previous = Some(state);
                    event
                }
                Watched::NmProperties => crate::requirements::watch::properties_touch(
                    &message,
                    &["PrimaryConnection", "ActiveConnections"],
                )
                .then_some(NetworkEvent::Changed),
                Watched::Firewall => Some(NetworkEvent::Changed),
            };
            if let Some(event) = event
                && events.send(event).is_err()
            {
                break;
            }
        }
        zbus::Result::Ok(())
    };
    if let Err(e) = watch.await {
        tracing::debug!("not watching the network: {e}");
    }
}

/// Whether firewalld is running: only then the upgrade port can be opened on its own. Without it
/// the hotspot is refused unless the user allowed it for this session (`HotspotPolicy`).
pub async fn firewall_managed() -> bool {
    async {
        let connection = Connection::system().await?;
        let name = zbus::names::BusName::try_from(FIREWALLD)?;
        zbus::fdo::DBusProxy::new(&connection)
            .await?
            .name_has_owner(name)
            .await
    }
    .await
    .unwrap_or(false)
}

fn busy() -> io::Error {
    io::Error::new(
        io::ErrorKind::WouldBlock,
        "a Wi-Fi upgrade is already in progress",
    )
}

impl<A: NmApi> NmLink<A> {
    fn with_parts(api: A, timing: Timing) -> Self {
        Self {
            api,
            timing,
            state: Mutex::new(State::default()),
            policy: StdMutex::new(HotspotPolicy::default()),
            notices: None,
        }
    }

    /// Sets what the next hotspot may do about the firewall. No I/O: safe under any lock.
    pub fn set_hotspot_policy(&self, policy: HotspotPolicy) {
        *self
            .policy
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner) = policy;
    }

    pub fn hotspot_policy(&self) -> HotspotPolicy {
        *self
            .policy
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
    }

    fn notify(&self, notice: LinkNotice) {
        if let Some(tx) = &self.notices {
            // The receiver is gone only while the daemon stops.
            let _ = tx.send(notice);
        }
    }

    /// The zone for the hotspot when the port could not be opened (`error`), or the refusal.
    /// Nothing has been added to NetworkManager at this point.
    fn zone_without_port(&self, port: u16, error: &io::Error) -> io::Result<&'static str> {
        // Read now, not when the hotspot started: a consent taken back meanwhile counts.
        let policy = self.hotspot_policy();
        let reason = if error.kind() == io::ErrorKind::NotFound {
            BlockReason::FirewallMissing
        } else {
            BlockReason::FirewallDenied
        };
        self.notify(LinkNotice::Evidence(RuntimeEvidence::FirewallRefused(
            reason,
        )));
        match (policy, reason) {
            (HotspotPolicy::AllowOpenZone, BlockReason::FirewallDenied) => {
                tracing::warn!(
                    "could not open port {port} in the firewall ({error}); using the trusted zone as allowed for this session"
                );
                Ok(OPEN_ZONE)
            }
            (HotspotPolicy::AllowOpenZone, BlockReason::FirewallMissing) => {
                tracing::warn!(
                    "could not open port {port} in the firewall ({error}); leaving the zone to NetworkManager as allowed for this session"
                );
                Ok(DEFAULT_ZONE)
            }
            _ => {
                tracing::warn!(
                    "could not open port {port} in the firewall ({error}); not starting the hotspot"
                );
                self.notify(LinkNotice::WifiUpgradeBlocked(reason));
                Err(io::Error::new(
                    io::ErrorKind::PermissionDenied,
                    format!("the firewall did not allow the upgrade port ({error})"),
                ))
            }
        }
    }

    /// Claims the link; refuses when another upgrade holds it.
    fn begin(&self) -> io::Result<MutexGuard<'_, State>> {
        let mut st = self.state.try_lock().map_err(|_| busy())?;
        if st.busy {
            return Err(busy());
        }
        st.busy = true;
        Ok(st)
    }

    /// Removes leftover `kuickshare-*` profiles (crashed run). Failures are only logged.
    async fn sweep(&self) {
        match self.api.stale_profiles().await {
            Ok(stale) => {
                for p in stale {
                    match self.api.delete(&p).await {
                        Err(e) if e.kind() == io::ErrorKind::NotFound => {
                            tracing::debug!("stale profile {p} was already removed");
                        }
                        Err(e) => tracing::warn!("could not delete stale profile {p}: {e}"),
                        Ok(()) => {}
                    }
                }
            }
            // Expected when NetworkManager is absent.
            Err(e) => tracing::debug!("could not list stale profiles: {e}"),
        }
    }

    /// For daemon start and shutdown, on the link the transfers used: closes the firewall port,
    /// removes the profile and restores the previous connection if a hotspot is up or half-made,
    /// and sweeps leftover `kuickshare-*` profiles (also those of a crashed run, whatever the
    /// settings say now). Waits for the link if an upgrade holds it.
    pub async fn shutdown(&self) {
        let mut st = self.state.lock().await;
        self.teardown(&mut st).await;
        self.sweep().await;
    }

    /// The consent for an open zone was taken back: a hotspot that runs in one is taken down (the
    /// transfer goes on over its first channel). Waits for the link, so a hotspot that is still
    /// starting is judged when it is done.
    pub async fn drop_open_zone_hotspot(&self) {
        let mut st = self.state.lock().await;
        if st.open_zone && self.hotspot_policy() == HotspotPolicy::TargetedPortOnly {
            tracing::info!("the consent was taken back: stopping the hotspot");
            self.teardown(&mut st).await;
        }
    }

    async fn remember_previous(&self, st: &mut State, dev: &WifiDevice) {
        st.previous = match self.api.current_profile(dev).await {
            Ok(p) => p,
            Err(e) => {
                tracing::warn!("could not read the active connection: {e}");
                None
            }
        };
    }

    /// Removes the profile in `st.created`, if any. Failures are only logged.
    /// Cancel safe: the record goes only when the profile is gone, so a later call finishes it.
    async fn drop_created(&self, st: &mut State) {
        if let Some(c) = st.created.clone() {
            if let Err(e) = self.api.deactivate(&c.active).await {
                tracing::debug!("deactivate: {e}");
            }
            match self.api.delete(&c.settings).await {
                Err(e) if e.kind() == io::ErrorKind::NotFound => {
                    tracing::debug!("volatile profile {} was already removed", c.settings);
                }
                Err(e) => tracing::warn!("could not delete profile {}: {e}", c.settings),
                Ok(()) => {}
            }
            st.created = None;
        }
    }

    async fn bring_up(
        &self,
        st: &mut State,
        dev: &WifiDevice,
        ssid: &str,
        psk: &str,
        band: Band,
        zone: &'static str,
    ) -> io::Result<()> {
        let mut settings = ConnSettings::new(AP_PROFILE, &dev.iface, ssid, psk, Kind::Ap(band))?;
        settings.zone = zone;
        st.touched = true;
        let created = self.api.add_and_activate(dev, None, &settings).await?;
        st.created = Some(created.clone());
        self.api
            .wait_activated(&created.active, ACTIVATE_AP_TIMEOUT)
            .await
    }

    async fn host_inner(
        &self,
        st: &mut State,
        port: u16,
        peer_5ghz: Option<bool>,
    ) -> io::Result<WifiCredentials> {
        let dev = self.api.wifi_device().await?;
        self.keep_trusted_station(&dev).await?;
        st.dev = Some(dev.clone());

        // The phone only needs the upgrade port: open it in the sharing zone. This comes before
        // anything else is touched, so a refusal leaves the profiles and the connection alone. With
        // the user's consent for this session an open zone is used instead; never without it.
        let zone = match self.api.open_port(port).await {
            Ok(()) => {
                st.open_port = Some(port);
                self.notify(LinkNotice::Evidence(RuntimeEvidence::FirewallPortOpened));
                SHARED_ZONE
            }
            Err(e) => {
                let zone = self.zone_without_port(port, &e)?;
                st.open_zone = true;
                zone
            }
        };
        self.sweep().await;
        self.remember_previous(st, &dev).await;
        let (ssid, password) = (random_ssid(), random_password());
        let band = if peer_5ghz == Some(false) {
            // A 2.4 GHz-only phone must never be offered a 5 GHz AP.
            self.bring_up(st, &dev, &ssid, &password, BAND_2GHZ, zone)
                .await?;
            BAND_2GHZ
        } else {
            match self
                .bring_up(st, &dev, &ssid, &password, BAND_5GHZ, zone)
                .await
            {
                Ok(()) => BAND_5GHZ,
                Err(e) => {
                    tracing::warn!("5 GHz access point failed ({e}); trying 2.4 GHz");
                    self.drop_created(st).await;
                    self.bring_up(st, &dev, &ssid, &password, BAND_2GHZ, zone)
                        .await
                        .inspect_err(|e| {
                            tracing::warn!("the hotspot could not start on 2.4 GHz either: {e}")
                        })?;
                    BAND_2GHZ
                }
            }
        };
        Ok(WifiCredentials {
            ssid,
            password,
            port,
            frequency_mhz: band.mhz,
            gateway: GATEWAY,
        })
    }

    /// Looks for the AP in the scan results for a few polls.
    async fn poll_ap(&self, dev: &WifiDevice, ssid: &[u8]) -> io::Result<Option<String>> {
        for poll in 0..AP_POLLS {
            if poll > 0 {
                sleep(self.timing.poll_delay).await;
            }
            if let Some(ap) = self.api.find_ap(dev, ssid).await? {
                return Ok(Some(ap));
            }
        }
        Ok(None)
    }

    async fn join_once(
        &self,
        st: &mut State,
        dev: &WifiDevice,
        creds: &WifiCredentials,
        may_be_hidden: bool,
    ) -> io::Result<()> {
        // Fails when a scan is already running; harmless.
        let _ = self.api.request_scan(dev).await;
        let ap = self.poll_ap(dev, creds.ssid.as_bytes()).await?;
        let hidden = ap.is_none() && may_be_hidden;
        if ap.is_none() && !hidden {
            return Err(io::Error::new(
                io::ErrorKind::NotFound,
                "the access point was not found",
            ));
        }
        let settings = client_settings(&dev.iface, creds, hidden)?;
        st.touched = true;
        let created = self
            .api
            .add_and_activate(dev, ap.as_deref(), &settings)
            .await?;
        st.created = Some(created.clone());
        self.api
            .wait_activated(&created.active, ACTIVATE_JOIN_TIMEOUT)
            .await
    }

    async fn join_inner(&self, st: &mut State, creds: &WifiCredentials) -> io::Result<Ipv4Addr> {
        let dev = self.api.wifi_device().await?;
        // Validates the SSID and key before anything is touched.
        client_settings(&dev.iface, creds, false)?;
        self.keep_trusted_station(&dev).await?;
        st.dev = Some(dev.clone());
        self.sweep().await;
        self.remember_previous(st, &dev).await;

        let start = Instant::now();
        let mut last_err = None;
        for attempt in 0..JOIN_ATTEMPTS {
            if attempt > 0 {
                sleep(self.timing.retry_delay).await;
            }
            match self
                .join_once(st, &dev, creds, attempt >= HIDDEN_AFTER)
                .await
            {
                Ok(()) => {
                    last_err = None;
                    break;
                }
                Err(e) => {
                    tracing::debug!("join attempt {} failed: {e}", attempt + 1);
                    self.drop_created(st).await;
                    last_err = Some(e);
                }
            }
            if start.elapsed() >= self.timing.budget {
                break;
            }
        }
        if let Some(e) = last_err {
            return Err(e);
        }

        for poll in 0..IP_POLLS {
            if poll > 0 {
                sleep(self.timing.poll_delay).await;
            }
            if let Some(ip) = self.api.ipv4(&dev).await? {
                return Ok(ip);
            }
        }
        Err(io::Error::other("no IPv4 address on the Wi-Fi interface"))
    }

    async fn join_saved_inner(
        &self,
        st: &mut State,
        ssid: &str,
        security: SavedSecurity,
        psk: Option<&str>,
    ) -> io::Result<()> {
        let dev = self.api.wifi_device().await?;
        let settings = ConnSettings::saved(&dev.iface, ssid, security, psk)?;
        st.dev = Some(dev.clone());
        self.remember_previous(st, &dev).await;
        st.touched = true;
        let created = self.api.add_and_activate(&dev, None, &settings).await?;
        st.created = Some(created.clone());
        self.api
            .wait_activated(&created.active, ACTIVATE_SAVED_TIMEOUT)
            .await
    }

    /// Joins a network the user chose, as a saved profile that connects by itself next time
    /// (unlike `join`, whose profile is temporary). `security` is `SavedSecurity::Open` with
    /// `psk` `None` for an open network; WPA and WPA3-SAE take the key.
    /// Refuses while an upgrade holds the link. On failure the profile is removed and the previous
    /// connection restored; on success the profile stays. The error never contains the key.
    pub async fn join_saved(
        &self,
        ssid: &str,
        security: SavedSecurity,
        psk: Option<&str>,
    ) -> io::Result<()> {
        let mut st = self.begin()?;
        match self.join_saved_inner(&mut st, ssid, security, psk).await {
            Ok(()) => {
                // Not ours to clean up any more: keep the profile and the connection.
                *st = State::default();
                Ok(())
            }
            Err(e) => {
                self.teardown(&mut st).await;
                Err(e)
            }
        }
    }

    /// Closes the LAN port recorded in `st`, if any. Failures are only logged. Cancel safe: the
    /// record goes only when the port is closed.
    async fn close_lan_rule(&self, st: &mut State) {
        if let Some((zone, port)) = st.lan_port.clone() {
            if let Err(e) = self.api.close_lan_port(&zone, port).await {
                tracing::warn!("could not close LAN port {port} in {zone}: {e}");
            }
            st.lan_port = None;
        }
    }

    /// Opens `port` for a LAN listener bound to `ip`. `false`: nothing was changed and the LAN
    /// must not be offered. The port is recorded in `st` before it is opened, so a future dropped
    /// half-way is still cleaned by `release`.
    async fn host_lan_inner(&self, st: &mut State, ip: Ipv4Addr, port: u16) -> io::Result<bool> {
        let Some(endpoint) = self
            .api
            .lan_candidates()
            .await?
            .into_iter()
            .find(|e| e.ip == ip)
        else {
            tracing::info!("{ip} is no longer a LAN address; no LAN offer");
            return Ok(false);
        };
        // No firewalld: no rule to add (another firewall may still block the phone).
        let Some(zone) = self.api.lan_zone(&endpoint.iface).await? else {
            return Ok(true);
        };
        if !zone_trusted(&zone) {
            tracing::info!(
                "{} is in the {zone} zone: not opening a port there, no LAN offer",
                endpoint.iface
            );
            return Ok(false);
        }
        st.lan_port = Some((zone.clone(), port));
        match self.api.open_lan_port(&zone, port).await {
            Ok(()) => {}
            // Not our rule: it must stay when the offer ends.
            Err(e) if e.kind() == io::ErrorKind::AlreadyExists => {
                tracing::info!("the {zone} zone already lets the LAN port in; nothing to open");
                st.lan_port = None;
            }
            Err(e) => return Err(e),
        }
        Ok(true)
    }

    /// The LAN address to offer, if NetworkManager reports one.
    async fn lan_endpoint(&self) -> Option<LanEndpoint> {
        match self.api.lan_candidates().await {
            Ok(candidates) => select_lan_endpoint(&candidates, self.api.route_source()),
            Err(e) => {
                tracing::debug!("no LAN address: {e}");
                None
            }
        }
    }

    /// Undoes whatever `st` records and resets it. Failures are only logged. Cancel safe: each
    /// record is cleared only after its undo is done, and `busy` last, so when the future is
    /// dropped half-way a later call undoes the rest.
    async fn teardown(&self, st: &mut State) {
        self.close_lan_rule(st).await;
        if let Some(port) = st.open_port {
            if let Err(e) = self.api.close_port(port).await {
                tracing::warn!("could not close port {port} in the firewall: {e}");
            }
            st.open_port = None;
        }
        self.drop_created(st).await;
        if let (Some(prev), Some(dev)) = (st.previous.clone(), st.dev.clone()) {
            if (st.touched || self.current_differs(&dev, &prev).await)
                && let Err(e) = self.api.activate(&dev, &prev).await
            {
                tracing::warn!("could not restore the previous connection: {e}");
            }
            st.previous = None;
        }
        *st = State::default();
    }

    /// Whether the device's active connection is not `previous` (unknown counts as no).
    async fn current_differs(&self, dev: &WifiDevice, previous: &str) -> bool {
        match self.api.current_profile(dev).await {
            Ok(current) => current.as_deref() != Some(previous),
            Err(e) => {
                tracing::debug!("could not read the active connection: {e}");
                false
            }
        }
    }

    /// Refuses (`ResourceBusy`, with a notice) to take over a Wi-Fi device that is on one of the user's networks: the transfer stays on its first channel instead. Whatever cannot be read keeps the old way: the connection is replaced and restored afterwards. Runs before anything is changed.
    async fn keep_trusted_station(&self, dev: &WifiDevice) -> io::Result<()> {
        let judged =
            tokio::time::timeout(STATION_CHECK_TIMEOUT, self.trusted_station_zone(dev)).await;
        let zone = match judged {
            Ok(Ok(Some(zone))) => zone,
            Ok(Ok(None)) => return Ok(()),
            Ok(Err(e)) => {
                tracing::debug!("could not judge the network of {}: {e}", dev.iface);
                return Ok(());
            }
            Err(_) => {
                tracing::debug!("judging the network of {} timed out", dev.iface);
                return Ok(());
            }
        };
        tracing::info!(
            "{} is on a network in the {zone} zone: keeping it, the transfer stays on its first channel",
            dev.iface
        );
        self.notify(LinkNotice::WifiUpgradeBlocked(BlockReason::WifiInUse));
        Err(io::Error::new(
            io::ErrorKind::ResourceBusy,
            format!("{} stays on its network in the {zone} zone", dev.iface),
        ))
    }

    /// The zone of the Wi-Fi station connection on `dev`, when it is trusted. Asks firewalld only after polkit said no prompt is needed.
    async fn trusted_station_zone(&self, dev: &WifiDevice) -> io::Result<Option<String>> {
        let Some(network) = self.api.network_of(&dev.iface).await? else {
            return Ok(None);
        };
        if network.kind != NetworkKind::Wifi || !network.is_users() {
            return Ok(None);
        }
        if self.api.firewall_allows(FirewallAccess::Zones).await? != Some(true) {
            return Ok(None);
        }
        Ok(self
            .api
            .lan_zone(&dev.iface)
            .await?
            .filter(|zone| zone_trusted(zone)))
    }

    /// The interface the LAN offer would use and the profile active on it.
    async fn current_network(&self) -> io::Result<Option<(String, LanNetwork)>> {
        let Some(endpoint) = self.lan_endpoint().await else {
            return Ok(None);
        };
        Ok(self
            .api
            .network_of(&endpoint.iface)
            .await?
            .map(|network| (endpoint.iface, network)))
    }

    /// Whether devices on the LAN can reach the receive `port`. Reads only, and asks firewalld only after polkit said that reading needs no prompt. Does not wait for an upgrade that holds the link.
    pub async fn lan_receive(&self, port: u16) -> LanReceive {
        let mut status = LanReceive {
            port,
            ..LanReceive::default()
        };
        let (iface, network) = match self.current_network().await {
            Ok(Some(found)) => found,
            Ok(None) => return status,
            Err(e) => {
                tracing::debug!("could not read the LAN's profile: {e}");
                status.state = ReceiveState::Unknown;
                return status;
            }
        };
        if !network.is_users() {
            return status;
        }
        status.network = crate::requirements::rules::sanitize(&network.id, MAX_NETWORK_NAME);
        status.uuid = network.uuid.clone();
        status.wired = network.kind == NetworkKind::Ethernet;
        match self.receive_state(&iface, &network, port).await {
            Ok((state, zone)) => {
                status.state = state;
                status.zone = zone;
            }
            Err(e) => {
                tracing::debug!("could not read what {iface}'s zone lets in: {e}");
                status.state = ReceiveState::Unknown;
            }
        }
        status
    }

    /// The state and the zone firewalld applies to `iface` (empty when it was not read).
    async fn receive_state(
        &self,
        iface: &str,
        network: &LanNetwork,
        port: u16,
    ) -> io::Result<(ReceiveState, String)> {
        match self
            .api
            .firewall_allows(FirewallAccess::ZoneSettings)
            .await?
        {
            None => return Ok((ReceiveState::NoFirewalld, String::new())),
            Some(false) => return Ok((ReceiveState::Unknown, String::new())),
            Some(true) => {}
        }
        let Some(zone) = self.api.lan_zone(iface).await? else {
            return Ok((ReceiveState::NoFirewalld, String::new()));
        };
        let state = if !zone_trusted(&zone) {
            if network.zone.is_empty() || zone_trusted(&network.zone) {
                ReceiveState::Undecided
            } else {
                ReceiveState::Untrusted
            }
        } else if lets_in(&self.api.zone_view(&zone).await?, port) {
            ReceiveState::Open
        } else {
            ReceiveState::PortClosed
        };
        Ok((state, zone))
    }

    /// The current network, if a request naming its `uuid` may write its zone: `home` when `trusted`, else `public`. Reads only; the outer error is a failed read.
    pub async fn network_to_trust(
        &self,
        uuid: &str,
        trusted: bool,
    ) -> io::Result<Result<LanNetwork, TrustRefusal>> {
        let Some((_, network)) = self.current_network().await? else {
            return Ok(Err(TrustRefusal::Changed));
        };
        if network.uuid != uuid || network.kind == NetworkKind::Other {
            return Ok(Err(TrustRefusal::Changed));
        }
        if !network.is_users() || !network.saved {
            return Ok(Err(TrustRefusal::NotSaved));
        }
        if !trusted {
            return Ok(Ok(network));
        }
        if !network.secured {
            return Ok(Err(TrustRefusal::NoPassword));
        }
        if self.api.default_zone().await? == HOME_ZONE {
            return Ok(Err(TrustRefusal::HomeIsDefault));
        }
        Ok(Ok(network))
    }

    /// Whether polkit lets this process change firewalld's configuration without asking the user (false also without firewalld). Asks nobody itself.
    pub async fn firewall_writable(&self) -> bool {
        match self.api.firewall_allows(FirewallAccess::Config).await {
            Ok(allowed) => allowed == Some(true),
            Err(e) => {
                tracing::debug!("could not ask polkit about firewalld's settings: {e}");
                false
            }
        }
    }

    /// Whether an upgrade holds the link: a hotspot, a joined network or a LAN offer is up, being set up or taken down.
    pub fn upgrade_active(&self) -> bool {
        !self.state.try_lock().is_ok_and(|st| !st.busy)
    }

    /// Whether the saved configuration of `zone` lets TCP `port` in already, by the port or a range holding it: a rule there is not KuickShare's to record.
    pub async fn saved_port(&self, zone: &str, port: u16) -> io::Result<bool> {
        self.api.saved_port(zone, port).await
    }

    /// Writes `home` (`trusted`) or `public` as the profile's zone.
    pub async fn set_network_trust(&self, network: &LanNetwork, trusted: bool) -> io::Result<()> {
        let zone = if trusted { HOME_ZONE } else { PUBLIC_ZONE };
        self.api.set_profile_zone(&network.settings, zone).await
    }

    /// Opens TCP `port` in `zone` for good: in the saved configuration first, then at runtime. Refused (`InvalidInput`) in a refused zone and in the firewall's default zone, which every network without a zone of its own uses. When the runtime add fails, a saved rule this call added is taken back; when that fails too, the error says so (`OpenFailed::saved_left`).
    pub async fn open_receive_port(&self, zone: &str, port: u16) -> Result<PortRule, OpenFailed> {
        if !zone_trusted(zone) || self.api.default_zone().await? == zone {
            return Err(invalid(
                "a receive port is never opened in an untrusted zone or in the default zone",
            )
            .into());
        }
        let rule = match self
            .api
            .add_receive_port(Layer::Permanent, zone, port)
            .await
        {
            Ok(()) => PortRule::Ours,
            Err(e) if e.kind() == io::ErrorKind::AlreadyExists => PortRule::AlreadyThere,
            Err(e) => return Err(e.into()),
        };
        match self.api.add_receive_port(Layer::Runtime, zone, port).await {
            Ok(()) => Ok(rule),
            // Open at runtime already (a rule or a range not ours): the saved rule holds it after a reload.
            Err(e) if e.kind() == io::ErrorKind::AlreadyExists => Ok(rule),
            Err(error) => {
                let mut saved_left = false;
                if rule == PortRule::Ours
                    && let Err(undo) = self
                        .api
                        .remove_receive_port(Layer::Permanent, zone, port)
                        .await
                {
                    tracing::warn!(
                        "could not take back the saved rule for port {port} in {zone}: {undo}"
                    );
                    saved_left = true;
                }
                Err(OpenFailed { error, saved_left })
            }
        }
    }

    /// Removes TCP `port` from `zone`, saved and at runtime. A layer without it counts as done; both are tried, and the first error is returned.
    pub async fn close_receive_port(&self, zone: &str, port: u16) -> io::Result<()> {
        let permanent = self
            .api
            .remove_receive_port(Layer::Permanent, zone, port)
            .await;
        let runtime = self
            .api
            .remove_receive_port(Layer::Runtime, zone, port)
            .await;
        permanent.and(runtime)
    }
}

impl<A: NmApi> WifiLink for NmLink<A> {
    fn lan_address(&self) -> BoxFuture<'_, Option<Ipv4Addr>> {
        Box::pin(async move { self.lan_endpoint().await.map(|e| e.ip) })
    }

    fn host_lan(&self, ip: Ipv4Addr, port: u16) -> BoxFuture<'_, io::Result<bool>> {
        Box::pin(async move {
            let mut st = self.begin()?;
            match self.host_lan_inner(&mut st, ip, port).await {
                Ok(true) => Ok(true),
                Ok(false) => {
                    *st = State::default();
                    Ok(false)
                }
                Err(e) => {
                    tracing::warn!(
                        "could not open a temporary LAN port ({e}); using hotspot if possible"
                    );
                    self.teardown(&mut st).await;
                    Ok(false)
                }
            }
        })
    }

    fn close_lan(&self) -> BoxFuture<'_, ()> {
        Box::pin(async move {
            let mut st = self.state.lock().await;
            self.close_lan_rule(&mut st).await;
        })
    }

    fn supports_5ghz(&self) -> BoxFuture<'_, Option<bool>> {
        Box::pin(async move {
            let dev = self.api.wifi_device().await.ok()?;
            let flags = self.api.wifi_capabilities(&dev).await.ok()?;
            supports_5ghz(flags)
        })
    }

    fn host(
        &self,
        port: u16,
        peer_5ghz: Option<bool>,
    ) -> BoxFuture<'_, io::Result<WifiCredentials>> {
        Box::pin(async move {
            let mut st = self.begin()?;
            let result = self.host_inner(&mut st, port, peer_5ghz).await;
            // A refusal by the firewall, a missing Wi-Fi device and a Wi-Fi network that is kept are not a hotspot that failed to start: the report has rows for the first two, and the third is a choice.
            match &result {
                Ok(_) => self.notify(LinkNotice::Evidence(RuntimeEvidence::HotspotStarted)),
                Err(e)
                    if matches!(
                        e.kind(),
                        io::ErrorKind::PermissionDenied
                            | io::ErrorKind::NotFound
                            | io::ErrorKind::ResourceBusy
                    ) => {}
                Err(_) => self.notify(LinkNotice::Evidence(RuntimeEvidence::HotspotFailed)),
            }
            if result.is_err() {
                self.teardown(&mut st).await;
            }
            result
        })
    }

    fn join<'a>(&'a self, creds: &'a WifiCredentials) -> BoxFuture<'a, io::Result<Ipv4Addr>> {
        Box::pin(async move {
            let mut st = self.begin()?;
            let result = self.join_inner(&mut st, creds).await;
            if result.is_err() {
                self.teardown(&mut st).await;
            }
            result
        })
    }

    fn release(&self) -> BoxFuture<'_, ()> {
        Box::pin(async move {
            self.shutdown().await;
        })
    }
}

fn client_settings(iface: &str, creds: &WifiCredentials, hidden: bool) -> io::Result<ConnSettings> {
    let mut settings = ConnSettings::new(
        JOIN_PROFILE,
        iface,
        &creds.ssid,
        &creds.password,
        Kind::Client { hidden },
    )?;
    settings.client_band = band_from_frequency(creds.frequency_mhz);
    Ok(settings)
}

/// Looks like a Wi-Fi Direct group name: `DIRECT-xy-KuickShare`.
fn random_ssid() -> String {
    format!("DIRECT-{}-KuickShare", random_alnum(2))
}

fn random_password() -> String {
    random_alnum(PSK_LEN)
}

fn random_alnum(len: usize) -> String {
    rand::rng()
        .sample_iter(Alphanumeric)
        .take(len)
        .map(char::from)
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{
        collections::{BTreeSet, HashMap},
        sync::{Arc, Mutex as StdMutex},
    };
    use zbus::Variant;

    type Fail = Box<dyn Fn(&str, usize) -> Option<io::Error> + Send + Sync>;

    /// Records every call (settings by their redacted `Debug`) and keeps the
    /// set of profiles that exist. `fail(op, n)` fails the n-th (1-based) call of `op`.
    struct Fake {
        log: Arc<StdMutex<Vec<String>>>,
        counts: StdMutex<HashMap<&'static str, usize>>,
        live: StdMutex<BTreeSet<String>>,
        added: StdMutex<Vec<(Option<String>, ConnSettings)>>,
        fail: Fail,
        stale: Vec<String>,
        previous: Option<String>,
        /// `find_ap` finds the AP from this call on (1-based); 0 = never.
        ap_from: usize,
        ip: Option<Ipv4Addr>,
        capabilities: u32,
        lan_devices: Vec<LanEndpoint>,
        route: Option<Ipv4Addr>,
        /// firewalld zone of the LAN interface; `None`: firewalld is absent.
        lan_zone: Option<String>,
        /// This operation never returns (the caller drops the future to simulate a timeout).
        hang: StdMutex<Option<&'static str>>,
        /// The profile active on every interface; `None`: none is.
        network: Option<LanNetwork>,
        /// What polkit grants without asking.
        unasked: Vec<FirewallAccess>,
        zone_view: ZoneView,
        default_zone: String,
        /// Receive ports as (zone, port), in firewalld's saved configuration and at runtime.
        permanent: StdMutex<BTreeSet<(String, u16)>>,
        runtime: StdMutex<BTreeSet<(String, u16)>>,
    }

    impl Fake {
        fn ports(&self, layer: Layer) -> &StdMutex<BTreeSet<(String, u16)>> {
            match layer {
                Layer::Permanent => &self.permanent,
                Layer::Runtime => &self.runtime,
            }
        }

        fn step(&self, op: &'static str, detail: &str) -> io::Result<()> {
            self.log.lock().unwrap().push(format!("{op} {detail}"));
            let n = {
                let mut counts = self.counts.lock().unwrap();
                let n = counts.entry(op).or_default();
                *n += 1;
                *n
            };
            (self.fail)(op, n).map_or(Ok(()), Err)
        }

        /// Never returns when `hang` names this operation.
        async fn maybe_hang(&self, op: &'static str) {
            let hang = *self.hang.lock().unwrap() == Some(op);
            if hang {
                std::future::pending::<()>().await;
            }
        }
    }

    impl NmApi for Fake {
        async fn wifi_device(&self) -> io::Result<WifiDevice> {
            self.step("wifi_device", "")?;
            Ok(WifiDevice {
                path: "/dev/1".into(),
                iface: "wlan0".into(),
            })
        }
        async fn wifi_capabilities(&self, _: &WifiDevice) -> io::Result<u32> {
            self.step("wifi_capabilities", "")?;
            Ok(self.capabilities)
        }
        async fn stale_profiles(&self) -> io::Result<Vec<String>> {
            self.step("stale_profiles", "")?;
            Ok(self.stale.clone())
        }
        async fn current_profile(&self, _: &WifiDevice) -> io::Result<Option<String>> {
            self.step("current_profile", "")?;
            Ok(self.previous.clone())
        }
        async fn add_and_activate(
            &self,
            _: &WifiDevice,
            ap: Option<&str>,
            s: &ConnSettings,
        ) -> io::Result<Created> {
            self.step("add_and_activate", &format!("{ap:?} {s:?}"))?;
            let n = self.added.lock().unwrap().len() + 1;
            self.added
                .lock()
                .unwrap()
                .push((ap.map(str::to_owned), s.clone()));
            let created = Created {
                settings: format!("/set/{n}"),
                active: format!("/act/{n}"),
            };
            self.live.lock().unwrap().insert(created.settings.clone());
            Ok(created)
        }
        async fn wait_activated(&self, active: &str, _: Duration) -> io::Result<()> {
            self.step("wait_activated", active)?;
            self.maybe_hang("wait_activated").await;
            Ok(())
        }
        async fn request_scan(&self, _: &WifiDevice) -> io::Result<()> {
            self.step("request_scan", "")
        }
        async fn find_ap(&self, _: &WifiDevice, _: &[u8]) -> io::Result<Option<String>> {
            self.step("find_ap", "")?;
            let n = self.counts.lock().unwrap()["find_ap"];
            Ok((self.ap_from != 0 && n >= self.ap_from).then(|| "/ap/1".to_owned()))
        }
        async fn ipv4(&self, _: &WifiDevice) -> io::Result<Option<Ipv4Addr>> {
            self.step("ipv4", "")?;
            Ok(self.ip)
        }
        async fn deactivate(&self, active: &str) -> io::Result<()> {
            self.step("deactivate", active)?;
            self.maybe_hang("deactivate").await;
            Ok(())
        }
        async fn delete(&self, settings: &str) -> io::Result<()> {
            let result = self.step("delete", settings);
            // `NotFound`: the profile is gone already, as when NetworkManager removed a volatile one.
            if result
                .as_ref()
                .is_err_and(|e| e.kind() != io::ErrorKind::NotFound)
            {
                return result;
            }
            self.maybe_hang("delete").await;
            self.live.lock().unwrap().remove(settings);
            result
        }
        async fn open_port(&self, port: u16) -> io::Result<()> {
            self.step("open_port", &port.to_string())
        }
        async fn close_port(&self, port: u16) -> io::Result<()> {
            self.step("close_port", &port.to_string())?;
            self.maybe_hang("close_port").await;
            Ok(())
        }
        async fn lan_candidates(&self) -> io::Result<Vec<LanEndpoint>> {
            self.step("lan_candidates", "")?;
            Ok(self.lan_devices.clone())
        }
        fn route_source(&self) -> Option<Ipv4Addr> {
            self.route
        }
        async fn lan_zone(&self, iface: &str) -> io::Result<Option<String>> {
            self.step("lan_zone", iface)?;
            self.maybe_hang("lan_zone").await;
            Ok(self.lan_zone.clone())
        }
        async fn open_lan_port(&self, zone: &str, port: u16) -> io::Result<()> {
            self.step("open_lan_port", &format!("{zone} {port}"))?;
            self.maybe_hang("open_lan_port").await;
            Ok(())
        }
        async fn close_lan_port(&self, zone: &str, port: u16) -> io::Result<()> {
            self.step("close_lan_port", &format!("{zone} {port}"))
        }
        async fn activate(&self, _: &WifiDevice, settings: &str) -> io::Result<()> {
            self.step("activate", settings)
        }
        async fn network_of(&self, iface: &str) -> io::Result<Option<LanNetwork>> {
            self.step("network_of", iface)?;
            self.maybe_hang("network_of").await;
            Ok(self.network.clone())
        }
        async fn firewall_allows(&self, access: FirewallAccess) -> io::Result<Option<bool>> {
            self.step("firewall_allows", &format!("{access:?}"))?;
            self.maybe_hang("firewall_allows").await;
            Ok(self
                .lan_zone
                .as_ref()
                .map(|_| self.unasked.contains(&access)))
        }
        async fn zone_view(&self, zone: &str) -> io::Result<ZoneView> {
            self.step("zone_view", zone)?;
            Ok(self.zone_view.clone())
        }
        async fn default_zone(&self) -> io::Result<String> {
            self.step("default_zone", "")?;
            Ok(self.default_zone.clone())
        }
        async fn saved_port(&self, zone: &str, port: u16) -> io::Result<bool> {
            self.step("saved_port", &format!("{zone} {port}"))?;
            Ok(has(&self.permanent, zone, port))
        }
        async fn add_receive_port(&self, layer: Layer, zone: &str, port: u16) -> io::Result<()> {
            self.step("add_receive_port", &format!("{layer:?} {zone} {port}"))?;
            if self
                .ports(layer)
                .lock()
                .unwrap()
                .insert((zone.to_owned(), port))
            {
                Ok(())
            } else {
                Err(io::Error::new(
                    io::ErrorKind::AlreadyExists,
                    "ALREADY_ENABLED",
                ))
            }
        }
        async fn remove_receive_port(&self, layer: Layer, zone: &str, port: u16) -> io::Result<()> {
            self.step("remove_receive_port", &format!("{layer:?} {zone} {port}"))?;
            self.ports(layer)
                .lock()
                .unwrap()
                .remove(&(zone.to_owned(), port));
            Ok(())
        }
        async fn set_profile_zone(&self, settings: &str, zone: &str) -> io::Result<()> {
            self.step("set_profile_zone", &format!("{settings} {zone}"))
        }
    }

    struct Builder {
        fail: Fail,
        stale: Vec<String>,
        previous: Option<String>,
        ap_from: usize,
        budget: Duration,
        hang: Option<&'static str>,
        capabilities: u32,
        lan_devices: Vec<LanEndpoint>,
        route: Option<Ipv4Addr>,
        lan_zone: Option<String>,
        network: Option<LanNetwork>,
        unasked: Vec<FirewallAccess>,
        zone_view: ZoneView,
        default_zone: String,
    }

    const LAN_IP: Ipv4Addr = Ipv4Addr::new(192, 168, 1, 22);

    /// The home Wi-Fi as NetworkManager keeps it, the profile `previous` names.
    fn home_wifi() -> LanNetwork {
        LanNetwork {
            settings: "/prev/home".into(),
            uuid: "uuid-home".into(),
            id: "Home".into(),
            zone: String::new(),
            secured: true,
            saved: true,
            kind: NetworkKind::Wifi,
        }
    }

    fn lan_endpoint(iface: &str, ip: Ipv4Addr, prefix: u8) -> LanEndpoint {
        LanEndpoint {
            ip,
            prefix,
            iface: iface.into(),
        }
    }

    fn fake() -> Builder {
        Builder {
            fail: Box::new(|_, _| None),
            stale: vec![],
            previous: Some("/prev/home".into()),
            ap_from: 1,
            budget: Duration::from_secs(60),
            hang: None,
            capabilities: FREQ_VALID | FREQ_2GHZ | FREQ_5GHZ,
            lan_devices: vec![lan_endpoint("wlan0", LAN_IP, 24)],
            route: Some(LAN_IP),
            lan_zone: Some("home".into()),
            // No profile for the hotspot guard to keep: the Wi-Fi is taken over as before.
            network: None,
            unasked: vec![
                FirewallAccess::Zones,
                FirewallAccess::ZoneSettings,
                FirewallAccess::Config,
            ],
            zone_view: ZoneView::default(),
            default_zone: "public".into(),
        }
    }

    /// The home Wi-Fi is the LAN and the Wi-Fi device's connection, in `zone` as firewalld applies it (`None`: no firewalld).
    fn on_lan(zone: Option<&str>) -> Builder {
        let mut b = fake();
        b.network = Some(home_wifi());
        b.lan_zone = zone.map(str::to_owned);
        b
    }

    impl Builder {
        fn fail(mut self, f: impl Fn(&str, usize) -> bool + Send + Sync + 'static) -> Self {
            self.fail = Box::new(move |op, n| f(op, n).then(|| io::Error::other("boom")));
            self
        }

        fn build(self) -> (NmLink<Fake>, Arc<StdMutex<Vec<String>>>) {
            let log = Arc::new(StdMutex::default());
            let api = Fake {
                log: log.clone(),
                counts: StdMutex::default(),
                live: StdMutex::default(),
                added: StdMutex::default(),
                fail: self.fail,
                stale: self.stale,
                previous: self.previous,
                ap_from: self.ap_from,
                ip: Some(Ipv4Addr::new(192, 168, 49, 7)),
                capabilities: self.capabilities,
                lan_devices: self.lan_devices,
                route: self.route,
                lan_zone: self.lan_zone,
                hang: StdMutex::new(self.hang),
                network: self.network,
                unasked: self.unasked,
                zone_view: self.zone_view,
                default_zone: self.default_zone,
                permanent: StdMutex::default(),
                runtime: StdMutex::default(),
            };
            let timing = Timing {
                retry_delay: Duration::ZERO,
                poll_delay: Duration::ZERO,
                budget: self.budget,
            };
            (NmLink::with_parts(api, timing), log)
        }
    }

    impl NmLink<Fake> {
        fn with_test_notices(mut self, tx: UnboundedSender<LinkNotice>) -> Self {
            self.notices = Some(tx);
            self
        }
    }

    fn calls(log: &Arc<StdMutex<Vec<String>>>) -> Vec<String> {
        log.lock().unwrap().clone()
    }

    /// Calls recorded so far, not counting the read-only stale-profile listing.
    fn quiet_len(log: &Arc<StdMutex<Vec<String>>>) -> usize {
        calls(log)
            .iter()
            .filter(|c| !c.starts_with("stale_profiles"))
            .count()
    }

    fn count(log: &Arc<StdMutex<Vec<String>>>, prefix: &str) -> usize {
        calls(log).iter().filter(|c| c.starts_with(prefix)).count()
    }

    fn position(log: &Arc<StdMutex<Vec<String>>>, prefix: &str) -> usize {
        calls(log)
            .iter()
            .position(|c| c.starts_with(prefix))
            .unwrap_or_else(|| panic!("no call {prefix}"))
    }

    fn live(link: &NmLink<Fake>) -> usize {
        link.api.live.lock().unwrap().len()
    }

    fn creds() -> WifiCredentials {
        WifiCredentials {
            ssid: "DIRECT-ab-Pixel; $(x) `y`".into(),
            password: "pa ss'w\"d-from-the-phone".into(),
            port: 1234,
            frequency_mhz: 5180,
            gateway: GATEWAY,
        }
    }

    async fn settled() {
        sleep(Duration::from_millis(20)).await;
    }

    /// No secret in the log, in the error or in the settings' `Debug`.
    fn assert_no_secret(link: &NmLink<Fake>, log: &Arc<StdMutex<Vec<String>>>, secret: &str) {
        assert!(!calls(log).iter().any(|c| c.contains(secret)));
        for (_, s) in link.api.added.lock().unwrap().iter() {
            assert!(!format!("{s:?}").contains(secret));
        }
    }

    #[test]
    fn random_credentials_have_the_expected_shape() {
        for _ in 0..50 {
            let ssid = random_ssid();
            assert!(ssid.len() <= MAX_SSID);
            assert!(ssid.starts_with("DIRECT-") && ssid.ends_with("-KuickShare"));
            assert!(ssid.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-'));
            let pw = random_password();
            assert!(pw.len() >= 24 && (MIN_PSK..=MAX_PSK).contains(&pw.len()));
            assert!(pw.bytes().all(|b| b.is_ascii_alphanumeric()));
        }
        assert_ne!(random_password(), random_password());
    }

    #[test]
    fn invalid_ssid_or_key_is_rejected_without_quoting_them() {
        let ok = |ssid: &str, psk: &str| {
            ConnSettings::new("x", "wlan0", ssid, psk, Kind::Client { hidden: false })
        };
        assert!(ok(&"s".repeat(32), &"k".repeat(8)).is_ok());
        assert!(ok(&"s".repeat(32), &"k".repeat(63)).is_ok());
        for (ssid, psk) in [
            ("s".repeat(33), "k".repeat(8)),
            (String::new(), "k".repeat(8)),
            ("s".into(), "k".repeat(7)),
            ("s".into(), "secretsecretsecret".repeat(4)),
        ] {
            let e = ok(&ssid, &psk).unwrap_err();
            assert_eq!(e.kind(), io::ErrorKind::InvalidInput);
            assert!(!e.to_string().contains(&psk));
        }
    }

    #[test]
    fn debug_hides_the_key() {
        let s = ConnSettings::new(
            AP_PROFILE,
            "wlan0",
            "ssid",
            "supersecretkey",
            Kind::Ap(BAND_5GHZ),
        )
        .unwrap();
        assert!(!format!("{s:?}").contains("supersecretkey"));
        assert!(format!("{s:?}").contains("redacted"));
    }

    #[test]
    fn ap_settings_dictionary() {
        let s = ConnSettings::new(
            AP_PROFILE,
            "wlan0",
            "DIRECT-ab-KuickShare",
            "Passw0rdPassw0rd",
            Kind::Ap(BAND_5GHZ),
        )
        .unwrap();
        let d = wire::dict(&s);
        let get = |sec: &str, key: &str| d[sec][key].clone();
        assert_eq!(get("connection", "id"), Variant::from("kuickshare-ap"));
        assert_eq!(get("connection", "type"), Variant::from("802-11-wireless"));
        assert_eq!(get("connection", "autoconnect"), Variant::from(false));
        assert!(!d["connection"].contains_key("zone"));
        assert_eq!(get("connection", "interface-name"), Variant::from("wlan0"));
        assert_eq!(
            get("802-11-wireless", "ssid"),
            Variant::from(b"DIRECT-ab-KuickShare".to_vec())
        );
        assert_eq!(get("802-11-wireless", "mode"), Variant::from("ap"));
        assert_eq!(get("802-11-wireless", "band"), Variant::from("a"));
        assert_eq!(get("802-11-wireless", "channel"), Variant::from(36u32));
        let sec = "802-11-wireless-security";
        assert_eq!(get(sec, "key-mgmt"), Variant::from("wpa-psk"));
        assert_eq!(get(sec, "psk"), Variant::from("Passw0rdPassw0rd"));
        assert_eq!(get(sec, "proto"), Variant::from(vec!["rsn".to_owned()]));
        assert_eq!(get(sec, "pairwise"), Variant::from(vec!["ccmp".to_owned()]));
        assert_eq!(get(sec, "group"), Variant::from(vec!["ccmp".to_owned()]));
        assert_eq!(get("ipv4", "method"), Variant::from("shared"));
        assert!(d["ipv4"].contains_key("address-data"));
        assert_eq!(get("ipv6", "method"), Variant::from("disabled"));
    }

    #[test]
    fn client_settings_dictionary() {
        let c = creds();
        let hidden = |h| wire::dict(&client_settings("wlan0", &c, h).unwrap());
        let d = hidden(false);
        assert_eq!(d["connection"]["id"], Variant::from("kuickshare-join"));
        assert_eq!(d["connection"]["autoconnect"], Variant::from(false));
        assert!(!d["connection"].contains_key("zone"));
        assert_eq!(
            d["802-11-wireless"]["ssid"],
            Variant::from(c.ssid.as_bytes().to_vec())
        );
        assert_eq!(d["802-11-wireless"]["hidden"], Variant::from(false));
        assert_eq!(
            d["802-11-wireless-security"]["psk"],
            Variant::from(c.password.clone())
        );
        assert_eq!(d["ipv4"]["method"], Variant::from("auto"));
        assert_eq!(d["ipv4"]["never-default"], Variant::from(true));
        assert_eq!(d["ipv4"]["ignore-auto-dns"], Variant::from(true));
        assert_eq!(d["ipv6"]["method"], Variant::from("disabled"));
        assert_eq!(
            hidden(true)["802-11-wireless"]["hidden"],
            Variant::from(true)
        );
    }

    #[test]
    fn network_events_are_the_loss_of_the_last_connection_and_the_return_of_one() {
        use NetworkEvent::{Gained, Lost};
        assert_eq!(network_event(Some(70), 20), Some(Lost));
        assert_eq!(network_event(None, 20), Some(Lost));
        assert_eq!(network_event(Some(40), 10), Some(Lost));
        assert_eq!(network_event(Some(20), 70), Some(Gained));
        assert_eq!(network_event(Some(40), 50), Some(Gained));
        // Nothing new: still down, still up, on the way, or the first state seen being "up".
        assert_eq!(network_event(Some(20), 20), None);
        assert_eq!(network_event(Some(20), 40), None);
        assert_eq!(network_event(Some(70), 50), None);
        assert_eq!(network_event(None, 70), None);
    }

    #[tokio::test]
    async fn host_creates_a_shared_ap_with_a_fresh_password() {
        let (link, log) = fake().build();
        let c = link.host(4000, None).await.unwrap();
        assert_eq!((c.port, c.frequency_mhz, c.gateway), (4000, 5180, GATEWAY));
        assert!(c.password.len() >= 24);
        assert!(position(&log, "stale_profiles") < position(&log, "add_and_activate"));
        let added = link.api.added.lock().unwrap().clone();
        assert_eq!(added.len(), 1);
        assert_eq!(added[0].0, None);
        assert_eq!(added[0].1.psk.0, c.password);
        assert_eq!(added[0].1.ssid, c.ssid.as_bytes());
        assert!(matches!(added[0].1.kind, Kind::Ap(b) if b.mhz == 5180 && b.channel == 36));
        assert_no_secret(&link, &log, &c.password);
    }

    #[tokio::test]
    async fn host_opens_only_its_port_in_the_sharing_zone_and_release_closes_it() {
        let (link, log) = fake().build();
        link.host(4000, None).await.unwrap();
        assert!(position(&log, "open_port 4000") < position(&log, "add_and_activate"));
        assert_eq!(link.api.added.lock().unwrap()[0].1.zone, SHARED_ZONE);
        assert_eq!(count(&log, "close_port"), 0);
        link.release().await;
        assert_eq!(count(&log, "close_port 4000"), 1);
        link.release().await;
        assert_eq!(count(&log, "close_port"), 1);
    }

    /// The firewall refused (or is not there): `host` must fail without touching
    /// the AP profile, the previous connection or the zone.
    async fn assert_host_refused(link: &NmLink<Fake>, log: &Arc<StdMutex<Vec<String>>>) {
        let err = link.host(4000, None).await.expect_err("host must refuse");
        assert_eq!(err.kind(), io::ErrorKind::PermissionDenied, "{err}");
        assert!(
            link.api.added.lock().unwrap().is_empty(),
            "no AP profile may be added, in any zone"
        );
        assert!(
            link.api
                .added
                .lock()
                .unwrap()
                .iter()
                .all(|(_, s)| s.zone != OPEN_ZONE)
        );
        assert_eq!(count(log, "add_and_activate"), 0);
        assert_eq!(count(log, "activate"), 0);
        assert_eq!(count(log, "deactivate"), 0);
        assert_eq!(live(link), 0);
    }

    #[tokio::test]
    async fn host_refuses_when_firewall_denies_and_touches_nothing() {
        let (link, log) = fake().fail(|op, _| op == "open_port").build();
        assert_host_refused(&link, &log).await;
    }

    #[tokio::test]
    async fn firewalld_absent_refuses_without_consent() {
        let mut b = fake();
        b.fail = Box::new(|op, _| {
            (op == "open_port")
                .then(|| io::Error::new(io::ErrorKind::NotFound, "firewalld is not running"))
        });
        let (link, log) = b.build();
        assert_host_refused(&link, &log).await;
    }

    #[tokio::test]
    async fn join_never_opens_a_port() {
        let (link, log) = fake().build();
        link.join(&creds()).await.unwrap();
        link.release().await;
        assert_eq!(count(&log, "open_port"), 0);
        assert_eq!(count(&log, "close_port"), 0);
        assert!(
            link.api
                .added
                .lock()
                .unwrap()
                .iter()
                .all(|(_, s)| s.zone != OPEN_ZONE)
        );
    }

    /// The next notice that is not requirements evidence.
    fn next_notice(
        rx: &mut tokio::sync::mpsc::UnboundedReceiver<LinkNotice>,
    ) -> Option<LinkNotice> {
        while let Ok(notice) = rx.try_recv() {
            if !matches!(notice, LinkNotice::Evidence(_)) {
                return Some(notice);
            }
        }
        None
    }

    fn drain(rx: &mut tokio::sync::mpsc::UnboundedReceiver<LinkNotice>) -> Vec<LinkNotice> {
        std::iter::from_fn(|| rx.try_recv().ok()).collect()
    }

    fn evidence(e: RuntimeEvidence) -> LinkNotice {
        LinkNotice::Evidence(e)
    }

    #[tokio::test]
    async fn a_successful_host_reports_the_port_then_the_hotspot() {
        let (link, _) = fake().build();
        let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel();
        let link = link.with_test_notices(tx);
        link.host(4000, None).await.unwrap();
        assert_eq!(
            drain(&mut rx),
            [
                evidence(RuntimeEvidence::FirewallPortOpened),
                evidence(RuntimeEvidence::HotspotStarted)
            ]
        );
    }

    #[tokio::test]
    async fn a_refusal_reports_the_firewall_and_no_failed_hotspot() {
        let (link, _) = fake().fail(|op, _| op == "open_port").build();
        let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel();
        let link = link.with_test_notices(tx);
        assert!(link.host(4000, None).await.is_err());
        assert_eq!(
            drain(&mut rx),
            [
                evidence(RuntimeEvidence::FirewallRefused(
                    BlockReason::FirewallDenied
                )),
                LinkNotice::WifiUpgradeBlocked(BlockReason::FirewallDenied),
            ]
        );
    }

    #[tokio::test]
    async fn a_hotspot_that_does_not_start_is_reported_but_a_missing_device_is_not() {
        let (link, _) = fake().fail(|op, _| op == "add_and_activate").build();
        let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel();
        let link = link.with_test_notices(tx);
        assert!(link.host(4000, None).await.is_err());
        assert_eq!(
            drain(&mut rx).last(),
            Some(&evidence(RuntimeEvidence::HotspotFailed))
        );

        let mut b = fake();
        b.fail = Box::new(|op, _| {
            (op == "wifi_device").then(|| io::Error::new(io::ErrorKind::NotFound, "gone"))
        });
        let (link, _) = b.build();
        let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel();
        let link = link.with_test_notices(tx);
        assert!(link.host(4000, None).await.is_err());
        assert!(drain(&mut rx).is_empty());
    }

    #[tokio::test]
    async fn a_busy_link_reports_nothing() {
        let (link, _) = fake().build();
        let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel();
        let link = link.with_test_notices(tx);
        let held = link.begin().unwrap();
        assert!(link.host(4000, None).await.is_err());
        drop(held);
        assert!(drain(&mut rx).is_empty());
    }

    #[tokio::test]
    async fn the_wifi_device_is_the_first_of_type_2_and_later_ones_are_not_read() {
        use std::sync::atomic::{AtomicUsize, Ordering};
        // (name, type or an error): a type that cannot be read is skipped; the P2P type 30 is
        // not a Wi-Fi device; the device after the first Wi-Fi one is never asked for.
        let devices: Vec<(&str, Option<u32>)> = vec![
            ("lo", Some(14)),
            ("gone", None),
            ("p2p", Some(30)),
            ("wlan0", Some(2)),
            ("veth", None),
            ("wlan1", Some(2)),
        ];
        let asked = AtomicUsize::new(0);
        let (asked_ref, devices_ref) = (&asked, &devices);
        let found = first_wifi(
            devices.iter().map(|(n, _)| (*n).to_owned()).collect(),
            |name: String| async move {
                asked_ref.fetch_add(1, Ordering::SeqCst);
                let kind = devices_ref
                    .iter()
                    .find(|(n, _)| *n == name)
                    .and_then(|(_, t)| *t);
                kind.ok_or(zbus::Error::InvalidReply)
            },
        )
        .await;
        assert_eq!(found.as_deref(), Some("wlan0"));
        assert_eq!(asked.load(Ordering::SeqCst), 4);
        let none = first_wifi(vec!["a".to_owned()], |_: String| async { Ok(1) }).await;
        assert_eq!(none, None);
    }

    #[tokio::test]
    async fn the_refusal_is_reported_with_a_stable_reason() {
        let denied = || fake().fail(|op, _| op == "open_port");
        let absent = || {
            let mut b = fake();
            b.fail = Box::new(|op, _| {
                (op == "open_port").then(|| io::Error::new(io::ErrorKind::NotFound, "gone"))
            });
            b
        };
        for (b, code) in [
            (denied(), "firewall_denied"),
            (absent(), "firewall_missing"),
        ] {
            let (link, _) = b.build();
            let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel();
            let link = link.with_test_notices(tx);
            assert!(link.host(4000, None).await.is_err());
            let Some(LinkNotice::WifiUpgradeBlocked(reason)) = next_notice(&mut rx) else {
                panic!("no notice for {code}");
            };
            assert_eq!(reason.code(), code);
            assert!(next_notice(&mut rx).is_none(), "one notice per refusal");
        }
    }

    #[tokio::test]
    async fn consent_allows_open_zone_when_denied() {
        let (link, log) = fake().fail(|op, _| op == "open_port").build();
        let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel();
        let link = link.with_test_notices(tx);
        link.set_hotspot_policy(HotspotPolicy::AllowOpenZone);
        link.host(4000, None).await.unwrap();
        assert_eq!(link.api.added.lock().unwrap()[0].1.zone, OPEN_ZONE);
        assert!(next_notice(&mut rx).is_none(), "nothing was blocked");
        link.release().await;
        // The port was never opened, so there is none to close.
        assert_eq!(count(&log, "close_port"), 0);
    }

    #[tokio::test]
    async fn no_firewalld_with_consent_leaves_zone_empty() {
        let mut b = fake();
        b.fail = Box::new(|op, _| {
            (op == "open_port")
                .then(|| io::Error::new(io::ErrorKind::NotFound, "firewalld is not running"))
        });
        let (link, _) = b.build();
        link.set_hotspot_policy(HotspotPolicy::AllowOpenZone);
        link.host(4000, None).await.unwrap();
        let added = link.api.added.lock().unwrap().clone();
        assert_eq!(added[0].1.zone, "");
        assert!(added.iter().all(|(_, s)| s.zone != OPEN_ZONE));
    }

    #[tokio::test]
    async fn consent_does_not_change_the_targeted_port_when_it_can_be_opened() {
        let (link, _) = fake().build();
        link.set_hotspot_policy(HotspotPolicy::AllowOpenZone);
        link.host(4000, None).await.unwrap();
        assert_eq!(link.api.added.lock().unwrap()[0].1.zone, SHARED_ZONE);
    }

    #[tokio::test]
    async fn consent_taken_back_refuses_the_next_hotspot() {
        // The consent counts when a hotspot starts: once taken back, the next one is refused.
        let (link, _) = fake().fail(|op, _| op == "open_port").build();
        assert_eq!(link.hotspot_policy(), HotspotPolicy::TargetedPortOnly);
        link.set_hotspot_policy(HotspotPolicy::AllowOpenZone);
        link.host(4000, None).await.unwrap();
        link.release().await;
        link.set_hotspot_policy(HotspotPolicy::TargetedPortOnly);
        let e = link.host(4000, None).await.unwrap_err();
        assert_eq!(e.kind(), io::ErrorKind::PermissionDenied);
    }

    #[tokio::test]
    async fn dropped_host_is_cleaned_by_release() {
        let mut b = fake();
        b.hang = Some("wait_activated");
        let (link, log) = b.build();
        // The host future is dropped half-way (the upgrade timed out or was cancelled).
        let timed_out =
            tokio::time::timeout(Duration::from_millis(50), link.host(4000, None)).await;
        assert!(timed_out.is_err(), "the host call was meant to hang");
        assert_eq!(count(&log, "open_port 4000"), 1);
        assert_eq!(live(&link), 1);
        assert_eq!(count(&log, "close_port"), 0);
        // The link still looks busy until it is released.
        assert_eq!(
            link.host(5, None).await.unwrap_err().kind(),
            io::ErrorKind::WouldBlock
        );

        link.release().await;
        assert_eq!(count(&log, "close_port 4000"), 1);
        assert_eq!(live(&link), 0);
        assert_eq!(count(&log, "activate /prev/home"), 1);
        // Free again, and a second release does nothing.
        let n = quiet_len(&log);
        link.release().await;
        assert_eq!(quiet_len(&log), n);
    }

    #[tokio::test]
    async fn shutdown_closes_port_and_restores_previous() {
        let (link, log) = fake().build();
        link.host(4000, None).await.unwrap();
        assert_eq!(count(&log, "close_port"), 0);
        // The shutdown goes through the very link the transfer used, not through a new one.
        link.shutdown().await;
        assert_eq!(count(&log, "close_port 4000"), 1);
        assert_eq!(count(&log, "deactivate /act/1"), 1);
        assert_eq!(count(&log, "delete /set/1"), 1);
        assert_eq!(count(&log, "activate /prev/home"), 1);
        assert_eq!(live(&link), 0);
        // Idempotent.
        let n = quiet_len(&log);
        link.shutdown().await;
        assert_eq!(quiet_len(&log), n);
    }

    #[tokio::test]
    async fn shutdown_sweeps_leftover_profiles_even_when_nothing_is_up() {
        let mut b = fake();
        b.stale = vec!["/leaked/1".into()];
        let (link, log) = b.build();
        link.shutdown().await;
        assert_eq!(count(&log, "delete /leaked/1"), 1);
        assert_eq!(count(&log, "close_port"), 0);
        assert_eq!(count(&log, "activate"), 0);
    }

    #[tokio::test]
    async fn dropping_shutdown_while_host_holds_the_link_loses_nothing() {
        let mut b = fake();
        b.hang = Some("wait_activated");
        let (link, log) = b.build();
        let link = Arc::new(link);
        let host = tokio::spawn({
            let link = link.clone();
            async move { link.host(4000, None).await }
        });
        settled().await;
        // The shutdown waits for the link and gives up (the daemon's bound runs out).
        let waited = tokio::time::timeout(Duration::from_millis(50), link.shutdown()).await;
        assert!(waited.is_err());
        assert_eq!(count(&log, "close_port"), 0);
        // Then the host goes too (its future is dropped).
        host.abort();
        let _ = host.await;
        assert_eq!(live(&link), 1);

        link.release().await;
        assert_eq!(count(&log, "close_port 4000"), 1);
        assert_eq!(live(&link), 0);
        assert_eq!(count(&log, "activate /prev/home"), 1);
    }

    #[tokio::test]
    async fn dropping_the_teardown_half_way_lets_release_finish_it() {
        let (link, log) = fake().build();
        link.host(4000, None).await.unwrap();
        // The profile cannot be deleted in time: the port is closed and the profile is stopped.
        *link.api.hang.lock().unwrap() = Some("delete");
        let waited = tokio::time::timeout(Duration::from_millis(50), link.shutdown()).await;
        assert!(waited.is_err());
        assert_eq!(count(&log, "close_port 4000"), 1);
        assert_eq!(count(&log, "deactivate /act/1"), 1);
        assert_eq!(count(&log, "activate /prev/home"), 0);
        assert_eq!(live(&link), 1);

        *link.api.hang.lock().unwrap() = None;
        link.release().await;
        // The port is not closed twice; the rest is done.
        assert_eq!(count(&log, "close_port"), 1);
        assert_eq!(count(&log, "delete /set/1"), 2);
        assert_eq!(live(&link), 0);
        assert_eq!(count(&log, "activate /prev/home"), 1);
    }

    #[tokio::test]
    async fn dropping_the_teardown_while_closing_the_port_keeps_the_port_for_release() {
        let (link, log) = fake().build();
        link.host(4000, None).await.unwrap();
        *link.api.hang.lock().unwrap() = Some("close_port");
        let waited = tokio::time::timeout(Duration::from_millis(50), link.shutdown()).await;
        assert!(waited.is_err());
        *link.api.hang.lock().unwrap() = None;
        link.release().await;
        assert_eq!(count(&log, "close_port 4000"), 2);
        assert_eq!(live(&link), 0);
        assert_eq!(count(&log, "activate /prev/home"), 1);
    }

    #[tokio::test]
    async fn taking_back_the_consent_stops_a_hotspot_in_an_open_zone() {
        let (link, log) = fake().fail(|op, _| op == "open_port").build();
        link.set_hotspot_policy(HotspotPolicy::AllowOpenZone);
        link.host(4000, None).await.unwrap();
        assert_eq!(live(&link), 1);

        // Still allowed: nothing happens.
        link.drop_open_zone_hotspot().await;
        assert_eq!(live(&link), 1);

        link.set_hotspot_policy(HotspotPolicy::TargetedPortOnly);
        link.drop_open_zone_hotspot().await;
        assert_eq!(live(&link), 0);
        assert_eq!(count(&log, "deactivate /act/1"), 1);
        assert_eq!(count(&log, "activate /prev/home"), 1);
        // The link is free for the next upgrade, which is now refused.
        let e = link.host(4000, None).await.unwrap_err();
        assert_eq!(e.kind(), io::ErrorKind::PermissionDenied);
    }

    #[tokio::test]
    async fn taking_back_the_consent_leaves_a_targeted_hotspot_alone() {
        let (link, _) = fake().build();
        link.set_hotspot_policy(HotspotPolicy::AllowOpenZone);
        link.host(4000, None).await.unwrap();
        link.set_hotspot_policy(HotspotPolicy::TargetedPortOnly);
        link.drop_open_zone_hotspot().await;
        assert_eq!(live(&link), 1);
    }

    #[tokio::test]
    async fn a_consent_taken_back_while_the_port_is_refused_is_honoured() {
        // The policy is read at the zone choice, after the calls that precede it.
        let (link, _) = fake().fail(|op, _| op == "open_port").build();
        link.set_hotspot_policy(HotspotPolicy::AllowOpenZone);
        link.set_hotspot_policy(HotspotPolicy::TargetedPortOnly);
        let e = link.host(4000, None).await.unwrap_err();
        assert_eq!(e.kind(), io::ErrorKind::PermissionDenied);
        assert_eq!(live(&link), 0);
    }

    #[test]
    fn firewall_errors_are_told_apart() {
        use zbus::fdo::Error as Fdo;
        let fdo = |e: Fdo| zbus::Error::FDO(Box::new(e));
        let missing = [
            fdo(Fdo::ServiceUnknown("x".into())),
            fdo(Fdo::NameHasNoOwner("x".into())),
            fdo(Fdo::Disconnected("x".into())),
            fdo(Fdo::NoServer("x".into())),
            fdo(Fdo::SpawnExecFailed("x".into())),
            fdo(Fdo::SpawnFailed("x".into())),
            zbus::Error::InputOutput(Arc::new(io::Error::other("no socket"))),
            zbus::Error::Address("bad".into()),
        ];
        for e in missing {
            assert_eq!(classify_firewall_error(&e), FirewallFault::Missing, "{e:?}");
            assert_eq!(firewall_err(e).kind(), io::ErrorKind::NotFound);
        }
        let denied = [
            fdo(Fdo::AccessDenied("x".into())),
            fdo(Fdo::AuthFailed("x".into())),
        ];
        for e in denied {
            assert_eq!(classify_firewall_error(&e), FirewallFault::Denied, "{e:?}");
            assert_eq!(firewall_err(e).kind(), io::ErrorKind::PermissionDenied);
        }
        // Anything else stops the hotspot too, but is neither "missing" nor a refusal.
        for e in [
            fdo(Fdo::Failed("x".into())),
            zbus::Error::Failure("x".into()),
        ] {
            assert_eq!(classify_firewall_error(&e), FirewallFault::Other, "{e:?}");
            assert_eq!(firewall_err(e).kind(), io::ErrorKind::Other);
        }
    }

    #[test]
    fn a_firewalld_refusal_by_polkit_is_a_denial() {
        let call = zbus::Message::method_call("/org/fedoraproject/FirewallD1", "addPort")
            .build(&())
            .unwrap();
        let name = |n: &str| zbus::names::OwnedErrorName::try_from(n).unwrap();
        let by_message = zbus::Error::MethodError(
            name("org.fedoraproject.FirewallD1.Exception"),
            Some("NOT_AUTHORIZED: addPort()".into()),
            call.clone(),
        );
        assert_eq!(classify_firewall_error(&by_message), FirewallFault::Denied);
        let by_name = zbus::Error::MethodError(
            name("org.freedesktop.PolicyKit1.Error.InteractiveAuthorizationRequired"),
            None,
            call.clone(),
        );
        assert_eq!(classify_firewall_error(&by_name), FirewallFault::Denied);
        let other = zbus::Error::MethodError(
            name("org.fedoraproject.FirewallD1.Exception"),
            Some("INVALID_ZONE: nm-shared".into()),
            call,
        );
        assert_eq!(classify_firewall_error(&other), FirewallFault::Other);
    }

    #[tokio::test]
    async fn release_removes_everything_restores_previous_and_is_idempotent() {
        let (link, log) = fake().build();
        link.host(1, None).await.unwrap();
        link.release().await;
        settled().await;
        assert_eq!(live(&link), 0);
        assert_eq!(count(&log, "deactivate /act/1"), 1);
        assert_eq!(count(&log, "delete /set/1"), 1);
        assert_eq!(count(&log, "activate /prev/home"), 1);
        assert!(position(&log, "delete /set/1") < position(&log, "activate /prev/home"));
        let n = quiet_len(&log);
        link.release().await;
        assert_eq!(quiet_len(&log), n);
        // The link is free again.
        link.host(1, None).await.unwrap();
    }

    #[test]
    fn capability_flags_only_answer_if_valid() {
        assert_eq!(supports_5ghz(FREQ_5GHZ), None);
        assert_eq!(supports_5ghz(0), None);
        assert_eq!(supports_5ghz(FREQ_VALID | FREQ_2GHZ), Some(false));
        assert_eq!(supports_5ghz(FREQ_VALID | FREQ_5GHZ), Some(true));
        assert_eq!(
            supports_5ghz(FREQ_VALID | FREQ_2GHZ | FREQ_5GHZ),
            Some(true)
        );
    }

    #[tokio::test]
    async fn capabilities_from_selected_wifi_device() {
        let (link, log) = fake().build();
        assert_eq!(link.supports_5ghz().await, Some(true));
        assert_eq!(count(&log, "wifi_capabilities"), 1);
    }

    #[tokio::test]
    async fn host_obeys_a_24ghz_only_peer() {
        let (link, log) = fake().build();
        let creds = link.host(4100, Some(false)).await.unwrap();
        assert_eq!(creds.frequency_mhz, 2437);
        assert_eq!(count(&log, "add_and_activate"), 1);
        let added = link.api.added.lock().unwrap();
        assert!(matches!(added[0].1.kind, Kind::Ap(b) if b.nm_name == "bg"));
    }

    #[tokio::test]
    async fn host_ignores_unspecified_peer_band() {
        let (link, _) = fake().build();
        assert_eq!(link.host(4100, None).await.unwrap().frequency_mhz, 5180);
    }

    #[tokio::test]
    async fn host_falls_back_to_2ghz_and_drops_the_5ghz_profile() {
        let (link, log) = fake()
            .fail(|op, n| op == "wait_activated" && n == 1)
            .build();
        let c = link.host(1, None).await.unwrap();
        assert_eq!(c.frequency_mhz, 2437);
        let added = link.api.added.lock().unwrap().clone();
        assert_eq!(added.len(), 2);
        assert!(matches!(added[0].1.kind, Kind::Ap(b) if b.nm_name == "a"));
        assert!(matches!(added[1].1.kind, Kind::Ap(b) if b.nm_name == "bg" && b.channel == 6));
        assert_eq!(count(&log, "delete /set/1"), 1);
        assert_eq!(live(&link), 1);
    }

    #[tokio::test]
    async fn add_failure_also_falls_back() {
        let (link, _) = fake()
            .fail(|op, n| op == "add_and_activate" && n == 1)
            .build();
        assert_eq!(link.host(1, None).await.unwrap().frequency_mhz, 2437);
    }

    #[tokio::test]
    async fn host_cleans_up_after_every_failure_point() {
        for (op, from) in [
            ("wifi_device", 1),
            ("add_and_activate", 1),
            ("wait_activated", 1),
        ] {
            let (link, log) = fake().fail(move |o, n| o == op && n >= from).build();
            let e = link.host(1, None).await.unwrap_err();
            assert_eq!(e.to_string(), "boom", "{op}");
            settled().await;
            assert_eq!(live(&link), 0, "{op}");
            assert_eq!(count(&log, "close_port"), count(&log, "open_port"), "{op}");
            let wifi_touched = count(&log, "add_and_activate") > 0;
            assert_eq!(count(&log, "activate /prev/home"), wifi_touched as usize);
            let n = quiet_len(&log);
            link.release().await;
            assert_eq!(quiet_len(&log), n, "{op}");
        }
    }

    #[tokio::test]
    async fn only_the_second_attempt_failing_cleans_up_too() {
        let (link, _) = fake()
            .fail(|op, n| {
                (op == "wait_activated" && n >= 1) || (op == "add_and_activate" && n == 2)
            })
            .build();
        assert!(link.host(1, None).await.is_err());
        assert_eq!(live(&link), 0);
    }

    #[tokio::test]
    async fn lookups_that_fail_do_not_stop_hosting() {
        let (link, _) = fake()
            .fail(|op, _| op == "stale_profiles" || op == "current_profile")
            .build();
        link.host(1, None).await.unwrap();
        link.release().await;
        assert_eq!(live(&link), 0);
    }

    #[tokio::test]
    async fn a_second_upgrade_is_refused_and_does_not_tear_down_the_first() {
        let (link, log) = fake().build();
        link.host(1, None).await.unwrap();
        let n = quiet_len(&log);
        let e = link.host(2, None).await.unwrap_err();
        assert_eq!(e.kind(), io::ErrorKind::WouldBlock);
        let e = link.join(&creds()).await.unwrap_err();
        assert_eq!(e.kind(), io::ErrorKind::WouldBlock);
        assert_eq!(quiet_len(&log), n);
        assert_eq!(live(&link), 1);
        link.release().await;
        assert_eq!(live(&link), 0);
    }

    #[tokio::test]
    async fn stale_profiles_are_swept_before_hosting_and_joining() {
        let stale = || vec!["/old/1".to_owned(), "/old/2".to_owned()];
        let mut b = fake();
        b.stale = stale();
        let (link, log) = b.build();
        link.host(1, None).await.unwrap();
        assert_eq!(count(&log, "delete /old/"), 2);
        assert!(position(&log, "delete /old/1") < position(&log, "add_and_activate"));
        link.release().await;

        let mut b = fake();
        b.stale = stale();
        let (link, log) = b.build();
        link.join(&creds()).await.unwrap();
        assert_eq!(count(&log, "delete /old/"), 2);
        assert!(position(&log, "delete /old/2") < position(&log, "add_and_activate"));
    }

    #[tokio::test]
    async fn cleanup_stale_sweeps_and_tears_down() {
        let mut b = fake();
        b.stale = vec!["/old/1".into()];
        let (link, log) = b.build();
        link.host(1, None).await.unwrap();
        link.shutdown().await;
        assert_eq!(count(&log, "delete /old/1"), 2); // sweep at host + at cleanup
        assert_eq!(live(&link), 0);
        link.host(1, None).await.unwrap(); // free again
    }

    #[test]
    fn only_connected_ethernet_and_wifi_devices_are_lan_candidates() {
        // NMDeviceType: 1 Ethernet, 2 Wi-Fi, 13 bridge, 16 tun, 20 veth, 29 WireGuard, 30 Wi-Fi P2P.
        for (kind, state, expected) in [
            (1, 100, true),
            (2, 100, true),
            (2, 40, false),
            (1, 20, false),
            (13, 100, false),
            (16, 100, false),
            (20, 100, false),
            (29, 100, false),
            (30, 100, false),
        ] {
            assert_eq!(
                is_lan_device(kind, state),
                expected,
                "type {kind} state {state}"
            );
        }
    }

    #[test]
    fn the_default_route_is_preferred_only_among_the_candidates() {
        let wlan = lan_endpoint("wlp2s0", LAN_IP, 24);
        let eth = lan_endpoint("enp3s0", Ipv4Addr::new(10, 2, 0, 15), 24);
        let wg_source = Ipv4Addr::new(10, 50, 0, 4);

        // Full-tunnel VPN: the route source is the tunnel's, which is not a candidate.
        assert_eq!(
            select_lan_endpoint(std::slice::from_ref(&wlan), Some(wg_source)),
            Some(wlan.clone())
        );
        // Only virtual devices: no candidate at all.
        assert_eq!(select_lan_endpoint(&[], Some(wg_source)), None);
        assert_eq!(select_lan_endpoint(&[], None), None);
        // Two physical devices: the one of the default route, else (on different networks) none.
        let both = [eth.clone(), wlan.clone()];
        assert_eq!(
            select_lan_endpoint(&both, Some(wlan.ip)),
            Some(wlan.clone())
        );
        assert_eq!(select_lan_endpoint(&both, Some(eth.ip)), Some(eth.clone()));
        assert_eq!(select_lan_endpoint(&both, None), None);
        // A public address is never offered.
        let public = lan_endpoint("enp3s0", Ipv4Addr::new(93, 184, 216, 34), 24);
        assert_eq!(select_lan_endpoint(&[public], None), None);
    }

    #[test]
    fn networks_the_default_route_does_not_pick_are_not_guessed() {
        let eth = lan_endpoint("enp3s0", Ipv4Addr::new(10, 2, 0, 15), 24);
        let wlan = lan_endpoint("wlp2s0", LAN_IP, 24);
        let both = [eth, wlan.clone()];
        let wg_source = Ipv4Addr::new(10, 50, 0, 4);

        assert_eq!(select_lan_endpoint(&both, None), None);
        assert_eq!(select_lan_endpoint(&both, Some(wg_source)), None);
        assert_eq!(select_lan_endpoint(&both, Some(wlan.ip)), Some(wlan));
    }

    #[test]
    fn two_devices_on_one_network_are_not_ambiguous() {
        let eth = lan_endpoint("enp3s0", Ipv4Addr::new(192, 168, 1, 10), 24);
        let wlan = lan_endpoint("wlp2s0", LAN_IP, 24);
        let both = [eth.clone(), wlan];
        let wg_source = Ipv4Addr::new(10, 50, 0, 4);

        assert_eq!(select_lan_endpoint(&both, None), Some(eth.clone()));
        assert_eq!(select_lan_endpoint(&both, Some(wg_source)), Some(eth));
    }

    #[test]
    fn an_address_without_neighbours_is_never_offered() {
        let at = |prefix| lan_endpoint("enp3s0", LAN_IP, prefix);

        assert_eq!(select_lan_endpoint(&[at(32)], Some(LAN_IP)), None);
        assert_eq!(select_lan_endpoint(&[at(31)], None), None);
        assert_eq!(select_lan_endpoint(&[at(30)], None), Some(at(30)));
        // A /32 beside a /24: only the /24 is left, so nothing is ambiguous.
        let wlan = lan_endpoint("wlp2s0", Ipv4Addr::new(10, 2, 0, 15), 24);
        assert_eq!(
            select_lan_endpoint(&[at(32), wlan.clone()], None),
            Some(wlan)
        );
    }

    #[test]
    fn a_host_address_listed_first_does_not_hide_the_device() {
        let host = (Ipv4Addr::new(10, 0, 0, 5), 32);
        let lan = (Ipv4Addr::new(192, 168, 1, 22), 24);
        assert_eq!(preferred_address([host, lan].into_iter()), Some(lan));
        assert_eq!(preferred_address([lan, host].into_iter()), Some(lan));
        assert_eq!(preferred_address([host].into_iter()), Some(host));
        assert_eq!(preferred_address(std::iter::empty()), None);
    }

    #[test]
    fn a_missing_prefix_counts_as_a_host_address() {
        use zbus::{OwnedVariant, Variant};
        let entry = |prefix: Option<u32>| {
            let mut map = HashMap::from([(
                "address".to_owned(),
                OwnedVariant::try_from(Variant::from("192.168.1.22")).unwrap(),
            )]);
            if let Some(prefix) = prefix {
                map.insert("prefix".to_owned(), OwnedVariant::from(prefix));
            }
            map
        };

        assert_eq!(address_entry(entry(Some(24))), Some((LAN_IP, 24)));
        assert_eq!(address_entry(entry(None)), Some((LAN_IP, 32)));
        assert_eq!(address_entry(entry(Some(33))), Some((LAN_IP, 32)));
        assert_eq!(address_entry(HashMap::new()), None);
    }

    #[tokio::test]
    async fn the_lan_address_comes_from_the_networkmanager_devices() {
        // WireGuard full tunnel: the route source is on wg0, the Wi-Fi address is picked.
        let mut b = fake();
        b.route = Some(Ipv4Addr::new(10, 50, 0, 4));
        let (link, _) = b.build();
        assert_eq!(link.lan_address().await, Some(LAN_IP));

        // Two networks and the route on neither: no guess, the hotspot instead.
        let mut b = fake();
        b.lan_devices = vec![
            lan_endpoint("enp3s0", Ipv4Addr::new(10, 2, 0, 15), 24),
            lan_endpoint("wlan0", LAN_IP, 24),
        ];
        b.route = Some(Ipv4Addr::new(10, 50, 0, 4));
        let (link, _) = b.build();
        assert_eq!(link.lan_address().await, None);

        let mut b = fake();
        b.lan_devices = vec![];
        let (link, _) = b.build();
        assert_eq!(link.lan_address().await, None);

        // Without NetworkManager there is no LAN offer.
        let (link, _) = fake().fail(|op, _| op == "lan_candidates").build();
        assert_eq!(link.lan_address().await, None);
    }

    #[tokio::test]
    async fn the_lan_port_is_not_opened_in_an_untrusted_zone() {
        for zone in REFUSED_LAN_ZONES {
            let mut b = fake();
            b.lan_zone = Some((*zone).into());
            let (link, log) = b.build();
            assert!(!link.host_lan(LAN_IP, 4000).await.unwrap(), "{zone}");
            assert_eq!(count(&log, "open_lan_port"), 0, "{zone}");
            assert!(link.begin().is_ok(), "{zone}: the link must be free");
        }
        for zone in ["home", "FedoraWorkstation", "work", "trusted"] {
            let mut b = fake();
            b.lan_zone = Some(zone.into());
            let (link, log) = b.build();
            assert!(link.host_lan(LAN_IP, 4000).await.unwrap(), "{zone}");
            assert_eq!(count(&log, &format!("open_lan_port {zone} 4000")), 1);
        }
    }

    /// ALREADY_ENABLED: the LAN is offered, and the rule that is not ours is never removed.
    #[tokio::test]
    async fn a_port_the_zone_already_lets_in_is_offered_and_left_alone() {
        let mut b = fake();
        b.lan_zone = Some("FedoraWorkstation".into());
        b.fail = Box::new(|op, _| {
            (op == "open_lan_port").then(|| {
                io::Error::new(
                    io::ErrorKind::AlreadyExists,
                    "ALREADY_ENABLED: '4000:tcp' already in 'FedoraWorkstation'",
                )
            })
        });
        let (link, log) = b.build();
        assert!(link.host_lan(LAN_IP, 4000).await.unwrap());
        link.close_lan().await;
        link.release().await;
        assert_eq!(count(&log, "close_lan_port"), 0);
        assert!(link.begin().is_ok(), "the link must be free");
    }

    #[tokio::test]
    async fn the_lan_is_not_offered_on_an_address_that_is_gone_and_needs_no_rule_without_firewalld()
    {
        let (link, log) = fake().build();
        assert!(
            !link
                .host_lan(Ipv4Addr::new(10, 9, 9, 9), 4000)
                .await
                .unwrap()
        );
        assert_eq!(count(&log, "open_lan_port"), 0);

        let mut b = fake();
        b.lan_zone = None;
        let (link, log) = b.build();
        assert!(link.host_lan(LAN_IP, 4000).await.unwrap());
        link.release().await;
        assert_eq!(count(&log, "open_lan_port"), 0);
        assert_eq!(count(&log, "close_lan_port"), 0);
    }

    #[tokio::test]
    async fn a_refused_firewall_call_leaves_no_lease_and_no_hotspot_is_touched() {
        let (link, log) = fake().fail(|op, _| op == "open_lan_port").build();
        assert!(!link.host_lan(LAN_IP, 4000).await.unwrap());
        // The rule may have been half added: removing it is tried, and the link is free.
        assert_eq!(count(&log, "close_lan_port home 4000"), 1);
        assert!(link.begin().is_ok());
        assert_eq!(count(&log, "add_and_activate"), 0);
    }

    #[tokio::test]
    async fn the_lan_port_is_closed_early_and_the_lease_ends_with_release() {
        let (link, log) = fake().build();
        assert!(link.host_lan(LAN_IP, 4000).await.unwrap());
        link.close_lan().await;
        assert_eq!(count(&log, "close_lan_port home 4000"), 1);
        // The lease is still held: nothing else gets the link before `release`.
        assert!(link.begin().is_err());
        link.close_lan().await;
        link.release().await;
        assert_eq!(count(&log, "close_lan_port"), 1);
        assert!(link.begin().is_ok());
        assert_eq!(count(&log, "deactivate"), 0);
        assert_eq!(count(&log, "activate"), 0);
    }

    #[tokio::test]
    async fn an_open_that_is_cancelled_is_still_closed_by_release() {
        use futures_util::FutureExt;
        let mut b = fake();
        b.hang = Some("open_lan_port");
        let (link, log) = b.build();
        // Polled once and dropped while the firewall call is pending.
        assert!(link.host_lan(LAN_IP, 4000).now_or_never().is_none());
        assert_eq!(count(&log, "open_lan_port home 4000"), 1);
        assert_eq!(count(&log, "close_lan_port"), 0);
        link.release().await;
        // The port was recorded before it was opened, so it is closed.
        assert_eq!(count(&log, "close_lan_port home 4000"), 1);
        assert!(link.begin().is_ok());
    }

    #[tokio::test]
    async fn release_finishes_even_if_the_port_was_never_added() {
        let (link, log) = fake().fail(|op, _| op == "close_lan_port").build();
        assert!(link.host_lan(LAN_IP, 4000).await.unwrap());
        link.release().await;
        assert_eq!(count(&log, "close_lan_port home 4000"), 1);
        assert!(link.begin().is_ok());
    }

    #[test]
    fn temporary_profiles_are_volatile_and_bound_to_the_daemon_and_saved_ones_are_not() {
        for kind in [
            Kind::Ap(BAND_5GHZ),
            Kind::Client { hidden: false },
            Kind::Client { hidden: true },
        ] {
            let o = activation_options(kind);
            assert_eq!(o.len(), 2);
            assert_eq!(o["persist"], Variant::from("volatile"));
            assert_eq!(o["bind-activation"], Variant::from("dbus-client"));
        }
        for security in [
            SavedSecurity::Open,
            SavedSecurity::WpaPsk,
            SavedSecurity::Sae,
        ] {
            let o = activation_options(Kind::Saved { security });
            assert_eq!(o.len(), 1);
            assert_eq!(o["persist"], Variant::from("disk"));
        }
    }

    #[test]
    fn only_a_vanished_object_or_connection_counts_as_gone() {
        use zbus::fdo::Error as Fdo;
        let fdo = |e: Fdo| zbus::Error::FDO(Box::new(e));
        let call = zbus::Message::method_call("/org/freedesktop/NetworkManager", "Delete")
            .build(&())
            .unwrap();
        let method_error = |name: &str, detail: Option<&str>| {
            zbus::Error::MethodError(
                zbus::names::OwnedErrorName::try_from(name).unwrap(),
                detail.map(str::to_owned),
                call.clone(),
            )
        };
        assert!(is_gone(&fdo(Fdo::UnknownObject("x".into()))));
        assert!(is_gone(&method_error(
            "org.freedesktop.NetworkManager.UnknownConnection",
            None
        )));
        assert!(is_gone(&method_error(
            "org.freedesktop.DBus.Error.UnknownObject",
            None
        )));
        // Too broad: it also means the object is not what we think it is.
        assert!(!is_gone(&fdo(Fdo::UnknownMethod("x".into()))));
        assert!(!is_gone(&method_error(
            "org.freedesktop.DBus.Error.UnknownMethod",
            None
        )));
        assert!(!is_gone(&fdo(Fdo::AccessDenied("x".into()))));
        assert!(!is_gone(&zbus::Error::Failure("x".into())));
        assert!(!is_gone(&method_error(
            "org.freedesktop.NetworkManager.Settings.Connection.InvalidProperty",
            None
        )));
    }

    #[test]
    fn a_port_that_is_not_open_is_recognised_in_the_firewalld_error() {
        let call = zbus::Message::method_call("/org/fedoraproject/FirewallD1", "removePort")
            .build(&())
            .unwrap();
        let exception = |detail: Option<&str>| {
            zbus::Error::MethodError(
                zbus::names::OwnedErrorName::try_from("org.fedoraproject.FirewallD1.Exception")
                    .unwrap(),
                detail.map(str::to_owned),
                call.clone(),
            )
        };
        assert!(is_port_not_enabled(&exception(Some(
            "NOT_ENABLED: 4000:tcp"
        ))));
        assert!(!is_port_not_enabled(&exception(Some("INVALID_ZONE: x"))));
        assert!(!is_port_not_enabled(&exception(None)));
        assert!(!is_port_not_enabled(&zbus::Error::Failure("x".into())));
        // The answer to addPort in a zone that already lets the port in, as firewalld gave it
        // in a hand test.
        assert!(is_port_already_enabled(&exception(Some(
            "ALREADY_ENABLED: '40105:tcp' already in 'FedoraWorkstation'"
        ))));
        assert!(!is_port_already_enabled(&exception(Some(
            "NOT_AUTHORIZED: addPort()"
        ))));
        assert!(!is_port_already_enabled(&exception(None)));
        assert!(!is_port_already_enabled(&zbus::Error::Failure("x".into())));
    }

    #[tokio::test]
    async fn profiles_that_are_already_gone_are_not_a_problem() {
        let mut b = fake();
        b.stale = vec!["/old/1".into()];
        b.fail = Box::new(|op, _| {
            (op == "delete").then(|| io::Error::new(io::ErrorKind::NotFound, "gone"))
        });
        let (link, log) = b.build();
        // The sweep at the start and the teardown both meet a profile that is gone.
        link.host(1, None).await.unwrap();
        link.release().await;
        assert_eq!(count(&log, "delete /set/1"), 1);
        assert_eq!(live(&link), 0);
        // The link is free again.
        link.host(1, None).await.unwrap();
    }

    #[tokio::test]
    async fn the_5ghz_support_follows_the_adapters_bands() {
        for (flags, expected) in [
            (FREQ_VALID | FREQ_2GHZ | FREQ_5GHZ, Some(true)),
            (FREQ_VALID | FREQ_2GHZ, Some(false)),
            // Band information that NetworkManager does not call valid says nothing.
            (FREQ_2GHZ | FREQ_5GHZ, None),
            (0, None),
        ] {
            let mut b = fake();
            b.capabilities = flags;
            let (link, _) = b.build();
            assert_eq!(link.supports_5ghz().await, expected, "{flags:#x}");
        }
        for op in ["wifi_device", "wifi_capabilities"] {
            let (link, _) = fake().fail(move |o, _| o == op).build();
            assert_eq!(link.supports_5ghz().await, None, "{op}");
        }
    }

    #[tokio::test]
    async fn a_lan_firewall_rule_is_removed_without_touching_wifi() {
        let (link, log) = fake().build();
        {
            let mut state = link.begin().unwrap();
            state.lan_port = Some(("home".into(), 41234));
        }
        link.release().await;
        assert_eq!(count(&log, "close_lan_port home 41234"), 1);
        assert_eq!(count(&log, "deactivate"), 0);
        assert_eq!(count(&log, "activate"), 0);
        link.release().await;
        assert_eq!(count(&log, "close_lan_port"), 1);
    }

    #[test]
    fn join_settings_pin_known_band_and_channel() {
        for (freq, band, channel) in [
            (2412, "bg", 1),
            (2437, "bg", 6),
            (2472, "bg", 13),
            (5180, "a", 36),
            (5745, "a", 149),
        ] {
            let mut c = creds();
            c.frequency_mhz = freq;
            let s = client_settings("wlan0", &c, false).unwrap();
            let w = wire::dict(&s).remove("802-11-wireless").unwrap();
            assert_eq!(w["band"], Variant::from(band));
            assert_eq!(w["channel"], Variant::from(channel as u32));
        }
        for freq in [0, 2000, 2484, 5000, 5182, 5210, 7000] {
            let mut c = creds();
            c.frequency_mhz = freq;
            let s = client_settings("wlan0", &c, false).unwrap();
            let w = wire::dict(&s).remove("802-11-wireless").unwrap();
            assert!(!w.contains_key("band"), "{freq} must not pin a channel");
            assert!(!w.contains_key("channel"));
        }
    }

    #[tokio::test]
    async fn join_pins_the_ap_returns_ip_and_restores_previous() {
        let (link, log) = fake().build();
        let c = creds();
        assert_eq!(link.join(&c).await.unwrap(), Ipv4Addr::new(192, 168, 49, 7));
        let added = link.api.added.lock().unwrap().clone();
        assert_eq!(added.len(), 1);
        assert_eq!(added[0].0.as_deref(), Some("/ap/1"));
        assert_eq!(added[0].1.psk.0, c.password);
        assert!(matches!(added[0].1.kind, Kind::Client { hidden: false }));
        assert_no_secret(&link, &log, &c.password);

        link.release().await;
        assert_eq!(live(&link), 0);
        assert_eq!(count(&log, "activate /prev/home"), 1);
        let n = quiet_len(&log);
        link.release().await;
        assert_eq!(quiet_len(&log), n);
    }

    #[tokio::test]
    async fn join_waits_for_the_ap_to_show_up() {
        let mut b = fake();
        b.ap_from = 4;
        let (link, log) = b.build();
        link.join(&creds()).await.unwrap();
        assert_eq!(count(&log, "find_ap"), 4);
        assert_eq!(count(&log, "request_scan"), 1);
        assert_eq!(count(&log, "add_and_activate"), 1);
    }

    #[tokio::test]
    async fn join_retries_and_cleans_each_failed_attempt() {
        let (link, log) = fake()
            .fail(|op, n| op == "wait_activated" && n <= 2)
            .build();
        link.join(&creds()).await.unwrap();
        assert_eq!(count(&log, "add_and_activate"), 3);
        assert_eq!(count(&log, "delete"), 2);
        assert_eq!(live(&link), 1);
        // The third attempt is the first allowed to be hidden, but the AP is visible.
        let added = link.api.added.lock().unwrap().clone();
        assert!(
            added
                .iter()
                .all(|(ap, s)| ap.is_some() && matches!(s.kind, Kind::Client { hidden: false }))
        );
        link.release().await;
        assert_eq!(live(&link), 0);
    }

    #[tokio::test]
    async fn join_tries_hidden_when_the_ap_is_never_seen_then_gives_up() {
        let mut b = fake().fail(|op, _| op == "wait_activated");
        b.ap_from = 0;
        let (link, log) = b.build();
        let c = creds();
        let e = link.join(&c).await.unwrap_err();
        assert_eq!(e.to_string(), "boom");
        let added = link.api.added.lock().unwrap().clone();
        assert_eq!(added.len(), (JOIN_ATTEMPTS - HIDDEN_AFTER) as usize);
        assert!(
            added
                .iter()
                .all(|(ap, s)| ap.is_none() && matches!(s.kind, Kind::Client { hidden: true }))
        );
        assert_eq!(count(&log, "request_scan"), JOIN_ATTEMPTS as usize);
        assert_eq!(live(&link), 0);
        assert_eq!(count(&log, "activate /prev/home"), 1);
        assert!(!e.to_string().contains(&c.password));
        assert_no_secret(&link, &log, &c.password);
    }

    #[tokio::test]
    async fn join_never_seen_is_not_found_before_the_hidden_attempts() {
        let mut b = fake();
        b.ap_from = 0;
        b.budget = Duration::ZERO;
        let (link, log) = b.build();
        let e = link.join(&creds()).await.unwrap_err();
        assert_eq!(e.kind(), io::ErrorKind::NotFound);
        assert_eq!(count(&log, "request_scan"), 1); // budget spent after one attempt
        assert_eq!(count(&log, "add_and_activate"), 0);
        assert_eq!(count(&log, "activate /prev/home"), 0); // nothing was touched
    }

    #[tokio::test]
    async fn join_cleans_up_after_every_failure_point() {
        for op in [
            "wifi_device",
            "find_ap",
            "add_and_activate",
            "wait_activated",
            "ipv4",
        ] {
            let (link, log) = fake().fail(move |o, _| o == op).build();
            assert!(link.join(&creds()).await.is_err(), "{op}");
            assert_eq!(live(&link), 0, "{op}");
            let n = quiet_len(&log);
            link.release().await;
            assert_eq!(quiet_len(&log), n, "{op}");
            // Free again.
            assert!(link.api.live.lock().unwrap().is_empty());
        }
    }

    #[tokio::test]
    async fn join_without_ip_fails_and_cleans_up() {
        let (mut link, _) = fake().build();
        link.api.ip = None;
        assert!(link.join(&creds()).await.is_err());
        assert_eq!(live(&link), 0);
    }

    #[tokio::test]
    async fn join_rejects_bad_credentials_before_touching_anything() {
        let (link, log) = fake().build();
        let mut c = creds();
        c.ssid = "s".repeat(33);
        let e = link.join(&c).await.unwrap_err();
        assert_eq!(e.kind(), io::ErrorKind::InvalidInput);
        for touching in ["delete", "add_and_activate", "activate", "deactivate"] {
            assert_eq!(count(&log, touching), 0, "{touching}");
        }
        let mut c = creds();
        c.password = "short".into();
        assert_eq!(
            link.join(&c).await.unwrap_err().kind(),
            io::ErrorKind::InvalidInput
        );
    }

    #[tokio::test]
    async fn untouched_wifi_is_not_reactivated_unless_the_connection_changed() {
        let mut b = fake();
        b.ap_from = 0;
        b.budget = Duration::ZERO;
        let (link, log) = b.build();
        assert!(link.join(&creds()).await.is_err());
        assert_eq!(count(&log, "activate /prev/home"), 0);

        // The device's active connection is no longer the one remembered.
        let (mut link, log) = fake().build();
        link.api.previous = Some("/prev/home".into());
        let mut st = link.state.lock().await;
        st.dev = Some(link.api.wifi_device().await.unwrap());
        st.previous = Some("/prev/other".into());
        link.teardown(&mut st).await;
        drop(st);
        assert_eq!(count(&log, "activate /prev/other"), 1);
    }

    #[tokio::test]
    async fn release_sweeps_a_profile_whose_creation_was_interrupted() {
        let mut b = fake();
        b.stale = vec!["/leaked/1".into()];
        let (link, log) = b.build();
        link.release().await;
        assert_eq!(count(&log, "delete /leaked/1"), 1);
    }

    #[tokio::test]
    async fn an_unreadable_profile_list_is_not_fatal_for_release() {
        let (link, _) = fake().fail(|op, _| op == "stale_profiles").build();
        link.release().await;
    }

    #[tokio::test]
    async fn no_previous_connection_means_nothing_to_restore() {
        let mut b = fake();
        b.previous = None;
        let (link, log) = b.build();
        link.host(1, None).await.unwrap();
        link.release().await;
        assert_eq!(count(&log, "activate"), 0);
    }

    #[test]
    fn saved_settings_autoconnect_with_normal_routing_and_are_kept_on_disk() {
        let s = ConnSettings::saved(
            "wlan0",
            "Home",
            SavedSecurity::WpaPsk,
            Some("Passw0rdPassw0rd"),
        )
        .unwrap();
        let d = wire::dict(&s);
        assert_eq!(d["connection"]["id"], Variant::from("Home"));
        assert_eq!(d["connection"]["autoconnect"], Variant::from(true));
        assert_eq!(
            d["802-11-wireless"]["mode"],
            Variant::from("infrastructure")
        );
        let sec = "802-11-wireless-security";
        assert_eq!(d[sec]["key-mgmt"], Variant::from("wpa-psk"));
        assert_eq!(d[sec]["psk"], Variant::from("Passw0rdPassw0rd"));
        assert_eq!(d["ipv4"]["method"], Variant::from("auto"));
        assert!(!d["ipv4"].contains_key("never-default"));
        assert!(!d["ipv4"].contains_key("ignore-auto-dns"));
        assert_eq!(persist_mode(s.kind), "disk");
        assert_eq!(persist_mode(Kind::Client { hidden: false }), "volatile");
        assert_eq!(persist_mode(Kind::Ap(BAND_2GHZ)), "volatile");
        assert!(!format!("{s:?}").contains("Passw0rdPassw0rd"));
    }

    #[test]
    fn saved_wpa3_network_uses_sae() {
        let s = ConnSettings::saved(
            "wlan0",
            "Home",
            SavedSecurity::Sae,
            Some("Passw0rdPassw0rd"),
        )
        .unwrap();
        let d = wire::dict(&s);
        let sec = "802-11-wireless-security";
        assert_eq!(d[sec]["key-mgmt"], Variant::from("sae"));
        assert_eq!(d[sec]["psk"], Variant::from("Passw0rdPassw0rd"));
        assert_eq!(d["connection"]["autoconnect"], Variant::from(true));
        assert!(!format!("{s:?}").contains("Passw0rdPassw0rd"));
    }

    #[test]
    fn saved_open_network_has_no_security_section() {
        let s = ConnSettings::saved("wlan0", "Cafe", SavedSecurity::Open, None).unwrap();
        let d = wire::dict(&s);
        assert!(!d.contains_key("802-11-wireless-security"));
        assert_eq!(d["connection"]["autoconnect"], Variant::from(true));
        assert!(ConnSettings::saved("wlan0", "", SavedSecurity::Open, None).is_err());
        for (security, psk) in [
            (SavedSecurity::Open, None),
            (SavedSecurity::WpaPsk, Some("Passw0rdPassw0rd")),
            (SavedSecurity::Sae, Some("Passw0rdPassw0rd")),
        ] {
            let e = ConnSettings::saved("wlan0", "kuickshare-ap", security, psk).unwrap_err();
            assert_eq!(e.kind(), io::ErrorKind::InvalidInput);
            assert!(!e.to_string().contains("Passw0rd"));
        }
        // A 64-hex PSK does not fit the 8..=63 passphrase rule and is refused.
        assert!(
            ConnSettings::saved(
                "wlan0",
                "Home",
                SavedSecurity::WpaPsk,
                Some(&"a".repeat(64))
            )
            .is_err()
        );
        assert!(
            ConnSettings::saved("wlan0", "Home", SavedSecurity::WpaPsk, Some("short")).is_err()
        );
        // A key without a security type, or an open network with one, is refused too.
        assert!(ConnSettings::saved("wlan0", "Home", SavedSecurity::WpaPsk, None).is_err());
        assert!(ConnSettings::saved("wlan0", "Home", SavedSecurity::Sae, None).is_err());
        assert!(
            ConnSettings::saved(
                "wlan0",
                "Home",
                SavedSecurity::Open,
                Some("Passw0rdPassw0rd")
            )
            .is_err()
        );
    }

    #[tokio::test]
    async fn join_saved_keeps_the_profile_and_frees_the_link() {
        let (link, log) = fake().build();
        link.join_saved("Home", SavedSecurity::WpaPsk, Some("Passw0rdPassw0rd"))
            .await
            .unwrap();
        assert_eq!(count(&log, "add_and_activate"), 1);
        assert_eq!(count(&log, "delete"), 0);
        assert_eq!(count(&log, "deactivate"), 0);
        assert_eq!(count(&log, "activate /prev"), 0);
        assert_eq!(count(&log, "request_scan"), 0);
        assert_eq!(live(&link), 1);
        assert_no_secret(&link, &log, "Passw0rdPassw0rd");
        // The link is free again.
        link.join_saved("Cafe", SavedSecurity::Open, None)
            .await
            .unwrap();
        assert_eq!(live(&link), 2);
    }

    #[tokio::test]
    async fn join_saved_failure_removes_the_profile_restores_the_previous_one_and_hides_the_key() {
        let (link, log) = fake().fail(|op, _| op == "wait_activated").build();
        let e = link
            .join_saved("Home", SavedSecurity::WpaPsk, Some("Passw0rdPassw0rd"))
            .await
            .unwrap_err();
        assert!(!e.to_string().contains("Passw0rdPassw0rd"));
        assert_eq!(live(&link), 0);
        assert_eq!(count(&log, "activate /prev/home"), 1);
        assert_no_secret(&link, &log, "Passw0rdPassw0rd");
        // The link is free again.
        assert!(link.begin().is_ok());
    }

    #[tokio::test]
    async fn join_saved_is_refused_while_an_upgrade_holds_the_link() {
        let (link, log) = fake().build();
        let st = link.begin().unwrap();
        let e = link
            .join_saved("Home", SavedSecurity::WpaPsk, Some("Passw0rdPassw0rd"))
            .await;
        assert_eq!(e.unwrap_err().kind(), io::ErrorKind::WouldBlock);
        drop(st);
        assert_eq!(count(&log, "add_and_activate"), 0);
    }

    #[tokio::test]
    async fn join_saved_rejects_a_bad_key_before_touching_anything() {
        let (link, log) = fake().build();
        let e = link
            .join_saved("Home", SavedSecurity::WpaPsk, Some("short"))
            .await
            .unwrap_err();
        assert_eq!(e.kind(), io::ErrorKind::InvalidInput);
        assert_eq!(count(&log, "add_and_activate"), 0);
        assert_eq!(count(&log, "activate /prev"), 0);
    }

    #[test]
    fn a_zone_is_trusted_unless_it_is_a_refused_one() {
        for zone in ["public", "external", "dmz", "block", "drop"] {
            assert!(!zone_trusted(zone), "{zone}");
        }
        for zone in ["home", "work", "internal", "trusted", "FedoraWorkstation"] {
            assert!(zone_trusted(zone), "{zone}");
        }
    }

    fn view(target: &str, ports: &[(&str, &str)]) -> ZoneView {
        ZoneView {
            target: target.into(),
            ports: ports
                .iter()
                .map(|(port, protocol)| ((*port).into(), (*protocol).into()))
                .collect(),
        }
    }

    #[test]
    fn a_zone_lets_a_port_in_by_its_target_or_a_tcp_port_or_range() {
        assert!(lets_in(&view("ACCEPT", &[]), 4000));
        for target in ["default", "REJECT", "DROP", ""] {
            assert!(!lets_in(&view(target, &[]), 4000), "{target}");
        }
        let range = view("default", &[("1025-65535", "tcp")]);
        assert!(lets_in(&range, 1025));
        assert!(lets_in(&range, 65535));
        assert!(!lets_in(&range, 1024));
        let single = view("default", &[("4000", "tcp")]);
        assert!(lets_in(&single, 4000));
        assert!(!lets_in(&single, 4001));
        assert!(!lets_in(&view("default", &[("4000", "udp")]), 4000));
        assert!(!lets_in(&view("default", &[("1025-65535", "udp")]), 4000));
        for odd in ["", "x", "4000-", "-4000", "5000-4000", "70000"] {
            assert!(!lets_in(&view("default", &[(odd, "tcp")]), 4000), "{odd}");
        }
    }

    #[test]
    fn the_zone_settings_may_leave_out_empty_entries_but_not_hold_wrong_types() {
        let text = |v: &str| zbus::OwnedVariant::try_from(Variant::from(v.to_owned())).unwrap();
        let settings = HashMap::from([("target".to_owned(), text("ACCEPT"))]);
        assert_eq!(zone_view_from(settings).unwrap(), view("ACCEPT", &[]));
        assert_eq!(zone_view_from(HashMap::new()).unwrap(), ZoneView::default());
        let wrong = HashMap::from([("target".to_owned(), zbus::OwnedVariant::from(5u32))]);
        assert!(zone_view_from(wrong).is_err());
    }

    #[test]
    fn a_profile_is_read_from_its_settings() {
        fn settings(entries: &[(&str, &str, &str)]) -> SettingsDict {
            let mut dict = SettingsDict::new();
            for (section, key, value) in entries {
                let value = Variant::from((*value).to_owned());
                dict.entry((*section).to_owned()).or_default().insert(
                    (*key).to_owned(),
                    zbus::OwnedVariant::try_from(value).unwrap(),
                );
            }
            dict
        }
        fn wifi(extra: &[(&'static str, &'static str, &'static str)]) -> SettingsDict {
            let mut entries = vec![
                ("connection", "id", "Home"),
                ("connection", "uuid", "uuid-home"),
                ("connection", "type", "802-11-wireless"),
            ];
            entries.extend_from_slice(extra);
            settings(&entries)
        }
        let wpa = wifi(&[("802-11-wireless-security", "key-mgmt", "wpa-psk")]);
        assert_eq!(lan_network("/prev/home".into(), &wpa, 0), home_wifi());
        let station = wifi(&[
            ("connection", "zone", "public"),
            ("802-11-wireless", "mode", "infrastructure"),
            ("802-11-wireless-security", "key-mgmt", "sae"),
        ]);
        let network = lan_network("/s/1".into(), &station, 0);
        assert_eq!(
            (network.kind, network.zone.as_str()),
            (NetworkKind::Wifi, "public")
        );
        // An open network, with or without OWE, has no password to keep strangers out, and WEP's, static or dynamic, is broken.
        for key_mgmt in [None, Some("owe"), Some("none"), Some("ieee8021x")] {
            let open = match key_mgmt {
                Some(k) => wifi(&[("802-11-wireless-security", "key-mgmt", k)]),
                None => wifi(&[]),
            };
            assert!(
                !lan_network("/s/1".into(), &open, 0).secured,
                "{key_mgmt:?}"
            );
        }
        for key_mgmt in ["wpa-psk", "sae", "wpa-eap", "wpa-eap-suite-b-192"] {
            let secured = wifi(&[("802-11-wireless-security", "key-mgmt", key_mgmt)]);
            assert!(
                lan_network("/s/1".into(), &secured, 0).secured,
                "{key_mgmt}"
            );
        }
        let hosted = wifi(&[
            ("802-11-wireless", "mode", "ap"),
            ("802-11-wireless-security", "key-mgmt", "wpa-psk"),
        ]);
        assert_eq!(
            lan_network("/s/1".into(), &hosted, 0).kind,
            NetworkKind::Other
        );
        let wired = settings(&[("connection", "type", "802-3-ethernet")]);
        let network = lan_network("/s/1".into(), &wired, 0);
        assert_eq!(
            (network.kind, network.secured),
            (NetworkKind::Ethernet, true)
        );
        // Volatile, external, both, or with the other flags too.
        for flags in [0x4, 0x8, 0xc, 0xf] {
            assert!(!lan_network("/s/1".into(), &wpa, flags).saved, "{flags:#x}");
        }
        // Unsaved or generated by NetworkManager: saving its zone saves it.
        for flags in [0x1, 0x2, 0x3] {
            assert!(lan_network("/s/1".into(), &wpa, flags).saved, "{flags:#x}");
        }
    }

    #[test]
    fn a_refusal_of_networkmanagers_settings_is_told_apart() {
        let call = zbus::Message::method_call("/org/freedesktop/NetworkManager", "Update2")
            .build(&())
            .unwrap();
        let named = |name: &str| {
            zbus::Error::MethodError(
                zbus::names::OwnedErrorName::try_from(name).unwrap(),
                Some("Insufficient privileges".into()),
                call.clone(),
            )
        };
        let denied = [
            named("org.freedesktop.NetworkManager.Settings.PermissionDenied"),
            named("org.freedesktop.NetworkManager.PermissionDenied"),
            zbus::Error::FDO(Box::new(zbus::fdo::Error::AccessDenied("x".into()))),
        ];
        for e in denied {
            assert_eq!(profile_err(e).kind(), io::ErrorKind::PermissionDenied);
        }
        let failed = named("org.freedesktop.NetworkManager.Settings.Connection.InvalidProperty");
        assert_eq!(profile_err(failed).kind(), io::ErrorKind::Other);
    }

    #[test]
    fn receive_states_and_the_new_block_reason_have_stable_codes() {
        for (state, code) in [
            (ReceiveState::NoNetwork, "none"),
            (ReceiveState::Open, "open"),
            (ReceiveState::PortClosed, "port_closed"),
            (ReceiveState::Undecided, "undecided"),
            (ReceiveState::Untrusted, "untrusted"),
            (ReceiveState::NoFirewalld, "no_firewalld"),
            (ReceiveState::Unknown, "unknown"),
        ] {
            assert_eq!(state.code(), code);
        }
        assert_eq!(BlockReason::WifiInUse.code(), "wifi_in_use");
    }

    #[tokio::test]
    async fn the_receive_state_follows_the_zone_and_its_ports() {
        let mut b = on_lan(Some("home"));
        b.zone_view = view("default", &[("4000", "tcp")]);
        let (link, _) = b.build();
        assert_eq!(
            link.lan_receive(4000).await,
            LanReceive {
                state: ReceiveState::Open,
                network: "Home".into(),
                uuid: "uuid-home".into(),
                zone: "home".into(),
                port: 4000,
                wired: false,
            }
        );

        let (link, _) = on_lan(Some("home")).build();
        assert_eq!(link.lan_receive(4000).await.state, ReceiveState::PortClosed);

        // A refused zone: undecided while the profile names no zone, untrusted once it names one.
        let (link, log) = on_lan(Some("public")).build();
        let status = link.lan_receive(4000).await;
        assert_eq!(
            (status.state, status.zone.as_str()),
            (ReceiveState::Undecided, "public")
        );
        assert_eq!(count(&log, "zone_view"), 0);
        let mut b = on_lan(Some("public"));
        b.network.as_mut().unwrap().zone = "public".into();
        let (link, _) = b.build();
        assert_eq!(link.lan_receive(4000).await.state, ReceiveState::Untrusted);

        let (link, log) = on_lan(None).build();
        let status = link.lan_receive(4000).await;
        assert_eq!(
            (status.state, status.network.as_str()),
            (ReceiveState::NoFirewalld, "Home")
        );
        assert_eq!(count(&log, "lan_zone"), 0);

        let mut b = on_lan(Some("home"));
        b.network.as_mut().unwrap().kind = NetworkKind::Ethernet;
        let (link, _) = b.build();
        assert!(link.lan_receive(4000).await.wired);
    }

    #[tokio::test]
    async fn a_zone_polkit_would_ask_for_or_a_failed_read_is_unknown() {
        let mut b = on_lan(Some("home"));
        b.unasked = vec![FirewallAccess::Zones];
        let (link, log) = b.build();
        let status = link.lan_receive(4000).await;
        assert_eq!(
            (status.state, status.network.as_str()),
            (ReceiveState::Unknown, "Home")
        );
        for firewalld in ["lan_zone", "zone_view", "default_zone"] {
            assert_eq!(count(&log, firewalld), 0, "{firewalld}");
        }
        for op in ["network_of", "firewall_allows", "lan_zone", "zone_view"] {
            let (link, _) = on_lan(Some("home")).fail(move |o, _| o == op).build();
            assert_eq!(
                link.lan_receive(4000).await.state,
                ReceiveState::Unknown,
                "{op}"
            );
        }
    }

    #[tokio::test]
    async fn only_a_network_of_the_users_has_a_receive_state() {
        let mut b = on_lan(Some("public"));
        b.lan_devices = vec![];
        let (link, _) = b.build();
        assert_eq!(
            link.lan_receive(4000).await,
            LanReceive {
                port: 4000,
                ..LanReceive::default()
            }
        );
        let (link, _) = fake().build();
        assert_eq!(link.lan_receive(4000).await.state, ReceiveState::NoNetwork);
        for network in [
            LanNetwork {
                id: "kuickshare-join".into(),
                ..home_wifi()
            },
            LanNetwork {
                kind: NetworkKind::Other,
                ..home_wifi()
            },
        ] {
            let mut b = on_lan(Some("public"));
            b.network = Some(network);
            let (link, log) = b.build();
            let status = link.lan_receive(4000).await;
            assert_eq!(
                (status.state, status.network.as_str()),
                (ReceiveState::NoNetwork, "")
            );
            assert_eq!(count(&log, "firewall_allows"), 0);
        }
    }

    #[tokio::test]
    async fn the_network_name_is_plain_text() {
        let mut b = on_lan(Some("public"));
        b.network.as_mut().unwrap().id = "Ho\u{7}me<b>\u{202E}".into();
        let (link, _) = b.build();
        assert_eq!(link.lan_receive(4000).await.network, "Homeb");
    }

    /// `network_to_trust` on a link whose LAN carries `network`, and its call log.
    async fn check_trust(
        network: LanNetwork,
        default_zone: &str,
        uuid: &str,
        trusted: bool,
    ) -> (Result<LanNetwork, TrustRefusal>, Vec<String>) {
        let mut b = on_lan(Some("public"));
        b.network = Some(network);
        b.default_zone = default_zone.into();
        let (link, log) = b.build();
        let verdict = link.network_to_trust(uuid, trusted).await.unwrap();
        (verdict, calls(&log))
    }

    #[tokio::test]
    async fn trust_is_checked_against_the_current_network_before_anything_is_written() {
        for trusted in [true, false] {
            let (verdict, _) = check_trust(home_wifi(), "public", "uuid-home", trusted).await;
            assert_eq!(verdict, Ok(home_wifi()), "{trusted}");
            let wired = LanNetwork {
                kind: NetworkKind::Ethernet,
                ..home_wifi()
            };
            let (verdict, _) = check_trust(wired.clone(), "public", "uuid-home", trusted).await;
            assert_eq!(verdict, Ok(wired), "{trusted}");
        }
        let open = LanNetwork {
            secured: false,
            ..home_wifi()
        };
        let volatile = LanNetwork {
            saved: false,
            ..home_wifi()
        };
        let ours = LanNetwork {
            id: "kuickshare-join".into(),
            ..home_wifi()
        };
        let hosted = LanNetwork {
            kind: NetworkKind::Other,
            ..home_wifi()
        };
        for (network, uuid, trusted, refusal) in [
            (home_wifi(), "uuid-other", true, TrustRefusal::Changed),
            (home_wifi(), "uuid-other", false, TrustRefusal::Changed),
            (hosted, "uuid-home", true, TrustRefusal::Changed),
            (open.clone(), "uuid-home", true, TrustRefusal::NoPassword),
            (volatile.clone(), "uuid-home", true, TrustRefusal::NotSaved),
            (volatile, "uuid-home", false, TrustRefusal::NotSaved),
            (ours, "uuid-home", true, TrustRefusal::NotSaved),
        ] {
            let (verdict, calls) = check_trust(network, "public", uuid, trusted).await;
            assert_eq!(verdict, Err(refusal), "{refusal:?}");
            // Refused on what NetworkManager said: firewalld is not even asked.
            assert!(
                calls
                    .iter()
                    .all(|c| c.starts_with("lan_candidates") || c.starts_with("network_of")),
                "{refusal:?}: {calls:?}"
            );
        }
        // Keeping an open network public is fine.
        let (verdict, _) = check_trust(open.clone(), "public", "uuid-home", false).await;
        assert_eq!(verdict, Ok(open));
        // No LAN at all: the network the request names is gone.
        let mut b = fake();
        b.lan_devices = vec![];
        let (link, _) = b.build();
        assert_eq!(
            link.network_to_trust("uuid-home", true).await.unwrap(),
            Err(TrustRefusal::Changed)
        );
    }

    #[tokio::test]
    async fn trust_is_refused_when_home_is_the_default_zone() {
        let (verdict, _) = check_trust(home_wifi(), "home", "uuid-home", true).await;
        assert_eq!(verdict, Err(TrustRefusal::HomeIsDefault));
        // Keeping the network public opens nothing, so the default zone does not matter.
        let (verdict, _) = check_trust(home_wifi(), "home", "uuid-home", false).await;
        assert_eq!(verdict, Ok(home_wifi()));
    }

    #[tokio::test]
    async fn trust_writes_home_and_keep_public_writes_public() {
        let (link, log) = fake().build();
        link.set_network_trust(&home_wifi(), true).await.unwrap();
        link.set_network_trust(&home_wifi(), false).await.unwrap();
        assert_eq!(
            calls(&log),
            [
                "set_profile_zone /prev/home home",
                "set_profile_zone /prev/home public"
            ]
        );
    }

    fn has(set: &StdMutex<BTreeSet<(String, u16)>>, zone: &str, port: u16) -> bool {
        set.lock().unwrap().contains(&(zone.to_owned(), port))
    }

    #[tokio::test]
    async fn a_receive_port_is_saved_first_then_opened_at_once_and_closed_in_both() {
        let (link, log) = fake().build();
        assert_eq!(
            link.open_receive_port(HOME_ZONE, 4000).await.unwrap(),
            PortRule::Ours
        );
        assert!(position(&log, "default_zone") < position(&log, "add_receive_port Permanent"));
        assert!(
            position(&log, "add_receive_port Permanent home 4000")
                < position(&log, "add_receive_port Runtime home 4000")
        );
        assert!(has(&link.api.permanent, "home", 4000));
        assert!(has(&link.api.runtime, "home", 4000));

        link.close_receive_port(HOME_ZONE, 4000).await.unwrap();
        assert!(!has(&link.api.permanent, "home", 4000));
        assert!(!has(&link.api.runtime, "home", 4000));
        // Gone already (as after a crash half-way): still done.
        link.close_receive_port(HOME_ZONE, 4000).await.unwrap();
    }

    #[tokio::test]
    async fn a_port_the_saved_zone_already_lets_in_is_not_ours() {
        let (link, log) = fake().build();
        link.api
            .permanent
            .lock()
            .unwrap()
            .insert(("home".into(), 4000));
        assert_eq!(
            link.open_receive_port(HOME_ZONE, 4000).await.unwrap(),
            PortRule::AlreadyThere
        );
        // The saved rule may not be applied yet: the runtime is asked all the same.
        assert!(has(&link.api.runtime, "home", 4000));
        assert_eq!(count(&log, "remove_receive_port"), 0);
        // Open at runtime too: nothing to add, still not ours.
        assert_eq!(
            link.open_receive_port(HOME_ZONE, 4000).await.unwrap(),
            PortRule::AlreadyThere
        );
    }

    #[tokio::test]
    async fn a_failed_runtime_add_takes_back_only_a_saved_rule_of_ours() {
        let runtime_fails = || fake().fail(|op, n| op == "add_receive_port" && n == 2);
        let (link, log) = runtime_fails().build();
        let failed = link.open_receive_port(HOME_ZONE, 4000).await.unwrap_err();
        assert!(!failed.saved_left);
        assert!(!has(&link.api.permanent, "home", 4000));
        assert!(
            position(&log, "add_receive_port Runtime")
                < position(&log, "remove_receive_port Permanent home 4000")
        );

        let (link, log) = runtime_fails().build();
        link.api
            .permanent
            .lock()
            .unwrap()
            .insert(("home".into(), 4000));
        let failed = link.open_receive_port(HOME_ZONE, 4000).await.unwrap_err();
        assert!(!failed.saved_left);
        assert!(has(&link.api.permanent, "home", 4000));
        assert_eq!(count(&log, "remove_receive_port"), 0);
    }

    #[tokio::test]
    async fn a_saved_rule_that_cannot_be_taken_back_is_reported_as_left() {
        let (link, _) = fake()
            .fail(|op, n| (op == "add_receive_port" && n == 2) || op == "remove_receive_port")
            .build();
        let failed = link.open_receive_port(HOME_ZONE, 4000).await.unwrap_err();
        assert!(failed.saved_left);
        // The runtime add's error, not the undo's.
        assert_eq!(failed.error.to_string(), "boom");
        assert!(has(&link.api.permanent, "home", 4000));
    }

    #[tokio::test]
    async fn no_receive_port_is_opened_in_a_refused_zone_or_the_default_zone() {
        let (link, log) = fake().build();
        for zone in ["public", "drop"] {
            let e = link.open_receive_port(zone, 4000).await.unwrap_err();
            assert_eq!(e.error.kind(), io::ErrorKind::InvalidInput, "{zone}");
        }
        assert_eq!(count(&log, "add_receive_port"), 0);

        let mut b = fake();
        b.default_zone = "home".into();
        let (link, log) = b.build();
        let e = link.open_receive_port(HOME_ZONE, 4000).await.unwrap_err();
        assert_eq!(e.error.kind(), io::ErrorKind::InvalidInput);
        assert_eq!(count(&log, "add_receive_port"), 0);
    }

    #[tokio::test]
    async fn closing_a_receive_port_tries_both_layers_and_reports_a_failure() {
        let (link, log) = fake()
            .fail(|op, n| op == "remove_receive_port" && n == 1)
            .build();
        for set in [&link.api.permanent, &link.api.runtime] {
            set.lock().unwrap().insert(("home".into(), 4000));
        }
        assert!(link.close_receive_port(HOME_ZONE, 4000).await.is_err());
        assert_eq!(count(&log, "remove_receive_port"), 2);
        // The saved rule is still there for the next try; the runtime one is gone.
        assert!(has(&link.api.permanent, "home", 4000));
        assert!(!has(&link.api.runtime, "home", 4000));
    }

    #[tokio::test]
    async fn a_wifi_network_in_a_trusted_zone_is_never_replaced() {
        for zone in ["home", "FedoraWorkstation"] {
            let (link, log) = on_lan(Some(zone)).build();
            let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel();
            let link = link.with_test_notices(tx);
            let e = link.host(4000, None).await.unwrap_err();
            assert_eq!(e.kind(), io::ErrorKind::ResourceBusy, "{zone}");
            // A choice, not a hotspot that failed: no evidence for the report.
            assert_eq!(
                drain(&mut rx),
                [LinkNotice::WifiUpgradeBlocked(BlockReason::WifiInUse)]
            );
            let e = link.join(&creds()).await.unwrap_err();
            assert_eq!(e.kind(), io::ErrorKind::ResourceBusy, "{zone}");
            assert_eq!(
                drain(&mut rx),
                [LinkNotice::WifiUpgradeBlocked(BlockReason::WifiInUse)]
            );
            for touching in [
                "open_port",
                "stale_profiles",
                "current_profile",
                "request_scan",
                "add_and_activate",
                "activate",
                "deactivate",
                "delete",
            ] {
                assert_eq!(count(&log, touching), 0, "{zone}: {touching}");
            }
            assert!(link.begin().is_ok(), "{zone}: the link must be free");
        }
    }

    #[tokio::test]
    async fn a_wifi_network_in_a_refused_zone_is_replaced_and_restored() {
        let (link, log) = on_lan(Some("public")).build();
        link.host(4000, None).await.unwrap();
        link.release().await;
        assert_eq!(count(&log, "add_and_activate"), 1);
        assert_eq!(count(&log, "activate /prev/home"), 1);

        let (link, log) = on_lan(Some("public")).build();
        link.join(&creds()).await.unwrap();
        link.release().await;
        assert_eq!(count(&log, "add_and_activate"), 1);
        assert_eq!(count(&log, "activate /prev/home"), 1);
    }

    #[tokio::test]
    async fn the_wifi_is_taken_over_as_before_when_its_network_cannot_be_judged() {
        let mut idle = on_lan(Some("home"));
        idle.network = None;
        let mut asking = on_lan(Some("home"));
        asking.unasked = vec![];
        let mut ours = on_lan(Some("home"));
        ours.network.as_mut().unwrap().id = "kuickshare-join".into();
        let mut hosted = on_lan(Some("home"));
        hosted.network.as_mut().unwrap().kind = NetworkKind::Other;
        for (case, b) in [
            ("an idle radio", idle),
            ("no firewalld", on_lan(None)),
            ("a polkit prompt", asking),
            (
                "an unreadable profile",
                on_lan(Some("home")).fail(|op, _| op == "network_of"),
            ),
            (
                "an unreadable zone",
                on_lan(Some("home")).fail(|op, _| op == "lan_zone"),
            ),
            ("a KuickShare profile", ours),
            ("a network this computer hosts", hosted),
        ] {
            let (link, log) = b.build();
            let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel();
            let link = link.with_test_notices(tx);
            link.host(4000, None)
                .await
                .unwrap_or_else(|e| panic!("{case}: {e}"));
            assert_eq!(count(&log, "add_and_activate"), 1, "{case}");
            assert!(next_notice(&mut rx).is_none(), "{case}");
            link.release().await;
            link.join(&creds())
                .await
                .unwrap_or_else(|e| panic!("{case}: {e}"));
        }
    }

    #[tokio::test(start_paused = true)]
    async fn a_guard_read_that_does_not_answer_lets_the_upgrade_go_on_as_before() {
        for op in ["network_of", "firewall_allows", "lan_zone"] {
            let mut b = on_lan(Some("home"));
            b.hang = Some(op);
            let (link, log) = b.build();
            let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel();
            let link = link.with_test_notices(tx);
            let started = tokio::time::Instant::now();
            link.host(4000, None)
                .await
                .unwrap_or_else(|e| panic!("{op}: {e}"));
            let waited = started.elapsed();
            assert!(
                (STATION_CHECK_TIMEOUT..2 * STATION_CHECK_TIMEOUT).contains(&waited),
                "{op}: {waited:?}"
            );
            assert_eq!(count(&log, "add_and_activate"), 1, "{op}");
            assert!(next_notice(&mut rx).is_none(), "{op}");
            link.release().await;
            link.join(&creds())
                .await
                .unwrap_or_else(|e| panic!("{op}: {e}"));
            assert_eq!(count(&log, "add_and_activate"), 2, "{op}");
            link.release().await;
        }
    }

    #[tokio::test]
    async fn the_guard_needs_only_the_zones_and_the_receive_state_their_settings_too() {
        let mut b = on_lan(Some("home"));
        b.unasked = vec![FirewallAccess::Zones];
        let (link, log) = b.build();
        let e = link.host(4000, None).await.unwrap_err();
        assert_eq!(e.kind(), io::ErrorKind::ResourceBusy);
        assert_eq!(
            calls(&log).last().map(String::as_str),
            Some("lan_zone wlan0")
        );
        assert_eq!(count(&log, "firewall_allows Zones"), 1);
        assert_eq!(link.lan_receive(4000).await.state, ReceiveState::Unknown);
        assert_eq!(count(&log, "firewall_allows ZoneSettings"), 1);
    }

    #[tokio::test]
    async fn an_upgrade_holds_the_link_from_its_start_until_its_release() {
        let (link, _) = fake().build();
        assert!(!link.upgrade_active());
        link.host(4000, None).await.unwrap();
        assert!(link.upgrade_active());
        link.release().await;
        assert!(!link.upgrade_active());
        let held = link.state.lock().await;
        assert!(link.upgrade_active(), "being set up or taken down");
        drop(held);
    }

    #[test]
    fn every_watched_signal_has_a_valid_rule() {
        let rules = network_rules();
        for (rule, watched) in &rules {
            assert!(rule.is_ok(), "{watched:?}: {rule:?}");
        }
        let firewall = rules
            .iter()
            .filter(|(_, watched)| *watched == Watched::Firewall)
            .count();
        // NameOwnerChanged, Reloaded, DefaultZoneChanged, InterfaceAdded, InterfaceRemoved, ZoneOfInterfaceChanged, PortAdded, PortRemoved.
        assert_eq!((rules.len(), firewall), (10, 8));
    }

    /// Run by hand: `cargo test -p kuickshare-core real_networkmanager -- --ignored`. The Wi-Fi
    /// connection drops while the hotspot is up and is restored by `release`.
    #[tokio::test]
    #[ignore = "needs NetworkManager and a Wi-Fi card that can run an access point"]
    async fn real_networkmanager_hosts_and_releases() {
        let link = NmLink::new();
        let creds = link.host(40000, None).await.expect("hotspot");
        assert!(!creds.ssid.is_empty() && creds.password.len() >= 8);
        link.release().await;
    }
}
