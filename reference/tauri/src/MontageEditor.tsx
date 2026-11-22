import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import { invoke } from "@tauri-apps/api/core";
import {
  ArrowLeft,
  ArrowRight,
  Copy,
  Link2,
  Music,
  Pause,
  Play,
  Scissors,
  Trash2,
  Volume2,
  VolumeX,
  X,
} from "lucide-react";
import type { MontagePart, PickedAudio, VideoSegment } from "./types";

interface Props {
  segments: VideoSegment[];
  mediaBaseUrl: string;
  parts: MontagePart[];
  setParts: React.Dispatch<React.SetStateAction<MontagePart[]>>;
  clipTitle: string;
  setClipTitle: (t: string) => void;
  clipVolume: number;
  setClipVolume: (v: number) => void;
  music: PickedAudio | null;
  setMusic: (m: PickedAudio | null) => void;
  musicVolume: number;
  setMusicVolume: (v: number) => void;
  musicOffsetSecs: number;
  setMusicOffsetSecs: React.Dispatch<React.SetStateAction<number>>;
  exporting: boolean;
  onExport: () => void;
  onBackToBuffer: () => void;
  showToast: (msg: string) => void;
}

function fmtSec(secs: number): string {
  const s = Math.max(0, secs);
  const m = Math.floor(s / 60);
  const rem = Math.floor(s % 60);
  const tenths = Math.floor((s % 1) * 10);
  return `${m}:${String(rem).padStart(2, "0")}.${tenths}`;
}

