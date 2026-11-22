import {
  useCallback,
  useEffect,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
} from "react";
import { invoke } from "@tauri-apps/api/core";
import { listen } from "@tauri-apps/api/event";
import {
  Bomb,
  Bookmark,
  CheckCircle2,
  Circle,
  CloudFog,
  Crosshair,
  Crown,
  EyeOff,
  Film,
  Flag,
  Flame,
  FolderOpen,
  Gamepad2,
  HeartPulse,
  Pause,
  Play,
  Plug,
  PlugZap,
  Plus,
  RefreshCw,
  Scissors,
  Settings,
  ShieldCheck,
  Skull,
  Sparkles,
  Square,
  Star,
  Swords,
  Target,
  Trash2,
  Wrench,
  X,
  Zap,
  ZoomIn,
  ZoomOut,
} from "lucide-react";
import MontageEditor from "./MontageEditor";
import type {
  AppConfig,
  BufferSummary,
  FullStatus,
  MontagePart,
  PickedAudio,
  SavedClip,
  TimelineEvent,
  VideoSegment,
} from "./types";

function formatDuration(secs: number): string {
  const s = Math.max(0, Math.floor(secs));
  const h = Math.floor(s / 3600);
  const m = Math.floor((s % 3600) / 60);
  const rem = s % 60;
  if (h > 0) {
    return `${h}:${String(m).padStart(2, "0")}:${String(rem).padStart(2, "0")}`;
  }
  return `${m}:${String(rem).padStart(2, "0")}`;
}

function formatBytes(bytes: number): string {
  if (bytes < 1024 * 1024) return `${(bytes / 1024).toFixed(0)} KB`;
  if (bytes < 1024 * 1024 * 1024)
    return `${(bytes / (1024 * 1024)).toFixed(1)} MB`;
  return `${(bytes / (1024 * 1024 * 1024)).toFixed(2)} GB`;
}

function formatClock(ms: number): string {
  return new Date(ms).toLocaleTimeString([], {
    hour: "2-digit",
    minute: "2-digit",
    second: "2-digit",
  });
}

interface EventVisual {
  bg: string;
  fg: string;
  shortTag?: string;
  tier: "normal" | "multikill" | "ace";
  icon: (size: number) => React.ReactNode;
}

function getEventVisual(kind: string): EventVisual {
  switch (kind) {
    case "multikill_5k":
      return {
        bg: "#facc15",
        fg: "#080a0f",
        shortTag: "ACE",
        tier: "ace",
        icon: (s) => <Crown size={s} strokeWidth={2.5} />,
      };
    case "multikill_4k":
      return {
        bg: "#ec4899",
        fg: "#ffffff",
        shortTag: "4K",
        tier: "multikill",
        icon: (s) => <Flame size={s} strokeWidth={2.5} />,
      };
    case "multikill_3k":
      return {
        bg: "#f97316",
        fg: "#080a0f",
        shortTag: "3K",
        tier: "multikill",
        icon: (s) => <Flame size={s} strokeWidth={2.5} />,
      };
    case "multikill_2k":
      return {
        bg: "#fbbf24",
        fg: "#080a0f",
        shortTag: "2K",
        tier: "multikill",
        icon: (s) => <Zap size={s} strokeWidth={2.5} />,
      };
    case "knife_kill":
      return {
        bg: "#f43f5e",
        fg: "#ffffff",
        shortTag: "KNIFE",
        tier: "multikill",
        icon: (s) => <Swords size={s} strokeWidth={2.5} />,
      };
    case "zeus_kill":
      return {
        bg: "#38bdf8",
        fg: "#080a0f",
        shortTag: "ZEUS",
        tier: "multikill",
        icon: (s) => <Zap size={s} strokeWidth={2.5} />,
      };
    case "blind_kill":
      return {
        bg: "#e2e8f0",
        fg: "#080a0f",
        shortTag: "BLIND",
        tier: "multikill",
        icon: (s) => <EyeOff size={s} strokeWidth={2.5} />,
      };
    case "smoke_kill":
      return {
        bg: "#94a3b8",
        fg: "#080a0f",
        shortTag: "SMOKE",
        tier: "normal",
        icon: (s) => <CloudFog size={s} strokeWidth={2.4} />,
      };
    case "mvp":
      return {
        bg: "#eab308",
        fg: "#080a0f",
        shortTag: "MVP",
        tier: "normal",
        icon: (s) => <Star size={s} strokeWidth={2.5} />,
      };
    case "low_hp_clutch":
      return {
        bg: "#ef4444",
        fg: "#ffffff",
        shortTag: "LOW HP",
        tier: "multikill",
        icon: (s) => <HeartPulse size={s} strokeWidth={2.5} />,
      };
    case "high_dmg":
      return {
        bg: "#fb923c",
        fg: "#080a0f",
        shortTag: "300+",
        tier: "normal",
        icon: (s) => <Sparkles size={s} strokeWidth={2.4} />,
      };
    case "headshot":
      return {
        bg: "#fde047",
        fg: "#080a0f",
        tier: "normal",
        icon: (s) => <Crosshair size={s} strokeWidth={2.4} />,
      };
    case "kill":
      return {
        bg: "#ef4444",
        fg: "#ffffff",
        tier: "normal",
        icon: (s) => <Target size={s} strokeWidth={2.4} />,
      };
    case "death":
      return {
        bg: "#64748b",
        fg: "#ffffff",
        tier: "normal",
        icon: (s) => <Skull size={s} strokeWidth={2.2} />,
      };
    case "bomb_planted":
      return {
        bg: "#fb923c",
        fg: "#080a0f",
        tier: "normal",
        icon: (s) => <Bomb size={s} strokeWidth={2.3} />,
      };
    case "bomb_defused":
      return {
        bg: "#22c55e",
        fg: "#080a0f",
        tier: "normal",
        icon: (s) => <ShieldCheck size={s} strokeWidth={2.4} />,
      };
    case "bomb_exploded":
      return {
        bg: "#b91c1c",
        fg: "#ffffff",
        tier: "normal",
        icon: (s) => <Flame size={s} strokeWidth={2.4} />,
      };
    case "round_start":
      return {
        bg: "#38bdf8",
        fg: "#080a0f",
        tier: "normal",
        icon: (s) => <Flag size={s} strokeWidth={2.3} />,
      };
    case "round_end":
      return {
        bg: "#475569",
        fg: "#e2e8f0",
        tier: "normal",
        icon: (s) => <CheckCircle2 size={s} strokeWidth={2.2} />,
      };
    case "bookmark":
      return {
        bg: "#c084fc",
        fg: "#080a0f",
        tier: "normal",
        icon: (s) => <Bookmark size={s} strokeWidth={2.4} />,
      };
    default:
      return {
        bg: "#60a5fa",
        fg: "#080a0f",
        tier: "normal",
        icon: (s) => <Circle size={s} />,
      };
  }
}

type EventFilter = "all" | "multikills" | "kills" | "bomb";

function matchesFilter(evt: TimelineEvent, filter: EventFilter): boolean {
  if (evt.kind === "session_change") return false;
  if (filter === "all") return true;
  if (filter === "multikills") return evt.kind.startsWith("multikill_");
  if (filter === "kills") {
    return (
      evt.kind === "kill" ||
      evt.kind === "headshot" ||
      evt.kind === "knife_kill" ||
      evt.kind === "zeus_kill" ||
      evt.kind === "blind_kill" ||
      evt.kind === "smoke_kill" ||
      evt.kind.startsWith("multikill_")
    );
  }
  if (filter === "bomb") return evt.kind.startsWith("bomb_");
  return true;
}

interface RoundBlock {
  roundNum: number;
  startMs: number;
  endMs: number;
  bestTag: string;
  tier: "" | "triple" | "quad" | "ace";
}

interface SessionBlock {
  id: string;
  title: string;
  subtitle: string;
  isMenu: boolean;
  startMs: number;
  endMs: number;
  rounds: RoundBlock[];
}

