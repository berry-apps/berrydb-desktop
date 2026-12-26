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
//
// Two more ends of a test process leave neither a summary nor a crash
// report, and are reported here, without changing them: a library that
// calls exit(), as FreeTDS's DB-Library did for every lost SQL Server
// connection, and SIGTERM or SIGINT from another process, which `swift test`
// does not mention (`SwiftTestCommand.swift` of SwiftPM 6.4.4). SIGKILL
// cannot be caught.

#include <dlfcn.h>
#include <execinfo.h>
#include <fcntl.h>
#include <mach-o/dyld.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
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

// The file named by BERRYDB_EXIT_TRACE gets a copy, because `swift test`
// can drop output (ran_in_log in scripts/test-docker.sh says when). Read when
// the bundle loads: getenv is not safe in a signal handler.
static const char *traceFile;

static void report(const char *text, size_t length) {
    (void)write(STDERR_FILENO, text, length);
    int file = traceFile ? open(traceFile, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0644) : -1;
    if (file < 0) return;
    (void)write(file, text, length);
    close(file);
}

static const char *lastComponent(const char *path) {
    const char *slash = path ? strrchr(path, '/') : NULL;
    return slash ? slash + 1 : path ? path : "?";
}

// A run ends with exit() called by the program itself or by the test library,
// which is a framework of its own or linked into the bundle, or with a return
// from main(), after which dyld calls exit() through libdyld.dylib (seen in
// the stack on macOS 27.3).
static int endsTheRun(const Dl_info *caller) {
    if (caller->dli_fbase == (const void *)_dyld_get_image_header(0)) return 1;
    if (caller->dli_sname && strncmp(caller->dli_sname, "$s7Testing", 10) == 0) return 1;
    static const char *const images[] = {"dyld", "libdyld.dylib", "Testing", "libTesting.dylib", "XCTest", "XCTestCore"};
    for (size_t i = 0; i < sizeof images / sizeof *images; i++) {
        if (strcmp(lastComponent(caller->dli_fname), images[i]) == 0) return 1;
    }
    return 0;
}

// An exit handler runs on the thread that called exit(), so its stack names
// the caller.
static void nameExitCaller(void) {
    void *frames[64];
    int count = backtrace(frames, 64);
    // A return address can lie past the end of the function that made the
    // call, hence the - 1.
    Dl_info info;
    int caller = 0;
    for (int i = 0; i < count && caller == 0; i++) {
        if (dladdr((char *)frames[i] - 1, &info) && info.dli_sname && strcmp(info.dli_sname, "exit") == 0) caller = i + 1;
    }
    if (caller == 0 || caller >= count || !dladdr((char *)frames[caller] - 1, &info) || endsTheRun(&info)) return;
    char text[4096];
    int length = snprintf(
        text, 512, "\nTest process %d ended early: exit() was called by %.200s, not by the test library. Stack:\n",
        getpid(), lastComponent(info.dli_fname)
    );
    for (int i = caller; i < count && length < (int)sizeof text - 256; i++) {
        if (!dladdr((char *)frames[i] - 1, &info)) continue;
        length += snprintf(
            text + length, 256, "  %.60s %.160s\n", lastComponent(info.dli_fname), info.dli_sname ? info.dli_sname : "?"
        );
    }
    report(text, (size_t)length);
}

// Only functions that are safe in a signal handler (sigaction(2)), so no
// snprintf for the two numbers.
static size_t appendNumber(char *text, size_t length, int number) {
    char reversed[12];
    int digits = 0;
    do {
        reversed[digits++] = (char)('0' + number % 10);
        number /= 10;
    } while (number > 0);
    while (digits > 0) text[length++] = reversed[--digits];
    return length;
}

static void endedBySignal(int number, siginfo_t *info, void *context) {
    (void)context;
    static const char start[] = "\nTest process ended early by signal ";
    static const char sender[] = " from process ";
    char text[128];
    memcpy(text, start, sizeof start - 1);
    size_t length = appendNumber(text, sizeof start - 1, number);
    memcpy(text + length, sender, sizeof sender - 1);
    length = appendNumber(text, length + sizeof sender - 1, info ? info->si_pid : 0);
    text[length++] = '\n';
    report(text, length);
    // Delivered with its default action once this handler returns.
    signal(number, SIG_DFL);
    raise(number);
}

// A signal that is ignored, as SIGINT is for a background command of a shell
// without job control, stays so: the process would have gone on.
static void reportEndBySignal(int number) {
    struct sigaction action;
    if (sigaction(number, NULL, &action) != 0 || action.sa_handler != SIG_DFL) return;
    memset(&action, 0, sizeof action);
    action.sa_sigaction = endedBySignal;
    action.sa_flags = SA_SIGINFO;
    sigemptyset(&action.sa_mask);
    sigaction(number, &action, NULL);
}

__attribute__((constructor)) static void installBrokenPipeGuard(void) {
    struct sigaction action = {0};
    action.sa_handler = brokenPipe;
    action.sa_flags = SA_RESTART;
    sigemptyset(&action.sa_mask);
    sigaction(SIGPIPE, &action, NULL);
    atexit(failRunIfRaised);

    const char *path = getenv("BERRYDB_EXIT_TRACE");
    if (path && *path) traceFile = strdup(path);
    // Registered last, so that it runs first: failRunIfRaised calls _exit().
    atexit(nameExitCaller);
    reportEndBySignal(SIGTERM);
    reportEndBySignal(SIGINT);
}
