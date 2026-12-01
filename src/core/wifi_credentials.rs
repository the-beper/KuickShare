//! Wi-Fi credentials received from a phone, kept in memory only so the user can join the network.
//!
//! The password never reaches a D-Bus signal or property, the history, the settings or a log
//! (`Debug` of everything here is redacted). An entry is dropped after a successful join, when its
//! transfer is declined or cancelled, after `TTL`, and when the oldest of `MAX_ENTRIES` is pushed
//! out; a restart of the daemon forgets them all.

use std::{
    collections::HashMap,
    fmt, io,
    sync::{Arc, Mutex},
    time::{Duration, Instant},
};

use rqs_lib::{TransferState, hdl::info::TransferPayload};

use crate::{
    app::Core,
    i18n::i18n,
    link::{SavedSecurity, Secret},
};

pub const TTL: Duration = Duration::from_secs(600);
pub const MAX_ENTRIES: usize = 8;

/// The security types a received network can have; `Unsupported` (WEP, unknown) cannot be joined.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Security {
    Open,
    WpaPsk,
    /// WPA3-SAE; a newer Android may report a network this way.
    Sae,
    Unsupported,
}

#[derive(Clone)]
pub struct Credentials {
    pub ssid: String,
    pub security: Security,
    password: Secret,
}

impl Credentials {
    /// The key to join with: `None` for an open network. `Store::get` never returns a WPA or SAE
    /// network without a key.
    pub fn psk(&self) -> Option<&str> {
        matches!(self.security, Security::WpaPsk | Security::Sae)
            .then_some(self.password.0.as_str())
    }

    /// The authentication to save the profile with; `None` for a type that cannot be joined
    /// (`Store::get` never returns those).
    pub fn saved_security(&self) -> Option<SavedSecurity> {
        match self.security {
            Security::Open => Some(SavedSecurity::Open),
            Security::WpaPsk => Some(SavedSecurity::WpaPsk),
            Security::Sae => Some(SavedSecurity::Sae),
            Security::Unsupported => None,
        }
    }
}

impl fmt::Debug for Credentials {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("Credentials")
            .field("ssid", &self.ssid)
            .field("security", &self.security)
            .field("password", &"<redacted>")
            .finish()
    }
}

/// Why a stored network cannot be joined. The messages are shown to the user and never quote the
/// password.
#[derive(Debug, PartialEq, Eq)]
pub enum Error {
    /// No such transfer, or its credentials expired or were already used.
    Unknown,
    /// A WPA/WPA2/WPA3 network arrived without a usable password (a broken or empty payload).
    NoPassword,
    Unsupported,
}

impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&match self {
            Self::Unknown => {
                i18n!(
                    "These Wi-Fi details are no longer available. Ask the sender to send them again"
                )
            }
            Self::NoPassword => {
                i18n!(
                    "These Wi-Fi details arrived without the password. Ask the sender to send them again"
                )
            }
            Self::Unsupported => {
                i18n!(
                    "The security type of this network is not supported. Connect to it in the network settings instead"
                )
            }
        })
    }
}

/// Why joining a received network failed, in words for the user (`text`). The cause behind a
/// `Failed` goes to the log only: NetworkManager's own messages carry reason codes and may name
/// the network.
#[derive(Debug, PartialEq, Eq)]
pub enum JoinError {
    /// A transfer is running; joining would drop the connection it uses.
    Busy,
    /// The shared Wi-Fi link is in use: the temporary link of a transfer, or another join.
    LinkBusy,
    Credentials(Error),
    NoWifiDevice,
    /// The name or the key cannot be used for a saved connection.
    NotJoinable,
    /// NetworkManager could not connect (out of range, wrong key, timeout, not running, ...).
    Failed,
}

impl JoinError {
    pub fn text(&self) -> String {
        match self {
            Self::Busy => i18n!("Wait for the current transfer to finish before joining a network"),
            Self::LinkBusy => {
                i18n!(
                    "Another Wi-Fi connection is being set up. Wait for it to finish, then try again"
                )
            }
            Self::Credentials(e) => e.to_string(),
            Self::NoWifiDevice => {
                i18n!("No Wi-Fi adapter was found. Plug in a Wi-Fi adapter and try again")
            }
            Self::NotJoinable => i18n!(
                "KuickShare does not accept the name or password of this network. Connect to it in the network settings instead"
            ),
            Self::Failed => {
                i18n!(
                    "The connection failed. Check that the network is in range and Wi-Fi is on, then try again"
                )
            }
        }
    }

