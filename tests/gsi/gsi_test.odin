package gsi_test

import "core:encoding/json"
import "core:fmt"
import "core:net"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import "cosmos:host"
import "clipmos:events"
import "clipmos:gsi"
import "clipmos:steam"

// The detector tests replay the sample payloads of spec-gsi section 8 with injected timestamps and a 12 s
// window. The server tests talk to a real server on a loopback port the system picks; the install tests
// work in fresh temp folders and never read the registry or real Steam folders.

@(private = "file")
LOCAL_ID :: "76561198000000001"
@(private = "file")
TEAMMATE_ID :: "76561198000000002"
@(private = "file")
WINDOW_MS :: 12_000

@(private = "file")
P1 :: `{"provider":{"name":"Counter-Strike 2","appid":730,"version":14070,` +
	`"steamid":"76561198000000001","timestamp":1763800000},` +
	`"player":{"steamid":"76561198000000001","name":"owner","activity":"menu"}}`

@(private = "file")
P4 :: `{"provider":{"steamid":"76561198000000001"},` +
	`"map":{"mode":"competitive","name":"de_mirage","phase":"live","round":0},` +
	`"round":{"phase":"over","win_team":"CT","bomb":"defused"},` +
	`"player":{"steamid":"76561198000000001","team":"CT","activity":"playing",` +
	`"state":{"health":12,"flashed":0,"smoked":0,"round_kills":3,"round_killhs":2,` +
	`"round_totaldmg":312,"equip_value":4700},` +
	`"match_stats":{"kills":3,"assists":0,"deaths":0,"mvps":1,"score":7}}}`

@(private = "file")
P5 :: `{"provider":{"steamid":"76561198000000001"},` +
	`"map":{"mode":"competitive","name":"de_mirage","phase":"live","round":1},` +
	`"round":{"phase":"live","bomb":"planted"},` +
	`"player":{"steamid":"76561198000000002","team":"CT","activity":"playing",` +
	`"state":{"health":100,"flashed":255,"round_kills":4,"round_killhs":4,` +
	`"round_totaldmg":400,"equip_value":5000},` +
	`"match_stats":{"kills":10,"deaths":2,"mvps":3},` +
	`"weapons":{"weapon_2":{"name":"weapon_awp","type":"SniperRifle","state":"active"}}}}`

// The P2 packet shape with every value the tests vary as a placeholder.
@(private = "file")
SHOT_TEMPLATE :: `{"provider":{"steamid":"76561198000000001"},` +
	`"map":{"mode":"@mode@","name":"@map@","phase":"@map_phase@","round":0},` +
	`"round":{"phase":"@phase@"@round_extra@},` +
	`"player":{"steamid":"@steamid@","team":"CT","activity":"@activity@",` +
	`"state":{"health":@health@,"flashed":@flashed@,"smoked":@smoked@,"round_kills":@kills@,` +
	`"round_killhs":@killhs@,"round_totaldmg":@dmg@,"equip_value":@equip@},` +
	`"match_stats":{"kills":0,"deaths":@deaths@,"mvps":@mvps@},` +
	`"weapons":{"weapon_0":{"name":"weapon_knife","type":"Knife","state":"holstered"},` +
	`"weapon_1":{"name":"@weapon@","type":"@weapon_type@","state":"active"}}}}`

@(private = "file")
Shot :: struct {
	mode, map_name, map_phase, phase, round_extra: string,
	steamid, activity, weapon, weapon_type:       string,
	health, flashed, smoked, kills, killhs, dmg, equip: int,
	deaths, mvps:                                  int,
}

// P2: joined de_mirage competitive, freezetime, pistol out.
@(private = "file")
P2 :: Shot {
	mode        = "competitive",
	map_name    = "de_mirage",
	map_phase   = "live",
	phase       = "freezetime",
	steamid     = LOCAL_ID,
	activity    = "playing",
	weapon      = "weapon_usp_silencer",
	weapon_type = "Pistol",
	health      = 100,
	equip       = 200,
}

@(private = "file")
shot_json :: proc(s: Shot) -> string {
	pairs := [?]string {
		"@mode@", s.mode,
		"@map@", s.map_name,
		"@map_phase@", s.map_phase,
		"@phase@", s.phase,
		"@round_extra@", s.round_extra,
		"@steamid@", s.steamid,
		"@activity@", s.activity,
		"@weapon@", s.weapon,
		"@weapon_type@", s.weapon_type,
		"@health@", fmt.tprint(s.health),
		"@flashed@", fmt.tprint(s.flashed),
		"@smoked@", fmt.tprint(s.smoked),
		"@kills@", fmt.tprint(s.kills),
		"@killhs@", fmt.tprint(s.killhs),
		"@dmg@", fmt.tprint(s.dmg),
		"@equip@", fmt.tprint(s.equip),
		"@deaths@", fmt.tprint(s.deaths),
		"@mvps@", fmt.tprint(s.mvps),
	}
	text := SHOT_TEMPLATE
	for i := 0; i < len(pairs); i += 2 {
		text, _ = strings.replace_all(text, pairs[i], pairs[i + 1], context.temp_allocator)
	}
	return text
}

