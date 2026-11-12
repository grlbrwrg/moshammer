#!/usr/bin/env bash
# Smoke test for the Moshammer local test server (docker/compose.yml).
#
# Brings the stack up (building the image if needed), waits for sshd and
# checks: fixed host keys, key login with both test keys, password auth,
# mosh-server 1.4.x, zellij, a `mosh-server new` bootstrap and tc netem.
#
# Usage: docker/smoke.sh [--down]
#   --down   tear the stack down when finished (pass or fail)
#
# Environment:
#   COMPOSE               compose command (default: auto-detect
#                         `docker compose`, then podman-compose, docker-compose)
#   MOSHAMMER_SSH_PORT    host SSH port           (default 2222)
#   MOSHAMMER_MOSH_PORTS  host=container UDP range (default 61001-61011)
#   SMOKE_SKIP_NETEM=1    skip the tc netem check
#
# Exits non-zero on the first failed check. Never prints the mosh session key.

set -euo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
COMPOSE_FILE="$DIR/compose.yml"
SSH_PORT="${MOSHAMMER_SSH_PORT:-2222}"
MOSH_PORTS="${MOSHAMMER_MOSH_PORTS:-61001-61011}"
MOSH_FIRST="${MOSH_PORTS%-*}"
MOSH_LAST="${MOSH_PORTS#*-}"
HOST=127.0.0.1
TEARDOWN=0

for arg in "$@"; do
  case "$arg" in
    --down) TEARDOWN=1 ;;
    -h|--help) sed -n '2,19p' "${BASH_SOURCE[0]}"; exit 0 ;;
    *) echo "unknown argument: $arg" >&2; exit 2 ;;
  esac
done

log()  { printf '[smoke] %s\n' "$*"; }
pass() { printf '[smoke] PASS  %s\n' "$*"; }
fail() { printf '[smoke] FAIL  %s\n' "$*" >&2; exit 1; }
mask_key() { sed -E 's/(MOSH CONNECT [0-9]+ )[A-Za-z0-9\/+]+/\1<key masked>/g'; }

# --- compose command -------------------------------------------------------
if [[ -n "${COMPOSE:-}" ]]; then
  read -r -a COMPOSE_CMD <<<"$COMPOSE"
elif docker compose version >/dev/null 2>&1; then
  COMPOSE_CMD=(docker compose)
elif command -v podman-compose >/dev/null 2>&1; then
  COMPOSE_CMD=(podman-compose)
elif command -v docker-compose >/dev/null 2>&1; then
  COMPOSE_CMD=(docker-compose)
else
  fail "no compose command found (set COMPOSE=...)"
fi
compose() { "${COMPOSE_CMD[@]}" -f "$COMPOSE_FILE" "$@"; }
log "compose: ${COMPOSE_CMD[*]}"

