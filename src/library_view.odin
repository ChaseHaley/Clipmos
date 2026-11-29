package main

import "core:fmt"
import "core:os"
import "core:strings"
import "cosmos:platform"
import "cosmos:ui"
import "clipmos:audiolib"
import "clipmos:montage"
import "clipmos:process"

LIBRARY_FILTERS :: [?]platform.File_Filter {
	{"Audio files", "*.mp3;*.m4a;*.aac;*.wav;*.flac;*.ogg;*.opus"},
	{"All files", "*.*"},
}
// A row's Delete turns into "Delete?" for this long; a second click within it deletes.
LIBRARY_DELETE_ARM_MS :: 3000
LIBRARY_ROW_H :: 28

// What the YouTube row offers besides importing.
Library_Offer :: enum {
	None,
	// yt-dlp is nowhere to be found, so an import cannot run until it is downloaded.
	Download_Ytdlp,
	// An import failed with the yt-dlp Clipmos downloaded, which may be out of date.
	Update_Ytdlp,
}

// The audio library panel: the tracks in the audio cache (`items`, newest first), local import through the
// file dialog, YouTube import and yt-dlp downloads through the jobs thread, and a two-click delete.
Library_View :: struct {
	items:     [dynamic]audiolib.Item,
	scroll:    Scroll,
	url_field: Field,
	offer:     Library_Offer,
	pick:      ^platform.File_Pick,
	// The serve name (owned) whose Delete waits for its confirming click, since armed_ms.
	armed:     string,
	armed_ms:  i64,
}

library_init :: proc(a: ^App) {
	library_refresh(a)
}

library_destroy :: proc(a: ^App) {
	lib := &a.editor.library
	if lib.pick != nil {platform.file_pick_destroy(lib.pick)}
	field_destroy(&lib.url_field)
	delete(lib.armed)
	audiolib.items_destroy(&lib.items)
	lib^ = {}
}

// Reads the audio cache directory again.
library_refresh :: proc(a: ^App) {
	lib := &a.editor.library
	audiolib.items_destroy(&lib.items)
	lib.items = audiolib.list(a.paths.audio_cache_dir)
}

// The tracks in the library, newest first; valid until it is next refreshed.
library_items :: proc(a: ^App) -> []audiolib.Item {
	return a.editor.library.items[:]
}

// Opens the system dialog for a local audio file, unless one is open.
library_pick_file :: proc(a: ^App) {
	lib := &a.editor.library
	if lib.pick != nil {return}
	filters := LIBRARY_FILTERS
	lib.pick = platform.file_pick_start(&a.desktop, a.window, {mode = .Open, filters = filters[:]})
	if lib.pick == nil {notify(a, .Error, "Could not open the file dialog")}
}

// Takes the file dialog's choice and lets an unconfirmed Delete lapse.
library_poll :: proc(a: ^App) {
	lib := &a.editor.library
	if lib.pick != nil {
		paths, finished := platform.file_pick_finished(lib.pick)
		if finished {
			if len(paths) > 0 {library_import_local(a, paths[0])}
			platform.file_pick_destroy(lib.pick)
			lib.pick = nil
		}
	}
	if lib.armed != "" && a.now_ms - lib.armed_ms > LIBRARY_DELETE_ARM_MS {
		delete(lib.armed)
		lib.armed = ""
	}
}

/*
Takes a finished YouTube import or yt-dlp download or update from the jobs. A new track is laid on the
timeline and its URL cleared; a failed import offers to update or download yt-dlp. A finished download
makes the tools resolve again and starts the import it was for.
*/
library_job_done :: proc(a: ^App, done: Jobs_Done) {
	lib := &a.editor.library
	if failure := done.failure.failure; failure != .None {
		notify(a, .Info if failure == .Cancelled else .Error, library_failure_text(done.kind, done.failure))
		if done.kind == .Youtube_Import && failure != .Cancelled {library_youtube_failed(a)}
		if done.kind == .Ytdlp_Update {lib.offer = .None}
		return
	}
	#partial switch done.kind {
	case .Youtube_Import:
		library_refresh(a)
		for item in lib.items {
			if item.serve_name != done.serve_name {continue}
			library_add_clip(a, item, a.editor.out_secs, 0)
			field_set(&lib.url_field, "")
			break
		}
		notify(a, .Success, fmt.tprintf("Saved to Audio Library: %s", done.filename))
	case .Ytdlp_Install:
		process.tool_refresh()
		notify(a, .Success, "yt-dlp is ready")
		if location, _, _ := library_ytdlp(); location != .Missing {
			lib.offer = .None
			library_youtube_start(a)
		}
	case .Ytdlp_Update:
		notify(a, .Success, done.said)
		lib.offer = .None
	}
}

