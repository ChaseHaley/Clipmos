#+build windows
// Read-only helpers over the Windows registry: string values and subkey names, converted to UTF-8.
package winreg

import win "core:sys/windows"

// The longest registry key name, in UTF-16 units, plus its terminator.
@(private)
KEY_NAME_UNITS :: 256

/*
Reads the string value `value` of `key\sub_key`. A REG_EXPAND_SZ value comes back with its environment
variables expanded (RegGetValueW does that unless told not to, and reports it as REG_SZ). False when the
key or value is missing, is not a string, or is empty. `text` is allocated with `allocator`.
*/
@(require_results)
read_string :: proc(
	key: win.HKEY,
	sub_key, value: string,
	allocator := context.allocator,
) -> (
	text: string,
	ok: bool,
) {
	wide_key := win.utf8_to_wstring(sub_key, context.temp_allocator)
	wide_value := win.utf8_to_wstring(value, context.temp_allocator)
	if wide_key == nil || wide_value == nil {return "", false}
	size: win.DWORD
	if win.RegGetValueW(key, wide_key, wide_value, win.RRF_RT_REG_SZ, nil, nil, &size) != 0 || size == 0 {
		return "", false
	}
	buffer := make([]u16, int(size / 2) + 1, context.temp_allocator)
	size = win.DWORD(len(buffer) * 2)
	if win.RegGetValueW(key, wide_key, wide_value, win.RRF_RT_REG_SZ, nil, raw_data(buffer), &size) != 0 {
		return "", false
	}
	converted, err := win.wstring_to_utf8(win.wstring(raw_data(buffer)), -1, allocator)
	if err != nil {return "", false}
	if converted == "" {
		delete(converted, allocator)
		return "", false
	}
	return converted, true
}

/*
The names of the immediate subkeys of `key\sub_key`, in the registry's order. The key is opened for reading
without a WOW64 view flag, so a caller wanting the 32-bit view names its `WOW6432Node` path. False (and
nothing) when the key cannot be opened or enumerated. The names and the list are allocated with `allocator`.
*/
@(require_results)
subkey_names :: proc(
	key: win.HKEY,
	sub_key: string,
	allocator := context.allocator,
) -> (
	names: [dynamic]string,
	ok: bool,
) {
	wide_key := win.utf8_to_wstring(sub_key, context.temp_allocator)
	if wide_key == nil {return nil, false}
	opened: win.HKEY
	if win.RegOpenKeyExW(key, wide_key, 0, win.KEY_READ, &opened) != 0 {return nil, false}
	defer win.RegCloseKey(opened)

	names = make([dynamic]string, allocator)
	buffer: [KEY_NAME_UNITS]u16
	for index: win.DWORD = 0; ; index += 1 {
		length := win.DWORD(len(buffer))
		status := win.RegEnumKeyExW(opened, index, raw_data(buffer[:]), &length, nil, nil, nil, nil)
		if status == win.LSTATUS(win.System_Error.NO_MORE_ITEMS) {break}
		if status == 0 {
			if name, err := win.utf16_to_utf8(buffer[:length], allocator); err == nil {
				append(&names, name)
				continue
			}
		}
		for n in names {delete(n, allocator)}
		delete(names)
		return nil, false
	}
	return names, true
}
