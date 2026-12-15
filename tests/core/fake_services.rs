//! Fake system-bus services for the Wi-Fi requirements tests: BlueZ, NetworkManager, firewalld
//! and polkit, served by zbus on a private dbus-daemon that stands in for the system bus.
//!
//! Every method call that reaches a fake is logged as `<service>:<member>` (see [`Service`]), so
//! a test can assert that the daemon only used the read-only calls of the contract. Methods that
//! would change the machine (AddAndActivateConnection*, ActivateConnection, RequestScan,
//! StartDiscovery, Set on Powered/WirelessEnabled, ...) exist on the fakes only to be
//! logged: they answer with an error and change nothing. The writes of `TrustNetwork` (firewalld's
//! addPort and removePort, saved and at runtime, and a profile's Update2) do change the fakes, as
//! [`FakeSystem::snapshot`] shows, and are logged with their arguments. As on a real system, a
//! zone written by Update2 reaches firewalld only afterwards, when the test calls
//! [`FakeSystem::apply_profile_zones`]. Property reads go through
//! zbus's own `org.freedesktop.DBus.Properties` and are not logged (they are allowed anyway);
//! property writes have a logging setter.
//!
//! A method listed in [`Config::hang`] (for example `"nm:GetDevices"`) never replies, to test the
//! timeouts. Each service has its own connection, so a hanging method stalls that service only.

#![allow(dead_code)]

use std::{
    collections::HashMap,
    fs,
    path::PathBuf,
    process::{Child, Command, Stdio},
    sync::{Arc, Mutex},
    time::Duration,
};

use zbus::{
    Connection, ObjectPath, OwnedObjectPath, OwnedVariant, Variant, connection::Builder, fdo,
    interface,
};

pub const BLUEZ_NAME: &str = "org.bluez";
pub const NM_NAME: &str = "org.freedesktop.NetworkManager";
pub const FIREWALLD_NAME: &str = "org.fedoraproject.FirewallD1";
pub const POLKIT_NAME: &str = "org.freedesktop.PolicyKit1";

/// The fake services, in the order the log prefixes name them.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum Service {
    Bluez,
    NetworkManager,
    Firewalld,
    Polkit,
}

impl Service {
    fn bus_name(self) -> &'static str {
        match self {
            Service::Bluez => BLUEZ_NAME,
            Service::NetworkManager => NM_NAME,
            Service::Firewalld => FIREWALLD_NAME,
            Service::Polkit => POLKIT_NAME,
        }
    }
}

#[derive(Clone, Debug)]
pub struct AdapterCfg {
    pub name: String,
    pub powered: bool,
    /// `on`, `off`, `off-blocked`, ...
    pub power_state: String,
    /// `central` and/or `peripheral`.
    pub roles: Vec<String>,
    /// Serves `org.bluez.LEAdvertisingManager1`.
    pub advertising_manager: bool,
    /// Serves `org.bluez.GattManager1`.
    pub gatt_manager: bool,
}

#[derive(Clone, Debug)]
pub struct BluezCfg {
    pub adapters: Vec<AdapterCfg>,
}

#[derive(Clone, Debug)]
pub struct DeviceCfg {
    /// 2 is Wi-Fi.
    pub device_type: u32,
    pub interface: String,
    pub managed: bool,
    /// NM_DEVICE_STATE_*: 20 unavailable, 30 disconnected.
    pub state: u32,
    pub firmware_missing: bool,
    pub plugin_missing: bool,
    /// NM_WIFI_DEVICE_CAP_* bit set; 0 means "not reported".
    pub wireless_caps: u32,
    /// The network the device is on (with `state` 100); `None`: no active connection.
    pub lan: Option<LanCfg>,
}

/// An active connection and its saved profile: a WPA2 network on a Wi-Fi device, else a wired one.
#[derive(Clone, Debug)]
pub struct LanCfg {
    pub address: String,
    pub prefix: u32,
    pub id: String,
    pub uuid: String,
    /// `connection.zone`, which `Update2` writes; empty: the firewall's default zone applies.
    pub zone: String,
    /// NMSettingsConnectionFlags.
    pub flags: u32,
}

#[derive(Clone, Debug)]
pub struct NmCfg {
    pub networking_enabled: bool,
    pub wireless_enabled: bool,
    pub wireless_hardware_enabled: bool,
    pub version: String,
    /// GetPermissions: permission key -> `yes`, `auth` or `no`.
    pub permissions: Vec<(String, String)>,
    pub devices: Vec<DeviceCfg>,
}

#[derive(Clone, Debug)]
pub struct FirewalldCfg {
    pub default_zone: String,
    pub zones: Vec<String>,
    /// Ports open at runtime and in the saved configuration, as (zone, port, protocol).
    pub ports: Vec<(String, String, String)>,
    pub saved_ports: Vec<(String, String, String)>,
    /// The zones NetworkManager put interfaces in, as (interface, zone); an interface not listed, or listed with no zone, is in the default zone.
    pub interfaces: Vec<(String, String)>,
}

/// What is on the fake system bus. `None` means the service is absent (its name is not owned).
#[derive(Clone, Debug, Default)]
pub struct Config {
    pub bluez: Option<BluezCfg>,
    pub nm: Option<NmCfg>,
    pub firewalld: Option<FirewalldCfg>,
    /// polkit's Authority, answering every CheckAuthorization with "authorized" but for `polkit_challenge`.
    pub polkit: bool,
    /// Actions polkit would ask the user about: "not authorized, challenge".
    pub polkit_challenge: Vec<String>,
    /// Log keys (`nm:GetDevices`) of the methods that never reply.
    pub hang: Vec<String>,
}

