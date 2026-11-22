use crate::config::{events_path, AppConfig};
use axum::{
    extract::{Request, State},
    http::StatusCode,
    response::{IntoResponse, Response},
    routing::{get, post},
    Json, Router,
};
use chrono::Utc;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::fs;
use std::net::SocketAddr;
use std::path::PathBuf;
use std::sync::{Arc, Mutex};
use tauri::{AppHandle, Emitter};
use tower_http::{cors::CorsLayer, services::ServeDir};
use uuid::Uuid;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TimelineEvent {
    pub id: String,
    pub timestamp_ms: i64,
    pub kind: String, // kill | headshot | multikill_2k..5k | death | round_start | round_end | bomb_* | bookmark | session_change
    pub label: String,
    pub game: String,
    pub map: Option<String>,
    #[serde(default)]
    pub mode: Option<String>,
    #[serde(default)]
    pub round: Option<u64>,
    #[serde(default)]
    pub activity: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
pub struct GsiStatus {
    pub listening: bool,
    pub port: u16,
    pub last_packet_ms: Option<i64>,
    pub current_map: Option<String>,
    pub round_phase: Option<String>,
}

/// Where the local player is according to GSI. A `session_change` marker is emitted on every
/// transition except the first packet after launch landing in the main menu.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
enum Cs2Location {
    /// No packet seen yet this run.
    #[default]
    Unknown,
    MainMenu,
    OnMap { map: String, mode: Option<String> },
}

impl Cs2Location {
    fn from_packet(map: Option<&str>, mode: Option<&str>) -> Self {
        match map {
            Some(map) => Self::OnMap {
                map: map.to_string(),
                mode: mode.map(str::to_string),
            },
            None => Self::MainMenu,
        }
    }

    /// Marker label for moving from `prev` to `self`, or None when nothing changed.
    fn session_label(&self, prev: &Self) -> Option<String> {
        if self == prev {
            return None;
        }
        match self {
            Self::Unknown => None,
            Self::MainMenu if *prev == Self::Unknown => None,
            Self::MainMenu => Some("Main Menu".to_string()),
            Self::OnMap { map, mode } => Some(format!(
                "{} · {}",
                mode.as_deref().unwrap_or("match"),
                map
            )),
        }
    }
}

#[derive(Default)]
struct PrevCs2State {
    round_kills: Option<u64>,
    round_killhs: Option<u64>,
    deaths: Option<u64>,
    mvps: Option<u64>,
    round_phase: Option<String>,
    bomb_state: Option<String>,
    location: Cs2Location,
    // Rolling kill timestamps (ms) for rapid multikill detection
    recent_kill_times: Vec<i64>,
}

#[derive(Clone)]
pub struct EventStore {
    events: Arc<Mutex<Vec<TimelineEvent>>>,
    gsi_status: Arc<Mutex<GsiStatus>>,
    prev_cs2: Arc<Mutex<PrevCs2State>>,
    multikill_window_ms: Arc<Mutex<i64>>,
}

impl EventStore {
    pub fn load(port: u16, multikill_window_secs: u64) -> Self {
        let loaded: Vec<TimelineEvent> = fs::read_to_string(events_path())
            .ok()
            .and_then(|s| serde_json::from_str(&s).ok())
            .unwrap_or_default();

        Self {
            events: Arc::new(Mutex::new(loaded)),
            gsi_status: Arc::new(Mutex::new(GsiStatus {
                listening: false,
                port,
                last_packet_ms: None,
                current_map: None,
                round_phase: None,
            })),
            prev_cs2: Arc::new(Mutex::new(PrevCs2State::default())),
            multikill_window_ms: Arc::new(Mutex::new((multikill_window_secs.max(3) * 1000) as i64)),
        }
    }

    pub fn set_multikill_window_secs(&self, secs: u64) {
        if let Ok(mut w) = self.multikill_window_ms.lock() {
            *w = (secs.max(3) * 1000) as i64;
        }
    }

    pub fn list(&self) -> Vec<TimelineEvent> {
        self.events
            .lock()
            .map(|e| e.clone())
            .unwrap_or_default()
    }

    pub fn status(&self) -> GsiStatus {
        self.gsi_status
            .lock()
            .map(|s| s.clone())
            .unwrap_or_default()
    }

    pub fn add_event(&self, evt: TimelineEvent, app: Option<&AppHandle>) {
        if let Ok(mut list) = self.events.lock() {
            list.push(evt.clone());
            // Cap stored events to avoid unbounded growth
            if list.len() > 2000 {
                let excess = list.len() - 2000;
                list.drain(0..excess);
            }
            if let Ok(json) = serde_json::to_string_pretty(&*list) {
                let _ = fs::write(events_path(), json);
            }
        }
        if let Some(app_handle) = app {
            let _ = app_handle.emit("timeline-event", &evt);
        }
    }

    pub fn prune_before(&self, cutoff_ms: i64) {
        if let Ok(mut list) = self.events.lock() {
            let before = list.len();
            list.retain(|e| e.timestamp_ms >= cutoff_ms);
            if list.len() != before {
                if let Ok(json) = serde_json::to_string_pretty(&*list) {
                    let _ = fs::write(events_path(), json);
                }
            }
        }
    }

    pub fn remove_range(&self, start_ms: i64, end_ms: i64) {
        if let Ok(mut list) = self.events.lock() {
            let before = list.len();
            list.retain(|e| e.timestamp_ms < start_ms || e.timestamp_ms > end_ms);
            if list.len() != before {
                if let Ok(json) = serde_json::to_string_pretty(&*list) {
                    let _ = fs::write(events_path(), json);
                }
            }
        }
    }

    pub fn clear_all(&self) {
        if let Ok(mut list) = self.events.lock() {
            list.clear();
            if let Ok(json) = serde_json::to_string_pretty(&*list) {
                let _ = fs::write(events_path(), json);
            }
        }
    }
}

#[derive(Clone)]
struct ServerState {
    store: EventStore,
    app: AppHandle,
}

fn extract_active_weapon(payload: &Value) -> Option<(String, String)> {
    let weapons = payload.pointer("/player/weapons")?.as_object()?;
    for (_slot, w) in weapons {
        if w.get("state").and_then(|s| s.as_str()) == Some("active") {
            let name = w.get("name").and_then(|s| s.as_str()).unwrap_or("");
            let wtype = w.get("type").and_then(|s| s.as_str()).unwrap_or("");
            return Some((name.to_string(), wtype.to_string()));
        }
    }
    None
}

fn pretty_weapon_tag(name: &str, wtype: &str, is_hs: bool) -> Option<String> {
    if wtype.eq_ignore_ascii_case("Knife") || name.contains("knife") || name.contains("bayonet") {
        return Some("Knife".to_string());
    }
    if name.contains("taser") {
        return Some("Zeus".to_string());
    }
    if wtype.eq_ignore_ascii_case("Grenade") {
        return Some("Nade".to_string());
    }
    match name {
        "weapon_awp" => Some("AWP".to_string()),
        "weapon_ssg08" => Some("Scout".to_string()),
        "weapon_deagle" => Some(if is_hs { "Juan Deag" } else { "Deagle" }.to_string()),
        "weapon_revolver" => Some("R8".to_string()),
        _ => None,
    }
}

async fn handle_cs2_gsi(
    State(state): State<ServerState>,
    Json(payload): Json<Value>,
) -> StatusCode {
    let now_ms = Utc::now().timestamp_millis();

    let map_name = payload
        .pointer("/map/name")
        .and_then(|v| v.as_str())
        .map(|s| s.to_string());
    let map_mode = payload
        .pointer("/map/mode")
        .and_then(|v| v.as_str())
        .map(|s| s.to_string());
    let map_round = payload
        .pointer("/map/round")
        .and_then(|v| v.as_u64());
    let activity = payload
        .pointer("/player/activity")
        .and_then(|v| v.as_str())
        .map(|s| s.to_string());
    let round_phase = payload
        .pointer("/round/phase")
        .and_then(|v| v.as_str())
        .map(|s| s.to_string());
    let bomb_state = payload
        .pointer("/round/bomb")
        .and_then(|v| v.as_str())
        .map(|s| s.to_string());

    // Only track the local player (provider.steamid == player.steamid) so spectating teammates doesn't log their kills as ours
    let provider_id = payload.pointer("/provider/steamid").and_then(|v| v.as_str());
    let player_id = payload.pointer("/player/steamid").and_then(|v| v.as_str());
    let is_local_player = match (provider_id, player_id) {
        (Some(a), Some(b)) => a == b,
        _ => true,
    };

    let round_kills = if is_local_player {
        payload
            .pointer("/player/state/round_kills")
            .and_then(|v| v.as_u64())
    } else {
        None
    };
    let round_killhs = if is_local_player {
        payload
            .pointer("/player/state/round_killhs")
            .and_then(|v| v.as_u64())
    } else {
        None
    };
    let deaths = if is_local_player {
        payload
            .pointer("/player/match_stats/deaths")
            .and_then(|v| v.as_u64())
    } else {
        None
    };
    let mvps = if is_local_player {
        payload
            .pointer("/player/match_stats/mvps")
            .and_then(|v| v.as_u64())
    } else {
        None
    };
    let health = if is_local_player {
        payload.pointer("/player/state/health").and_then(|v| v.as_u64())
    } else {
        None
    };
    let flashed = if is_local_player {
        payload.pointer("/player/state/flashed").and_then(|v| v.as_u64()).unwrap_or(0)
    } else {
        0
    };
    let smoked = if is_local_player {
        payload.pointer("/player/state/smoked").and_then(|v| v.as_u64()).unwrap_or(0)
    } else {
        0
    };
    let equip_value = if is_local_player {
        payload.pointer("/player/state/equip_value").and_then(|v| v.as_u64()).unwrap_or(9999)
    } else {
        9999
    };
    let round_totaldmg = if is_local_player {
        payload.pointer("/player/state/round_totaldmg").and_then(|v| v.as_u64()).unwrap_or(0)
    } else {
        0
    };
    let player_team = payload.pointer("/player/team").and_then(|v| v.as_str());
    let win_team = payload.pointer("/round/win_team").and_then(|v| v.as_str());
    let active_weapon = if is_local_player {
        extract_active_weapon(&payload)
    } else {
        None
    };

    if let Ok(mut st) = state.store.gsi_status.lock() {
        st.last_packet_ms = Some(now_ms);
        st.current_map = map_name.clone();
        st.round_phase = round_phase.clone();
    }

    let mut emitted: Vec<(String, String)> = Vec::new();
    let window_ms = state
        .store
        .multikill_window_ms
        .lock()
        .map(|w| *w)
        .unwrap_or(12_000);

    if let Ok(mut prev) = state.store.prev_cs2.lock() {
        // Session markers fire only when map or mode actually changes (alt-tab, ESC menu,
        // scoreboard and chat keep the same location).
        let location = Cs2Location::from_packet(map_name.as_deref(), map_mode.as_deref());
        if let Some(label) = location.session_label(&prev.location) {
            emitted.push(("session_change".to_string(), label));
        }
        if location != prev.location {
            prev.recent_kill_times.clear();
            prev.location = location;
        }

        // Round phase transitions (check first so new rounds reset rapid kill streaks cleanly)
        if round_phase != prev.round_phase {
            if let Some(ref phase) = round_phase {
                match phase.as_str() {
                    "freezetime" => {
                        prev.recent_kill_times.clear();
                    }
                    "live" => {
                        prev.recent_kill_times.clear();
                        emitted.push(("round_start".to_string(), "Round Start".to_string()));
                    }
                    "over" => {
                        emitted.push(("round_end".to_string(), "Round Over".to_string()));
                        // Low-HP Clutch Survive (won round alive with <= 15 HP)
                        if let (Some(hp), Some(pt), Some(wt)) = (health, player_team, win_team) {
                            if hp > 0 && hp <= 15 && pt.eq_ignore_ascii_case(wt) {
                                emitted.push((
                                    "low_hp_clutch".to_string(),
                                    format!("Survived at {} HP!", hp),
                                ));
                            }
                        }
                        // High-Damage Round (300+ dmg)
                        if round_totaldmg >= 300 {
                            emitted.push((
                                "high_dmg".to_string(),
                                format!("{} DMG Round", round_totaldmg),
                            ));
                        }
                    }
                    _ => {}
                }
            }
            prev.round_phase = round_phase.clone();
        }

        // Kills / Headshots / Multikills (2K / 3K / 4K / 5K ACE)
        if let (Some(curr_k), Some(prev_k)) = (round_kills, prev.round_kills) {
            if curr_k == 0 {
                prev.recent_kill_times.clear();
            } else if curr_k > prev_k {
                let is_hs = match (round_killhs, prev.round_killhs) {
                    (Some(ch), Some(ph)) => ch > ph,
                    _ => false,
                };

                // Rolling timer between consecutive kills for rapid multikill tracking
                if let Some(&last_kill_ms) = prev.recent_kill_times.last() {
                    if now_ms - last_kill_ms > window_ms {
                        prev.recent_kill_times.clear();
                    }
                }
                let kills_delta = (curr_k - prev_k).min(5);
                for _ in 0..kills_delta {
                    prev.recent_kill_times.push(now_ms);
                }

                let rapid_count = prev.recent_kill_times.len() as u64;
                let multi_count = rapid_count.max(curr_k);
                let mut extras: Vec<String> = Vec::new();
                if let Some((ref wname, ref wtype)) = active_weapon {
                    if let Some(tag) = pretty_weapon_tag(wname, wtype, is_hs) {
                        extras.push(tag);
                    }
                }
                if is_hs && !extras.iter().any(|x| x == "Juan Deag") {
                    extras.push("HS".to_string());
                }
                if flashed > 100 {
                    extras.push("Blind".to_string());
                }
                if smoked > 80 {
                    extras.push("Smoke".to_string());
                }
                if multi_count >= 3 && equip_value < 2000 {
                    extras.push("Eco".to_string());
                }
                if rapid_count >= 2 && rapid_count >= curr_k {
                    extras.push("Rapid".to_string());
                }
                let suffix = if extras.is_empty() {
                    String::new()
                } else {
                    format!(" ({})", extras.join(" · "))
                };

                let is_knife = active_weapon
                    .as_ref()
                    .map(|(n, t)| t.eq_ignore_ascii_case("Knife") || n.contains("knife"))
                    .unwrap_or(false);
                let is_zeus = active_weapon
                    .as_ref()
                    .map(|(n, _)| n.contains("taser"))
                    .unwrap_or(false);

                match multi_count {
                    5.. => emitted.push((
                        "multikill_5k".to_string(),
                        format!("ACE! 5K{}", suffix),
                    )),
                    4 => emitted.push((
                        "multikill_4k".to_string(),
                        format!("4K Quadra{}", suffix),
                    )),
                    3 => emitted.push((
                        "multikill_3k".to_string(),
                        format!("3K Triple{}", suffix),
                    )),
                    2 => emitted.push((
                        "multikill_2k".to_string(),
                        format!("2K Double{}", suffix),
                    )),
                    _ => {
                        if is_knife {
                            emitted.push(("knife_kill".to_string(), format!("Knife Kill{}", suffix)));
                        } else if is_zeus {
                            emitted.push(("zeus_kill".to_string(), format!("Zeus Kill{}", suffix)));
                        } else if flashed > 100 {
                            emitted.push(("blind_kill".to_string(), format!("Blind Kill{}", suffix)));
                        } else if smoked > 80 {
                            emitted.push(("smoke_kill".to_string(), format!("Smoke Kill{}", suffix)));
                        } else if is_hs {
                            emitted.push(("headshot".to_string(), format!("Headshot Kill{}", suffix)));
                        } else {
                            emitted.push(("kill".to_string(), format!("Kill{}", suffix)));
                        }
                    }
                }
            }
        }
        if round_kills.is_some() {
            prev.round_kills = round_kills;
        }
        if round_killhs.is_some() {
            prev.round_killhs = round_killhs;
        }

        // Deaths
        if let (Some(curr_d), Some(prev_d)) = (deaths, prev.deaths) {
            if curr_d > prev_d {
                prev.recent_kill_times.clear();
                emitted.push(("death".to_string(), "Death".to_string()));
            }
        }
        if deaths.is_some() {
            prev.deaths = deaths;
        }

        // Round MVP
        if let (Some(curr_m), Some(prev_m)) = (mvps, prev.mvps) {
            if curr_m > prev_m {
                emitted.push(("mvp".to_string(), "Round MVP".to_string()));
            }
        }
        if mvps.is_some() {
            prev.mvps = mvps;
        }

        // Bomb state transitions
        if bomb_state != prev.bomb_state {
            if let Some(ref b) = bomb_state {
                match b.as_str() {
                    "planted" => {
                        emitted.push(("bomb_planted".to_string(), "Bomb Planted".to_string()))
                    }
                    "defused" => {
                        emitted.push(("bomb_defused".to_string(), "Bomb Defused".to_string()))
                    }
                    "exploded" => {
                        emitted.push(("bomb_exploded".to_string(), "Bomb Exploded".to_string()))
                    }
                    _ => {}
                }
            }
            prev.bomb_state = bomb_state;
        }
    }

    for (kind, label) in emitted {
        let evt = TimelineEvent {
            id: Uuid::new_v4().to_string(),
            timestamp_ms: now_ms,
            kind,
            label,
            game: "CS2".to_string(),
            map: map_name.clone(),
            mode: map_mode.clone(),
            round: map_round,
            activity: activity.clone(),
        };
        state.store.add_event(evt, Some(&state.app));
    }

    StatusCode::OK
}

/// Serves `dir` for a request whose path has already had its mount prefix stripped.
async fn serve_dir(dir: String, req: Request) -> Response {
    match ServeDir::new(dir).try_call(req).await {
        Ok(res) => res.into_response(),
        Err(e) => (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()).into_response(),
    }
}

/// `/media/*` routes. Buffer and clip folders are read per request so changing them in
/// Settings takes effect without restarting the app.
fn media_routes<S: Clone + Send + Sync + 'static>(
    config: Arc<tokio::sync::Mutex<AppConfig>>,
    audio_dir: String,
) -> Router<S> {
    let buffer_cfg = config.clone();
    let serve_buffer = get(move |req: Request| {
        let cfg = buffer_cfg.clone();
        async move {
            let dir = cfg.lock().await.buffer_dir.clone();
            serve_dir(dir, req).await
        }
    });
    let serve_clips = get(move |req: Request| {
        let cfg = config.clone();
        async move {
            let dir = cfg.lock().await.clips_dir.clone();
            serve_dir(dir, req).await
        }
    });
    Router::new()
        .nest_service("/media/buffer", serve_buffer)
        .nest_service("/media/clips", serve_clips)
        .nest_service("/media/audio", ServeDir::new(audio_dir))
}

