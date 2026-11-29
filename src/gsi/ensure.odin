package gsi

import "core:os"
import "core:strings"
import "clipmos:steam"

// What ensure_cs2_cfg found and did.
Ensure_Outcome :: enum {
	// No CS2 cfg folder was found, so nothing was written.
	No_Cs2,
	// The Clipmos cfg already matched the port and no legacy cfg was left over.
	Up_To_Date,
	// The cfg was written (and any legacy cfg removed).
	Installed,
	// Writing the cfg failed.
	Failed,
}

/*
Makes sure the CS2 cfg folder found from Steam holds the current Clipmos cfg for `port`, writing it only
when it is missing or stale (see ensure_cs2_cfg_in). Without a CS2 cfg folder the outcome is .No_Cs2 with
an empty message. `message` is allocated with `allocator` when non-empty; delete it either way.
*/
@(require_results)
ensure_cs2_cfg :: proc(
	port: int,
	allocator := context.allocator,
) -> (
	outcome: Ensure_Outcome,
	message: string,
) {
	roots := steam.roots(context.temp_allocator)
	dir, found := find_cs2_cfg_dir(roots[:], context.temp_allocator)
	if !found {return .No_Cs2, ""}
	return ensure_cs2_cfg_in(dir, port, allocator)
}

/*
Leaves `<cfg_dir>\gamestate_integration_clipmos.cfg` alone when its bytes already equal
cfg_file_contents(port) and the legacy gamestate_integration_clipper.cfg is absent (.Up_To_Date, empty
message). Otherwise installs with install_cs2_cfg_into and reports .Installed or .Failed with its message.
`message` is allocated with `allocator` when non-empty; delete it either way.
*/
@(require_results)
ensure_cs2_cfg_in :: proc(
	cfg_dir: string,
	port: int,
	allocator := context.allocator,
) -> (
	outcome: Ensure_Outcome,
	message: string,
) {
	dir := steam.normalize_dir(cfg_dir)
	path := strings.concatenate({dir, `\`, CFG_FILE_NAME}, context.temp_allocator)
	legacy := strings.concatenate({dir, `\`, LEGACY_CFG_FILE_NAME}, context.temp_allocator)
	current, read_err := os.read_entire_file(path, context.temp_allocator)
	wanted := cfg_file_contents(port, context.temp_allocator)
	if read_err == nil && string(current) == wanted && !os.exists(legacy) {
		return .Up_To_Date, ""
	}
	text, ok := install_cs2_cfg_into(dir, port, allocator)
	return ok ? .Installed : .Failed, text
}
