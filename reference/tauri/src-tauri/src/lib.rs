mod autorecord;
mod buffer;
mod config;
mod gsi;
mod obs;

use autorecord::{Action, AutoRecord, Observation};
use buffer::{BufferSummary, DurationCache, MontageExportRequest, SavedClip};
use chrono::Utc;
use config::AppConfig;
use gsi::{EventStore, GsiStatus, TimelineEvent};
use obs::{ObsManager, ObsStatus};
use serde::Serialize;
use std::process::Command;
use std::sync::Arc;
use sysinfo::{ProcessRefreshKind, ProcessesToUpdate, System};
use tauri::{AppHandle, Manager, State};
use tokio::sync::Mutex;
use uuid::Uuid;

struct AppState {
    config: Arc<Mutex<AppConfig>>,
    obs: ObsManager,
    events: EventStore,
    duration_cache: DurationCache,
    detected_game: Arc<Mutex<Option<String>>>,
    auto_record: Arc<Mutex<AutoRecord>>,
}

#[derive(Serialize)]
struct FullStatus {
    obs: ObsStatus,
    gsi: GsiStatus,
    media_base_url: String,
    detected_game: Option<String>,
    auto_record: bool,
    auto_started_recording: bool,
}

#[tauri::command]
async fn get_config(state: State<'_, AppState>) -> Result<AppConfig, String> {
    Ok(state.config.lock().await.clone())
}

#[tauri::command]
async fn save_config(
    state: State<'_, AppState>,
    new_config: AppConfig,
) -> Result<AppConfig, String> {
    config::save_config(&new_config)?;
    state
        .events
        .set_multikill_window_secs(new_config.multikill_window_secs);
    let was_enabled = std::mem::replace(&mut *state.config.lock().await, new_config.clone()).auto_record;
    if new_config.auto_record && !was_enabled {
        let mut auto = state.auto_record.lock().await;
        *auto = auto.on_enabled();
    }
    Ok(new_config)
}

#[tauri::command]
async fn set_auto_record(state: State<'_, AppState>, enabled: bool) -> Result<AppConfig, String> {
    let updated = {
        let mut cfg = state.config.lock().await;
        cfg.auto_record = enabled;
        config::save_config(&cfg)?;
        cfg.clone()
    };
    if enabled {
        let mut auto = state.auto_record.lock().await;
        *auto = auto.on_enabled();
    }
    Ok(updated)
}

#[tauri::command]
async fn connect_obs(state: State<'_, AppState>) -> Result<ObsStatus, String> {
    let cfg = state.config.lock().await.clone();
    state
        .obs
        .connect(&cfg.obs_host, cfg.obs_port, &cfg.obs_password)
        .await
        .map_err(|e| e.to_string())
}

#[tauri::command]
async fn disconnect_obs(state: State<'_, AppState>) -> Result<ObsStatus, String> {
    state.obs.disconnect().await;
    Ok(state.obs.status().await)
}

#[tauri::command]
async fn launch_obs(state: State<'_, AppState>) -> Result<(), String> {
    let cfg = state.config.lock().await.clone();
    obs::launch_obs_minimized(&cfg.obs_exe_path, cfg.obs_port)
}

#[tauri::command]
async fn start_recording(state: State<'_, AppState>) -> Result<ObsStatus, String> {
    let cfg = state.config.lock().await.clone();
    // Holding the auto-record lock across the OBS call keeps the background loop from
    // interleaving a start/stop of its own.
    let mut auto = state.auto_record.lock().await;
    *auto = auto.on_manual_start();
    state
        .obs
        .start_recording(&cfg.buffer_dir)
        .await
        .map_err(|e| e.to_string())
}

#[tauri::command]
async fn stop_recording(state: State<'_, AppState>) -> Result<ObsStatus, String> {
    // Keeps the auto-recorder from restarting until the current game exits or the user records again.
    let mut auto = state.auto_record.lock().await;
    *auto = auto.on_manual_stop();
    state
        .obs
        .stop_recording()
        .await
        .map_err(|e| e.to_string())
}

#[tauri::command]
async fn get_status(state: State<'_, AppState>) -> Result<FullStatus, String> {
    let _ = state.obs.refresh_record_status().await;
    let obs_st = state.obs.status().await;
    let gsi_st = state.events.status();
    let cfg = state.config.lock().await.clone();
    let detected_game = state.detected_game.lock().await.clone();
    let auto_started_recording = state.auto_record.lock().await.owns_recording();
    Ok(FullStatus {
        obs: obs_st,
        gsi: gsi_st,
        media_base_url: format!("http://127.0.0.1:{}", cfg.gsi_port),
        detected_game,
        auto_record: cfg.auto_record,
        auto_started_recording,
    })
}

