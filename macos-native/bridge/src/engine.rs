//! The engine: one task that owns all state and reacts to messages.

use crate::Emitter;
use crate::identity::{Certificate, Identity};
use crate::link::Shared;
use crate::protocol::{
    Command, Config, Device, Event, Incoming, IncomingFile, KnownHost, Link, ReceiveOutcome,
};
use crate::receive::{Pending, Receiving, Sender, message_of};
use crate::send::{SendCancel, SendJob};
use anyhow::Context;
use localsend::discovery::{
    DeviceChannel, DeviceIdentity, DiscoveredDevice, DiscoveryConfig, DiscoveryEvent,
    DiscoveryHandle, HttpChannel, Outbound,
};
use localsend::http::client::v2::LsHttpClientV2;
use localsend::http::dto_v2::RegisterDtoV2;
use localsend::http::server::v2::{PrepareUploadDecisionV2, ServerEventV2};
use localsend::http::server::web::{WebConfig, WebDownloadEvent, WebMode};
use localsend::http::server::{ServerConfigV2, ServerHandle, start_with_port};
use localsend::model::discovery::{DeviceType, ProtocolType};
use localsend::model::transfer::{FileContent, FileDto};
use localsend::multicast::{DEFAULT_MULTICAST_GROUP, DEFAULT_MULTICAST_GROUP_V6, DEFAULT_PORT};
use localsend::util::error::ErrorChain;
use localsend::util::interface::InterfaceFilter;
use std::collections::{HashMap, HashSet};
use std::net::Ipv4Addr;
use std::path::PathBuf;
use std::sync::Arc;
use std::sync::atomic::Ordering;
use std::time::Duration;
use tokio::sync::{mpsc, oneshot};

/// Also bounds how long a device has to answer a check, so it has to leave
/// enough time for a phone with a sleeping radio.
const DISCOVERY_TIMEOUT: Duration = Duration::from_millis(1500);

/// How often devices are checked while the window is visible.
const CHECK_INTERVAL: Duration = Duration::from_secs(6);

/// Every n-th check also announces this device.
const ANNOUNCE_EVERY: u32 = 5;

/// A device that missed this many checks in a row is gone.
const MISSED_CHECKS: u32 = 2;

pub enum Msg {
    Command(Command),
    /// A device was checked: whether it answered.
    Checked {
        fingerprint: String,
        alive: bool,
    },
    ChecksDone,
    Dialed {
        fingerprint: String,
        channel: DeviceChannel,
        result: Result<(), String>,
    },
    SendSession {
        id: String,
        session_id: String,
        host: String,
    },
    SendEnded {
        id: String,
    },
    FileReceived {
        session_id: String,
        file_id: String,
        top: PathBuf,
        result: Result<(), String>,
    },
    Stop(oneshot::Sender<()>),
}

struct Sending {
    cancel: SendCancel,
    /// The session ID given by the receiver, and the address it was reached at.
    session: Option<(String, String)>,
}

pub struct Engine {
    identity: Arc<Identity>,
    destination: PathBuf,
    server: Arc<ServerHandle>,
    server_stop: Option<oneshot::Sender<()>>,
    discovery: Arc<DiscoveryHandle>,
    discovery_stop: Option<oneshot::Sender<()>>,
    emitter: Emitter,
    tx: mpsc::UnboundedSender<Msg>,
    pending: Option<Pending>,
    receiving: Option<Receiving>,
    sending: HashMap<String, Sending>,
    /// How many checks each device missed in a row.
    missed: HashMap<String, u32>,
    devices_changed: bool,
    last_devices: Vec<Device>,
    active: bool,
    checking: bool,
    checks: u32,
    scan: Scan,
    shared: Shared,
}

/// How the local network is searched address by address.
#[derive(Clone)]
struct Scan {
    enabled: bool,
    port: u16,
    filter: InterfaceFilter,
}

/// Network interfaces that never lead to nearby devices: VPN tunnels, and the
/// links that AirDrop and Sidecar use.
fn is_unsuitable(interface: &str) -> bool {
    ["utun", "ipsec", "ppp", "gif", "stf", "awdl", "llw"]
        .iter()
        .any(|prefix| interface.starts_with(prefix))
}