// The notice for a failed YouTube import or yt-dlp download or update. Temp-allocated.
@(private = "file")
library_failure_text :: proc(kind: Job_Kind, err: audiolib.Error) -> string {
	#partial switch kind {
	case .Youtube_Import:
		#partial switch err.failure {
		case .Cancelled:
			return "YouTube import cancelled"
		case .Invalid_Url:
			return "Please enter a valid http(s) YouTube URL"
		case .Not_Run:
			#partial switch err.spawn {
			case .Not_Found:
				return "Failed to run yt-dlp: program not found"
			case .Io:
				return "yt-dlp failed: its output could not be read"
			}
			return "Failed to run yt-dlp: the process could not be started"
		case .No_Audio:
			return "yt-dlp finished, but extracted audio file was not found"
		}
		return fmt.tprintf("yt-dlp failed: %s", err.detail)
	case .Ytdlp_Install:
		#partial switch err.failure {
		case .Cancelled:
			return "yt-dlp download cancelled"
		case .Timed_Out:
			return "yt-dlp download timed out"
		case .Not_Run:
			return "Could not run curl.exe to download yt-dlp"
		case .Program_Failed:
			return fmt.tprintf("Could not download yt-dlp: %s", err.detail)
		case .Not_Listed:
			return "yt-dlp's checksum list has no entry for yt-dlp.exe"
		case .Mismatch:
			return "The downloaded yt-dlp does not match its published SHA-256"
		}
		return fmt.tprintf("Could not install yt-dlp: %s", os.error_string(err.os_error))
	}
	#partial switch err.failure {
	case .Cancelled:
		return "yt-dlp update cancelled"
	case .Timed_Out:
		return "yt-dlp update timed out"
	case .Not_Run:
		return "Could not run yt-dlp to update it"
	}
	return fmt.tprintf("yt-dlp update failed: %s", err.detail)
}

// Whether a YouTube import or yt-dlp download or update is running, which the panel shows in place of the
// YouTube row.
@(private = "file")
library_job_running :: proc(a: ^App) -> bool {
	kind := jobs_status(a).kind
	return kind == .Youtube_Import || kind == .Ytdlp_Install || kind == .Ytdlp_Update
}

// Lays `item` on the timeline at output time `at` and selects the new clip: on the track with id `track`,
// at the free place nearest `at`, or with `track` 0 on the first track with room at `at`, or a new one. It
// plays to the montage's end, or as long as the file when that is shorter.
library_add_clip :: proc(a: ^App, item: audiolib.Item, at: f64, track: u64) {
	file_secs, _ := waveform_file_secs(a, item.path)
	source := montage.Audio_Source{path = item.path, filename = item.filename, serve_name = item.serve_name}
	length := editor_audio_length(a, at, file_secs)
	id: u64
	if track == 0 {
		id = montage.place_audio_clip(&a.montage, source, at, length, file_secs)
	} else {
		id = montage.add_audio_clip(&a.montage, track, source, at, 0, length, file_secs)
	}
	if id != 0 {editor_select(a, id)}
}

// Draws the panel into `r`: the header, the import controls and the track list.
library_draw :: proc(a: ^App, r: Rect) {
	lib := &a.editor.library
	pal := palette(a)
	gap := dp(a, 6)
	area := r

	head := cut_top(&area, dp(a, 20))
	text(a, head, fmt.tprintf("Audio Library (%d)", len(lib.items)), .Caption, pal.muted)
	_ = cut_top(&area, gap)

	row := cut_top(&area, dp(a, LIBRARY_ROW_H))
	if button(a, id_of("library.local"), row, "Local Audio", .Normal, .Plus, enabled = lib.pick == nil,
		   tooltip = "Import an audio file") {
		library_pick_file(a)
	}
	_ = cut_top(&area, gap)

	row = cut_top(&area, dp(a, LIBRARY_ROW_H))
	job_running := library_job_running(a)
	if job_running {
		library_progress_draw(a, row)
	} else {
		label :: "Import YT"
		import_rect := cut_right(&row, button_width(a, label, .Download))
		_ = cut_right(&row, gap)
		_, submitted := text_field(a, id_of("library.url"), row, &lib.url_field, "YouTube URL")
		clicked := button(a, id_of("library.import"), import_rect, label, .Normal, .Download,
			enabled = !jobs_busy(a))
		if (clicked || submitted) && !jobs_busy(a) {library_youtube_start(a)}
	}
	_ = cut_top(&area, gap)
	if lib.offer != .None && !job_running {
		library_offer_draw(a, cut_top(&area, dp(a, LIBRARY_ROW_H)))
		_ = cut_top(&area, gap)
	}

	if len(lib.items) == 0 {
		_ = text_wrap(a, area, "No tracks.", .Small, pal.faint)
		return
	}
	library_list_draw(a, area)
}

