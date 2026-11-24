// The Clipmos icon as the app draws it: assets/clipmos.ico holds one PNG per size, rendered by
// tools/make_icon.ps1, and the topbar shows the one that fits its pixel size.
package appicon

import "base:runtime"
import "core:encoding/endian"
import "core:image/png"

// One image of an icon file: its side in pixels and its PNG bytes, a slice of the file.
Entry :: struct {
	side: int,
	png:  []u8,
}

/*
The entry of the icon file `ico` to draw `side` pixels square: the smallest at least that big, so it is
never scaled up, or the largest when none is. False when `ico` is not an icon file of square PNG images.
*/
@(require_results)
pick :: proc(ico: []u8, side: int) -> (entry: Entry, ok: bool) {
	if len(ico) < 6 {return {}, false}
	reserved, _ := endian.get_u16(ico[0:], .Little)
	kind, _ := endian.get_u16(ico[2:], .Little)
	count, _ := endian.get_u16(ico[4:], .Little)
	if reserved != 0 || kind != 1 || len(ico) < 6 + 16 * int(count) {return {}, false}
	for i in 0 ..< int(count) {
		record := ico[6 + 16 * i:]
		// A width or height byte of 0 means 256.
		width, height := int(record[0]), int(record[1])
		if width == 0 {width = 256}
		if height == 0 {height = 256}
		size, _ := endian.get_u32(record[8:], .Little)
		offset, _ := endian.get_u32(record[12:], .Little)
		if width != height || int(offset) + int(size) > len(ico) {return {}, false}
		candidate := Entry{width, ico[offset:][:size]}
		fits, best_fits := width >= side, entry.side >= side
		better := !ok || (fits && (!best_fits || width < entry.side)) || (!fits && !best_fits && width > entry.side)
		if better {entry, ok = candidate, true}
	}
	return
}

/*
The entry's pixels as premultiplied RGBA, rows top first, as render.image_upload takes them; allocated with
`allocator`. False when its PNG does not decode to an 8-bit RGBA image of its side.
*/
@(require_results)
decode :: proc(entry: Entry, allocator: runtime.Allocator) -> (pixels: []u8, ok: bool) {
	// png.destroy frees part of the image with the context allocator, so it loads with that too.
	img, err := png.load_from_bytes(entry.png, {.alpha_add_if_missing})
	defer png.destroy(img)
	if err != nil || img == nil {return nil, false}
	if img.depth != 8 || img.channels != 4 || img.width != entry.side || img.height != entry.side {
		return nil, false
	}
	source := img.pixels.buf[:]
	pixels = make([]u8, len(source), allocator)
	for i := 0; i < len(source); i += 4 {
		alpha := u32(source[i + 3])
		for c in 0 ..< 3 {pixels[i + c] = u8((u32(source[i + c]) * alpha + 127) / 255)}
		pixels[i + 3] = u8(alpha)
	}
	return pixels, true
}
