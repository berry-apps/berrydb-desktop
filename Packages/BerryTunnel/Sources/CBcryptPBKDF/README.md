# CBcryptPBKDF

The bcrypt_pbkdf key derivation function that OpenSSH uses for
passphrase-protected `openssh-key-v1` private keys (PROTOCOL.key, section 2).

## Provenance

Copied unmodified from the official OpenSSH portable repository:

- Repository: https://github.com/openssh/openssh-portable
- Tag: `V_10_6_P2` (OpenSSH 10.6p2), commit `d449e662b6b8b8cb20e852d8084c269af1c5e8f1`
- Each file's git blob hash was checked against the repository tree at that
  commit before it was copied.

| File | Upstream path | SHA-256 |
|---|---|---|
| `bcrypt_pbkdf.c` | `openbsd-compat/bcrypt_pbkdf.c` | `37eb9b8c19d1090a144fcd601360038a56d5379a8f51d0f7d091d74a727a5e4c` |
| `blowfish.c` | `openbsd-compat/blowfish.c` | `c1ce17befab237bb2e360dd0cf58f0123f27ac4d2458b8db4cc27775c9db403c` |
| `blf.h` | `openbsd-compat/blf.h` | `8c110caed5a31a330c8f60d942e9a4fbf42860ec575484c5ad509379d09379f6` |

`VendoredBcryptTests` in `Packages/BerryTunnel/Tests` fails if any of these
files changes, so an edit cannot pass unnoticed.

## Local files

Not part of OpenSSH, written for this target:

- `includes.h`: the few declarations the copied files need (`explicit_bzero`
  and `freezero` over `memset_s`) and a `berrydb_` prefix on every external
  symbol.
- `crypto_api.h`: `crypto_hash_sha512` backed by CommonCrypto.
- `include/CBcryptPBKDF.h`: the public prototype.

## Licences

`bcrypt_pbkdf.c` is under the ISC licence (Copyright (c) 2013 Ted Unangst).
`blowfish.c` and `blf.h` are under the 3-clause BSD licence (Copyright 1997
Niels Provos). The full texts are in each file's header and in
`deploy/third-party-notices/LICENSE-OpenSSH-bcrypt.txt`, which ships in the
app bundle.

## Updating

Copy the three files from a newer OpenSSH release tag, verify each against
the repository tree at that tag, then update the tag, commit and hashes here
and in `VendoredBcryptTests`.