WORK="$(mktemp -d)"
cleanup() {
  rm -rf "$WORK"
  if [[ "$TEARDOWN" == 1 ]]; then
    log "tearing down"
    compose down >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

# --- bring it up -------------------------------------------------------------
log "building and starting (ssh :$SSH_PORT, mosh udp $MOSH_PORTS)"
if ! compose up -d --build >"$WORK/up.log" 2>&1; then
  tail -n 30 "$WORK/up.log" >&2
  if command -v ss >/dev/null 2>&1; then
    echo "--- host sockets already using the requested ports:" >&2
    ss -Hlntu 2>/dev/null | awk -v s="$SSH_PORT" -v a="$MOSH_FIRST" -v b="$MOSH_LAST" '
      { n = split($5, p, ":"); port = p[n] + 0
        if (($1 == "tcp" && port == s) || ($1 == "udp" && port >= a && port <= b)) print }' >&2
    echo "--- set MOSHAMMER_SSH_PORT / MOSHAMMER_MOSH_PORTS to free ports and retry" >&2
  fi
  fail "compose up"
fi
pass "stack is up"

# --- keys (git does not keep 0600, ssh insists on it) ----------------------
cp "$DIR/test-keys/tester_ed25519" "$DIR/test-keys/tester_ecdsa_p256" "$WORK/"
chmod 600 "$WORK/tester_ed25519" "$WORK/tester_ecdsa_p256"

SSH_OPTS=(-F /dev/null -p "$SSH_PORT"
  -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null
  -o LogLevel=ERROR -o ConnectTimeout=5)
ssh_key() { local key="$1"; shift
  ssh "${SSH_OPTS[@]}" -o BatchMode=yes -o IdentitiesOnly=yes -i "$WORK/$key" "tester@$HOST" "$@"; }

# --- wait for sshd -------------------------------------------------------------
log "waiting for sshd"
ok=0
for _ in $(seq 1 60); do
  if ssh-keyscan -T 2 -p "$SSH_PORT" -t ed25519,ecdsa "$HOST" >"$WORK/keyscan" 2>/dev/null \
     && [[ -s "$WORK/keyscan" ]]; then ok=1; break; fi
  sleep 1
done
[[ "$ok" == 1 ]] || fail "sshd did not answer on $HOST:$SSH_PORT within 60s"
pass "sshd answers on $HOST:$SSH_PORT"

# --- fixed host keys -------------------------------------------------------
for pub in ssh_host_ed25519_key.pub ssh_host_ecdsa_key.pub; do
  expected="$(awk '{print $1" "$2}' "$DIR/test-keys/host/$pub")"
  grep -qF "$expected" "$WORK/keyscan" || fail "host key $pub does not match the committed one"
  pass "host key $(ssh-keygen -lf "$DIR/test-keys/host/$pub" | awk '{print $2" "$NF}')"
done

# --- key logins ------------------------------------------------------------------
for key in tester_ed25519 tester_ecdsa_p256; do
  ssh_key "$key" true || fail "key login with $key"
  pass "key login with $key"
done

# --- password auth ----------------------------------------------------------------
methods="$(ssh "${SSH_OPTS[@]}" -v -o BatchMode=yes -o PreferredAuthentications=none \
  -o PubkeyAuthentication=no "tester@$HOST" true 2>&1 | grep -m1 'Authentications that can continue' || true)"
[[ "$methods" == *password* ]] || fail "server does not offer password auth ($methods)"
if command -v sshpass >/dev/null 2>&1; then
  SSHPASS=tester sshpass -e ssh "${SSH_OPTS[@]}" -o PreferredAuthentications=password \
    -o PubkeyAuthentication=no "tester@$HOST" true || fail "password login"
  pass "password login (tester/tester)"
else
  pass "password auth offered (install sshpass to test a real password login)"
fi

# --- versions ------------------------------------------------------------------
mosh_ver="$(ssh_key tester_ed25519 'mosh-server --version 2>&1 | head -n1')" || fail "mosh-server --version"
[[ "$mosh_ver" =~ mosh\ 1\.4\. ]] || fail "mosh-server is not 1.4.x: $mosh_ver"
pass "mosh-server: $mosh_ver"

zellij_ver="$(ssh_key tester_ed25519 'zellij --version')" || fail "zellij --version"
pass "zellij: $zellij_ver"

# --- mosh bootstrap ----------------------------------------------------------------
log "running mosh-server new -s -c 256 -p $MOSH_FIRST:$MOSH_LAST -l LANG=C.UTF-8"
if ! timeout 30 ssh "${SSH_OPTS[@]}" -o BatchMode=yes -o IdentitiesOnly=yes -i "$WORK/tester_ed25519" \
     "tester@$HOST" "mosh-server new -s -c 256 -p $MOSH_FIRST:$MOSH_LAST -l LANG=C.UTF-8" \
     >"$WORK/mosh.out" 2>&1; then
  mask_key <"$WORK/mosh.out" >&2
  fail "mosh-server new"
fi
connect="$(tr -d '\r' <"$WORK/mosh.out" | grep -E '^MOSH CONNECT [0-9]+ [A-Za-z0-9/+]{22}$' || true)"
if [[ -z "$connect" ]]; then
  mask_key <"$WORK/mosh.out" >&2
  fail "no 'MOSH CONNECT <port> <key>' line"
fi
mosh_port="$(awk '{print $3}' <<<"$connect")"
(( mosh_port >= MOSH_FIRST && mosh_port <= MOSH_LAST )) || fail "mosh port $mosh_port outside $MOSH_PORTS"
pass "$(mask_key <<<"$connect")"
mosh_pid="$(tr -d '\r' <"$WORK/mosh.out" | sed -nE 's/.*detached, pid = ([0-9]+).*/\1/p' | head -n1)"
if [[ -n "$mosh_pid" ]]; then
  ssh_key tester_ed25519 "kill $mosh_pid" || log "warning: could not stop mosh-server pid $mosh_pid"
fi

# --- tc netem (NET_ADMIN) ------------------------------------------------------
if [[ "${SMOKE_SKIP_NETEM:-0}" == 1 ]]; then
  log "skipping netem check (SMOKE_SKIP_NETEM=1)"
else
  netem_cmd='dev=$(ip -o route show default | awk "{print \$5; exit}");
    tc qdisc add dev "$dev" root netem loss 1% delay 5ms &&
    tc qdisc show dev "$dev" | grep -q netem &&
    tc qdisc del dev "$dev" root && echo "$dev"'
  if ! dev="$(compose exec -T testserver sh -c "$netem_cmd" 2>"$WORK/netem.err")"; then
    cat "$WORK/netem.err" >&2
    fail "tc netem inside the container (NET_ADMIN / sch_netem). Set SMOKE_SKIP_NETEM=1 to skip"
  fi
  pass "tc netem add/del on $(tail -n1 <<<"$dev")"
fi

log "all checks passed"
if command -v mosh >/dev/null 2>&1; then
  cat <<EOF
[smoke] manual Mosh session (optional, interactive):
  chmod 600 docker/test-keys/tester_ed25519
  mosh --ssh="ssh -F /dev/null -p $SSH_PORT -i docker/test-keys/tester_ed25519 -o IdentitiesOnly=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null" \\
       -p $MOSH_FIRST:$MOSH_LAST tester@$HOST
EOF
fi
