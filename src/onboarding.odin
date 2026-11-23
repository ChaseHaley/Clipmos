package main

import "core:log"
import "core:os"
import "core:strings"
import "clipmos:config"
import "clipmos:gsi"
import "clipmos:obs"

/*
Fills in OBS settings a fresh install lacks from what is already on the machine, before the services start:
the OBS executable when the configured one does not exist, and the OBS WebSocket port and password from
OBS's own WebSocket settings when no password is set. It only fills missing values, leaving a working
executable and a set password alone, and only reads the registry and other apps' files, never changing
them. Anything filled is saved at once; a failed save is logged and the values still apply for this run.
New strings are allocated with the config's allocator.
*/
onboarding_autodetect :: proc(a: ^App) {
	allocator := a.config.watched_games.allocator
	changed := false
	if !os.is_file(a.config.obs_exe_path) {
		libraries := onboarding_steam_libraries()
		if path, found := obs.find_obs_exe(libraries[:], allocator); found {
			delete(a.config.obs_exe_path, allocator)
			a.config.obs_exe_path = path
			changed = true
		}
	}
	if a.config.obs_password == "" && onboarding_websocket(a) {changed = true}
	if !changed {return}
	if message, ok := config.config_save(a.config, a.paths); !ok {
		log.warnf("Could not save the detected OBS settings: %s", message)
	}
}

// Every Steam library folder: each Steam root, then the libraries its libraryfolders.vdf lists. Allocated
// with the temp allocator.
@(private = "file")
onboarding_steam_libraries :: proc() -> [dynamic]string {
	libraries := make([dynamic]string, context.temp_allocator)
	roots := gsi.steam_roots(context.temp_allocator)
	for root in roots {
		append(&libraries, root)
		vdf_path := strings.concatenate({root, `\steamapps\libraryfolders.vdf`}, context.temp_allocator)
		text, read_err := os.read_entire_file(vdf_path, context.temp_allocator)
		if read_err != nil {continue}
		listed, parsed := gsi.parse_library_folders(string(text), context.temp_allocator)
		if !parsed {continue}
		for library in listed {append(&libraries, library.path)}
	}
	return libraries
}

// Takes the port, and the password when authentication is on, from OBS's WebSocket settings file, which it
// only reads. True when the config changed.
@(private = "file")
onboarding_websocket :: proc(a: ^App) -> bool {
	path, found := obs.websocket_config_path(context.temp_allocator)
	if !found {return false}
	ws, read := obs.read_websocket_config(path)
	if !read {return false}
	defer obs.websocket_config_destroy(&ws)
	allocator := a.config.watched_games.allocator
	changed := false
	if ws.port >= config.PORT_MIN && ws.port <= config.PORT_MAX && ws.port != a.config.obs_port {
		a.config.obs_port = ws.port
		changed = true
	}
	if ws.auth_required && ws.password != "" {
		delete(a.config.obs_password, allocator)
		a.config.obs_password = strings.clone(ws.password, allocator)
		changed = true
	}
	return changed
}
