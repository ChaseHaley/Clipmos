package main

import "core:math"
import "cosmos:render"
import "cosmos:ui"

// Every pictogram the views draw. Those Cosmos has a concept for come from ui.Icon; the rest are drawn here
// on the same 16-unit grid with the same 1.25 DIP round-capped stroke, so both sets read as one family.
Glyph :: enum {
	None,
	Play,
	Pause,
	Record,
	Stop,
	Film,
	Gamepad,
	Plug,
	Unplug,
	Wrench,
	Gear,
	Trash,
	Refresh,
	Scissors,
	Bookmark,
	Plus,
	Minus,
	Close,
	Check,
	Up,
	Down,
	Left,
	Right,
	Folder,
	Music,
	Volume,
	Mute,
	Split,
	Copy,
	Link,
	Download,
	Crown,
	Flame,
	Bolt,
	Swords,
	Eye_Off,
	Heart_Pulse,
	Fog,
	Star,
	Sparkles,
	Crosshair,
	Target,
	Skull,
	Bomb,
	Shield_Check,
	Flag,
	Check_Circle,
	Circle,
	Zoom_In,
	Zoom_Out,
	Step_Back,
	Step_Forward,
	Rewind,
	Fast_Forward,
	Fullscreen,
	Exit_Fullscreen,
	Pin,
	Filter,
	Gauge,
	Gem,
}

// The glyphs Cosmos already draws, by its own icon.
@(private = "file", rodata)
GLYPH_ICONS := [Glyph]ui.Icon {
	.None         = .None,
	.Play         = .None,
	.Pause        = .None,
	.Record       = .None,
	.Stop         = .None,
	.Film         = .None,
	.Gamepad      = .None,
	.Plug         = .None,
	.Unplug       = .None,
	.Wrench       = .None,
	.Gear         = .Settings,
	.Trash        = .Trash,
	.Refresh      = .None,
	.Scissors     = .None,
	.Bookmark     = .None,
	.Plus         = .Add,
	.Minus        = .None,
	.Close        = .Close,
	.Check        = .Check,
	.Up           = .Arrow_Up,
	.Down         = .Arrow_Down,
	.Left         = .Chevron_Left,
	.Right        = .Chevron_Right,
	.Folder       = .Folder,
	.Music        = .None,
	.Volume       = .None,
	.Mute         = .None,
	.Split        = .None,
	.Copy         = .Copy,
	.Link         = .Link,
	.Download     = .None,
	.Crown        = .None,
	.Flame        = .None,
	.Bolt         = .Bolt,
	.Swords       = .None,
	.Eye_Off      = .Eye_Off,
	.Heart_Pulse  = .None,
	.Fog          = .None,
	.Star         = .None,
	.Sparkles     = .None,
	.Crosshair    = .None,
	.Target       = .None,
	.Skull        = .None,
	.Bomb         = .None,
	.Shield_Check = .None,
	.Flag         = .None,
	.Check_Circle = .None,
	.Circle       = .Circle,
	.Zoom_In      = .None,
	.Zoom_Out     = .None,
	.Step_Back    = .None,
	.Step_Forward = .None,
	.Rewind       = .None,
	.Fast_Forward = .None,
	.Fullscreen   = .None,
	.Exit_Fullscreen = .None,
	.Pin          = .None,
	.Filter       = .Filter,
	.Gauge        = .None,
	.Gem          = .None,
}

// Draws `g` centred in `r` in `color`: at the icon-button size where `r` has room, smaller in tight spots.
glyph_draw :: proc(a: ^App, g: Glyph, r: Rect, color: [4]f32) {
	if g == .None || r.width <= 0 || r.height <= 0 {return}
	size := clamp(min(r.width, r.height) / a.scale, 10, ui.ICON_BUTTON)
	if icon := GLYPH_ICONS[g]; icon != .None {
		ui.icon_draw(&a.list, icon, r, color, size, a.scale)
		return
	}
	extent := size * a.scale
	p := Glyph_Pen {
		list   = &a.list,
		origin = {math.round(r.x + (r.width - extent) / 2), math.round(r.y + (r.height - extent) / 2)},
		unit   = extent / 16,
		width  = ui.ICON_STROKE * a.scale,
		ink    = color,
	}
	glyph_paint(p, g)
}

// Where a glyph draws and with what: one unit is a sixteenth of the glyph's square.
@(private = "file")
Glyph_Pen :: struct {
	list:   ^render.Draw_List,
	origin: [2]f32,
	unit:   f32,
	width:  f32,
	ink:    [4]f32,
}

@(private = "file")
pen_at :: proc(p: Glyph_Pen, x, y: f32) -> [2]f32 {
	return {p.origin.x + x * p.unit, p.origin.y + y * p.unit}
}