pub fn spawn_http_server(
    port: u16,
    config: Arc<tokio::sync::Mutex<AppConfig>>,
    audio_dir: String,
    store: EventStore,
    app: AppHandle,
) {
    tauri::async_runtime::spawn(async move {
        let router = Router::new()
            .route("/", post(handle_cs2_gsi))
            .route("/gsi", post(handle_cs2_gsi))
            .merge(media_routes(config, audio_dir))
            .layer(CorsLayer::permissive())
            .with_state(ServerState {
                store: store.clone(),
                app,
            });

        let addr = SocketAddr::from(([127, 0, 0, 1], port));
        if let Ok(listener) = tokio::net::TcpListener::bind(addr).await {
            if let Ok(mut st) = store.gsi_status.lock() {
                st.listening = true;
                st.port = port;
            }
            let _ = axum::serve(listener, router).await;
        }
    });
}

pub fn install_cs2_gsi_config(port: u16) -> Result<String, String> {
    let candidates = [
        r"C:\Program Files (x86)\Steam\steamapps\common\Counter-Strike Global Offensive\game\csgo\cfg",
        r"C:\Program Files\Steam\steamapps\common\Counter-Strike Global Offensive\game\csgo\cfg",
        r"D:\SteamLibrary\steamapps\common\Counter-Strike Global Offensive\game\csgo\cfg",
        r"E:\SteamLibrary\steamapps\common\Counter-Strike Global Offensive\game\csgo\cfg",
    ];

    let cfg_dir = candidates
        .iter()
        .map(PathBuf::from)
        .find(|p| p.exists())
        .ok_or_else(|| {
            "Could not auto-detect CS2 cfg folder. Please check your Steam library path."
                .to_string()
        })?;

    let file_path = cfg_dir.join("gamestate_integration_clipper.cfg");
    let content = format!(
        r#""Clipper CS2 GSI v1"
{{
    "uri" "http://127.0.0.1:{port}/gsi"
    "timeout" "5.0"
    "buffer" "0.1"
    "throttle" "0.1"
    "heartbeat" "30.0"
    "data"
    {{
        "provider" "1"
        "map" "1"
        "round" "1"
        "player_id" "1"
        "player_state" "1"
        "player_weapons" "1"
        "player_match_stats" "1"
    }}
}}
"#
    );

    fs::write(&file_path, content).map_err(|e| format!("Failed to write GSI config: {}", e))?;
    Ok(file_path.to_string_lossy().to_string())
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    async fn http_get(addr: SocketAddr, path: &str) -> String {
        let mut stream = tokio::net::TcpStream::connect(addr).await.unwrap();
        let req = format!("GET {path} HTTP/1.1\r\nHost: test\r\nConnection: close\r\n\r\n");
        stream.write_all(req.as_bytes()).await.unwrap();
        let mut out = String::new();
        stream.read_to_string(&mut out).await.unwrap();
        out
    }

    #[tokio::test]
    async fn media_routes_follow_buffer_dir_changes() {
        let root = std::env::temp_dir().join(format!("clipper_media_test_{}", Uuid::new_v4()));
        let (old_dir, new_dir) = (root.join("old"), root.join("new"));
        for (dir, body) in [(&old_dir, "old-bytes"), (&new_dir, "new-bytes")] {
            fs::create_dir_all(dir).unwrap();
            fs::write(dir.join("seg.mp4"), body).unwrap();
        }
        let config = Arc::new(tokio::sync::Mutex::new(AppConfig {
            buffer_dir: old_dir.to_string_lossy().into(),
            ..AppConfig::default()
        }));
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let app: Router = media_routes(config.clone(), root.to_string_lossy().into());
        tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });

        assert!(http_get(addr, "/media/buffer/seg.mp4").await.ends_with("old-bytes"));
        config.lock().await.buffer_dir = new_dir.to_string_lossy().into();
        assert!(http_get(addr, "/media/buffer/seg.mp4").await.ends_with("new-bytes"));

        let _ = fs::remove_dir_all(&root);
    }
}