// Copies a picked file into the library; a copy is quick enough for the UI thread.
@(private = "file")
library_import_local :: proc(a: ^App, path: string) {
	item, err := audiolib.import_file(a.paths.audio_cache_dir, path)
	if err.failure != .None {
		notify(a, .Error, fmt.tprintf("Could not load audio: %s", os.error_string(err.os_error)))
		return
	}
	defer audiolib.item_destroy(item)
	library_add_clip(a, item, a.editor.out_secs, 0)
	library_refresh(a)
	notify(a, .Success, fmt.tprintf("Added music track: %s", item.filename))
}

// Starts a YouTube import of the URL in the field, or offers to download yt-dlp first when there is none.
@(private = "file")
library_youtube_start :: proc(a: ^App) {
	lib := &a.editor.library
	url := strings.trim_space(field_text(&lib.url_field))
	if url == "" {
		notify(a, .Info, "Paste a YouTube URL first")
		return
	}
	if !audiolib.is_youtube_url(url) {
		notify(a, .Error, "Please enter a valid YouTube video URL")
		return
	}
	location, _, has_bin := library_ytdlp()
	if location == .Missing {
		// Without LOCALAPPDATA there is nowhere to download it to.
		if has_bin {
			lib.offer = .Download_Ytdlp
		} else {
			notify(a, .Error, "YouTube import needs yt-dlp; it is not on PATH")
		}
		return
	}
	lib.offer = .None
	jobs_import_youtube(a, url)
}

/*
After a YouTube import failed (not when it was cancelled), offers to update the yt-dlp Clipmos downloaded,
which YouTube changes may have outdated, or to download one when yt-dlp has gone. A yt-dlp from elsewhere
is left to whoever installed it; the toast already shows the error.
*/
@(private = "file")
library_youtube_failed :: proc(a: ^App) {
	lib := &a.editor.library
	location, _, has_bin := library_ytdlp()
	lib.offer = .None
	switch location {
	case .Managed:
		lib.offer = .Update_Ytdlp
	case .Missing:
		if has_bin {lib.offer = .Download_Ytdlp}
	case .Other:
	}
}

// Where the yt-dlp an import would run is, and the tools folder a download goes to, allocated with
// context.temp_allocator; has_bin is false when there is no such folder.
@(private = "file")
library_ytdlp :: proc() -> (location: audiolib.Ytdlp_Location, bin: string, has_bin: bool) {
	bin, has_bin = process.tool_bin_dir(context.temp_allocator)
	return audiolib.ytdlp_locate(bin), bin, has_bin
}

// The offer under the YouTube row: why, and the button that downloads or updates yt-dlp on the jobs thread.
@(private = "file")
library_offer_draw :: proc(a: ^App, r: Rect) {
	lib := &a.editor.library
	pal := palette(a)
	row := r
	download := lib.offer == .Download_Ytdlp
	label := "Download yt-dlp" if download else "Update yt-dlp"
	glyph: Glyph = .Download if download else .Refresh
	kind: Button_Kind = .Primary if download else .Normal
	button_rect := cut_right(&row, button_width(a, label, glyph, kind))
	_ = cut_right(&row, dp(a, 6))
	note := "YouTube import needs yt-dlp" if download else "yt-dlp may be out of date"
	text(a, row, note, .Small, pal.muted)
	if !button(a, id_of("library.ytdlp"), button_rect, label, kind, glyph, enabled = !jobs_busy(a)) {return}
	bin, has_bin := process.tool_bin_dir(context.temp_allocator)
	if !has_bin {return}
	if download {jobs_install_ytdlp(a, bin)} else {jobs_update_ytdlp(a, bin)}
}

// The running YouTube import or yt-dlp download or update: its progress bar and stage, and Cancel.
@(private = "file")
library_progress_draw :: proc(a: ^App, r: Rect) {
	pal := palette(a)
	job := jobs_status(a)
	row := r
	label :: "Cancel"
	if button(a, id_of("library.cancel"), cut_right(&row, button_width(a, label, .Close)), label, .Normal,
		   .Close) {
		jobs_cancel(a)
	}
	_ = cut_right(&row, dp(a, 6))
	stage := job.stage if job.stage != "" else "Downloading..."
	text(a, cut_top(&row, row.height - dp(a, 8)), stage, .Small, pal.muted)
	bar := Rect{row.x, row.y + dp(a, 2), row.width, dp(a, 4)}
	fill(a, bar, pal.card, ui.pill_radius(bar))
	done := bar
	done.width *= f32(clamp(job.fraction, 0, 1))
	if done.width > 0 {accent_bar(a, done, pal.accent, ui.pill_radius(done))}
}

