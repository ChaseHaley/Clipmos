package buffer

import "core:os"
import "core:slice"
import "core:strings"

// A saved clip or montage in the clips folder. created_ms is the file's modified time, which is when the
// export finished writing it.
Clip :: struct {
	filename, path:   string,
	created_ms, size: i64,
}

/*
Lists the video files directly in `clips_dir` (creating it when missing), newest first, ties by name.
There is no size filter. created_ms is the modified time, else the creation time, else 0. The array
and its strings are allocated with `allocator`, which also serves the scratch freed before it returns;
free them with clips_destroy.
*/
list_clips :: proc(clips_dir: string, allocator := context.allocator) -> [dynamic]Clip {
	clips := make([dynamic]Clip, allocator)
	_ = os.make_directory_all(clips_dir)
	infos, err := os.read_all_directory_by_path(clips_dir, allocator)
	defer os.file_info_slice_delete(infos, allocator)
	if err != nil {return clips}
	for info in infos {
		if !is_listed_file(info) {continue}
		path, join_err := os.join_path([]string{clips_dir, info.name}, allocator)
		if join_err != nil {continue}
		created_ms := time_ms(info.modification_time)
		if created_ms == 0 {created_ms = time_ms(info.creation_time)}
		append(
			&clips,
			Clip {
				filename = strings.clone(info.name, allocator),
				path = path,
				created_ms = created_ms,
				size = info.size,
			},
		)
	}
	slice.sort_by(clips[:], proc(a, b: Clip) -> bool {
		if a.created_ms != b.created_ms {return a.created_ms > b.created_ms}
		return a.filename < b.filename
	})
	return clips
}

// Frees the clips and their strings and leaves the array empty.
clips_destroy :: proc(clips: ^[dynamic]Clip) {
	allocator := clips.allocator
	for clip in clips^ {
		delete(clip.filename, allocator)
		delete(clip.path, allocator)
	}
	delete(clips^)
	clips^ = nil
}
