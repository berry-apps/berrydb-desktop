#!/bin/sh
# Entrypoint of `ssh-old-openssh` of ../compose.yml. Installs the fixed RSA
# host key of ../ssh-keys and authorizes the public keys of the BerryTunnel
# key fixtures, as ../ssh-keys/provision.sh does for the other public-key
# bastions, then runs sshd in the foreground with a configuration of its
# own: OpenSSH 6.6.1p1 knows neither PerSourcePenalties nor the
# sshd_config.d directory that provision.sh writes.
set -eu

install -m 0600 /fixtures/host/ssh_host_rsa_key /etc/ssh/ssh_host_rsa_key
install -m 0644 /fixtures/host/ssh_host_rsa_key.pub /etc/ssh/ssh_host_rsa_key.pub
install -d -m 0700 -o berry -g berry /home/berry/.ssh
cat /client-keys/OpenSSHKeys/*/key.pub /client-keys/PEMKeys/*.pub > /home/berry/.ssh/authorized_keys
chown berry:berry /home/berry/.ssh/authorized_keys
chmod 0600 /home/berry/.ssh/authorized_keys

# The account's password is `*`, not the `!` useradd leaves: without PAM,
# sshd refuses an account whose password starts with `!` as locked
# (allowed_user() in auth.c of OpenSSH 6.6p1; this image logged "User berry
# not allowed because account is locked"). MaxStartups is raised for the
# reason ../ssh-keys/provision.sh gives: the healthcheck connects every two
# seconds without signing in.
cat > /etc/ssh/sshd_config <<'CONFIG'
Port 22
Protocol 2
HostKey /etc/ssh/ssh_host_rsa_key
UsePrivilegeSeparation yes
PubkeyAuthentication yes
PasswordAuthentication no
ChallengeResponseAuthentication no
UsePAM no
AllowTcpForwarding yes
MaxStartups 100
CONFIG

exec /usr/sbin/sshd -D -e
