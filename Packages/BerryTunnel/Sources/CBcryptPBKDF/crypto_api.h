/*
 * SHA-512 for the vendored bcrypt_pbkdf.c, backed by CommonCrypto.
 *
 * Written for BerryDB, not part of OpenSSH. OpenSSH's crypto_api.h binds
 * crypto_hash_sha512 to its bundled SUPERCOP or libcrypto SHA-512; this
 * header binds the same name and size constant to the system implementation.
 */
#ifndef BERRYDB_BCRYPT_CRYPTO_API_H
#define BERRYDB_BCRYPT_CRYPTO_API_H

#include <CommonCrypto/CommonDigest.h>

#define crypto_hash_sha512_BYTES 64U

/*
 * bcrypt_pbkdf.c hashes the passphrase, the salt and its own output, all at
 * most 2^20 + 4 bytes long, so the length always fits CC_LONG.
 */
static inline int
crypto_hash_sha512(unsigned char *out, const void *in, unsigned long long inlen)
{
	if (inlen > (unsigned long long)UINT32_MAX)
		return -1;
	CC_SHA512(in, (CC_LONG)inlen, out);
	return 0;
}

#endif
