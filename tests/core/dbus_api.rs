//! Starts the daemon on a private D-Bus and drives its API, the way the shell does.
//!
//! Needs `dbus-daemon` (it is in the build container). The bus has no service activation, so it
//! never touches the desktop's own D-Bus session.

use std::{
    collections::HashMap,
    fs,
    path::PathBuf,
    process::{Child, Command, Stdio},
    time::Duration,
};

use zbus::{Connection, OwnedVariant, Variant, connection::Builder};

mod fake_services;
use fake_services::{CAP_AP, Config, FakeSystem, Service};

const NAME: &str = "io.github.the_beper.KuickShare";
const PATH: &str = "/io/github/the_beper/KuickShare";
const IFACE: &str = "io.github.the_beper.KuickShare1";
const PROPS: &str = "org.freedesktop.DBus.Properties";

struct Daemon {
    dir: PathBuf,
    address: String,
    bus: Child,
    core: Child,
    conn: Connection,
}

impl Daemon {
    /// `history` is written to the history file before the daemon starts.
    async fn start(name: &str, history: Option<&str>) -> Self {
        Self::start_with(name, history, None).await
    }

    /// `settings` is written to the settings file before the daemon starts.
    async fn start_with(name: &str, history: Option<&str>, settings: Option<&str>) -> Self {
        Self::start_inner(name, history, settings, None).await
    }

    /// Starts the daemon with `system` (a fake system bus) as its system bus. Declare `system`
    /// before the daemon so that the daemon is dropped first.
    async fn start_system(name: &str, system: &FakeSystem) -> Self {
        Self::start_inner(name, None, None, Some(&system.address)).await
    }

    /// `start_system` with `settings` written to the settings file first.
    async fn start_system_with(name: &str, system: &FakeSystem, settings: &str) -> Self {
        Self::start_inner(name, None, Some(settings), Some(&system.address)).await
    }