    /// Maps an error of `NmLink::join_saved` by its kind: `WouldBlock` (the shared link is busy:
    /// a transfer's temporary link or another join), `InvalidInput` (name or key refused before
    /// anything was touched), `NotFound` (no Wi-Fi device). Every other error is a failure of
    /// NetworkManager itself.
    pub fn from_link(e: &io::Error) -> Self {
        match e.kind() {
            io::ErrorKind::WouldBlock => Self::LinkBusy,
            io::ErrorKind::InvalidInput => Self::NotJoinable,
            io::ErrorKind::NotFound => Self::NoWifiDevice,
            _ => Self::Failed,
        }
    }
}

impl From<Error> for JoinError {
    fn from(e: Error) -> Self {
        Self::Credentials(e)
    }
}

/// Joins the network received in the finished transfer `id` as a saved connection and forgets its
/// password on success; returns the network name. A failure leaves the credentials stored, so
/// the transfer's Join network button still works. The `Core` lock is held only to take what the
/// join needs, never across the NetworkManager call.
pub async fn join_received(core: &tokio::sync::Mutex<Core>, id: &str) -> Result<String, JoinError> {
    let parts = core.lock().await.wifi_join_parts();
    let (nm, store) = parts?;
    let wifi = store.lock().unwrap().get(id, Instant::now())?;
    let security = wifi
        .saved_security()
        .ok_or(JoinError::Credentials(Error::Unsupported))?;
    nm.join_saved(&wifi.ssid, security, wifi.psk())
        .await
        .map_err(|e| {
            tracing::info!("could not join a received Wi-Fi network ({:?})", e.kind());
            // NetworkManager's text may name the network: only at debug level.
            tracing::debug!("could not join a received Wi-Fi network: {e}");
            JoinError::from_link(&e)
        })?;
    store.lock().unwrap().remove(id);
    tracing::info!("joined a Wi-Fi network received from a phone");
    Ok(wifi.ssid)
}

#[derive(Default)]
pub struct Store {
    entries: HashMap<String, (Instant, Credentials)>,
}

pub type Shared = Arc<Mutex<Store>>;

impl Store {
    /// Remembers the credentials of a finished transfer; any other payload is ignored. Returns
    /// whether something was stored. WEP and unknown types are kept without their password so that
    /// a join can say why it fails.
    pub fn insert(&mut self, id: &str, payload: &TransferPayload, now: Instant) -> bool {
        use rqs_lib::sharing_nearby::wifi_credentials_metadata::SecurityType;
        let TransferPayload::Wifi {
            ssid,
            password,
            security_type,
        } = payload
        else {
            return false;
        };
        let (security, password) = match security_type {
            SecurityType::Open => (Security::Open, String::new()),
            SecurityType::WpaPsk => (Security::WpaPsk, password.clone()),
            SecurityType::Sae => (Security::Sae, password.clone()),
            SecurityType::Wep | SecurityType::UnknownSecurityType => {
                (Security::Unsupported, String::new())
            }
        };
        self.prune(now);
        while self.entries.len() >= MAX_ENTRIES && !self.entries.contains_key(id) {
            let Some(oldest) = self
                .entries
                .iter()
                .min_by_key(|(_, (at, _))| *at)
                .map(|(id, _)| id.clone())
            else {
                break;
            };
            self.entries.remove(&oldest);
        }
        self.entries.insert(
            id.to_owned(),
            (
                now,
                Credentials {
                    ssid: ssid.clone(),
                    security,
                    password: Secret(password),
                },
            ),
        );
        true
    }

    /// Applies a transfer event: an inbound transfer that finished with a Wi-Fi payload is stored
    /// (returns `true`); a rejected or cancelled one is forgotten. `Disconnected` follows
    /// `Finished` and changes nothing.
    pub fn on_event(
        &mut self,
        id: &str,
        state: &TransferState,
        inbound: bool,
        payload: Option<&TransferPayload>,
        now: Instant,
    ) -> bool {
        match state {
            TransferState::Finished if inbound => {
                payload.is_some_and(|payload| self.insert(id, payload, now))
            }
            TransferState::Rejected | TransferState::Cancelled => {
                self.remove(id);
                false
            }
            _ => false,
        }
    }

    /// The credentials of a transfer that can be joined; they stay stored until `remove`.
    pub fn get(&mut self, id: &str, now: Instant) -> Result<Credentials, Error> {
        self.prune(now);
        let (_, credentials) = self.entries.get(id).ok_or(Error::Unknown)?;
        match credentials.security {
            Security::Unsupported => Err(Error::Unsupported),
            Security::WpaPsk | Security::Sae if credentials.password.0.is_empty() => {
                Err(Error::NoPassword)
            }
            Security::Open | Security::WpaPsk | Security::Sae => Ok(credentials.clone()),
        }
    }

    pub fn remove(&mut self, id: &str) {
        self.entries.remove(id);
    }

    pub fn clear(&mut self) {
        self.entries.clear();
    }

