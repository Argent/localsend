//! Turning local files into protocol file names and back.

use localsend::util::filename::{Rules, sanitize};
use std::collections::HashMap;
use std::io::ErrorKind;
use std::path::{Path, PathBuf};
use walkdir::WalkDir;

/// A local file and the name it is offered under.
pub struct Collected {
    pub path: PathBuf,
    pub name: String,
}

/// Expands a file or folder. The names of files in a folder start with the
/// name of the folder, so that the receiver can rebuild it.
pub fn collect(path: &Path) -> std::io::Result<Vec<Collected>> {
    let metadata = std::fs::metadata(path)?;
    let root = path
        .file_name()
        .map(|name| name.to_string_lossy().into_owned())
        .unwrap_or_else(|| "Untitled".to_string());
    if !metadata.is_dir() {
        return Ok(vec![Collected {
            path: path.to_path_buf(),
            name: root,
        }]);
    }

    let mut files = Vec::new();
    for entry in WalkDir::new(path).min_depth(1).sort_by_file_name() {
        let entry = entry?;
        if !entry.file_type().is_file() || entry.file_name() == ".DS_Store" {
            continue;
        }
        let relative = entry.path().strip_prefix(path).expect("inside of the root");
        let name = std::iter::once(root.clone())
            .chain(
                relative
                    .components()
                    .map(|component| component.as_os_str().to_string_lossy().into_owned()),
            )
            .collect::<Vec<_>>()
            .join("/");
        files.push(Collected {
            path: entry.into_path(),
            name,
        });
    }
    Ok(files)
}

/// Where the files of one incoming transfer are saved.
pub struct Destination {
    dir: PathBuf,
    /// Maps the folders of the sender to the ones created for them.
    folders: HashMap<String, PathBuf>,
}

/// A file created for an upload.
pub struct Allocated {
    pub path: PathBuf,
    /// The file itself, or the outermost folder that was created for it.
    pub top: PathBuf,
}

impl Destination {
    pub fn new(dir: PathBuf) -> Self {
        Self {
            dir,
            folders: HashMap::new(),
        }
    }

    /// Creates an empty file for `name`. Existing files and folders are never
    /// touched: a number is appended to the name instead.
    ///
    /// `name` is chosen by the sender and not trusted. Every part of it is
    /// sanitized and parts like `..` are dropped, so it cannot point outside
    /// of the destination.
    pub fn allocate(&mut self, name: &str) -> std::io::Result<Allocated> {
        let mut parts: Vec<String> = name
            .split(['/', '\\'])
            .filter(|part| !part.is_empty() && *part != "." && *part != "..")
            .map(|part| sanitize(part, Rules::current()))
            .collect();
        let file_name = parts.pop().unwrap_or_else(|| "Untitled".to_string());
        std::fs::create_dir_all(&self.dir)?;

        let Some((root, inner)) = parts.split_first() else {
            let path = create_unique(&self.dir, &file_name, |path| {
                std::fs::File::create_new(path).map(drop)
            })?;
            return Ok(Allocated {
                top: path.clone(),
                path,
            });
        };

        let top = match self.folders.get(root) {
            Some(top) => top.clone(),
            None => {
                let top = create_unique(&self.dir, root, |path| std::fs::create_dir(path))?;
                self.folders.insert(root.clone(), top.clone());
                top
            }
        };
        let parent = inner.iter().fold(top.clone(), |dir, part| dir.join(part));
        std::fs::create_dir_all(&parent)?;
        let path = create_unique(&parent, &file_name, |path| {
            std::fs::File::create_new(path).map(drop)
        })?;
        Ok(Allocated { path, top })
    }
}

fn create_unique(
    dir: &Path,
    name: &str,
    create: impl Fn(&Path) -> std::io::Result<()>,
) -> std::io::Result<PathBuf> {
    let (stem, extension) = match name.rsplit_once('.') {
        Some((stem, extension)) if !stem.is_empty() => (stem, format!(".{extension}")),
        _ => (name, String::new()),
    };
    let mut path = dir.join(name);
    let mut number = 1;
    loop {
        match create(&path) {
            Err(err) if err.kind() == ErrorKind::AlreadyExists => {
                number += 1;
                path = dir.join(format!("{stem} {number}{extension}"));
            }
            result => return result.map(|()| path),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn temp_dir() -> PathBuf {
        let dir = std::env::temp_dir().join(format!("localsend-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn keeps_existing_files() {
        let dir = temp_dir();
        let mut destination = Destination::new(dir.clone());
        let names: Vec<_> = (0..3)
            .map(|_| destination.allocate("a.tar.gz").unwrap().path)
            .collect();
        assert_eq!(
            names,
            [
                dir.join("a.tar.gz"),
                dir.join("a.tar 2.gz"),
                dir.join("a.tar 3.gz")
            ]
        );
    }

    #[test]
    fn rebuilds_folders_without_merging_into_existing_ones() {
        let dir = temp_dir();
        std::fs::create_dir(dir.join("Trip")).unwrap();
        let mut destination = Destination::new(dir.clone());
        let a = destination.allocate("Trip/a.jpg").unwrap();
        let b = destination.allocate("Trip/day 1/b.jpg").unwrap();
        assert_eq!(a.path, dir.join("Trip 2/a.jpg"));
        assert_eq!(b.path, dir.join("Trip 2/day 1/b.jpg"));
        assert_eq!(a.top, dir.join("Trip 2"));
        assert_eq!(b.top, a.top);
    }

    #[test]
    fn names_cannot_leave_the_destination() {
        let dir = temp_dir();
        let mut destination = Destination::new(dir.clone());
        for name in [
            "../../evil",
            "/etc/passwd",
            "a/../../../b",
            "..\\..\\c",
            "",
            "..",
            "/",
            "a/..",
        ] {
            let allocated = destination.allocate(name).unwrap();
            assert!(allocated.path.starts_with(&dir), "{name}");
            let canonical = allocated.path.canonicalize().unwrap();
            assert!(canonical.starts_with(dir.canonicalize().unwrap()), "{name}");
            assert!(allocated.top.parent() == Some(dir.as_path()), "{name}");
        }
    }

    #[test]
    fn collects_folders_recursively() {
        let dir = temp_dir();
        let root = dir.join("Photos");
        std::fs::create_dir_all(root.join("x/y")).unwrap();
        std::fs::write(root.join("a.txt"), "a").unwrap();
        std::fs::write(root.join("x/y/b.txt"), "b").unwrap();
        std::fs::write(root.join(".DS_Store"), "").unwrap();
        let names: Vec<_> = collect(&root)
            .unwrap()
            .into_iter()
            .map(|file| file.name)
            .collect();
        assert_eq!(names, ["Photos/a.txt", "Photos/x/y/b.txt"]);
        assert!(collect(&dir.join("missing")).is_err());
    }
}