@(private = "file")
Want :: struct {
	kind:  events.Kind,
	label: string,
}

// Runs one payload through the detector; the caller frees the events (expect_events does).
@(private = "file")
feed :: proc(t: ^testing.T, d: ^gsi.Detector, text: string, now_ms: i64) -> [dynamic]events.Event {
	out := make([dynamic]events.Event)
	payload, ok := gsi.payload_parse(text)
	if !testing.expectf(t, ok, "payload does not parse: %s", text) {return out}
	defer json.destroy_value(payload)
	gsi.detector_process(d, payload, now_ms, WINDOW_MS, &out)
	return out
}

// Checks the kinds and labels of `got` in order, then frees it.
@(private = "file")
expect_events :: proc(t: ^testing.T, got: [dynamic]events.Event, want: []Want, loc := #caller_location) {
	got := got
	defer {
		for &e in got {events.event_destroy(&e)}
		delete(got)
	}
	labels := make([dynamic]string, context.temp_allocator)
	for e in got {append(&labels, e.label)}
	count_ok := testing.expectf(
		t,
		len(got) == len(want),
		"got %d events %v, want %d",
		len(got),
		labels,
		len(want),
		loc = loc,
	)
	if !count_ok {
		return
	}
	for w, i in want {
		testing.expect_value(t, got[i].kind, w.kind, loc = loc)
		testing.expect_value(t, got[i].label, w.label, loc = loc)
	}
}

@(test)
samples_in_order :: proc(t: ^testing.T) {
	d: gsi.Detector
	defer gsi.detector_destroy(&d)

	// P1: the main menu at launch is marked, so a game on the same map before Clipmos started and one after
	// it are separate sessions.
	expect_events(t, feed(t, &d, P1, 1000), {{.Session_Change, "Main Menu"}})

	// P2: joining a map emits the session marker carrying the packet's context.
	joined := feed(t, &d, shot_json(P2), 10_000)
	if len(joined) == 1 {
		e := joined[0]
		testing.expect_value(t, e.timestamp_ms, 10_000)
		testing.expect_value(t, e.game, "CS2")
		testing.expect_value(t, e.map_name, "de_mirage")
		testing.expect_value(t, e.mode, "competitive")
		testing.expect_value(t, e.round, 0)
		testing.expect_value(t, e.activity, "playing")
		testing.expect_value(t, len(e.id), 36)
	}
	expect_events(t, joined, {{.Session_Change, "competitive · de_mirage"}})

	live := P2
	live.phase = "live"
	expect_events(t, feed(t, &d, shot_json(live), 25_000), {{.Round_Start, "Round Start"}})

	// P6: ESC, alt-tab and chat on the same map emit nothing.
	for activity in ([2]string{"menu", "textinput"}) {
		away := live
		away.activity = activity
		expect_events(t, feed(t, &d, shot_json(away), 26_000), nil)
	}

	// P3 and its follow-ups.
	deagle := live
	deagle.kills, deagle.killhs, deagle.dmg, deagle.equip = 1, 1, 100, 4700
	deagle.weapon, deagle.weapon_type = "weapon_deagle", "Pistol"
	expect_events(t, feed(t, &d, shot_json(deagle), 30_000), {{.Headshot, "Headshot Kill (Juan Deag)"}})

	awp := deagle
	awp.kills = 2
	awp.weapon, awp.weapon_type = "weapon_awp", "SniperRifle"
	expect_events(t, feed(t, &d, shot_json(awp), 35_000), {{.Multikill_2k, "2K Double (AWP)"}})

	ak := awp
	ak.kills, ak.killhs = 3, 2
	ak.weapon, ak.weapon_type = "weapon_ak47", "Rifle"
	expect_events(t, feed(t, &d, shot_json(ak), 45_000), {{.Multikill_3k, "3K Triple (HS)"}})

	// P4: round won alive at 12 HP with 312 damage and the MVP.
	expect_events(
		t,
		feed(t, &d, P4, 70_000),
		{
			{.Round_End, "Round Won"},
			{.Low_Hp_Clutch, "Survived at 12 HP!"},
			{.High_Dmg, "312 DMG Round"},
			{.Mvp, "Round MVP"},
			{.Bomb_Defused, "Bomb Defused"},
		},
	)

	// P5: spectating a teammate; only the round and the bomb speak.
	expect_events(t, feed(t, &d, P5, 90_000), {{.Round_Start, "Round Start"}, {.Bomb_Planted, "Bomb Planted"}})

	// The stored local counters survived the spectating: the same values again emit nothing.
	back := live
	back.round_extra = `,"bomb":"planted"`
	back.kills, back.killhs, back.mvps = 3, 2, 1
	expect_events(t, feed(t, &d, shot_json(back), 95_000), nil)

	// P7: back to the menu.
	menu := feed(t, &d, P1, 100_000)
	if len(menu) == 1 {
		testing.expect_value(t, menu[0].map_name, "")
		testing.expect_value(t, menu[0].mode, "")
		testing.expect_value(t, menu[0].activity, "menu")
		testing.expect_value(t, menu[0].round, -1)
	}
	expect_events(t, menu, {{.Session_Change, "Main Menu"}})

	// P8 and P9.
	dm := `{"provider":{"steamid":"76561198000000001"},"map":{"mode":"deathmatch","name":"de_dust2"},` +
		`"player":{"steamid":"76561198000000001","activity":"playing"}}`
	expect_events(t, feed(t, &d, dm, 110_000), {{.Session_Change, "deathmatch · de_dust2"}})
	nuke := `{"map":{"name":"de_nuke"},"player":{"activity":"playing"}}`
	expect_events(t, feed(t, &d, nuke, 120_000), {{.Session_Change, "match · de_nuke"}})
}