    async fn start_inner(
        name: &str,
        history: Option<&str>,
        settings: Option<&str>,
        system: Option<&str>,
    ) -> Self {
        let dir = std::env::temp_dir().join(format!("kuickshare-it-{}-{name}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(dir.join("config")).unwrap();
        fs::create_dir_all(dir.join("data/kuickshare")).unwrap();
        if let Some(settings) = settings {
            fs::create_dir_all(dir.join("config/kuickshare")).unwrap();
            fs::write(dir.join("config/kuickshare/settings.json"), settings).unwrap();
        }
        if let Some(history) = history {
            fs::write(dir.join("data/kuickshare/history.json"), history).unwrap();
        }

        // Not an abstract name: those live in the network namespace, which build-env.sh shares with the
        // host (--network=host), and pids repeat across containers, so two runs could pick the same one.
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

        let conn = connect(&address).await;
        let core = Command::new(env!("CARGO_BIN_EXE_kuickshared"))
            .env("DBUS_SESSION_BUS_ADDRESS", &address)
            // The system bus of the machine running the tests must not leak in (firewalld).
            .env(
                "DBUS_SYSTEM_BUS_ADDRESS",
                system.unwrap_or("unix:path=/nonexistent/kuickshare-it"),
            )
            .env("HOME", &dir)
            .env("XDG_CONFIG_HOME", dir.join("config"))
            .env("XDG_DATA_HOME", dir.join("data"))
            .env("XDG_CACHE_HOME", dir.join("cache"))
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .expect("cannot start kuickshared");

        let daemon = Self {
            dir,
            address,
            bus,
            core,
            conn,
        };
        daemon.wait_for_name().await;
        daemon
    }

    async fn wait_for_name(&self) {
        for _ in 0..100 {
            let reply = self
                .conn
                .call_method(
                    Some("org.freedesktop.DBus"),
                    "/org/freedesktop/DBus",
                    Some("org.freedesktop.DBus"),
                    "NameHasOwner",
                    &(NAME,),
                )
                .await
                .unwrap();
            if reply.body().deserialize::<bool>().unwrap() {
                return;
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
        panic!("kuickshared did not take {NAME}");
    }

    async fn get<T: TryFrom<OwnedVariant>>(&self, property: &str) -> T
    where
        T::Error: std::fmt::Debug,
    {
        let reply = self
            .conn
            .call_method(Some(NAME), PATH, Some(PROPS), "Get", &(IFACE, property))
            .await
            .unwrap();
        let value: OwnedVariant = reply.body().deserialize().unwrap();
        T::try_from(value).unwrap()
    }

    async fn set(&self, property: &str, value: Variant<'_>) {
        self.conn
            .call_method(
                Some(NAME),
                PATH,
                Some(PROPS),
                "Set",
                &(IFACE, property, value),
            )
            .await
            .unwrap();
    }

    /// The JSON text returned by a method that returns a string (`History`, `AllowedDevices`).
    async fn json(&self, method: &str) -> serde_json::Value {
        let reply = self
            .conn
            .call_method(Some(NAME), PATH, Some(IFACE), method, &())
            .await
            .unwrap();
        serde_json::from_str(&reply.body().deserialize::<String>().unwrap()).unwrap()
    }

    async fn call<B: serde::Serialize + zbus::DynamicType>(
        &self,
        method: &str,
        body: &B,
    ) -> zbus::Result<()> {
        self.conn
            .call_method(Some(NAME), PATH, Some(IFACE), method, body)
            .await
            .map(|_| ())
    }

    fn file(&self, relative: &str) -> String {
        fs::read_to_string(self.dir.join(relative)).unwrap_or_default()
    }
}

impl Drop for Daemon {
    fn drop(&mut self) {
        let _ = self.core.kill();
        let _ = self.core.wait();
        let _ = self.bus.kill();
        let _ = self.bus.wait();
        let _ = fs::remove_dir_all(&self.dir);
    }
}

async fn connect(address: &str) -> Connection {
    for _ in 0..100 {
        if let Ok(conn) = Builder::address(address).build().await {
            return conn;
        }
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    panic!("cannot connect to the private bus at {address}");
}

fn entry(uid: u64, time: i64, device: &str) -> String {
    format!(
        r#"{{"uid":{uid},"time":{time},"kind":"inbound","state":"Finished","device":"{device}","payload_kind":"Files","files":["a.txt"],"text":"","total_bytes":10,"trusted":false}}"#
    )
}

fn now() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_secs() as i64
}

#[tokio::test]
async fn starts_with_the_default_settings() {
    let daemon = Daemon::start("defaults", None).await;

    assert!(daemon.get::<bool>("Visible").await);
    assert!(daemon.get::<bool>("HistoryEnabled").await);
    assert!(daemon.get::<bool>("TrayIcon").await);
    assert!(daemon.get::<bool>("DolphinIntegration").await);
    assert!(daemon.get::<bool>("TrustedDevicesEnabled").await);
    assert!(!daemon.get::<bool>("WifiUpgrade").await);
    assert!(!daemon.get::<bool>("WifiAutoJoin").await);
    assert!(!daemon.get::<bool>("HideHistoryFilters").await);
    assert_eq!(daemon.get::<u32>("HistoryKeepDays").await, 0);
    assert_eq!(daemon.json("History").await, serde_json::json!([]));
    assert_eq!(daemon.json("AllowedDevices").await, serde_json::json!([]));
}

#[tokio::test]
async fn nothing_is_in_flight_on_a_fresh_daemon() {
    let daemon = Daemon::start("busy", None).await;

    assert!(!daemon.get::<bool>("TransferBusy").await);
    // The shell only reads it: the core alone knows what runs.
    assert!(
        try_set(&daemon, "TransferBusy", Variant::from(true))
            .await
            .is_err()
    );
    assert!(!daemon.get::<bool>("TransferBusy").await);
}

#[tokio::test]
async fn the_window_flag_is_taken_back_when_the_shell_leaves_the_bus() {
    let daemon = Daemon::start("window", None).await;
    assert!(!daemon.get::<bool>("WindowOpen").await);
    daemon.set("WindowOpen", Variant::from(true)).await;
    assert!(daemon.get::<bool>("WindowOpen").await);

    // The shell owns its own name while its window lives. The core starts watching a moment
    // after it takes its name, so the shell comes and goes until the watch has seen it.
    let shell = connect(&daemon.address).await;
    for _ in 0..20 {
        shell.request_name("org.kde.kuickshare").await.unwrap();
        daemon.set("WindowOpen", Variant::from(true)).await;
        shell.release_name("org.kde.kuickshare").await.unwrap();
        for _ in 0..10 {
            tokio::time::sleep(Duration::from_millis(100)).await;
            if !daemon.get::<bool>("WindowOpen").await {
                return;
            }
        }
    }
    panic!("WindowOpen stayed true after the shell left the bus");
}

#[tokio::test]
async fn quit_stops_the_daemon() {
    let mut daemon = Daemon::start("quit", None).await;

    daemon.call("Quit", &()).await.unwrap();

    for _ in 0..150 {
        if daemon.core.try_wait().unwrap().is_some() {
            return;
        }
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    panic!("kuickshared did not stop after Quit");
}

#[tokio::test]
async fn history_settings_are_applied_and_saved() {
    let daemon = Daemon::start("settings", None).await;

    daemon.set("HistoryKeepDays", Variant::from(30u32)).await;
    daemon.set("HistoryEnabled", Variant::from(false)).await;

    assert_eq!(daemon.get::<u32>("HistoryKeepDays").await, 30);
    assert!(!daemon.get::<bool>("HistoryEnabled").await);
    let saved: serde_json::Value =
        serde_json::from_str(&daemon.file("config/kuickshare/settings.json")).unwrap();
    assert_eq!(saved["history_keep_days"], 30);
    assert_eq!(saved["history_enabled"], false);
}

#[tokio::test]
async fn integration_settings_are_applied_and_saved() {
    let daemon = Daemon::start("integration", None).await;

    daemon.set("TrayIcon", Variant::from(false)).await;
    daemon.set("HideHistoryFilters", Variant::from(true)).await;
    daemon.set("DolphinIntegration", Variant::from(false)).await;
    daemon
        .set("TrustedDevicesEnabled", Variant::from(false))
        .await;

    assert!(!daemon.get::<bool>("TrayIcon").await);
    assert!(!daemon.get::<bool>("DolphinIntegration").await);
    assert!(!daemon.get::<bool>("TrustedDevicesEnabled").await);
    daemon
        .call("RequestWifiUpgrade", &(true, false))
        .await
        .unwrap();
    assert!(daemon.get::<bool>("WifiUpgrade").await);
    daemon.set("WifiAutoJoin", Variant::from(true)).await;
    assert!(daemon.get::<bool>("WifiAutoJoin").await);
    let saved: serde_json::Value =
        serde_json::from_str(&daemon.file("config/kuickshare/settings.json")).unwrap();
    assert_eq!(saved["tray_icon"], false);
    assert_eq!(saved["hide_history_filters"], true);
    assert_eq!(saved["dolphin_integration"], false);
    assert_eq!(saved["trusted_devices"], false);
    assert_eq!(saved["wifi_upgrade"], true);
    assert_eq!(saved["wifi_auto_join"], true);
}

#[tokio::test]
async fn resetting_the_settings_restores_the_defaults() {
    let daemon = Daemon::start("reset", None).await;
    daemon.set("HistoryEnabled", Variant::from(false)).await;
    daemon.set("HistoryKeepDays", Variant::from(90u32)).await;
    daemon.set("TrayIcon", Variant::from(false)).await;
    daemon.set("HideHistoryFilters", Variant::from(true)).await;
    daemon.set("Visible", Variant::from(false)).await;
    daemon.set("DeviceName", Variant::from("Renamed")).await;
    daemon.set("WifiAutoJoin", Variant::from(true)).await;

    daemon.call("ResetSettings", &()).await.unwrap();

    assert!(daemon.get::<bool>("HistoryEnabled").await);
    assert_eq!(daemon.get::<u32>("HistoryKeepDays").await, 0);
    assert!(daemon.get::<bool>("TrayIcon").await);
    assert!(!daemon.get::<bool>("HideHistoryFilters").await);
    assert!(!daemon.get::<bool>("WifiAutoJoin").await);
    assert!(daemon.get::<bool>("Visible").await);
    assert_ne!(daemon.get::<String>("DeviceName").await, "Renamed");
    let saved: serde_json::Value =
        serde_json::from_str(&daemon.file("config/kuickshare/settings.json")).unwrap();
    assert_eq!(saved["history_enabled"], true);
    assert!(saved["device_name"].is_null());
}

#[tokio::test]
async fn history_entries_can_be_removed_cleared_and_expire() {
    let recent = now() - 60;
    let saved = format!(
        "[{},{},{}]",
        entry(10, recent, "new"),
        entry(11, recent - 100, "newer than a week"),
        entry(12, now() - 40 * 86_400, "old")
    );
    let daemon = Daemon::start("history", Some(&saved)).await;

    assert_eq!(daemon.json("History").await.as_array().unwrap().len(), 3);

    // Entries older than the retention period go away, also from the file.
    daemon.set("HistoryKeepDays", Variant::from(7u32)).await;
    let left = daemon.json("History").await;
    let devices: Vec<_> = left
        .as_array()
        .unwrap()
        .iter()
        .map(|e| e["device"].as_str().unwrap())
        .collect();
    assert_eq!(devices, ["new", "newer than a week"]);
    assert!(!daemon.file("data/kuickshare/history.json").contains("old"));

    let size: u64 = daemon
        .conn
        .call_method(Some(NAME), PATH, Some(IFACE), "HistorySize", &())
        .await
        .unwrap()
        .body()
        .deserialize()
        .unwrap();
    assert!(size > 0);

    daemon.call("RemoveHistory", &(10u64,)).await.unwrap();
    let left = daemon.json("History").await;
    assert_eq!(left.as_array().unwrap().len(), 1);
    assert_eq!(left[0]["uid"], 11);

    daemon.call("ClearHistory", &()).await.unwrap();
    assert_eq!(daemon.json("History").await, serde_json::json!([]));
}

#[tokio::test]
async fn entries_saved_without_an_id_get_one() {
    // The format before `uid` existed.
    let saved = r#"[{"time":1000,"kind":"inbound","state":"Finished","device":"old","payload_kind":"Text","files":[],"text":"hi","total_bytes":0}]"#;
    let daemon = Daemon::start("legacy", Some(saved)).await;

    let history = daemon.json("History").await;
    let uid = history[0]["uid"].as_u64().unwrap();
    assert!(uid > 0);
    daemon.call("RemoveHistory", &(uid,)).await.unwrap();
    assert_eq!(daemon.json("History").await, serde_json::json!([]));
}

#[tokio::test]
async fn forgetting_an_unknown_device_changes_nothing() {
    let daemon = Daemon::start("allow", None).await;

    daemon
        .call("ForgetAllowed", &("nobody", "aa:bb:cc:dd:ee:ff"))
        .await
        .unwrap();
    assert_eq!(daemon.json("AllowedDevices").await, serde_json::json!([]));
}

#[tokio::test]
async fn allow_device_is_gone() {
    let daemon = Daemon::start("allow-gone", None).await;
    let err = daemon
        .call("AllowDevice", &("10.0.0.9:4000",))
        .await
        .expect_err("AllowDevice no longer exists");
    assert_eq!(error_name(&err), UNKNOWN_METHOD);
}

/// Answering goes through `AnswerTransfer`, which carries the consent token.
#[tokio::test]
async fn accept_and_decline_are_gone() {
    let daemon = Daemon::start("accept-gone", None).await;
    for method in ["Accept", "Decline"] {
        let err = daemon
            .call(method, &("10.0.0.9:4000",))
            .await
            .expect_err("the method no longer exists");
        assert_eq!(error_name(&err), UNKNOWN_METHOD, "{method}");
    }
}

/// A token alone does not make an answer valid: no transfer waits, whatever the token and the
/// answer. (The same with a transfer that waits is `wrong_token_refused` and
/// `answer_transfer_accepts_once` in `src/core/dbus.rs`: no phone can be made to send one here.)
#[tokio::test]
async fn wrong_token_refused() {
    let daemon = Daemon::start("wrong-token", None).await;
    for answer in ["accept", "accept_and_trust", "decline"] {
        for token in [0u64, 1, u64::MAX] {
            assert!(
                daemon
                    .call("AnswerTransfer", &("10.0.0.9:4000", token, answer))
                    .await
                    .is_err(),
                "{answer} with token {token} must fail when nothing waits"
            );
        }
    }
    // An answer the API does not know is refused as such.
    let e = daemon
        .call("AnswerTransfer", &("10.0.0.9:4000", 1u64, "maybe"))
        .await
        .unwrap_err();
    assert!(e.to_string().contains("InvalidArgs"), "{e}");
}

#[tokio::test]
async fn answer_transfer_without_a_waiting_transfer_is_refused_every_time() {
    let daemon = Daemon::start("answer-none", None).await;
    // Nothing waits, so nothing is accepted, the first time or the second, and the error says why.
    for _ in 0..2 {
        let e = daemon
            .call("AnswerTransfer", &("10.0.0.9:4000", 7u64, "accept"))
            .await
            .unwrap_err();
        assert!(e.to_string().contains("Error.NotWaiting"), "{e}");
    }
}

#[tokio::test]
async fn the_trusted_devices_notice_is_pending_only_after_an_upgrade() {
    let daemon = Daemon::start("reset-notice-none", None).await;
    assert!(!daemon.get::<bool>("TrustedDevicesReset").await);
    daemon
        .call("AcknowledgeTrustedDevicesReset", &())
        .await
        .unwrap();
}

#[tokio::test]
async fn old_trusted_devices_are_removed_once_and_the_notice_survives_a_restart() {
    let old = r#"{"allowed_devices":[{"name":"old phone","mac":"aa:bb:cc:dd:ee:01"}]}"#;
    let daemon = Daemon::start_with("reset-notice", None, Some(old)).await;
    assert_eq!(daemon.json("AllowedDevices").await, serde_json::json!([]));
    assert!(daemon.get::<bool>("TrustedDevicesReset").await);
    // The file has the notice too: a restart before the user saw it keeps it.
    let saved = daemon.file("config/kuickshare/settings.json");
    assert!(
        saved.contains("\"trusted_devices_reset_notice\": true"),
        "{saved}"
    );
    daemon
        .call("AcknowledgeTrustedDevicesReset", &())
        .await
        .unwrap();
    assert!(!daemon.get::<bool>("TrustedDevicesReset").await);
    let saved = daemon.file("config/kuickshare/settings.json");
    assert!(
        saved.contains("\"trusted_devices_reset_notice\": false"),
        "{saved}"
    );
    assert!(saved.contains("\"allowed_reset_v1\": true"), "{saved}");
}

#[tokio::test]
async fn joining_a_network_needs_credentials_from_a_finished_transfer() {
    let daemon = Daemon::start("join", None).await;
    let e = daemon
        .call("JoinNetwork", &("10.0.0.9:4000",))
        .await
        .unwrap_err();
    assert!(e.to_string().contains("no longer available"), "{e}");
}

#[tokio::test]
async fn bluetooth_ids_are_refused_where_they_make_no_sense() {
    let daemon = Daemon::start("ble", None).await;

    let err = daemon.call("PairWith", &("ble:G483",)).await.unwrap_err();
    assert!(err.to_string().contains("Bluetooth"), "{err}");
    // Never seen by a scan: unknown, like any other id.
    let err = daemon
        .call("SendText", &("ble:G483", "hi", "text"))
        .await
        .unwrap_err();
    assert!(err.to_string().contains("no longer available"), "{err}");
    // A scan window needs discovery to be on.
    let err = daemon.call("ScanBluetooth", &()).await.unwrap_err();
    assert!(
        err.to_string().contains("device search is not running"),
        "{err}"
    );
}

#[tokio::test]
async fn a_bluetooth_scan_without_bluez_is_harmless() {
    let daemon = Daemon::start("scan", None).await;

    daemon.call("StartDiscovery", &()).await.unwrap();
    daemon.call("ScanBluetooth", &()).await.unwrap();
    daemon.call("StopDiscovery", &()).await.unwrap();
}

#[tokio::test]
async fn the_firewall_check_answers_even_without_a_system_bus() {
    let daemon = Daemon::start("firewall", None).await;

    // No system bus is reachable: "not managed" is the answer, not an error.
    let reply = daemon
        .conn
        .call_method(Some(NAME), PATH, Some(IFACE), "FirewallManaged", &())
        .await
        .unwrap();
    assert!(!reply.body().deserialize::<bool>().unwrap());
}

#[tokio::test]
async fn wifi_upgrade_is_read_only() {
    let daemon = Daemon::start("wifi-read-only", None).await;
    daemon
        .call("RequestWifiUpgrade", &(true, true))
        .await
        .unwrap();
    let saved = daemon.file("config/kuickshare/settings.json");

    // A Set fails whatever the value, and changes neither the upgrade nor the consent.
    for value in [false, true] {
        let err = try_set(&daemon, "WifiUpgrade", Variant::from(value))
            .await
            .expect_err("WifiUpgrade must not be writable");
        assert_eq!(error_name(&err), UNKNOWN_PROPERTY);
    }
    assert!(daemon.get::<bool>("WifiUpgrade").await);
    assert!(daemon.get::<bool>("InsecureHotspotAllowed").await);
    assert_eq!(daemon.file("config/kuickshare/settings.json"), saved);
}

#[tokio::test]
async fn consent_requires_enable() {
    let daemon = Daemon::start("consent-needs-enable", None).await;

    let err = daemon
        .call("RequestWifiUpgrade", &(false, true))
        .await
        .expect_err("consent without the upgrade must be refused");
    assert!(err.to_string().contains("InvalidArgs"), "{err}");
    assert!(!daemon.get::<bool>("WifiUpgrade").await);
    assert!(!daemon.get::<bool>("InsecureHotspotAllowed").await);

    daemon
        .call("RequestWifiUpgrade", &(true, true))
        .await
        .unwrap();
    assert!(daemon.get::<bool>("WifiUpgrade").await);
    assert!(daemon.get::<bool>("InsecureHotspotAllowed").await);

    // Only the upgrade is saved: the consent never reaches a file.
    let saved: serde_json::Value =
        serde_json::from_str(&daemon.file("config/kuickshare/settings.json")).unwrap();
    assert_eq!(saved["wifi_upgrade"], true);
    assert!(
        !saved.to_string().contains("insecure"),
        "the consent must not be saved: {saved}"
    );
}

#[tokio::test]
async fn reset_clears_consent() {
    let daemon = Daemon::start("reset-consent", None).await;
    daemon
        .call("RequestWifiUpgrade", &(true, true))
        .await
        .unwrap();
    assert!(daemon.get::<bool>("InsecureHotspotAllowed").await);

    daemon.call("ResetSettings", &()).await.unwrap();

    assert!(!daemon.get::<bool>("InsecureHotspotAllowed").await);
    assert!(!daemon.get::<bool>("WifiUpgrade").await);
}

#[tokio::test]
async fn request_wifi_upgrade_disable_always_allowed() {
    let daemon = Daemon::start("disable-wifi", None).await;

    // Off while already off.
    daemon
        .call("RequestWifiUpgrade", &(false, false))
        .await
        .unwrap();
    assert!(!daemon.get::<bool>("WifiUpgrade").await);

    // Off takes the consent back.
    daemon
        .call("RequestWifiUpgrade", &(true, true))
        .await
        .unwrap();
    daemon
        .call("RequestWifiUpgrade", &(false, false))
        .await
        .unwrap();
    assert!(!daemon.get::<bool>("WifiUpgrade").await);
    assert!(!daemon.get::<bool>("InsecureHotspotAllowed").await);

    // On without consent leaves it off.
    daemon
        .call("RequestWifiUpgrade", &(true, false))
        .await
        .unwrap();
    assert!(daemon.get::<bool>("WifiUpgrade").await);
    assert!(!daemon.get::<bool>("InsecureHotspotAllowed").await);
}

// ---------------------------------------------------------------------------------------------
// Wi-Fi requirements (contract: dist/tmp/mandate/designs/p1a-requirements.md, 2(b)).
//
// The daemon runs against a second private dbus-daemon used as its system bus, with fake
// BlueZ / NetworkManager / firewalld / polkit services (`fake_services.rs`) that log every call.
// ---------------------------------------------------------------------------------------------

const REQUIREMENTS_BLOCKED: &str = "io.github.the_beper.KuickShare1.Error.RequirementsBlocked";
const UNKNOWN_METHOD: &str = "org.freedesktop.DBus.Error.UnknownMethod";
// zbus 6.11 answers a Set on a property without a setter with UnknownProperty, not PropertyReadOnly.
const UNKNOWN_PROPERTY: &str = "org.freedesktop.DBus.Error.UnknownProperty";
const STATUSES: [&str; 5] = ["ready", "warning", "blocked", "unknown", "checking"];
const CAPABILITY_STATUSES: [&str; 4] = ["available", "degraded", "unavailable", "unknown"];
const CATEGORIES: [&str; 4] = ["critical", "warning", "security", "info"];
const CAPABILITIES: [&str; 3] = ["sending", "receiving", "join_network"];

/// The only calls the probes may make, as logged by the fakes. The name queries
/// (NameHasOwner, ListActivatableNames) go to the bus daemon, and property reads (Get, GetAll)
/// are zbus's own: neither is logged. A polkit check is allowed only with flags 0.
const ALLOWED_CALLS: [&str; 6] = [
    "bluez:GetManagedObjects",
    "bluez:GetDiscoveryFilters",
    "nm:GetDevices",
    "nm:GetPermissions",
    "fw:getDefaultZone",
    "fw:getZones",
];

fn call_allowed(call: &str) -> bool {
    ALLOWED_CALLS.contains(&call) || call.starts_with("polkit:CheckAuthorization flags=0 ")
}

/// The calls that must never happen in a check or in a background read, whatever the allow-list says (for a clear message).
const FORBIDDEN_FRAGMENTS: [&str; 14] = [
    "AddAndActivateConnection",
    "ActivateConnection",
    "DeactivateConnection",
    "RequestScan",
    "StartDiscovery",
    "SetDiscoveryFilter",
    "RegisterAdvertisement",
    "RegisterApplication",
    "addPort",
    "removePort",
    "Update2",
    "Set Powered",
    "Set WirelessEnabled",
    "GetAccessPoints",
];

async fn requirements(daemon: &Daemon, force: bool) -> serde_json::Value {
    let reply = daemon
        .conn
        .call_method(Some(NAME), PATH, Some(IFACE), "WifiRequirements", &(force,))
        .await
        .expect("WifiRequirements must answer");
    let text: String = reply.body().deserialize().unwrap();
    assert!(text.len() <= 64 * 1024, "report is over 64 KiB");
    serde_json::from_str(&text).expect("the report is JSON")
}

fn row<'a>(report: &'a serde_json::Value, id: &str) -> &'a serde_json::Value {
    report["requirements"]
        .as_array()
        .expect("requirements is an array")
        .iter()
        .find(|r| r["id"] == id)
        .unwrap_or_else(|| panic!("no row {id} in {report}"))
}

fn status<'a>(report: &'a serde_json::Value, id: &str) -> &'a str {
    row(report, id)["status"].as_str().unwrap()
}

fn reason<'a>(report: &'a serde_json::Value, id: &str) -> &'a str {
    row(report, id)["reason_code"].as_str().unwrap()
}

