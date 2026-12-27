#ifndef CFREETDS_SHIM_H
#define CFREETDS_SHIM_H
// The -I flags in Package.swift reach only BerryDriverSQLServer. With Swift
// 6.4.2, `swift build --build-tests` scans this module map for targets that
// depend on it, such as BerryDriverBootstrap, without those flags, and stops
// with "clang dependency scanning failure: 'sybfront.h' file not found". The
// fallbacks name the places Package.swift searches: the libraries built by
// scripts/build-native-libs.sh, whose newest build `current` points to, then
// the two Homebrew prefixes.
// The FreeTDS headers include each other with quotes, which resolve next to
// the including file, so no search path is needed after the first one.
// No upstream issue found yet; remove the fallbacks once SwiftPM gives
// dependents the search paths of a module map they scan.
#if __has_include(<sybfront.h>)
#include <sybfront.h>
#include <sybdb.h>
#elif __has_include("../../../../.build-native-libs/current/include/sybfront.h")
#include "../../../../.build-native-libs/current/include/sybfront.h"
#include "../../../../.build-native-libs/current/include/sybdb.h"
#elif __has_include("/opt/homebrew/opt/freetds/include/sybfront.h")
#include "/opt/homebrew/opt/freetds/include/sybfront.h"
#include "/opt/homebrew/opt/freetds/include/sybdb.h"
#else
#include "/usr/local/opt/freetds/include/sybfront.h"
#include "/usr/local/opt/freetds/include/sybdb.h"
#endif

// FreeTDS's DBSETLUSER/DBSETLPWD/DBSETLAPP/DBSETLCHARSET/DBSETLENCRYPTION (sybdb.h) are
// function-like C macros — Swift's Clang importer cannot import these
// ("function like macros not supported", confirmed via a real build error,
// not assumed). Plain object-like macros (SUCCEED, FAIL, NO_MORE_ROWS,
// INT_CANCEL, ...) import fine as real constants and need no wrapper. Wrap
// only the function-like ones the driver calls as real C functions, so Swift
// calls a typed function instead of hardcoding FreeTDS's internal
// DBSETUSER/DBSETPWD/DBSETAPP/DBSETCHARSET/DBSETENCRYPTION numeric values.
// `dbsetlname` itself is a function libsybdb exports (`nm -gU` lists it).
static inline RETCODE cfreetds_dbsetluser(LOGINREC *login, const char *value) {
    return dbsetlname(login, value, DBSETUSER);
}
static inline RETCODE cfreetds_dbsetlpwd(LOGINREC *login, const char *value) {
    return dbsetlname(login, value, DBSETPWD);
}
static inline RETCODE cfreetds_dbsetlapp(LOGINREC *login, const char *value) {
    return dbsetlname(login, value, DBSETAPP);
}
static inline RETCODE cfreetds_dbsetlcharset(LOGINREC *login, const char *value) {
    return dbsetlname(login, value, DBSETCHARSET);
}
static inline RETCODE cfreetds_dbsetlencryption(LOGINREC *login, const char *level) {
    return dbsetlname(login, level, DBSETENCRYPTION);
}
// The settings file of the logins after it, NULL for none. `dbsetifile` copies
// the path, which it takes as `char *` (FreeTDS 1.6.6 `src/dblib/dblib.c`).
static inline void cfreetds_dbsetifile(const char *path) {
    dbsetifile((char *)path);
}
// DBRPCRESET is a cast, which Swift does not import either.
static inline RETCODE cfreetds_dbrpcreset(DBPROCESS *dbproc) {
    return dbrpcinit(dbproc, "", DBRPCRESET);
}

#endif
