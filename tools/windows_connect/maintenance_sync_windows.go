//go:build windows

package main

import (
	"syscall"
	"unsafe"
)

func replaceMaintenanceFile(from, to string) error {
	source, err := syscall.UTF16PtrFromString(from)
	if err != nil {
		return err
	}
	target, err := syscall.UTF16PtrFromString(to)
	if err != nil {
		return err
	}
	// REPLACE_EXISTING | WRITE_THROUGH: do not acknowledge a committed fence
	// before Windows has flushed the rename to disk.
	result, _, err := syscall.NewLazyDLL("kernel32.dll").NewProc("MoveFileExW").Call(uintptr(unsafe.Pointer(source)), uintptr(unsafe.Pointer(target)), 9)
	if result == 0 {
		return err
	}
	return nil
}