// Settings modal draft. Numeric fields stay strings while editing so they can be cleared and
// retyped; they're parsed and clamped to the input's own min/max on save.
const NUMERIC_SETTINGS = {
  auto_stop_delay_secs: { min: 0, max: 300 },
  multikill_window_secs: { min: 3, max: 60 },
  rolling_minutes: { min: 1, max: 600 },
  segment_seconds: { min: 15, max: 600 },
  obs_port: { min: 1, max: 65535 },
} as const;

type NumericSettingKey = keyof typeof NUMERIC_SETTINGS;

type SettingsForm = Omit<AppConfig, NumericSettingKey | "watched_games"> &
  Record<NumericSettingKey, string> & { watched_games: string };

function configToForm(c: AppConfig): SettingsForm {
  return {
    ...c,
    watched_games: c.watched_games.join(", "),
    auto_stop_delay_secs: String(c.auto_stop_delay_secs),
    multikill_window_secs: String(c.multikill_window_secs),
    rolling_minutes: String(c.rolling_minutes),
    segment_seconds: String(c.segment_seconds),
    obs_port: String(c.obs_port),
  };
}

function formToConfig(form: SettingsForm, current: AppConfig): AppConfig {
  const num = (key: NumericSettingKey): number => {
    const n = Number(form[key]);
    if (form[key].trim() === "" || !Number.isFinite(n)) return current[key];
    const { min, max } = NUMERIC_SETTINGS[key];
    return Math.min(max, Math.max(min, Math.round(n)));
  };
  const games = form.watched_games
    .split(",")
    .map((s) => s.trim())
    .filter(Boolean);
  return {
    ...form,
    watched_games: games.length > 0 ? games : ["cs2.exe"],
    auto_stop_delay_secs: num("auto_stop_delay_secs"),
    multikill_window_secs: num("multikill_window_secs"),
    rolling_minutes: num("rolling_minutes"),
    segment_seconds: num("segment_seconds"),
    obs_port: num("obs_port"),
  };
}

// Applied by the <video> once its new src has loaded metadata.
interface PendingLoad {
  offsetSec: number;
  play: boolean;
}