fn capability<'a>(report: &'a serde_json::Value, name: &str) -> &'a str {
    report["capabilities"][name].as_str().unwrap()
}

fn error_name(err: &zbus::Error) -> String {
    match err {
        zbus::Error::MethodError(name, _, _) => name.to_string(),
        // A refused property write comes back as a standard error.
        zbus::Error::FDO(e) => zbus::DBusError::name(e.as_ref()).to_string(),
        other => panic!("not a D-Bus method error: {other}"),
    }
}

async fn try_set(daemon: &Daemon, property: &str, value: Variant<'_>) -> zbus::Result<()> {
    daemon
        .conn
        .call_method(
            Some(NAME),
            PATH,
            Some(PROPS),
            "Set",
            &(IFACE, property, value),
        )
        .await
        .map(|_| ())
}

fn saved_wifi_upgrade(daemon: &Daemon) -> bool {
    let text = daemon.file("config/kuickshare/settings.json");
    if text.is_empty() {
        return false;
    }
    serde_json::from_str::<serde_json::Value>(&text).unwrap()["wifi_upgrade"] == true
}

/// A system bus with no service at all: BlueZ and NetworkManager are proven absent, so sending
/// and receiving are both unavailable.
async fn both_blocked(name: &str) -> (FakeSystem, Daemon) {
    let system = FakeSystem::start(name, Config::empty()).await;
    let daemon = Daemon::start_system(name, &system).await;
    let report = requirements(&daemon, false).await;
    assert_eq!(capability(&report, "sending"), "unavailable", "{report}");
    assert_eq!(capability(&report, "receiving"), "unavailable", "{report}");
    (system, daemon)
}