#[tauri::command]
async fn get_buffer_summary(state: State<'_, AppState>) -> Result<BufferSummary, String> {
    let cfg = state.config.lock().await.clone();
    let recording = state.obs.status().await.recording;
    let cache = state.duration_cache.clone();
    tokio::task::spawn_blocking(move || buffer::scan_buffer(&cfg.buffer_dir, &cache, recording))
        .await
        .map_err(|e| e.to_string())
}

#[tauri::command]
async fn clear_buffer(state: State<'_, AppState>) -> Result<usize, String> {
    let cfg = state.config.lock().await.clone();
    let recording = state.obs.status().await.recording;
    let cache = state.duration_cache.clone();
    let deleted = tokio::task::spawn_blocking(move || {
        buffer::clear_buffer(&cfg.buffer_dir, &cache, recording)
    })
    .await
    .map_err(|e| e.to_string())?;
    state.events.clear_all();
    Ok(deleted)
}

#[tauri::command]
async fn delete_session(
    state: State<'_, AppState>,
    start_ms: i64,
    end_ms: i64,
) -> Result<usize, String> {
    let cfg = state.config.lock().await.clone();
    let recording = state.obs.status().await.recording;
    let cache = state.duration_cache.clone();
    let deleted = tokio::task::spawn_blocking(move || {
        buffer::delete_buffer_range(&cfg.buffer_dir, start_ms, end_ms, &cache, recording)
    })
    .await
    .map_err(|e| e.to_string())?;
    state.events.remove_range(start_ms, end_ms);
    Ok(deleted)
}

#[tauri::command]
async fn list_events(state: State<'_, AppState>) -> Result<Vec<TimelineEvent>, String> {
    Ok(state.events.list())
}

#[tauri::command]
async fn add_bookmark(
    state: State<'_, AppState>,
    app: AppHandle,
    label: Option<String>,
    timestamp_ms: Option<i64>,
) -> Result<TimelineEvent, String> {
    let evt = TimelineEvent {
        id: Uuid::new_v4().to_string(),
        timestamp_ms: timestamp_ms.unwrap_or_else(|| Utc::now().timestamp_millis()),
        kind: "bookmark".to_string(),
        label: label.unwrap_or_else(|| "Bookmark".to_string()),
        game: "Manual".to_string(),
        map: state.events.status().current_map,
        mode: None,
        round: None,
        activity: None,
    };
    state.events.add_event(evt.clone(), Some(&app));
    Ok(evt)
}

#[tauri::command]
async fn list_clips(state: State<'_, AppState>) -> Result<Vec<SavedClip>, String> {
    let clips_dir = state.config.lock().await.clips_dir.clone();
    Ok(buffer::list_saved_clips(&clips_dir))
}

#[tauri::command]
async fn export_clip(
    state: State<'_, AppState>,
    start_ms: i64,
    end_ms: i64,
    title: String,
) -> Result<SavedClip, String> {
    let cfg = state.config.lock().await.clone();
    let recording = state.obs.status().await.recording;
    let cache = state.duration_cache.clone();
    tokio::task::spawn_blocking(move || {
        buffer::export_clip(
            &cfg.buffer_dir,
            &cfg.clips_dir,
            start_ms,
            end_ms,
            &title,
            &cache,
            recording,
        )
    })
    .await
    .map_err(|e| e.to_string())?
}

#[derive(Serialize)]
struct PickedAudio {
    path: String,
    filename: String,
    serve_name: String,
}

#[tauri::command]
async fn pick_audio_file() -> Result<Option<PickedAudio>, String> {
    tokio::task::spawn_blocking(|| {
        #[cfg(target_os = "windows")]
        {
            use std::os::windows::process::CommandExt;
            let script = r#"
Add-Type -AssemblyName System.Windows.Forms
$dlg = New-Object System.Windows.Forms.OpenFileDialog
$dlg.Title = 'Select Music or Audio Track'
$dlg.Filter = 'Audio Files (*.mp3;*.wav;*.m4a;*.ogg;*.flac)|*.mp3;*.wav;*.m4a;*.ogg;*.flac|All Files (*.*)|*.*'
if ($dlg.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) { Write-Output $dlg.FileName }
"#;
            let out = Command::new("powershell")
                .args(["-NoProfile", "-STA", "-Command", script])
                .creation_flags(0x08000000)
                .output()
                .map_err(|e| e.to_string())?;
            let chosen = String::from_utf8_lossy(&out.stdout).trim().to_string();
            if chosen.is_empty() {
                return Ok(None);
            }
            let src = std::path::Path::new(&chosen);
            let filename = src
                .file_name()
                .map(|n| n.to_string_lossy().to_string())
                .unwrap_or_else(|| "music.mp3".to_string());
            let audio_dir = config::app_data_dir().join("audio_cache");
            let _ = std::fs::create_dir_all(&audio_dir);
            let serve_name = format!("{}_{}", Uuid::new_v4(), filename);
            let dest = audio_dir.join(&serve_name);
            std::fs::copy(src, &dest).map_err(|e| format!("Failed to stage audio file: {}", e))?;
            Ok(Some(PickedAudio {
                path: dest.to_string_lossy().to_string(),
                filename,
                serve_name,
            }))
        }
        #[cfg(not(target_os = "windows"))]
        {
            Ok(None)
        }
    })
    .await
    .map_err(|e| e.to_string())?
}