export default function App() {
  const [config, setConfig] = useState<AppConfig | null>(null);
  const [status, setStatus] = useState<FullStatus | null>(null);
  const [buffer, setBuffer] = useState<BufferSummary | null>(null);
  const [events, setEvents] = useState<TimelineEvent[]>([]);
  const [clips, setClips] = useState<SavedClip[]>([]);

  const [viewMode, setViewMode] = useState<"buffer" | "editor">("buffer");
  const [sidebarTab, setSidebarTab] = useState<"events" | "clips">("events");
  const [eventFilter, setEventFilter] = useState<EventFilter>("all");
  const [selectedSessionId, setSelectedSessionId] = useState<string>("all");
  const [activeRoundNum, setActiveRoundNum] = useState<number | null>(null);
  // null while the settings modal is closed.
  const [settingsForm, setSettingsForm] = useState<SettingsForm | null>(null);
  const [toast, setToast] = useState<string | null>(null);

  // Playback state. The active buffer segment is tracked by filename: pruning removes the
  // oldest segment every split, so indices shift under the player while filenames don't.
  const videoRef = useRef<HTMLVideoElement | null>(null);
  const timelineViewportRef = useRef<HTMLDivElement | null>(null);
  const timelineTrackRef = useRef<HTMLDivElement | null>(null);
  const pendingLoadRef = useRef<PendingLoad | null>(null);
  const lastBufferSegRef = useRef<string | null>(null);
  const [draggingHandle, setDraggingHandle] = useState<"in" | "out" | null>(
    null
  );
  const justDraggedRef = useRef<boolean>(false);
  const [activeSegName, setActiveSegName] = useState<string | null>(null);
  const [segTime, setSegTime] = useState<number>(0);
  const [isPlaying, setIsPlaying] = useState<boolean>(false);
  const [previewClip, setPreviewClip] = useState<SavedClip | null>(null);

  // Timeline zoom & right-click context menu
  const [timelineZoom, setTimelineZoom] = useState<number>(1);
  const [contextMenu, setContextMenu] = useState<{
    x: number;
    y: number;
    targetMs: number;
  } | null>(null);

  // Clip trim range + Multi-clip Montage & Speed queue + persistent Editor audio state
  const [inMs, setInMs] = useState<number | null>(null);
  const [outMs, setOutMs] = useState<number | null>(null);
  const [montage, setMontage] = useState<MontagePart[]>([]);
  const [clipTitle, setClipTitle] = useState<string>("highlight");
  const [exporting, setExporting] = useState<boolean>(false);
  const [editorClipVolume, setEditorClipVolume] = useState<number>(1.0);
  const [editorMusic, setEditorMusic] = useState<PickedAudio | null>(null);
  const [editorMusicVolume, setEditorMusicVolume] = useState<number>(0.35);
  const [editorMusicOffsetSecs, setEditorMusicOffsetSecs] = useState<number>(0);

  const showToast = useCallback((msg: string) => {
    setToast(msg);
    setTimeout(() => setToast((cur) => (cur === msg ? null : cur)), 3800);
  }, []);

  useEffect(() => {
    if (!contextMenu) return;
    const close = () => setContextMenu(null);
    const onKey = (e: KeyboardEvent) => {
      if (e.key === "Escape") setContextMenu(null);
    };
    window.addEventListener("click", close);
    window.addEventListener("keydown", onKey);
    return () => {
      window.removeEventListener("click", close);
      window.removeEventListener("keydown", onKey);
    };
  }, [contextMenu]);

  // Polls overlap when OBS is slow to answer; drop responses older than one already applied.
  const refreshSeqRef = useRef(0);
  const appliedRefreshSeqRef = useRef(0);
  const refreshAll = useCallback(async () => {
    const seq = ++refreshSeqRef.current;
    try {
      const [st, buf, evts, cls] = await Promise.all([
        invoke<FullStatus>("get_status"),
        invoke<BufferSummary>("get_buffer_summary"),
        invoke<TimelineEvent[]>("list_events"),
        invoke<SavedClip[]>("list_clips"),
      ]);
      if (seq < appliedRefreshSeqRef.current) return;
      appliedRefreshSeqRef.current = seq;
      setStatus(st);
      setBuffer(buf);
      setEvents(evts);
      setClips(cls);
    } catch (e) {
      console.error("Refresh failed:", e);
    }
  }, []);

  useEffect(() => {
    invoke<AppConfig>("get_config").then(setConfig);
    refreshAll();
    const timer = setInterval(refreshAll, 3000);

    // The next poll returns pushed events too, so skip ones we already have.
    const unlistenPromise = listen<TimelineEvent>("timeline-event", (event) => {
      setEvents((prev) =>
        prev.some((e) => e.id === event.payload.id)
          ? prev
          : [...prev, event.payload]
      );
    });

    return () => {
      clearInterval(timer);
      unlistenPromise.then((u) => u());
    };
  }, [refreshAll]);

  const segments: VideoSegment[] = useMemo(
    () => buffer?.segments ?? [],
    [buffer]
  );

  const activeSegIdx = useMemo(() => {
    if (segments.length === 0) return -1;
    const idx = segments.findIndex((s) => s.filename === activeSegName);
    return idx === -1 ? 0 : idx;
  }, [segments, activeSegName]);

  const timelineLayout = useMemo(() => {
    let offset = 0;
    const items = segments.map((seg) => {
      const startSec = offset;
      offset += seg.duration_secs;
      return { seg, startSec, endSec: offset };
    });
    return { items, totalSecs: offset };
  }, [segments]);

  const activeSegment = segments[activeSegIdx] ?? null;

  const currentAbsMs = useMemo(() => {
    if (!activeSegment) return null;
    return activeSegment.start_ms + Math.round(segTime * 1000);
  }, [activeSegment, segTime]);

  const currentPlayheadPct = useMemo(() => {
    if (!timelineLayout.totalSecs || !timelineLayout.items[activeSegIdx]) {
      return 0;
    }
    const pos = timelineLayout.items[activeSegIdx].startSec + segTime;
    return Math.min(100, Math.max(0, (pos / timelineLayout.totalSecs) * 100));
  }, [timelineLayout, activeSegIdx, segTime]);

  const absMsToPct = useCallback(
    (ms: number): number | null => {
      if (!timelineLayout.totalSecs || timelineLayout.items.length === 0) {
        return null;
      }
      for (const item of timelineLayout.items) {
        if (ms >= item.seg.start_ms && ms <= item.seg.end_ms) {
          const innerSec = (ms - item.seg.start_ms) / 1000;
          return ((item.startSec + innerSec) / timelineLayout.totalSecs) * 100;
        }
      }
      return null;
    },
    [timelineLayout]
  );

  // Moves the buffer player to `offsetSec` inside `seg`, leaving any clip preview. Seeks in
  // place when that segment is already loaded; otherwise the <video> applies it after loading.
  const seekToSegment = useCallback(
    (seg: VideoSegment, offsetSec: number) => {
      const v = videoRef.current;
      const loaded =
        v != null &&
        !previewClip &&
        pendingLoadRef.current == null &&
        seg.filename === activeSegment?.filename;
      setPreviewClip(null);
      setActiveSegName(seg.filename);
      setSegTime(offsetSec);
      if (loaded) {
        v.currentTime = offsetSec;
      } else {
        pendingLoadRef.current = {
          offsetSec,
          play: pendingLoadRef.current?.play ?? false,
        };
      }
    },
    [previewClip, activeSegment]
  );

  const seekToAbsMs = useCallback(
    (targetMs: number) => {
      if (segments.length === 0) return;
      const seg =
        segments.find((s) => targetMs >= s.start_ms && targetMs <= s.end_ms) ??
        (targetMs < segments[0].start_ms
          ? segments[0]
          : segments[segments.length - 1]);
      seekToSegment(
        seg,
        Math.max(0, Math.min(seg.duration_secs, (targetMs - seg.start_ms) / 1000))
      );
    },
    [segments, seekToSegment]
  );

  const clientXToTimeline = useCallback(
    (clientX: number, trackEl: HTMLDivElement) => {
      if (!timelineLayout.totalSecs || timelineLayout.items.length === 0) {
        return null;
      }
      const rect = trackEl.getBoundingClientRect();
      const ratio = Math.min(
        1,
        Math.max(0, (clientX - rect.left) / rect.width)
      );
      const targetSec = ratio * timelineLayout.totalSecs;

      const hitIdx = timelineLayout.items.findIndex(
        (it) => targetSec >= it.startSec && targetSec <= it.endSec
      );
      const idx = hitIdx === -1 ? timelineLayout.items.length - 1 : hitIdx;
      const item = timelineLayout.items[idx];
      const innerSec = Math.max(0, targetSec - item.startSec);
      const targetMs = item.seg.start_ms + Math.round(innerSec * 1000);
      return { seg: item.seg, innerSec, targetMs };
    },
    [timelineLayout]
  );

  const handleTimelineClick = (e: React.MouseEvent<HTMLDivElement>) => {
    if (justDraggedRef.current) {
      justDraggedRef.current = false;
      return;
    }
    setContextMenu(null);
    const hit = clientXToTimeline(e.clientX, e.currentTarget);
    if (!hit) return;
    seekToSegment(hit.seg, hit.innerSec);
  };

  const handleTimelineContextMenu = (e: React.MouseEvent<HTMLDivElement>) => {
    e.preventDefault();
    const hit = clientXToTimeline(e.clientX, e.currentTarget);
    if (!hit) return;
    setContextMenu({
      x: Math.min(e.clientX, window.innerWidth - 210),
      y: Math.min(e.clientY, window.innerHeight - 190),
      targetMs: hit.targetMs,
    });
  };

  const adjustZoom = useCallback((factor: number, cursorClientX?: number) => {
    const vp = timelineViewportRef.current;
    setTimelineZoom((prev) => {
      const next = Math.min(
        20,
        Math.max(1, Number((prev * factor).toFixed(2)))
      );
      if (vp && next !== prev) {
        const vpRect = vp.getBoundingClientRect();
        const cursorOffset =
          cursorClientX != null ? cursorClientX - vpRect.left : vpRect.width / 2;
        const contentX = vp.scrollLeft + cursorOffset;
        const ratio = next / prev;
        requestAnimationFrame(() => {
          vp.scrollLeft = Math.max(0, contentX * ratio - cursorOffset);
        });
      }
      return next;
    });
  }, []);

  // React registers wheel listeners as passive, where preventDefault() is ignored; attach a
  // native one so zooming doesn't also scroll.
  useEffect(() => {
    const vp = timelineViewportRef.current;
    if (!vp) return;
    const onWheel = (e: WheelEvent) => {
      if (e.shiftKey) return;
      e.preventDefault();
      adjustZoom(e.deltaY < 0 ? 1.3 : 1 / 1.3, e.clientX);
    };
    vp.addEventListener("wheel", onWheel, { passive: false });
    return () => vp.removeEventListener("wheel", onWheel);
  }, [viewMode, adjustZoom]);

  // Manual edits detach the range from the round it was picked from (label + pill highlight).
  // A bound placed past the other one clears it instead of leaving an invisible, unusable range.
  const markIn = (ms: number) => {
    setActiveRoundNum(null);
    setInMs(ms);
    if (outMs != null && outMs <= ms) setOutMs(null);
  };
  const markOut = (ms: number) => {
    setActiveRoundNum(null);
    setOutMs(ms);
    if (inMs != null && inMs >= ms) setInMs(null);
  };

  const startHandleDrag = (handle: "in" | "out") => {
    setActiveRoundNum(null);
    setDraggingHandle(handle);
  };

  // Dragging Start clip / End clip handles on the timeline
  useEffect(() => {
    if (!draggingHandle) return;
    const onMove = (e: MouseEvent) => {
      const trackEl = timelineTrackRef.current;
      if (!trackEl) return;
      const hit = clientXToTimeline(e.clientX, trackEl);
      if (!hit) return;
      if (draggingHandle === "in") {
        setInMs((prev) => {
          const maxAllowed = outMs != null ? outMs - 250 : hit.targetMs;
          const next = Math.min(hit.targetMs, maxAllowed);
          return Number.isFinite(next) ? next : prev;
        });
      } else {
        setOutMs((prev) => {
          const minAllowed = inMs != null ? inMs + 250 : hit.targetMs;
          const next = Math.max(hit.targetMs, minAllowed);
          return Number.isFinite(next) ? next : prev;
        });
      }
      seekToAbsMs(hit.targetMs);
    };
    const onUp = () => {
      justDraggedRef.current = true;
      setDraggingHandle(null);
      setTimeout(() => {
        justDraggedRef.current = false;
      }, 60);
    };
    window.addEventListener("mousemove", onMove);
    window.addEventListener("mouseup", onUp);
    return () => {
      window.removeEventListener("mousemove", onMove);
      window.removeEventListener("mouseup", onUp);
    };
  }, [draggingHandle, clientXToTimeline, inMs, outMs, seekToAbsMs]);

  const rulerTicks = useMemo(() => {
    if (!timelineLayout.totalSecs) return [];
    const targetTickCount = Math.max(6, Math.round(8 * timelineZoom));
    const rawStep = timelineLayout.totalSecs / targetTickCount;
    const niceSteps = [1, 2, 5, 10, 15, 30, 60, 120, 300, 600, 900];
    const step = niceSteps.find((s) => s >= rawStep) ?? 900;
    const ticks: { pct: number; label: string }[] = [];
    for (let t = 0; t < timelineLayout.totalSecs; t += step) {
      ticks.push({
        pct: (t / timelineLayout.totalSecs) * 100,
        label: formatDuration(t),
      });
    }
    return ticks;
  }, [timelineLayout.totalSecs, timelineZoom]);

  const mediaUrl = useMemo(() => {
    if (!status) return "";
    if (previewClip) {
      return `${status.media_base_url}/media/clips/${encodeURIComponent(
        previewClip.filename
      )}`;
    }
    if (!activeSegment) return "";
    // Bust browser cache when a segment transitions from actively-recording -> finalized
    const ver = activeSegment.is_active ? "live" : String(activeSegment.size_bytes);
    return `${status.media_base_url}/media/buffer/${encodeURIComponent(
      activeSegment.filename
    )}?v=${ver}`;
  }, [status, previewClip, activeSegment]);

  // Every src swap reloads the <video> (new segment, a live segment finalizing, returning from a
  // clip preview or from the editor). Carry position and play state across the reload instead
  // of restarting the segment at 0; onLoadedMetadata applies it.
  useLayoutEffect(() => {
    if (!mediaUrl || viewMode !== "buffer") return;
    const pending = pendingLoadRef.current;
    const seg = previewClip ? null : activeSegment?.filename ?? null;
    const resumeAt = seg != null && seg === lastBufferSegRef.current ? segTime : 0;
    pendingLoadRef.current = {
      offsetSec: previewClip ? 0 : pending?.offsetSec ?? resumeAt,
      play: (pending?.play ?? false) || isPlaying,
    };
    if (seg != null) lastBufferSegRef.current = seg;
  }, [mediaUrl, viewMode]);

  const switchView = (mode: "buffer" | "editor") => {
    // The buffer <video> unmounts without a pause event; don't auto-resume it on return.
    if (mode === "editor") setIsPlaying(false);
    setViewMode(mode);
  };

  // Visible events inside the current rolling buffer
  const visibleEvents = useMemo(() => {
    if (!buffer?.oldest_ms || !buffer?.newest_ms) return events;
    return events.filter(
      (e) =>
        e.kind === "bookmark" ||
        (e.timestamp_ms >= buffer.oldest_ms! - 5000 &&
          e.timestamp_ms <= buffer.newest_ms! + 60000)
    );
  }, [events, buffer]);

  // Build universal Session Blocks (handles multiple matches, menu, DM, Refrag, Retakes, non-CS2)
  const sessions: SessionBlock[] = useMemo(() => {
    const oldest = buffer?.oldest_ms ?? 0;
    const newest = buffer?.newest_ms ?? Date.now();
    const sorted = [...visibleEvents].sort(
      (a, b) => a.timestamp_ms - b.timestamp_ms
    );

    const blocks: SessionBlock[] = [];
    let current: SessionBlock | null = null;

    const pushRoundEvent = (block: SessionBlock, evt: TimelineEvent) => {
      if (block.isMenu) return;
      if (evt.mode === "deathmatch") return; // No fake rounds in DM!
      if (evt.kind === "round_start") {
        const nextNum =
          evt.round != null ? evt.round + 1 : block.rounds.length + 1;
        if (block.rounds.length > 0) {
          block.rounds[block.rounds.length - 1].endMs = evt.timestamp_ms;
        }
        block.rounds.push({
          roundNum: nextNum,
          startMs: evt.timestamp_ms,
          endMs: newest,
          bestTag: "",
          tier: "",
        });
      } else if (block.rounds.length > 0) {
        const r = block.rounds[block.rounds.length - 1];
        if (evt.kind === "round_end") {
          r.endMs = evt.timestamp_ms + 4000;
        } else if (evt.kind === "multikill_5k") {
          r.bestTag = "👑5K";
          r.tier = "ace";
        } else if (evt.kind === "multikill_4k" && r.tier !== "ace") {
          r.bestTag = "4K";
          r.tier = "quad";
        } else if (
          evt.kind === "multikill_3k" &&
          r.tier !== "ace" &&
          r.tier !== "quad"
        ) {
          r.bestTag = "3K";
          r.tier = "triple";
        } else if (evt.kind === "multikill_2k" && !r.bestTag) {
          r.bestTag = "2K";
        } else if (evt.kind === "bomb_defused" && !r.bestTag) {
          r.bestTag = "🛡️";
        } else if (evt.kind === "bomb_planted" && !r.bestTag) {
          r.bestTag = "💣";
        }
      }
    };

    for (const evt of sorted) {
      if (evt.kind === "session_change") {
        const isMenu = evt.activity === "menu" || evt.label === "Main Menu";
        const nextTitle = isMenu ? "Main Menu" : evt.map ?? evt.label;
        const nextSub = isMenu ? "Lobby" : (evt.mode ? evt.mode.toUpperCase() : "CS2");
        // Merge duplicate consecutive sessions (e.g. from earlier alt-tabs)
        if (current && current.title === nextTitle && current.subtitle === nextSub) {
          current.endMs = newest;
          continue;
        }
        if (current) current.endMs = evt.timestamp_ms;
        current = {
          id: evt.id,
          title: nextTitle,
          subtitle: nextSub,
          isMenu,
          startMs: evt.timestamp_ms,
          endMs: newest,
          rounds: [],
        };
        blocks.push(current);
      } else if (evt.map && !current) {
        current = {
          id: `auto-${evt.map}-${evt.timestamp_ms}`,
          title: evt.map,
          subtitle: (evt.mode ?? "CS2").toUpperCase(),
          isMenu: false,
          startMs: oldest || evt.timestamp_ms,
          endMs: newest,
          rounds: [],
        };
        blocks.push(current);
        pushRoundEvent(current, evt);
      } else if (current) {
        pushRoundEvent(current, evt);
      }
    }

    return blocks;
  }, [visibleEvents, buffer]);

  const activeSession = useMemo(
    () => sessions.find((s) => s.id === selectedSessionId) ?? null,
    [sessions, selectedSessionId]
  );

  const scopedEvents = useMemo(() => {
    const base = visibleEvents.filter((e) => matchesFilter(e, eventFilter));
    if (!activeSession) return base;
    return base.filter(
      (e) =>
        e.timestamp_ms >= activeSession.startMs - 2000 &&
        e.timestamp_ms <= activeSession.endMs + 2000
    );
  }, [visibleEvents, eventFilter, activeSession]);

  // Montage total output duration
  const montageTotalSecs = useMemo(
    () =>
      montage.reduce(
        (acc, p) => acc + Math.max(0.1, (p.end_ms - p.start_ms) / 1000) / p.speed,
        0
      ),
    [montage]
  );

  // Actions
  const handleToggleAutoRecord = async () => {
    // config is updated from each toggle's response; status lags until the next poll, so a
    // quick second click would have sent the same value again.
    const next = !(config?.auto_record ?? true);
    try {
      const updated = await invoke<AppConfig>("set_auto_record", {
        enabled: next,
      });
      setConfig(updated);
      showToast(
        next ? "Auto-Record armed for watched games" : "Auto-Record paused"
      );
      refreshAll();
    } catch (e) {
      showToast(String(e));
    }
  };

  const handleConnectToggle = async () => {
    try {
      if (status?.obs.connected) {
        await invoke("disconnect_obs");
        showToast("Disconnected from OBS");
      } else {
        await invoke("connect_obs");
        showToast("Connected to OBS WebSocket");
      }
      refreshAll();
    } catch (e) {
      showToast(`OBS error: ${String(e)}`);
    }
  };

  const handleRecordToggle = async () => {
    try {
      if (status?.obs.recording) {
        await invoke("stop_recording");
        showToast("Stopped rolling buffer");
      } else {
        await invoke("start_recording");
        showToast("Started rolling buffer");
      }
      refreshAll();
    } catch (e) {
      showToast(`Recording error: ${String(e)}`);
    }
  };

  const handleInstallGsi = async () => {
    try {
      const path = await invoke<string>("install_cs2_gsi");
      showToast(`Installed CS2 GSI config: ${path}`);
    } catch (e) {
      showToast(String(e));
    }
  };

  const handleClearBuffer = async () => {
    if (
      !window.confirm(
        "Delete all completed segments and events in your rolling buffer? (Saved clips are untouched.)"
      )
    ) {
      return;
    }
    try {
      const deleted = await invoke<number>("clear_buffer");
      setSelectedSessionId("all");
      setActiveRoundNum(null);
      setInMs(null);
      setOutMs(null);
      showToast(`Cleared buffer (${deleted} segments deleted)`);
      refreshAll();
    } catch (e) {
      showToast(`Clear failed: ${String(e)}`);
    }
  };

  const handleDeleteSession = async (s: SessionBlock) => {
    if (
      !window.confirm(
        `Delete session "${s.title}" and its buffered video segments? (Saved clips are untouched.)`
      )
    ) {
      return;
    }
    try {
      const deleted = await invoke<number>("delete_session", {
        startMs: s.startMs,
        endMs: s.endMs,
      });
      if (selectedSessionId === s.id) {
        setSelectedSessionId("all");
        setActiveRoundNum(null);
      }
      showToast(`Deleted "${s.title}" (${deleted} segments removed)`);
      refreshAll();
    } catch (e) {
      showToast(`Delete failed: ${String(e)}`);
    }
  };

  const handleAddBookmark = async (atMs?: number) => {
    const targetMs = atMs ?? currentAbsMs ?? buffer?.newest_ms ?? Date.now();
    try {
      await invoke("add_bookmark", {
        label: `Bookmark @ ${formatClock(targetMs)}`,
        timestampMs: targetMs,
      });
      showToast(`Bookmarked ${formatClock(targetMs)}`);
    } catch (e) {
      showToast(String(e));
    }
  };

  const handleAddRangeToMontage = () => {
    if (inMs == null || outMs == null || outMs <= inMs) {
      showToast("Set Start clip and End clip first");
      return;
    }
    const label =
      activeRoundNum != null
        ? `R${activeRoundNum} (${formatDuration((outMs - inMs) / 1000)})`
        : `${formatClock(inMs)} (${formatDuration((outMs - inMs) / 1000)})`;
    setMontage((prev) => [
      ...prev,
      {
        id: `${Date.now()}-${Math.random()}`,
        label,
        start_ms: inMs,
        end_ms: outMs,
        speed: 1,
        muted: false,
      },
    ]);
    showToast("Added clip part to Montage");
  };

  // Both export buttons (buffer view and editor) render the same montage with the editor's
  // audio settings, so the output doesn't depend on which button was pressed.
  const handleExport = async () => {
    setExporting(true);
    try {
      let saved: SavedClip;
      if (montage.length > 0) {
        saved = await invoke<SavedClip>("export_montage", {
          request: {
            parts: montage.map((p) => ({
              start_ms: p.start_ms,
              end_ms: p.end_ms,
              speed: p.speed,
              muted: p.muted,
            })),
            title: clipTitle || "montage",
            clip_volume: editorClipVolume,
            music_path: editorMusic?.path ?? null,
            music_volume: editorMusicVolume,
            music_offset_secs: editorMusicOffsetSecs,
          },
        });
      } else if (inMs != null && outMs != null && outMs > inMs) {
        saved = await invoke<SavedClip>("export_clip", {
          startMs: inMs,
          endMs: outMs,
          title: clipTitle || "clip",
        });
      } else {
        showToast("Set Start clip & End clip (or add parts to Montage) first");
        setExporting(false);
        return;
      }
      showToast(`Saved: ${saved.filename}`);
      setSidebarTab("clips");
      refreshAll();
    } catch (e) {
      showToast(`Export failed: ${String(e)}`);
    } finally {
      setExporting(false);
    }
  };

  const handleSaveSettings = async () => {
    if (!settingsForm || !config) return;
    try {
      const saved = await invoke<AppConfig>("save_config", {
        newConfig: formToConfig(settingsForm, config),
      });
      setConfig(saved);
      setSettingsForm(null);
      showToast("Settings saved");
    } catch (e) {
      showToast(`Failed to save settings: ${String(e)}`);
    }
  };

  const setSetting = <K extends keyof SettingsForm>(
    key: K,
    value: SettingsForm[K]
  ) => setSettingsForm((f) => (f ? { ...f, [key]: value } : f));

  const inPct = inMs != null ? absMsToPct(inMs) : null;
  const outPct = outMs != null ? absMsToPct(outMs) : null;

  return (
    <div className="app-shell">
      {/* Ultra-slim 38px Top Bar */}
      <header className="topbar">
        <div className="topbar-left">
          <div className="brand">
            <Scissors size={16} color="#38bdf8" />
            <span>Clipper</span>
          </div>

          <div className="mode-switch">
            <button
              className={viewMode === "buffer" ? "active" : ""}
              onClick={() => switchView("buffer")}
            >
              Buffer
            </button>
            <button
              className={viewMode === "editor" ? "active" : ""}
              onClick={() => switchView("editor")}
            >
              Editor ({montage.length})
            </button>
          </div>

          <button
            className={`toggle-btn ${status?.auto_record ? "on" : ""}`}
            onClick={handleToggleAutoRecord}
            title="Auto-record rolling buffer whenever a watched game runs"
          >
            <Gamepad2 size={13} />
            {status?.auto_record
              ? status.detected_game
                ? `Auto: ${status.detected_game}`
                : "Auto: Armed"
              : "Auto: Off"}
          </button>

          <div className="pill">
            <span
              className={`dot ${
                status?.obs.recording
                  ? "red"
                  : status?.obs.connected
                  ? "green"
                  : ""
              }`}
            />
            {status?.obs.recording
              ? `REC ${status.obs.record_timecode}`
              : status?.obs.connected
              ? "OBS Ready"
              : "OBS Offline"}
          </div>

          <button onClick={handleConnectToggle}>
            {status?.obs.connected ? <PlugZap size={13} /> : <Plug size={13} />}
            {status?.obs.connected ? "Disconnect" : "Connect OBS"}
          </button>

          <button
            className={status?.obs.recording ? "danger" : "primary"}
            disabled={!status?.obs.connected}
            onClick={handleRecordToggle}
          >
            {status?.obs.recording ? (
              <>
                <Square size={11} /> Stop
              </>
            ) : (
              <>
                <Circle size={11} /> Record
              </>
            )}
          </button>
        </div>

        <div className="topbar-right">
          <div className="pill">
            <Film size={12} />
            {formatDuration(buffer?.total_duration_secs ?? 0)} /{" "}
            {config?.rolling_minutes ?? 120}m ·{" "}
            {formatBytes(buffer?.total_size_bytes ?? 0)}
          </div>

          <div className="pill">
            <span
              className={`dot ${
                status?.gsi.last_packet_ms
                  ? "green"
                  : status?.gsi.listening
                  ? "amber"
                  : ""
              }`}
            />
            {status?.gsi.current_map
              ? `CS2: ${status.gsi.current_map}`
              : `GSI :${status?.gsi.port ?? 3073}`}
          </div>

          <button onClick={handleInstallGsi} title="Write CS2 GSI .cfg file">
            <Wrench size={13} /> CS2 GSI
          </button>

          <button
            onClick={() => config && setSettingsForm(configToForm(config))}
          >
            <Settings size={13} />
          </button>
        </div>
      </header>

      {/* Main Area: Buffer Studio (05B) OR Blick-style Montage Editor */}
      {viewMode === "editor" ? (
        <MontageEditor
          segments={segments}
          mediaBaseUrl={status?.media_base_url ?? "http://127.0.0.1:3073"}
          parts={montage}
          setParts={setMontage}
          clipTitle={clipTitle}
          setClipTitle={setClipTitle}
          clipVolume={editorClipVolume}
          setClipVolume={setEditorClipVolume}
          music={editorMusic}
          setMusic={setEditorMusic}
          musicVolume={editorMusicVolume}
          setMusicVolume={setEditorMusicVolume}
          musicOffsetSecs={editorMusicOffsetSecs}
          setMusicOffsetSecs={setEditorMusicOffsetSecs}
          exporting={exporting}
          onExport={handleExport}
          onBackToBuffer={() => switchView("buffer")}
          showToast={showToast}
        />
      ) : (
      <div className="workspace-3col">
        {/* LEFT RAIL: Sessions & Rounds (zero vertical height stolen from 16:9 video!) */}
        <aside className="rail">
          <div className="rail-head">
            <span>2h Sessions</span>
            <div className="controls-group" style={{ gap: 4 }}>
              <button
                onClick={handleClearBuffer}
                disabled={segments.length === 0 && events.length === 0}
                title="Clear entire rolling buffer (keeps saved clips)"
                style={{ padding: "2px 5px" }}
              >
                <Trash2 size={11} />
              </button>
              <button
                onClick={refreshAll}
                title="Refresh buffer"
                style={{ padding: "2px 5px" }}
              >
                <RefreshCw size={11} />
              </button>
            </div>
          </div>
          <div className="rail-body">
            <div
              className={`sess-item ${
                selectedSessionId === "all" ? "active" : ""
              }`}
              onClick={() => {
                setSelectedSessionId("all");
                setActiveRoundNum(null);
              }}
            >
              <div className="sess-title" style={{ color: "var(--ct)" }}>
                Full Rolling Buffer
              </div>
              <div className="sess-sub">
                {segments.length} segs ·{" "}
                {formatDuration(buffer?.total_duration_secs ?? 0)}
              </div>
            </div>

            {sessions.map((s) => (
              <div
                key={s.id}
                className={`sess-item ${s.isMenu ? "menu-sess" : ""} ${
                  selectedSessionId === s.id ? "active" : ""
                }`}
                onClick={() => {
                  setSelectedSessionId(s.id);
                  setActiveRoundNum(null);
                  seekToAbsMs(s.startMs);
                }}
              >
                <div
                  style={{
                    display: "flex",
                    justifyContent: "space-between",
                    alignItems: "center",
                    gap: 4,
                  }}
                >
                  <div className="sess-title">{s.title}</div>
                  <button
                    style={{ padding: "1px 4px", flexShrink: 0 }}
                    title={`Delete session "${s.title}"`}
                    onClick={(e) => {
                      e.stopPropagation();
                      handleDeleteSession(s);
                    }}
                  >
                    <Trash2 size={10} />
                  </button>
                </div>
                <div className="sess-sub">
                  {s.subtitle} ·{" "}
                  {formatDuration(Math.max(1, (s.endMs - s.startMs) / 1000))}
                </div>
              </div>
            ))}

            {/* Adaptive Rounds Grid (only shown when session has real rounds!) */}
            {activeSession && activeSession.rounds.length > 0 ? (
              <>
                <div
                  className="rail-head"
                  style={{
                    margin: "6px -8px 2px",
                    borderTop: "1px solid var(--border)",
                  }}
                >
                  <span>Rounds ({activeSession.rounds.length})</span>
                </div>
                <div className="round-grid">
                  {activeSession.rounds.map((r) => (
                    <div
                      key={r.startMs}
                      className={`round-pill ${r.tier} ${
                        activeRoundNum === r.roundNum ? "active" : ""
                      }`}
                      onClick={() => {
                        setActiveRoundNum(r.roundNum);
                        setInMs(r.startMs);
                        setOutMs(r.endMs);
                        seekToAbsMs(r.startMs);
                        showToast(`Selected Round ${r.roundNum}`);
                      }}
                    >
                      <span>R{r.roundNum}</span>
                      <span>{r.bestTag}</span>
                    </div>
                  ))}
                </div>
              </>
            ) : activeSession ? (
              <div
                style={{
                  fontSize: 11,
                  color: "var(--muted)",
                  padding: "6px 4px",
                  lineHeight: 1.45,
                }}
              >
                Continuous mode ({activeSession.subtitle}) — scrub &amp; zoom
                freely on the timeline.
              </div>
            ) : null}
          </div>
        </aside>

        {/* CENTER: Maximized Strict 16:9 Video + Slim Zoomable Timeline */}
        <main className="center-col">
          <div className="video-slot">
            <div className="video-16x9">
              {mediaUrl ? (
                <>
                  <video
                    ref={videoRef}
                    src={mediaUrl}
                    controls
                    onPlay={() => setIsPlaying(true)}
                    onPause={() => setIsPlaying(false)}
                    onLoadedMetadata={(e) => {
                      const pending = pendingLoadRef.current;
                      pendingLoadRef.current = null;
                      if (!pending) return;
                      const v = e.currentTarget;
                      if (pending.offsetSec > 0) v.currentTime = pending.offsetSec;
                      if (pending.play) v.play().catch(() => setIsPlaying(false));
                    }}
                    onTimeUpdate={(e) => {
                      // While a load is pending, currentTime is the reloading element's 0,
                      // not the position we're about to restore.
                      if (!previewClip && !pendingLoadRef.current) {
                        setSegTime(e.currentTarget.currentTime);
                      }
                    }}
                    onEnded={() => {
                      const next = previewClip ? undefined : segments[activeSegIdx + 1];
                      if (!next) return;
                      pendingLoadRef.current = { offsetSec: 0, play: true };
                      setActiveSegName(next.filename);
                      setSegTime(0);
                    }}
                  />
                  {previewClip && (
                    <div className="preview-badge">
                      <span>Preview: {previewClip.filename}</span>
                      <button onClick={() => setPreviewClip(null)}>
                        Back to Buffer
                      </button>
                    </div>
                  )}
                </>
              ) : (
                <div className="empty-stage">
                  <h3>Armed &amp; waiting for your game</h3>
                  <p>
                    With <b>Auto: Armed</b> on, launching{" "}
                    <b>{config?.watched_games.join(", ") ?? "cs2.exe"}</b>{" "}
                    automatically connects OBS and rolls your{" "}
                    {config?.rolling_minutes ?? 120}-minute buffer.
                  </p>
                </div>
              )}
            </div>
          </div>

          {/* Slim Zoomable Timeline Dock */}
          <section className="timeline-dock">
            <div className="timeline-meta">
              <span>
                {activeSegment
                  ? `Seg ${activeSegIdx + 1}/${segments.length} · ${
                      currentAbsMs ? formatClock(currentAbsMs) : ""
                    }`
                  : "Timeline idle"}
                {inMs != null && outMs != null && outMs > inMs
                  ? ` · Clip: ${formatDuration((outMs - inMs) / 1000)}`
                  : ""}
              </span>
              <div className="controls-group">
                <span style={{ marginRight: 4 }}>
                  Right-click to Start/End clip · Scroll to zoom
                </span>
                <button
                  onClick={() => adjustZoom(1 / 1.4)}
                  disabled={timelineZoom <= 1}
                  style={{ padding: "2px 6px" }}
                >
                  <ZoomOut size={12} />
                </button>
                <span style={{ minWidth: 32, textAlign: "center" }}>
                  {timelineZoom.toFixed(1)}x
                </span>
                <button
                  onClick={() => adjustZoom(1.4)}
                  disabled={timelineZoom >= 20}
                  style={{ padding: "2px 6px" }}
                >
                  <ZoomIn size={12} />
                </button>
                {timelineZoom > 1 && (
                  <button
                    onClick={() => setTimelineZoom(1)}
                    style={{ padding: "2px 6px" }}
                  >
                    Fit
                  </button>
                )}
              </div>
            </div>

            <div
              className="timeline-viewport"
              ref={timelineViewportRef}
            >
              <div
                className="timeline-track"
                ref={timelineTrackRef}
                style={{ width: `${timelineZoom * 100}%` }}
                onClick={handleTimelineClick}
                onContextMenu={handleTimelineContextMenu}
              >
                {rulerTicks.map((tick) => (
                  <div
                    key={tick.pct}
                    className="timeline-ruler-tick"
                    style={{ left: `${tick.pct}%` }}
                  >
                    {tick.label}
                  </div>
                ))}

                {timelineLayout.items.slice(1).map((it) => (
                  <div
                    key={it.seg.filename}
                    className="timeline-segment-divider"
                    style={{
                      left: `${(it.startSec / timelineLayout.totalSecs) * 100}%`,
                    }}
                  />
                ))}

                {inPct != null && outPct != null && outPct > inPct && (
                  <div
                    className="timeline-selection"
                    style={{
                      left: `${inPct}%`,
                      width: `${outPct - inPct}%`,
                    }}
                  >
                    <div
                      className={`trim-handle left ${
                        draggingHandle === "in" ? "dragging" : ""
                      }`}
                      title="Drag to adjust Start clip"
                      onMouseDown={(e) => {
                        e.stopPropagation();
                        e.preventDefault();
                        startHandleDrag("in");
                      }}
                    />
                    <div
                      className={`trim-handle right ${
                        draggingHandle === "out" ? "dragging" : ""
                      }`}
                      title="Drag to adjust End clip"
                      onMouseDown={(e) => {
                        e.stopPropagation();
                        e.preventDefault();
                        startHandleDrag("out");
                      }}
                    />
                  </div>
                )}

                {scopedEvents.map((evt) => {
                  const pct = absMsToPct(evt.timestamp_ms);
                  if (pct == null) return null;
                  const vis = getEventVisual(evt.kind);
                  return (
                    <div
                      key={evt.id}
                      className={`timeline-marker ${
                        vis.tier !== "normal" ? vis.tier : ""
                      }`}
                      style={{
                        left: `${pct}%`,
                        background: vis.bg,
                        color: vis.fg,
                      }}
                      title={`${evt.label} (${formatClock(evt.timestamp_ms)})`}
                      onClick={(ev) => {
                        ev.stopPropagation();
                        seekToAbsMs(evt.timestamp_ms - 5000);
                      }}
                    >
                      {vis.icon(vis.tier === "ace" ? 11 : 10)}
                      {vis.shortTag && <span>{vis.shortTag}</span>}
                    </div>
                  );
                })}

                {!previewClip && segments.length > 0 && (
                  <div
                    className="timeline-playhead"
                    style={{ left: `${currentPlayheadPct}%` }}
                  />
                )}
              </div>
            </div>

            <div className="controls-row">
              <div className="controls-group">
                <button
                  onClick={() => {
                    if (!videoRef.current) return;
                    if (videoRef.current.paused) videoRef.current.play();
                    else videoRef.current.pause();
                  }}
                  disabled={!mediaUrl}
                >
                  {isPlaying ? <Pause size={13} /> : <Play size={13} />}
                </button>
                <button
                  disabled={currentAbsMs == null}
                  onClick={() => currentAbsMs != null && markIn(currentAbsMs)}
                >
                  Start clip
                </button>
                <button
                  disabled={currentAbsMs == null}
                  onClick={() => currentAbsMs != null && markOut(currentAbsMs)}
                >
                  End clip
                </button>
                <button
                  className="primary"
                  disabled={inMs == null || outMs == null || outMs <= inMs}
                  onClick={handleAddRangeToMontage}
                >
                  <Plus size={13} /> Add to Montage
                </button>
                <button onClick={() => handleAddBookmark()}>
                  <Bookmark size={12} /> Bookmark
                </button>
              </div>

              <div className="controls-group">
                {montage.length > 0 && (
                  <button onClick={() => switchView("editor")}>
                    Open Editor ({montage.length})
                  </button>
                )}
                <button
                  className="gold"
                  disabled={
                    exporting ||
                    (montage.length === 0 &&
                      (inMs == null || outMs == null || outMs <= inMs))
                  }
                  onClick={() => handleExport()}
                >
                  <Scissors size={13} />
                  {exporting
                    ? "Exporting..."
                    : montage.length > 0
                    ? `Export Montage (${montageTotalSecs.toFixed(1)}s)`
                    : "Save Clip"}
                </button>
              </div>
            </div>
          </section>
        </main>

        {/* RIGHT RAIL: Montage & Speed Composer (top) + Events/Clips (bottom) */}
        <aside className="rail right">
          <div className="montage-section">
            <div className="rail-head">
              <span>Montage &amp; Speed ({montage.length})</span>
              {montage.length > 0 && (
                <button
                  onClick={() => setMontage([])}
                  style={{ padding: "1px 6px", fontSize: 10 }}
                >
                  Clear
                </button>
              )}
            </div>

            <div className="rail-body">
              {montage.length === 0 ? (
                <div
                  style={{
                    color: "var(--muted)",
                    fontSize: 11,
                    lineHeight: 1.5,
                    padding: "6px 2px",
                  }}
                >
                  Queue multiple clips here to stitch them together or speed up
                  rotations (<b>0.5x – 8x</b>). Or leave empty to export a
                  single clip directly.
                </div>
              ) : (
                montage.map((part, idx) => {
                  const outSec =
                    Math.max(0.1, (part.end_ms - part.start_ms) / 1000) /
                    part.speed;
                  return (
                    <div key={part.id} className="montage-card">
                      <div
                        style={{
                          display: "flex",
                          justifyContent: "space-between",
                          alignItems: "center",
                          gap: 6,
                        }}
                      >
                        <strong
                          style={{
                            fontSize: 11.5,
                            overflow: "hidden",
                            textOverflow: "ellipsis",
                            whiteSpace: "nowrap",
                          }}
                        >
                          {idx + 1}. {part.label}
                        </strong>
                        <div className="controls-group" style={{ gap: 4 }}>
                          <span style={{ fontSize: 10.5, color: "var(--muted)" }}>
                            {outSec.toFixed(1)}s
                          </span>
                          <button
                            style={{ padding: "2px 4px" }}
                            onClick={() =>
                              setMontage((prev) =>
                                prev.filter((p) => p.id !== part.id)
                              )
                            }
                          >
                            <Trash2 size={11} />
                          </button>
                        </div>
                      </div>
                      <div className="speed-pills">
                        {[0.5, 1, 2, 4, 8].map((sp) => (
                          <span
                            key={sp}
                            className={`spd ${
                              part.speed === sp ? "active" : ""
                            }`}
                            onClick={() => {
                              setMontage((prev) =>
                                prev.map((p) =>
                                  p.id === part.id ? { ...p, speed: sp } : p
                                )
                              );
                            }}
                          >
                            {sp}x
                          </span>
                        ))}
                      </div>
                    </div>
                  );
                })
              )}
            </div>

            <div className="montage-footer">
              <input
                type="text"
                value={clipTitle}
                onChange={(e) => setClipTitle(e.target.value)}
                placeholder="Clip / montage name..."
                style={{ flex: 1, minWidth: 0 }}
              />
            </div>
          </div>

          <div className="events-section">
            <div className="sidebar-tabs">
              <button
                className={`sidebar-tab ${
                  sidebarTab === "events" ? "active" : ""
                }`}
                onClick={() => setSidebarTab("events")}
              >
                Events ({scopedEvents.length})
              </button>
              <button
                className={`sidebar-tab ${
                  sidebarTab === "clips" ? "active" : ""
                }`}
                onClick={() => setSidebarTab("clips")}
              >
                Clips ({clips.length})
              </button>
            </div>

            {sidebarTab === "events" && (
              <div className="filter-bar">
                {(
                  [
                    ["all", "All"],
                    ["multikills", "2K–5K"],
                    ["kills", "Kills"],
                    ["bomb", "Bomb"],
                  ] as [EventFilter, string][]
                ).map(([key, label]) => (
                  <button
                    key={key}
                    className={`filter-chip ${
                      eventFilter === key ? "active" : ""
                    }`}
                    onClick={() => setEventFilter(key)}
                  >
                    {label}
                  </button>
                ))}
              </div>
            )}

            <div className="rail-body">
              {sidebarTab === "events" ? (
                scopedEvents.length === 0 ? (
                  <div
                    style={{
                      color: "var(--muted)",
                      fontSize: 11,
                      padding: "8px 4px",
                    }}
                  >
                    No events in this scope yet.
                  </div>
                ) : (
                  scopedEvents.map((evt) => {
                    const vis = getEventVisual(evt.kind);
                    return (
                      <div
                        key={evt.id}
                        className="list-item"
                        onClick={() => seekToAbsMs(evt.timestamp_ms - 5000)}
                      >
                        <div className="list-item-main">
                          <span
                            className="event-icon-badge"
                            style={{ background: vis.bg, color: vis.fg }}
                          >
                            {vis.icon(13)}
                          </span>
                          <div style={{ minWidth: 0 }}>
                            <div className="list-item-title">{evt.label}</div>
                            <div className="list-item-sub">
                              {evt.map ? `${evt.map} · ` : ""}
                              {formatClock(evt.timestamp_ms)}
                            </div>
                          </div>
                        </div>
                      </div>
                    );
                  })
                )
              ) : clips.length === 0 ? (
                <div
                  style={{
                    color: "var(--muted)",
                    fontSize: 11,
                    padding: "8px 4px",
                  }}
                >
                  No saved clips yet.
                </div>
              ) : (
                clips.map((clip) => (
                  <div
                    key={clip.filename}
                    className="list-item"
                    onClick={() => setPreviewClip(clip)}
                  >
                    <div className="list-item-main">
                      <Film size={14} color="#38bdf8" />
                      <div style={{ minWidth: 0 }}>
                        <div className="list-item-title">{clip.filename}</div>
                        <div className="list-item-sub">
                          {formatBytes(clip.size_bytes)} ·{" "}
                          {formatClock(clip.created_ms)}
                        </div>
                      </div>
                    </div>
                  </div>
                ))
              )}
            </div>

            <div className="sidebar-footer">
              <button
                style={{ flex: 1, justifyContent: "center" }}
                onClick={() =>
                  config && invoke("open_folder", { path: config.clips_dir })
                }
              >
                <FolderOpen size={13} /> Open Clips Folder
              </button>
            </div>
          </div>
        </aside>
      </div>
      )}

      {/* Right-click Timeline Context Menu */}
      {contextMenu && (
        <div
          className="context-menu"
          style={{ left: contextMenu.x, top: contextMenu.y }}
          onClick={(e) => e.stopPropagation()}
        >
          <div className="context-menu-header">
            {formatClock(contextMenu.targetMs)}
          </div>
          <button
            onClick={() => {
              markIn(contextMenu.targetMs);
              setContextMenu(null);
              showToast(`Start clip: ${formatClock(contextMenu.targetMs)}`);
            }}
          >
            <Scissors size={12} /> Start clip here
          </button>
          <button
            onClick={() => {
              markOut(contextMenu.targetMs);
              setContextMenu(null);
              showToast(`End clip: ${formatClock(contextMenu.targetMs)}`);
            }}
          >
            <Scissors size={12} /> End clip here
          </button>
          {inMs != null && outMs != null && outMs > inMs && (
            <button
              onClick={() => {
                setContextMenu(null);
                handleAddRangeToMontage();
              }}
            >
              <Plus size={12} /> Add selection to Montage
            </button>
          )}
          <button
            onClick={() => {
              const t = contextMenu.targetMs;
              setContextMenu(null);
              handleAddBookmark(t);
            }}
          >
            <Bookmark size={12} /> Add bookmark here
          </button>
          {(inMs != null || outMs != null) && (
            <button
              onClick={() => {
                setActiveRoundNum(null);
                setInMs(null);
                setOutMs(null);
                setContextMenu(null);
              }}
            >
              <X size={12} /> Clear clip range
            </button>
          )}
        </div>
      )}

      {/* Settings Modal */}
      {settingsForm && (
        <div
          className="modal-backdrop"
          onClick={() => setSettingsForm(null)}
        >
          <div className="modal" onClick={(e) => e.stopPropagation()}>
            <div
              style={{
                display: "flex",
                justifyContent: "space-between",
                alignItems: "center",
              }}
            >
              <h3>Clipper Settings</h3>
              <button onClick={() => setSettingsForm(null)}>
                <X size={13} />
              </button>
            </div>

            <div className="form-grid">
              <div className="form-field full">
                <label className="checkbox-row">
                  <input
                    type="checkbox"
                    checked={settingsForm.auto_record}
                    onChange={(e) => setSetting("auto_record", e.target.checked)}
                  />
                  Auto-record rolling buffer whenever a watched game is running
                </label>
              </div>
              <div className="form-field full">
                <label className="checkbox-row">
                  <input
                    type="checkbox"
                    checked={settingsForm.auto_launch_obs}
                    onChange={(e) =>
                      setSetting("auto_launch_obs", e.target.checked)
                    }
                  />
                  Auto-launch OBS minimized if not running
                </label>
              </div>
              <div className="form-field full">
                <label>Watched Game Executables (comma-separated)</label>
                <input
                  type="text"
                  value={settingsForm.watched_games}
                  onChange={(e) => setSetting("watched_games", e.target.value)}
                />
              </div>
              {(
                [
                  ["auto_stop_delay_secs", "Auto-Stop Delay After Game Exits (secs)"],
                  ["multikill_window_secs", "Rapid Multikill Window (secs)"],
                  ["rolling_minutes", "Rolling Buffer Length (minutes)"],
                  ["segment_seconds", "Segment Split Interval (seconds)"],
                ] as [NumericSettingKey, string][]
              ).map(([key, label]) => (
                <div className="form-field" key={key}>
                  <label>{label}</label>
                  <input
                    type="number"
                    min={NUMERIC_SETTINGS[key].min}
                    max={NUMERIC_SETTINGS[key].max}
                    value={settingsForm[key]}
                    onChange={(e) => setSetting(key, e.target.value)}
                  />
                </div>
              ))}
              <div className="form-field">
                <label>OBS WebSocket Host</label>
                <input
                  type="text"
                  value={settingsForm.obs_host}
                  onChange={(e) => setSetting("obs_host", e.target.value)}
                />
              </div>
              <div className="form-field">
                <label>OBS WebSocket Port</label>
                <input
                  type="number"
                  min={NUMERIC_SETTINGS.obs_port.min}
                  max={NUMERIC_SETTINGS.obs_port.max}
                  value={settingsForm.obs_port}
                  onChange={(e) => setSetting("obs_port", e.target.value)}
                />
              </div>
              <div className="form-field full">
                <label>OBS WebSocket Password</label>
                <input
                  type="password"
                  value={settingsForm.obs_password}
                  onChange={(e) => setSetting("obs_password", e.target.value)}
                />
              </div>
              <div className="form-field full">
                <label>Rolling Buffer Folder</label>
                <input
                  type="text"
                  value={settingsForm.buffer_dir}
                  onChange={(e) => setSetting("buffer_dir", e.target.value)}
                />
              </div>
              <div className="form-field full">
                <label>Saved Clips Folder</label>
                <input
                  type="text"
                  value={settingsForm.clips_dir}
                  onChange={(e) => setSetting("clips_dir", e.target.value)}
                />
              </div>
            </div>

            <div
              style={{
                display: "flex",
                justifyContent: "flex-end",
                gap: 8,
                marginTop: 6,
              }}
            >
              <button onClick={() => setSettingsForm(null)}>Cancel</button>
              <button className="primary" onClick={handleSaveSettings}>
                Save Settings
              </button>
            </div>
          </div>
        </div>
      )}

      {toast && <div className="toast">{toast}</div>}
    </div>
  );
}
