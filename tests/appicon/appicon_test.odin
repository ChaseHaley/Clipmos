package appicon_test

import "core:testing"
import "clipmos:appicon"

@(private = "file")
ICO :: #load("../../assets/clipmos.ico")

@(test)
pick_takes_the_smallest_size_that_covers_the_side :: proc(t: ^testing.T) {
	// The sizes make_icon.ps1 renders: 16, 20, 24, 32, 40, 48, 64 and 256.
	cases := [?][2]int{{1, 16}, {16, 16}, {17, 20}, {24, 24}, {28, 32}, {48, 48}, {65, 256}, {256, 256}, {300, 256}}
	for c in cases {
		entry, ok := appicon.pick(ICO, c[0])
		testing.expectf(t, ok, "no entry for %d px", c[0])
		testing.expectf(t, entry.side == c[1], "%d px picked %d, want %d", c[0], entry.side, c[1])
	}
	ico := ICO
	_, ok := appicon.pick(ico[:20], 16)
	testing.expect(t, !ok, "a cut-off icon directory was accepted")
	_, ok = appicon.pick(transmute([]u8)string("not an icon file"), 16)
	testing.expect(t, !ok, "a file that is not an icon was accepted")
}

@(test)
decode_gives_premultiplied_rgba_of_the_entry :: proc(t: ^testing.T) {
	for side in ([?]int{16, 32, 256}) {
		entry, ok := appicon.pick(ICO, side)
		if !testing.expect(t, ok) {return}
		pixels, decoded := appicon.decode(entry, context.allocator)
		defer delete(pixels)
		if !testing.expectf(t, decoded, "the %d px entry did not decode", side) {continue}
		if !testing.expect_value(t, len(pixels), side * side * 4) {continue}
		// The tile's rounded corner is transparent and its middle opaque.
		testing.expectf(t, pixels[3] == 0, "%d px: the corner is not transparent", side)
		middle := ((side / 2) * side + side / 2) * 4
		testing.expectf(t, pixels[middle + 3] == 255, "%d px: the middle is not opaque", side)
		premultiplied := true
		for i := 0; i < len(pixels); i += 4 {
			alpha := pixels[i + 3]
			if pixels[i] > alpha || pixels[i + 1] > alpha || pixels[i + 2] > alpha {premultiplied = false}
		}
		testing.expectf(t, premultiplied, "%d px: a colour exceeds its alpha", side)
	}
}