#[tokio::test]
async fn method_exists_schema_v1() {
    let system = FakeSystem::start("req-schema", Config::healthy()).await;
    let daemon = Daemon::start_system("req-schema", &system).await;

    let xml = daemon
        .conn
        .call_method(
            Some(NAME),
            PATH,
            Some("org.freedesktop.DBus.Introspectable"),
            "Introspect",
            &(),
        )
        .await
        .unwrap()
        .body()
        .deserialize::<String>()
        .unwrap();
    assert!(xml.contains("name=\"WifiRequirements\""), "{xml}");
    assert!(xml.contains("name=\"WifiRequirementsChanged\""), "{xml}");

    let report = requirements(&daemon, false).await;
    assert_eq!(report["schema_version"], 1);
    assert!(report["generated_at_ms"].as_u64().unwrap() > 0);
    assert!(report["ttl_ms"].as_u64().unwrap() > 0);
    assert!(["flatpak", "appimage", "native"].contains(&report["packaging"].as_str().unwrap()));
    assert_eq!(report["core_version"], env!("CARGO_PKG_VERSION"));
    for name in CAPABILITIES {
        assert!(
            CAPABILITY_STATUSES.contains(&capability(&report, name)),
            "{name}: {report}"
        );
    }

    let rows = report["requirements"].as_array().unwrap();
    assert!(!rows.is_empty() && rows.len() <= 64, "{} rows", rows.len());
    let mut ids = std::collections::HashSet::new();
    for r in rows {
        let id = r["id"].as_str().unwrap();
        assert!(ids.insert(id), "duplicate id {id}");
        assert!(STATUSES.contains(&r["status"].as_str().unwrap()), "{r}");
        assert!(CATEGORIES.contains(&r["category"].as_str().unwrap()), "{r}");
        assert!(!r["reason_code"].as_str().unwrap().is_empty(), "{r}");
        for field in ["details", "verification"] {
            let text = r[field].as_str().unwrap();
            assert!(text.chars().count() <= 200, "{id}.{field} too long");
            assert!(
                !text.contains(['<', '>']) && !text.chars().any(char::is_control),
                "{id}.{field}: {text:?}"
            );
        }
        assert!(
            r["device"].is_null() || r["device"].as_str().unwrap().chars().count() <= 32,
            "{r}"
        );
        for a in r["affects"].as_array().unwrap() {
            assert!(CAPABILITIES.contains(&a.as_str().unwrap()), "{r}");
        }
    }

    // The healthy fakes: nothing the contract checks is blocked, so nothing is unavailable.
    for id in [
        "bluez.service",
        "bluez.adapter",
        "nm.service",
        "nm.device",
        "nm.managed",
        "nm.firmware",
    ] {
        assert_eq!(status(&report, id), "ready", "{id}: {report}");
        assert_eq!(reason(&report, id), "ok", "{id}");
    }
    for name in ["sending", "receiving"] {
        assert!(
            ["available", "degraded"].contains(&capability(&report, name)),
            "{name}: {report}"
        );
    }

    // `false` returns the cache while it is younger than the TTL.
    let again = requirements(&daemon, false).await;
    assert_eq!(again["generated_at_ms"], report["generated_at_ms"]);
    // `true` is accepted and has the same schema.
    assert_eq!(requirements(&daemon, true).await["schema_version"], 1);
}

