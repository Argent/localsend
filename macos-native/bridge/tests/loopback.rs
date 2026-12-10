//! Two engines on this machine that send files to each other, driven through
//! the C ABI like the app does.

use serde_json::{Value, json};
use std::ffi::{CStr, CString, c_char, c_void};
use std::path::PathBuf;
use std::sync::atomic::{AtomicU16, Ordering};
use std::sync::{Condvar, Mutex};
use std::time::{Duration, Instant};

use localsend_bridge::{
    localsend_command, localsend_free_string, localsend_generate_identity, localsend_start,
    localsend_stop,
};

#[derive(Default)]
struct Inbox {
    events: Mutex<Vec<Value>>,
    changed: Condvar,
}

extern "C" fn on_event(context: *mut c_void, json: *const c_char) {
    let inbox = unsafe { &*context.cast::<Inbox>() };
    let json = unsafe { CStr::from_ptr(json) }.to_str().unwrap();
    inbox
        .events
        .lock()
        .unwrap()
        .push(serde_json::from_str(json).unwrap());
    inbox.changed.notify_all();
}

fn new_identity() -> Value {
    let json = localsend_generate_identity();
    let identity = serde_json::from_slice(unsafe { CStr::from_ptr(json) }.to_bytes()).unwrap();
    unsafe { localsend_free_string(json) };
    identity
}

struct Peer {
    engine: *mut c_void,
    inbox: Box<Inbox>,
    dir: PathBuf,
    port: u16,
    fingerprint: String,
}

static NEXT_PORT: AtomicU16 = AtomicU16::new(54100);

impl Peer {
    fn start(alias: &str, pin: Option<&str>) -> Self {
        let dir = std::env::temp_dir().join(format!("localsend-test-{}", uuid::Uuid::new_v4()));
        let port = NEXT_PORT.fetch_add(20, Ordering::SeqCst);
        Self::start_in(dir, alias, pin, port, &new_identity(), Value::Null)
    }

    fn start_in(
        dir: PathBuf,
        alias: &str,
        pin: Option<&str>,
        port: u16,
        identity: &Value,
        link: Value,
    ) -> Self {
        let inbox = Box::<Inbox>::default();
        let config = json!({
            "alias": alias, "identity": identity, "destination": dir.join("received"),
            "port": port, "discoveryPort": port + 10, "pin": pin, "scan": false, "link": link,
        });
        let config = CString::new(config.to_string()).unwrap();
        let context = (&raw const *inbox).cast_mut().cast();
        let engine = unsafe { localsend_start(config.as_ptr(), on_event, context) };
        let mut peer = Peer {
            engine,
            inbox,
            dir,
            port: 0,
            fingerprint: String::new(),
        };
        let started = peer.wait("started");
        peer.port = started["port"].as_u64().unwrap() as u16;
        peer.fingerprint = started["fingerprint"].as_str().unwrap().to_string();
        peer
    }

    fn command(&self, command: Value) {
        let command = CString::new(command.to_string()).unwrap();
        unsafe { localsend_command(self.engine, command.as_ptr()) };
    }

    fn wait_for(&self, what: &str, matches: impl Fn(&Value) -> bool) -> Value {
        let deadline = Instant::now() + Duration::from_secs(15);
        let mut events = self.inbox.events.lock().unwrap();
        loop {
            if let Some(index) = events.iter().position(&matches) {
                return events.remove(index);
            }
            let left = deadline.saturating_duration_since(Instant::now());
            assert!(!left.is_zero(), "no {what} in {events:#?}");
            events = self.inbox.changed.wait_timeout(events, left).unwrap().0;
        }
    }

    fn wait(&self, kind: &str) -> Value {
        self.wait_for(kind, |event| event["type"] == kind)
    }

    fn find(&self, other: &Peer) {
        self.command(json!({"type": "probe", "id": "p", "host": "127.0.0.1", "port": other.port}));
        assert_eq!(
            self.wait("probed")["fingerprint"],
            other.fingerprint.as_str()
        );
        self.wait_for("device", |event| {
            event["type"] == "devices"
                && event["devices"]
                    .as_array()
                    .unwrap()
                    .iter()
                    .any(|d| d["fingerprint"] == other.fingerprint.as_str() && d["online"] == true)
        });
    }

    fn send(&self, id: &str, to: &Peer, items: Value, pin: Option<&str>) {
        self.command(json!({
            "type": "send", "id": id, "fingerprint": to.fingerprint, "items": items, "pin": pin,
        }));
    }

    fn accept(&self, incoming: &Value) {
        let ids: Vec<_> = incoming["files"]
            .as_array()
            .unwrap()
            .iter()
            .map(|file| file["id"].clone())
            .collect();
        self.command(json!({"type": "answer", "sessionId": incoming["sessionId"], "accept": ids}));
    }

