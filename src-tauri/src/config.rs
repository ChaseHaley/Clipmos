use serde::{Deserialize, Serialize};
use std::fs;
use std::path::PathBuf;

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(default)]
pub struct AppConfig {
    pub obs_host: String,
    pub obs_port: u16,
    pub obs_password: String,
    pub obs_exe_path: String,
    pub buffer_dir: String,
    pub clips_dir: String,
    pub rolling_minutes: u64,
    pub segment_seconds: u64,
    pub gsi_port: u16,
    pub auto_record: bool,
    pub auto_launch_obs: bool,
    pub auto_stop_delay_secs: u64,
    pub watched_games: Vec<String>,
    pub multikill_window_secs: u64,
}

impl Default for AppConfig {
    fn default() -> Self {
        let base_video = dirs::video_dir()
            .or_else(dirs::home_dir)
            .unwrap_or_else(|| PathBuf::from("."));
        let root = base_video.join("Clipper");

        Self {
            obs_host: "127.0.0.1".to_string(),
            obs_port: 4455,
            obs_password: String::new(),
            obs_exe_path: r"C:\Program Files\obs-studio\bin\64bit\obs64.exe".to_string(),
            buffer_dir: root.join("buffer").to_string_lossy().to_string(),
            clips_dir: root.join("clips").to_string_lossy().to_string(),
            rolling_minutes: 120,
            segment_seconds: 60,
            gsi_port: 3073,
            auto_record: true,
            auto_launch_obs: true,
            auto_stop_delay_secs: 15,
            watched_games: vec!["cs2.exe".to_string()],
            multikill_window_secs: 12,
        }
    }
}

pub fn app_data_dir() -> PathBuf {
    let dir = dirs::data_local_dir()
        .unwrap_or_else(|| PathBuf::from("."))
        .join("Clipper");
    let _ = fs::create_dir_all(&dir);
    dir
}

pub fn config_path() -> PathBuf {
    app_data_dir().join("config.json")
}

pub fn events_path() -> PathBuf {
    app_data_dir().join("events.json")
}

pub fn load_config() -> AppConfig {
    let path = config_path();
    let cfg: AppConfig = fs::read_to_string(&path)
        .ok()
        .and_then(|s| serde_json::from_str(&s).ok())
        .unwrap_or_default();

    let _ = fs::create_dir_all(&cfg.buffer_dir);
    let _ = fs::create_dir_all(&cfg.clips_dir);
    cfg
}

pub fn save_config(cfg: &AppConfig) -> Result<(), String> {
    let _ = fs::create_dir_all(&cfg.buffer_dir);
    let _ = fs::create_dir_all(&cfg.clips_dir);
    let json = serde_json::to_string_pretty(cfg).map_err(|e| e.to_string())?;
    fs::write(config_path(), json).map_err(|e| e.to_string())
}
