//! An outgoing transfer.

use crate::Emitter;
use crate::engine::Msg;
use crate::identity::Identity;
use crate::paths;
use crate::protocol::{Event, Item, SendOutcome};
use bytes::Bytes;
use futures_util::StreamExt;
use localsend::discovery::{DeviceChannel, HttpChannel, StatefulDevice};
use localsend::http::client::ClientError;
use localsend::http::client::v2::LsHttpClientV2;
use localsend::http::dto_v2::{PrepareUploadRequestDtoV2, PrepareUploadResponseDtoV2};
use localsend::model::discovery::ProtocolType;
use localsend::model::transfer::{FileContent, FileDto, FileMetadata};
use localsend::reqwest;
use localsend::util::error::ErrorChain;
use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};
use std::time::Duration;
use tokio::sync::mpsc;
use tokio_util::sync::CancellationToken;
use uuid::Uuid;

/// Text up to this size is sent as a message, like in the LocalSend app.
pub const MAX_MESSAGE_BYTES: usize = 16 * 1024;

const PROGRESS_INTERVAL: Duration = Duration::from_millis(100);

#[derive(Clone, Default)]
pub struct SendCancel {
    pub token: CancellationToken,
    /// Set before `token` is cancelled when the receiver asked for it.
    pub by_peer: Arc<AtomicBool>,
}

pub struct SendJob {
    pub id: String,
    pub identity: Arc<Identity>,
    pub device: StatefulDevice,
    pub items: Vec<Item>,
    pub pin: Option<String>,
    pub cancel: SendCancel,
    pub emitter: Emitter,
    pub engine: mpsc::UnboundedSender<Msg>,
}

/// Why a transfer did not succeed.
struct Failure(SendOutcome, Option<String>);

impl Failure {
    fn failed(error: impl ToString) -> Self {
        Failure(SendOutcome::Failed, Some(error.to_string()))
    }

    /// The raw error holds the request URL with its tokens, so it goes to the
    /// log and not to the user.
    fn transport(error: &ClientError) -> Self {
        eprintln!(
            "send failed: {}",
            ErrorChain(error).to_string().replace('\n', " ")
        );
        Failure::failed("The connection to the device failed.")
    }
}

impl SendJob {
    /// Runs the transfer. Always ends with one [`Event::SendEnded`].
    pub async fn run(self) {
        let (outcome, error) = match self.transfer().await {
            Ok(()) => (SendOutcome::Sent, None),
            Err(Failure(outcome, error)) => (outcome, error),
        };
        let _ = self.engine.send(Msg::SendEnded {
            id: self.id.clone(),
        });
        self.emitter.emit(&Event::SendEnded {
            id: self.id,
            outcome,
            error,
        });
    }

    async fn transfer(&self) -> Result<(), Failure> {
        let items = self.items.clone();
        let offer = tokio::task::spawn_blocking(move || Offer::new(items))
            .await
            .map_err(Failure::failed)?
            .map_err(Failure::failed)?;
        if offer.files.is_empty() {
            return Err(Failure(SendOutcome::Empty, None));
        }

        self.emitter.emit(&Event::SendWaiting {
            id: self.id.clone(),
            total_bytes: offer.files.values().map(|file| file.size).sum(),
            total_files: offer.files.len(),
        });
        let (client, http, response) = self.prepare(&offer).await?;
        let Some(response) = response else {
            // Nothing left to transfer: the receiver got the message, or it
            // accepted none of the files.
            return match offer.is_message() {
                true => Ok(()),
                false => Err(Failure(SendOutcome::Declined, None)),
            };
        };
        let known = |id: &String| offer.files.contains_key(id);
        if response.session_id.is_empty()
            || response.files.is_empty()
            || !response.files.keys().all(known)
        {
            return Err(Failure::failed("The other device sent an invalid answer."));
        }
        let _ = self.engine.send(Msg::SendSession {
            id: self.id.clone(),
            session_id: response.session_id.clone(),
            host: http.host.clone(),
        });

        let progress = Arc::new(Progress::default());
        let ticker = tokio::spawn(report_progress(
            self.emitter.clone(),
            self.id.clone(),
            progress.clone(),
            response
                .files
                .keys()
                .map(|id| offer.files[id].size)
                .sum::<u64>(),
            response.files.len(),
        ));
        let result = self
            .upload_all(&client, &http, &response, offer, &progress)
            .await;
        ticker.abort();
        let _ = ticker.await;

        let Err(error) = result else {
            return Ok(());
        };
        if !matches!(error, ClientError::Cancelled) {
            // A receiver that cancels also fails the running upload, and
            // either can be noticed first.
            let cancelled = self.cancel.token.cancelled();
            let _ = tokio::time::timeout(Duration::from_millis(500), cancelled).await;
        }
        if self.cancel.by_peer.load(Ordering::SeqCst) {
            return Err(Failure(SendOutcome::CancelledByPeer, None));
        }
        let _ = tokio::time::timeout(
            Duration::from_secs(3),
            client.cancel(http.protocol, &http.host, http.port, &response.session_id),
        )
        .await;
        Err(match error {
            ClientError::Cancelled => Failure(SendOutcome::Cancelled, None),
            error => Failure::transport(&error),
        })
    }

