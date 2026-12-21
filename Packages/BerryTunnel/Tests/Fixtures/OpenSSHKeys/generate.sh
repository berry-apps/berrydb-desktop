#!/usr/bin/env bash
# Regenerates the private-key fixtures in this directory with the local
# ssh-keygen. Tests read the committed files and never run ssh-keygen, so the
# result does not depend on the OpenSSH version of the machine running them.
# The committed set was written by OpenSSH_10.6p1 (LibreSSL 3.3.6).
#
# Every key here is a throwaway made for tests; none is used anywhere else.
# The passphrase is deliberately test-only and stored in plain sight in
# OpenSSHKeyFixtures.swift.
#
# Layout, per key type:
#   <type>/unencrypted          the key with cipher "none"
#   <type>/key.pub              its public key
#   <type>/<cipher>-a<rounds>   the same key re-encrypted with that cipher and
#                               that many bcrypt rounds
# plus pem/ with the same RSA key in the PKCS#1 PEM format.
set -euo pipefail

PASSPHRASE="berrydb-test-only-passphrase"
CIPHERS=(
    3des-cbc
    aes128-cbc aes192-cbc aes256-cbc
    aes128-ctr aes192-ctr aes256-ctr
    aes128-gcm@openssh.com aes256-gcm@openssh.com
    chacha20-poly1305@openssh.com
)
ROUNDS=(16 24 32)

here="$(cd "$(dirname "$0")" && pwd)"
keygen=/usr/bin/ssh-keygen

new_key() {  # <directory> <ssh-keygen type arguments...>
    local dir="$here/$1"; shift
    rm -rf "$dir"
    mkdir -p "$dir"
    "$keygen" -q "$@" -N "" -C "berrydb test fixture $(basename "$dir")" -f "$dir/unencrypted"
    mv "$dir/unencrypted.pub" "$dir/key.pub"
}

encrypt_copy() {  # <directory> <cipher> <rounds>
    local dir="$here/$1" target="$here/$1/$2-a$3"
    cp "$dir/unencrypted" "$target"
    "$keygen" -q -p -P "" -N "$PASSPHRASE" -Z "$2" -a "$3" -f "$target" >/dev/null
}

new_key ed25519 -t ed25519
new_key rsa -t rsa -b 3072
new_key ecdsa-p256 -t ecdsa -b 256
new_key ecdsa-p384 -t ecdsa -b 384
new_key ecdsa-p521 -t ecdsa -b 521

for type in ed25519 rsa ecdsa-p256 ecdsa-p384 ecdsa-p521; do
    for cipher in "${CIPHERS[@]}"; do
        for rounds in "${ROUNDS[@]}"; do
            encrypt_copy "$type" "$cipher" "$rounds"
        done
    done
done
# The smallest round count ssh-keygen accepts.
encrypt_copy ed25519 aes256-ctr 1

# The RSA key in the classic PKCS#1 PEM format, plain and encrypted.
rm -rf "$here/pem"
mkdir -p "$here/pem"
cp "$here/rsa/unencrypted" "$here/pem/rsa-pkcs1"
"$keygen" -q -p -P "" -N "" -m PEM -f "$here/pem/rsa-pkcs1" >/dev/null
cp "$here/rsa/unencrypted" "$here/pem/rsa-pkcs1-encrypted"
"$keygen" -q -p -P "" -N "$PASSPHRASE" -m PEM -f "$here/pem/rsa-pkcs1-encrypted" >/dev/null
chmod 0644 "$here"/*/*