/// Wi-Fi capability bits (NM_WIFI_DEVICE_CAP_*).
pub const CAP_CIPHER_CCMP: u32 = 0x8;
pub const CAP_RSN: u32 = 0x20;
pub const CAP_AP: u32 = 0x40;
pub const CAP_FREQ_5GHZ: u32 = 0x200;

pub const PERM_NETWORK_CONTROL: &str = "org.freedesktop.NetworkManager.network-control";
pub const PERM_SETTINGS_MODIFY: &str = "org.freedesktop.NetworkManager.settings.modify.system";
pub const PERM_WIFI_SHARE_PROTECTED: &str = "org.freedesktop.NetworkManager.wifi.share.protected";

impl Config {
    /// A machine where everything the contract checks is in order.
    pub fn healthy() -> Self {
        Self {
            bluez: Some(BluezCfg {
                adapters: vec![AdapterCfg {
                    name: "hci0".into(),
                    powered: true,
                    power_state: "on".into(),
                    roles: vec!["central".into(), "peripheral".into()],
                    advertising_manager: true,
                    gatt_manager: true,
                }],
            }),
            nm: Some(NmCfg {
                networking_enabled: true,
                wireless_enabled: true,
                wireless_hardware_enabled: true,
                version: "1.46.0".into(),
                permissions: vec![
                    (PERM_NETWORK_CONTROL.into(), "yes".into()),
                    (PERM_SETTINGS_MODIFY.into(), "yes".into()),
                    (PERM_WIFI_SHARE_PROTECTED.into(), "yes".into()),
                ],
                devices: vec![DeviceCfg {
                    device_type: 2,
                    interface: "wlan0".into(),
                    managed: true,
                    state: 30,
                    firmware_missing: false,
                    plugin_missing: false,
                    wireless_caps: CAP_CIPHER_CCMP | CAP_RSN | CAP_AP | CAP_FREQ_5GHZ,
                    lan: None,
                }],
            }),
            firewalld: Some(FirewalldCfg {
                default_zone: "public".into(),
                zones: vec!["public".into(), "nm-shared".into()],
                ports: Vec::new(),
                saved_ports: Vec::new(),
                interfaces: Vec::new(),
            }),
            polkit: true,
            polkit_challenge: Vec::new(),
            hang: Vec::new(),
        }
    }

    /// A system bus with no service on it at all.
    pub fn empty() -> Self {
        Self::default()
    }

    /// `healthy`, with the Wi-Fi device on the saved network "Home" (uuid `uuid-home`, no zone of its own, so in the default zone `public`) at 192.168.1.22/24, and the zone `home` known to firewalld.
    pub fn on_lan() -> Self {
        let mut cfg = Self::healthy();
        let wifi = cfg.wifi_mut();
        wifi.state = 100;
        wifi.lan = Some(LanCfg {
            address: "192.168.1.22".into(),
            prefix: 24,
            id: "Home".into(),
            uuid: "uuid-home".into(),
            zone: String::new(),
            flags: 0,
        });
        cfg.firewalld
            .as_mut()
            .expect("no firewalld fake")
            .zones
            .push("home".into());
        cfg
    }

    /// The first Wi-Fi device of the NM fake.
    pub fn wifi_mut(&mut self) -> &mut DeviceCfg {
        self.nm
            .as_mut()
            .expect("no NM fake")
            .devices
            .iter_mut()
            .find(|d| d.device_type == 2)
            .expect("no Wi-Fi device")
    }
}

struct Shared {
    log: Mutex<Vec<String>>,
    cfg: Mutex<Config>,
}

impl Shared {
    fn bluez<R>(&self, f: impl FnOnce(&BluezCfg) -> R) -> R {
        f(self
            .cfg
            .lock()
            .unwrap()
            .bluez
            .as_ref()
            .expect("BlueZ fake is not configured"))
    }

    fn bluez_mut<R>(&self, f: impl FnOnce(&mut BluezCfg) -> R) -> R {
        f(self
            .cfg
            .lock()
            .unwrap()
            .bluez
            .as_mut()
            .expect("BlueZ fake is not configured"))
    }

    fn nm<R>(&self, f: impl FnOnce(&NmCfg) -> R) -> R {
        f(self
            .cfg
            .lock()
            .unwrap()
            .nm
            .as_ref()
            .expect("NM fake is not configured"))
    }

    fn nm_mut<R>(&self, f: impl FnOnce(&mut NmCfg) -> R) -> R {
        f(self
            .cfg
            .lock()
            .unwrap()
            .nm
            .as_mut()
            .expect("NM fake is not configured"))
    }

    fn firewalld<R>(&self, f: impl FnOnce(&FirewalldCfg) -> R) -> R {
        f(self
            .cfg
            .lock()
            .unwrap()
            .firewalld
            .as_ref()
            .expect("firewalld fake is not configured"))
    }

    fn firewalld_mut<R>(&self, f: impl FnOnce(&mut FirewalldCfg) -> R) -> R {
        f(self
            .cfg
            .lock()
            .unwrap()
            .firewalld
            .as_mut()
            .expect("firewalld fake is not configured"))
    }

