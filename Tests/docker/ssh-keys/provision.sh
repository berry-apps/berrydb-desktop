#!/bin/sh
# Entrypoint of every SSH bastion of ../compose.yml and
# ../tls-tunnel/compose.yml. Prepares /config, then hands over to the
# image's own /init.
#
#   provision.sh <type>...   Public-key bastion. Installs the fixed host keys
#                            named (ed25519, ecdsa, rsa) and authorizes the
#                            public keys of the BerryTunnel key fixtures that
#                            compose mounts at /client-keys.
#   provision.sh password    Password bastion (`sshd`, `tls-bastion`). Installs
#                            no host key and authorizes no key: the image's
#                            init script generates new host keys on every
#                            start, which KnownHostsConnectionTests expects
#                            (it learns the key through a first connect), and
#                            signs the user in with USER_PASSWORD.
#
# Both kinds get the sshd settings below, so no Docker mod is needed to
# enable TCP forwarding: a mod is downloaded, unpinned, on every start, and
# sshd may not listen yet when compose reports the container as started.
#
# REKEY_LIMIT, when set, becomes the server's RekeyLimit (sshd_config(5)),
# so a short transfer runs through many key exchanges the server starts.
#
# The image's init script runs `ssh-keygen -A` only when
# /config/ssh_host_keys does not exist, and its sshd service passes `-h` for
# every /config/ssh_host_keys/ssh_host_*_key, so a host key installed here is
# the only one the server offers. It writes /config/.ssh/authorized_keys
# only when the file is missing, and includes
# /config/sshd/sshd_config.d/*.conf ahead of its own settings when that
# directory exists, where the first value of a keyword wins (sshd_config(5)).
# Verified against lscr.io/linuxserver/openssh-server at the digest pinned in
# ../compose.yml (OpenSSH 10.3p1).
#
# The keys are copied, not bind-mounted into place, because git does not
# keep the 0600 mode a private host key needs, and the init script hands
# /config to the login user, as whom sshd runs.
set -eu

[ "$#" -gt 0 ] || { echo "provision.sh: name at least one host key type, or password" >&2; exit 2; }

if [ "$*" = password ]; then
    # /config/ssh_host_keys must stay absent, or the init script would skip
    # `ssh-keygen -A` and sshd would start without a host key.
    mkdir -p /config/sshd/sshd_config.d
else
    mkdir -p /config/ssh_host_keys /config/.ssh /config/sshd/sshd_config.d
    for type in "$@"; do
        case "$type" in
            ed25519|ecdsa|rsa) ;;
            *) echo "provision.sh: unknown host key type $type" >&2; exit 2 ;;
        esac
        install -m 0600 "/fixtures/host/ssh_host_${type}_key" /config/ssh_host_keys/
        install -m 0644 "/fixtures/host/ssh_host_${type}_key.pub" /config/ssh_host_keys/
    done
    # OpenSSHKeys/<type>/key.pub belongs to every private key of that
    # directory and of OpenSSHKeys/pem; PEMKeys/<name>.pub to every file of
    # PEMKeys whose name starts with <name>-.
    cat /client-keys/OpenSSHKeys/*/key.pub /client-keys/PEMKeys/*.pub > /config/.ssh/authorized_keys
fi
# The image's sshd_config sets AllowTcpForwarding no; the tunnel needs
# direct-tcpip channels.
#
# The suites run their cases in parallel, and some connections end without
# signing in on purpose: a rejected key, a client with every authentication
# method turned off, or a greeting read through the tunnel. The compose
# healthchecks also open a connection every two seconds without signing in:
# `nc -z` of the public-key bastions closes it at once, the banner check of
# `sshd` and `tls-bastion` closes it after the server's greeting. With the
# default PerSourcePenalties, sshd then refuses the next connections from the
# same address for a few seconds, which showed up as "Not allowed at this
# time" read through a tunnel; MaxStartups would likewise drop connections
# beyond ten unauthenticated ones at a time (sshd_config(5)). Neither limit
# is under test here.
cat > /config/sshd/sshd_config.d/test-bastion.conf <<'EOF'
AllowTcpForwarding yes
PerSourcePenalties no
MaxStartups 100
EOF
if [ -n "${REKEY_LIMIT:-}" ]; then
    echo "RekeyLimit $REKEY_LIMIT" >> /config/sshd/sshd_config.d/test-bastion.conf
fi

exec /init