fn interface_filter(config: &Config) -> InterfaceFilter {
    let mut blacklist: Vec<String> = if_addrs::get_if_addrs()
        .unwrap_or_default()
        .into_iter()
        .filter(|interface| is_unsuitable(&interface.name))
        .map(|interface| interface.ip().to_string())
        .collect();
    blacklist.extend(config.network_blacklist.iter().flatten().cloned());
    InterfaceFilter {
        whitelist: config.network_whitelist.clone(),
        blacklist: (!blacklist.is_empty()).then_some(blacklist),
    }
}

impl Scan {
    /// The addresses whose neighborhood is searched when multicast finds nothing.
    fn addresses(&self) -> Vec<Ipv4Addr> {
        if !self.enabled {
            return Vec::new();
        }
        localsend::util::interface::local_interface_addresses(&self.filter).unwrap_or_default()
    }
}

fn device_type(name: Option<&str>) -> DeviceType {
    match name {
        Some("mobile") => DeviceType::Mobile,
        Some("web") => DeviceType::Web,
        Some("headless") => DeviceType::Headless,
        Some("server") => DeviceType::Server,
        _ => DeviceType::Desktop,
    }
}

/// Strips what could distort the UI from a name chosen by another device.
fn clean(text: &str) -> String {
    let is_bidi = |c| matches!(c, '\u{200e}' | '\u{200f}' | '\u{202a}'..='\u{202e}' | '\u{2066}'..='\u{2069}');
    let text: String = text
        .chars()
        .map(|c| if c.is_whitespace() { ' ' } else { c })
        .filter(|c| !c.is_control() && !is_bidi(*c))
        .take(120)
        .collect();
    match text.trim() {
        "" => "Unknown".to_string(),
        text => text.to_string(),
    }
}

fn kind_name(kind: Option<&DeviceType>) -> &'static str {
    match kind {
        Some(DeviceType::Mobile) => "mobile",
        Some(DeviceType::Web) => "web",
        Some(DeviceType::Headless) => "headless",
        Some(DeviceType::Server) => "server",
        Some(DeviceType::Desktop) | None => "desktop",
    }
}

