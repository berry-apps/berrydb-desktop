#!/usr/bin/env bash
# Regenerates the classic PEM private-key fixtures in this directory. Tests
# read the committed files and never run these tools. The committed set was
# written by ssh-keygen OpenSSH_10.6p1, the system LibreSSL 3.3.6 and
# OpenSSL 4.1.1 (needed for HMAC-SHA256 PBES2 and Ed25519 PKCS#8, which the
# system LibreSSL cannot write).
#
# Every key here is a throwaway made for tests; none is used anywhere else.
# The passphrase is deliberately test-only and stored in plain sight in
# PEMPrivateKeyTests.swift.
#
# <name>.pub is the public key of every file whose name starts with <name>-.
set -euo pipefail

PASSPHRASE="berrydb-test-only-passphrase"
OPENSSL3="${OPENSSL3:-/opt/homebrew/bin/openssl}"
here="$(cd "$(dirname "$0")" && pwd)"
keygen=/usr/bin/ssh-keygen
libressl=/usr/bin/openssl

"$OPENSSL3" version | grep -Eq '^OpenSSL ([3-9]|[1-9][0-9])\.' || {
    echo "generate.sh: set OPENSSL3 to an OpenSSL 3 or newer binary" >&2
    exit 1
}

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
find "$here" -type f ! -name generate.sh -delete

public_key() {  # <private key file> <name>
    cp "$1" "$work/pub-source"
    chmod 0600 "$work/pub-source"
    "$keygen" -y -P "$PASSPHRASE" -f "$work/pub-source" > "$here/$2.pub"
}

# RSA: one key in every container.
"$keygen" -q -t rsa -b 3072 -m PEM -N "" -C "" -f "$here/rsa-pkcs1"
rm -f "$here/rsa-pkcs1.pub"
public_key "$here/rsa-pkcs1" rsa
cp "$here/rsa-pkcs1" "$here/rsa-pkcs1-encrypted"
"$keygen" -q -p -P "" -N "$PASSPHRASE" -m PEM -f "$here/rsa-pkcs1-encrypted" >/dev/null
for cipher in aes128 aes192 aes256 des3; do
    "$libressl" rsa -in "$here/rsa-pkcs1" "-$cipher" -passout "pass:$PASSPHRASE" -out "$here/rsa-pkcs1-$cipher" 2>/dev/null
done
cp "$here/rsa-pkcs1" "$here/rsa-pkcs8"
"$keygen" -q -p -P "" -N "" -m PKCS8 -f "$here/rsa-pkcs8" >/dev/null
cp "$here/rsa-pkcs1" "$here/rsa-pkcs8-encrypted"
"$keygen" -q -p -P "" -N "$PASSPHRASE" -m PKCS8 -f "$here/rsa-pkcs8-encrypted" >/dev/null
for cipher in aes128 aes192 aes256 des3; do
    "$libressl" pkcs8 -topk8 -in "$here/rsa-pkcs8" -v2 "$cipher" -passout "pass:$PASSPHRASE" \
        -out "$here/rsa-pkcs8-pbes2-$cipher"
done
"$OPENSSL3" pkcs8 -topk8 -in "$here/rsa-pkcs8" -v2 aes-256-cbc -v2prf hmacWithSHA256 \
    -passout "pass:$PASSPHRASE" -out "$here/rsa-pkcs8-pbes2-sha256"
# PKCS#12 password-based encryption (PBES1), the scheme before PBES2.
"$libressl" pkcs8 -topk8 -in "$here/rsa-pkcs8" -v1 PBE-SHA1-RC4-128 -passout "pass:$PASSPHRASE" \
    -out "$here/rsa-pkcs8-pbes1"

# ECDSA from ssh-keygen, which (built against LibreSSL) writes explicit curve parameters.
"$keygen" -q -t ecdsa -b 256 -m PEM -N "" -C "" -f "$here/p256-sec1"
rm -f "$here/p256-sec1.pub"
public_key "$here/p256-sec1" p256
cp "$here/p256-sec1" "$here/p256-pkcs8"
"$keygen" -q -p -P "" -N "" -m PKCS8 -f "$here/p256-pkcs8" >/dev/null
"$keygen" -q -t ecdsa -b 384 -m PEM -N "" -C "" -f "$work/p384"
public_key "$work/p384" p384
"$libressl" ec -in "$work/p384" -aes256 -passout "pass:$PASSPHRASE" -out "$here/p384-sec1-aes256" 2>/dev/null
"$keygen" -q -t ecdsa -b 521 -m PKCS8 -N "" -C "" -f "$here/p521-pkcs8"
rm -f "$here/p521-pkcs8.pub"
public_key "$here/p521-pkcs8" p521

# ECDSA from openssl ecparam, which names the curve.
for curve in prime256v1 secp384r1 secp521r1; do
    "$libressl" ecparam -name "$curve" -genkey -noout -out "$here/named-$curve-sec1"
    public_key "$here/named-$curve-sec1" "named-$curve"
    "$libressl" pkcs8 -topk8 -nocrypt -in "$here/named-$curve-sec1" -out "$here/named-$curve-pkcs8"
done
"$libressl" pkcs8 -topk8 -in "$here/named-prime256v1-sec1" -v2 aes256 -passout "pass:$PASSPHRASE" \
    -out "$here/named-prime256v1-pkcs8-encrypted"
# Without -noout, ecparam writes an EC PARAMETERS block ahead of the key.
"$libressl" ecparam -name prime256v1 -genkey -out "$here/ec-parameters-sec1"
public_key "$here/ec-parameters-sec1" ec-parameters

# Ed25519 PKCS#8, encrypted; ssh-keygen cannot write or read it, so the
# public key is kept as the SubjectPublicKeyInfo DER, which ends with it.
"$OPENSSL3" genpkey -algorithm ed25519 -out "$work/ed25519"
"$OPENSSL3" pkcs8 -topk8 -in "$work/ed25519" -v2 aes-256-cbc -passout "pass:$PASSPHRASE" \
    -out "$here/ed25519-pkcs8-encrypted"
"$OPENSSL3" pkey -in "$work/ed25519" -pubout -outform DER -out "$here/ed25519.spki.der"
# The LibreSSL ssh-keygen of macOS cannot read a PKCS#8 Ed25519 key, so the
# OpenSSH public key the test bastions authorize is built from the last 32
# bytes of the SPKI, the raw public key (RFC 8410 section 4): the string
# "ssh-ed25519" and the string of that key (RFC 8709 section 4).
echo "ssh-ed25519 $({ printf '\000\000\000\013ssh-ed25519\000\000\000\040'; tail -c 32 "$here/ed25519.spki.der"; } | base64)" \
    > "$here/ed25519.pub"

chmod 0644 "$here"/*
chmod 0755 "$here/generate.sh"