// P3's variant: the third kill on an eco while flashed.
@(test)
eco_blind_variant :: proc(t: ^testing.T) {
	d: gsi.Detector
	defer gsi.detector_destroy(&d)
	live := P2
	live.phase = "live"
	expect_events(t, feed(t, &d, shot_json(P2), 10_000), {{.Session_Change, "competitive · de_mirage"}})
	expect_events(t, feed(t, &d, shot_json(live), 25_000), {{.Round_Start, "Round Start"}})
	kill := live
	kill.kills, kill.killhs, kill.equip = 1, 1, 4700
	kill.weapon, kill.weapon_type = "weapon_deagle", "Pistol"
	expect_events(t, feed(t, &d, shot_json(kill), 30_000), {{.Headshot, "Headshot Kill (Juan Deag)"}})
	kill.kills = 2
	kill.weapon, kill.weapon_type = "weapon_awp", "SniperRifle"
	expect_events(t, feed(t, &d, shot_json(kill), 35_000), {{.Multikill_2k, "2K Double (AWP)"}})
	kill.kills, kill.killhs, kill.equip, kill.flashed = 3, 2, 1500, 200
	kill.weapon, kill.weapon_type = "weapon_ak47", "Rifle"
	expect_events(t, feed(t, &d, shot_json(kill), 45_000), {{.Multikill_3k, "3K Triple (HS · Blind · Eco)"}})
}

@(test)
weapon_tags :: proc(t: ^testing.T) {
	Case :: struct {
		name, type:  string,
		is_hs:       bool,
		tag:         string,
		includes_hs: bool,
	}
	cases := [?]Case {
		{"weapon_knife", "Knife", false, "Knife", false},
		{"weapon_bayonet", "", false, "Knife", false},
		{"weapon_knife_karambit", "", false, "Knife", false},
		{"weapon_anything", "KNIFE", false, "Knife", false},
		{"weapon_taser", "Taser", false, "Zeus", false},
		{"weapon_hegrenade", "Grenade", false, "Nade", false},
		{"weapon_molotov", "grenade", false, "Nade", false},
		{"weapon_awp", "SniperRifle", true, "AWP", false},
		{"weapon_ssg08", "SniperRifle", false, "Scout", false},
		{"weapon_deagle", "Pistol", true, "Juan Deag", true},
		{"weapon_deagle", "Pistol", false, "Deagle", false},
		{"weapon_revolver", "Pistol", false, "R8", false},
		{"weapon_ak47", "Rifle", true, "", false},
		{"WEAPON_AWP", "SniperRifle", false, "", false},
		{"", "", false, "", false},
	}
	for c in cases {
		tag, includes_hs := gsi.pretty_weapon_tag(c.name, c.type, c.is_hs)
		testing.expect_value(t, includes_hs, c.includes_hs)
		testing.expectf(
			t,
			tag == c.tag,
			"pretty_weapon_tag(%q, %q, %v) should be %q",
			c.name,
			c.type,
			c.is_hs,
			c.tag,
		)
	}
}

// A detector already live in a competitive round, with every counter baselined at zero.
@(private = "file")
start_round :: proc(t: ^testing.T, d: ^gsi.Detector, base: Shot) -> Shot {
	live := base
	live.phase = "live"
	expect_events(t, feed(t, d, shot_json(base), 1000), {{.Session_Change, "competitive · de_mirage"}})
	expect_events(t, feed(t, d, shot_json(live), 2000), {{.Round_Start, "Round Start"}})
	return live
}

// A round_end says whether the local player's team won (P4 is won by CT, the player's team).
@(test)
round_end_says_won_or_lost :: proc(t: ^testing.T) {
	d: gsi.Detector
	defer gsi.detector_destroy(&d)
	_ = start_round(t, &d, P2)
	lost, _ := strings.replace_all(P4, `"win_team":"CT"`, `"win_team":"T"`, context.temp_allocator)
	got := feed(t, &d, lost, 70_000)
	defer {
		for &e in got {events.event_destroy(&e)}
		delete(got)
	}
	if testing.expect(t, len(got) > 0) {
		testing.expect_value(t, got[0].kind, events.Kind.Round_End)
		testing.expect_value(t, got[0].label, events.ROUND_LOST_LABEL)
	}
}