    /// Drops the entries older than `TTL`.
    pub fn prune(&mut self, now: Instant) {
        self.entries
            .retain(|_, (at, _)| now.saturating_duration_since(*at) < TTL);
    }

    #[cfg(test)]
    fn len(&self) -> usize {
        self.entries.len()
    }
}

#[cfg(test)]
mod tests {
    use rqs_lib::sharing_nearby::wifi_credentials_metadata::SecurityType;

    use super::*;

    fn wifi(ssid: &str, security_type: SecurityType) -> TransferPayload {
        wifi_with(ssid, "hunter2-secret", security_type)
    }

    fn wifi_with(ssid: &str, password: &str, security_type: SecurityType) -> TransferPayload {
        TransferPayload::Wifi {
            ssid: ssid.into(),
            password: password.into(),
            security_type,
        }
    }

    #[test]
    fn stores_and_returns_wpa_wpa3_and_open_networks() {
        let (mut store, now) = (Store::default(), Instant::now());
        assert!(store.insert("a", &wifi("Home", SecurityType::WpaPsk), now));
        assert!(store.insert("b", &wifi("Cafe", SecurityType::Open), now));
        assert!(store.insert("c", &wifi("Wpa3", SecurityType::Sae), now));
        let home = store.get("a", now).unwrap();
        assert_eq!(
            (home.ssid.as_str(), home.psk()),
            ("Home", Some("hunter2-secret"))
        );
        assert_eq!(home.saved_security(), Some(SavedSecurity::WpaPsk));
        let cafe = store.get("b", now).unwrap();
        assert_eq!((cafe.ssid.as_str(), cafe.psk()), ("Cafe", None));
        assert_eq!(cafe.saved_security(), Some(SavedSecurity::Open));
        let wpa3 = store.get("c", now).unwrap();
        assert_eq!(
            (wpa3.ssid.as_str(), wpa3.psk()),
            ("Wpa3", Some("hunter2-secret"))
        );
        assert_eq!(wpa3.saved_security(), Some(SavedSecurity::Sae));
        // Reading does not consume.
        assert!(store.get("a", now).is_ok());
        assert_eq!(store.get("nope", now).unwrap_err(), Error::Unknown);
    }

    #[test]
    fn a_missing_password_is_reported_clearly_and_never_joined() {
        let (mut store, now) = (Store::default(), Instant::now());
        for kind in [SecurityType::WpaPsk, SecurityType::Sae] {
            store.insert("a", &wifi_with("Home", "", kind), now);
            let e = store.get("a", now).unwrap_err();
            assert_eq!(e, Error::NoPassword);
            assert!(e.to_string().contains("password"), "{e}");
            assert_eq!(store.entries["a"].1.password.0, "");
        }
    }

    #[test]
    fn ignores_other_payloads() {
        let (mut store, now) = (Store::default(), Instant::now());
        assert!(!store.insert("a", &TransferPayload::Text("x".into()), now));
        assert_eq!(store.len(), 0);
    }

    #[test]
    fn wep_and_unknown_are_rejected_and_their_password_is_not_kept() {
        let (mut store, now) = (Store::default(), Instant::now());
        for kind in [SecurityType::Wep, SecurityType::UnknownSecurityType] {
            store.insert("a", &wifi("Old", kind), now);
            let e = store.get("a", now).unwrap_err();
            assert_eq!(e, Error::Unsupported);
            assert!(!e.to_string().contains("hunter2-secret"));
            assert_eq!(store.entries["a"].1.password.0, "");
            assert_eq!(store.entries["a"].1.saved_security(), None);
        }
    }

    #[test]
    fn entries_expire_after_the_ttl() {
        let (mut store, now) = (Store::default(), Instant::now());
        store.insert("a", &wifi("Home", SecurityType::WpaPsk), now);
        assert!(store.get("a", now + TTL - Duration::from_secs(1)).is_ok());
        assert_eq!(store.get("a", now + TTL).unwrap_err(), Error::Unknown);
        assert_eq!(store.len(), 0);
        store.insert("b", &wifi("Home", SecurityType::WpaPsk), now);
        store.prune(now + TTL);
        assert_eq!(store.len(), 0);
    }

    #[test]
    fn the_oldest_entry_is_pushed_out_at_the_bound() {
        let (mut store, now) = (Store::default(), Instant::now());
        for i in 0..MAX_ENTRIES + 3 {
            let at = now + Duration::from_secs(i as u64);
            store.insert(&format!("t{i}"), &wifi("Home", SecurityType::WpaPsk), at);
            assert!(store.len() <= MAX_ENTRIES);
        }
        let end = now + Duration::from_secs(20);
        assert_eq!(store.get("t0", end).unwrap_err(), Error::Unknown);
        assert_eq!(store.get("t2", end).unwrap_err(), Error::Unknown);
        assert!(store.get("t3", end).is_ok());
        assert!(store.get(&format!("t{}", MAX_ENTRIES + 2), end).is_ok());
        // Replacing an entry does not push another one out.
        store.insert("t3", &wifi("Home", SecurityType::WpaPsk), end);
        assert_eq!(store.len(), MAX_ENTRIES);
    }