// Strokes the open polyline through `points`.
@(private = "file")
pen_path :: proc(p: Glyph_Pen, points: ..[2]f32) {
	for i in 1 ..< len(points) {
		from, to := points[i - 1], points[i]
		_ = render.push_segment(p.list, pen_at(p, from.x, from.y), pen_at(p, to.x, to.y), p.width, p.ink)
	}
}

// Strokes an arc of radius `radius` units about (cx, cy), clockwise on screen from `start` by `sweep`.
@(private = "file")
pen_arc :: proc(p: Glyph_Pen, cx, cy, radius, start, sweep: f32) {
	_ = render.push_arc(p.list, pen_at(p, cx, cy), radius * p.unit, start, sweep, p.width, p.ink)
}

@(private = "file")
pen_ring :: proc(p: Glyph_Pen, cx, cy, radius: f32) {
	pen_arc(p, cx, cy, radius, 0, math.TAU)
}

// A filled disc, for dots and solid marks.
@(private = "file")
pen_disc :: proc(p: Glyph_Pen, cx, cy, radius: f32) {
	centre := pen_at(p, cx, cy)
	extent := radius * p.unit
	rect := Rect{centre.x - extent, centre.y - extent, 2 * extent, 2 * extent}
	_ = render.push_rect(p.list, {rect = rect, color = p.ink, radius = ui.pill_radius(rect)})
}

// A filled box with softened corners.
@(private = "file")
pen_block :: proc(p: Glyph_Pen, x, y, w, h: f32) {
	at := pen_at(p, x, y)
	rect := Rect{at.x, at.y, w * p.unit, h * p.unit}
	_ = render.push_rect(p.list, {rect = rect, color = p.ink, radius = ui.RADIUS_CONTROL * p.unit / 3})
}

// The outline of a box with softened corners.
@(private = "file")
pen_box :: proc(p: Glyph_Pen, x, y, w, h: f32) {
	at := pen_at(p, x, y)
	half := p.width / 2
	rect := Rect{at.x - half, at.y - half, w * p.unit + p.width, h * p.unit + p.width}
	instance := render.Rect_Instance {
		rect   = rect,
		color  = p.ink,
		radius = ui.RADIUS_CONTROL * p.unit / 2,
		stroke = p.width,
	}
	_ = render.push_rect(p.list, instance)
}

// A solid triangle, filled with a fan of strokes from its apex across the opposite side.
@(private = "file")
pen_triangle :: proc(p: Glyph_Pen, apex, b, c: [2]f32) {
	STEPS :: 8
	for i in 0 ..= STEPS {
		t := f32(i) / STEPS
		pen_path(p, apex, b + (c - b) * t)
	}
	pen_path(p, apex, b, c, apex)
}

// A star of `points` tips about (cx, cy), as a closed outline.
@(private = "file")
pen_star :: proc(p: Glyph_Pen, cx, cy, outer, inner: f32, points: int) {
	corners: [24][2]f32
	count := min(2 * points, len(corners) - 1)
	for i in 0 ..< count {
		angle := -math.PI / 2 + f32(i) * math.PI / f32(points)
		radius := i % 2 == 0 ? outer : inner
		corners[i] = {cx + radius * math.cos(angle), cy + radius * math.sin(angle)}
	}
	corners[count] = corners[0]
	pen_path(p, ..corners[:count + 1])
}

// The speaker shared by Volume and Mute.
@(private = "file")
pen_speaker :: proc(p: Glyph_Pen) {
	pen_path(p, {2, 6}, {5, 6}, {8.5, 2.5}, {8.5, 13.5}, {5, 10}, {2, 10}, {2, 6})
}

// The plug shared by Plug and Unplug.
@(private = "file")
pen_plug :: proc(p: Glyph_Pen) {
	pen_path(p, {6, 1.5}, {6, 4.5})
	pen_path(p, {10, 1.5}, {10, 4.5})
	pen_path(p, {4, 4.5}, {12, 4.5}, {12, 7.5}, {10, 10}, {6, 10}, {4, 7.5}, {4, 4.5})
	pen_path(p, {8, 10}, {8, 14.5})
}

// The magnifier shared by Zoom_In and Zoom_Out.
@(private = "file")
pen_magnifier :: proc(p: Glyph_Pen) {
	pen_ring(p, 7, 7, 4.75)
	pen_path(p, {10.5, 10.5}, {14, 14})
	pen_path(p, {5, 7}, {9, 7})
}

