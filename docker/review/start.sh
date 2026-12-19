#!/bin/sh
# Set the review user's password from the mounted file, then run sshd.
set -eu
pw_file=/run/secrets/review_password
[ -s "$pw_file" ] || { echo "missing $pw_file" >&2; exit 1; }
printf 'review:%s\n' "$(cat "$pw_file")" | chpasswd
exec /usr/sbin/sshd -D -e
