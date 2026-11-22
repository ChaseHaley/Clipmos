use anyhow::{anyhow, Result};
use base64::Engine;
use futures_util::{SinkExt, StreamExt};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::collections::HashMap;
use std::process::Command;
use std::sync::Arc;
use tokio::sync::{mpsc, oneshot, Mutex};
use tokio_tungstenite::{connect_async, tungstenite::Message};
use uuid::Uuid;

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
pub struct ObsStatus {
    pub connected: bool,
    pub recording: bool,
    pub recording_paused: bool,
    pub record_timecode: String,
    pub last_error: Option<String>,
}

struct ActiveConnection {
    tx: mpsc::UnboundedSender<String>,
    pending: Arc<Mutex<HashMap<String, oneshot::Sender<Result<Value>>>>>,
    reader_abort: tokio::task::AbortHandle,
}

#[derive(Clone, Default)]
pub struct ObsManager {
    conn: Arc<Mutex<Option<ActiveConnection>>>,
    status: Arc<Mutex<ObsStatus>>,
}

impl ObsManager {
    pub fn new() -> Self {
        Self::default()
    }

    pub async fn status(&self) -> ObsStatus {
        self.status.lock().await.clone()
    }

    pub async fn is_connected(&self) -> bool {
        self.conn.lock().await.is_some()
    }

    pub async fn disconnect(&self) {
        if let Some(active) = self.conn.lock().await.take() {
            active.reader_abort.abort();
        }
        let mut st = self.status.lock().await;
        st.connected = false;
        st.recording = false;
        st.recording_paused = false;
        st.record_timecode.clear();
    }

    pub async fn connect(&self, host: &str, port: u16, password: &str) -> Result<ObsStatus> {
        self.disconnect().await;

        let url = format!("ws://{}:{}", host, port);
        let (ws_stream, _) = connect_async(&url)
            .await
            .map_err(|e| anyhow!("Failed to connect to OBS at {}: {}", url, e))?;

        let (mut write, mut read) = ws_stream.split();

        // 1. Wait for Hello (op 0)
        let hello_msg = read
            .next()
            .await
            .ok_or_else(|| anyhow!("OBS closed connection before Hello"))??;
        let hello_val: Value = serde_json::from_str(&hello_msg.to_text()?)?;
        if hello_val["op"].as_u64() != Some(0) {
            return Err(anyhow!("Unexpected OBS handshake message: {}", hello_val));
        }

        // 2. Build Identify (op 1) with optional SHA256 auth
        let mut identify_d = json!({
            "rpcVersion": 1,
            "eventSubscriptions": 0
        });

        if let Some(auth_obj) = hello_val["d"].get("authentication") {
            let challenge = auth_obj["challenge"].as_str().unwrap_or_default();
            let salt = auth_obj["salt"].as_str().unwrap_or_default();

            let mut hasher1 = Sha256::new();
            hasher1.update(password.as_bytes());
            hasher1.update(salt.as_bytes());
            let secret = base64::engine::general_purpose::STANDARD.encode(hasher1.finalize());

            let mut hasher2 = Sha256::new();
            hasher2.update(secret.as_bytes());
            hasher2.update(challenge.as_bytes());
            let auth_str = base64::engine::general_purpose::STANDARD.encode(hasher2.finalize());

            identify_d["authentication"] = Value::String(auth_str);
        }

        let identify = json!({ "op": 1, "d": identify_d });
        write.send(Message::Text(identify.to_string().into())).await?;

        // 3. Wait for Identified (op 2)
        let identified_msg = read
            .next()
            .await
            .ok_or_else(|| anyhow!("OBS closed connection during authentication (check password)"))??;
        let identified_val: Value = serde_json::from_str(&identified_msg.to_text()?)?;
        if identified_val["op"].as_u64() != Some(2) {
            return Err(anyhow!("OBS authentication failed: {}", identified_val));
        }

        // 4. Spawn background read/write loops
        let (tx, mut rx) = mpsc::unbounded_channel::<String>();
        let pending: Arc<Mutex<HashMap<String, oneshot::Sender<Result<Value>>>>> =
            Arc::new(Mutex::new(HashMap::new()));
        let pending_clone = pending.clone();
        let conn_ref = self.conn.clone();
        let status_ref = self.status.clone();

        let task = tokio::spawn(async move {
            let write_task = tokio::spawn(async move {
                while let Some(text) = rx.recv().await {
                    if write.send(Message::Text(text.into())).await.is_err() {
                        break;
                    }
                }
            });

            while let Some(msg) = read.next().await {
                let Ok(msg) = msg else { break };
                if let Message::Text(txt) = msg {
                    if let Ok(val) = serde_json::from_str::<Value>(&txt) {
                        if val["op"].as_u64() == Some(7) {
                            let req_id = val["d"]["requestId"].as_str().unwrap_or_default();
                            if let Some(sender) = pending_clone.lock().await.remove(req_id) {
                                let ok = val["d"]["requestStatus"]["result"]
                                    .as_bool()
                                    .unwrap_or(false);
                                if ok {
                                    let _ = sender.send(Ok(val["d"]["responseData"].clone()));
                                } else {
                                    let comment = val["d"]["requestStatus"]["comment"]
                                        .as_str()
                                        .unwrap_or("OBS request failed");
                                    let code = val["d"]["requestStatus"]["code"]
                                        .as_u64()
                                        .unwrap_or(0);
                                    let _ = sender.send(Err(anyhow!(
                                        "OBS error {}: {}",
                                        code,
                                        comment
                                    )));
                                }
                            }
                        }
                    }
                } else if matches!(msg, Message::Close(_)) {
                    break;
                }
            }

            write_task.abort();
            *conn_ref.lock().await = None;
            let mut st = status_ref.lock().await;
            st.connected = false;
            st.recording = false;
        });

        *self.conn.lock().await = Some(ActiveConnection {
            tx,
            pending,
            reader_abort: task.abort_handle(),
        });

        {
            let mut st = self.status.lock().await;
            st.connected = true;
            st.last_error = None;
        }

        let _ = self.refresh_record_status().await;
        Ok(self.status().await)
    }