@(private = "file")
glyph_paint :: proc(p: Glyph_Pen, g: Glyph) {
	#partial switch g {
	case .Play:
		pen_triangle(p, {13, 8}, {4.5, 3}, {4.5, 13})
	case .Pause:
		pen_block(p, 4, 3, 3, 10)
		pen_block(p, 9, 3, 3, 10)
	case .Record:
		pen_disc(p, 8, 8, 5)
	case .Stop:
		pen_block(p, 3.5, 3.5, 9, 9)
	case .Film:
		pen_box(p, 2, 3, 12, 10)
		pen_path(p, {5, 3}, {5, 13})
		pen_path(p, {11, 3}, {11, 13})
		pen_path(p, {2, 6.5}, {5, 6.5})
		pen_path(p, {2, 9.5}, {5, 9.5})
		pen_path(p, {11, 6.5}, {14, 6.5})
		pen_path(p, {11, 9.5}, {14, 9.5})
	case .Gamepad:
		pen_box(p, 1.5, 4.5, 13, 7.5)
		pen_path(p, {3.75, 8.25}, {6.75, 8.25})
		pen_path(p, {5.25, 6.75}, {5.25, 9.75})
		pen_disc(p, 10.5, 7.25, 0.9)
		pen_disc(p, 12, 9.25, 0.9)
	case .Plug:
		pen_plug(p)
	case .Unplug:
		pen_plug(p)
		pen_path(p, {2, 2}, {14, 14})
	case .Wrench:
		pen_path(p, {2.5, 13.5}, {8.5, 7.5})
		pen_arc(p, 10.5, 5.5, 3, 2.4, 4.7)
	case .Refresh:
		pen_arc(p, 8, 8, 5.5, -0.4, 5.1)
		pen_path(p, {6, 1}, {8.4, 2.5}, {6.4, 4.6})
	case .Scissors:
		pen_ring(p, 4.5, 11.5, 2)
		pen_ring(p, 11.5, 11.5, 2)
		pen_path(p, {5.8, 10}, {12, 2.5})
		pen_path(p, {10.2, 10}, {4, 2.5})
	case .Bookmark:
		pen_path(p, {4, 2}, {12, 2}, {12, 14}, {8, 11}, {4, 14}, {4, 2})
	case .Minus:
		pen_path(p, {3, 8}, {13, 8})
	case .Music:
		pen_path(p, {10.5, 11.5}, {10.5, 2.5}, {14, 4})
		pen_ring(p, 8, 11.5, 2.5)
	case .Volume:
		pen_speaker(p)
		pen_arc(p, 9, 8, 3, -0.8, 1.6)
		pen_arc(p, 9, 8, 5.5, -0.8, 1.6)
	case .Mute:
		pen_speaker(p)
		pen_path(p, {11, 6}, {15, 10})
		pen_path(p, {15, 6}, {11, 10})
	case .Split:
		pen_path(p, {8, 1.5}, {8, 14.5})
		pen_path(p, {2, 8}, {6, 8})
		pen_path(p, {4.5, 6.5}, {6, 8}, {4.5, 9.5})
		pen_path(p, {14, 8}, {10, 8})
		pen_path(p, {11.5, 6.5}, {10, 8}, {11.5, 9.5})
	case .Download:
		pen_path(p, {8, 2}, {8, 10})
		pen_path(p, {4.5, 6.5}, {8, 10}, {11.5, 6.5})
		pen_path(p, {2.5, 11}, {2.5, 13.5}, {13.5, 13.5}, {13.5, 11})
	case .Crown:
		pen_path(p, {2, 12}, {2, 5}, {5.5, 8.5}, {8, 3.5}, {10.5, 8.5}, {14, 5}, {14, 12}, {2, 12})
	case .Flame:
		pen_arc(p, 8, 10, 4.5, 0, math.PI)
		pen_path(p, {3.5, 10}, {5, 6}, {6.5, 7.5}, {8, 1.5}, {11, 5.5}, {12.5, 10})
	case .Swords:
		pen_path(p, {3, 3}, {13, 13})
		pen_path(p, {13, 3}, {3, 13})
		pen_path(p, {9.5, 12.5}, {12.5, 9.5})
		pen_path(p, {3.5, 9.5}, {6.5, 12.5})
	case .Heart_Pulse:
		pen_arc(p, 5.25, 6, 3, math.PI, math.PI)
		pen_arc(p, 10.75, 6, 3, math.PI, math.PI)
		pen_path(p, {2.25, 6}, {8, 13.5}, {13.75, 6})
		pen_path(p, {4, 9}, {6, 9}, {7, 7.5}, {9, 10.5}, {10, 9}, {12, 9})
	case .Fog:
		pen_arc(p, 8, 5.5, 3.5, math.PI, math.PI)
		pen_path(p, {3, 5.5}, {13, 5.5})
		pen_path(p, {2, 9}, {14, 9})
		pen_path(p, {4, 12.5}, {12, 12.5})
	case .Star:
		pen_star(p, 8, 8.5, 6.5, 2.75, 5)
	case .Sparkles:
		pen_path(p, {7, 2}, {8.2, 6.8}, {13, 8}, {8.2, 9.2}, {7, 14}, {5.8, 9.2}, {1, 8}, {5.8, 6.8}, {7, 2})
		pen_disc(p, 13, 3, 1)
	case .Crosshair:
		pen_ring(p, 8, 8, 5)
		pen_path(p, {8, 1}, {8, 4.5})
		pen_path(p, {8, 11.5}, {8, 15})
		pen_path(p, {1, 8}, {4.5, 8})
		pen_path(p, {11.5, 8}, {15, 8})
	case .Target:
		pen_ring(p, 8, 8, 6)
		pen_ring(p, 8, 8, 3.25)
		pen_disc(p, 8, 8, 1)
	case .Skull:
		pen_arc(p, 8, 7, 5.25, 2.2, 5.02)
		pen_path(p, {4.9, 11.2}, {5, 14}, {11, 14}, {11.1, 11.2})
		pen_disc(p, 6, 7.5, 1.2)
		pen_disc(p, 10, 7.5, 1.2)
	case .Bomb:
		pen_ring(p, 7, 10, 4.5)
		pen_path(p, {10.2, 6.8}, {12, 5})
		pen_disc(p, 13.2, 3.8, 1)
	case .Shield_Check:
		pen_path(p, {8, 1.5}, {13.5, 3.5}, {13, 9}, {8, 14.5}, {3, 9}, {2.5, 3.5}, {8, 1.5})
		pen_path(p, {5.5, 8}, {7.5, 10}, {10.5, 6})
	case .Flag:
		pen_path(p, {3.5, 1.5}, {3.5, 14.5})
		pen_path(p, {3.5, 2.5}, {13, 2.5}, {10.5, 5.5}, {13, 8.5}, {3.5, 8.5})
	case .Check_Circle:
		pen_ring(p, 8, 8, 6.5)
		pen_path(p, {5, 8}, {7.2, 10.2}, {11, 6})
	case .Zoom_In:
		pen_magnifier(p)
		pen_path(p, {7, 5}, {7, 9})
	case .Zoom_Out:
		pen_magnifier(p)
	case .Step_Back:
		// A bar at the start and a solid triangle pointing back at it, as video players mark a frame step.
		pen_path(p, {3.5, 3.5}, {3.5, 12.5})
		pen_triangle(p, {5.5, 8}, {12.5, 3.5}, {12.5, 12.5})
	case .Step_Forward:
		pen_path(p, {12.5, 3.5}, {12.5, 12.5})
		pen_triangle(p, {10.5, 8}, {3.5, 3.5}, {3.5, 12.5})
	case .Rewind:
		// Two solid triangles pointing back, as video players mark a skip.
		pen_triangle(p, {1.5, 8}, {7.5, 3.5}, {7.5, 12.5})
		pen_triangle(p, {8.5, 8}, {14.5, 3.5}, {14.5, 12.5})
	case .Fast_Forward:
		pen_triangle(p, {14.5, 8}, {8.5, 3.5}, {8.5, 12.5})
		pen_triangle(p, {7.5, 8}, {1.5, 3.5}, {1.5, 12.5})
	case .Fullscreen:
		// Four corners pointing out.
		pen_path(p, {2, 6}, {2, 2}, {6, 2})
		pen_path(p, {10, 2}, {14, 2}, {14, 6})
		pen_path(p, {14, 10}, {14, 14}, {10, 14})
		pen_path(p, {6, 14}, {2, 14}, {2, 10})
	case .Exit_Fullscreen:
		// Four corners pointing in.
		pen_path(p, {2, 6}, {6, 6}, {6, 2})
		pen_path(p, {10, 2}, {10, 6}, {14, 6})
		pen_path(p, {14, 10}, {10, 10}, {10, 14})
		pen_path(p, {6, 14}, {6, 10}, {2, 10})
	case .Pin:
		// A push pin: its head, the body flaring to its base and the needle below.
		pen_path(p, {4.5, 2}, {11.5, 2})
		pen_path(p, {6, 2}, {6, 6.5}, {3.5, 9.5}, {12.5, 9.5}, {10, 6.5}, {10, 2})
		pen_path(p, {8, 9.5}, {8, 14.5})
	case .Gauge:
		// A speedometer: the upper arc of its dial and the needle swung towards fast.
		pen_arc(p, 8, 10.5, 6.5, math.PI, math.PI)
		pen_path(p, {8, 10.5}, {11.5, 6})
		pen_disc(p, 8, 10.5, 1.25)
	case .Gem:
		// A cut gem: its outline, the girdle across it and the facets down to its point.
		pen_path(p, {4.5, 2.5}, {11.5, 2.5}, {14.5, 6}, {8, 14}, {1.5, 6}, {4.5, 2.5})
		pen_path(p, {1.5, 6}, {14.5, 6})
		pen_path(p, {6, 2.5}, {5.5, 6}, {8, 14}, {10.5, 6}, {10, 2.5})
	}
}