    /// Records the call; never returns when the test asked this method to hang.
    async fn enter(&self, key: &str) {
        self.log.lock().unwrap().push(key.to_string());
        let hang = self.cfg.lock().unwrap().hang.iter().any(|h| h == key);
        if hang {
            std::future::pending::<()>().await;
        }
    }

    fn note(&self, key: String) {
        self.log.lock().unwrap().push(key);
    }
}

fn refused(what: &str) -> fdo::Error {
    fdo::Error::Failed(format!(
        "fake service: {what} is not allowed in a read-only check"
    ))
}

fn path(p: &str) -> OwnedObjectPath {
    OwnedObjectPath::try_from(p).expect("valid object path")
}

fn ov<T: Into<Variant<'static>>>(v: T) -> OwnedVariant {
    OwnedVariant::try_from(v.into()).expect("value without file descriptors")
}

/// An array of strings as a variant.
fn ova(v: Vec<String>) -> OwnedVariant {
    OwnedVariant::try_from(Variant::Array(zbus::Array::from(v))).expect("array of strings")
}

// ---------------------------------------------------------------- BlueZ

struct BluezObjects(Arc<Shared>);

type Props = HashMap<String, OwnedVariant>;

fn adapter_path(name: &str) -> String {
    format!("/org/bluez/{name}")
}

fn adapter_props(a: &AdapterCfg) -> Props {
    HashMap::from([
        ("Address".to_string(), ov("00:00:00:00:00:01".to_string())),
        ("Name".to_string(), ov("fake".to_string())),
        ("Alias".to_string(), ov("fake".to_string())),
        ("Powered".to_string(), ov(a.powered)),
        ("PowerState".to_string(), ov(a.power_state.clone())),
        ("Roles".to_string(), ova(a.roles.clone())),
        ("Discovering".to_string(), ov(false)),
    ])
}

#[interface(name = "org.freedesktop.DBus.ObjectManager")]
impl BluezObjects {
    async fn get_managed_objects(&self) -> HashMap<OwnedObjectPath, HashMap<String, Props>> {
        self.0.enter("bluez:GetManagedObjects").await;
        self.0.bluez(|b| {
            b.adapters
                .iter()
                .map(|a| {
                    let mut ifaces =
                        HashMap::from([("org.bluez.Adapter1".to_string(), adapter_props(a))]);
                    if a.advertising_manager {
                        ifaces.insert(
                            "org.bluez.LEAdvertisingManager1".to_string(),
                            HashMap::from([
                                ("ActiveInstances".to_string(), ov(0u8)),
                                ("SupportedInstances".to_string(), ov(5u8)),
                                ("SupportedIncludes".to_string(), ova(Vec::new())),
                            ]),
                        );
                    }
                    if a.gatt_manager {
                        ifaces.insert("org.bluez.GattManager1".to_string(), HashMap::new());
                    }
                    (path(&adapter_path(&a.name)), ifaces)
                })
                .collect()
        })
    }
}

struct Adapter {
    sh: Arc<Shared>,
    name: String,
}

impl Adapter {
    fn with<R>(&self, f: impl FnOnce(&AdapterCfg) -> R) -> R {
        self.sh.bluez(|b| {
            f(b.adapters
                .iter()
                .find(|a| a.name == self.name)
                .expect("adapter"))
        })
    }
}

#[interface(name = "org.bluez.Adapter1")]
impl Adapter {
    #[zbus(property)]
    fn address(&self) -> String {
        "00:00:00:00:00:01".into()
    }

    #[zbus(property)]
    fn name(&self) -> String {
        "fake".into()
    }

    #[zbus(property)]
    fn alias(&self) -> String {
        "fake".into()
    }

    #[zbus(property)]
    fn powered(&self) -> bool {
        self.with(|a| a.powered)
    }

    #[zbus(property)]
    fn set_powered(&mut self, value: bool) {
        self.sh.note("bluez:Set Powered".to_string());
        let name = self.name.clone();
        self.sh.bluez_mut(|b| {
            if let Some(a) = b.adapters.iter_mut().find(|a| a.name == name) {
                a.powered = value;
            }
        });
    }

    #[zbus(property)]
    fn power_state(&self) -> String {
        self.with(|a| a.power_state.clone())
    }

    #[zbus(property)]
    fn roles(&self) -> Vec<String> {
        self.with(|a| a.roles.clone())
    }

    #[zbus(property)]
    fn discovering(&self) -> bool {
        false
    }

    async fn get_discovery_filters(&self) -> Vec<String> {
        self.sh.enter("bluez:GetDiscoveryFilters").await;
        vec!["Transport".into(), "DuplicateData".into()]
    }

    async fn start_discovery(&self) -> fdo::Result<()> {
        self.sh.enter("bluez:StartDiscovery").await;
        Err(refused("StartDiscovery"))
    }

    async fn set_discovery_filter(
        &self,
        _filter: HashMap<String, OwnedVariant>,
    ) -> fdo::Result<()> {
        self.sh.enter("bluez:SetDiscoveryFilter").await;
        Err(refused("SetDiscoveryFilter"))
    }
}

struct LeAdvertisingManager(Arc<Shared>);

#[interface(name = "org.bluez.LEAdvertisingManager1")]
impl LeAdvertisingManager {
    #[zbus(property)]
    fn active_instances(&self) -> u8 {
        0
    }

    #[zbus(property)]
    fn supported_instances(&self) -> u8 {
        5
    }

