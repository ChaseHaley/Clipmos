package gsi_test

import "core:os"
import "core:strings"
import "core:testing"
import "clipmos:gsi"

// The ensure tests work in a fresh temp folder standing in for CS2's cfg folder; they never call
// install_cs2_cfg, which reads the registry and real Steam folders.

@(test)
ensure_installs_only_when_missing_or_stale :: proc(t: ^testing.T) {
	tmp, err := os.make_directory_temp("", "clipmos_gsi_ensure_*", context.allocator)
	if !testing.expectf(t, err == nil, "temp dir: %v", err) {return}
	defer {
		_ = os.remove_all(tmp)
		delete(tmp)
	}
	cfg := strings.concatenate({tmp, `\`, gsi.CFG_FILE_NAME}, context.temp_allocator)
	legacy := strings.concatenate({tmp, `\`, gsi.LEGACY_CFG_FILE_NAME}, context.temp_allocator)

	// A missing cfg is installed.
	outcome, message := gsi.ensure_cs2_cfg_in(tmp, 3073)
	testing.expect_value(t, outcome, gsi.Ensure_Outcome.Installed)
	testing.expect(t, strings.has_prefix(message, "Installed CS2 GSI config: "))
	delete(message)
	expect_cfg(t, cfg, 3073)
	info_before, stat_err := os.stat(cfg, context.temp_allocator)
	testing.expectf(t, stat_err == nil, "stat: %v", stat_err)

	// The same port again leaves the file untouched.
	outcome, message = gsi.ensure_cs2_cfg_in(tmp, 3073)
	testing.expect_value(t, outcome, gsi.Ensure_Outcome.Up_To_Date)
	testing.expect_value(t, message, "")
	delete(message)
	expect_cfg(t, cfg, 3073)
	info_after, stat_again_err := os.stat(cfg, context.temp_allocator)
	testing.expectf(t, stat_again_err == nil, "stat: %v", stat_again_err)
	testing.expect_value(t, info_after.modification_time, info_before.modification_time)

	// A different port rewrites it.
	outcome, message = gsi.ensure_cs2_cfg_in(tmp, 4000)
	testing.expect_value(t, outcome, gsi.Ensure_Outcome.Installed)
	delete(message)
	expect_cfg(t, cfg, 4000)

	// A current cfg next to the prototype's leftover still installs, and the leftover goes.
	testing.expect(t, os.write_entire_file(legacy, "\"Clipper CS2 GSI v1\"\n") == nil)
	outcome, message = gsi.ensure_cs2_cfg_in(tmp, 4000)
	testing.expect_value(t, outcome, gsi.Ensure_Outcome.Installed)
	delete(message)
	expect_cfg(t, cfg, 4000)
	testing.expect(t, !os.exists(legacy))
}

// Checks that the cfg at `path` is exactly cfg_file_contents(port).
@(private = "file")
expect_cfg :: proc(t: ^testing.T, path: string, port: int, loc := #caller_location) {
	written, read_err := os.read_entire_file(path, context.temp_allocator)
	testing.expectf(t, read_err == nil, "reading the cfg: %v", read_err, loc = loc)
	testing.expect_value(t, string(written), gsi.cfg_file_contents(port, context.temp_allocator), loc = loc)
}
