# Moshammer test server

A throwaway container for SSH and Mosh interop tests, from Linux and from the
iPhone on the LAN:

- Debian 13 (trixie) with OpenSSH 10.0, **mosh-server 1.4.0** (Debian package),
  **zellij 0.45.1** (official release binary, pinned and checksum-verified in
  the `Dockerfile`), `iproute2` (`tc`), `ncurses-term`.
- User `tester` with two fixed authorized keys and password auth.
- Fixed host keys, so fingerprints stay the same across rebuilds.

> ⚠️ **Test only.** The keys in `test-keys/` are committed and therefore public,
> and the password is `tester`. The ports bind on all interfaces. Run it only on
> a trusted network and stop it when you are done. See
> [`test-keys/README.md`](test-keys/README.md).

## Start / stop

From the repo root:

```sh
# Docker (Docker Desktop, GitHub Actions ubuntu runners)
docker compose -f docker/compose.yml up -d --build
docker compose -f docker/compose.yml down

# Podman (this dev box; `docker` is a podman shim here)
podman-compose -f docker/compose.yml up -d --build
podman-compose -f docker/compose.yml down
```

`down` removes the container but keeps the built image cached
(`moshammer-testserver:local`).

### Demo content for screenshots

`docker/screenshots.sh` puts an invented project and a Zellij layout into the running
server, for the shots in [`docs/screenshots/README.md`](../docs/screenshots/README.md). It
installs python3, pytest and git in the container; `down` removes all of it.

### Smoke test

```sh
docker/smoke.sh            # bring up, check, leave running
docker/smoke.sh --down     # bring up, check, tear down
COMPOSE=podman-compose docker/smoke.sh
```

It checks: sshd answers, both host keys match the committed ones, key login
with each test key, password login (or that password auth is offered, if
`sshpass` is missing), `mosh-server --version` is 1.4.x, `zellij --version`,
that `mosh-server new -s -c 256 -p <range> -l LANG=C.UTF-8` prints a
`MOSH CONNECT <port> <key>` line with a port in range (the key is masked in the
output), and that `tc ... netem` works in the container. It exits non-zero on
the first failure.

## Ports

| Host port | Container | Use |
|---|---|---|
| `2222/tcp` | `22/tcp` | SSH |
| `61001-61011/udp` | `61001-61011/udp` (1:1) | Mosh |

The UDP range is mapped 1:1 because `mosh-server` reports its own port in
`MOSH CONNECT` and the client connects straight to it. **Always start the server
with a port range inside the mapping**, e.g.

```sh
mosh-server new -s -c 256 -p 61001:61011 -l LANG=C.UTF-8
```

Without `-p`, mosh-server picks a port from 60001–60999, and anything outside 61001–61011
is unreachable. The range allows 11 concurrent sessions; tests should kill their
`mosh-server` when done (`kill <pid>` from the `detached, pid = N` line, or
`pkill -u tester mosh-server` via `docker exec`).

Both can be overridden with environment variables (used by `compose.yml` and
`smoke.sh` alike):

```sh
MOSHAMMER_SSH_PORT=2223 MOSHAMMER_MOSH_PORTS=61001-61011 docker/smoke.sh
# then: mosh-server new -p 61001:61011 ...
```

**Port clash with host mosh sessions.** If the host itself runs `mosh-server`
(for example, you are logged in to the dev box over Mosh), those sessions hold
ports from 60001 upward, and `up` fails with "address already in use". Pick a
free range with `MOSHAMMER_MOSH_PORTS`, e.g. `61001-61011`. `smoke.sh` lists the
conflicting sockets when `up` fails.

## Credentials

| What | Value |
|---|---|
| User | `tester` |
| Password | `tester` (password auth is on, to test the password fallback) |
| Keys | `test-keys/tester_ed25519`, `test-keys/tester_ecdsa_p256` (no passphrase) |
| Host keys | `test-keys/host/` — fingerprints in `test-keys/README.md` |

Root login is disabled; only `tester` may log in. SSH sessions get
`LANG=C.UTF-8` (via `/etc/default/locale`), and sshd accepts `LANG`/`LC_*`
from the client.

From Linux (copy the key and `chmod 600` it first, since git does not keep the
permissions):

```sh
install -m 600 docker/test-keys/tester_ed25519 /tmp/moshammer_test_key
ssh -p 2222 -i /tmp/moshammer_test_key -o IdentitiesOnly=yes \
    -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null tester@127.0.0.1

mosh --ssh="ssh -p 2222 -i /tmp/moshammer_test_key -o IdentitiesOnly=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null" \
     -p 61001:61011 tester@127.0.0.1
```

## From the iPhone (LAN)

The ports bind on all host interfaces (`0.0.0.0`), so the phone can reach the
container through the dev box's LAN address:

1. Find the dev box address: `ip -4 addr show` (e.g. `192.168.x.y`).
2. In the app, add a host: that address, port `2222`, user `tester`, and either
   password `tester` or a key. To test with the phone's own key, append its
   public key inside the running container:
   `docker exec -i -u tester moshammer-testserver sh -c 'cat >> ~/.ssh/authorized_keys' < phone_key.pub`
   (lost on `down`; add it to the `Dockerfile` only if it is a throwaway key).
3. For Mosh, the app must send `mosh-server new ... -p 61001:61011` (or the
   overridden range), and UDP 61001–61011 must be reachable.
4. The firewall must allow the ports. Fedora Workstation's default zone already
   allows 1025–65535 TCP/UDP. Elsewhere, open `2222/tcp` and `61001-61011/udp`.

## Packet loss / latency with `tc netem`

The container has `CAP_NET_ADMIN` (`cap_add: [NET_ADMIN]`), so tests can shape
the container's traffic without touching the host:

```sh
docker exec moshammer-testserver tc qdisc add dev eth0 root netem loss 20% delay 100ms
docker exec moshammer-testserver tc qdisc change dev eth0 root netem loss 50%
docker exec moshammer-testserver tc qdisc del dev eth0 root
```

This only affects egress from the container (server → client); add a second
rule on the client side if both directions matter. It needs the host kernel's
`sch_netem` module; this works under rootless Podman 5.8 on Fedora 44 (verified
by `smoke.sh`). If a host lacks the module, run with `SMOKE_SKIP_NETEM=1`.

## Notes and limitations

- **Rootless Podman**: everything above works rootless on this dev box
  (verified: SSH via `127.0.0.1` and via the LAN address, a real `mosh` session
  over the forwarded UDP range, and `tc netem`). The port forwarder rewrites
  source addresses, so `mosh-server` and sshd see the forwarder, not the real
  client address. Roaming through the forwarder (client address change
  mid-session) is not yet verified; if it misbehaves, run the roaming test with
  rootful Docker (e.g. on CI) instead.
- There is no `xterm-ghostty` terminfo entry in Debian's `ncurses-term`; use
  `TERM=xterm-256color` against this server.
- The image runs `tini` as PID 1 so detached `mosh-server` processes are reaped.

**Rootless podman note:** `tc netem` on `eth0` has no effect here, because the port forwarder reaches mosh-server over `lo` inside the container. Apply netem to `lo` and the default-route device instead (the MoshKit interop test does this).