    #[zbus(property)]
    fn supported_includes(&self) -> Vec<String> {
        Vec::new()
    }

    async fn register_advertisement(
        &self,
        _advertisement: ObjectPath<'_>,
        _options: HashMap<String, OwnedVariant>,
    ) -> fdo::Result<()> {
        self.0.enter("bluez:RegisterAdvertisement").await;
        Err(refused("RegisterAdvertisement"))
    }
}

struct GattManager(Arc<Shared>);

#[interface(name = "org.bluez.GattManager1")]
impl GattManager {
    async fn register_application(
        &self,
        _application: ObjectPath<'_>,
        _options: HashMap<String, OwnedVariant>,
    ) -> fdo::Result<()> {
        self.0.enter("bluez:RegisterApplication").await;
        Err(refused("RegisterApplication"))
    }
}

// ---------------------------------------------------------------- NetworkManager

const NM_PATH: &str = "/org/freedesktop/NetworkManager";

fn nm_device_path(i: usize) -> String {
    format!("/org/freedesktop/NetworkManager/Devices/{i}")
}

/// The active connection, IPv4 configuration and profile of the device with index `i`, when it has a `LanCfg`.
fn nm_active_path(i: usize) -> String {
    format!("/org/freedesktop/NetworkManager/ActiveConnection/{i}")
}

fn nm_ip4_path(i: usize) -> String {
    format!("/org/freedesktop/NetworkManager/IP4Config/{i}")
}

fn nm_profile_path(i: usize) -> String {
    format!("/org/freedesktop/NetworkManager/Settings/{i}")
}

struct NmManager(Arc<Shared>);

#[interface(name = "org.freedesktop.NetworkManager")]
impl NmManager {
    #[zbus(property)]
    fn networking_enabled(&self) -> bool {
        self.0.nm(|n| n.networking_enabled)
    }

    #[zbus(property)]
    fn wireless_enabled(&self) -> bool {
        self.0.nm(|n| n.wireless_enabled)
    }

    #[zbus(property)]
    fn set_wireless_enabled(&mut self, value: bool) {
        self.0.note("nm:Set WirelessEnabled".to_string());
        self.0.nm_mut(|n| n.wireless_enabled = value);
    }

    #[zbus(property)]
    fn wireless_hardware_enabled(&self) -> bool {
        self.0.nm(|n| n.wireless_hardware_enabled)
    }

    #[zbus(property)]
    fn version(&self) -> String {
        self.0.nm(|n| n.version.clone())
    }

    async fn get_devices(&self) -> Vec<OwnedObjectPath> {
        self.0.enter("nm:GetDevices").await;
        let count = self.0.nm(|n| n.devices.len());
        (0..count).map(|i| path(&nm_device_path(i))).collect()
    }

    async fn get_permissions(&self) -> HashMap<String, String> {
        self.0.enter("nm:GetPermissions").await;
        self.0.nm(|n| n.permissions.iter().cloned().collect())
    }

    async fn get_device_by_ip_iface(&self, iface: String) -> fdo::Result<OwnedObjectPath> {
        self.0.enter("nm:GetDeviceByIpIface").await;
        self.0
            .nm(|n| n.devices.iter().position(|d| d.interface == iface))
            .map(|i| path(&nm_device_path(i)))
            .ok_or_else(|| fdo::Error::Failed(format!("no device {iface}")))
    }

    async fn activate_connection(
        &self,
        _connection: ObjectPath<'_>,
        _device: ObjectPath<'_>,
        _specific_object: ObjectPath<'_>,
    ) -> fdo::Result<OwnedObjectPath> {
        self.0.enter("nm:ActivateConnection").await;
        Err(refused("ActivateConnection"))
    }

    async fn add_and_activate_connection(
        &self,
        _connection: HashMap<String, HashMap<String, OwnedVariant>>,
        _device: ObjectPath<'_>,
        _specific_object: ObjectPath<'_>,
    ) -> fdo::Result<(OwnedObjectPath, OwnedObjectPath)> {
        self.0.enter("nm:AddAndActivateConnection").await;
        Err(refused("AddAndActivateConnection"))
    }

    #[zbus(name = "AddAndActivateConnection2")]
    async fn add_and_activate_connection2(
        &self,
        _connection: HashMap<String, HashMap<String, OwnedVariant>>,
        _device: ObjectPath<'_>,
        _specific_object: ObjectPath<'_>,
        _options: HashMap<String, OwnedVariant>,
    ) -> fdo::Result<(
        OwnedObjectPath,
        OwnedObjectPath,
        HashMap<String, OwnedVariant>,
    )> {
        self.0.enter("nm:AddAndActivateConnection2").await;
        Err(refused("AddAndActivateConnection2"))
    }

    async fn deactivate_connection(&self, _active: ObjectPath<'_>) -> fdo::Result<()> {
        self.0.enter("nm:DeactivateConnection").await;
        Err(refused("DeactivateConnection"))
    }
}

struct NmDevice {
    sh: Arc<Shared>,
    idx: usize,
}

impl NmDevice {
    fn with<R>(&self, f: impl FnOnce(&DeviceCfg) -> R) -> R {
        self.sh.nm(|n| f(&n.devices[self.idx]))
    }

    /// The object `at` gives for this device while it is on a network, else none (`/`).
    fn on_lan(&self, at: fn(usize) -> String) -> OwnedObjectPath {
        if self.with(|d| d.lan.is_some()) {
            path(&at(self.idx))
        } else {
            path("/")
        }
    }
}