impl Engine {
    /// Starts the server and the discovery, then runs until it is stopped.
    pub async fn start(
        config: Config,
        emitter: Emitter,
    ) -> anyhow::Result<mpsc::UnboundedSender<Msg>> {
        let certificate = Certificate::new(
            config.identity.certificate.clone(),
            config.identity.private_key.clone(),
        )?;
        let scan = Scan {
            enabled: config.scan,
            port: config.port,
            filter: interface_filter(&config),
        };
        let (server_tx, server_rx) = mpsc::channel(64);
        let (link_tx, link_rx) = mpsc::channel(64);
        let (tx, rx) = mpsc::unbounded_channel();

        let mut shared = Shared::default();
        let mut port = config.port;
        let (identity, server, server_stop) = loop {
            let identity = Identity {
                certificate: certificate.clone(),
                alias: config.alias.clone(),
                device_model: config.device_model.clone(),
                device_type: device_type(config.device_type.as_deref()),
                port,
                protocol: match config.link {
                    None => ProtocolType::Https,
                    Some(_) => ProtocolType::Http,
                },
            };
            let mode = match &config.link {
                None => WebMode::Disabled,
                Some(Link::Receive) => WebMode::Upload,
                Some(Link::Share { paths }) => {
                    let download;
                    (shared, download) = Shared::new(paths, link_tx.clone())?;
                    WebMode::Download(download)
                }
            };
            let (stop_tx, stop_rx) = oneshot::channel();
            let result = start_with_port(
                port,
                config.link.is_none().then(|| identity.tls_config()),
                identity.client_info(),
                None,
                Some(ServerConfigV2 {
                    pin: config.pin.clone().filter(|pin| !pin.is_empty()),
                    verify_checksums: true,
                    event_tx: server_tx.clone(),
                }),
                WebConfig {
                    mode,
                    ..WebConfig::default()
                },
                stop_rx,
            )
            .await;
            match result {
                Ok(server) => {
                    let port = server.port();
                    break (Identity { port, ..identity }, server, stop_tx);
                }
                // Another LocalSend runs on this Mac. Discovery tells the
                // others which port to use.
                Err(err) if port != 0 && port < config.port.saturating_add(10) => {
                    let taken = err
                        .downcast_ref::<std::io::Error>()
                        .is_some_and(|err| err.kind() == std::io::ErrorKind::AddrInUse);
                    if !taken {
                        return Err(err).context("Could not listen for transfers");
                    }
                    port += 1;
                }
                Err(err) => return Err(err).context("Could not listen for transfers"),
            }
        };
        let identity = Arc::new(identity);
        let server = Arc::new(server);

        let (discovery_tx, discovery_rx) = mpsc::channel(64);
        let (discovery_stop, discovery_stop_rx) = oneshot::channel();
        let discovery = Arc::new(
            localsend::discovery::start(
                DiscoveryConfig {
                    group: config.multicast_group.unwrap_or(DEFAULT_MULTICAST_GROUP),
                    group_v6: Some(DEFAULT_MULTICAST_GROUP_V6),
                    port: config.discovery_port,
                    interface_filter: scan.filter.clone(),
                    device: identity.multicast_device(),
                    identity: DeviceIdentity {
                        cert_pem: identity.certificate.cert_pem.clone(),
                        private_key_pem: identity.certificate.key_pem.clone(),
                    },
                    timeout: DISCOVERY_TIMEOUT,
                    event_tx: Some(discovery_tx),
                },
                discovery_stop_rx,
            )
            .await,
        );

        let addresses = server.local_addresses();
        emitter.emit(&Event::Started {
            port: server.port(),
            fingerprint: identity.certificate.fingerprint.clone(),
            addresses: addresses.iter().map(|a| a.ip().to_string()).collect(),
            multicast_error: discovery.multicast_error().map(|err| format!("{err:#}")),
        });
        spawn_discovery(discovery.clone(), config.known_hosts, scan.clone());

        let engine = Engine {
            identity,
            destination: config.destination,
            server,
            server_stop: Some(server_stop),
            discovery,
            discovery_stop: Some(discovery_stop),
            emitter,
            tx: tx.clone(),
            pending: None,
            receiving: None,
            sending: HashMap::new(),
            missed: HashMap::new(),
            devices_changed: false,
            last_devices: Vec::new(),
            active: true,
            checking: false,
            checks: 0,
            scan,
            shared,
        };
        tokio::spawn(engine.run(rx, server_rx, discovery_rx, link_rx));
        Ok(tx)
    }

    async fn run(
        mut self,
        mut rx: mpsc::UnboundedReceiver<Msg>,
        mut server_rx: mpsc::Receiver<ServerEventV2>,
        mut discovery_rx: mpsc::Receiver<DiscoveryEvent>,
        mut link_rx: mpsc::Receiver<WebDownloadEvent>,
    ) {
        let mut tick = tokio::time::interval(Duration::from_millis(100));
        tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
        let mut check = tokio::time::interval(CHECK_INTERVAL);
        check.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
        check.reset();
        loop {
            tokio::select! {
                Some(msg) = rx.recv() => {
                    if let Msg::Stop(done) = msg {
                        self.stop().await;
                        let _ = done.send(());
                        return;
                    }
                    self.handle(msg);
                }
                Some(event) = server_rx.recv() => self.handle_server(event),
                Some(event) = discovery_rx.recv() => self.handle_discovery(event),
                Some(event) = link_rx.recv() => self.handle_link(event),
                _ = tick.tick() => self.tick(),
                _ = check.tick(), if self.active => {
                    self.checks += 1;
                    if self.checks.is_multiple_of(ANNOUNCE_EVERY) {
                        self.announce();
                    }
                    self.check_devices();
                }
            }
        }
    }

