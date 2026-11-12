# Getting started

## 1. Add a host

**+** on the home screen: a name, the host, the port (22 unless you changed it) and your
user name on that host. Choose how to sign in: with a key (recommended) or a password.

## 2. Set up a key

Open the Keys screen (🔑): generate a key on the phone (Ed25519, or P-256 held in the Secure Enclave) or import one in
OpenSSH format. Copy its public key and append it to `~/.ssh/authorized_keys` on the host.
The private key stays in the iPhone's Keychain.

RSA keys are not supported, neither as your key nor as a host key. A host that only offers
an RSA host key needs an Ed25519 or ECDSA one (`ssh-keygen -A` creates the missing ones).

## 3. Connect

The first connection shows the host's key fingerprint. Compare it with the host
(`ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub`) and accept. From then on a different
key stops the connection: that is either a reinstalled host or someone in between. Remove
the old entry under Settings › Known hosts only when you know why it changed.

## 4. Mosh

SSH connections end when the phone changes network or iOS suspends the app. Mosh sessions
do not. To use Mosh for a host, switch its transport to Mosh. On the host you need:

- `mosh-server` installed (the `mosh` package of your distribution);
- UDP reachable from the phone, by default one port in 60000–61000 per session. Behind a
  firewall, open a small range and enter the same range in the host's Mosh settings
  (`udp_port_range`);
- a UTF-8 locale.

The app signs in over SSH, starts `mosh-server`, and continues over UDP. If Mosh cannot be
started or UDP does not get through, the session falls back to SSH and says so.

A "Resuming…" chip after you return to the app means the session is being picked up again;
it normally disappears within a moment.

## 5. Zellij and coding agents

Give the host a startup command such as `zellij attach -c main`: every connection lands in
the same Zellij session, and whatever runs there keeps running while the phone is away. The
default key bar and gestures send Zellij's default key bindings; if you changed yours, edit
the named bindings under `[zellij_actions]` in the config.

For a coding agent, run it in a Zellij pane and use the key bar for the keys a phone
keyboard lacks (Esc, Ctrl, arrows, Tab). The microphone button dictates a prompt.

## 6. Make it yours

Everything is in `config.toml`: key bars, gestures, scroll behaviour, the terminal menu and
themes. Change it in Settings, edit the file in the Files app, or keep it in sync with a
file on a host and let an agent edit it there. Reference: [`config.md`](config.md).
