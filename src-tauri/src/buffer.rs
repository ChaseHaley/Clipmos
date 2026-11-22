use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::{Arc, Mutex};
use std::time::UNIX_EPOCH;

#[cfg(target_os = "windows")]
use std::os::windows::process::CommandExt;

#[cfg(target_os = "windows")]
const CREATE_NO_WINDOW: u32 = 0x08000000;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct VideoSegment {
    pub filename: String,
    pub path: String,
    pub start_ms: i64,
    pub end_ms: i64,
    pub duration_secs: f64,
    pub size_bytes: u64,
    pub is_active: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SavedClip {
    pub filename: String,
    pub path: String,
    pub created_ms: i64,
    pub size_bytes: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct BufferSummary {
    pub segments: Vec<VideoSegment>,
    pub total_duration_secs: f64,
    pub total_size_bytes: u64,
    pub oldest_ms: Option<i64>,
    pub newest_ms: Option<i64>,
}

#[derive(Clone, Default)]
pub struct DurationCache {
    // key: (filename, size_bytes, modified_ms) -> duration_secs
    inner: Arc<Mutex<HashMap<(String, u64, i64), f64>>>,
}

impl DurationCache {
    pub fn get_or_probe(
        &self,
        path: &Path,
        filename: &str,
        size_bytes: u64,
        modified_ms: i64,
    ) -> f64 {
        let key = (filename.to_string(), size_bytes, modified_ms);
        if let Ok(map) = self.inner.lock() {
            if let Some(&d) = map.get(&key) {
                return d;
            }
        }
        let dur = probe_duration_secs(path).unwrap_or(0.0);
        if dur > 0.0 {
            if let Ok(mut map) = self.inner.lock() {
                map.insert(key, dur);
            }
        }
        dur
    }
}

fn is_video_file(path: &Path) -> bool {
    let Some(ext) = path.extension().and_then(|e| e.to_str()) else {
        return false;
    };
    matches!(
        ext.to_ascii_lowercase().as_str(),
        "mp4" | "mkv" | "ts" | "mov" | "webm"
    )
}

fn probe_duration_secs(path: &Path) -> Option<f64> {
    let mut cmd = Command::new("ffprobe");
    cmd.args([
        "-v",
        "error",
        "-show_entries",
        "format=duration",
        "-of",
        "default=noprint_wrappers=1:nokey=1",
    ])
    .arg(path);

    #[cfg(target_os = "windows")]
    cmd.creation_flags(CREATE_NO_WINDOW);

    let out = cmd.output().ok()?;
    if !out.status.success() {
        return None;
    }
    let s = String::from_utf8_lossy(&out.stdout).trim().to_string();
    s.parse::<f64>().ok().filter(|d| d.is_finite() && *d > 0.0)
}

fn system_time_to_ms(t: std::time::SystemTime) -> i64 {
    t.duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

pub fn scan_buffer(buffer_dir: &str, cache: &DurationCache, obs_recording: bool) -> BufferSummary {
    let dir = Path::new(buffer_dir);
    let _ = fs::create_dir_all(dir);

    let mut raw: Vec<(PathBuf, String, u64, i64, i64)> = Vec::new();
    if let Ok(entries) = fs::read_dir(dir) {
        for entry in entries.flatten() {
            let path = entry.path();
            if !path.is_file() || !is_video_file(&path) {
                continue;
            }
            let Ok(meta) = entry.metadata() else {
                continue;
            };
            let size = meta.len();
            if size < 1024 {
                continue;
            }
            let filename = entry.file_name().to_string_lossy().to_string();
            let modified_ms = meta.modified().map(system_time_to_ms).unwrap_or(0);
            let created_ms = meta
                .created()
                .map(system_time_to_ms)
                .unwrap_or(modified_ms);
            raw.push((path, filename, size, created_ms, modified_ms));
        }
    }

    // Sort oldest to newest by creation time
    raw.sort_by_key(|item| (item.3, item.1.clone()));

    let count = raw.len();
    let mut segments = Vec::with_capacity(count);
    let mut total_duration_secs = 0.0;
    let mut total_size_bytes = 0u64;

    let now_ms = Utc::now().timestamp_millis();
    for (idx, (path, filename, size, created_ms, modified_ms)) in raw.into_iter().enumerate() {
        let is_newest = idx + 1 == count;
        let is_active = obs_recording && is_newest;

        let probed = if is_active {
            // While OBS is still writing, NTFS modified_ms/size may lag behind real wall time.
            // Use the max of ffprobe and live elapsed wall clock so the timeline never freezes!
            let p = probe_duration_secs(&path).unwrap_or(0.0);
            let wall_secs = ((now_ms - created_ms).max(1000)) as f64 / 1000.0;
            p.max(wall_secs)
        } else {
            let p = cache.get_or_probe(&path, &filename, size, modified_ms);
            if p > 0.0 {
                p
            } else {
                ((modified_ms - created_ms).max(1000)) as f64 / 1000.0
            }
        };

        let start_ms = created_ms;
        let end_ms = start_ms + (probed * 1000.0) as i64;

        total_duration_secs += probed;
        total_size_bytes += size;

        segments.push(VideoSegment {
            filename,
            path: path.to_string_lossy().to_string(),
            start_ms,
            end_ms,
            duration_secs: probed,
            size_bytes: size,
            is_active,
        });
    }

    let oldest_ms = segments.first().map(|s| s.start_ms);
    let newest_ms = segments.last().map(|s| s.end_ms);

    BufferSummary {
        segments,
        total_duration_secs,
        total_size_bytes,
        oldest_ms,
        newest_ms,
    }
}

/// Deletes oldest completed segments once total buffered duration exceeds `rolling_minutes`.
pub fn prune_buffer(
    buffer_dir: &str,
    rolling_minutes: u64,
    cache: &DurationCache,
    obs_recording: bool,
) -> Option<i64> {
    let max_secs = (rolling_minutes.max(1) * 60) as f64;
    let summary = scan_buffer(buffer_dir, cache, obs_recording);

    if summary.total_duration_secs <= max_secs || summary.segments.len() <= 1 {
        return summary.oldest_ms;
    }

    let mut remaining = summary.total_duration_secs;
    let newest_idx = summary.segments.len() - 1;

    // Only ever roll off the front: stop at the first segment we must keep or can't delete
    // (e.g. locked by a running export), so the buffer never gets holes in the middle.
    for (idx, seg) in summary.segments.iter().enumerate() {
        if remaining <= max_secs
            || seg.is_active
            || idx == newest_idx
            || fs::remove_file(&seg.path).is_err()
        {
            return Some(seg.start_ms);
        }
        remaining -= seg.duration_secs;
    }

    None
}

/// Deletes all completed (non-active) segments in the rolling buffer folder.
pub fn clear_buffer(buffer_dir: &str, cache: &DurationCache, obs_recording: bool) -> usize {
    let summary = scan_buffer(buffer_dir, cache, obs_recording);
    let mut deleted = 0usize;
    for seg in &summary.segments {
        if seg.is_active {
            continue;
        }
        if fs::remove_file(&seg.path).is_ok() {
            deleted += 1;
        }
    }
    deleted
}

/// Deletes completed (non-active) segments belonging to the given [start_ms, end_ms] session window.
pub fn delete_buffer_range(
    buffer_dir: &str,
    start_ms: i64,
    end_ms: i64,
    cache: &DurationCache,
    obs_recording: bool,
) -> usize {
    let summary = scan_buffer(buffer_dir, cache, obs_recording);
    let mut deleted = 0usize;
    for seg in &summary.segments {
        if seg.is_active {
            continue;
        }
        let mid_ms = seg.start_ms + (seg.end_ms - seg.start_ms) / 2;
        if mid_ms >= start_ms && mid_ms <= end_ms && fs::remove_file(&seg.path).is_ok() {
            deleted += 1;
        }
    }
    deleted
}

pub fn list_saved_clips(clips_dir: &str) -> Vec<SavedClip> {
    let dir = Path::new(clips_dir);
    let _ = fs::create_dir_all(dir);

    let mut clips = Vec::new();
    if let Ok(entries) = fs::read_dir(dir) {
        for entry in entries.flatten() {
            let path = entry.path();
            if !path.is_file() || !is_video_file(&path) {
                continue;
            }
            let Ok(meta) = entry.metadata() else {
                continue;
            };
            let created_ms = meta
                .modified()
                .or_else(|_| meta.created())
                .map(system_time_to_ms)
                .unwrap_or(0);
            clips.push(SavedClip {
                filename: entry.file_name().to_string_lossy().to_string(),
                path: path.to_string_lossy().to_string(),
                created_ms,
                size_bytes: meta.len(),
            });
        }
    }
    clips.sort_by(|a, b| b.created_ms.cmp(&a.created_ms));
    clips
}

/// Losslessly trims and stitches the selected [start_ms, end_ms] range into a permanent MP4 clip.
pub fn export_clip(
    buffer_dir: &str,
    clips_dir: &str,
    start_ms: i64,
    end_ms: i64,
    title: &str,
    cache: &DurationCache,
    obs_recording: bool,
) -> Result<SavedClip, String> {
    if end_ms <= start_ms {
        return Err("End time must be after start time".to_string());
    }

    let summary = scan_buffer(buffer_dir, cache, obs_recording);
    let overlapping: Vec<&VideoSegment> = summary
        .segments
        .iter()
        .filter(|s| s.end_ms > start_ms && s.start_ms < end_ms)
        .collect();

    if overlapping.is_empty() {
        return Err("No recorded segments cover the selected time range".to_string());
    }

    let _ = fs::create_dir_all(clips_dir);

    let safe_title: String = title
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || c == '-' || c == '_' {
                c
            } else {
                '_'
            }
        })
        .collect();
    let safe_title = if safe_title.trim_matches('_').is_empty() {
        "clip".to_string()
    } else {
        safe_title.trim_matches('_').to_string()
    };

    let now: DateTime<Utc> = Utc::now();
    let out_name = format!("{}_{}.mp4", now.format("%Y%m%d_%H%M%S"), safe_title);
    let out_path = Path::new(clips_dir).join(&out_name);

    let duration_secs = ((end_ms - start_ms) as f64) / 1000.0;
    let first_offset_secs = ((start_ms - overlapping[0].start_ms).max(0) as f64) / 1000.0;

    if overlapping.len() == 1 {
        let mut cmd = Command::new("ffmpeg");
        cmd.args([
            "-y",
            "-ss",
            &format!("{:.3}", first_offset_secs),
            "-i",
            &overlapping[0].path,
            "-t",
            &format!("{:.3}", duration_secs),
            "-c",
            "copy",
            "-map",
            "0",
            "-movflags",
            "+faststart",
        ])
        .arg(&out_path);

        #[cfg(target_os = "windows")]
        cmd.creation_flags(CREATE_NO_WINDOW);

        let out = cmd
            .output()
            .map_err(|e| format!("Failed to run ffmpeg: {}", e))?;
        if !out.status.success() {
            return Err(format!(
                "ffmpeg failed: {}",
                String::from_utf8_lossy(&out.stderr)
            ));
        }
    } else {
        // Multi-segment lossless concat
        let concat_file = std::env::temp_dir().join(format!(
            "clipper_concat_{}.txt",
            uuid::Uuid::new_v4()
        ));
        let mut list_content = String::new();
        for seg in &overlapping {
            let escaped = seg.path.replace('\'', "'\\''");
            list_content.push_str(&format!("file '{}'\n", escaped));
        }
        fs::write(&concat_file, list_content).map_err(|e| e.to_string())?;

        let mut cmd = Command::new("ffmpeg");
        cmd.args([
            "-y",
            "-f",
            "concat",
            "-safe",
            "0",
            "-i",
        ])
        .arg(&concat_file)
        .args([
            "-ss",
            &format!("{:.3}", first_offset_secs),
            "-t",
            &format!("{:.3}", duration_secs),
            "-c",
            "copy",
            "-map",
            "0",
            "-movflags",
            "+faststart",
        ])
        .arg(&out_path);

        #[cfg(target_os = "windows")]
        cmd.creation_flags(CREATE_NO_WINDOW);

        let out = cmd
            .output()
            .map_err(|e| format!("Failed to run ffmpeg: {}", e))?;
        let _ = fs::remove_file(&concat_file);

        if !out.status.success() {
            return Err(format!(
                "ffmpeg concat failed: {}",
                String::from_utf8_lossy(&out.stderr)
            ));
        }
    }

    let size_bytes = fs::metadata(&out_path).map(|m| m.len()).unwrap_or(0);
    Ok(SavedClip {
        filename: out_name,
        path: out_path.to_string_lossy().to_string(),
        created_ms: Utc::now().timestamp_millis(),
        size_bytes,
    })
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MontagePart {
    pub start_ms: i64,
    pub end_ms: i64,
    pub speed: f64,
    #[serde(default)]
    pub muted: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MontageExportRequest {
    pub parts: Vec<MontagePart>,
    pub title: String,
    #[serde(default = "default_one")]
    pub clip_volume: f64,
    #[serde(default)]
    pub music_path: Option<String>,
    #[serde(default = "default_music_vol")]
    pub music_volume: f64,
    #[serde(default)]
    pub music_offset_secs: f64,
}

fn default_one() -> f64 {
    1.0
}

fn default_music_vol() -> f64 {
    0.35
}

fn build_atempo_chain(speed: f64) -> String {
    let mut s = speed.clamp(0.25, 16.0);
    let mut parts: Vec<String> = Vec::new();
    while s > 2.0 {
        parts.push("atempo=2.0".to_string());
        s /= 2.0;
    }
    while s < 0.5 {
        parts.push("atempo=0.5".to_string());
        s /= 0.5;
    }
    parts.push(format!("atempo={:.4}", s));
    parts.join(",")
}

/// Montage working directory, removed on drop so failed exports don't leave raw clips in %TEMP%.
struct ScratchDir(PathBuf);

impl ScratchDir {
    fn create() -> Result<Self, String> {
        let dir = std::env::temp_dir().join(format!("clipper_montage_{}", uuid::Uuid::new_v4()));
        fs::create_dir_all(&dir).map_err(|e| e.to_string())?;
        Ok(Self(dir))
    }
}

impl Drop for ScratchDir {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

/// Stitches multiple clip ranges together, applying optional per-part speed ramps, mute, and background music.
pub fn export_montage(
    buffer_dir: &str,
    clips_dir: &str,
    req: &MontageExportRequest,
    cache: &DurationCache,
    obs_recording: bool,
) -> Result<SavedClip, String> {
    let parts = &req.parts;
    let title = &req.title;
    if parts.is_empty() {
        return Err("Add at least one clip part to the montage".to_string());
    }

    let has_music = req
        .music_path
        .as_ref()
        .map(|p| !p.trim().is_empty() && Path::new(p).exists())
        .unwrap_or(false);
    let needs_reencode = parts
        .iter()
        .any(|p| (p.speed - 1.0).abs() >= 0.01 || p.muted)
        || (req.clip_volume - 1.0).abs() >= 0.01;

    // Single 1x unmuted clip with no music -> fast lossless path
    if parts.len() == 1 && !needs_reencode && !has_music {
        return export_clip(
            buffer_dir,
            clips_dir,
            parts[0].start_ms,
            parts[0].end_ms,
            title,
            cache,
            obs_recording,
        );
    }

    let scratch = ScratchDir::create()?;
    let tmp_dir = &scratch.0;

    let mut prepared_files: Vec<PathBuf> = Vec::with_capacity(parts.len());

    for (idx, part) in parts.iter().enumerate() {
        let raw_clip = export_clip(
            buffer_dir,
            &tmp_dir.to_string_lossy(),
            part.start_ms,
            part.end_ms,
            &format!("raw_{}", idx),
            cache,
            obs_recording,
        )?;
        let raw_path = PathBuf::from(&raw_clip.path);

        if !needs_reencode {
            prepared_files.push(raw_path);
        } else {
            let speed = part.speed.clamp(0.25, 16.0);
            let proc_path = tmp_dir.join(format!("part_{}.mp4", idx));
            let vf = format!("setpts=PTS/{:.4}", speed);
            let vol = if part.muted {
                0.0
            } else {
                req.clip_volume.clamp(0.0, 2.0)
            };
            let af = format!("{},volume={:.3}", build_atempo_chain(speed), vol);

            let run_encode = |vcodec: &[&str]| -> Result<std::process::Output, String> {
                let mut cmd = Command::new("ffmpeg");
                cmd.args(["-y", "-i"])
                    .arg(&raw_path)
                    .args(["-vf", &vf, "-af", &af])
                    .args(vcodec)
                    .args(["-c:a", "aac", "-b:a", "192k", "-movflags", "+faststart"])
                    .arg(&proc_path);
                #[cfg(target_os = "windows")]
                cmd.creation_flags(CREATE_NO_WINDOW);
                cmd.output()
                    .map_err(|e| format!("Failed to run ffmpeg: {}", e))
            };

            let nvenc = run_encode(&["-c:v", "h264_nvenc", "-preset", "p4", "-cq", "20"]);
            let ok = nvenc.as_ref().map(|o| o.status.success()).unwrap_or(false);
            if !ok {
                let cpu = run_encode(&["-c:v", "libx264", "-preset", "veryfast", "-crf", "20"])?;
                if !cpu.status.success() {
                    return Err(format!(
                        "ffmpeg speed-ramp encode failed: {}",
                        String::from_utf8_lossy(&cpu.stderr)
                    ));
                }
            }
            prepared_files.push(proc_path);
        }
    }

    let _ = fs::create_dir_all(clips_dir);
    let safe_title: String = title
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || c == '-' || c == '_' {
                c
            } else {
                '_'
            }
        })
        .collect();
    let safe_title = if safe_title.trim_matches('_').is_empty() {
        "montage".to_string()
    } else {
        safe_title.trim_matches('_').to_string()
    };

    let now: DateTime<Utc> = Utc::now();
    let out_name = format!("{}_{}.mp4", now.format("%Y%m%d_%H%M%S"), safe_title);
    let out_path = Path::new(clips_dir).join(&out_name);

    let concat_list = tmp_dir.join("concat.txt");
    let mut content = String::new();
    for p in &prepared_files {
        let escaped = p.to_string_lossy().replace('\'', "'\\''");
        content.push_str(&format!("file '{}'\n", escaped));
    }
    fs::write(&concat_list, content).map_err(|e| e.to_string())?;

    let stitched_path = if has_music {
        tmp_dir.join("stitched.mp4")
    } else {
        out_path.clone()
    };

    let mut cmd = Command::new("ffmpeg");
    cmd.args(["-y", "-f", "concat", "-safe", "0", "-i"])
        .arg(&concat_list)
        .args(["-c", "copy", "-movflags", "+faststart"])
        .arg(&stitched_path);

    #[cfg(target_os = "windows")]
    cmd.creation_flags(CREATE_NO_WINDOW);

    let out = cmd
        .output()
        .map_err(|e| format!("Failed to concat montage: {}", e))?;

    if !out.status.success() {
        return Err(format!(
            "Montage concat failed: {}",
            String::from_utf8_lossy(&out.stderr)
        ));
    }

    // Optional background music mix (copies video stream losslessly!)
    if let (true, Some(music_file)) = (has_music, req.music_path.as_ref()) {
        let mvol = req.music_volume.clamp(0.0, 2.0);
        let moff = req.music_offset_secs.max(0.0);
        // normalize=0: amix otherwise halves both inputs, so the export came out quieter than
        // the editor preview (which plays clip and music at their own volumes).
        let filter = format!(
            "[1:a]volume={:.3}[bg];[0:a][bg]amix=inputs=2:duration=first:dropout_transition=2:normalize=0[aout]",
            mvol
        );
        let mut mcmd = Command::new("ffmpeg");
        mcmd.args(["-y", "-i"])
            .arg(&stitched_path)
            .args(["-ss", &format!("{:.3}", moff), "-stream_loop", "-1", "-i"])
            .arg(music_file)
            .args([
                "-filter_complex",
                &filter,
                "-map",
                "0:v:0",
                "-map",
                "[aout]",
                "-c:v",
                "copy",
                "-c:a",
                "aac",
                "-b:a",
                "192k",
                "-shortest",
                "-movflags",
                "+faststart",
            ])
            .arg(&out_path);
        #[cfg(target_os = "windows")]
        mcmd.creation_flags(CREATE_NO_WINDOW);

        let mout = mcmd
            .output()
            .map_err(|e| format!("Failed to mix music: {}", e))?;
        if !mout.status.success() {
            return Err(format!(
                "Music mix failed: {}",
                String::from_utf8_lossy(&mout.stderr)
            ));
        }
    }

    let size_bytes = fs::metadata(&out_path).map(|m| m.len()).unwrap_or(0);
    Ok(SavedClip {
        filename: out_name,
        path: out_path.to_string_lossy().to_string(),
        created_ms: Utc::now().timestamp_millis(),
        size_bytes,
    })
}