#[tokio::test]
async fn no_system_bus_all_unknown() {
    // The default harness: the system bus path does not exist.
    let daemon = Daemon::start("req-no-bus", None).await;

    let report = requirements(&daemon, false).await;
    assert_eq!(report["schema_version"], 1);
    for name in CAPABILITIES {
        assert_eq!(capability(&report, name), "unknown", "{name}: {report}");
    }
    // An unreachable bus is not proof of anything: no BlueZ or NM row may be blocked.
    for r in report["requirements"].as_array().unwrap() {
        let id = r["id"].as_str().unwrap();
        if id.starts_with("bluez.") || id.starts_with("nm.") {
            assert_eq!(r["status"], "unknown", "{r}");
        }
    }
    assert_eq!(reason(&report, "bluez.service"), "bus_unreachable");
    assert_eq!(reason(&report, "nm.service"), "bus_unreachable");

    // Unknown never blocks the user: enabling is allowed.
    daemon
        .call("RequestWifiUpgrade", &(true, false))
        .await
        .unwrap();
    assert!(daemon.get::<bool>("WifiUpgrade").await);
}

#[tokio::test]
async fn partial_services() {
    // Only NetworkManager is there.
    let mut cfg = Config::healthy();
    cfg.bluez = None;
    cfg.firewalld = None;
    cfg.polkit = false;
    let system = FakeSystem::start("req-partial-nm", cfg).await;
    let daemon = Daemon::start_system("req-partial-nm", &system).await;
    let report = requirements(&daemon, false).await;
    assert_eq!(status(&report, "bluez.service"), "blocked", "{report}");
    assert_eq!(reason(&report, "bluez.service"), "not_running");
    assert_eq!(status(&report, "nm.service"), "ready");
    assert_eq!(capability(&report, "sending"), "unavailable");
    assert_eq!(capability(&report, "receiving"), "unavailable");
    // Joining a network does not use Bluetooth.
    assert!(
        ["available", "degraded"].contains(&capability(&report, "join_network")),
        "{report}"
    );
    // No firewalld is a warning for receiving, never a block.
    assert_eq!(status(&report, "firewall.integration"), "warning");
    assert_eq!(reason(&report, "firewall.integration"), "not_running");
    drop(daemon);
    drop(system);

    // Only BlueZ is there: NetworkManager is needed by all three.
    let mut cfg = Config::healthy();
    cfg.nm = None;
    let system = FakeSystem::start("req-partial-bluez", cfg).await;
    let daemon = Daemon::start_system("req-partial-bluez", &system).await;
    let report = requirements(&daemon, false).await;
    assert_eq!(status(&report, "bluez.service"), "ready");
    assert_eq!(status(&report, "nm.service"), "blocked", "{report}");
    assert_eq!(reason(&report, "nm.service"), "not_running");
    for name in CAPABILITIES {
        assert_eq!(capability(&report, name), "unavailable", "{name}: {report}");
    }
}

#[tokio::test]
async fn hanging_service_reply_under_7s() {
    let mut cfg = Config::healthy();
    cfg.hang = vec!["nm:GetDevices".into()];
    let system = FakeSystem::start("req-hang", cfg).await;
    let daemon = Daemon::start_system("req-hang", &system).await;

    let started = std::time::Instant::now();
    let report = tokio::time::timeout(Duration::from_secs(7), requirements(&daemon, false))
        .await
        .expect("the report must not wait for a service that never replies");
    assert!(started.elapsed() < Duration::from_secs(7));

    // The missing answer is Unknown (never Blocked), and says why.
    assert_eq!(status(&report, "nm.device"), "unknown", "{report}");
    assert_eq!(reason(&report, "nm.device"), "timeout");
    // The other groups are not delayed or spoiled by it.
    assert_eq!(status(&report, "bluez.service"), "ready");
    assert_eq!(capability(&report, "sending"), "unknown");
}