    #[test]
    fn events_store_on_finished_inbound_and_forget_on_rejected_or_cancelled() {
        let (mut store, now) = (Store::default(), Instant::now());
        let p = wifi("Home", SecurityType::WpaPsk);
        let event = |store: &mut Store, state, inbound, payload| {
            store.on_event("a", &state, inbound, payload, now)
        };
        assert!(!event(&mut store, TransferState::Finished, false, Some(&p)));
        assert!(!event(&mut store, TransferState::Finished, true, None));
        assert!(!event(
            &mut store,
            TransferState::ReceivingFiles,
            true,
            Some(&p)
        ));
        assert_eq!(store.len(), 0);
        assert!(event(&mut store, TransferState::Finished, true, Some(&p)));
        // The Disconnected that follows keeps it.
        assert!(!event(
            &mut store,
            TransferState::Disconnected,
            true,
            Some(&p)
        ));
        assert!(store.get("a", now).is_ok());
        for gone in [TransferState::Rejected, TransferState::Cancelled] {
            event(&mut store, TransferState::Finished, true, Some(&p));
            event(&mut store, gone, true, None);
            assert_eq!(store.get("a", now).unwrap_err(), Error::Unknown);
        }
    }

    #[test]
    fn remove_and_clear_forget_entries() {
        let (mut store, now) = (Store::default(), Instant::now());
        store.insert("a", &wifi("Home", SecurityType::WpaPsk), now);
        store.insert("b", &wifi("Home", SecurityType::WpaPsk), now);
        store.remove("a");
        assert_eq!(store.get("a", now).unwrap_err(), Error::Unknown);
        assert!(store.get("b", now).is_ok());
        store.clear();
        assert_eq!(store.len(), 0);
    }

    #[test]
    fn debug_does_not_show_the_password() {
        let (mut store, now) = (Store::default(), Instant::now());
        store.insert("a", &wifi("Home", SecurityType::WpaPsk), now);
        let credentials = store.get("a", now).unwrap();
        let shown = format!(
            "{credentials:?} {:?} {:#?}",
            Some(&credentials),
            wifi("Home", SecurityType::WpaPsk)
        );
        assert!(!shown.contains("hunter2-secret"));
        assert!(shown.contains("Home") && shown.contains("redacted"));
    }

    #[test]
    fn join_errors_come_from_io_kinds() {
        let kind = |kind| JoinError::from_link(&io::Error::new(kind, "x"));
        // What `join_saved` returns: the link is busy, a name or key refused before any
        // change, no Wi-Fi device; the rest is NetworkManager (which `io_err` makes `Other`).
        assert_eq!(kind(io::ErrorKind::WouldBlock), JoinError::LinkBusy);
        assert_eq!(kind(io::ErrorKind::InvalidInput), JoinError::NotJoinable);
        assert_eq!(kind(io::ErrorKind::NotFound), JoinError::NoWifiDevice);
        for other in [
            io::ErrorKind::Other,
            io::ErrorKind::TimedOut,
            io::ErrorKind::PermissionDenied,
        ] {
            assert_eq!(kind(other), JoinError::Failed);
        }
        assert_eq!(
            JoinError::from(Error::NoPassword),
            JoinError::Credentials(Error::NoPassword)
        );
    }

    #[test]
    fn join_texts_never_quote_the_cause() {
        let cause = "NetworkManager: connection was deactivated (NetworkManager reason code 7) \
                     for Home with hunter2-secret: activation timed out";
        let mut errors = vec![
            JoinError::Busy,
            JoinError::Credentials(Error::Unknown),
            JoinError::Credentials(Error::NoPassword),
            JoinError::Credentials(Error::Unsupported),
        ];
        for kind in [
            io::ErrorKind::WouldBlock,
            io::ErrorKind::InvalidInput,
            io::ErrorKind::NotFound,
            io::ErrorKind::Other,
        ] {
            errors.push(JoinError::from_link(&io::Error::new(kind, cause)));
        }
        for e in errors {
            let text = e.text();
            assert!(!text.is_empty(), "{e:?}");
            for quoted in [
                "reason code",
                "NetworkManager",
                "Home",
                "hunter2",
                "timed out",
            ] {
                assert!(!text.contains(quoted), "{e:?} says {text:?}");
            }
        }
    }
}