#[tauri::command]
async fn import_youtube_audio(url: String) -> Result<PickedAudio, String> {
    let trimmed = url.trim().to_string();
    if !(trimmed.starts_with("http://") || trimmed.starts_with("https://")) {
        return Err("Please enter a valid http(s) YouTube URL".to_string());
    }

    tokio::task::spawn_blocking(move || {
        let audio_dir = config::app_data_dir().join("audio_cache");
        let _ = std::fs::create_dir_all(&audio_dir);

        let prefix = Uuid::new_v4().to_string();
        let output_tpl = audio_dir
            .join(format!("{}_%(title).60B.%(ext)s", prefix))
            .to_string_lossy()
            .to_string();

        let mut cmd = Command::new("yt-dlp");
        cmd.args([
            "-x",
            "--audio-format",
            "mp3",
            "--no-playlist",
            "--restrict-filenames",
            "-o",
            &output_tpl,
            &trimmed,
        ]);

        #[cfg(target_os = "windows")]
        {
            use std::os::windows::process::CommandExt;
            cmd.creation_flags(0x08000000);
        }

        let out = cmd.output().map_err(|e| {
            format!(
                "Failed to run yt-dlp (is yt-dlp installed on PATH?): {}",
                e
            )
        })?;

        if !out.status.success() {
            let err = String::from_utf8_lossy(&out.stderr);
            let last_line = err.lines().rev().find(|l| !l.trim().is_empty()).unwrap_or(&err);
            return Err(format!("yt-dlp failed: {}", last_line));
        }

        // Locate the extracted audio file by our unique prefix
        let found = std::fs::read_dir(&audio_dir)
            .map_err(|e| e.to_string())?
            .flatten()
            .map(|e| e.path())
            .find(|p| {
                p.is_file()
                    && p.file_name()
                        .and_then(|n| n.to_str())
                        .map(|n| n.starts_with(&prefix))
                        .unwrap_or(false)
            })
            .ok_or_else(|| "yt-dlp finished, but extracted audio file was not found".to_string())?;

        let serve_name = found
            .file_name()
            .map(|n| n.to_string_lossy().to_string())
            .unwrap_or_else(|| "youtube.mp3".to_string());
        let display_name = serve_name
            .strip_prefix(&format!("{}_", prefix))
            .unwrap_or(&serve_name)
            .to_string();

        Ok(PickedAudio {
            path: found.to_string_lossy().to_string(),
            filename: display_name,
            serve_name,
        })
    })
    .await
    .map_err(|e| e.to_string())?
}

#[tauri::command]
async fn list_audio_library() -> Result<Vec<PickedAudio>, String> {
    let audio_dir = config::app_data_dir().join("audio_cache");
    let _ = std::fs::create_dir_all(&audio_dir);

    let mut entries: Vec<(std::time::SystemTime, PickedAudio)> = Vec::new();
    if let Ok(rd) = std::fs::read_dir(&audio_dir) {
        for entry in rd.flatten() {
            let path = entry.path();
            if !path.is_file() {
                continue;
            }
            let serve_name = entry.file_name().to_string_lossy().to_string();
            // Strip leading "<uuid>_" prefix if present (36-char UUID + '_')
            let filename = if serve_name.len() > 37 && serve_name.as_bytes()[36] == b'_' {
                serve_name[37..].to_string()
            } else {
                serve_name.clone()
            };
            let modified = entry
                .metadata()
                .and_then(|m| m.modified())
                .unwrap_or(std::time::UNIX_EPOCH);
            entries.push((
                modified,
                PickedAudio {
                    path: path.to_string_lossy().to_string(),
                    filename,
                    serve_name,
                },
            ));
        }
    }
    entries.sort_by(|a, b| b.0.cmp(&a.0));
    Ok(entries.into_iter().map(|(_, item)| item).collect())
}

