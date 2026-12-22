// Linked into every test bundle by Package.swift.
//
// SIGPIPE's default action ends the process without a crash report, so a
// test run that died on it left only "Exited with unexpected signal code
// 13": no test named, and every later result lost. This handler lets the
// write fail with EPIPE instead, so the run goes on and a test that checks
// the write fails under its own name. It also says on standard error that
// the signal was raised, and the process then exits with status 1 even if
// every test passed: a test that passes over an EPIPE, or a descriptor
// that lost its own SIGPIPE protection, still fails the run.
//
// The handler cannot print the stack of the write. The kernel sends
// SIGPIPE to the process, not the thread that wrote, and it runs on any
// thread that does not block it: observed on macOS 27.3, a write from a
// second thread to a pipe and to a socket whose reader had closed ran the
// handler on the main thread both times.
//
// A handler is reset to the default action in a process started with exec
// (execve(2)), so the processes the tests start are unaffected.

#include <signal.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

#include "TestBrokenPipeGuard.h"

static atomic_int raised;

static void brokenPipe(int number) {
    (void)number;
    atomic_fetch_add(&raised, 1);
    static const char message[] =
        "\nSIGPIPE raised in the test process: a write to a pipe or socket whose reader is gone, "
        "without SO_NOSIGPIPE or F_SETNOSIGPIPE. The write fails with EPIPE; the run will exit with status 1.\n";
    (void)write(STDERR_FILENO, message, sizeof message - 1);
}

static void failRunIfRaised(void) {
    if (atomic_load(&raised) == 0) return;
    fprintf(stderr, "SIGPIPE was raised %d time(s) during the test run; failing the run.\n", atomic_load(&raised));
    fflush(NULL);
    _exit(1);
}

__attribute__((constructor)) static void installBrokenPipeGuard(void) {
    struct sigaction action = {0};
    action.sa_handler = brokenPipe;
    action.sa_flags = SA_RESTART;
    sigemptyset(&action.sa_mask);
    sigaction(SIGPIPE, &action, NULL);
    atexit(failRunIfRaised);
}
