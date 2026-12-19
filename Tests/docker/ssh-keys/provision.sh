#!/bin/sh
# Entrypoint of the public-key bastions of ../compose.yml. Installs the
# fixed host keys named by the arguments (ed25519, ecdsa, rsa), authorizes
# the public keys of the BerryTunnel key fixtures that compose mounts at
# /client-keys, then hands over to the image's own /init.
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

[ "$#" -gt 0 ] || { echo "provision.sh: name at least one host key type" >&2; exit 2; }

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
# The image's sshd_config sets AllowTcpForwarding no; the tunnel needs
# direct-tcpip channels.
#
# The suites run their cases in parallel, and some connections end without
# signing in on purpose: a rejected key, or a greeting read through the
# tunnel. With the default PerSourcePenalties, sshd then refuses the next
# connections from the same address for a few seconds, which showed up as
# "Not allowed at this time" read through a tunnel; MaxStartups would
# likewise drop connections beyond ten unauthenticated ones at a time
# (sshd_config(5)). Neither limit is under test here.
cat > /config/sshd/sshd_config.d/test-bastion.conf <<'EOF'
AllowTcpForwarding yes
PerSourcePenalties no
MaxStartups 100
EOF

exec /init
