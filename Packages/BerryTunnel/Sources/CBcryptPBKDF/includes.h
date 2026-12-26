/*
 * Build environment for the vendored OpenSSH files in this directory.
 *
 * Written for BerryDB, not part of OpenSSH. OpenSSH's own includes.h pulls
 * in its configure output and the whole openbsd-compat layer; the vendored
 * bcrypt_pbkdf.c, blowfish.c and blf.h need only the declarations below, so
 * they compile unmodified. No HAVE_* macro is defined, which selects the
 * portable code paths in those files.
 */
#ifndef BERRYDB_BCRYPT_INCLUDES_H
#define BERRYDB_BCRYPT_INCLUDES_H

/*
 * bcrypt_pbkdf.c marks a constant with __nonstring__, which only newer
 * compilers know. It has no effect on the code.
 */
#pragma clang diagnostic ignored "-Wunknown-attributes"

/* memset_s (C11 Annex K), which the compiler may not elide. */
#define __STDC_WANT_LIB_EXT1__ 1

#include <sys/types.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

/*
 * Every external symbol gets a berrydb_ prefix, so this copy cannot clash at
 * link time with another copy of the OpenBSD Blowfish or bcrypt code.
 */
#define bcrypt_pbkdf berrydb_bcrypt_pbkdf
#define Blowfish_encipher berrydb_Blowfish_encipher
#define Blowfish_decipher berrydb_Blowfish_decipher
#define Blowfish_initstate berrydb_Blowfish_initstate
#define Blowfish_expand0state berrydb_Blowfish_expand0state
#define Blowfish_expandstate berrydb_Blowfish_expandstate
#define Blowfish_stream2word berrydb_Blowfish_stream2word
#define blf_key berrydb_blf_key
#define blf_enc berrydb_blf_enc
#define blf_dec berrydb_blf_dec
#define blf_ecb_encrypt berrydb_blf_ecb_encrypt
#define blf_ecb_decrypt berrydb_blf_ecb_decrypt
#define blf_cbc_encrypt berrydb_blf_cbc_encrypt
#define blf_cbc_decrypt berrydb_blf_cbc_decrypt

/* The public prototype, so the compiler checks the definition against it. */
#include "include/CBcryptPBKDF.h"

/*
 * explicit_bzero and freezero are OpenBSD functions that macOS libc lacks.
 * memset_s is the standard equivalent the compiler must not optimise away.
 */
static inline void
explicit_bzero(void *buffer, size_t length)
{
	if (buffer != NULL && length > 0)
		(void)memset_s(buffer, length, 0, length);
}

static inline void
freezero(void *buffer, size_t length)
{
	explicit_bzero(buffer, length);
	free(buffer);
}

#include "blf.h"

#endif
