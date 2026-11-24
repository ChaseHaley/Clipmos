#+build windows
// Helpers over the Windows registry: string values and subkey names, converted to and from UTF-8, and the
// deletion of values and keys.
package winreg

import win "core:sys/windows"

foreign import advapi32 "system:Advapi32.lib"

// Win32 registry deletions core:sys/windows lacks.
@(private = "file", default_calling_convention = "system")
foreign advapi32 {
	RegDeleteKeyValueW :: proc(hKey: win.HKEY, lpSubKey, lpValueName: win.LPCWSTR) -> win.LSTATUS ---
	RegDeleteTreeW :: proc(hKey: win.HKEY, lpSubKey: win.LPCWSTR) -> win.LSTATUS ---
	RegDeleteKeyW :: proc(hKey: win.HKEY, lpSubKey: win.LPCWSTR) -> win.LSTATUS ---
}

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

/*
Sets the string value `value` of `key\sub_key` to `text` as REG_SZ, creating the key and its parents when
they are missing. False when `text` is empty or cannot be converted, or Windows refuses.
*/
@(require_results)
write_string :: proc(key: win.HKEY, sub_key, value, text: string) -> bool {
	wide_key := win.utf8_to_wstring(sub_key, context.temp_allocator)
	wide_value := win.utf8_to_wstring(value, context.temp_allocator)
	wide_text := win.utf8_to_utf16(text, context.temp_allocator)
	if wide_key == nil || wide_value == nil || len(wide_text) == 0 {return false}
	opened: win.HKEY
	status := win.RegCreateKeyExW(
		key,
		wide_key,
		0,
		nil,
		win.REG_OPTION_NON_VOLATILE,
		win.KEY_SET_VALUE,
		nil,
		&opened,
		nil,
	)
	if status != 0 {return false}
	defer win.RegCloseKey(opened)
	// The size counts the terminator, which utf8_to_utf16 writes just past the slice.
	size := win.DWORD((len(wide_text) + 1) * size_of(u16))
	data := (^win.BYTE)(rawptr(raw_data(wide_text)))
	return win.RegSetValueExW(opened, wide_value, 0, win.REG_SZ, data, size) == 0
}

/*
Deletes the value `value` of `key\sub_key`. True when it is gone afterwards, including when it or the key
was already missing.
*/
@(require_results)
delete_value :: proc(key: win.HKEY, sub_key, value: string) -> bool {
	wide_key := win.utf8_to_wstring(sub_key, context.temp_allocator)
	wide_value := win.utf8_to_wstring(value, context.temp_allocator)
	if wide_key == nil || wide_value == nil {return false}
	status := RegDeleteKeyValueW(key, wide_key, wide_value)
	return status == 0 || status == win.LSTATUS(win.ERROR_FILE_NOT_FOUND)
}

/*
Deletes `key\sub_key` with every value and subkey under it. True when it is gone afterwards, including when
it was already missing. `sub_key` must name a key: an empty one would empty `key` itself, so it is refused.
*/
@(require_results)
delete_tree :: proc(key: win.HKEY, sub_key: string) -> bool {
	if sub_key == "" {return false}
	wide_key := win.utf8_to_wstring(sub_key, context.temp_allocator)
	if wide_key == nil {return false}
	// Given a subkey, RegDeleteTreeW deletes that key itself along with everything under it.
	status := RegDeleteTreeW(key, wide_key)
	return status == 0 || status == win.LSTATUS(win.ERROR_FILE_NOT_FOUND)
}

/*
Deletes `key\sub_key` only when it holds no subkeys (Windows refuses otherwise; its values go with it). True
when it was deleted or was already missing.
*/
@(require_results)
delete_empty_key :: proc(key: win.HKEY, sub_key: string) -> bool {
	wide_key := win.utf8_to_wstring(sub_key, context.temp_allocator)
	if wide_key == nil {return false}
	status := RegDeleteKeyW(key, wide_key)
	return status == 0 || status == win.LSTATUS(win.ERROR_FILE_NOT_FOUND)
}
