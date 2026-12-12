#!/usr/bin/env bash
# Puts demo content into the running test server, for the screenshots in
# docs/screenshots/README.md. TEST ONLY, like the server itself.
#
#   docker/screenshots.sh            # seed (again); keeps nothing of an earlier run
#   DOCKER=podman docker/screenshots.sh
#
# What it sets up for the user `tester`:
# - ~/src/tidewatch: a small invented Python project (a toy tide table) with tests and a
#   short git history, written by "Demo <demo@example.com>";
# - a Zellij layout `demo` (tabs: agent, tests, git) used for every new Zellij session,
#   without Zellij's tips and release notes;
# - a short prompt: tester@demo:~/src/tidewatch$
# It installs python3, pytest and git in the container (from Debian's mirrors).
# Running Zellij sessions are ended, so the next connection starts from the layout.
set -euo pipefail

DOCKER=${DOCKER:-docker}
CONTAINER=${MOSHAMMER_CONTAINER:-moshammer-testserver}

if ! "$DOCKER" exec "$CONTAINER" true 2>/dev/null; then
    echo "The test server is not running. Start it first:" >&2
    echo "  docker compose -f docker/compose.yml up -d --build" >&2
    exit 1
fi

echo "Installing python3, pytest and git in the container…"
"$DOCKER" exec -u root "$CONTAINER" bash -c '
    set -e
    if ! command -v git >/dev/null || ! python3 -m pytest --version >/dev/null 2>&1; then
        apt-get update -qq
        DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends \
            python3 python3-pytest git >/dev/null
    fi'

echo "Writing the demo project and the Zellij layout…"
"$DOCKER" exec -i -u tester -w /home/tester "$CONTAINER" bash -s <<'SEED'
set -euo pipefail
zellij kill-all-sessions --yes >/dev/null 2>&1 || true
zellij delete-all-sessions --yes --force >/dev/null 2>&1 || true
rm -rf ~/src/tidewatch
mkdir -p ~/src/tidewatch/tidewatch ~/src/tidewatch/tests ~/.config/zellij/layouts
cd ~/src/tidewatch

# --- Prompt -----------------------------------------------------------------
sed -i '/# moshammer-demo/d' ~/.bashrc
cat >> ~/.bashrc <<'EOF'
PS1='\[\e[1;32m\]\u@demo\[\e[0m\]:\[\e[1;34m\]\w\[\e[0m\]\$ ' # moshammer-demo
cd ~/src/tidewatch 2>/dev/null || true # moshammer-demo
EOF

# --- Zellij -----------------------------------------------------------------
cat > ~/.config/zellij/config.kdl <<'EOF'
// Demo configuration for screenshots (docker/screenshots.sh).
default_layout "demo"
show_startup_tips false
show_release_notes false
EOF
cat > ~/.config/zellij/layouts/demo.kdl <<'EOF'
layout {
    default_tab_template {
        pane size=1 borderless=true {
            plugin location="zellij:tab-bar"
        }
        children
        pane size=2 borderless=true {
            plugin location="zellij:status-bar"
        }
    }
    tab name="agent" focus=true cwd="/home/tester/src/tidewatch" {
        pane
    }
    tab name="tests" cwd="/home/tester/src/tidewatch" {
        pane command="bash" {
            args "-ic" "python3 -m pytest -q --color=yes; python3 -m tidewatch --hours 12; exec bash -i"
        }
    }
    tab name="git" cwd="/home/tester/src/tidewatch" {
        pane command="bash" {
            args "-ic" "git log --graph --oneline --decorate --all --color=always; git status -sb; exec bash -i"
        }
    }
}
EOF

# --- The project ------------------------------------------------------------
export GIT_AUTHOR_NAME=Demo GIT_AUTHOR_EMAIL=demo@example.com
export GIT_COMMITTER_NAME=Demo GIT_COMMITTER_EMAIL=demo@example.com
git init -q -b main
commit() {
    export GIT_AUTHOR_DATE="$1" GIT_COMMITTER_DATE="$1"
    git add -A
    git commit -q -m "$2"
}