    async fn stop(&mut self) {
        for sending in self.sending.values() {
            sending.cancel.token.cancel();
        }
        if let Some(session_id) = self.receiving.as_ref().map(|r| r.session_id.clone()) {
            self.cancel_receive(&session_id, ReceiveOutcome::Stopped);
        }
        self.pending = None;
        if !self.sending.is_empty() {
            // Gives the cancellations a moment to reach the other devices.
            tokio::time::sleep(Duration::from_millis(300)).await;
        }
        if let Some(stop) = self.discovery_stop.take() {
            let _ = stop.send(());
        }
        if let Some(stop) = self.server_stop.take() {
            let _ = stop.send(());
        }
        let limit = Duration::from_secs(2);
        let _ = tokio::time::timeout(limit, self.server.wait_stopped()).await;
        let _ = tokio::time::timeout(limit, self.discovery.wait_stopped()).await;
    }

    fn handle(&mut self, msg: Msg) {
        match msg {
            Msg::Command(command) => self.handle_command(command),
            Msg::Checked { fingerprint, alive } => {
                let missed = self.missed.entry(fingerprint).or_default();
                *missed = if alive { 0 } else { *missed + 1 };
                self.devices_changed = true;
            }
            Msg::ChecksDone => self.checking = false,
            Msg::Dialed {
                fingerprint,
                channel,
                result,
            } => {
                if result.is_ok() {
                    self.missed.remove(&fingerprint);
                }
                self.discovery
                    .report_outbound(&fingerprint, channel, result);
            }
            Msg::SendSession {
                id,
                session_id,
                host,
            } => {
                if let Some(sending) = self.sending.get_mut(&id) {
                    sending.session = Some((session_id, host));
                }
            }
            Msg::SendEnded { id } => {
                self.sending.remove(&id);
            }
            Msg::FileReceived {
                session_id,
                file_id,
                top,
                result,
            } => {
                if let Some(receiving) = self.receiving_session(&session_id) {
                    receiving.file_received(&file_id, top, result);
                    self.finish_receive_if_ended();
                }
            }
            Msg::Stop(_) => unreachable!("handled by the loop"),
        }
    }

    fn handle_command(&mut self, command: Command) {
        match command {
            Command::Refresh => {
                self.announce();
                self.check_devices();
                if !self.last_devices.iter().any(|device| device.online) {
                    spawn_discovery(self.discovery.clone(), Vec::new(), self.scan.clone());
                }
            }
            Command::SetActive { active } => {
                if active && !self.active {
                    self.announce();
                    self.check_devices();
                }
                self.active = active;
            }
            Command::Probe { id, host, port } => self.probe(id, host, port),
            Command::Send {
                id,
                fingerprint,
                items,
                pin,
            } => {
                let Some(device) = self.discovery.device_by_fingerprint(&fingerprint) else {
                    self.emitter.emit(&Event::SendEnded {
                        id,
                        outcome: crate::protocol::SendOutcome::Unreachable,
                        error: None,
                    });
                    return;
                };
                let cancel = SendCancel::default();
                self.sending.insert(
                    id.clone(),
                    Sending {
                        cancel: cancel.clone(),
                        session: None,
                    },
                );
                let job = SendJob {
                    id,
                    identity: self.identity.clone(),
                    device,
                    items,
                    pin,
                    cancel,
                    emitter: self.emitter.clone(),
                    engine: self.tx.clone(),
                };
                tokio::spawn(job.run());
            }
            Command::CancelSend { id } => {
                if let Some(sending) = self.sending.get(&id) {
                    sending.cancel.token.cancel();
                }
            }
            Command::Answer { session_id, accept } => self.answer(&session_id, accept),
            Command::CancelReceive { session_id } => {
                self.cancel_receive(&session_id, ReceiveOutcome::Stopped)
            }
            Command::SetDestination { path } => self.destination = path,
            Command::AnswerLink { session_id, accept } => {
                if let Some(waiting) = self.shared.waiting.remove(&session_id) {
                    let _ = waiting.send(accept);
                }
            }
        }
    }