// A kill chain is one event: the first kill's event, replaced by a multikill with the same id and the first
// kill's time as kills join. Here a round's four kills are a lone kill, then a triple.
@(test)
multikill_is_one_event_at_its_first_kill :: proc(t: ^testing.T) {
	d: gsi.Detector
	defer gsi.detector_destroy(&d)
	shot := start_round(t, &d, P2)
	shot.weapon, shot.weapon_type, shot.equip = "weapon_ak47", "Rifle", 4700

	shot.kills = 1
	single := feed(t, &d, shot_json(shot), 10_000)
	single_id := ""
	if len(single) > 0 {single_id = strings.clone(single[0].id, context.temp_allocator)}
	expect_events(t, single, {{.Kill, "Kill"}})

	Step :: struct {
		at:   i64,
		want: Want,
	}
	steps := [?]Step {
		{30_000, {.Kill, "Kill"}},
		{35_000, {.Multikill_2k, "2K Double"}},
		{40_000, {.Multikill_3k, "3K Triple"}},
	}
	chain_id := ""
	for step, i in steps {
		shot.kills = 2 + i
		got := feed(t, &d, shot_json(shot), step.at)
		if len(got) == 1 {
			if i == 0 {chain_id = strings.clone(got[0].id, context.temp_allocator)}
			testing.expect_value(t, got[0].id, chain_id)
			testing.expect_value(t, got[0].timestamp_ms, 30_000)
			testing.expect_value(t, got[0].kills, i + 1)
		}
		expect_events(t, got, {step.want})
	}
	testing.expect(t, single_id != "" && single_id != chain_id, "the lone kill and the triple share an id")
}

@(test)
multikill_window_and_eco :: proc(t: ^testing.T) {
	d: gsi.Detector
	defer gsi.detector_destroy(&d)
	shot := start_round(t, &d, P2)
	shot.weapon, shot.weapon_type = "weapon_ak47", "Rifle"

	// Exactly one window after the last kill still chains.
	shot.kills = 1
	expect_events(t, feed(t, &d, shot_json(shot), 10_000), {{.Kill, "Kill"}})
	shot.kills = 2
	expect_events(t, feed(t, &d, shot_json(shot), 10_000 + WINDOW_MS), {{.Multikill_2k, "2K Double"}})
	// Three kills in one packet on an eco: one event covering them all.
	shot.kills, shot.equip = 5, 1500
	expect_events(t, feed(t, &d, shot_json(shot), 23_000), {{.Multikill_5k, "ACE! 5K (Eco)"}})
	// round_kills back to zero clears the chain; a lone kill is plain again.
	shot.kills, shot.equip = 0, 4700
	expect_events(t, feed(t, &d, shot_json(shot), 24_000), nil)
	shot.kills = 1
	expect_events(t, feed(t, &d, shot_json(shot), 25_000), {{.Kill, "Kill"}})
	// A second kill just past the window starts a new chain: another single kill, not a double.
	shot.kills = 2
	expect_events(t, feed(t, &d, shot_json(shot), 25_001 + WINDOW_MS), {{.Kill, "Kill"}})
	// Three more kills in one packet join it; on a full buy there is no Eco.
	shot.kills = 5
	expect_events(t, feed(t, &d, shot_json(shot), 40_000), {{.Multikill_4k, "4K Quadra"}})
}

@(test)
single_kill_priority :: proc(t: ^testing.T) {
	d: gsi.Detector
	defer gsi.detector_destroy(&d)
	shot := start_round(t, &d, P2)
	shot.weapon, shot.weapon_type = "weapon_knife_t", "Knife"
	shot.kills = 1
	expect_events(t, feed(t, &d, shot_json(shot), 10_000), {{.Knife_Kill, "Knife Kill (Knife)"}})
	// A death clears the chain, so the next kill is single again.
	shot.deaths = 1
	expect_events(t, feed(t, &d, shot_json(shot), 11_000), {{.Death, "Death"}})
	shot.kills = 2
	shot.weapon, shot.weapon_type = "weapon_taser", "Taser"
	expect_events(t, feed(t, &d, shot_json(shot), 12_000), {{.Zeus_Kill, "Zeus Kill (Zeus)"}})
}

@(test)
single_kill_tags_and_thresholds :: proc(t: ^testing.T) {
	Case :: struct {
		weapon, type:    string,
		flashed, smoked: int,
		hs:             bool,
		want:           Want,
	}
	cases := [?]Case {
		{"weapon_bayonet", "", 200, 100, true,
			{.Knife_Kill, "Knife Kill (Knife · HS · Blind · Smoke)"}},
		{"weapon_taser", "Taser", 200, 100, true,
			{.Zeus_Kill, "Zeus Kill (Zeus · HS · Blind · Smoke)"}},
		{"weapon_ak47", "Rifle", 101, 81, true,
			{.Blind_Kill, "Blind Kill (HS · Blind · Smoke)"}},
		{"weapon_ak47", "Rifle", 100, 81, true,
			{.Smoke_Kill, "Smoke Kill (HS · Smoke)"}},
		{"weapon_ak47", "Rifle", 100, 80, true, {.Headshot, "Headshot Kill (HS)"}},
		{"weapon_ak47", "Rifle", 100, 80, false, {.Kill, "Kill"}},
	}
	for c in cases {
		d: gsi.Detector
		shot := start_round(t, &d, P2)
		shot.weapon, shot.weapon_type = c.weapon, c.type
		shot.flashed, shot.smoked = c.flashed, c.smoked
		shot.kills = 1
		if c.hs {shot.killhs = 1}
		expect_events(t, feed(t, &d, shot_json(shot), 10_000), {c.want})
		gsi.detector_destroy(&d)
	}
}