#[interface(name = "org.freedesktop.NetworkManager.Device")]
impl NmDevice {
    #[zbus(property)]
    fn device_type(&self) -> u32 {
        self.with(|d| d.device_type)
    }

    #[zbus(property)]
    fn interface(&self) -> String {
        self.with(|d| d.interface.clone())
    }

    #[zbus(property)]
    fn managed(&self) -> bool {
        self.with(|d| d.managed)
    }

    #[zbus(property)]
    fn state(&self) -> u32 {
        self.with(|d| d.state)
    }

    #[zbus(property)]
    fn firmware_missing(&self) -> bool {
        self.with(|d| d.firmware_missing)
    }

    #[zbus(property)]
    fn nm_plugin_missing(&self) -> bool {
        self.with(|d| d.plugin_missing)
    }

    #[zbus(property)]
    fn active_connection(&self) -> OwnedObjectPath {
        self.on_lan(nm_active_path)
    }

    #[zbus(property)]
    fn ip4_config(&self) -> OwnedObjectPath {
        self.on_lan(nm_ip4_path)
    }
}

/// The active connection of the device with this index.
struct NmActive(usize);

#[interface(name = "org.freedesktop.NetworkManager.Connection.Active")]
impl NmActive {
    #[zbus(property)]
    fn connection(&self) -> OwnedObjectPath {
        path(&nm_profile_path(self.0))
    }
}

struct NmIp4 {
    sh: Arc<Shared>,
    idx: usize,
}

#[interface(name = "org.freedesktop.NetworkManager.IP4Config")]
impl NmIp4 {
    #[zbus(property)]
    fn address_data(&self) -> Vec<HashMap<String, OwnedVariant>> {
        let (address, prefix) = self.sh.nm(|n| {
            let lan = n.devices[self.idx]
                .lan
                .as_ref()
                .expect("a device on a network");
            (lan.address.clone(), lan.prefix)
        });
        vec![HashMap::from([
            ("address".to_string(), ov(address)),
            ("prefix".to_string(), ov(prefix)),
        ])]
    }
}

/// The saved profile of the connection active on the device with this index.
struct NmProfile {
    sh: Arc<Shared>,
    idx: usize,
}

impl NmProfile {
    fn with<R>(&self, f: impl FnOnce(&DeviceCfg, &LanCfg) -> R) -> R {
        self.sh.nm(|n| {
            let device = &n.devices[self.idx];
            f(device, device.lan.as_ref().expect("a device on a network"))
        })
    }
}

#[interface(name = "org.freedesktop.NetworkManager.Settings.Connection")]
impl NmProfile {
    #[zbus(property)]
    fn flags(&self) -> u32 {
        self.with(|_, lan| lan.flags)
    }

    /// Like NetworkManager's: no secrets, and no zone when none is set.
    async fn get_settings(&self) -> HashMap<String, HashMap<String, OwnedVariant>> {
        self.sh.enter("nm:GetSettings").await;
        self.with(|device, lan| {
            let text = |value: &str| ov(value.to_string());
            let wifi = device.device_type == 2;
            let kind = if wifi {
                "802-11-wireless"
            } else {
                "802-3-ethernet"
            };
            let mut connection = HashMap::from([
                ("id".to_string(), text(&lan.id)),
                ("uuid".to_string(), text(&lan.uuid)),
                ("type".to_string(), text(kind)),
            ]);
            if !lan.zone.is_empty() {
                connection.insert("zone".to_string(), text(&lan.zone));
            }
            let mut settings = HashMap::from([("connection".to_string(), connection)]);
            if wifi {
                settings.insert(
                    "802-11-wireless".to_string(),
                    HashMap::from([("mode".to_string(), text("infrastructure"))]),
                );
                settings.insert(
                    "802-11-wireless-security".to_string(),
                    HashMap::from([("key-mgmt".to_string(), text("wpa-psk"))]),
                );
            }
            settings
        })
    }

    /// Keeps only the zone of `settings`, the one thing `TrustNetwork` changes.
    async fn update2(
        &self,
        settings: HashMap<String, HashMap<String, OwnedVariant>>,
        flags: u32,
        _args: HashMap<String, OwnedVariant>,
    ) -> HashMap<String, OwnedVariant> {
        let zone = settings
            .get("connection")
            .and_then(|connection| connection.get("zone"))
            .and_then(|zone| <&str>::try_from(zone).ok())
            .unwrap_or_default()
            .to_string();
        self.sh
            .enter(&format!("nm:Update2 flags={flags} zone={zone}"))
            .await;
        let idx = self.idx;
        self.sh.nm_mut(|n| {
            if let Some(lan) = n.devices[idx].lan.as_mut() {
                lan.zone = zone;
            }
        });
        HashMap::new()
    }
}

struct NmWireless {
    sh: Arc<Shared>,
    idx: usize,
}

#[interface(name = "org.freedesktop.NetworkManager.Device.Wireless")]
impl NmWireless {
    #[zbus(property)]
    fn wireless_capabilities(&self) -> u32 {
        self.sh.nm(|n| n.devices[self.idx].wireless_caps)
    }

    async fn request_scan(&self, _options: HashMap<String, OwnedVariant>) -> fdo::Result<()> {
        self.sh.enter("nm:RequestScan").await;
        Err(refused("RequestScan"))
    }

