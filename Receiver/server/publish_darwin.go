package main

/*
#include <stdio.h>
#include <stdlib.h>
*/
import "C"

import (
	"errors"
	"os"
	"syscall"
	"unsafe"
)

// RENAME_EXCL also works on removable filesystems without hard links.
func publish(root *os.Root, stage, final string) error {
	directory, err := root.Open(".")
	if err != nil {
		return err
	}
	defer directory.Close()
	from, to := C.CString(stage), C.CString(final)
	defer C.free(unsafe.Pointer(from))
	defer C.free(unsafe.Pointer(to))
	fd := C.int(directory.Fd())
	if result, err := C.renameatx_np(fd, from, fd, to, C.RENAME_EXCL); result != 0 {
		if errors.Is(err, syscall.EEXIST) {
			return errConflict
		}
		return err
	}
	return nil
}
