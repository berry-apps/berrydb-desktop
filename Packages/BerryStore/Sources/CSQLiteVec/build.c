// Compiles sqlite-vec.c, which stays as its project published it. The compiler
// of Xcode 27 warns more than a hundred times that it stores a 64-bit size in an
// int, and warnings of this repository's own code went unseen among them.
// Upstream: https://github.com/asg017/sqlite-vec/issues/402. Remove this file and
// its exclusion in Package.swift once a release of sqlite-vec compiles without them.
#pragma clang diagnostic ignored "-Wshorten-64-to-32"
#include "sqlite-vec.c"