    async fn get_access_points(&self) -> Vec<OwnedObjectPath> {
        self.sh.enter("nm:GetAccessPoints").await;
        Vec::new()
    }
}

// ---------------------------------------------------------------- firewalld, polkit

struct FirewalldRoot(Arc<Shared>);

#[interface(name = "org.fedoraproject.FirewallD1")]
impl FirewalldRoot {
    #[zbus(name = "getDefaultZone")]
    async fn get_default_zone(&self) -> String {
        self.0.enter("fw:getDefaultZone").await;
        self.0.firewalld(|f| f.default_zone.clone())
    }
}

/// firewalld's own error: its message starts with the code, such as `ALREADY_ENABLED`.
#[derive(Debug, zbus::DBusError)]
#[zbus(prefix = "org.fedoraproject.FirewallD1")]
enum FirewalldError {
    Exception(String),
}

/// Adds `port`/`protocol` to `zone` in `ports`; one that is there already is refused, as firewalld does.
fn insert_port(
    ports: &mut Vec<(String, String, String)>,
    zone: &str,
    port: &str,
    protocol: &str,
) -> Result<(), FirewalldError> {
    let rule = (zone.to_string(), port.to_string(), protocol.to_string());
    if ports.contains(&rule) {
        return Err(FirewalldError::Exception(format!(
            "ALREADY_ENABLED: '{port}:{protocol}' already in '{zone}'"
        )));
    }
    ports.push(rule);
    Ok(())
}

/// Removes `port`/`protocol` from `zone` in `ports`; one that is not there is refused, as firewalld does.
fn take_port(
    ports: &mut Vec<(String, String, String)>,
    zone: &str,
    port: &str,
    protocol: &str,
) -> Result<(), FirewalldError> {
    let rule = (zone.to_string(), port.to_string(), protocol.to_string());
    let before = ports.len();
    ports.retain(|r| *r != rule);
    if ports.len() == before {
        return Err(FirewalldError::Exception(format!(
            "NOT_ENABLED: '{port}:{protocol}' not in '{zone}'"
        )));
    }
    Ok(())
}

fn fw_config_zone_path(i: usize) -> String {
    format!("/org/fedoraproject/FirewallD1/config/zone/{i}")
}

struct FirewalldZone(Arc<Shared>);

#[interface(name = "org.fedoraproject.FirewallD1.zone")]
impl FirewalldZone {
    #[zbus(name = "getZones")]
    async fn get_zones(&self) -> Vec<String> {
        self.0.enter("fw:getZones").await;
        self.0.firewalld(|f| f.zones.clone())
    }

    #[zbus(name = "addPort")]
    async fn add_port(
        &self,
        zone: String,
        port: String,
        protocol: String,
        timeout: i32,
    ) -> Result<String, FirewalldError> {
        self.0
            .enter(&format!(
                "fw:addPort {zone} {port}/{protocol} timeout={timeout}"
            ))
            .await;
        self.0
            .firewalld_mut(|f| insert_port(&mut f.ports, &zone, &port, &protocol))?;
        Ok(zone)
    }

    #[zbus(name = "removePort")]
    async fn remove_port(
        &self,
        zone: String,
        port: String,
        protocol: String,
    ) -> Result<String, FirewalldError> {
        self.0
            .enter(&format!("fw:removePort {zone} {port}/{protocol}"))
            .await;
        self.0
            .firewalld_mut(|f| take_port(&mut f.ports, &zone, &port, &protocol))?;
        Ok(zone)
    }

    /// The zone NetworkManager put the interface in; empty when it named none (the default zone applies).
    #[zbus(name = "getZoneOfInterface")]
    async fn get_zone_of_interface(&self, iface: String) -> String {
        self.0.enter("fw:getZoneOfInterface").await;
        self.0.firewalld(|f| {
            f.interfaces
                .iter()
                .find(|(i, _)| *i == iface)
                .map(|(_, zone)| zone.clone())
                .unwrap_or_default()
        })
    }

    /// The runtime settings of `zone`: its target and ports, all the daemon reads.
    #[zbus(name = "getZoneSettings2")]
    async fn get_zone_settings2(&self, zone: String) -> HashMap<String, OwnedVariant> {
        self.0.enter("fw:getZoneSettings2").await;
        let ports: Vec<(String, String)> = self.0.firewalld(|f| {
            f.ports
                .iter()
                .filter(|(z, ..)| *z == zone)
                .map(|(_, port, protocol)| (port.clone(), protocol.clone()))
                .collect()
        });
        HashMap::from([
            ("target".to_string(), ov("default".to_string())),
            (
                "ports".to_string(),
                OwnedVariant::try_from(Variant::Array(zbus::Array::from(ports)))
                    .expect("array of pairs"),
            ),
        ])
    }
}

struct FirewalldConfig(Arc<Shared>);

#[interface(name = "org.fedoraproject.FirewallD1.config")]
impl FirewalldConfig {
    #[zbus(name = "getZoneByName")]
    async fn get_zone_by_name(&self, zone: String) -> Result<OwnedObjectPath, FirewalldError> {
        self.0
            .enter(&format!("fw:config.getZoneByName {zone}"))
            .await;
        self.0
            .firewalld(|f| f.zones.iter().position(|z| *z == zone))
            .map(|i| path(&fw_config_zone_path(i)))
            .ok_or_else(|| FirewalldError::Exception(format!("INVALID_ZONE: {zone}")))
    }
}

