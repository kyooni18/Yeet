//! IPC face of the embedded Yeet semantic gateway (`yeet::remote::embedded`). The UI speaks the
//! same protocol it would speak to a Remote WebSocket; each message is one `gateway_send` call
//! and every reply arrives on a Tauri channel.

use std::{
    collections::HashMap,
    sync::{
        atomic::{AtomicU32, Ordering},
        Arc, Mutex,
    },
};

use serde::Serialize;
use serde_json::{json, Value};
use tauri::{ipc::{Channel, InvokeBody, Request}, State};
use yeet::remote::embedded::{EmbeddedConnection, EmbeddedGateway};

use crate::{config::NativeConfig, Shared};

type Connections = Arc<Mutex<HashMap<u32, EmbeddedConnection>>>;

#[derive(Default)]
pub struct Gateway {
    inner: EmbeddedGateway,
    connections: Connections,
    next: AtomicU32,
}

#[derive(Clone, Serialize)]
#[serde(tag = "event", content = "data", rename_all = "snake_case")]
pub enum GatewayEvent {
    Message(String),
    Closed,
}

#[tauri::command]
pub fn gateway_info(gateway: State<'_, Gateway>, shared: State<'_, Shared>) -> Value {
    let mut info = gateway.inner.protocol_info();
    let workspace = NativeConfig::load(&shared.directory).ok().and_then(|config| config.workspace);
    info["defaultWorkspace"] = json!(workspace);
    info
}

#[tauri::command]
pub fn gateway_open(gateway: State<'_, Gateway>, on_event: Channel<GatewayEvent>) -> u32 {
    let id = gateway.next.fetch_add(1, Ordering::Relaxed) + 1;
    let connections = Arc::clone(&gateway.connections);
    let (connection, run) = gateway.inner.open(move |message| match message {
        Some(text) => {
            let _ = on_event.send(GatewayEvent::Message(text));
        }
        None => {
            connections.lock().unwrap().remove(&id);
            let _ = on_event.send(GatewayEvent::Closed);
        }
    });
    gateway.connections.lock().unwrap().insert(id, connection);
    tauri::async_runtime::spawn(run);
    id
}

#[tauri::command]
pub fn gateway_send(gateway: State<'_, Gateway>, id: u32, text: String) -> Result<(), String> {
    let connections = gateway.connections.lock().unwrap();
    let connection = connections.get(&id).ok_or("the gateway connection is closed")?;
    connection.send(text).map_err(|error| error.to_string())
}

#[tauri::command]
pub fn gateway_close(gateway: State<'_, Gateway>, id: u32) {
    // Dropping the sender ends the connection's task, which then reports `Closed`.
    gateway.connections.lock().unwrap().remove(&id);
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
    gateway.inner.store_attachment(media_type, bytes.clone(), name).map_err(|error| error.to_string())
}

#[tauri::command]
pub fn gateway_remove_attachment(gateway: State<'_, Gateway>, id: String) -> Result<bool, String> {
    gateway.inner.remove_attachment(&id).map_err(|error| error.to_string())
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