    pub async fn request(&self, request_type: &str, request_data: Option<Value>) -> Result<Value> {
        let (tx, pending) = {
            let guard = self.conn.lock().await;
            let active = guard
                .as_ref()
                .ok_or_else(|| anyhow!("Not connected to OBS"))?;
            (active.tx.clone(), active.pending.clone())
        };

        let request_id = Uuid::new_v4().to_string();
        let (resp_tx, resp_rx) = oneshot::channel();
        pending.lock().await.insert(request_id.clone(), resp_tx);

        let mut d = json!({
            "requestType": request_type,
            "requestId": request_id,
        });
        if let Some(data) = request_data {
            d["requestData"] = data;
        }

        let payload = json!({ "op": 6, "d": d }).to_string();
        tx.send(payload)
            .map_err(|_| anyhow!("OBS connection closed"))?;

        tokio::time::timeout(std::time::Duration::from_secs(5), resp_rx)
            .await
            .map_err(|_| anyhow!("OBS request '{}' timed out", request_type))?
            .map_err(|_| anyhow!("OBS request '{}' canceled", request_type))?
    }

    pub async fn refresh_record_status(&self) -> Result<ObsStatus> {
        if !self.is_connected().await {
            return Ok(self.status().await);
        }
        let resp = self.request("GetRecordStatus", None).await?;
        let mut st = self.status.lock().await;
        st.connected = true;
        st.recording = resp["outputActive"].as_bool().unwrap_or(false);
        st.recording_paused = resp["outputPaused"].as_bool().unwrap_or(false);
        st.record_timecode = resp["outputTimecode"]
            .as_str()
            .unwrap_or("00:00:00")
            .to_string();
        Ok(st.clone())
    }

    pub async fn start_recording(&self, buffer_dir: &str) -> Result<ObsStatus> {
        let _ = std::fs::create_dir_all(buffer_dir);
        // Point OBS directly at our rolling buffer folder
        let _ = self
            .request(
                "SetRecordDirectory",
                Some(json!({ "recordDirectory": buffer_dir })),
            )
            .await;

        let st = self.refresh_record_status().await?;
        if !st.recording {
            self.request("StartRecord", None).await?;
        }
        self.refresh_record_status().await
    }

    pub async fn stop_recording(&self) -> Result<ObsStatus> {
        let st = self.refresh_record_status().await?;
        if st.recording {
            self.request("StopRecord", None).await?;
        }
        self.refresh_record_status().await
    }

    pub async fn split_record_file(&self) -> Result<()> {
        let _ = self.request("SplitRecordFile", None).await?;
        Ok(())
    }
}

pub fn launch_obs_minimized(obs_exe_path: &str, websocket_port: u16) -> Result<(), String> {
    let exe = std::path::Path::new(obs_exe_path);
    if !exe.exists() {
        return Err(format!("OBS executable not found at: {}", obs_exe_path));
    }
    let work_dir = exe
        .parent()
        .map(|p| p.to_path_buf())
        .unwrap_or_else(|| std::path::PathBuf::from("."));

    Command::new(exe)
        .current_dir(work_dir)
        .args([
            "--minimize-to-tray",
            "--disable-shutdown-check",
            "--websocket_port",
            &websocket_port.to_string(),
        ])
        .spawn()
        .map_err(|e| format!("Failed to launch OBS: {}", e))?;

    Ok(())
}