@(test)
deathmatch_uses_rolling_timer :: proc(t: ^testing.T) {
	d: gsi.Detector
	defer gsi.detector_destroy(&d)
	shot := P2
	shot.mode, shot.map_name, shot.phase = "deathmatch", "de_dust2", "live"
	shot.weapon, shot.weapon_type = "weapon_ak47", "Rifle"
	shot.kills, shot.equip = 5, 4700
	expect_events(
		t,
		feed(t, &d, shot_json(shot), 1000),
		{{.Session_Change, "deathmatch · de_dust2"}, {.Round_Start, "Round Start"}},
	)
	// round_kills keeps growing all match; only the chain counts.
	shot.kills = 6
	expect_events(t, feed(t, &d, shot_json(shot), 2000), {{.Kill, "Kill"}})
	shot.kills = 7
	expect_events(t, feed(t, &d, shot_json(shot), 30_000), {{.Kill, "Kill"}})
	shot.kills = 8
	expect_events(t, feed(t, &d, shot_json(shot), 31_000), {{.Multikill_2k, "2K Double"}})
	shot.kills = 10
	expect_events(t, feed(t, &d, shot_json(shot), 32_000), {{.Multikill_4k, "4K Quadra"}})
}

// A practice server: phase live throughout, round 0, round_kills growing all match. Only the rolling chain
// counts, and a chain past five kills stays one ACE whose label keeps the count.
@(test)
practice_server_chain_is_one_event :: proc(t: ^testing.T) {
	d: gsi.Detector
	defer gsi.detector_destroy(&d)
	shot := P2
	shot.phase = "live"
	shot.weapon, shot.weapon_type, shot.equip = "weapon_ak47", "Rifle", 4700
	expect_events(
		t,
		feed(t, &d, shot_json(shot), 0),
		{{.Session_Change, "competitive · de_mirage"}, {.Round_Start, "Round Start"}},
	)
	streak_labels := [?]string{"Kill", "2K Double", "3K Triple", "4K Quadra"}
	streak_kinds := [?]events.Kind{.Kill, .Multikill_2k, .Multikill_3k, .Multikill_4k}
	for kills in 1 ..= 20 {
		if kills == 13 {
			// The death after the 12th kill ends the streak.
			shot.deaths = 1
			expect_events(t, feed(t, &d, shot_json(shot), 37_500), {{.Death, "Death"}})
		}
		shot.kills = kills
		streak_index := kills <= 12 ? kills - 1 : kills - 13
		want := Want{.Multikill_5k, fmt.tprintf("ACE! %dK", streak_index + 1)}
		if streak_index < 4 {
			want = {streak_kinds[streak_index], streak_labels[streak_index]}
		}
		expect_events(t, feed(t, &d, shot_json(shot), i64(kills) * 3000 + (kills > 12 ? 1000 : 0)), {want})
	}
}

@(test)
remembered_round_damage :: proc(t: ^testing.T) {
	d: gsi.Detector
	defer gsi.detector_destroy(&d)
	shot := start_round(t, &d, P2)
	shot.dmg = 320
	expect_events(t, feed(t, &d, shot_json(shot), 10_000), nil)

	// Dead and spectating a teammate when the round ends: the remembered damage still counts.
	over := shot
	over.phase, over.steamid, over.dmg = "over", TEAMMATE_ID, 50
	expect_events(
		t,
		feed(t, &d, shot_json(over), 20_000),
		{{.Round_End, "Round Over"}, {.High_Dmg, "320 DMG Round"}},
	)

	// A new round forgets it.
	next := over
	next.phase = "freezetime"
	expect_events(t, feed(t, &d, shot_json(next), 25_000), nil)
	next.phase = "live"
	expect_events(t, feed(t, &d, shot_json(next), 30_000), {{.Round_Start, "Round Start"}})
	next.phase = "over"
	expect_events(t, feed(t, &d, shot_json(next), 40_000), {{.Round_End, "Round Over"}})
}

