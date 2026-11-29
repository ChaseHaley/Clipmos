package steam

import "base:runtime"
import "core:slice"
import "core:strconv"
import "core:strings"

// One Steam library from libraryfolders.vdf: its folder and the ids of the apps installed in it.
Library :: struct {
	path: string,
	apps: [dynamic]u32,
}

// Whether the app `id` is installed in `library`.
has_app :: proc(library: Library, id: u32) -> bool {
	return slice.contains(library.apps[:], id)
}

// Parses the text of a Steam `libraryfolders.vdf` (Valve KeyValues) into its libraries, in file order.
// Each child block of the root contributes its unescaped "path" and the numeric keys of its "apps" block;
// children without a path are skipped. Returns ok = false (and nothing) on malformed text. The list, its
// paths and app lists are allocated with `allocator`.
@(require_results)
parse_library_folders :: proc(
	text: string,
	allocator := context.allocator,
) -> (
	libraries: [dynamic]Library,
	ok: bool,
) {
	libraries = make([dynamic]Library, allocator)
	p := Vdf_Parser{text = text}
	if !parse_library_root(&p, &libraries, allocator) {
		libraries_destroy(&libraries)
		return nil, false
	}
	return libraries, true
}

@(private = "file")
libraries_destroy :: proc(libraries: ^[dynamic]Library) {
	for &library in libraries {
		delete(library.path, libraries.allocator)
		delete(library.apps)
	}
	delete(libraries^)
	libraries^ = nil
}

@(private)
Vdf_Token_Kind :: enum {
	End,
	Text,
	Open,
	Close,
	Bad,
}

// A token; for Text, `text` is the raw quoted contents (escapes not yet resolved) or a bare word.
@(private)
Vdf_Token :: struct {
	kind: Vdf_Token_Kind,
	text: string,
}

@(private)
Vdf_Parser :: struct {
	text: string,
	pos:  int,
}

@(private)
vdf_next :: proc(p: ^Vdf_Parser) -> Vdf_Token {
	for p.pos < len(p.text) {
		c := p.text[p.pos]
		switch {
		case c == ' ' || c == '\t' || c == '\r' || c == '\n':
			p.pos += 1
		case c == '/' && p.pos + 1 < len(p.text) && p.text[p.pos + 1] == '/':
			for p.pos < len(p.text) && p.text[p.pos] != '\n' {p.pos += 1}
		case c == '{':
			p.pos += 1
			return {.Open, ""}
		case c == '}':
			p.pos += 1
			return {.Close, ""}
		case c == '"':
			start := p.pos + 1
			i := start
			for i < len(p.text) && p.text[i] != '"' {
				i += p.text[i] == '\\' ? 2 : 1
			}
			if i >= len(p.text) {return {.Bad, ""}}
			p.pos = i + 1
			return {.Text, p.text[start:i]}
		case:
			start := p.pos
			for p.pos < len(p.text) && !strings.contains_rune(" \t\r\n{}\"", rune(p.text[p.pos])) {
				p.pos += 1
			}
			return {.Text, p.text[start:p.pos]}
		}
	}
	return {.End, ""}
}

// Skips the rest of a block whose `{` was already read.
@(private)
vdf_skip_block :: proc(p: ^Vdf_Parser) -> bool {
	depth := 1
	for depth > 0 {
		switch vdf_next(p).kind {
		case .Open:
			depth += 1
		case .Close:
			depth -= 1
		case .End, .Bad:
			return false
		case .Text:
		}
	}
	return true
}

@(private)
parse_library_root :: proc(
	p: ^Vdf_Parser,
	libraries: ^[dynamic]Library,
	allocator: runtime.Allocator,
) -> bool {
	if vdf_next(p).kind != .Text || vdf_next(p).kind != .Open {return false}
	for {
		key := vdf_next(p)
		switch key.kind {
		case .Close:
			return true
		case .Text:
		case .End, .Open, .Bad:
			return false
		}
		value := vdf_next(p)
		switch value.kind {
		case .Text:
		// A plain value at this level (e.g. "contentstatsid") is not a library.
		case .Open:
			library := Library {
				apps = make([dynamic]u32, allocator),
			}
			raw_path, has_path, ok := parse_library_block(p, &library)
			if !ok || !has_path {delete(library.apps)}
			if !ok {return false}
			if has_path {
				library.path = vdf_unescape(raw_path, allocator)
				append(libraries, library)
			}
		case .End, .Close, .Bad:
			return false
		}
	}
}

// Reads one library block (its `{` already read), noting the apps it lists.
@(private)
parse_library_block :: proc(p: ^Vdf_Parser, library: ^Library) -> (raw_path: string, has_path, ok: bool) {
	for {
		key := vdf_next(p)
		switch key.kind {
		case .Close:
			return raw_path, has_path, true
		case .Text:
		case .End, .Open, .Bad:
			return
		}
		value := vdf_next(p)
		switch value.kind {
		case .Text:
			if strings.equal_fold(key.text, "path") {
				raw_path, has_path = value.text, true
			}
		case .Open:
			if strings.equal_fold(key.text, "apps") {
				parse_apps_block(p, &library.apps) or_return
			} else if !vdf_skip_block(p) {
				return
			}
		case .End, .Close, .Bad:
			return
		}
	}
}

@(private)
parse_apps_block :: proc(p: ^Vdf_Parser, apps: ^[dynamic]u32) -> (ok: bool) {
	for {
		key := vdf_next(p)
		switch key.kind {
		case .Close:
			return true
		case .Text:
		case .End, .Open, .Bad:
			return
		}
		if id, is_id := strconv.parse_u64_of_base(key.text, 10); is_id && id <= u64(max(u32)) {
			append(apps, u32(id))
		}
		value := vdf_next(p)
		switch value.kind {
		case .Text:
		case .Open:
			if !vdf_skip_block(p) {return}
		case .End, .Close, .Bad:
			return
		}
	}
}

// Resolves the KeyValues escapes \\ \" \n \t; any other backslash pair is kept as written.
@(private)
vdf_unescape :: proc(raw: string, allocator: runtime.Allocator) -> string {
	b := strings.builder_make(0, len(raw), allocator)
	for i := 0; i < len(raw); i += 1 {
		c := raw[i]
		if c != '\\' || i + 1 >= len(raw) {
			strings.write_byte(&b, c)
			continue
		}
		i += 1
		switch raw[i] {
		case '\\':
			strings.write_byte(&b, '\\')
		case '"':
			strings.write_byte(&b, '"')
		case 'n':
			strings.write_byte(&b, '\n')
		case 't':
			strings.write_byte(&b, '\t')
		case:
			strings.write_byte(&b, '\\')
			strings.write_byte(&b, raw[i])
		}
	}
	return strings.to_string(b)
}