    fn handle_server(&mut self, event: ServerEventV2) {
        match event {
            ServerEventV2::Register { ip, info } => self.heard_from(ip.to_string(), info),
            ServerEventV2::PrepareUpload {
                session_id,
                ip,
                info,
                sender_fingerprint,
                files,
                decision_tx,
            } => {
                // Without encryption there is no certificate, so this is only
                // what the sender claims.
                let sender_fingerprint =
                    sender_fingerprint.filter(|_| self.identity.protocol == ProtocolType::Https);
                if sender_fingerprint.is_some() {
                    self.heard_from(ip.to_string(), info.clone());
                }
                let mut list: Vec<IncomingFile> = files
                    .values()
                    .map(|file| IncomingFile {
                        id: file.id.clone(),
                        name: clean(&file.file_name),
                        size: file.size,
                        mime: file.file_type.clone(),
                    })
                    .collect();
                list.sort_by(|a, b| a.name.cmp(&b.name));
                self.emitter.emit(&Event::Incoming(Incoming {
                    session_id: session_id.clone(),
                    alias: clean(&info.alias),
                    model: info.device_model.as_deref().map(clean),
                    kind: kind_name(info.device_type.as_ref()),
                    fingerprint: sender_fingerprint.clone(),
                    files: list,
                    message: message_of(&files).map(str::to_string),
                }));
                self.pending = Some(Pending {
                    session_id,
                    sender: Sender {
                        host: ip.to_string(),
                        port: info.port,
                        protocol: info.protocol,
                        fingerprint: sender_fingerprint.unwrap_or(info.fingerprint),
                    },
                    files,
                    decision_tx,
                });
            }
            ServerEventV2::PrepareUploadAborted { session_id } => {
                if self
                    .pending
                    .take_if(|pending| pending.session_id == session_id)
                    .is_some()
                {
                    self.emitter.emit(&Event::IncomingAborted { session_id });
                }
            }
            ServerEventV2::FileUpload {
                session_id,
                file_id,
                file,
                target_tx,
            } => {
                let tx = self.tx.clone();
                if let Some(receiving) = self.receiving_session(&session_id) {
                    receiving.start_upload(file_id, &file.file_name, target_tx, tx);
                }
            }
            ServerEventV2::SessionEnd { session_id, reason } => {
                if let Some(receiving) = self.receiving_session(&session_id) {
                    receiving.session_ended(reason);
                    self.finish_receive_if_ended();
                }
            }
            ServerEventV2::CancelReceived { ip, session_id } => {
                let target = (session_id, ip.to_string());
                let sending = self
                    .sending
                    .values()
                    .find(|sending| sending.session.as_ref() == Some(&target));
                if let Some(sending) = sending {
                    sending.cancel.by_peer.store(true, Ordering::SeqCst);
                    sending.cancel.token.cancel();
                }
            }
            ServerEventV2::ListenerFailed { error } => {
                self.emitter.emit(&Event::Broken { error });
            }
        }
    }

    fn handle_link(&mut self, event: WebDownloadEvent) {
        match event {
            WebDownloadEvent::PrepareDownload {
                ip,
                session_id,
                user_agent,
                decision_tx,
            } => {
                self.emitter.emit(&Event::LinkRequest {
                    session_id: session_id.clone(),
                    ip: ip.to_string(),
                    user_agent: user_agent.as_deref().map(clean),
                });
                self.shared.waiting.insert(session_id, decision_tx);
            }
            WebDownloadEvent::FileDownload {
                file_id,
                content_tx,
                ..
            } => {
                if let Some(path) = self.shared.paths.get(&file_id) {
                    let _ = content_tx.send(FileContent::Path(path.clone()));
                }
            }
        }
    }

    fn handle_discovery(&mut self, event: DiscoveryEvent) {
        match event {
            DiscoveryEvent::Discovered { device } => {
                self.missed.remove(&device.fingerprint);
                self.devices_changed = true;
            }
            DiscoveryEvent::Updated { device } => {
                // Also sent when a request to the device failed.
                let failed = self
                    .discovery
                    .device_by_fingerprint(&device.fingerprint)
                    .and_then(|stored| stored.channels.get(&device.channel).copied())
                    .is_some_and(|channel| matches!(channel.outbound, Outbound::Failed(_)));
                if !failed {
                    self.missed.remove(&device.fingerprint);
                }
                self.devices_changed = true;
            }
            DiscoveryEvent::Unreachable { .. } => {}
            DiscoveryEvent::MulticastFailed => self.emitter.emit(&Event::Broken {
                error: "The network changed.".to_string(),
            }),
        }
    }