#[tauri::command]
async fn delete_audio_library_item(serve_name: String) -> Result<(), String> {
    if serve_name.contains('/') || serve_name.contains('\\') || serve_name.contains("..") {
        return Err("Invalid filename".to_string());
    }
    let path = config::app_data_dir().join("audio_cache").join(serve_name);
    if path.exists() {
        std::fs::remove_file(path).map_err(|e| e.to_string())?;
    }
    Ok(())
}

#[tauri::command]
async fn export_montage(
    state: State<'_, AppState>,
    request: MontageExportRequest,
) -> Result<SavedClip, String> {
    let cfg = state.config.lock().await.clone();
    let recording = state.obs.status().await.recording;
    let cache = state.duration_cache.clone();
    tokio::task::spawn_blocking(move || {
        buffer::export_montage(
            &cfg.buffer_dir,
            &cfg.clips_dir,
            &request,
            &cache,
            recording,
        )
    })
    .await
    .map_err(|e| e.to_string())?
}

#[tauri::command]
async fn install_cs2_gsi(state: State<'_, AppState>) -> Result<String, String> {
    let port = state.config.lock().await.gsi_port;
    gsi::install_cs2_gsi_config(port)
}

#[tauri::command]
async fn open_folder(path: String) -> Result<(), String> {
    #[cfg(target_os = "windows")]
    {
        Command::new("explorer")
            .arg(&path)
            .spawn()
            .map_err(|e| e.to_string())?;
    }
    Ok(())
}

fn find_running_processes(watched_games: &[String]) -> (Option<String>, bool) {
    let mut sys = System::new();
    sys.refresh_processes_specifics(
        ProcessesToUpdate::All,
        true,
        ProcessRefreshKind::nothing(),
    );

    let mut matched_game: Option<String> = None;
    let mut obs_running = false;

    for proc_info in sys.processes().values() {
        let name = proc_info.name().to_string_lossy().to_ascii_lowercase();
        if name == "obs64.exe" || name == "obs32.exe" {
            obs_running = true;
        }
        if matched_game.is_none() {
            for target in watched_games {
                let t = target.trim().to_ascii_lowercase();
                if !t.is_empty() && name == t {
                    matched_game = Some(target.trim().to_string());
                    break;
                }
            }
        }
    }

    (matched_game, obs_running)
}

