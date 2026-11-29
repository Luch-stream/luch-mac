// The part of crash catching that runs inside a signal handler, so it is C: no allocation, no locks, only write(2)
// to a file opened beforehand. LuchCrash (CrashCatcher.swift) installs it and reads what it wrote on the next launch.
// SPDX-License-Identifier: GPL-3.0-or-later
#ifndef LUCH_CRASH_H
#define LUCH_CRASH_H

#include <stddef.h>
#include <stdint.h>

/// Opens `path` (made empty) for the record, keeps `header` (lines that describe this launch: version, pid…) to
/// write first, notes the images loaded now and later, and installs the handlers for SIGSEGV, SIGBUS, SIGILL,
/// SIGABRT, SIGFPE and SIGTRAP. `exit_code` 0: after writing, the signal goes on to the handler there was before
/// (the system's: the process dies and macOS writes its own report); else the process exits with it at once (the
/// tests, which want no system report). 0 on success, -1 with errno.
int luch_crash_install(const char *path, const char *header, int exit_code);

/// Puts the handlers there were before back and closes the file (the tests).
void luch_crash_uninstall(void);

/// Appends text to the record as it is (an uncaught exception's lines, written before abort() raises SIGABRT).
void luch_crash_append(const char *text, size_t length);

/// What the handler writes for `signal`, with the frames walked from `context` (a ucontext_t *, or NULL for the
/// caller's own frames), to `fd`. Exposed for the tests.
void luch_crash_write_record(int fd, int signal, int code, uintptr_t fault_address, void *context);

#endif