    /// A device contacted this device's server.
    fn heard_from(&mut self, host: String, info: RegisterDtoV2) {
        if info.fingerprint == self.identity.certificate.fingerprint {
            return;
        }
        self.missed.remove(&info.fingerprint);
        self.devices_changed = true;
        let device = DiscoveredDevice {
            alias: info.alias,
            version: info.version,
            device_model: info.device_model,
            device_type: info.device_type,
            fingerprint: info.fingerprint,
            channel: DeviceChannel::Http(HttpChannel {
                host,
                port: info.port,
                protocol: info.protocol,
            }),
            download: info.download,
        };
        let discovery = self.discovery.clone();
        tokio::spawn(async move { discovery.observe_inbound(device).await });
    }

    fn tick(&mut self) {
        if std::mem::take(&mut self.devices_changed) {
            let devices: Vec<Device> = self
                .discovery
                .devices()
                .into_iter()
                .map(|stored| {
                    let http = stored.get_best_channel().and_then(|channel| channel.http());
                    Device {
                        alias: clean(&stored.device.alias),
                        model: stored.device.device_model.as_deref().map(clean),
                        kind: kind_name(stored.device.device_type.as_ref()),
                        host: http.map(|http| http.host.clone()),
                        port: http.map(|http| http.port),
                        https: http.is_some_and(|http| http.protocol == ProtocolType::Https),
                        online: self
                            .missed
                            .get(&stored.device.fingerprint)
                            .is_none_or(|missed| *missed < MISSED_CHECKS),
                        fingerprint: stored.device.fingerprint,
                    }
                })
                .collect();
            if devices != self.last_devices {
                self.emitter.emit(&Event::Devices {
                    devices: devices.clone(),
                });
                self.last_devices = devices;
            }
        }
        if let Some(progress) = self.receiving.as_mut().and_then(Receiving::progress) {
            self.emitter.emit(&progress);
        }
        self.finish_receive_if_ended();
    }

    fn announce(&self) {
        let discovery = self.discovery.clone();
        tokio::spawn(async move { discovery.announce().await });
    }

    /// Asks every known device whether it is still there. Devices do not say
    /// goodbye when they leave.
    fn check_devices(&mut self) {
        if std::mem::replace(&mut self.checking, true) {
            return;
        }
        let discovery = self.discovery.clone();
        let tx = self.tx.clone();
        tokio::spawn(async move {
            let checks = discovery.devices().into_iter().map(|stored| {
                let discovery = &discovery;
                let tx = &tx;
                async move {
                    let fingerprint = stored.device.fingerprint.clone();
                    let mut alive = false;
                    for channel in stored.get_ranked_channels().into_iter().take(3) {
                        let DeviceChannel::Http(http) = channel;
                        let result = match discovery
                            .discover(&http.host, http.port, http.protocol)
                            .await
                        {
                            Ok(Some(found)) if found.device.fingerprint == fingerprint => {
                                alive = true;
                                break;
                            }
                            Ok(_) => Err("Another device has this address now.".to_string()),
                            Err(err) => Err(ErrorChain(&err).to_string()),
                        };
                        discovery.report_outbound(&fingerprint, channel.clone(), result);
                    }
                    let _ = tx.send(Msg::Checked { fingerprint, alive });
                }
            });
            futures_util::future::join_all(checks).await;
            let _ = tx.send(Msg::ChecksDone);
        });
    }

    fn probe(&self, id: String, host: String, port: Option<u16>) {
        let discovery = self.discovery.clone();
        let emitter = self.emitter.clone();
        tokio::spawn(async move {
            let port = port.unwrap_or(DEFAULT_PORT);
            let mut result = discovery.discover(&host, port, ProtocolType::Https).await;
            if result.is_err() {
                // A device with encryption turned off.
                if let Ok(found) = discovery.discover(&host, port, ProtocolType::Http).await {
                    result = Ok(found);
                }
            }
            let (fingerprint, error) = match result {
                Ok(Some(found)) => (Some(found.device.fingerprint), None),
                Ok(None) => (None, Some("That is this Mac.".to_string())),
                Err(_) => (
                    None,
                    Some("No LocalSend device answers at this address.".to_string()),
                ),
            };
            emitter.emit(&Event::Probed {
                id,
                fingerprint,
                error,
            });
        });
    }