/// The saved configuration of one zone.
struct FirewalldConfigZone {
    sh: Arc<Shared>,
    zone: String,
}

#[interface(name = "org.fedoraproject.FirewallD1.config.zone")]
impl FirewalldConfigZone {
    #[zbus(name = "addPort")]
    async fn add_port(&self, port: String, protocol: String) -> Result<(), FirewalldError> {
        self.sh
            .enter(&format!(
                "fw:config.zone.addPort {} {port}/{protocol}",
                self.zone
            ))
            .await;
        self.sh
            .firewalld_mut(|f| insert_port(&mut f.saved_ports, &self.zone, &port, &protocol))
    }

    #[zbus(name = "removePort")]
    async fn remove_port(&self, port: String, protocol: String) -> Result<(), FirewalldError> {
        self.sh
            .enter(&format!(
                "fw:config.zone.removePort {} {port}/{protocol}",
                self.zone
            ))
            .await;
        self.sh
            .firewalld_mut(|f| take_port(&mut f.saved_ports, &self.zone, &port, &protocol))
    }

    /// Single ports only: no test saves a range.
    #[zbus(name = "queryPort")]
    async fn query_port(&self, port: String, protocol: String) -> bool {
        self.sh
            .enter(&format!(
                "fw:config.zone.queryPort {} {port}/{protocol}",
                self.zone
            ))
            .await;
        let rule = (self.zone.clone(), port, protocol);
        self.sh.firewalld(|f| f.saved_ports.contains(&rule))
    }
}

struct PolkitAuthority(Arc<Shared>);

#[interface(name = "org.freedesktop.PolicyKit1.Authority")]
impl PolkitAuthority {
    async fn check_authorization(
        &self,
        _subject: (String, HashMap<String, OwnedVariant>),
        action_id: String,
        _details: HashMap<String, String>,
        flags: u32,
        _cancellation_id: String,
    ) -> (bool, bool, HashMap<String, String>) {
        // The flags are in the key so that a test sees an interactive check (flags != 0).
        self.0
            .enter(&format!(
                "polkit:CheckAuthorization flags={flags} action={action_id}"
            ))
            .await;
        let challenge = self
            .0
            .cfg
            .lock()
            .unwrap()
            .polkit_challenge
            .contains(&action_id);
        (!challenge, challenge, HashMap::new())
    }
}

// ---------------------------------------------------------------- the system bus

/// A private dbus-daemon used as `DBUS_SYSTEM_BUS_ADDRESS`, with the fake services on it.
/// Dropping it kills the bus: declare it before the `Daemon` that uses it, so that the daemon is
/// dropped first.
pub struct FakeSystem {
    pub address: String,
    dir: PathBuf,
    bus: Child,
    shared: Arc<Shared>,
    conns: HashMap<Service, Connection>,
}