printf '__pycache__/\n.pytest_cache/\n' > .gitignore
cat > README.md <<'EOF'
# tidewatch

Tide tables in the terminal, from a few harmonic constituents.
A toy model: never use it for navigation.

    python3 -m tidewatch --hours 24
EOF
cat > tidewatch/__init__.py <<'EOF'
"""Tide tables in the terminal (a toy model, not for navigation)."""

__version__ = "0.3.0"
EOF
cat > tidewatch/tides.py <<'EOF'
"""Tide heights from a few harmonic constituents."""

import math
from dataclasses import dataclass


@dataclass(frozen=True)
class Constituent:
    name: str
    amplitude: float  # metres
    speed: float  # degrees per hour
    phase: float  # degrees


M2 = Constituent("M2", 1.20, 28.984, 0.0)
S2 = Constituent("S2", 0.40, 30.000, 35.0)
K1 = Constituent("K1", 0.25, 15.041, 120.0)
DEFAULT = (M2, S2, K1)


def height(hours, mean=2.0, constituents=DEFAULT):
    """The water level in metres, `hours` after the epoch."""
    return mean + sum(
        c.amplitude * math.cos(math.radians(c.speed * hours - c.phase))
        for c in constituents
    )


def extremes(start, end, step=0.1):
    """High and low waters between two times, in hours."""
    found = []
    previous, current, t = height(start - step), height(start), start
    while t < end:
        following = height(t + step)
        if current > previous and current >= following:
            found.append(("high", round(t, 1), round(current, 2)))
        elif current < previous and current <= following:
            found.append(("low", round(t, 1), round(current, 2)))
        previous, current, t = current, following, t + step
    return found
EOF
cat > tests/test_tides.py <<'EOF'
from tidewatch.tides import M2, extremes, height


def test_mean_level_without_constituents():
    assert height(5.0, constituents=()) == 2.0


def test_m2_alone_peaks_at_its_phase():
    assert round(height(0.0, constituents=(M2,)), 2) == 3.2


def test_two_highs_and_two_lows_a_day():
    kinds = [kind for kind, _, _ in extremes(0, 24.5)]
    assert kinds.count("high") == 2
    assert kinds.count("low") == 2
EOF
commit "2026-11-02T09:14:00+01:00" "Tide heights from M2, S2 and K1"

cat > tidewatch/__main__.py <<'EOF'
import argparse

from tidewatch.tides import extremes, height


def main():
    parser = argparse.ArgumentParser(prog="tidewatch")
    parser.add_argument("--hours", type=float, default=24)
    args = parser.parse_args()
    for hour in range(int(args.hours) + 1):
        level = height(hour)
        print(f"{hour:3.0f} h {level:5.2f} m " + "█" * round(level * 6))
    print()
    for kind, at, level in extremes(0, args.hours):
        print(f"{kind:>5}  {at:5.1f} h  {level:5.2f} m")


main()
EOF
commit "2026-11-03T18:40:00+01:00" "A command line with a bar per hour"

cat >> tests/test_tides.py <<'EOF'


def test_extremes_are_rounded():
    for _, at, level in extremes(0, 12):
        assert at == round(at, 1)
        assert level == round(level, 2)
EOF
commit "2026-11-05T11:02:00+01:00" "Round the times and levels of extremes"

git checkout -q -b springs
sed -i 's/__version__ = "0.3.0"/__version__ = "0.4.0.dev0"/' tidewatch/__init__.py
commit "2026-11-06T08:30:00+01:00" "Start 0.4: spring and neap tides"
git checkout -q main
unset GIT_AUTHOR_DATE GIT_COMMITTER_DATE

python3 -m pytest -q >/dev/null
echo "Seeded: ~/src/tidewatch ($(git rev-list --count --all) commits), Zellij layout \"demo\"."
SEED

echo "Done. Connect as tester (password \"tester\") to port ${MOSHAMMER_SSH_PORT:-2222}."
