#!/bin/sh
# Runs all tests against a temporary SFTP server that only this computer can reach.
# Needs: nvim, git, and OpenSSH (sshd, sftp, ssh-keygen). Never uses a real server.
# Usage: tests/run.sh [part of a test name]
set -eu
cd "$(dirname "$0")/.."

sshd=$(command -v sshd || true)
for candidate in /usr/sbin/sshd /usr/local/sbin/sshd /opt/homebrew/sbin/sshd; do
  [ -n "$sshd" ] || { [ -x "$candidate" ] && sshd=$candidate; } || true
done
[ -n "$sshd" ] || { echo "sshd was not found" >&2; exit 1; }

work=$(cd "$(mktemp -d "${TMPDIR:-/tmp}/sftp-sync-test.XXXXXX")" && pwd -P)
stop() {
  [ -f "$work/sshd.pid" ] && kill "$(cat "$work/sshd.pid")" 2>/dev/null || true
  chmod -R u+rwX "$work"
  rm -rf "$work"
}
trap stop EXIT
trap 'exit 1' INT TERM

ssh-keygen -q -t ed25519 -N '' -C test -f "$work/host_key"
ssh-keygen -q -t ed25519 -N '' -C test -f "$work/user_key"
cp "$work/user_key.pub" "$work/authorized_keys"

port=$((20000 + $$ % 20000))
for attempt in 1 2 3 4 5; do
  cat > "$work/sshd_config" <<EOF
Port $port
ListenAddress 127.0.0.1
HostKey $work/host_key
AuthorizedKeysFile $work/authorized_keys
PasswordAuthentication no
KbdInteractiveAuthentication no
StrictModes no
MaxStartups 50
PidFile $work/sshd.pid
Subsystem sftp internal-sftp
EOF
  "$sshd" -f "$work/sshd_config" -E "$work/sshd.log" || true
  tries=0
  while [ ! -f "$work/sshd.pid" ] && [ $tries -lt 20 ]; do sleep 0.1; tries=$((tries + 1)); done
  [ -f "$work/sshd.pid" ] && break
  port=$((port + 7))
done
[ -f "$work/sshd.pid" ] || { cat "$work/sshd.log" >&2; exit 1; }

mkdir -p "$work/home" "$work/c"
export XDG_CONFIG_HOME="$work/home/config" XDG_STATE_HOME="$work/home/state" XDG_DATA_HOME="$work/home/data" XDG_CACHE_HOME="$work/c"
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=Test GIT_AUTHOR_EMAIL=test@example.invalid GIT_COMMITTER_NAME=Test GIT_COMMITTER_EMAIL=test@example.invalid
export SFTP_SYNC_TEST_DIR="$work" SFTP_SYNC_TEST_PORT="$port" SFTP_SYNC_TEST_FILTER="${1:-}"
nvim --headless -u NONE -i NONE -n --cmd "set rtp^=$(pwd)" --cmd "runtime plugin/sftp-sync.lua" -c "lua dofile('tests/run.lua')" -c 'cquit!'
