#+private
package process

import w "core:sys/windows"

foreign import kernel32 "system:kernel32.lib"

// Win32 declarations core:sys/windows lacks: job objects, which let a run kill a whole process tree, the
// attribute list that limits the handles a child inherits to the ones meant for it, and a process's image
// path.
JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE :: 0x00002000
JOB_OBJECT_EXTENDED_LIMIT_INFORMATION :: 9
PROC_THREAD_ATTRIBUTE_HANDLE_LIST :: 0x00020002

JOBOBJECT_BASIC_LIMIT_INFORMATION :: struct {
	PerProcessUserTimeLimit: w.LARGE_INTEGER,
	PerJobUserTimeLimit:     w.LARGE_INTEGER,
	LimitFlags:              w.DWORD,
	MinimumWorkingSetSize:   w.SIZE_T,
	MaximumWorkingSetSize:   w.SIZE_T,
	ActiveProcessLimit:      w.DWORD,
	Affinity:                w.ULONG_PTR,
	PriorityClass:           w.DWORD,
	SchedulingClass:         w.DWORD,
}

IO_COUNTERS :: struct {
	ReadOperationCount:  u64,
	WriteOperationCount: u64,
	OtherOperationCount: u64,
	ReadTransferCount:   u64,
	WriteTransferCount:  u64,
	OtherTransferCount:  u64,
}

JOBOBJECT_EXTENDED_LIMIT_INFORMATION_DATA :: struct {
	BasicLimitInformation: JOBOBJECT_BASIC_LIMIT_INFORMATION,
	IoInfo:                IO_COUNTERS,
	ProcessMemoryLimit:    w.SIZE_T,
	JobMemoryLimit:        w.SIZE_T,
	PeakProcessMemoryUsed: w.SIZE_T,
	PeakJobMemoryUsed:     w.SIZE_T,
}

STARTUPINFOEXW :: struct {
	StartupInfo:     w.STARTUPINFOW,
	lpAttributeList: rawptr,
}

@(default_calling_convention = "system")
foreign kernel32 {
	CreateJobObjectW :: proc(lpJobAttributes: w.LPSECURITY_ATTRIBUTES, lpName: w.LPCWSTR) -> w.HANDLE ---
	SetInformationJobObject :: proc(
		hJob: w.HANDLE,
		JobObjectInformationClass: i32,
		lpJobObjectInformation: rawptr,
		cbJobObjectInformationLength: w.DWORD,
	) -> w.BOOL ---
	AssignProcessToJobObject :: proc(hJob: w.HANDLE, hProcess: w.HANDLE) -> w.BOOL ---
	TerminateJobObject :: proc(hJob: w.HANDLE, uExitCode: w.UINT) -> w.BOOL ---
	InitializeProcThreadAttributeList :: proc(
		lpAttributeList: rawptr,
		dwAttributeCount: w.DWORD,
		dwFlags: w.DWORD,
		lpSize: ^w.SIZE_T,
	) -> w.BOOL ---
	UpdateProcThreadAttribute :: proc(
		lpAttributeList: rawptr,
		dwFlags: w.DWORD,
		Attribute: w.DWORD_PTR,
		lpValue: rawptr,
		cbSize: w.SIZE_T,
		lpPreviousValue: rawptr,
		lpReturnSize: ^w.SIZE_T,
	) -> w.BOOL ---
	DeleteProcThreadAttributeList :: proc(lpAttributeList: rawptr) ---
	QueryFullProcessImageNameW :: proc(
		hProcess: w.HANDLE,
		dwFlags: w.DWORD,
		lpExeName: w.LPWSTR,
		lpdwSize: ^w.DWORD,
	) -> w.BOOL ---
}
