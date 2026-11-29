//! IPC face of the Yeet semantic gateway. The UI speaks the same protocol it would speak to a Remote
//! WebSocket; each message is one `gateway_send` call and every reply arrives on a Tauri channel.
//!
//! The gateway is the Swift harness's `yeet gateway`, spawned once and spoken to in JSON lines over
//! stdin/stdout. `yeet` is found at `$YEET_BIN`, next to this executable, in `~/.local/bin`, or on `PATH`.

use std::{
    collections::HashMap,
    io::{BufRead, BufReader, Write},
    path::PathBuf,
    process::{Child, ChildStdin, Command, Stdio},
    sync::{
        atomic::{AtomicU32, Ordering},
        mpsc, Arc, Mutex,
    },
    time::Duration,
};

use base64::Engine;
use serde::Serialize;
use serde_json::{json, Value};
use tauri::{ipc::{Channel, InvokeBody, Request}, State};

use crate::{config::NativeConfig, Shared};

type Channels = Arc<Mutex<HashMap<u32, Channel<GatewayEvent>>>>;
type Replies = Arc<Mutex<HashMap<u32, mpsc::Sender<Value>>>>;

pub struct Gateway {
    swift: Option<SwiftGateway>,
    next: AtomicU32,
}

impl Default for Gateway {
    fn default() -> Self {
        let swift = SwiftGateway::spawn();
        if swift.is_none() {
            eprintln!("yeet: the yeet binary was not found; install it or set YEET_BIN");
        }
        Gateway { swift, next: AtomicU32::new(0) }
    }
}

impl Gateway {
    fn swift(&self) -> Result<&SwiftGateway, String> {
        self.swift.as_ref().ok_or_else(|| "the yeet binary was not found; install it or set YEET_BIN".to_owned())
    }
}

#[derive(Clone, Serialize)]
#[serde(tag = "event", content = "data", rename_all = "snake_case")]
pub enum GatewayEvent {
    Message(String),
    Closed,
}

/// The Swift gateway process: requests go to its stdin, and a reader thread routes its stdout lines to the
/// connections' channels or to the request waiting for an answer.
struct SwiftGateway {
    _child: Mutex<Child>,
    stdin: Mutex<ChildStdin>,
    channels: Channels,
    replies: Replies,
    next_request: AtomicU32,
}

impl SwiftGateway {
    fn binary() -> Option<PathBuf> {
        let path_entries = std::env::var_os("PATH")
            .map(|path| std::env::split_paths(&path).map(|dir| dir.join("yeet")).collect::<Vec<_>>())
            .unwrap_or_default();
        let candidates = [
            std::env::var_os("YEET_BIN").map(PathBuf::from),
            std::env::current_exe().ok().and_then(|exe| exe.parent().map(|dir| dir.join("yeet"))),
            dirs::home_dir().map(|home| home.join(".local/bin/yeet")),
        ];
        candidates.into_iter().flatten().chain(path_entries).find(|path| path.is_file())
    }

    fn spawn() -> Option<Self> {
        let mut child = Command::new(Self::binary()?)
            .arg("gateway")
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::inherit())
            .spawn()
            .ok()?;
        let stdin = child.stdin.take()?;
        let stdout = child.stdout.take()?;
        let channels = Channels::default();
        let replies = Replies::default();
        let (routes, answers) = (Arc::clone(&channels), Arc::clone(&replies));
        std::thread::spawn(move || {
            for line in BufReader::new(stdout).lines() {
                let Ok(line) = line else { break };
                let Ok(value) = serde_json::from_str::<Value>(&line) else { continue };
                if let Some(conn) = value.get("conn").and_then(Value::as_u64) {
                    let conn = conn as u32;
                    match value.get("event").and_then(Value::as_str) {
                        Some("message") => {
                            let text = value.get("text").and_then(Value::as_str).unwrap_or_default().to_owned();
                            if let Some(channel) = routes.lock().unwrap().get(&conn) {
                                let _ = channel.send(GatewayEvent::Message(text));
                            }
                        }
                        Some("closed") => {
                            if let Some(channel) = routes.lock().unwrap().remove(&conn) {
                                let _ = channel.send(GatewayEvent::Closed);
                            }
                        }
                        _ => {}
                    }
                } else if let Some(id) = value.get("id").and_then(Value::as_u64) {
                    if let Some(reply) = answers.lock().unwrap().remove(&(id as u32)) {
                        let _ = reply.send(value);
                    }
                }
            }
            // The process ended: every connection is closed.
            for (_, channel) in routes.lock().unwrap().drain() {
                let _ = channel.send(GatewayEvent::Closed);
            }
        });
        Some(SwiftGateway {
            _child: Mutex::new(child),
            stdin: Mutex::new(stdin),
            channels,
            replies,
            next_request: AtomicU32::new(0),
        })
    }

    fn write(&self, request: Value) -> Result<(), String> {
        let mut stdin = self.stdin.lock().unwrap();
        writeln!(stdin, "{request}").and_then(|_| stdin.flush()).map_err(|_| "the gateway is not running".to_owned())
    }

    /// Sends a request with an id and waits for its answer.
    fn request(&self, mut request: Value) -> Result<Value, String> {
        let id = self.next_request.fetch_add(1, Ordering::Relaxed) + 1;
        let (sender, receiver) = mpsc::channel();
        self.replies.lock().unwrap().insert(id, sender);
        request["id"] = json!(id);
        self.write(request)?;
        receiver.recv_timeout(Duration::from_secs(30)).map_err(|_| {
            self.replies.lock().unwrap().remove(&id);
            "the gateway did not answer".to_owned()
        })
    }
}

