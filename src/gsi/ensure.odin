package gsi

import "core:os"
import "core:strings"
import "clipmos:fsx"
import "clipmos:steam"

Ensure_Outcome :: enum {
	// No CS2 cfg folder was found, so nothing was written.
	No_Cs2,
	// The Clipmos cfg already matched the port and no legacy cfg was left over.
	Up_To_Date,
	// The cfg was written (and any legacy cfg removed).
	Installed,
	Failed,
}

/*
Installs the CS2 cfg found from Steam, overwriting when forced and otherwise only when missing or stale.
Without CS2, the outcome is .No_Cs2; forced installs also report NO_CFG_DIR_MESSAGE.
`message` is allocated with `allocator` when non-empty; delete it either way.
*/
@(require_results)
install_cs2_cfg :: proc(
	port: int,
	force: bool,
	allocator := context.allocator,
) -> (
	outcome: Ensure_Outcome,
	message: string,
) {
	roots := steam.roots(context.temp_allocator)
	dir, found := find_cs2_cfg_dir(roots[:], context.temp_allocator)
	if !found {
		return .No_Cs2, strings.clone(NO_CFG_DIR_MESSAGE, allocator) if force else ""
	}
	if force {
		text, ok := install_cs2_cfg_into(dir, port, allocator)
		return ok ? .Installed : .Failed, text
	}
	return ensure_cs2_cfg_in(dir, port, allocator)
}

// `message` is allocated with `allocator` when non-empty; delete it either way.
@(require_results)
ensure_cs2_cfg_in :: proc(
	cfg_dir: string,
	port: int,
	allocator := context.allocator,
) -> (
	outcome: Ensure_Outcome,
	message: string,
) {
	dir := fsx.normalize_dir(cfg_dir)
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