    fn answer(&mut self, session_id: &str, accept: Option<Vec<String>>) {
        let pending = self
            .pending
            .take_if(|pending| pending.session_id == session_id);
        let Some(pending) = pending else {
            return;
        };
        let Some(ids) = accept else {
            let _ = pending.decision_tx.send(PrepareUploadDecisionV2::Decline);
            return;
        };
        let ids: HashSet<String> = ids.into_iter().collect();
        let files: HashMap<String, FileDto> = pending
            .files
            .into_iter()
            .filter(|(id, _)| ids.contains(id))
            .collect();
        let is_empty = files.is_empty();
        let answered = pending
            .decision_tx
            .send(PrepareUploadDecisionV2::Accept(ids));
        if answered.is_err() {
            self.emitter.emit(&Event::IncomingAborted {
                session_id: pending.session_id,
            });
        } else if !is_empty {
            self.receiving = Some(Receiving::new(
                pending.session_id,
                pending.sender,
                files,
                self.destination.clone(),
            ));
        }
    }

    fn receiving_session(&mut self, session_id: &str) -> Option<&mut Receiving> {
        self.receiving
            .as_mut()
            .filter(|receiving| receiving.session_id == session_id)
    }

    fn finish_receive_if_ended(&mut self) {
        let Some(receiving) = &self.receiving else {
            return;
        };
        match receiving.outcome() {
            None => {}
            Some(ReceiveOutcome::Lost) => {
                let session_id = receiving.session_id.clone();
                self.cancel_receive(&session_id, ReceiveOutcome::Lost);
            }
            Some(outcome) => {
                self.emitter.emit(&receiving.ended_event(outcome));
                self.receiving = None;
            }
        }
    }

    /// Ends a transfer from this side.
    fn cancel_receive(&mut self, session_id: &str, outcome: ReceiveOutcome) {
        let Some(receiving) = self.receiving.take_if(|r| r.session_id == session_id) else {
            return;
        };
        self.emitter.emit(&receiving.ended_event(outcome));
        let server = self.server.clone();
        let identity = self.identity.clone();
        tokio::spawn(async move {
            server.cancel_v2_session(&receiving.session_id).await;
            // Tells the sender. Otherwise it only notices by failing uploads.
            let sender = receiving.sender.clone();
            let client = LsHttpClientV2::try_new(
                &identity.certificate.key_pem,
                &identity.certificate.cert_pem,
                (sender.protocol == ProtocolType::Https).then_some(sender.fingerprint),
                Some(Duration::from_secs(5)),
            );
            if let Ok(client) = client {
                let _ = client
                    .cancel(
                        sender.protocol,
                        &sender.host,
                        sender.port,
                        &receiving.session_id,
                    )
                    .await;
            }
        });
    }
}

/// Finds devices by multicast and at known addresses. Searches the local
/// network address by address when that finds nothing.
fn spawn_discovery(discovery: Arc<DiscoveryHandle>, known: Vec<KnownHost>, scan: Scan) {
    let known = known
        .into_iter()
        .map(|known| HttpChannel {
            host: known.host,
            port: known.port,
            protocol: match known.https {
                true => ProtocolType::Https,
                false => ProtocolType::Http,
            },
        })
        .collect();
    tokio::spawn(async move {
        let _ = discovery
            .discover_staged(
                known,
                scan.addresses(),
                scan.port,
                ProtocolType::Https,
                Duration::from_secs(2),
            )
            .await;
    });
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn cleans_names_of_other_devices() {
        assert_eq!(clean("  Cute\n\tTomato 🍅 "), "Cute  Tomato 🍅");
        assert_eq!(clean("\u{202e}gpj.exe\u{0007}"), "gpj.exe");
        assert_eq!(clean("\u{1b}\n"), "Unknown");
        assert_eq!(clean(&"x".repeat(500)).len(), 120);
    }

    #[test]
    fn ignores_vpn_interfaces() {
        assert!(is_unsuitable("utun4"));
        assert!(is_unsuitable("awdl0"));
        assert!(!is_unsuitable("en0"));
        assert!(!is_unsuitable("bridge100"));
    }
}
