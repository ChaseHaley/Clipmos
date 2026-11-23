package recorder

// Who owns the OBS recording, from the auto-recorder's point of view. `Idle` does not manage
// anything (OBS may still be recording for the user, started with no watched game running);
// `Recording` means the auto-recorder owns the recording while the watched game runs, whether it
// started it or adopted one that was already running; `Game_Exited` means it owns the recording and
// the game is gone, so the grace period counts down; `Suppressed` means the user pressed Stop while
// the game ran, so nothing restarts until the game exits.
Auto_State :: enum {
	Idle,
	Recording,
	Game_Exited,
	Suppressed,
}

// The auto-recorder state. `secs_without_game` is only meaningful in `Game_Exited` and is zero
// otherwise.
Auto :: struct {
	state:             Auto_State,
	secs_without_game: int,
}

// What the caller must ask OBS to do after a tick.
Action :: enum {
	None,
	Start_Recording,
	Stop_Recording,
}

/*
Advances the auto-recorder by one observation (spec-recording 3.1). The caller applies `action` and
commits `next` only when the action succeeded (or is `None`); on failure it keeps `a` so the next
tick retries.

While auto-record is on, any recording running while a watched game runs is adopted (the owner wants
closing the game to stop OBS), even one the user started or one that ran before the game; only a
recording started with no watched game running, or with auto-record off, stays the user's.

`obs_connected` adds the Clipmos rule that a disconnected OBS while the auto-recorder owns the
recording and the game is gone keeps the owning state, so a later reconnect can still stop it.
*/
auto_tick :: proc(
	a: Auto,
	enabled, game_running, obs_connected, obs_recording: bool,
	elapsed_secs, stop_delay_secs: int,
) -> (
	next: Auto,
	action: Action,
) {
	// Disabling hands any recording to the user; it is never auto-stopped.
	if !enabled {return {}, .None}
	if game_running {
		if a.state == .Suppressed {return {state = .Suppressed}, .None}
		// Adopts a running recording, and includes Game_Exited: the game came back within the grace
		// period, so the stop is cancelled.
		if obs_recording {return {state = .Recording}, .None}
		return {state = .Recording}, .Start_Recording
	}
	waited: int
	switch a.state {
	case .Idle, .Suppressed:
		return {}, .None
	case .Recording:
		waited = 0
	case .Game_Exited:
		waited = a.secs_without_game
	}
	if !obs_recording {
		// Without a connection the recording state is unknown, so the ownership is kept.
		if !obs_connected {return a, .None}
		// Someone else stopped the recording, or OBS is gone.
		return {}, .None
	}
	waited += elapsed_secs
	if waited >= stop_delay_secs {return {}, .Stop_Recording}
	return {state = .Game_Exited, secs_without_game = waited}, .None
}

// The user pressed Record: the recording is the user's for now. With no watched game running it is
// never auto-stopped; while a watched game runs (and auto-record is on) the next tick adopts it.
auto_on_manual_start :: proc(a: ^Auto) {
	a^ = {}
}

// The user pressed Stop: no restart while the current game runs. The first tick without a game,
// disabling auto-record or `auto_on_enabled` clears it.
auto_on_manual_stop :: proc(a: ^Auto) {
	a^ = {state = .Suppressed}
}

// Auto-record was (re-)enabled: a suppression ends, every other state is kept.
auto_on_enabled :: proc(a: ^Auto) {
	if a.state == .Suppressed {a^ = {}}
}

// Whether the loop should keep OBS connected: auto-record on, a watched game running and not
// suppressed by the user.
wants_obs :: proc(a: Auto, enabled, game_running: bool) -> bool {
	return enabled && game_running && a.state != .Suppressed
}