@(test)
warmup_has_no_rounds :: proc(t: ^testing.T) {
	d: gsi.Detector
	defer gsi.detector_destroy(&d)
	warm := P2
	warm.map_phase, warm.phase = "warmup", "live"
	warm.weapon, warm.weapon_type = "weapon_ak47", "Rifle"
	expect_events(t, feed(t, &d, shot_json(warm), 1000), {{.Session_Change, "competitive · de_mirage"}})
	// Warmup kills still count.
	warm.kills = 1
	expect_events(t, feed(t, &d, shot_json(warm), 2000), {{.Kill, "Kill"}})
	// Round phases inside warmup emit nothing.
	warm.phase, warm.kills = "over", 0
	expect_events(t, feed(t, &d, shot_json(warm), 3000), nil)
	warm.phase = "freezetime"
	expect_events(t, feed(t, &d, shot_json(warm), 4000), nil)
	warm.phase = "live"
	expect_events(t, feed(t, &d, shot_json(warm), 5000), nil)
	// The match starts: the first real round is a round again.
	match := warm
	match.map_phase, match.phase = "live", "freezetime"
	expect_events(t, feed(t, &d, shot_json(match), 6000), nil)
	match.phase = "live"
	expect_events(t, feed(t, &d, shot_json(match), 7000), {{.Round_Start, "Round Start"}})
}

@(test)
session_change_rules :: proc(t: ^testing.T) {
	d: gsi.Detector
	defer gsi.detector_destroy(&d)
	// Starting on a map marks it.
	expect_events(t, feed(t, &d, shot_json(P2), 1000), {{.Session_Change, "competitive · de_mirage"}})
	// Scoreboard, chat, ESC and console only change activity: no marker.
	for activity in ([3]string{"menu", "textinput", "playing"}) {
		same := P2
		same.activity = activity
		expect_events(t, feed(t, &d, shot_json(same), 2000), nil)
	}
	// Same map, another mode: a new session.
	casual := P2
	casual.mode = "casual"
	expect_events(t, feed(t, &d, shot_json(casual), 3000), {{.Session_Change, "casual · de_mirage"}})
	// Menu, then the same map again: two markers.
	expect_events(t, feed(t, &d, P1, 4000), {{.Session_Change, "Main Menu"}})
	expect_events(t, feed(t, &d, P1, 4500), nil)
	expect_events(t, feed(t, &d, shot_json(casual), 5000), {{.Session_Change, "casual · de_mirage"}})
}

@(private = "file")
LIBRARY_FOLDERS :: `"libraryfolders"
{
	// A comment the parser skips.
	"contentstatsid"		"-123"
	"0"
	{
		"path"		"@root@"
		"label"		""
		"apps"
		{
			"228980"		"123"
		}
	}
	"1"
	{
		"path"		"@lib@"
		"label"		"games \"fast\""
		"apps"
		{
			"228980"		"5"
			"730"		"38274502341"
		}
	}
}
`

@(private = "file")
make_temp_dir :: proc(t: ^testing.T) -> (dir: string, ok: bool) {
	path, err := os.make_directory_temp("", "clipmos_gsi_*", context.allocator)
	if !testing.expectf(t, err == nil, "temp dir: %v", err) {return "", false}
	return path, true
}

