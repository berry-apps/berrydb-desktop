# SSH tunnels

BerryDB runs SSH tunnels in-process on Apple's SwiftNIO SSH, so no external terminal session is needed. It signs in with a password, a private key, a certificate or a key of your SSH agent, and with an answer to what the server asks. A route on which every server signs in with a key, and one of them with an RSA key, a certificate or a key of your agent, starts on the macOS system `ssh`. When a server also wants a password or a one-time code, BerryDB signs in again in-process, and starts there until you quit; an agent that asks you to agree asks twice that first time. A route with a server that shares no algorithm with SwiftNIO SSH (such as a server with only an RSA host key), or that is trusted with its RSA host key, can run on the system `ssh` only, where no server can use a password or a one-time code.

## Keys

OpenSSH or PEM (PKCS#1, SEC1, PKCS#8) private keys, with or without a passphrase; hardware security keys (FIDO) are not supported. BerryDB decrypts each key itself; the system `ssh` gets only the signatures it asks BerryDB for.

## Asked while connecting

BerryDB asks for an SSH password or a key passphrase that is not saved, or that turned out to be wrong, and names the server and the key file. A password the server refuses is tried once. A connection can be set to ask every time; then nothing is kept in the Keychain, and one that drops waits until you sign in again. Work without a window, such as MCP reads, fails with a message instead. What a server asks by itself, such as for a one-time code, is shown as it asks it, and the answer is never saved.

## Certificates

Next to a private key file you can choose the OpenSSH certificate your company signed for it; BerryDB suggests one named like `id_ed25519-cert.pub` beside the key and shows its identity, user names, signing authority and end. The file is read again for each sign-in, so a renewed certificate is used by itself. An expired, missing or wrong certificate stops the connection with a message that names the file; BerryDB does not sign in with the plain key instead. Certificates in an agent are not supported.

## SSH agent

The SSH host and each jump host can sign in with a key that stays in your `ssh-agent`, chosen from its list by name, type and fingerprint. BerryDB asks the agent for the sign-in signature of that one key, with SHA-2 for RSA, and forwards the agent to no server. The App Store version cannot reach an agent and does not offer the choice.

## SSH config file

A connection can take its SSH server from a `Host` in `~/.ssh/config`: address, port, user, key file, certificate and `ProxyJump`, with `Include`, patterns and `Match` read as OpenSSH 10.6 reads them. BerryDB reads the file again for each connection, never changes it, and never starts a program named in it: `ProxyCommand` and `Match exec` stop the connection with the line they stand on where they would decide it. Settings that BerryDB does not use are listed in the connection's SSH tab. In the App Store version you allow access to the `~/.ssh` folder once.

## Jump hosts

A tunnel can pass through jump hosts before the SSH host (like OpenSSH's `ProxyJump`). Each server signs in with its own password or private key, and an error names the server it came from whenever the message identifies one. A route on the system `ssh` takes at most 15 jump hosts; the in-process engine sets no limit.

## Host keys

Before BerryDB signs in to a server it has not seen, it shows the server's address, key type and SHA-256 fingerprint and asks. Nothing but the key exchange happens before that. A connection can be set to trust new servers without asking; a changed key is always asked about, with the trusted and the new fingerprint. On a route through the system `ssh`, BerryDB can ask about a changed key only when the output of `ssh` identifies the server and its new key. Test Connection asks the same questions. Work without a window, such as MCP reads, never accepts a new or a changed key. Settings → SSH lists the trusted servers, removes one, and exports the list in the format of `known_hosts`. A removed server is asked about again, whatever the connection's setting or your own `known_hosts` says. If you allow it there, BerryDB also reads your own `known_hosts`, never writes it, trusts a server listed with the same key, asks about one that is listed only with a key of another type and names that key, and refuses a key marked `@revoked`.

## Outdated algorithms

An algorithm the system `ssh` no longer offers by default (an `ssh-rsa` host key signature, SHA-1 Diffie-Hellman key exchange, a CBC cipher, or signing in with an RSA key by a SHA-1 `ssh-rsa` signature) is used only for a server that offers nothing else, and BerryDB asks before using each outdated algorithm a server needs; the consent can be revoked in the connection's SSH settings. SHA-1 sign-in, asked about as `ssh-rsa sign-in`, is a question of its own: allowing the `ssh-rsa` host key does not allow it. Only a server that accepts no SHA-2 RSA signature, such as one older than OpenSSH 7.2, needs it.

## Key exchanges the server starts

An SSH server may start a new key exchange at any time after the sign-in (RFC 4253, section 9, recommends one after each gigabyte or each hour, and OpenSSH's `RekeyLimit` sets when its server does). Tunnels on both engines carry on through it, and the data in flight is neither lost nor reordered.

## Reconnecting

When the SSH connection drops, tabs and staged edits stay, and BerryDB signs in again by itself, also after sleep or a change of network. A statement that was running is never sent again. A COMMIT without an answer is reported as not known to be saved. A changed host key, a refused sign-in, or one that needs you, such as for a password that is not saved or an agent that asks, stops the tries at once; ten minutes without an answer stop them until the Mac wakes or changes networks. On the system `ssh` it can take about a minute after a wake until a dead connection is noticed. Connections through the same servers share one SSH connection, so a second database behind them opens without another sign-in. On the system `ssh` this needs OpenSSH 10.3 to 10.6 (`ssh -V`), and in the first minute after a wake or a change of network such a database signs in by itself; with any other version only connections to the same database server share one.
