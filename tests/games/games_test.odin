package games_test

import "core:testing"
import "clipmos:games"

// Pure text work: the running names are fixed lists, never the machine's own processes.

@(private = "file")
expect_names :: proc(t: ^testing.T, got, want: []string, loc := #caller_location) {
	if !testing.expectf(t, len(got) == len(want), "got %v, want %v", got, want, loc = loc) {return}
	for name, i in want {
		testing.expectf(t, got[i] == name, "got %v, want %v", got, want, loc = loc)
	}
}

@(test)
running_choices_drop_clipmos_obs_and_windows_helpers :: proc(t: ^testing.T) {
	running := []string {
		"Clipmos.exe",
		"obs64.exe",
		"OBS32.EXE",
		"explorer.exe",
		"ApplicationFrameHost.exe",
		"TextInputHost.exe",
		"SystemSettings.exe",
		"NVIDIA Overlay.exe",
		"",
		"Discord.exe",
		"cs2.exe",
	}
	choices := games.running_choices(running, "", {"obs64.exe", "obs32.exe"}, context.allocator)
	defer delete(choices)
	expect_names(t, choices, {"cs2.exe", "Discord.exe"})
}

@(test)
running_choices_dedupe_ignoring_case_and_sort_ignoring_case :: proc(t: ^testing.T) {
	running := []string{"steam.exe", "Zed.exe", "Spotify.exe", "STEAM.EXE", "apex.exe", "steam.exe", "zed.exe"}
	choices := games.running_choices(running, "", nil, context.allocator)
	defer delete(choices)
	expect_names(t, choices, {"apex.exe", "Spotify.exe", "steam.exe", "Zed.exe"})
}

@(test)
running_choices_leave_out_games_already_watched :: proc(t: ^testing.T) {
	running := []string{"cs2.exe", "RocketLeague.exe", "Discord.exe"}
	choices := games.running_choices(running, " CS2.EXE ,rocketleague.exe,", nil, context.allocator)
	defer delete(choices)
	expect_names(t, choices, {"Discord.exe"})
}

@(test)
preset_choices_leave_out_games_already_watched :: proc(t: ^testing.T) {
	all := games.preset_choices("", context.allocator)
	defer delete(all)
	testing.expect_value(t, len(all), len(games.PRESETS))
	testing.expect_value(t, all[0].exe, "cs2.exe")

	rest := games.preset_choices("CS2.exe, overwatch.exe", context.allocator)
	defer delete(rest)
	testing.expect_value(t, len(rest), len(games.PRESETS) - 2)
	for preset in rest {
		testing.expectf(t, preset.exe != "cs2.exe" && preset.exe != "Overwatch.exe", "%v is watched", preset)
	}
}

@(test)
is_watched_ignores_case_and_spaces :: proc(t: ^testing.T) {
	testing.expect(t, games.is_watched("cs2.exe, Valorant.exe", "valorant.exe"))
	testing.expect(t, games.is_watched("  CS2.EXE  ", "cs2.exe"))
	testing.expect(t, !games.is_watched("cs2.exe", "cs.exe"))
	testing.expect(t, !games.is_watched("", "cs2.exe"))
}

@(test)
watched_append_adds_after_a_comma :: proc(t: ^testing.T) {
	cases := [?]struct {
		text, exe, want: string,
	} {
		{"cs2.exe", "Discord.exe", "cs2.exe, Discord.exe"},
		{"cs2.exe, r5apex.exe", "Overwatch.exe", "cs2.exe, r5apex.exe, Overwatch.exe"},
		{"", "cs2.exe", "cs2.exe"},
		{"   ", "cs2.exe", "cs2.exe"},
		{" , ", "cs2.exe", "cs2.exe"},
		{"cs2.exe,", "RocketLeague.exe", "cs2.exe, RocketLeague.exe"},
		{"cs2.exe , ,  ", "RocketLeague.exe", "cs2.exe, RocketLeague.exe"},
		{"cs2.exe", "  League of Legends.exe ", "cs2.exe, League of Legends.exe"},
	}
	for c in cases {
		got := games.watched_append(c.text, c.exe, context.allocator)
		defer delete(got)
		testing.expectf(t, got == c.want, "appending %q to %q gave %q, want %q", c.exe, c.text, got, c.want)
	}
}

@(test)
watched_append_keeps_text_that_already_lists_the_game :: proc(t: ^testing.T) {
	cases := [?]struct {
		text, exe: string,
	} {
		{"cs2.exe", "cs2.exe"},
		{"cs2.exe, Discord.exe,", "DISCORD.EXE"},
		{"  CS2.exe  ", " cs2.EXE"},
		{"cs2.exe", ""},
	}
	for c in cases {
		got := games.watched_append(c.text, c.exe, context.allocator)
		defer delete(got)
		testing.expectf(t, got == c.text, "appending %q to %q gave %q, want it unchanged", c.exe, c.text, got)
	}
}
