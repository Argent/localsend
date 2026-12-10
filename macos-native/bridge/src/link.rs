//! Sharing with web browsers.

use crate::paths;
use localsend::http::server::web::{WebDownloadConfig, WebDownloadEvent};
use localsend::model::transfer::{FileDto, FileMetadata};
use std::collections::HashMap;
use std::path::PathBuf;
use tokio::sync::{mpsc, oneshot};

/// The files that browsers can download.
#[derive(Default)]
pub struct Shared {
    /// The paths of the files by their IDs.
    pub paths: HashMap<String, PathBuf>,
    /// Browsers that wait for the user's decision.
    pub waiting: HashMap<String, oneshot::Sender<bool>>,
}

impl Shared {
    pub fn new(
        roots: &[PathBuf],
        event_tx: mpsc::Sender<WebDownloadEvent>,
    ) -> anyhow::Result<(Self, WebDownloadConfig)> {
        let mut shared = Self::default();
        let mut files = HashMap::new();
        for root in roots {
            for file in paths::collect(root)? {
                let metadata = std::fs::metadata(&file.path)?;
                let id = uuid::Uuid::new_v4().to_string();
                let dto = FileDto {
                    id: id.clone(),
                    file_name: file.name,
                    size: metadata.len(),
                    file_type: mime_guess::from_path(&file.path)
                        .first_or_octet_stream()
                        .to_string(),
                    sha256: None,
                    preview: None,
                    metadata: FileMetadata::from_fs_metadata(&metadata),
                };
                files.insert(id.clone(), dto);
                shared.paths.insert(id, file.path);
            }
        }
        let config = WebDownloadConfig {
            files,
            pin: None,
            event_tx,
        };
        Ok((shared, config))
    }
}
