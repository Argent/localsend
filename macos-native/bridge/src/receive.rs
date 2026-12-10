//! Incoming transfers.

use crate::engine::Msg;
use crate::paths::Destination;
use crate::protocol::{Event, ReceiveOutcome};
use crate::send::MAX_MESSAGE_BYTES;
use localsend::http::server::common::save::FileUploadTarget;
use localsend::http::server::v2::{PrepareUploadDecisionV2, SessionEndReasonV2};
use localsend::model::discovery::ProtocolType;
use localsend::model::transfer::FileDto;
use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Duration, Instant};
use tokio::sync::{mpsc, oneshot};

/// How long a transfer may stand still before the sender counts as gone. Only one transfer can run at a time, so one that never
/// ends would lock out every other sender.
const IDLE_TIMEOUT: Duration = Duration::from_secs(60);

/// Where a cancellation is sent to.
#[derive(Clone)]
pub struct Sender {
    pub host: String,
    pub port: u16,
    pub protocol: ProtocolType,
    pub fingerprint: String,
}

/// A request that waits for the user's decision.
pub struct Pending {
    pub session_id: String,
    pub sender: Sender,
    pub files: HashMap<String, FileDto>,
    pub decision_tx: oneshot::Sender<PrepareUploadDecisionV2>,
}

/// The text of a request that consists of nothing but a message.
pub fn message_of(files: &HashMap<String, FileDto>) -> Option<&str> {
    let file = files.values().next().filter(|_| files.len() == 1)?;
    let is_text = file.file_type == "text" || file.file_type.starts_with("text/");
    let preview = file.preview.as_deref()?;
    (is_text && file.size <= MAX_MESSAGE_BYTES as u64 && preview.len() <= MAX_MESSAGE_BYTES)
        .then_some(preview)
}

/// An accepted transfer.
pub struct Receiving {
    pub session_id: String,
    pub sender: Sender,
    files: HashMap<String, FileDto>,
    destination: Destination,
    uploads: HashMap<String, Arc<AtomicU64>>,
    finished_bytes: u64,
    finished_files: usize,
    failed_files: usize,
    error: Option<String>,
    tops: Vec<PathBuf>,
    last_activity: Instant,
    last_bytes: u64,
    /// Set once the server reported the end. The results of the last files
    /// can still be on their way.
    end: Option<SessionEndReasonV2>,
}

impl Receiving {
    pub fn new(
        session_id: String,
        sender: Sender,
        files: HashMap<String, FileDto>,
        destination: PathBuf,
    ) -> Self {
        Self {
            session_id,
            sender,
            files,
            destination: Destination::new(destination),
            uploads: HashMap::new(),
            finished_bytes: 0,
            finished_files: 0,
            failed_files: 0,
            error: None,
            tops: Vec::new(),
            last_activity: Instant::now(),
            last_bytes: 0,
            end: None,
        }
    }

    /// Starts writing a file. Dropping `target_tx` fails the upload.
    pub fn start_upload(
        &mut self,
        file_id: String,
        name: &str,
        target_tx: oneshot::Sender<FileUploadTarget>,
        engine: mpsc::UnboundedSender<Msg>,
    ) {
        self.last_activity = Instant::now();
        let allocated = match self.destination.allocate(name) {
            Ok(allocated) => allocated,
            Err(err) => {
                self.failed_files += 1;
                self.error = Some(format!("“{name}” could not be saved: {err}"));
                return;
            }
        };
        let progress = Arc::new(AtomicU64::new(0));
        self.uploads.insert(file_id.clone(), progress.clone());
        let session_id = self.session_id.clone();
        tokio::spawn(async move {
            let result = write(allocated.path, progress, target_tx).await;
            let _ = engine.send(Msg::FileReceived {
                session_id,
                file_id,
                top: allocated.top,
                result,
            });
        });
    }

    pub fn file_received(&mut self, file_id: &str, top: PathBuf, result: Result<(), String>) {
        self.last_activity = Instant::now();
        self.uploads.remove(file_id);
        match result {
            Ok(()) => {
                self.finished_files += 1;
                self.finished_bytes += self.files.get(file_id).map_or(0, |file| file.size);
                if !self.tops.contains(&top) {
                    self.tops.push(top);
                }
            }
            Err(error) => {
                self.failed_files += 1;
                self.error = Some(error);
            }
        }
    }

    pub fn session_ended(&mut self, reason: SessionEndReasonV2) {
        self.end = Some(reason);
    }

    /// How the transfer ended, once it did.
    pub fn outcome(&self) -> Option<ReceiveOutcome> {
        match self.end {
            Some(SessionEndReasonV2::Finished) if self.uploads.is_empty() => {
                // A sender that cancels also drops its connection, which can
                // be noticed first and ends the session as finished.
                Some(match self.failed_files {
                    0 => ReceiveOutcome::Finished,
                    _ => ReceiveOutcome::Incomplete,
                })
            }
            Some(SessionEndReasonV2::Cancelled) if self.uploads.is_empty() => {
                Some(ReceiveOutcome::Cancelled)
            }
            _ if self.last_activity.elapsed() > IDLE_TIMEOUT => Some(ReceiveOutcome::Lost),
            _ => None,
        }
    }

    fn received_bytes(&self) -> u64 {
        let running = self.uploads.values().map(|p| p.load(Ordering::Relaxed));
        self.finished_bytes + running.sum::<u64>()
    }

    /// The current progress, or `None` when it did not change.
    pub fn progress(&mut self) -> Option<Event> {
        let received_bytes = self.received_bytes();
        if received_bytes == self.last_bytes {
            return None;
        }
        self.last_bytes = received_bytes;
        self.last_activity = Instant::now();
        Some(Event::ReceiveProgress {
            session_id: self.session_id.clone(),
            received_bytes,
            total_bytes: self.files.values().map(|file| file.size).sum(),
            finished_files: self.finished_files,
            total_files: self.files.len(),
        })
    }

    pub fn ended_event(&self, outcome: ReceiveOutcome) -> Event {
        Event::ReceiveEnded {
            session_id: self.session_id.clone(),
            outcome,
            paths: self.tops.clone(),
            finished_files: self.finished_files,
            failed_files: self.failed_files,
            error: self.error.clone(),
        }
    }
}

/// Lets the server write an upload to the file created for it. The file is
/// removed again unless it arrived in full.
async fn write(
    path: PathBuf,
    progress: Arc<AtomicU64>,
    target_tx: oneshot::Sender<FileUploadTarget>,
) -> Result<(), String> {
    let (progress_tx, mut progress_rx) = mpsc::channel::<u64>(16);
    let (result_tx, result_rx) = oneshot::channel();
    let _ = target_tx.send(FileUploadTarget::Path {
        path: path.clone(),
        result_tx,
        progress_tx: Some(progress_tx),
    });
    // The writer of an aborted request can run a little longer. It keeps the
    // progress channel open until it is done with the file.
    let (result, ()) = tokio::join!(result_rx, async {
        while let Some(written) = progress_rx.recv().await {
            progress.store(written, Ordering::Relaxed);
        }
    });
    let result = result.unwrap_or_else(|_| Err("The connection was lost.".to_string()));
    if result.is_err() {
        let _ = tokio::fs::remove_file(&path).await;
    }
    result
}
