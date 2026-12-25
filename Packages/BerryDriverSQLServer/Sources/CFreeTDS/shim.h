#ifndef CFREETDS_SHIM_H
#define CFREETDS_SHIM_H
// The -I flags in Package.swift reach only BerryDriverSQLServer. With Swift
// 6.4.2, `swift build --build-tests` scans this module map for targets that
// depend on it, such as BerryDriverBootstrap, without those flags, and stops
// with "clang dependency scanning failure: 'sybfront.h' file not found". The
// fallbacks name the two Homebrew prefixes Package.swift already searches.
// The FreeTDS headers include each other with quotes, which resolve next to
// the including file, so no search path is needed after the first one.
// No upstream issue found yet; remove the fallbacks once SwiftPM gives
// dependents the search paths of a module map they scan.
#if __has_include(<sybfront.h>)
#include <sybfront.h>
#include <sybdb.h>
#elif __has_include("/opt/homebrew/opt/freetds/include/sybfront.h")
#include "/opt/homebrew/opt/freetds/include/sybfront.h"
#include "/opt/homebrew/opt/freetds/include/sybdb.h"
#else
#include "/usr/local/opt/freetds/include/sybfront.h"
#include "/usr/local/opt/freetds/include/sybdb.h"
#endif

// FreeTDS's DBSETLUSER/DBSETLPWD/DBSETLAPP/DBSETLCHARSET (sybdb.h) are
// function-like C macros — Swift's Clang importer cannot import these
// ("function like macros not supported", confirmed via a real build error,
// not assumed). Plain object-like macros (SUCCEED, FAIL, NO_MORE_ROWS,
// INT_CANCEL, ...) import fine as real constants and need no wrapper. Wrap
// only the function-like ones the driver calls as real C functions, so Swift
// calls a typed function instead of hardcoding FreeTDS's internal
// DBSETUSER/DBSETPWD/DBSETAPP/DBSETCHARSET numeric values. `dbsetlname`
// itself is a function the Homebrew libsybdb exports (`nm -gU` lists it).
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
// DBRPCRESET is a cast, which Swift does not import either.
static inline RETCODE cfreetds_dbrpcreset(DBPROCESS *dbproc) {
    return dbrpcinit(dbproc, "", DBRPCRESET);
}

#endif
