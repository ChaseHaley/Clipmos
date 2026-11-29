#+build windows
package export

/*
How much a saved clip or montage is compressed. Original is the export as it always was: a lossless
stream copy where possible, else a high-quality re-encode. Smaller and Compact always re-encode, at a
lower constant quality with a capped bitrate and picture, for files that are quicker to share. Discord
is the best picture that fits DISCORD_BYTES.
*/
Compression :: enum {
	Original,
	Smaller,
	Compact,
	Discord,
}

// The largest video Discord plays in the chat rather than only offering it as a download, in bytes.
DISCORD_BYTES :: 50_000_000

// What a Compression is called, what it does in a few words, and what it re-encodes at; a zero setting
// changes nothing.
@(private)
Compression_Preset :: struct {
	label:       string,
	hint:        string,
	// The constant quality: -cq for h264_nvenc, -crf for libx264.
	quality:     int,
	// The tallest output picture; a taller source is scaled down to it. 0 keeps the source's.
	max_height:  int,
	// The highest output frame rate as ffmpeg takes it ("60"); "" keeps the source's.
	max_fps:     string,
	// The video bitrate cap in kbit/s, so busy moments do not balloon the file.
	max_kbps:    int,
	audio_kbps:  int,
	// The most bytes the export may take, filled at the best picture that fits: the source's when that
	// fits, else two libx264 passes at the bitrate that fills it. 0 for any size.
	limit_bytes: i64,
}

@(private, rodata)
compressions := [Compression]Compression_Preset {
	.Original = {label = "Original", hint = "Lossless, fastest"},
	.Smaller = {
		label = "Smaller",
		hint = "Up to 1080p",
		quality = 27,
		max_height = 1080,
		max_kbps = 12_000,
		audio_kbps = 160,
	},
	.Compact = {
		label = "Compact",
		hint = "Up to 720p",
		quality = 31,
		max_height = 720,
		max_fps = "60",
		max_kbps = 5_000,
		audio_kbps = 128,
	},
	.Discord = {label = "Discord", hint = "Best quality under 50 MB", limit_bytes = DISCORD_BYTES},
}

// What `c` is called.
compression_label :: proc(c: Compression) -> string {
	return compressions[c].label
}

// What `c` does, in a few words.
compression_hint :: proc(c: Compression) -> string {
	return compressions[c].hint
}

// The height a re-encode at `c` scales a `source_height` picture to: the preset's cap when the source is
// taller, else 0 (the source's own, also for an unknown source).
@(private)
compression_height :: proc(c: Compression, source_height: int) -> int {
	limit := compressions[c].max_height
	return limit if limit > 0 && source_height > limit else 0
}

// The frame rate a re-encode at `c` brings a source at ffprobe rate `fps` to: the preset's cap when the
// source is faster, else `fps` itself ("" keeps an unknown source's timing). Not allocated.
@(private)
compression_fps :: proc(c: Compression, fps: string) -> string {
	limit := compressions[c].max_fps
	if limit == "" || fps == "" || rate_value(fps) <= rate_value(limit) {return fps}
	return limit
}
