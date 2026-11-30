package appicon_test

import "core:testing"
import "clipmos:appicon"

@(private = "file")
ICO :: #load("../../assets/clipmos.ico")

@(private = "file")
put_le :: proc(dst: []u8, value: int) {
	for &b, i in dst {b = u8(value >> uint(8 * i))}
}

// An icon file whose directory lists `sides` (width by `heights`, when given) in that order, each entry one
// byte of data; temp-allocated.
@(private = "file")
icon_file :: proc(sides: []int, heights: []int = nil) -> []u8 {
	n := len(sides)
	ico := make([]u8, 6 + 16 * n + n, context.temp_allocator)
	put_le(ico[2:4], 1)
	put_le(ico[4:6], n)
	for side, i in sides {
		record := ico[6 + 16 * i:][:16]
		// The directory stores 256 as 0.
		record[0] = u8(side % 256)
		record[1] = u8((heights[i] if heights != nil else side) % 256)
		put_le(record[8:12], 1)
		put_le(record[12:16], 6 + 16 * n + i)
	}
	return ico
}

@(test)
pick_takes_the_smallest_size_that_covers_the_side :: proc(t: ^testing.T) {
	ico := icon_file({32, 256, 16, 24})
	cases := [?][2]int{{1, 16}, {16, 16}, {17, 24}, {24, 24}, {25, 32}, {33, 256}, {256, 256}, {300, 256}}
	for c in cases {
		entry, ok := appicon.pick(ico, c[0])
		testing.expectf(t, ok, "no entry for %d px", c[0])
		testing.expectf(t, entry.side == c[1], "%d px picked %d, want %d", c[0], entry.side, c[1])
	}
	// Without a large enough entry the largest is drawn.
	entry, ok := appicon.pick(icon_file({16, 24}), 64)
	testing.expect(t, ok && entry.side == 24, "the largest entry was not picked")

	_, ok = appicon.pick(ico[:20], 16)
	testing.expect(t, !ok, "a cut-off icon directory was accepted")
	_, ok = appicon.pick(icon_file({16, 32}, {16, 16}), 16)
	testing.expect(t, !ok, "an icon of a non-square image was accepted")
	_, ok = appicon.pick(transmute([]u8)string("not an icon file"), 16)
	testing.expect(t, !ok, "a file that is not an icon was accepted")
}

// Whatever sizes tools/make_icon.ps1 rendered, the shipped icon gives a tile at every side the app draws.
@(test)
the_shipped_icon_decodes_to_premultiplied_rgba :: proc(t: ^testing.T) {
	for side in ([?]int{16, 32, 256}) {
		entry, ok := appicon.pick(ICO, side)
		if !testing.expectf(t, ok, "assets/clipmos.ico has no entry for %d px", side) {return}
		pixels, decoded := appicon.decode(entry, context.allocator)
		defer delete(pixels)
		if !testing.expectf(t, decoded, "the %d px entry did not decode", entry.side) {continue}
		if !testing.expect_value(t, len(pixels), entry.side * entry.side * 4) {continue}
		// The tile's rounded corner is transparent and its middle opaque.
		testing.expectf(t, pixels[3] == 0, "%d px: the corner is not transparent", entry.side)
		middle := ((entry.side / 2) * entry.side + entry.side / 2) * 4
		testing.expectf(t, pixels[middle + 3] == 255, "%d px: the middle is not opaque", entry.side)
		premultiplied := true
		for i := 0; i < len(pixels); i += 4 {
			alpha := pixels[i + 3]
			if pixels[i] > alpha || pixels[i + 1] > alpha || pixels[i + 2] > alpha {premultiplied = false}
		}
		testing.expectf(t, premultiplied, "%d px: a colour exceeds its alpha", entry.side)
	}
}