export default function MontageEditor({
  segments,
  mediaBaseUrl,
  parts,
  setParts,
  clipTitle,
  setClipTitle,
  clipVolume,
  setClipVolume,
  music,
  setMusic,
  musicVolume,
  setMusicVolume,
  musicOffsetSecs,
  setMusicOffsetSecs,
  exporting,
  onExport,
  onBackToBuffer,
  showToast,
}: Props) {
  const videoRef = useRef<HTMLVideoElement | null>(null);
  const audioRef = useRef<HTMLAudioElement | null>(null);
  const pendingSeekSecRef = useRef<number | null>(null);
  const wantPlayRef = useRef<boolean>(false);
  const isTransitioningRef = useRef<boolean>(false);

  const [selectedId, setSelectedId] = useState<string | null>(
    parts[0]?.id ?? null
  );
  const [isPlaying, setIsPlaying] = useState(false);
  const [playheadOutSec, setPlayheadOutSec] = useState(0);

  const [ytUrl, setYtUrl] = useState("");
  const [importingYt, setImportingYt] = useState(false);
  const [audioLibrary, setAudioLibrary] = useState<PickedAudio[]>([]);

  const refreshAudioLibrary = useCallback(async () => {
    try {
      const list = await invoke<PickedAudio[]>("list_audio_library");
      setAudioLibrary(list);
    } catch (e) {
      console.error("Failed to load audio library:", e);
    }
  }, []);

  useEffect(() => {
    refreshAudioLibrary();
  }, [refreshAudioLibrary]);

  // Keep selectedId valid
  useEffect(() => {
    if (parts.length === 0) {
      setSelectedId(null);
    } else if (!selectedId || !parts.some((p) => p.id === selectedId)) {
      setSelectedId(parts[0].id);
    }
  }, [parts, selectedId]);

  // Compute proportional output timeline layout
  const layout = useMemo(() => {
    let cursor = 0;
    const items = parts.map((part) => {
      const rawDur = Math.max(0.2, (part.end_ms - part.start_ms) / 1000);
      const outDur = rawDur / part.speed;
      const outStart = cursor;
      cursor += outDur;
      return { part, rawDur, outDur, outStart, outEnd: cursor };
    });
    return { items, totalOutSecs: cursor };
  }, [parts]);

  // Find which montage part + absolute ms corresponds to `playheadOutSec`
  const activeCursor = useMemo(() => {
    if (layout.items.length === 0) return null;
    const clamped = Math.min(
      Math.max(0, playheadOutSec),
      Math.max(0, layout.totalOutSecs - 0.01)
    );
    const hitIdx = layout.items.findIndex(
      (it) => clamped >= it.outStart && clamped <= it.outEnd
    );
    const idx = hitIdx === -1 ? layout.items.length - 1 : hitIdx;
    const item = layout.items[idx];
    const inPartOut = Math.max(0, clamped - item.outStart);
    const absMs = item.part.start_ms + inPartOut * item.part.speed * 1000;
    return { idx, item, absMs };
  }, [layout, playheadOutSec]);

  // Map absMs to the underlying buffer video segment
  const activeMedia = useMemo(() => {
    if (!activeCursor || segments.length === 0) return null;
    const ms = activeCursor.absMs;
    let seg = segments.find((s) => ms >= s.start_ms && ms <= s.end_ms);
    if (!seg) {
      seg = ms < segments[0].start_ms ? segments[0] : segments[segments.length - 1];
    }
    const ver = seg.is_active ? "live" : String(seg.size_bytes);
    const url = `${mediaBaseUrl}/media/buffer/${encodeURIComponent(
      seg.filename
    )}?v=${ver}`;
    const offsetSec = Math.max(
      0,
      Math.min(seg.duration_secs, (ms - seg.start_ms) / 1000)
    );
    return { seg, url, offsetSec };
  }, [activeCursor, segments, mediaBaseUrl]);

  const currentUrlRef = useRef<string>("");

  // Sync video element when seeking or switching parts
  const seekMontageTo = useCallback(
    (targetOutSec: number, autoPlay?: boolean) => {
      const clamped = Math.min(Math.max(0, targetOutSec), layout.totalOutSecs);
      setPlayheadOutSec(clamped);

      const hit =
        layout.items.find(
          (it) => clamped >= it.outStart && clamped <= it.outEnd
        ) ?? layout.items[layout.items.length - 1];
      if (!hit || segments.length === 0) return;

      const absMs =
        hit.part.start_ms + (clamped - hit.outStart) * hit.part.speed * 1000;
      let seg = segments.find((s) => absMs >= s.start_ms && absMs <= s.end_ms);
      if (!seg) {
        seg =
          absMs < segments[0].start_ms
            ? segments[0]
            : segments[segments.length - 1];
      }
      const ver = seg.is_active ? "live" : String(seg.size_bytes);
      const nextUrl = `${mediaBaseUrl}/media/buffer/${encodeURIComponent(
        seg.filename
      )}?v=${ver}`;
      const segOffset = Math.max(
        0,
        Math.min(seg.duration_secs, (absMs - seg.start_ms) / 1000)
      );

      if (autoPlay != null) wantPlayRef.current = autoPlay;

      // Guard against stale onTimeUpdate events firing before the seek / src swap completes
      isTransitioningRef.current = true;

      const v = videoRef.current;
      if (v) {
        v.playbackRate = Math.min(16, Math.max(0.25, hit.part.speed));
        v.muted = hit.part.muted;
        v.volume = Math.min(1, Math.max(0, clipVolume));
        if (currentUrlRef.current === nextUrl) {
          if (Math.abs(v.currentTime - segOffset) < 0.05) {
            // Already at target frame — onSeeked won't fire, so release guard immediately
            isTransitioningRef.current = false;
            if (wantPlayRef.current && v.paused) {
              v.play().catch(() => {});
            }
          } else {
            v.currentTime = segOffset;
          }
        } else {
          pendingSeekSecRef.current = segOffset;
        }
      }

      const a = audioRef.current;
      if (a && music) {
        a.volume = Math.min(1, Math.max(0, musicVolume));
        a.currentTime = Math.max(0, musicOffsetSecs + clamped);
        if (wantPlayRef.current && a.paused) {
          a.play().catch(() => {});
        }
      }
    },
    [layout, segments, mediaBaseUrl, clipVolume, music, musicVolume, musicOffsetSecs]
  );

  // Apply playbackRate & volume whenever active part changes
  useEffect(() => {
    const v = videoRef.current;
    if (!v || !activeCursor) return;
    v.playbackRate = Math.min(16, Math.max(0.25, activeCursor.item.part.speed));
    v.muted = activeCursor.item.part.muted;
    v.volume = Math.min(1, Math.max(0, clipVolume));
  }, [activeCursor, clipVolume]);

  useEffect(() => {
    if (audioRef.current) {
      audioRef.current.volume = Math.min(1, Math.max(0, musicVolume));
    }
  }, [musicVolume]);

  const togglePlay = () => {
    const v = videoRef.current;
    const a = audioRef.current;
    if (!v || layout.items.length === 0) return;

    if (isPlaying) {
      wantPlayRef.current = false;
      v.pause();
      a?.pause();
      setIsPlaying(false);
    } else {
      const startAt =
        playheadOutSec >= layout.totalOutSecs - 0.15 ? 0 : playheadOutSec;
      wantPlayRef.current = true;
      setIsPlaying(true);
      seekMontageTo(startAt, true);
    }
  };

  // Editing operations
  const selectedPart = parts.find((p) => p.id === selectedId) ?? null;

  const handleSplitAtPlayhead = () => {
    if (!activeCursor) return;
    const { item, absMs } = activeCursor;
    const minSliceMs = 400;
    if (
      absMs - item.part.start_ms < minSliceMs ||
      item.part.end_ms - absMs < minSliceMs
    ) {
      showToast("Move the playhead inside a clip (away from its edges) to split");
      return;
    }
    const leftPart: MontagePart = {
      ...item.part,
      id: `${item.part.id}-a-${Date.now()}`,
      label: `${item.part.label} (A)`,
      end_ms: Math.round(absMs),
    };
    const rightPart: MontagePart = {
      ...item.part,
      id: `${item.part.id}-b-${Date.now()}`,
      label: `${item.part.label} (B)`,
      start_ms: Math.round(absMs),
    };
    setParts((prev) => {
      const i = prev.findIndex((p) => p.id === item.part.id);
      if (i === -1) return prev;
      const copy = [...prev];
      copy.splice(i, 1, leftPart, rightPart);
      return copy;
    });
    setSelectedId(rightPart.id);
    showToast("Split clip at playhead — you can now change each half's speed!");
  };

  const updateSelected = (patch: Partial<MontagePart>) => {
    if (!selectedId) return;
    setParts((prev) =>
      prev.map((p) => (p.id === selectedId ? { ...p, ...patch } : p))
    );
  };

  const moveSelected = (dir: -1 | 1) => {
    if (!selectedId) return;
    setParts((prev) => {
      const i = prev.findIndex((p) => p.id === selectedId);
      const target = i + dir;
      if (i === -1 || target < 0 || target >= prev.length) return prev;
      const next = [...prev];
      [next[i], next[target]] = [next[target], next[i]];
      return next;
    });
  };

  const duplicateSelected = () => {
    if (!selectedPart) return;
    const dup: MontagePart = {
      ...selectedPart,
      id: `${Date.now()}-${Math.random()}`,
      label: `${selectedPart.label} (copy)`,
    };
    setParts((prev) => {
      const i = prev.findIndex((p) => p.id === selectedPart.id);
      const next = [...prev];
      next.splice(i + 1, 0, dup);
      return next;
    });
    setSelectedId(dup.id);
  };

  const deleteSelected = () => {
    if (!selectedId) return;
    setParts((prev) => prev.filter((p) => p.id !== selectedId));
  };

  const handlePickMusic = async () => {
    try {
      const picked = await invoke<PickedAudio | null>("pick_audio_file");
      if (picked) {
        setMusic(picked);
        setMusicOffsetSecs(0);
        refreshAudioLibrary();
        showToast(`Added music track: ${picked.filename}`);
      }
    } catch (e) {
      showToast(`Could not load audio: ${String(e)}`);
    }
  };

  const handleImportYoutube = async () => {
    const trimmed = ytUrl.trim();
    if (!trimmed) {
      showToast("Paste a YouTube URL first");
      return;
    }
    setImportingYt(true);
    try {
      const picked = await invoke<PickedAudio>("import_youtube_audio", {
        url: trimmed,
      });
      setMusic(picked);
      setMusicOffsetSecs(0);
      setYtUrl("");
      refreshAudioLibrary();
      showToast(`Saved to Audio Library: ${picked.filename}`);
    } catch (e) {
      showToast(String(e));
    } finally {
      setImportingYt(false);
    }
  };

  const handleDeleteLibraryItem = async (item: PickedAudio) => {
    try {
      await invoke("delete_audio_library_item", {
        serveName: item.serve_name,
      });
      if (music?.serve_name === item.serve_name) {
        audioRef.current?.pause();
        setMusic(null);
      }
      refreshAudioLibrary();
      showToast(`Removed from library: ${item.filename}`);
    } catch (e) {
      showToast(String(e));
    }
  };

  const musicUrl = music
    ? `${mediaBaseUrl}/media/audio/${encodeURIComponent(music.serve_name)}`
    : "";

  const handleTrackClick = (e: React.MouseEvent<HTMLDivElement>) => {
    if (layout.totalOutSecs <= 0) return;
    const rect = e.currentTarget.getBoundingClientRect();
    const ratio = Math.min(1, Math.max(0, (e.clientX - rect.left) / rect.width));
    seekMontageTo(ratio * layout.totalOutSecs, isPlaying);
  };

  if (parts.length === 0) {
    return (
      <div className="editor-empty">
        <h3>Montage Editor is empty</h3>
        <p>
          Go back to the <b>Buffer</b> view, mark <b>Start clip</b> /{" "}
          <b>End clip</b> (or right-click the timeline), and click{" "}
          <b>+ Add to Montage</b> — even a single large clip works, because you
          can split it into pieces and speed up parts right here!
        </p>
        <button className="primary" onClick={onBackToBuffer}>
          ← Back to Buffer
        </button>
      </div>
    );
  }

  return (
    <div className="editor-shell">
      {/* Top 16:9 Preview + Inspector */}
      <div className="editor-top">
        <div className="editor-video-slot">
          <div className="video-16x9">
            {activeMedia ? (
              <video
                ref={videoRef}
                src={activeMedia.url}
                onLoadedMetadata={(e) => {
                  currentUrlRef.current = activeMedia.url;
                  const v = e.currentTarget;
                  const targetSec =
                    pendingSeekSecRef.current != null
                      ? pendingSeekSecRef.current
                      : activeMedia.offsetSec;
                  pendingSeekSecRef.current = null;
                  if (activeCursor) {
                    v.playbackRate = Math.min(
                      16,
                      Math.max(0.25, activeCursor.item.part.speed)
                    );
                    v.muted = activeCursor.item.part.muted;
                    v.volume = Math.min(1, Math.max(0, clipVolume));
                  }
                  if (Math.abs(v.currentTime - targetSec) > 0.05) {
                    isTransitioningRef.current = true;
                    v.currentTime = targetSec;
                  } else {
                    isTransitioningRef.current = false;
                    if (wantPlayRef.current) {
                      v.play().catch(() => {});
                    }
                  }
                }}
                onSeeked={(e) => {
                  isTransitioningRef.current = false;
                  const v = e.currentTarget;
                  if (activeCursor) {
                    v.playbackRate = Math.min(
                      16,
                      Math.max(0.25, activeCursor.item.part.speed)
                    );
                    v.muted = activeCursor.item.part.muted;
                    v.volume = Math.min(1, Math.max(0, clipVolume));
                  }
                  if (wantPlayRef.current && v.paused) {
                    v.play().catch(() => {});
                  }
                }}
                onTimeUpdate={(e) => {
                  if (!activeCursor || !activeMedia) return;
                  const v = e.currentTarget;
                  if (
                    isTransitioningRef.current ||
                    v.seeking ||
                    currentUrlRef.current !== activeMedia.url
                  ) {
                    return;
                  }
                  const curAbsMs =
                    activeMedia.seg.start_ms + v.currentTime * 1000;
                  const part = activeCursor.item.part;

                  if (curAbsMs >= part.end_ms - 80) {
                    // Advance seamlessly to next montage part!
                    const nextIdx = activeCursor.idx + 1;
                    if (nextIdx < layout.items.length) {
                      seekMontageTo(
                        layout.items[nextIdx].outStart + 0.01,
                        wantPlayRef.current
                      );
                    } else {
                      wantPlayRef.current = false;
                      v.pause();
                      audioRef.current?.pause();
                      setIsPlaying(false);
                      setPlayheadOutSec(layout.totalOutSecs);
                    }
                    return;
                  }

                  const elapsedRaw = Math.max(
                    0,
                    (curAbsMs - part.start_ms) / 1000
                  );
                  setPlayheadOutSec(
                    activeCursor.item.outStart + elapsedRaw / part.speed
                  );
                }}
                onEnded={() => {
                  if (!activeCursor || !activeMedia) return;
                  // If the current part continues into the next buffer segment, jump cleanly into it!
                  const segEndMs = activeMedia.seg.end_ms;
                  const part = activeCursor.item.part;
                  if (part.end_ms > segEndMs + 200) {
                    const nextOut =
                      activeCursor.item.outStart +
                      (segEndMs + 100 - part.start_ms) / 1000 / part.speed;
                    seekMontageTo(nextOut, wantPlayRef.current);
                    return;
                  }
                  const nextIdx = activeCursor.idx + 1;
                  if (nextIdx < layout.items.length) {
                    seekMontageTo(
                      layout.items[nextIdx].outStart + 0.01,
                      wantPlayRef.current
                    );
                  } else {
                    wantPlayRef.current = false;
                    audioRef.current?.pause();
                    setIsPlaying(false);
                  }
                }}
              />
            ) : null}

            {activeCursor && (
              <div className="editor-hud-badge">
                Part {activeCursor.idx + 1}/{parts.length} ·{" "}
                {activeCursor.item.part.speed}x
                {activeCursor.item.part.muted ? " · MUTED" : ""}
              </div>
            )}
          </div>
          {musicUrl && <audio ref={audioRef} src={musicUrl} loop />}
        </div>

        {/* Selected Clip Inspector */}
        <aside className="editor-inspector">
          <div className="rail-head">
            <span>Selected Clip</span>
            {selectedPart && (
              <span style={{ color: "var(--ct)" }}>{selectedPart.speed}x</span>
            )}
          </div>
          {selectedPart ? (
            <div className="rail-body" style={{ gap: 10 }}>
              <div className="form-field">
                <label>Clip Label</label>
                <input
                  type="text"
                  value={selectedPart.label}
                  onChange={(e) => updateSelected({ label: e.target.value })}
                />
              </div>

              <div className="form-field">
                <label>Speed Multiplier</label>
                <div className="speed-pills">
                  {[0.5, 1, 2, 4, 8].map((sp) => (
                    <span
                      key={sp}
                      className={`spd ${
                        selectedPart.speed === sp ? "active" : ""
                      }`}
                      onClick={() => updateSelected({ speed: sp })}
                    >
                      {sp}x
                    </span>
                  ))}
                </div>
              </div>

              <div className="form-field">
                <label>Fine Trim (Start / End)</label>
                <div className="controls-group">
                  <button
                    onClick={() =>
                      updateSelected({
                        start_ms: Math.max(0, selectedPart.start_ms - 1000),
                      })
                    }
                  >
                    Start -1s
                  </button>
                  <button
                    onClick={() =>
                      updateSelected({
                        start_ms: Math.min(
                          selectedPart.end_ms - 500,
                          selectedPart.start_ms + 1000
                        ),
                      })
                    }
                  >
                    Start +1s
                  </button>
                </div>
                <div className="controls-group" style={{ marginTop: 4 }}>
                  <button
                    onClick={() =>
                      updateSelected({
                        end_ms: Math.max(
                          selectedPart.start_ms + 500,
                          selectedPart.end_ms - 1000
                        ),
                      })
                    }
                  >
                    End -1s
                  </button>
                  <button
                    onClick={() =>
                      updateSelected({ end_ms: selectedPart.end_ms + 1000 })
                    }
                  >
                    End +1s
                  </button>
                </div>
              </div>

              <div className="form-field">
                <label>Clip Actions</label>
                <div className="controls-group">
                  <button onClick={() => moveSelected(-1)} title="Move Left">
                    <ArrowLeft size={12} />
                  </button>
                  <button onClick={() => moveSelected(1)} title="Move Right">
                    <ArrowRight size={12} />
                  </button>
                  <button
                    onClick={() =>
                      updateSelected({ muted: !selectedPart.muted })
                    }
                  >
                    {selectedPart.muted ? (
                      <>
                        <VolumeX size={12} /> Unmute
                      </>
                    ) : (
                      <>
                        <Volume2 size={12} /> Mute
                      </>
                    )}
                  </button>
                  <button onClick={duplicateSelected} title="Duplicate">
                    <Copy size={12} />
                  </button>
                  <button
                    className="danger"
                    onClick={deleteSelected}
                    title="Delete part"
                  >
                    <Trash2 size={12} />
                  </button>
                </div>
              </div>

              {/* Persistent Audio Library (reusable across montages & restarts) */}
              <div className="form-field" style={{ marginTop: 4 }}>
                <label>Audio Library ({audioLibrary.length})</label>
                {audioLibrary.length === 0 ? (
                  <div style={{ fontSize: 11, color: "var(--muted)" }}>
                    Imported YouTube &amp; local tracks are saved here for 1-click reuse.
                  </div>
                ) : (
                  <div style={{ display: "flex", flexDirection: "column", gap: 4, maxHeight: 150, overflowY: "auto" }}>
                    {audioLibrary.map((item) => {
                      const isActive = music?.serve_name === item.serve_name;
                      return (
                        <div
                          key={item.serve_name}
                          className="list-item"
                          style={{
                            borderColor: isActive ? "var(--ct)" : undefined,
                            background: isActive ? "#182338" : undefined,
                            padding: "5px 7px",
                          }}
                          onClick={() => {
                            setMusic(item);
                            setMusicOffsetSecs(0);
                            showToast(`Loaded from library: ${item.filename}`);
                          }}
                        >
                          <div className="list-item-main" style={{ gap: 6 }}>
                            <Music size={12} color={isActive ? "#38bdf8" : "#c084fc"} />
                            <div className="list-item-title" title={item.filename}>
                              {item.filename}
                            </div>
                          </div>
                          <button
                            style={{ padding: "2px 4px" }}
                            title="Delete from library"
                            onClick={(e) => {
                              e.stopPropagation();
                              handleDeleteLibraryItem(item);
                            }}
                          >
                            <Trash2 size={11} />
                          </button>
                        </div>
                      );
                    })}
                  </div>
                )}
              </div>
            </div>
          ) : null}

          <div className="montage-footer" style={{ flexDirection: "column", alignItems: "stretch", gap: 6 }}>
            <input
              type="text"
              value={clipTitle}
              onChange={(e) => setClipTitle(e.target.value)}
              placeholder="Export filename..."
            />
            <button
              className="gold"
              style={{ justifyContent: "center" }}
              disabled={exporting}
              onClick={onExport}
            >
              <Scissors size={13} />
              {exporting
                ? "Rendering Montage..."
                : `Export Montage (${fmtSec(layout.totalOutSecs)})`}
            </button>
          </div>
        </aside>
      </div>

      {/* Bottom Blick-style Multi-Track NLE Timeline */}
      <section className="nle-dock">
        <div className="nle-toolbar">
          <div className="controls-group">
            <button className="primary" onClick={togglePlay}>
              {isPlaying ? <Pause size={13} /> : <Play size={13} />}
              {isPlaying ? "Pause" : "Play Montage"}
            </button>
            <button onClick={handleSplitAtPlayhead}>
              <Scissors size={13} /> Split at Playhead
            </button>
            <span style={{ color: "var(--muted)", marginLeft: 6 }}>
              {fmtSec(playheadOutSec)} / {fmtSec(layout.totalOutSecs)}
            </span>
          </div>

          <div className="controls-group">
            <input
              type="text"
              value={ytUrl}
              onChange={(e) => setYtUrl(e.target.value)}
              onKeyDown={(e) => {
                if (e.key === "Enter" && !importingYt) handleImportYoutube();
              }}
              placeholder="Paste YouTube URL for audio..."
              style={{ width: 215 }}
              disabled={importingYt}
            />
            <button onClick={handleImportYoutube} disabled={importingYt}>
              <Link2 size={13} />
              {importingYt ? "Downloading..." : "Import YT"}
            </button>
            <button onClick={handlePickMusic}>
              <Music size={13} /> {music ? "Local File" : "+ Local Audio"}
            </button>
            {music && (
              <button
                onClick={() => {
                  audioRef.current?.pause();
                  setMusic(null);
                }}
              >
                <X size={12} /> Remove
              </button>
            )}
          </div>
        </div>

        <div className="nle-grid">
          {/* Track Headers */}
          <div className="nle-headers">
            <div className="nle-header-row video">
              <strong>🎬 Video Clips</strong>
              <span style={{ color: "var(--muted)" }}>{parts.length}</span>
            </div>
            <div className="nle-header-row">
              <span>🔊 Clip Audio</span>
              <input
                type="range"
                min={0}
                max={1.5}
                step={0.05}
                value={clipVolume}
                onChange={(e) => setClipVolume(Number(e.target.value))}
                style={{ width: 68 }}
                title={`Clip audio volume: ${Math.round(clipVolume * 100)}%`}
              />
            </div>
            <div className="nle-header-row">
              <span>🎵 Music</span>
              {music ? (
                <input
                  type="range"
                  min={0}
                  max={1}
                  step={0.05}
                  value={musicVolume}
                  onChange={(e) => setMusicVolume(Number(e.target.value))}
                  style={{ width: 68 }}
                  title={`Music volume: ${Math.round(musicVolume * 100)}%`}
                />
              ) : (
                <span style={{ color: "var(--muted)", fontSize: 10 }}>None</span>
              )}
            </div>
          </div>

          {/* Multi-Track Canvas */}
          <div className="nle-lanes" onClick={handleTrackClick}>
            {/* Video Track */}
            <div className="nle-lane video">
              {layout.items.map((it) => {
                const leftPct = (it.outStart / layout.totalOutSecs) * 100;
                const widthPct = (it.outDur / layout.totalOutSecs) * 100;
                const isSel = it.part.id === selectedId;
                const speedCls =
                  it.part.speed > 1
                    ? "fast"
                    : it.part.speed < 1
                    ? "slow"
                    : "normal";
                return (
                  <div
                    key={it.part.id}
                    className={`nle-block ${speedCls} ${isSel ? "selected" : ""}`}
                    style={{ left: `${leftPct}%`, width: `${widthPct}%` }}
                    onClick={(ev) => {
                      ev.stopPropagation();
                      setSelectedId(it.part.id);
                      const rect =
                        ev.currentTarget.parentElement!.getBoundingClientRect();
                      const ratio = Math.min(
                        1,
                        Math.max(0, (ev.clientX - rect.left) / rect.width)
                      );
                      seekMontageTo(ratio * layout.totalOutSecs, isPlaying);
                    }}
                    title={`${it.part.label} (${it.part.speed}x · ${fmtSec(
                      it.outDur
                    )})`}
                  >
                    <span className="nle-block-title">{it.part.label}</span>
                    <span className="nle-speed-tag">{it.part.speed}x</span>
                  </div>
                );
              })}
            </div>

            {/* Clip Audio Track */}
            <div className="nle-lane">
              {layout.items.map((it) => {
                const leftPct = (it.outStart / layout.totalOutSecs) * 100;
                const widthPct = (it.outDur / layout.totalOutSecs) * 100;
                return (
                  <div
                    key={it.part.id}
                    className={`nle-audio-bar ${it.part.muted ? "muted" : ""}`}
                    style={{ left: `${leftPct}%`, width: `${widthPct}%` }}
                  />
                );
              })}
            </div>

            {/* Music Track */}
            <div className="nle-lane">
              {music ? (
                <div className="nle-music-bar">
                  <span>
                    🎵 {music.filename} (offset {musicOffsetSecs}s ·{" "}
                    {Math.round(musicVolume * 100)}%)
                  </span>
                  <div
                    className="controls-group"
                    onClick={(e) => e.stopPropagation()}
                  >
                    <button
                      style={{ padding: "1px 6px", fontSize: 10 }}
                      onClick={() =>
                        setMusicOffsetSecs((s) => Math.max(0, s - 5))
                      }
                    >
                      -5s
                    </button>
                    <button
                      style={{ padding: "1px 6px", fontSize: 10 }}
                      onClick={() => setMusicOffsetSecs((s) => s + 5)}
                    >
                      +5s
                    </button>
                  </div>
                </div>
              ) : (
                <div
                  className="nle-music-empty"
                  onClick={(e) => {
                    e.stopPropagation();
                    handlePickMusic();
                  }}
                >
                  + Click to add background music (.mp3 / .wav / .m4a)
                </div>
              )}
            </div>

            {/* Unified Montage Playhead */}
            <div
              className="nle-playhead"
              style={{
                left: `${
                  layout.totalOutSecs > 0
                    ? (playheadOutSec / layout.totalOutSecs) * 100
                    : 0
                }%`,
              }}
            />
          </div>
        </div>
      </section>
    </div>
  );
}