#[tokio::test]
async fn probes_only_call_allowlist() {
    let system = FakeSystem::start("req-allowlist", Config::healthy()).await;
    let daemon = Daemon::start_system("req-allowlist", &system).await;
    let before = system.snapshot();

    let mark = system.mark();
    requirements(&daemon, true).await;
    let calls = system.since(mark);

    // The probes did talk to the fakes...
    assert!(calls.iter().any(|c| c == "nm:GetDevices"), "{calls:?}");
    assert!(
        calls.iter().any(|c| c == "bluez:GetManagedObjects"),
        "{calls:?}"
    );
    // ...and only with the read-only calls of the contract.
    for call in &calls {
        for fragment in FORBIDDEN_FRAGMENTS {
            assert!(!call.contains(fragment), "forbidden call {call}");
        }
        assert!(
            call_allowed(call),
            "call outside the allow-list: {call} (all: {calls:?})"
        );
    }
    // No side effects.
    assert_eq!(system.snapshot(), before);
    assert!(!daemon.get::<bool>("WifiUpgrade").await);
    assert!(!daemon.get::<bool>("InsecureHotspotAllowed").await);
}

#[tokio::test]
async fn enable_rejected_both_blocked() {
    let (system, daemon) = both_blocked("req-reject").await;
    let before = system.snapshot();

    for body in [(true, false), (true, true)] {
        let err = daemon
            .call("RequestWifiUpgrade", &body)
            .await
            .expect_err("enabling must be refused when sending and receiving are both blocked");
        assert_eq!(error_name(&err), REQUIREMENTS_BLOCKED, "{body:?}");
    }
    // Nothing changed: not the setting, not the consent, not the file, not the fakes.
    assert!(!daemon.get::<bool>("WifiUpgrade").await);
    assert!(!daemon.get::<bool>("InsecureHotspotAllowed").await);
    assert!(!saved_wifi_upgrade(&daemon));
    assert_eq!(system.snapshot(), before);

    // Consent without enabling is still InvalidArgs, not the new error.
    let err = daemon
        .call("RequestWifiUpgrade", &(false, true))
        .await
        .unwrap_err();
    assert!(err.to_string().contains("InvalidArgs"), "{err}");
}

#[tokio::test]
async fn partial_allowed() {
    // The Wi-Fi chip has no AP mode: only receiving is blocked, sending still works.
    let mut cfg = Config::healthy();
    cfg.wifi_mut().wireless_caps &= !CAP_AP;
    let system = FakeSystem::start("req-partial-allowed", cfg).await;
    let daemon = Daemon::start_system("req-partial-allowed", &system).await;
    let report = requirements(&daemon, false).await;
    assert_eq!(capability(&report, "receiving"), "unavailable", "{report}");
    assert_ne!(capability(&report, "sending"), "unavailable", "{report}");
    assert_eq!(status(&report, "wifi.ap"), "blocked");
    assert_eq!(reason(&report, "wifi.ap"), "no_ap_mode");

    daemon
        .call("RequestWifiUpgrade", &(true, false))
        .await
        .unwrap();
    assert!(daemon.get::<bool>("WifiUpgrade").await);
    assert!(saved_wifi_upgrade(&daemon));
    assert!(!daemon.get::<bool>("InsecureHotspotAllowed").await);
}

#[tokio::test]
async fn disable_always_allowed() {
    let mut system = FakeSystem::start("req-disable", Config::healthy()).await;
    let daemon = Daemon::start_system("req-disable", &system).await;
    daemon
        .call("RequestWifiUpgrade", &(true, true))
        .await
        .unwrap();
    assert!(daemon.get::<bool>("WifiUpgrade").await);
    assert!(daemon.get::<bool>("InsecureHotspotAllowed").await);

    // Both services go away: everything is blocked now.
    system.stop_service(Service::Bluez).await;
    system.stop_service(Service::NetworkManager).await;

    // Already on: only the consent changes, the gate is not consulted (no trap).
    daemon
        .call("RequestWifiUpgrade", &(true, false))
        .await
        .unwrap();
    assert!(daemon.get::<bool>("WifiUpgrade").await);
    assert!(!daemon.get::<bool>("InsecureHotspotAllowed").await);

    // Turning off works, and revokes the consent.
    daemon
        .call("RequestWifiUpgrade", &(true, true))
        .await
        .unwrap();
    daemon
        .call("RequestWifiUpgrade", &(false, false))
        .await
        .unwrap();
    assert!(!daemon.get::<bool>("WifiUpgrade").await);
    assert!(!daemon.get::<bool>("InsecureHotspotAllowed").await);
    assert!(!saved_wifi_upgrade(&daemon));
    // Off while off.
    daemon
        .call("RequestWifiUpgrade", &(false, false))
        .await
        .unwrap();
    assert!(!daemon.get::<bool>("WifiUpgrade").await);
}

#[tokio::test]
async fn no_implicit_consent() {
    let system = FakeSystem::start("req-consent", Config::healthy()).await;
    let daemon = Daemon::start_system("req-consent", &system).await;
    let before = system.snapshot();
    assert!(!daemon.get::<bool>("InsecureHotspotAllowed").await);

    // A check, a refresh and the upgrade without the consent never grant it or touch the firewall.
    requirements(&daemon, true).await;
    assert!(!daemon.get::<bool>("InsecureHotspotAllowed").await);
    daemon
        .call("RequestWifiUpgrade", &(true, false))
        .await
        .unwrap();
    assert!(daemon.get::<bool>("WifiUpgrade").await);
    assert!(!daemon.get::<bool>("InsecureHotspotAllowed").await);
    requirements(&daemon, true).await;
    assert!(!daemon.get::<bool>("InsecureHotspotAllowed").await);

    let calls = system.log();
    assert!(calls.iter().all(|c| !c.contains("addPort")), "{calls:?}");
    assert!(
        calls
            .iter()
            .all(|c| !c.starts_with("polkit:") || c.contains("flags=0 ")),
        "{calls:?}"
    );
    assert_eq!(system.snapshot(), before);
}

#[tokio::test]
async fn changed_signal_on_name_owner() {
    use futures_util::StreamExt;

    let mut system = FakeSystem::start("req-signal", Config::healthy()).await;
    let daemon = Daemon::start_system("req-signal", &system).await;
    let rule = zbus::MatchRule::builder()
        .msg_type(zbus::message::Type::Signal)
        .interface(IFACE)
        .member("WifiRequirementsChanged")
        .build()
        .unwrap();
    let mut signals = zbus::MessageStream::for_match_rule(rule, &daemon.conn, None)
        .await
        .unwrap();

    // The first report is the baseline.
    let first = requirements(&daemon, false).await;
    assert_eq!(status(&first, "bluez.service"), "ready");

    // Bounded wait on the signal (the engine debounces 1.5 s and runs at most every 5 s).
    async fn until(
        signals: &mut zbus::MessageStream,
        wanted: impl Fn(&serde_json::Value) -> bool,
    ) -> serde_json::Value {
        tokio::time::timeout(Duration::from_secs(20), async {
            loop {
                let msg = signals
                    .next()
                    .await
                    .expect("stream ended")
                    .expect("bad message");
                let text: String = msg.body().deserialize().unwrap();
                let report: serde_json::Value = serde_json::from_str(&text).unwrap();
                if wanted(&report) {
                    return report;
                }
            }
        })
        .await
        .expect("no WifiRequirementsChanged with the expected content")
    }

    system.stop_service(Service::Bluez).await;
    let gone = until(&mut signals, |r| {
        row(r, "bluez.service")["status"] == "blocked"
    })
    .await;
    assert_eq!(reason(&gone, "bluez.service"), "not_running");
    assert_eq!(capability(&gone, "sending"), "unavailable");
    assert_eq!(capability(&gone, "receiving"), "unavailable");

    system.start_service(Service::Bluez).await;
    let back = until(&mut signals, |r| {
        row(r, "bluez.service")["status"] == "ready"
    })
    .await;
    assert_ne!(capability(&back, "sending"), "unavailable");
}

