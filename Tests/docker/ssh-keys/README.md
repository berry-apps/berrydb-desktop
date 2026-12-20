# SSH test host keys

Throwaway host keys for the public-key bastions of `../compose.yml`
(`ssh-keys`, `ssh-ecdsa-host`, `ssh-rsa-host`, the three `ssh-jump-*`
servers of the jump host route, `ssh-rekey` and `ssh-old-openssh`). They
are published on purpose and protect nothing: these bastions exist for the
length of a test run. `ssh-keys`, `ssh-ecdsa-host`, `ssh-rsa-host`,
`ssh-jump-edge`, `ssh-rekey` and `ssh-old-openssh` are published on
127.0.0.1 only. `ssh-jump-inner` and
`ssh-jump-target` publish no port and are reachable only on their Docker
networks: `ssh-jump-inner` on `jump-edge-net` and `jump-inner-net`,
`ssh-jump-target` only on `jump-inner-net`. `ssh-rekey` is also on
`jump-edge-net`, so a route through `ssh-jump-edge` reaches it. Never use
them anywhere else. Every file carries the comment
`berrydb-test-host-key-not-secret`.

## Contents

- `host/`: the host keys the bastions offer. `provision.sh` installs the ones
  each service names, so the fingerprints are the same on every run.
- `provision.sh`: the bastions' entrypoint. It also authorizes the client
  keys, which are the BerryTunnel key fixtures:
  `Packages/BerryTunnel/Tests/Fixtures/OpenSSHKeys` and `PEMKeys`, each with
  its own `generate.sh`. Every public key there goes into the bastions'
  `authorized_keys`. The password bastions (`sshd` of `../compose.yml` and
  `tls-bastion` of `../tls-tunnel/compose.yml`) run it as
  `provision.sh password`: they get the same sshd settings, but no fixed
  host key and no authorized key, so their host keys are new on every start.
  With `REKEY_LIMIT` set in its environment, as `ssh-rekey` sets it, the
  bastion also gets that `RekeyLimit`.
- `../ssh-old-openssh/start.sh`: the entrypoint of `ssh-old-openssh`, an
  sshd of OpenSSH 6.6.1p1, older than 7.2, which accepts an RSA key's
  sign-in only with a SHA-1 `ssh-rsa` signature. It installs
  `ssh_host_rsa_key` and authorizes the same client keys as `provision.sh`,
  but writes an sshd configuration of its own, since that sshd reads
  neither `PerSourcePenalties` nor an `sshd_config.d` directory. Its image
  is built from the official `ubuntu:14.04` image and the official Ubuntu
  archive (`../ssh-old-openssh/Dockerfile`).

Host key fingerprints, as `ssh-keygen -lf host/<key>.pub` prints them.
`Packages/BerryTunnel/Tests/SSHPublicKeyTunnelTests.swift` checks that
`KnownHostsStore` records exactly these strings for the ed25519 and ECDSA
keys. The in-process SSH client cannot use an RSA host key, so the RSA
fingerprint is checked by `SystemSSHBastionTests.swift`, which connects
through the system ssh.

| Key | Fingerprint |
|---|---|
| `ssh_host_ed25519_key` | `SHA256:3ElirzsmfOTDvg4Zlnwa5NvYlVCWE6srOd1em9eawXE` |
| `ssh_host_ecdsa_key` (P-256) | `SHA256:TX14fvMYVfC0ifhqdm9Nm+GqK4QQyW4e4X6Wee6OtBc` |
| `ssh_host_rsa_key` (3072 bits) | `SHA256:XsON40g7tZnGYaNrrEQpbVDhSQu+Q11HRd1OXNsSu9M` |

## How the keys were made

With `ssh-keygen` from OpenSSH 10.6p1:

```sh
ssh-keygen -q -t ed25519 -N '' -C berrydb-test-host-key-not-secret -f host/ssh_host_ed25519_key
ssh-keygen -q -t ecdsa -b 256 -N '' -C berrydb-test-host-key-not-secret -f host/ssh_host_ecdsa_key
ssh-keygen -q -t rsa -b 3072 -N '' -C berrydb-test-host-key-not-secret -f host/ssh_host_rsa_key
```

None of them ends in `.pem` or `.key`: the repository ignores those names so
that a real key is never committed by accident. Replacing a key changes its
fingerprint, so the table above and the constants in the test must change
with it.
