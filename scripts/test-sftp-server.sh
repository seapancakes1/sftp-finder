#!/bin/zsh
# Throwaway SFTP server for Moor's integration and end-to-end tests.
#
# Runs the system's own /usr/sbin/sshd as the current user on 127.0.0.1
# (no root, no System Settings change, nothing installed). A non-root sshd
# can only authenticate the user it runs as, and only with public keys, so
# the server accepts exactly one ed25519 key generated here.
#
#   scripts/test-sftp-server.sh start    # prints the env vars tests need
#   scripts/test-sftp-server.sh stop
#   scripts/test-sftp-server.sh status
#   scripts/test-sftp-server.sh env      # print env vars only
#
# State lives in $MOOR_TEST_SSHD_DIR (default: ~/Library/Caches/moor-test-sshd).
# Tests must confine themselves to $MOOR_TEST_SFTP_ROOT.
set -euo pipefail

DIR="${MOOR_TEST_SSHD_DIR:-$HOME/Library/Caches/moor-test-sshd}"
PORT="${MOOR_TEST_SFTP_PORT:-2222}"
ROOT="$DIR/root"
CONFIG="$DIR/sshd_config"
PIDFILE="$DIR/sshd.pid"
LOG="$DIR/sshd.log"

print_env() {
  echo "export MOOR_TEST_SFTP_HOST=127.0.0.1"
  echo "export MOOR_TEST_SFTP_PORT=$PORT"
  echo "export MOOR_TEST_SFTP_USER=$(id -un)"
  echo "export MOOR_TEST_SFTP_KEY=$DIR/client_ed25519"
  echo "export MOOR_TEST_SFTP_ROOT=$ROOT"
}

is_running() {
  [[ -f "$PIDFILE" ]] && kill -0 "$(cat "$PIDFILE")" 2>/dev/null
}

setup() {
  mkdir -p "$DIR" "$ROOT"
  chmod 700 "$DIR"
  [[ -f "$DIR/host_ed25519" ]] || ssh-keygen -q -t ed25519 -N "" -C moor-test-host -f "$DIR/host_ed25519"
  [[ -f "$DIR/client_ed25519" ]] || ssh-keygen -q -t ed25519 -N "" -C moor-test-client -f "$DIR/client_ed25519"
  cp "$DIR/client_ed25519.pub" "$DIR/authorized_keys"
  chmod 600 "$DIR/authorized_keys"
  cat > "$CONFIG" <<EOF
Port $PORT
ListenAddress 127.0.0.1
HostKey $DIR/host_ed25519
PidFile $PIDFILE
AuthorizedKeysFile $DIR/authorized_keys
PubkeyAuthentication yes
PasswordAuthentication no
KbdInteractiveAuthentication no
UsePAM no
StrictModes no
AllowUsers $(id -un)
Subsystem sftp /usr/libexec/sftp-server
LogLevel VERBOSE
MaxSessions 20
MaxStartups 50:30:100
EOF
}

case "${1:-status}" in
  start)
    if is_running; then
      echo "already running (pid $(cat "$PIDFILE"))" >&2
    else
      setup
      /usr/sbin/sshd -f "$CONFIG" -E "$LOG"
      for _ in {1..20}; do is_running && break; sleep 0.1; done
      is_running || { echo "sshd failed to start; see $LOG" >&2; tail -20 "$LOG" >&2; exit 1; }
      echo "started sshd pid $(cat "$PIDFILE") on 127.0.0.1:$PORT" >&2
    fi
    print_env
    ;;
  stop)
    # Open sessions are the listener's children and outlive it; end them
    # too, so "stopped" means clients really lose the server.
    if is_running; then pid="$(cat "$PIDFILE")"; pkill -P "$pid" 2>/dev/null || true; kill "$pid"; rm -f "$PIDFILE"; echo "stopped" >&2; else echo "not running" >&2; fi
    ;;
  status)
    if is_running; then echo "running (pid $(cat "$PIDFILE")) on 127.0.0.1:$PORT"; else echo "not running"; fi
    ;;
  env)
    print_env
    ;;
  *)
    echo "usage: $0 start|stop|status|env" >&2; exit 2
    ;;
esac