impl FakeSystem {
    /// Starts the bus and every service present in `cfg`.
    pub async fn start(name: &str, cfg: Config) -> Self {
        let dir =
            std::env::temp_dir().join(format!("kuickshare-it-{}-{name}-sys", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        // In its own directory, not an abstract name: see `Daemon::start_inner` in dbus_api.rs.
        let address = format!("unix:path={}", dir.join("bus").display());
        let conf = dir.join("bus.conf");
        fs::write(
            &conf,
            format!(
                "<busconfig><type>session</type><listen>{address}</listen><auth>EXTERNAL</auth>\
                 <policy context=\"default\"><allow send_destination=\"*\" eavesdrop=\"true\"/>\
                 <allow eavesdrop=\"true\"/><allow own=\"*\"/></policy></busconfig>"
            ),
        )
        .unwrap();
        let bus = Command::new("dbus-daemon")
            .arg(format!("--config-file={}", conf.display()))
            .arg("--nofork")
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .expect("dbus-daemon is needed to run these tests");

        let mut system = Self {
            address,
            dir,
            bus,
            shared: Arc::new(Shared {
                log: Mutex::new(Vec::new()),
                cfg: Mutex::new(cfg),
            }),
            conns: HashMap::new(),
        };
        for service in [
            Service::Bluez,
            Service::NetworkManager,
            Service::Firewalld,
            Service::Polkit,
        ] {
            if system.configured(service) {
                system.start_service(service).await;
            }
        }
        system
    }

    fn configured(&self, service: Service) -> bool {
        let cfg = self.shared.cfg.lock().unwrap();
        match service {
            Service::Bluez => cfg.bluez.is_some(),
            Service::NetworkManager => cfg.nm.is_some(),
            Service::Firewalld => cfg.firewalld.is_some(),
            Service::Polkit => cfg.polkit,
        }
    }

    /// Puts the service on the bus (after `stop_service`, or when the test enabled it in the
    /// config with [`FakeSystem::configure`]).
    pub async fn start_service(&mut self, service: Service) {
        assert!(self.configured(service), "{service:?} has no config");
        // dbus-daemon needs a moment to listen: retry like the daemon harness does.
        for _ in 0..100 {
            match builder_for(&self.shared, &self.address, service)
                .build()
                .await
            {
                Ok(conn) => {
                    self.conns.insert(service, conn);
                    return;
                }
                Err(_) => tokio::time::sleep(Duration::from_millis(100)).await,
            }
        }
        panic!("cannot start the fake {service:?} on {}", self.address);
    }

    /// Takes the service off the bus (its name loses its owner).
    pub async fn stop_service(&mut self, service: Service) {
        if let Some(conn) = self.conns.remove(&service) {
            conn.graceful_shutdown().await;
        }
    }

    /// Changes what the fakes answer from now on (and what `start_service` serves).
    pub fn configure(&self, f: impl FnOnce(&mut Config)) {
        f(&mut self.shared.cfg.lock().unwrap());
    }

    /// Everything the fakes were asked, in order, as `<service>:<member>`.
    pub fn log(&self) -> Vec<String> {
        self.shared.log.lock().unwrap().clone()
    }

    /// A position in the log, to read what was asked after it with [`FakeSystem::since`].
    pub fn mark(&self) -> usize {
        self.shared.log.lock().unwrap().len()
    }

    pub fn since(&self, mark: usize) -> Vec<String> {
        self.shared.log.lock().unwrap()[mark..].to_vec()
    }

    /// The state of all the fakes as text: equal before and after means nothing was changed.
    pub fn snapshot(&self) -> String {
        format!("{:?}", self.shared.cfg.lock().unwrap())
    }

    /// What NetworkManager does after an Update2 of an active profile has returned: it moves the interface to the profile's zone in firewalld, which announces `ZoneOfInterfaceChanged`.
    pub async fn apply_profile_zones(&self) {
        let moved: Vec<(String, String)> = self.shared.nm(|n| {
            n.devices
                .iter()
                .filter_map(|d| Some((d.interface.clone(), d.lan.as_ref()?.zone.clone())))
                .collect()
        });
        self.shared.firewalld_mut(|f| {
            for (iface, zone) in &moved {
                f.interfaces.retain(|(i, _)| i != iface);
                f.interfaces.push((iface.clone(), zone.clone()));
            }
        });
        let firewalld = self
            .conns
            .get(&Service::Firewalld)
            .expect("firewalld fake is not running");
        for (iface, zone) in &moved {
            firewalld
                .emit_signal(
                    None::<()>,
                    "/org/fedoraproject/FirewallD1",
                    "org.fedoraproject.FirewallD1.zone",
                    "ZoneOfInterfaceChanged",
                    &(zone.as_str(), iface.as_str()),
                )
                .await
                .expect("ZoneOfInterfaceChanged");
        }
    }
}

impl Drop for FakeSystem {
    fn drop(&mut self) {
        let _ = self.bus.kill();
        let _ = self.bus.wait();
        let _ = fs::remove_dir_all(&self.dir);
    }
}

fn builder_for(sh: &Arc<Shared>, address: &str, service: Service) -> Builder<'static> {
    let builder = Builder::address(address).name(service.bus_name());
    match service {
        Service::Bluez => {
            let adapters: Vec<AdapterCfg> = sh.bluez(|b| b.adapters.clone());
            let mut b = builder.serve_at("/", BluezObjects(sh.clone()));
            for a in adapters {
                let p = adapter_path(&a.name);
                b = b.serve_at(
                    p.clone(),
                    Adapter {
                        sh: sh.clone(),
                        name: a.name.clone(),
                    },
                );
                if a.advertising_manager {
                    b = b.serve_at(p.clone(), LeAdvertisingManager(sh.clone()));
                }
                if a.gatt_manager {
                    b = b.serve_at(p.clone(), GattManager(sh.clone()));
                }
            }
            b
        }
        Service::NetworkManager => {
            let devices: Vec<(u32, bool)> = sh.nm(|n| {
                n.devices
                    .iter()
                    .map(|d| (d.device_type, d.lan.is_some()))
                    .collect()
            });
            let mut b = builder.serve_at(NM_PATH, NmManager(sh.clone()));
            for (idx, (kind, on_lan)) in devices.into_iter().enumerate() {
                let p = nm_device_path(idx);
                b = b.serve_at(
                    p.clone(),
                    NmDevice {
                        sh: sh.clone(),
                        idx,
                    },
                );
                if kind == 2 {
                    b = b.serve_at(
                        p,
                        NmWireless {
                            sh: sh.clone(),
                            idx,
                        },
                    );
                }
                if on_lan {
                    b = b
                        .serve_at(nm_active_path(idx), NmActive(idx))
                        .serve_at(
                            nm_ip4_path(idx),
                            NmIp4 {
                                sh: sh.clone(),
                                idx,
                            },
                        )
                        .serve_at(
                            nm_profile_path(idx),
                            NmProfile {
                                sh: sh.clone(),
                                idx,
                            },
                        );
                }
            }
            b
        }
        Service::Firewalld => {
            let zones: Vec<String> = sh.firewalld(|f| f.zones.clone());
            let mut b = builder
                .serve_at("/org/fedoraproject/FirewallD1", FirewalldRoot(sh.clone()))
                .serve_at("/org/fedoraproject/FirewallD1", FirewalldZone(sh.clone()))
                .serve_at(
                    "/org/fedoraproject/FirewallD1/config",
                    FirewalldConfig(sh.clone()),
                );
            for (i, zone) in zones.into_iter().enumerate() {
                b = b.serve_at(
                    fw_config_zone_path(i),
                    FirewalldConfigZone {
                        sh: sh.clone(),
                        zone,
                    },
                );
            }
            b
        }
        Service::Polkit => builder.serve_at(
            "/org/freedesktop/PolicyKit1/Authority",
            PolkitAuthority(sh.clone()),
        ),
    }
}