    /// Offers the files to the device, trying its addresses from best to worst.
    async fn prepare(
        &self,
        offer: &Offer,
    ) -> Result<
        (
            LsHttpClientV2,
            HttpChannel,
            Option<PrepareUploadResponseDtoV2>,
        ),
        Failure,
    > {
        let mut unreachable = None;
        for channel in self.device.get_ranked_channels() {
            let DeviceChannel::Http(http) = channel;
            // Over HTTPS only the device with exactly this certificate is accepted.
            let fingerprint = match http.protocol {
                ProtocolType::Https => Some(self.device.device.fingerprint.clone()),
                ProtocolType::Http => None,
            };
            let certificate = &self.identity.certificate;
            let client = LsHttpClientV2::try_new(
                &certificate.key_pem,
                &certificate.cert_pem,
                fingerprint,
                None,
            )
            .map_err(Failure::failed)?;
            let result = client
                .prepare_upload(
                    http.protocol,
                    &http.host,
                    http.port,
                    None,
                    PrepareUploadRequestDtoV2 {
                        info: self.identity.register_dto(),
                        files: offer.files.clone(),
                    },
                    self.pin.as_deref(),
                    self.cancel.token.clone(),
                )
                .await;

            let dialed = |result| {
                let _ = self.engine.send(Msg::Dialed {
                    fingerprint: self.device.device.fingerprint.clone(),
                    channel: channel.clone(),
                    result,
                });
            };
            match result {
                Ok(result) => {
                    dialed(Ok(()));
                    return Ok((client, http.clone(), result.response));
                }
                Err(ClientError::Cancelled) => return Err(Failure(SendOutcome::Cancelled, None)),
                Err(ClientError::StatusCode(error)) => {
                    dialed(Ok(()));
                    return Err(match error.status {
                        401 => Failure(
                            SendOutcome::PinRequired,
                            self.pin.as_ref().map(|_| "The PIN is wrong.".to_string()),
                        ),
                        403 => Failure(SendOutcome::Declined, None),
                        409 => Failure(SendOutcome::Busy, None),
                        429 => Failure::failed("Too many wrong PINs. Try again later."),
                        status => {
                            Failure::failed(error.message.unwrap_or(format!("Error {status}")))
                        }
                    });
                }
                Err(error) if error.is_unreachable() => {
                    let reason = ErrorChain(&error).to_string();
                    dialed(Err(reason.clone()));
                    unreachable = Some(reason);
                }
                Err(error) => return Err(Failure::transport(&error)),
            }
        }
        Err(Failure(SendOutcome::Unreachable, unreachable))
    }