/// `LanReceive` once it is `state`: the daemon reads it in the background after it starts.
async fn lan_receive_in(daemon: &Daemon, state: &str) -> HashMap<String, String> {
    for _ in 0..100 {
        let lan: HashMap<String, String> = daemon.get("LanReceive").await;
        if lan.get("state").is_some_and(|s| s == state) {
            return lan;
        }
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    let lan: HashMap<String, String> = daemon.get("LanReceive").await;
    panic!("LanReceive is not {state}: {lan:?}");
}

#[tokio::test]
async fn the_lan_is_only_read_in_the_background() {
    let system = FakeSystem::start("lan-read", Config::on_lan()).await;
    let before = system.snapshot();
    let daemon = Daemon::start_system("lan-read", &system).await;
    let lan = lan_receive_in(&daemon, "undecided").await;
    let read = (
        lan["network"].as_str(),
        lan["uuid"].as_str(),
        lan["zone"].as_str(),
        lan["wired"].as_str(),
    );
    assert_eq!(read, ("Home", "uuid-home", "public", "false"));

    // A request for another network than the current one changes nothing either.
    let err = daemon
        .call("TrustNetwork", &("uuid-other", true))
        .await
        .unwrap_err();
    assert_eq!(
        error_name(&err),
        "io.github.the_beper.KuickShare1.Error.NetworkChanged"
    );

    let calls = system.log();
    assert!(
        calls.iter().any(|c| c == "fw:getZoneOfInterface"),
        "{calls:?}"
    );
    for call in &calls {
        for fragment in FORBIDDEN_FRAGMENTS {
            assert!(!call.contains(fragment), "write call {call}");
        }
        if call.starts_with("polkit:") {
            assert!(call_allowed(call), "a polkit check that may prompt: {call}");
        }
    }
    assert_eq!(system.snapshot(), before);
}

#[tokio::test]
async fn a_new_port_is_in_the_lan_state_when_its_write_returns() {
    let daemon = Daemon::start("lan-port", None).await;
    let port = std::net::TcpListener::bind(("0.0.0.0", 0))
        .unwrap()
        .local_addr()
        .unwrap()
        .port();
    daemon
        .set("StaticPort", Variant::from(u32::from(port)))
        .await;
    let lan: HashMap<String, String> = daemon.get("LanReceive").await;
    assert_eq!(lan["port"], port.to_string());
}

#[tokio::test]
async fn trusting_the_network_opens_the_ports_in_home_then_moves_the_network() {
    let system = FakeSystem::start("lan-trust", Config::on_lan()).await;
    let daemon = Daemon::start_system("lan-trust", &system).await;
    lan_receive_in(&daemon, "undecided").await;
    let mark = system.mark();

    daemon
        .call("TrustNetwork", &("uuid-home", true))
        .await
        .expect("TrustNetwork");

    // The random port was replaced with a fixed one.
    let port: u32 = daemon.get("StaticPort").await;
    assert!((29400..29450).contains(&port), "{port}");
    let writes: Vec<String> = system
        .since(mark)
        .into_iter()
        .filter(|c| {
            [
                "getZoneByName",
                "queryPort",
                "addPort",
                "removePort",
                "Update2",
            ]
            .iter()
            .any(|w| c.contains(*w))
        })
        .collect();
    assert_eq!(
        writes,
        [
            "fw:config.getZoneByName home".to_owned(),
            format!("fw:config.zone.queryPort home {port}/tcp"),
            "fw:config.getZoneByName home".to_owned(),
            format!("fw:config.zone.addPort home {port}/tcp"),
            format!("fw:addPort home {port}/tcp timeout=0"),
            "fw:config.getZoneByName home".to_owned(),
            "fw:config.zone.queryPort home 47891/tcp".to_owned(),
            "fw:config.getZoneByName home".to_owned(),
            "fw:config.zone.addPort home 47891/tcp".to_owned(),
            "fw:addPort home 47891/tcp timeout=0".to_owned(),
            "nm:Update2 flags=1 zone=home".to_owned(),
        ]
    );
    // Read again before the call returned, while firewalld still has the interface in the default zone.
    let lan: HashMap<String, String> = daemon.get("LanReceive").await;
    let port_text = port.to_string();
    let read = (
        lan["state"].as_str(),
        lan["zone"].as_str(),
        lan["port"].as_str(),
    );
    assert_eq!(read, ("undecided", "public", port_text.as_str()));
    // NetworkManager moves the interface after Update2 returned: only firewalld's signal tells the daemon.
    system.apply_profile_zones().await;
    let lan = lan_receive_in(&daemon, "open").await;
    assert_eq!(lan["zone"], "home");
    let settings: serde_json::Value =
        serde_json::from_str(&daemon.file("config/kuickshare/settings.json")).unwrap();
    assert_eq!(
        settings["firewall_rules"],
        serde_json::json!([
            {"zone": "home", "port": port},
            {"zone": "home", "port": 47891}
        ])
    );

    // A random port again: the rules KuickShare added go, from both layers, in a task after the write returned.
    let mark = system.mark();
    daemon.set("StaticPort", Variant::from(0u32)).await;
    let expected = [
        format!("fw:config.zone.removePort home {port}/tcp"),
        format!("fw:removePort home {port}/tcp"),
        "fw:config.zone.removePort home 47891/tcp".to_owned(),
        "fw:removePort home 47891/tcp".to_owned(),
    ];
    // Each record goes after its rule, so the file is the last to change.
    let records = || {
        serde_json::from_str::<serde_json::Value>(&daemon.file("config/kuickshare/settings.json"))
            .unwrap()["firewall_rules"]
            .clone()
    };
    let done = || {
        let calls = system.since(mark);
        expected.iter().all(|e| calls.contains(e)) && records() == serde_json::json!([])
    };
    let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
    while !done() && tokio::time::Instant::now() < deadline {
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    assert!(done(), "{:?} {}", system.since(mark), records());
}

/// Rules recorded by an earlier run whose removal failed: the port is random again, so both have to go.
const LEFT_RULES: &str =
    r#"{"firewall_rules": [{"zone": "home", "port": 29401}, {"zone": "home", "port": 47891}]}"#;

#[tokio::test]
async fn at_start_rules_left_open_are_removed_when_nothing_would_ask() {
    let system = FakeSystem::start("lan-start-ok", Config::on_lan()).await;
    let daemon = Daemon::start_system_with("lan-start-ok", &system, LEFT_RULES).await;
    let expected = [
        "fw:config.zone.removePort home 29401/tcp",
        "fw:removePort home 29401/tcp",
        "fw:config.zone.removePort home 47891/tcp",
        "fw:removePort home 47891/tcp",
    ];
    let records = || {
        serde_json::from_str::<serde_json::Value>(&daemon.file("config/kuickshare/settings.json"))
            .unwrap()["firewall_rules"]
            .clone()
    };
    let done = || {
        let calls = system.log();
        expected.iter().all(|e| calls.iter().any(|c| c == e)) && records() == serde_json::json!([])
    };
    let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
    while !done() && tokio::time::Instant::now() < deadline {
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    assert!(done(), "{:?} {}", system.log(), records());
    for call in system.log() {
        if call.starts_with("polkit:") {
            assert!(
                call_allowed(&call),
                "a polkit check that may prompt: {call}"
            );
        }
    }
}

#[tokio::test]
async fn at_start_rules_left_open_wait_when_a_change_would_ask() {
    let mut cfg = Config::on_lan();
    cfg.polkit_challenge = vec!["org.fedoraproject.FirewallD1.config".into()];
    let system = FakeSystem::start("lan-start-ask", cfg).await;
    let daemon = Daemon::start_system_with("lan-start-ask", &system, LEFT_RULES).await;
    lan_receive_in(&daemon, "undecided").await;
    let asked = |calls: &[String]| {
        calls
            .iter()
            .any(|c| c.ends_with("action=org.fedoraproject.FirewallD1.config"))
    };
    let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
    while !asked(&system.log()) && tokio::time::Instant::now() < deadline {
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    // A moment for a write that would wrongly follow the refused check.
    tokio::time::sleep(Duration::from_millis(500)).await;
    let calls = system.log();
    assert!(asked(&calls), "{calls:?}");
    for call in &calls {
        for fragment in FORBIDDEN_FRAGMENTS {
            assert!(!call.contains(fragment), "write call {call}");
        }
        if call.starts_with("polkit:") {
            assert!(call_allowed(call), "a polkit check that may prompt: {call}");
        }
    }
    let settings: serde_json::Value =
        serde_json::from_str(&daemon.file("config/kuickshare/settings.json")).unwrap();
    assert_eq!(
        settings["firewall_rules"],
        serde_json::json!([{"zone": "home", "port": 29401}, {"zone": "home", "port": 47891}])
    );
}

const XML_FILE: &str = concat!(
    env!("CARGO_MANIFEST_DIR"),
    "/src/core/io.github.the_beper.KuickShare1.xml"
);
// The same command is in CONTRIBUTING.md (Code style).
const UPDATE_XML: &str = "build/build-env.sh env KUICKSHARE_UPDATE_DBUS_XML=1 cargo test --test dbus_api the_interface_matches_its_committed_xml";
const XML_HEADER: &str = r#"<!DOCTYPE node PUBLIC "-//freedesktop//DTD D-BUS Object Introspection 1.0//EN"
 "http://www.freedesktop.org/standards/dbus/1.0/introspect.dtd">
<node>
"#;

/// The committed form of an Introspect reply: our interface only, without zbus's doc comments.
/// zbus writes one element or comment delimiter per line, which is what this reads.
fn interface_xml(introspection: &str) -> String {
    let start = format!("<interface name=\"{IFACE}\"");
    let mut lines = introspection
        .lines()
        .skip_while(|line| !line.trim().starts_with(&start));
    assert!(
        lines.clone().next().is_some(),
        "no {IFACE} interface in:\n{introspection}"
    );
    let mut xml = String::from(XML_HEADER);
    let mut in_comment = false;
    let mut closed = false;
    for line in lines.by_ref() {
        let text = line.trim();
        in_comment |= text.starts_with("<!--");
        if in_comment {
            in_comment = !text.ends_with("-->");
            continue;
        }
        xml.push_str(line);
        xml.push('\n');
        if text == "</interface>" {
            closed = true;
            break;
        }
    }
    assert!(closed, "{IFACE} is never closed in:\n{introspection}");
    xml.push_str("</node>\n");
    xml
}

/// The lines of `xml`, trimmed and without the blank ones, so that indentation does not matter.
fn xml_lines(xml: &str) -> Vec<&str> {
    xml.lines()
        .map(str::trim)
        .filter(|line| !line.is_empty())
        .collect()
}

#[tokio::test]
async fn the_interface_matches_its_committed_xml() {
    let daemon = Daemon::start("introspection", None).await;
    let reply = daemon
        .conn
        .call_method(
            Some(NAME),
            PATH,
            Some("org.freedesktop.DBus.Introspectable"),
            "Introspect",
            &(),
        )
        .await
        .unwrap()
        .body()
        .deserialize::<String>()
        .unwrap();
    let live = interface_xml(&reply);
    let update = std::env::var("KUICKSHARE_UPDATE_DBUS_XML").is_ok_and(|v| v == "1");

    let committed = match fs::read_to_string(XML_FILE) {
        Ok(xml) => xml,
        Err(_) if update => return write_xml(&live),
        Err(err) => panic!("cannot read {XML_FILE}: {err}\nCreate it with: {UPDATE_XML}"),
    };
    let (want, got) = (xml_lines(&committed), xml_lines(&live));
    if want == got {
        return;
    }
    if update {
        return write_xml(&live);
    }
    let at = want
        .iter()
        .zip(&got)
        .position(|(a, b)| a != b)
        .unwrap_or(want.len().min(got.len()));
    let end = "(end of file)";
    panic!(
        "the interface no longer matches {XML_FILE}\ncompared line {} (blank lines and indentation ignored):\n  committed: {}\n  live:      {}\nIf the change is intended, update the file with: {UPDATE_XML}",
        at + 1,
        want.get(at).unwrap_or(&end),
        got.get(at).unwrap_or(&end)
    );
}

fn write_xml(xml: &str) {
    fs::write(XML_FILE, xml).unwrap_or_else(|err| panic!("cannot write {XML_FILE}: {err}"));
    eprintln!("wrote {XML_FILE}: review it with git diff");
}

#[test]
#[should_panic(expected = "no io.github.the_beper.KuickShare1 interface")]
fn the_committed_form_needs_the_interface() {
    interface_xml(
        "<node>\n  <interface name=\"org.freedesktop.DBus.Peer\">\n  </interface>\n</node>\n",
    );
}

#[test]
#[should_panic(expected = "is never closed")]
fn the_committed_form_needs_the_interface_closed() {
    interface_xml(
        "<node>\n  <interface name=\"io.github.the_beper.KuickShare1\">\n    <method name=\"Quit\">\n",
    );
}

#[test]
fn the_committed_form_drops_docs_and_other_interfaces() {
    let reply = r#"
<!DOCTYPE node PUBLIC "-//freedesktop//DTD D-BUS Object Introspection 1.0//EN"
 "http://www.freedesktop.org/standards/dbus/1.0/introspect.dtd">
<node>
  <interface name="org.freedesktop.DBus.Peer">
    <method name="Ping"/>
  </interface>
  <interface name="io.github.the_beper.KuickShare1">
    <!--
     Sends the files.

     More text.
     -->
    <method name="SendFiles">
      <arg type="s" direction="in"/>
      <arg type="as" direction="in"/>
    </method>
    <!-- One line. -->
    <property name="Visible" type="b" access="readwrite">
      <annotation name="org.freedesktop.DBus.Property.EmitsChangedSignal" value="true"/>
    </property>
    <signal name="TrustedChanged">
    </signal>
  </interface>
  <node name="x"/>
</node>
"#;
    let expected = r#"<!DOCTYPE node PUBLIC "-//freedesktop//DTD D-BUS Object Introspection 1.0//EN"
 "http://www.freedesktop.org/standards/dbus/1.0/introspect.dtd">
<node>
  <interface name="io.github.the_beper.KuickShare1">
    <method name="SendFiles">
      <arg type="s" direction="in"/>
      <arg type="as" direction="in"/>
    </method>
    <property name="Visible" type="b" access="readwrite">
      <annotation name="org.freedesktop.DBus.Property.EmitsChangedSignal" value="true"/>
    </property>
    <signal name="TrustedChanged">
    </signal>
  </interface>
</node>
"#;
    assert_eq!(interface_xml(reply), expected);
}
