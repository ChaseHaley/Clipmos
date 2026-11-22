export interface AppConfig {
  obs_host: string;
  obs_port: number;
  obs_password: string;
  obs_exe_path: string;
  buffer_dir: string;
  clips_dir: string;
  rolling_minutes: number;
  segment_seconds: number;
  gsi_port: number;
  auto_record: boolean;
  auto_launch_obs: boolean;
  auto_stop_delay_secs: number;
  watched_games: string[];
  multikill_window_secs: number;
}

export interface ObsStatus {
  connected: boolean;
  recording: boolean;
  recording_paused: boolean;
  record_timecode: string;
  last_error: string | null;
}

export interface GsiStatus {
  listening: boolean;
  port: number;
  last_packet_ms: number | null;
  current_map: string | null;
  round_phase: string | null;
}

export interface FullStatus {
  obs: ObsStatus;
  gsi: GsiStatus;
  media_base_url: string;
  detected_game: string | null;
  auto_record: boolean;
  auto_started_recording: boolean;
}

export interface VideoSegment {
  filename: string;
  path: string;
  start_ms: number;
  end_ms: number;
  duration_secs: number;
  size_bytes: number;
  is_active: boolean;
}

export interface BufferSummary {
  segments: VideoSegment[];
  total_duration_secs: number;
  total_size_bytes: number;
  oldest_ms: number | null;
  newest_ms: number | null;
}

export interface TimelineEvent {
  id: string;
  timestamp_ms: number;
  kind:
    | "kill"
    | "headshot"
    | "multikill_2k"
    | "multikill_3k"
    | "multikill_4k"
    | "multikill_5k"
    | "death"
    | "round_start"
    | "round_end"
    | "bomb_planted"
    | "bomb_defused"
    | "bomb_exploded"
    | "bookmark"
    | "session_change"
    | string;
  label: string;
  game: string;
  map: string | null;
  mode?: string | null;
  round?: number | null;
  activity?: string | null;
}

export interface SavedClip {
  filename: string;
  path: string;
  created_ms: number;
  size_bytes: number;
}

export interface MontagePart {
  id: string;
  label: string;
  start_ms: number;
  end_ms: number;
  speed: number;
  muted: boolean;
}

export interface PickedAudio {
  path: string;
  filename: string;
  serve_name: string;
}