#[cfg_attr(mobile, tauri::mobile_entry_point)]
pub fn run() {
    let initial_cfg = config::load_config();
    let events = EventStore::load(initial_cfg.gsi_port, initial_cfg.multikill_window_secs);
    let obs = ObsManager::new();
    let duration_cache = DurationCache::default();
    let cfg_arc = Arc::new(Mutex::new(initial_cfg.clone()));
    let detected_game = Arc::new(Mutex::new(None));
    let auto_record = Arc::new(Mutex::new(AutoRecord::default()));

    let app_state = AppState {
        config: cfg_arc.clone(),
        obs: obs.clone(),
        events: events.clone(),
        duration_cache: duration_cache.clone(),
        detected_game: detected_game.clone(),
        auto_record: auto_record.clone(),
    };

    tauri::Builder::default()
        .manage(app_state)
        .setup(move |app| {
            let handle = app.handle().clone();

            // 1. Start local HTTP server (CS2 GSI + Range-capable media server)
            let audio_dir = config::app_data_dir().join("audio_cache");
            let _ = std::fs::create_dir_all(&audio_dir);
            gsi::spawn_http_server(
                initial_cfg.gsi_port,
                cfg_arc.clone(),
                audio_dir.to_string_lossy().to_string(),
                events.clone(),
                handle.clone(),
            );

            // 2. Background manager: auto-detects games, auto-connects OBS, auto-records,
            //    auto-splits segments, and prunes old segments beyond rolling_minutes.
            let cfg_bg = cfg_arc.clone();
            let obs_bg = obs.clone();
            let events_bg = events.clone();
            let cache_bg = duration_cache.clone();
            let detected_bg = detected_game.clone();
            let auto_bg = auto_record.clone();

            tauri::async_runtime::spawn(async move {
                let tick_secs: u64 = 3;
                let mut seconds_since_split: u64 = 0;
                let mut seconds_since_obs_launch: u64 = 30;
                let mut seconds_since_prune: u64 = 0;

                loop {
                    tokio::time::sleep(std::time::Duration::from_secs(tick_secs)).await;
                    let cfg = cfg_bg.lock().await.clone();
                    seconds_since_obs_launch = seconds_since_obs_launch.saturating_add(tick_secs);

                    // Detect running games & OBS process
                    let watched = cfg.watched_games.clone();
                    let (game_opt, obs_proc_running) =
                        tokio::task::spawn_blocking(move || find_running_processes(&watched))
                            .await
                            .unwrap_or((None, false));

                    *detected_bg.lock().await = game_opt.clone();

                    let game_running = game_opt.is_some();
                    let wants_obs = auto_bg.lock().await.wants_obs(cfg.auto_record, game_running);
                    if wants_obs && !obs_bg.is_connected().await {
                        let conn_res = obs_bg
                            .connect(&cfg.obs_host, cfg.obs_port, &cfg.obs_password)
                            .await;
                        if conn_res.is_err()
                            && cfg.auto_launch_obs
                            && !obs_proc_running
                            && seconds_since_obs_launch >= 30
                        {
                            let _ = obs::launch_obs_minimized(&cfg.obs_exe_path, cfg.obs_port);
                            seconds_since_obs_launch = 0;
                        }
                    }

                    // Auto-record transition. The lock is held through the OBS call so a manual
                    // Record/Stop can't interleave with it.
                    {
                        let mut auto = auto_bg.lock().await;
                        let obs_recording = obs_bg.is_connected().await
                            && obs_bg
                                .refresh_record_status()
                                .await
                                .map(|s| s.recording)
                                .unwrap_or(false);
                        let (next, action) = auto.tick(Observation {
                            enabled: cfg.auto_record,
                            game_running,
                            obs_recording,
                            elapsed_secs: tick_secs,
                            stop_delay_secs: cfg.auto_stop_delay_secs,
                        });
                        let applied = match action {
                            Action::None => true,
                            Action::StartRecording => {
                                obs_bg.start_recording(&cfg.buffer_dir).await.is_ok()
                            }
                            Action::StopRecording => obs_bg.stop_recording().await.is_ok(),
                        };
                        // A failed start/stop keeps the old state so the next tick retries.
                        if applied {
                            *auto = next;
                        }
                    }

                    // Check recording state & split files periodically
                    let is_rec = if obs_bg.is_connected().await {
                        obs_bg
                            .refresh_record_status()
                            .await
                            .map(|s| s.recording)
                            .unwrap_or(false)
                    } else {
                        false
                    };

                    if is_rec {
                        seconds_since_split += tick_secs;
                        if seconds_since_split >= cfg.segment_seconds.max(15) {
                            // Try seamless OBS SplitRecordFile first; if OBS doesn't have
                            // automatic file splitting enabled, fall back to a quick stop/start
                            // so segments always finalize and become immediately playable.
                            if obs_bg.split_record_file().await.is_err() {
                                // Hold the auto-record lock so a manual Stop can't land between
                                // our stop and restart and be silently undone.
                                let _auto = auto_bg.lock().await;
                                let _ = obs_bg.stop_recording().await;
                                tokio::time::sleep(std::time::Duration::from_millis(450)).await;
                                let _ = obs_bg.start_recording(&cfg.buffer_dir).await;
                            }
                            seconds_since_split = 0;
                        }
                    } else {
                        seconds_since_split = 0;
                    }

                    // Prune old segments every ~15s
                    seconds_since_prune += tick_secs;
                    if seconds_since_prune >= 15 {
                        seconds_since_prune = 0;
                        let buf_dir = cfg.buffer_dir.clone();
                        let rolling_mins = cfg.rolling_minutes;
                        let cache_clone = cache_bg.clone();
                        if let Ok(Some(oldest_ms)) = tokio::task::spawn_blocking(move || {
                            buffer::prune_buffer(&buf_dir, rolling_mins, &cache_clone, is_rec)
                        })
                        .await
                        {
                            events_bg.prune_before(oldest_ms);
                        }
                    }
                }
            });

            let _ = app.get_webview_window("main");
            Ok(())
        })
        .invoke_handler(tauri::generate_handler![
            get_config,
            save_config,
            set_auto_record,
            connect_obs,
            disconnect_obs,
            launch_obs,
            start_recording,
            stop_recording,
            get_status,
            get_buffer_summary,
            clear_buffer,
            delete_session,
            list_events,
            add_bookmark,
            list_clips,
            export_clip,
            export_montage,
            pick_audio_file,
            import_youtube_audio,
            list_audio_library,
            delete_audio_library_item,
            install_cs2_gsi,
            open_folder,
        ])
        .run(tauri::generate_context!())
        .expect("error while running Clipper");
}