@(private = "file")
escape_vdf :: proc(path: string) -> string {
	escaped, _ := strings.replace_all(path, `\`, `\\`, context.temp_allocator)
	return escaped
}

@(test)
vdf_prefers_cs2_library :: proc(t: ^testing.T) {
	tmp, ok := make_temp_dir(t)
	if !ok {return}
	defer {
		_ = os.remove_all(tmp)
		delete(tmp)
	}
	root := strings.concatenate({tmp, `\Steam`}, context.temp_allocator)
	lib := strings.concatenate({tmp, `\SteamLibrary`}, context.temp_allocator)
	cfg_tail := `\steamapps\common\Counter-Strike Global Offensive\game\csgo\cfg`
	root_cfg := strings.concatenate({root, cfg_tail}, context.temp_allocator)
	lib_cfg := strings.concatenate({lib, cfg_tail}, context.temp_allocator)
	testing.expect(t, os.make_directory_all(root_cfg) == nil)
	testing.expect(t, os.make_directory_all(lib_cfg) == nil)

	text, _ := strings.replace_all(LIBRARY_FOLDERS, "@root@", escape_vdf(root), context.temp_allocator)
	text, _ = strings.replace_all(text, "@lib@", escape_vdf(lib), context.temp_allocator)

	libraries, parsed := steam.parse_library_folders(text, context.temp_allocator)
	if testing.expect(t, parsed) && testing.expect_value(t, len(libraries), 2) {
		testing.expect_value(t, libraries[0].path, root)
		testing.expect(t, !steam.has_app(libraries[0], gsi.CS2_APP_ID))
		testing.expect_value(t, libraries[1].path, lib)
		testing.expect(t, steam.has_app(libraries[1], gsi.CS2_APP_ID))
	}
	_, broken := steam.parse_library_folders(`"libraryfolders" { "0" { "path" "x" `, context.temp_allocator)
	testing.expect(t, !broken)

	vdf_path := strings.concatenate({root, `\steamapps\libraryfolders.vdf`}, context.temp_allocator)
	testing.expect(t, os.write_entire_file(vdf_path, text) == nil)

	// Forward slashes and a trailing separator, as the registry's SteamPath has them.
	slashed, _ := strings.replace_all(root, `\`, "/", context.temp_allocator)
	roots := []string{strings.concatenate({slashed, "/"}, context.temp_allocator)}
	candidates := gsi.cfg_dir_candidates(roots, context.temp_allocator)
	if testing.expect_value(t, len(candidates), 4) {
		testing.expect_value(t, candidates[0], lib_cfg)
		testing.expect_value(t, candidates[1], root_cfg)
		testing.expect_value(
			t,
			candidates[2],
			`D:\SteamLibrary\steamapps\common\Counter-Strike Global Offensive\game\csgo\cfg`,
		)
	}

	dir, found := gsi.find_cs2_cfg_dir(roots)
	defer delete(dir)
	testing.expect(t, found)
	testing.expect_value(t, dir, lib_cfg)
}

@(private = "file")
EXPECTED_CFG :: "\"Clipmos CS2 GSI v1\"\n" +
	"{\n" +
	"    \"uri\" \"http://127.0.0.1:3073/gsi\"\n" +
	"    \"timeout\" \"5.0\"\n" +
	"    \"buffer\" \"0.1\"\n" +
	"    \"throttle\" \"0.1\"\n" +
	"    \"heartbeat\" \"30.0\"\n" +
	"    \"data\"\n" +
	"    {\n" +
	"        \"provider\" \"1\"\n" +
	"        \"map\" \"1\"\n" +
	"        \"round\" \"1\"\n" +
	"        \"player_id\" \"1\"\n" +
	"        \"player_state\" \"1\"\n" +
	"        \"player_weapons\" \"1\"\n" +
	"        \"player_match_stats\" \"1\"\n" +
	"    }\n" +
	"}\n"

@(test)
install_writes_cfg_and_removes_leftover :: proc(t: ^testing.T) {
	contents := gsi.cfg_file_contents(3073)
	defer delete(contents)
	testing.expect_value(t, contents, EXPECTED_CFG)

	tmp, ok := make_temp_dir(t)
	if !ok {return}
	defer {
		_ = os.remove_all(tmp)
		delete(tmp)
	}
	legacy := strings.concatenate({tmp, `\gamestate_integration_clipper.cfg`}, context.temp_allocator)
	path := strings.concatenate({tmp, `\gamestate_integration_clipmos.cfg`}, context.temp_allocator)
	testing.expect(t, os.write_entire_file(legacy, "\"Clipper CS2 GSI v1\"\n") == nil)

	message, installed := gsi.install_cs2_cfg_into(tmp, 3073)
	testing.expect(t, installed)
	testing.expect_value(
		t,
		message,
		fmt.tprintf("Installed CS2 GSI config: %s (removed the old gamestate_integration_clipper.cfg)", path),
	)
	delete(message)
	written, read_err := os.read_entire_file(path, context.temp_allocator)
	testing.expectf(t, read_err == nil, "reading the cfg: %v", read_err)
	testing.expect_value(t, string(written), EXPECTED_CFG)
	testing.expect(t, !os.exists(legacy))

	// Installing again with nothing to remove just reports the path.
	again, installed_again := gsi.install_cs2_cfg_into(tmp, 3073)
	testing.expect(t, installed_again)
	testing.expect_value(t, again, fmt.tprintf("Installed CS2 GSI config: %s", path))
	delete(again)

	// A folder that does not exist fails with the prototype's text.
	missing := strings.concatenate({tmp, `\missing`}, context.temp_allocator)
	failed, failed_ok := gsi.install_cs2_cfg_into(missing, 3073)
	testing.expect(t, !failed_ok)
	testing.expect(t, strings.has_prefix(failed, "Failed to write GSI config: "))
	delete(failed)
}

@(private = "file")
dial :: proc(t: ^testing.T, port: int) -> (socket: net.TCP_Socket, ok: bool) {
	err: net.Network_Error
	socket, err = net.dial_tcp(net.Endpoint{address = net.IP4_Loopback, port = port})
	if !testing.expectf(t, err == nil, "dial failed: %v", err) {return}
	_ = net.set_option(socket, .Receive_Timeout, 5 * time.Second)
	return socket, true
}

@(private = "file")
send_all :: proc(socket: net.TCP_Socket, text: string) -> bool {
	data := transmute([]u8)text
	for len(data) > 0 {
		n, err := net.send_tcp(socket, data)
		if err != nil || n <= 0 {return false}
		data = data[n:]
	}
	return true
}

// Reads one response head (the server never sends a body); "" when the connection ended first.
@(private = "file")
read_response :: proc(socket: net.TCP_Socket) -> string {
	received := make([dynamic]u8, context.temp_allocator)
	for !strings.contains(string(received[:]), "\r\n\r\n") {
		chunk: [256]u8
		n, err := net.recv_tcp(socket, chunk[:])
		if err != nil || n <= 0 {return ""}
		append(&received, ..chunk[:n])
	}
	return string(received[:])
}

@(private = "file")
post :: proc(path, body: string) -> string {
	return fmt.tprintf(
		"POST %s HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: application/json\r\nContent-Length: %d\r\n\r\n%s",
		path,
		len(body),
		body,
	)
}

@(private = "file")
take_all :: proc(s: ^gsi.Server) -> [dynamic]gsi.Message {
	messages := make([dynamic]gsi.Message)
	_ = host.inbox_take(gsi.server_inbox(s), &messages)
	return messages
}

@(private = "file")
free_messages :: proc(messages: ^[dynamic]gsi.Message) {
	for &m in messages {gsi.message_destroy(&m)}
	delete(messages^)
}

@(test)
server_keep_alive_and_limits :: proc(t: ^testing.T) {
	s: gsi.Server
	if !testing.expect(t, gsi.server_start(&s, 0, 12, {})) {
		gsi.server_stop(&s)
		return
	}
	defer gsi.server_stop(&s)

	messages := take_all(&s)
	port := 0
	if testing.expect_value(t, len(messages), 1) {
		status, is_status := messages[0].(gsi.Status)
		testing.expect(t, is_status && status.listening && status.port != 0 && status.bind_error == "")
		port = status.port
	}
	free_messages(&messages)
	if port == 0 {return}

	// Two packets on one keep-alive connection, to both routes.
	socket, dialed := dial(t, port)
	if !dialed {return}
	live := P2
	live.phase = "live"
	testing.expect(t, send_all(socket, post("/gsi", shot_json(P2))))
	testing.expect_value(t, read_response(socket), "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n")
	testing.expect(t, send_all(socket, post("/?from=cs2", shot_json(live))))
	testing.expect_value(t, read_response(socket), "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n")
	net.close(socket)

	messages = take_all(&s)
	defer free_messages(&messages)
	if testing.expect_value(t, len(messages), 4) {
		first, first_ok := messages[0].(events.Event)
		testing.expect(t, first_ok && first.kind == .Session_Change && first.label == "competitive · de_mirage")
		status, status_ok := messages[1].(gsi.Status)
		testing.expect(t, status_ok && status.current_map == "de_mirage" && status.current_mode == "competitive")
		testing.expect(t, status_ok && status.last_packet_ms > 0)
		second, second_ok := messages[2].(events.Event)
		testing.expect(t, second_ok && second.kind == .Round_Start && second.timestamp_ms >= first.timestamp_ms)
		_, last_is_status := messages[3].(gsi.Status)
		testing.expect(t, last_is_status)
	}

	// A body over 2 MiB is refused before it is read, and the connection closes.
	big, big_dialed := dial(t, port)
	if !big_dialed {return}
	head := fmt.tprintf("POST /gsi HTTP/1.1\r\nContent-Length: %d\r\n\r\n", gsi.MAX_BODY_BYTES + 1)
	testing.expect(t, send_all(big, head))
	testing.expect(t, strings.has_prefix(read_response(big), "HTTP/1.1 413 "))
	end: [16]u8
	n, _ := net.recv_tcp(big, end[:])
	testing.expect_value(t, n, 0)
	net.close(big)

	// Other routes, methods and bodies.
	Refusal :: struct {
		request: string,
		status:  string,
	}
	refusals := [?]Refusal {
		{post("/other", "{}"), "HTTP/1.1 404 "},
		{"GET /gsi HTTP/1.1\r\n\r\n", "HTTP/1.1 405 "},
		{"POST /gsi HTTP/1.1\r\n\r\n", "HTTP/1.1 411 "},
		{post("/gsi", "not json"), "HTTP/1.1 400 "},
		{post("/gsi", "[1,2]"), "HTTP/1.1 400 "},
	}
	for r in refusals {
		c, c_dialed := dial(t, port)
		if !c_dialed {continue}
		testing.expect(t, send_all(c, r.request))
		response := read_response(c)
		testing.expectf(t, strings.has_prefix(response, r.status), "%q answered %q", r.request, response)
		net.close(c)
	}
}

// A port still held (a closing Clipmos) is reported, and the server binds once it is free: Clipmos
// restarted during the old one's shutdown once missed a whole game's events.
@(test)
server_reports_bind_error_and_binds_once_free :: proc(t: ^testing.T) {
	taken, err := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	if !testing.expectf(t, err == nil, "listen failed: %v", err) {return}
	endpoint, _ := net.bound_endpoint(taken)

	s: gsi.Server
	testing.expect(t, gsi.server_start(&s, endpoint.port, 12, {}))
	defer gsi.server_stop(&s)
	messages := take_all(&s)
	defer free_messages(&messages)
	if testing.expect_value(t, len(messages), 1) {
		status, is_status := messages[0].(gsi.Status)
		testing.expect(t, is_status && !status.listening && status.port == endpoint.port)
		testing.expect(t, is_status && strings.has_prefix(status.bind_error, "Could not listen on 127.0.0.1:"))
	}

	net.close(taken)
	listening := false
	for _ in 0 ..< 50 {
		time.sleep(100 * time.Millisecond)
		later := take_all(&s)
		defer free_messages(&later)
		for m in later {
			if status, ok := m.(gsi.Status); ok && status.listening && status.bind_error == "" {listening = true}
		}
		if listening {break}
	}
	testing.expect(t, listening, "the server never bound the freed port")
}