#[tauri::command]
pub fn gateway_info(gateway: State<'_, Gateway>, shared: State<'_, Shared>) -> Value {
    let mut info = gateway
        .swift()
        .and_then(|swift| swift.request(json!({ "op": "info" })))
        .ok()
        .and_then(|answer| answer.get("info").cloned())
        .unwrap_or_else(|| json!({}));
    let workspace = NativeConfig::load(&shared.directory).ok().and_then(|config| config.workspace);
    info["defaultWorkspace"] = json!(workspace);
    info
}

#[tauri::command]
pub fn gateway_open(gateway: State<'_, Gateway>, on_event: Channel<GatewayEvent>) -> u32 {
    let id = gateway.next.fetch_add(1, Ordering::Relaxed) + 1;
    match &gateway.swift {
        Some(swift) => {
            swift.channels.lock().unwrap().insert(id, on_event.clone());
            if swift.write(json!({ "op": "open", "conn": id })).is_err() {
                swift.channels.lock().unwrap().remove(&id);
                let _ = on_event.send(GatewayEvent::Closed);
            }
        }
        None => {
            let _ = on_event.send(GatewayEvent::Closed);
        }
    }
    id
}

#[tauri::command]
pub fn gateway_send(gateway: State<'_, Gateway>, id: u32, text: String) -> Result<(), String> {
    let swift = gateway.swift()?;
    if !swift.channels.lock().unwrap().contains_key(&id) {
        return Err("the gateway connection is closed".into());
    }
    swift.write(json!({ "op": "send", "conn": id, "text": text }))
}

#[tauri::command]
pub fn gateway_close(gateway: State<'_, Gateway>, id: u32) {
    // The gateway answers with `closed`, which reports `Closed` on the channel.
    if let Some(swift) = &gateway.swift {
        let _ = swift.write(json!({ "op": "close", "conn": id }));
    }
}

/// Raw bytes in the body; `content-type` and `x-yeet-name` (percent-encoded) in the headers.
#[tauri::command]
pub fn gateway_store_attachment(gateway: State<'_, Gateway>, request: Request<'_>) -> Result<Value, String> {
    let InvokeBody::Raw(bytes) = request.body() else {
        return Err("attachment bytes are required".into());
    };
    let media_type = request
        .headers()
        .get("content-type")
        .and_then(|value| value.to_str().ok())
        .map(str::to_owned)
        .unwrap_or_else(|| "application/octet-stream".into());
    let name = request
        .headers()
        .get("x-yeet-name")
        .and_then(|value| value.to_str().ok())
        .map(percent_decode);
    let swift = gateway.swift()?;
    let data = base64::engine::general_purpose::STANDARD.encode(bytes);
    let answer = swift.request(json!({ "op": "attachment", "media_type": media_type, "name": name, "data": data }))?;
    match answer.get("attachment") {
        Some(attachment) => Ok(attachment.clone()),
        None => Err(answer.get("message").and_then(Value::as_str).unwrap_or("the attachment failed").to_owned()),
    }
}

#[tauri::command]
pub fn gateway_remove_attachment(gateway: State<'_, Gateway>, id: String) -> Result<bool, String> {
    let answer = gateway.swift()?.request(json!({ "op": "remove_attachment", "attachment": id }))?;
    Ok(answer.get("removed").and_then(Value::as_bool).unwrap_or(false))
}

fn percent_decode(value: &str) -> String {
    let bytes = value.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut index = 0;
    while index < bytes.len() {
        if bytes[index] == b'%' && index + 2 < bytes.len() {
            if let Ok(byte) = u8::from_str_radix(&value[index + 1..index + 3], 16) {
                out.push(byte);
                index += 3;
                continue;
            }
        }
        out.push(bytes[index]);
        index += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}