// The tracks, newest first. A click on a row picks it as music; Delete asks for a second click.
@(private = "file")
library_list_draw :: proc(a: ^App, r: Rect) {
	lib := &a.editor.library
	pal := palette(a)
	row_h := dp(a, LIBRARY_ROW_H)
	radius := ui.RADIUS_CONTROL * a.scale
	use, remove := -1, -1
	scroll_id := id_of("library.scroll")
	y := scroll_begin(a, &lib.scroll, r)
	for item, i in lib.items {
		row := Rect{r.x, y + f32(i) * row_h, r.width, row_h}
		if row.y + row.height <= r.y || row.y >= r.y + r.height {continue}
		// Hits are limited to the visible part of the row, so a row scrolled half out is not clicked from
		// outside the list.
		visible := row
		top := max(visible.y, r.y)
		bottom := min(visible.y + visible.height, r.y + r.height)
		visible.y, visible.height = top, bottom - top

		it := interact(a, id_of(item.serve_name), visible, .Hand)
		// Dragged out of its row, a track heads for the timeline.
		if it.dragging && !rect_contains(visible, it.pos) {editor_library_drag_start(a, i)}
		active := montage.uses_audio_source(a.montage, item.serve_name)
		if active {
			fill(a, row, pal.selection, radius)
		} else if it.hovered {
			fill(a, row, pal.card, radius)
		}
		tooltip_set(a, id_of(item.serve_name), visible, item.filename)

		content := rect_inset(row, dp(a, 6), 0)
		armed := lib.armed == item.serve_name
		if armed {
			confirm :: "Delete?"
			confirm_rect := cut_right(&content, button_width(a, confirm, .None, .Danger))
			confirm_rect = rect_inset(confirm_rect, 0, dp(a, 2))
			if library_row_visible(confirm_rect, r) &&
			   button(a, id_of("library.confirm", i), confirm_rect, confirm, .Danger) {
				remove = i
			}
		} else {
			trash := cut_right(&content, row_h)
			if library_row_visible(trash, r) &&
			   icon_button(a, id_of("library.delete", i), trash, .Trash, "Delete") {
				delete(lib.armed)
				lib.armed = strings.clone(item.serve_name)
				lib.armed_ms = a.now_ms
			}
		}
		_ = cut_right(&content, dp(a, 6))
		size := library_size_label(item.size)
		text(a, cut_right(&content, text_width(a, size, .Tiny)), size, .Tiny, pal.faint, .Right)
		_ = cut_right(&content, dp(a, 6))
		text(a, content, item.filename, .Small, pal.text if active else pal.muted)
		if it.clicked && a.editor.timeline.drag.kind != .Library {use = i}
	}
	scroll_end(a, scroll_id, &lib.scroll, r, f32(len(lib.items)) * row_h)

	if remove >= 0 {
		library_delete(a, remove)
	} else if use >= 0 {
		item := lib.items[use]
		library_add_clip(a, item, a.editor.out_secs, 0)
		notify(a, .Success, fmt.tprintf("Added %s at the playhead", item.filename))
	}
}

// Whether a control lies wholly inside the list, so half-hidden buttons are not clickable.
@(private = "file")
library_row_visible :: proc(control, list: Rect) -> bool {
	return control.y >= list.y && control.y + control.height <= list.y + list.height
}

@(private = "file")
library_delete :: proc(a: ^App, index: int) {
	lib := &a.editor.library
	item := lib.items[index]
	err := audiolib.delete_item(a.paths.audio_cache_dir, item.serve_name)
	delete(lib.armed)
	lib.armed = ""
	#partial switch err.failure {
	case .Invalid_Name:
		notify(a, .Error, "Invalid filename")
		return
	case .File:
		notify(a, .Error, fmt.tprintf("Failed to delete audio file: %s", os.error_string(err.os_error)))
		return
	}
	notify(a, .Success, fmt.tprintf("Removed from library: %s", item.filename))
	montage.remove_audio_source(&a.montage, item.serve_name)
	library_refresh(a)
}

@(private = "file")
library_size_label :: proc(size: i64) -> string {
	if size >= 1024 * 1024 {return fmt.tprintf("%.1f MB", f64(size) / (1024 * 1024))}
	return fmt.tprintf("%d KB", max(size / 1024, 1))
}