    async fn upload_all(
        &self,
        client: &LsHttpClientV2,
        http: &HttpChannel,
        response: &PrepareUploadResponseDtoV2,
        mut offer: Offer,
        progress: &Arc<Progress>,
    ) -> Result<(), ClientError> {
        let mut finished_bytes = 0;
        for id in &offer.order {
            let Some(token) = response.files.get(id) else {
                continue;
            };
            let content = match offer.sources.remove(id) {
                Some(Source::Path(path)) => FileContent::Path(path),
                Some(Source::Bytes(bytes)) => {
                    let (tx, rx) = mpsc::channel(1);
                    let _ = tx.try_send(bytes);
                    FileContent::Stream(rx)
                }
                None => continue,
            };
            let sent = progress.clone();
            let mut sent_bytes = finished_bytes;
            let body = content.into_stream().map(move |chunk| {
                let chunk = chunk?;
                sent_bytes += chunk.len() as u64;
                sent.bytes.store(sent_bytes, Ordering::Relaxed);
                Ok::<Bytes, anyhow::Error>(chunk)
            });
            client
                .upload(
                    http.protocol,
                    &http.host,
                    http.port,
                    None,
                    &response.session_id,
                    id,
                    token,
                    reqwest::Body::wrap_stream(body),
                    self.cancel.token.clone(),
                )
                .await?;
            finished_bytes += offer.files[id].size;
            progress.bytes.store(finished_bytes, Ordering::Relaxed);
            progress.files.fetch_add(1, Ordering::Relaxed);
        }
        Ok(())
    }
}

#[derive(Default)]
struct Progress {
    bytes: AtomicU64,
    files: AtomicUsize,
}

async fn report_progress(
    emitter: Emitter,
    id: String,
    progress: Arc<Progress>,
    total_bytes: u64,
    total_files: usize,
) {
    let mut interval = tokio::time::interval(PROGRESS_INTERVAL);
    loop {
        interval.tick().await;
        emitter.emit(&Event::SendProgress {
            id: id.clone(),
            sent_bytes: progress.bytes.load(Ordering::Relaxed).min(total_bytes),
            total_bytes,
            finished_files: progress.files.load(Ordering::Relaxed),
            total_files,
        });
    }
}

enum Source {
    Path(PathBuf),
    Bytes(Bytes),
}

/// The files offered to the receiver, and where their content comes from.
struct Offer {
    files: HashMap<String, FileDto>,
    sources: HashMap<String, Source>,
    /// The file IDs in the order to send them.
    order: Vec<String>,
}

impl Offer {
    fn new(items: Vec<Item>) -> anyhow::Result<Self> {
        let mut offer = Offer {
            files: HashMap::new(),
            sources: HashMap::new(),
            order: Vec::new(),
        };
        let single = items.len() == 1;
        let mut texts = 0;
        for item in items {
            match item {
                Item::File { path } => {
                    let readable = |err: std::io::Error| {
                        let name = path.file_name().unwrap_or_default().to_string_lossy();
                        anyhow::anyhow!("“{name}” could not be read: {err}")
                    };
                    for file in paths::collect(&path).map_err(readable)? {
                        // A file can exist and still be protected, for example
                        // by the app sandbox.
                        std::fs::File::open(&file.path).map_err(readable)?;
                        let metadata = std::fs::metadata(&file.path).map_err(readable)?;
                        let mime = mime_guess::from_path(&file.path).first_or_octet_stream();
                        offer.add(
                            FileDto {
                                id: Uuid::new_v4().to_string(),
                                file_name: file.name,
                                size: metadata.len(),
                                file_type: mime.to_string(),
                                sha256: None,
                                preview: None,
                                metadata: FileMetadata::from_fs_metadata(&metadata),
                            },
                            Source::Path(file.path),
                        );
                    }
                }
                Item::Text { text } => {
                    texts += 1;
                    offer.add(
                        FileDto {
                            id: Uuid::new_v4().to_string(),
                            file_name: match texts {
                                1 => "Text.txt".to_string(),
                                number => format!("Text {number}.txt"),
                            },
                            size: text.len() as u64,
                            file_type: "text/plain".to_string(),
                            sha256: None,
                            preview: (single && text.len() <= MAX_MESSAGE_BYTES)
                                .then(|| text.clone()),
                            metadata: None,
                        },
                        Source::Bytes(text.into()),
                    );
                }
            }
        }
        Ok(offer)
    }

    fn add(&mut self, file: FileDto, source: Source) {
        self.order.push(file.id.clone());
        self.sources.insert(file.id.clone(), source);
        self.files.insert(file.id.clone(), file);
    }

    fn is_message(&self) -> bool {
        self.files.len() == 1 && self.files.values().all(|file| file.preview.is_some())
    }
}
