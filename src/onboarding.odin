package main

import "core:log"
import "core:os"
import "clipmos:config"
import "clipmos:obs"
import "clipmos:steam"

/*
Fills in OBS settings a fresh install lacks from what is already on the machine, before the services start:
the OBS executable when the configured one does not exist, and the OBS WebSocket port and password from
OBS's own WebSocket settings when no password is set. It only fills missing values, leaving a working
executable and a set password alone, and only reads the registry and other apps' files, never changing
them. Anything filled is saved at once; a failed save is logged and the settings stay as they were.
*/
onboarding_autodetect :: proc(a: ^App) {
	c := config.config_clone(a.config, context.temp_allocator)
	changed := false
	if !os.is_file(c.obs_exe_path) {
		libraries := steam.libraries(context.temp_allocator)
		if path, found := obs.find_obs_exe(libraries[:], context.temp_allocator); found {
			c.obs_exe_path = path
			changed = true
		}
	}
	if c.obs_password == "" {
		found := obs.probe(context.temp_allocator)
		ws := found.websocket
		if found.websocket_found && ws.port != c.obs_port {
			c.obs_port = ws.port
			changed = true
		}
		if found.websocket_found && ws.auth_required && ws.password != "" {
			c.obs_password = ws.password
			changed = true
		}
	}
	if !changed {return}
	if message, ok := services_apply_config(a, c); !ok {
		log.warnf("Could not save the detected OBS settings: %s", message)
	}
}
