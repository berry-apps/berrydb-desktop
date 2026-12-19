/*
 * Public interface of the vendored OpenSSH bcrypt_pbkdf, the key derivation
 * function of passphrase-protected openssh-key-v1 private keys.
 *
 * Written for BerryDB, not part of OpenSSH. The symbol carries a berrydb_
 * prefix (see includes.h) so it cannot clash with another copy of the same
 * OpenBSD code linked into the app.
 */
#ifndef BERRYDB_CBCRYPTPBKDF_H
#define BERRYDB_CBCRYPTPBKDF_H

#include <stddef.h>
#include <stdint.h>

/*
 * Derives `keylen` bytes into `key`. Returns 0 on success and -1 when an
 * argument is out of range: rounds < 1, passlen, saltlen or keylen of 0,
 * keylen > 1024 or saltlen > 2^20. Runs uninterrupted for as long as the
 * rounds take, so it must not be called on the main thread.
 */
int berrydb_bcrypt_pbkdf(const char *pass, size_t passlen, const uint8_t *salt,
    size_t saltlen, uint8_t *key, size_t keylen, unsigned int rounds);

#endif