    fn file(&self, name: &str, content: impl AsRef<[u8]>) -> PathBuf {
        let path = self.dir.join("local").join(name);
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        std::fs::write(&path, content).unwrap();
        path
    }

    fn received(&self, name: &str) -> Vec<u8> {
        std::fs::read(self.dir.join("received").join(name)).unwrap()
    }
}

impl Drop for Peer {
    fn drop(&mut self) {
        unsafe { localsend_stop(self.engine) };
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

fn pair() -> (Peer, Peer) {
    let a = Peer::start("Sender", None);
    let b = Peer::start("Receiver", None);
    a.find(&b);
    (a, b)
}

#[test]
fn sends_files_and_folders() {
    let (a, b) = pair();
    let big: Vec<u8> = (0..20_000_000u32).map(|i| (i % 251) as u8).collect();
    let file = a.file("big.bin", &big);
    a.file("Trip/a.txt", "one");
    a.file("Trip/day/b.txt", "two");
    a.file("empty.txt", "");
    let items = json!([
        {"kind": "file", "path": file},
        {"kind": "file", "path": a.dir.join("local/Trip")},
        {"kind": "file", "path": a.dir.join("local/empty.txt")},
        {"kind": "text", "text": "hello"},
    ]);
    a.send("1", &b, items, None);

    let incoming = b.wait("incoming");
    assert_eq!(incoming["alias"], "Sender");
    assert_eq!(incoming["fingerprint"], a.fingerprint.as_str());
    assert_eq!(incoming["files"].as_array().unwrap().len(), 5);
    assert_eq!(incoming["message"], Value::Null);
    b.accept(&incoming);

    let sent = a.wait("sendEnded");
    assert_eq!(sent["outcome"], "sent", "{sent}");
    let received = b.wait("receiveEnded");
    assert_eq!(received["outcome"], "finished");
    assert_eq!(received["finishedFiles"], 5);
    assert_eq!(received["paths"].as_array().unwrap().len(), 4);
    assert_eq!(b.received("big.bin"), big);
    assert_eq!(b.received("Trip/a.txt"), b"one");
    assert_eq!(b.received("Trip/day/b.txt"), b"two");
    assert_eq!(b.received("empty.txt"), b"");
    assert_eq!(b.received("Text.txt"), b"hello");
}

#[test]
fn sends_text_as_message() {
    let (a, b) = pair();
    a.send("1", &b, json!([{"kind": "text", "text": "héllo 🍅"}]), None);
    let incoming = b.wait("incoming");
    assert_eq!(incoming["message"], "héllo 🍅");
    b.command(json!({"type": "answer", "sessionId": incoming["sessionId"], "accept": []}));
    assert_eq!(a.wait("sendEnded")["outcome"], "sent");
    // The next transfer is not blocked.
    a.send("2", &b, json!([{"kind": "text", "text": "again"}]), None);
    assert_eq!(b.wait("incoming")["message"], "again");
}

#[test]
fn reports_declined_transfers() {
    let (a, b) = pair();
    let file = a.file("x.txt", "x");
    a.send("1", &b, json!([{"kind": "file", "path": file}]), None);
    let incoming = b.wait("incoming");
    b.command(json!({"type": "answer", "sessionId": incoming["sessionId"], "accept": null}));
    assert_eq!(a.wait("sendEnded")["outcome"], "declined");
}

#[test]
fn sender_can_cancel_while_waiting() {
    let (a, b) = pair();
    let file = a.file("x.txt", "x");
    a.send("1", &b, json!([{"kind": "file", "path": file}]), None);
    let incoming = b.wait("incoming");
    a.command(json!({"type": "cancelSend", "id": "1"}));
    assert_eq!(a.wait("sendEnded")["outcome"], "cancelled");
    assert_eq!(
        b.wait("incomingAborted")["sessionId"],
        incoming["sessionId"]
    );
}

#[test]
fn both_sides_can_cancel_a_running_transfer() {
    for by_sender in [true, false] {
        let (a, b) = pair();
        // The sender is only known to the receiver once it was contacted.
        b.find(&a);
        let file = a.file("huge.bin", vec![7u8; 800_000_000]);
        a.send("1", &b, json!([{"kind": "file", "path": file}]), None);
        let incoming = b.wait("incoming");
        b.accept(&incoming);
        b.wait("receiveProgress");
        if by_sender {
            a.command(json!({"type": "cancelSend", "id": "1"}));
            assert_eq!(a.wait("sendEnded")["outcome"], "cancelled");
            let outcome = b.wait("receiveEnded")["outcome"].clone();
            assert!(
                outcome == "cancelled" || outcome == "incomplete",
                "{outcome}"
            );
        } else {
            let session = &incoming["sessionId"];
            b.command(json!({"type": "cancelReceive", "sessionId": session}));
            assert_eq!(b.wait("receiveEnded")["outcome"], "stopped");
            assert_eq!(a.wait("sendEnded")["outcome"], "cancelledByPeer");
        }
        // The incomplete file is removed, and a new transfer can start.
        let deadline = Instant::now() + Duration::from_secs(10);
        while b.dir.join("received/huge.bin").exists() {
            assert!(Instant::now() < deadline, "incomplete file was kept");
            std::thread::sleep(Duration::from_millis(50));
        }
        a.send("2", &b, json!([{"kind": "text", "text": "hi"}]), None);
        b.wait("incoming");
    }
}

#[test]
fn asks_for_the_pin() {
    let a = Peer::start("Sender", None);
    let b = Peer::start("Receiver", Some("1234"));
    a.find(&b);
    let items = json!([{"kind": "text", "text": "secret"}]);
    a.send("1", &b, items.clone(), None);
    let ended = a.wait("sendEnded");
    assert_eq!(ended["outcome"], "pinRequired");
    assert_eq!(ended["error"], Value::Null);
    a.send("2", &b, items.clone(), Some("0000"));
    let ended = a.wait("sendEnded");
    assert_eq!(ended["outcome"], "pinRequired");
    assert!(ended["error"].is_string());
    a.send("3", &b, items, Some("1234"));
    b.wait("incoming");
}

#[test]
fn reports_unreachable_and_unknown_devices() {
    let (a, b) = pair();
    let fingerprint = b.fingerprint.clone();
    drop(b);
    let send = |id: &str, fingerprint: &str| {
        a.command(json!({
            "type": "send", "id": id, "fingerprint": fingerprint,
            "items": [{"kind": "text", "text": "x"}], "pin": null,
        }));
        a.wait("sendEnded")["outcome"].clone()
    };
    assert_eq!(send("1", &fingerprint), "unreachable");
    assert_eq!(send("2", "nobody"), "unreachable");
    // The device disappears after it missed some checks.
    a.command(json!({"type": "refresh"}));
    a.wait_for("offline device", |event| {
        event["type"] == "devices" && event["devices"][0]["online"] == false
    });
}

#[test]
fn reports_empty_and_unreadable_items() {
    let (a, b) = pair();
    std::fs::create_dir_all(a.dir.join("local/empty")).unwrap();
    let send = |id: &str, path: PathBuf| {
        a.send(id, &b, json!([{"kind": "file", "path": path}]), None);
        a.wait("sendEnded")
    };
    assert_eq!(send("1", a.dir.join("local/empty"))["outcome"], "empty");
    let missing = send("2", a.dir.join("local/missing.txt"));
    assert_eq!(missing["outcome"], "failed");
    assert!(missing["error"].as_str().unwrap().contains("missing.txt"));
    let locked = a.dir.join("local/locked.txt");
    std::fs::write(&locked, "x").unwrap();
    std::fs::set_permissions(&locked, std::os::unix::fs::PermissionsExt::from_mode(0o000)).unwrap();
    let locked = send("3", locked);
    assert_eq!(locked["outcome"], "failed");
    assert!(locked["error"].as_str().unwrap().contains("locked.txt"));
}

#[test]
fn partially_accepted_transfers_send_only_the_accepted_files() {
    let (a, b) = pair();
    let items = json!([
        {"kind": "file", "path": a.file("yes.txt", "yes")},
        {"kind": "file", "path": a.file("no.txt", "no")},
    ]);
    a.send("1", &b, items, None);
    let incoming = b.wait("incoming");
    let files = incoming["files"].as_array().unwrap();
    let yes = files.iter().find(|file| file["name"] == "yes.txt").unwrap();
    b.command(json!({
        "type": "answer", "sessionId": incoming["sessionId"], "accept": [yes["id"]],
    }));
    assert_eq!(a.wait("sendEnded")["outcome"], "sent");
    assert_eq!(b.wait("receiveEnded")["finishedFiles"], 1);
    assert_eq!(b.received("yes.txt"), b"yes");
    assert!(!b.dir.join("received/no.txt").exists());
}

#[test]
fn keeps_its_identity_and_avoids_taken_ports() {
    let dir = std::env::temp_dir().join(format!("localsend-test-{}", uuid::Uuid::new_v4()));
    let port = NEXT_PORT.fetch_add(20, Ordering::SeqCst);
    let identity = new_identity();
    let start = |alias| Peer::start_in(dir.clone(), alias, None, port, &identity, Value::Null);
    let first = start("One");
    let second = start("Two");
    assert_eq!(first.fingerprint, identity["certificateHash"]);
    assert_eq!(first.port, port);
    assert_eq!(second.port, port + 1);
    assert_eq!(first.fingerprint, second.fingerprint);
    drop(second);
    drop(first);
    // The port is free again as soon as the engine has stopped.
    let third = start("Three");
    assert_eq!(third.port, port);
}

#[test]
fn reports_why_it_cannot_start() {
    let inbox = Inbox::default();
    let config = json!({
        "alias": "x", "identity": {"certificate": "?", "privateKey": "?"},
        "destination": "/tmp", "port": 0,
    });
    let config = CString::new(config.to_string()).unwrap();
    let context = (&raw const inbox).cast_mut().cast();
    let engine = unsafe { localsend_start(config.as_ptr(), on_event, context) };
    assert!(engine.is_null());
    assert_eq!(inbox.events.lock().unwrap()[0]["type"], "failed");
}

fn curl(arguments: &[&str]) -> Vec<u8> {
    let output = std::process::Command::new("curl")
        .args(["--silent", "--max-time", "10"])
        .args(arguments)
        .output()
        .unwrap();
    output.stdout
}

#[test]
fn shares_files_with_browsers() {
    let dir = std::env::temp_dir().join(format!("localsend-test-{}", uuid::Uuid::new_v4()));
    std::fs::create_dir_all(dir.join("Trip")).unwrap();
    std::fs::write(dir.join("Trip/a.txt"), "one").unwrap();
    let port = NEXT_PORT.fetch_add(20, Ordering::SeqCst);
    let link = json!({"mode": "share", "paths": [dir.join("Trip")]});
    let peer = Peer::start_in(dir, "Host", None, port, &new_identity(), link);
    let base = format!("http://127.0.0.1:{}", peer.port);
    assert!(String::from_utf8_lossy(&curl(&[&base])).contains("<html"));

    let prepare = format!("{base}/api/localsend/v2/prepare-download");
    for accept in [false, true] {
        let request = prepare.clone();
        let browser = std::thread::spawn(move || curl(&["-X", "POST", &request]));
        let request = peer.wait("linkRequest");
        assert_eq!(request["ip"], "127.0.0.1");
        let id = &request["sessionId"];
        peer.command(json!({"type": "answerLink", "sessionId": id, "accept": accept}));
        let answer: Value = serde_json::from_slice(&browser.join().unwrap()).unwrap();
        assert_eq!(answer["files"].is_object(), accept, "{answer}");
        if accept {
            let file = answer["files"]
                .as_object()
                .unwrap()
                .values()
                .next()
                .unwrap();
            assert_eq!(file["fileName"], "Trip/a.txt");
            let download = format!(
                "{base}/api/localsend/v2/download?sessionId={}&fileId={}",
                answer["sessionId"].as_str().unwrap(),
                file["id"].as_str().unwrap()
            );
            assert_eq!(curl(&[&download]), b"one");
        }
    }
}

#[test]
fn receives_files_from_browsers() {
    let dir = std::env::temp_dir().join(format!("localsend-test-{}", uuid::Uuid::new_v4()));
    let port = NEXT_PORT.fetch_add(20, Ordering::SeqCst);
    let link = json!({"mode": "receive"});
    let peer = Peer::start_in(dir, "Host", None, port, &new_identity(), link);
    let base = format!("http://127.0.0.1:{}", peer.port);
    let page = String::from_utf8_lossy(&curl(&[&base])).into_owned();
    assert!(page.contains("prepare-upload"), "{page}");

    let prepare = format!("{base}/api/localsend/v2/prepare-upload");
    let body = json!({
        "info": {"alias": "Firefox", "version": "2.1", "deviceModel": null, "deviceType": "web",
                 "fingerprint": "x", "port": 0, "protocol": "http", "download": false},
        "files": {"1": {"id": "1", "fileName": "a.txt", "size": 3, "fileType": "text/plain"}},
    });
    let browser = std::thread::spawn(move || {
        curl(&[
            "-H",
            "Content-Type: application/json",
            "-d",
            &body.to_string(),
            &prepare,
        ])
    });
    let incoming = peer.wait("incoming");
    assert_eq!(
        incoming["fingerprint"],
        Value::Null,
        "nothing proves who it is"
    );
    peer.accept(&incoming);
    let answer: Value = serde_json::from_slice(&browser.join().unwrap()).unwrap();
    let upload = format!(
        "{base}/api/localsend/v2/upload?sessionId={}&fileId=1&token={}",
        answer["sessionId"].as_str().unwrap(),
        answer["files"]["1"].as_str().unwrap()
    );
    curl(&[
        "-H",
        "Content-Type: application/octet-stream",
        "--data-binary",
        "one",
        &upload,
    ]);
    assert_eq!(peer.wait("receiveEnded")["outcome"], "finished");
    assert_eq!(peer.received("a.txt"), b"one");
}
