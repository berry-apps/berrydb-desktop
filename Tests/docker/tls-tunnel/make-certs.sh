#!/bin/sh
# Generates a throwaway CA and one server certificate per service of
# compose.yml into the directory given as the only argument. Each
# certificate's subjectAltName is the compose service name and nothing
# else, so a connection checked against any other name, 127.0.0.1
# included, must fail.
set -eu
out=${1:?usage: make-certs.sh <output-directory>}
mkdir -p "$out"
cd "$out"

openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=BerryDB test CA" \
    -keyout ca.key -out ca.pem 2>/dev/null

for name in postgres mysql valkey; do
    openssl req -newkey rsa:2048 -nodes -subj "/CN=$name" \
        -keyout "$name.key" -out "$name.csr" 2>/dev/null
    printf 'subjectAltName=DNS:%s\nextendedKeyUsage=serverAuth\n' "$name" > "$name.ext"
    openssl x509 -req -in "$name.csr" -CA ca.pem -CAkey ca.key -CAcreateserial \
        -days 2 -extfile "$name.ext" -out "$name.pem" 2>/dev/null
    rm "$name.csr" "$name.ext"
done
# The servers read their keys as a non-root user from a read-only mount.
chmod 0644 ./*.key ./*.pem
