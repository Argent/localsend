//! The JSON messages exchanged with the Swift app.

use serde::{Deserialize, Serialize};
use std::net::Ipv4Addr;
use std::path::PathBuf;

#[derive(Clone, Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Config {
    pub alias: String,
    pub device_model: Option<String>,
    /// `desktop` when it is not given.
    #[serde(default)]
    pub device_type: Option<String>,
    pub identity: StoredIdentity,
    /// Where received files are saved.
    pub destination: PathBuf,
    /// Preferred port of the HTTP server. The next free one is used when it is taken.
    pub port: u16,
    /// The UDP port of the multicast discovery.
    #[serde(default = "default_discovery_port")]
    pub discovery_port: u16,
    pub pin: Option<String>,
    /// Addresses to probe at start, e.g. those of the favorites.
    #[serde(default)]
    pub known_hosts: Vec<KnownHost>,
    /// Whether the network may be searched address by address when multicast
    /// finds nothing.
    #[serde(default = "yes")]
    pub scan: bool,
    #[serde(default)]
    pub multicast_group: Option<Ipv4Addr>,
    /// When set, only network interfaces with one of these addresses are used.
    #[serde(default)]
    pub network_whitelist: Option<Vec<String>>,
    #[serde(default)]
    pub network_blacklist: Option<Vec<String>>,
    /// What browsers can do at the address of this device. Browsers do not
    /// accept the certificate, so nothing is encrypted while this is set.
    #[serde(default)]
    pub link: Option<Link>,
}

#[derive(Clone, Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct StoredIdentity {
    pub certificate: String,
    pub private_key: String,
}

#[derive(Clone, Debug, Deserialize)]
#[serde(tag = "mode", rename_all = "camelCase")]
pub enum Link {
    /// Browsers can download these files and folders.
    Share { paths: Vec<PathBuf> },
    /// Browsers can upload files, which arrive like any other transfer.
    Receive,
}

fn yes() -> bool {
    true
}

fn default_discovery_port() -> u16 {
    localsend::multicast::DEFAULT_PORT
}

#[derive(Clone, Debug, Deserialize)]
pub struct KnownHost {
    pub host: String,
    pub port: u16,
    pub https: bool,
}

#[derive(Debug, Deserialize)]
#[serde(
    tag = "type",
    rename_all = "camelCase",
    rename_all_fields = "camelCase"
)]
pub enum Command {
    /// Announce this device and check which devices are still there.
    Refresh,
    /// Whether devices are periodically re-checked (the window is visible).
    SetActive {
        active: bool,
    },
    /// Look for a device at an address the user typed.
    Probe {
        id: String,
        host: String,
        port: Option<u16>,
    },
    Send {
        id: String,
        fingerprint: String,
        items: Vec<Item>,
        pin: Option<String>,
    },
    CancelSend {
        id: String,
    },
    /// `accept` lists the accepted file IDs; `null` declines.
    Answer {
        session_id: String,
        accept: Option<Vec<String>>,
    },
    CancelReceive {
        session_id: String,
    },
    SetDestination {
        path: PathBuf,
    },
    /// Whether a browser may download the shared files.
    AnswerLink {
        session_id: String,
        accept: bool,
    },
}

#[derive(Clone, Debug, Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase")]
pub enum Item {
    File { path: PathBuf },
    Text { text: String },
}

#[derive(Debug, Serialize)]
#[serde(
    tag = "type",
    rename_all = "camelCase",
    rename_all_fields = "camelCase"
)]
pub enum Event {
    Started {
        port: u16,
        fingerprint: String,
        addresses: Vec<String>,
        multicast_error: Option<String>,
    },
    /// The engine could not start.
    Failed {
        error: String,
    },
    /// The engine can no longer receive or discover; it must be restarted.
    Broken {
        error: String,
    },
    Devices {
        devices: Vec<Device>,
    },
    Probed {
        id: String,
        fingerprint: Option<String>,
        error: Option<String>,
    },
    Incoming(Incoming),
    IncomingAborted {
        session_id: String,
    },
    /// A browser opened the link to shared files.
    LinkRequest {
        session_id: String,
        ip: String,
        user_agent: Option<String>,
    },
    ReceiveProgress {
        session_id: String,
        received_bytes: u64,
        total_bytes: u64,
        finished_files: usize,
        total_files: usize,
    },
    ReceiveEnded {
        session_id: String,
        outcome: ReceiveOutcome,
        /// The files and folders that arrived, directly inside the destination.
        paths: Vec<PathBuf>,
        finished_files: usize,
        failed_files: usize,
        error: Option<String>,
    },
    /// The receiver was reached and is now deciding.
    SendWaiting {
        id: String,
        total_bytes: u64,
        total_files: usize,
    },
    SendProgress {
        id: String,
        sent_bytes: u64,
        total_bytes: u64,
        finished_files: usize,
        total_files: usize,
    },
    SendEnded {
        id: String,
        outcome: SendOutcome,
        error: Option<String>,
    },
}

#[derive(Clone, Debug, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Device {
    pub fingerprint: String,
    pub alias: String,
    pub model: Option<String>,
    pub kind: &'static str,
    pub host: Option<String>,
    pub port: Option<u16>,
    pub https: bool,
    pub online: bool,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Incoming {
    pub session_id: String,
    pub alias: String,
    pub model: Option<String>,
    pub kind: &'static str,
    /// Proven by the sender's certificate. `null` for an anonymous sender.
    pub fingerprint: Option<String>,
    pub files: Vec<IncomingFile>,
    /// The text of a message. Nothing is left to transfer.
    pub message: Option<String>,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct IncomingFile {
    pub id: String,
    pub name: String,
    pub size: u64,
    pub mime: String,
}

#[derive(Clone, Copy, Debug, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum ReceiveOutcome {
    Finished,
    /// Not every file arrived, e.g. because the sender disappeared.
    Incomplete,
    /// The sender cancelled.
    Cancelled,
    /// The user cancelled on this device.
    Stopped,
    /// The sender went silent.
    Lost,
}

#[derive(Clone, Copy, Debug, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum SendOutcome {
    Sent,
    Declined,
    Cancelled,
    CancelledByPeer,
    PinRequired,
    Busy,
    Unreachable,
    Empty,
    Failed,
}
