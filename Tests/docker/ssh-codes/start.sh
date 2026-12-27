#!/bin/sh
# Entrypoint of `ssh-codes` in ../compose.yml: an sshd that wants a key and
# then an answer (sshd_config(5), AuthenticationMethods). PAM asks for the
# account's password through keyboard-interactive (RFC 4256), which takes the
# same way as a one-time code and needs no other package.
#
# The image's own init runs sshd as the login user, which cannot check a
# password through PAM, so sshd is started here as root.
set -eu

adduser -D -s /bin/sh berry
echo 'berry:berrypass' | chpasswd
install -d -m 0700 -o berry -g berry /home/berry/.ssh
cat /client-keys/OpenSSHKeys/*/key.pub > /home/berry/.ssh/authorized_keys
chown berry:berry /home/berry/.ssh/authorized_keys
chmod 0600 /home/berry/.ssh/authorized_keys
install -m 0600 /fixtures/host/ssh_host_ed25519_key /etc/ssh/ssh_host_ed25519_key

cat > /etc/pam.d/sshd <<'PAM'
auth     required pam_unix.so
account  required pam_unix.so
session  required pam_permit.so
PAM

# MaxStartups and PerSourcePenalties: see ../ssh-keys/provision.sh.
cat > /etc/ssh/sshd_codes <<'CONFIG'
Port 2222
HostKey /etc/ssh/ssh_host_ed25519_key
UsePAM yes
PasswordAuthentication no
KbdInteractiveAuthentication yes
AuthenticationMethods publickey,keyboard-interactive
AllowTcpForwarding yes
PerSourcePenalties no
MaxStartups 100
CONFIG

# Alpine installs the build with PAM under a name of its own.
mkdir -p /run/sshd
exec "$(command -v sshd.pam || command -v sshd)" -D -e -f /etc/ssh/sshd_codes
