#!/bin/zsh
# Throwaway FTP servers for Moor's FTP integration tests.
#
# Runs scripts/test-ftp-server.py (Python 3 standard library only, plain FTP,
# 127.0.0.1) in two flavours over the SAME root directory:
#   main  port 2121  MLSD/MLST, RNTO refuses an existing target, RMD 550
#   alt   port 2122  no MLSD/MLST (forces LIST fallback), RNTO overwrites, RMD 553
#
#   scripts/test-ftp-server.sh start    # prints the env vars tests need
#   scripts/test-ftp-server.sh stop
#   scripts/test-ftp-server.sh status
#   scripts/test-ftp-server.sh env      # print env vars only
#
# xcodebuild only forwards variables prefixed TEST_RUNNER_ to the test
# process, so run the tests like this:
#   eval "$(scripts/test-ftp-server.sh start | sed 's/^export /export TEST_RUNNER_/')"
#
# State lives in $MOOR_TEST_FTPD_DIR (default ~/Library/Caches/moor-test-ftpd).
set -euo pipefail

SCRIPT_DIR="${0:A:h}"
DIR="${MOOR_TEST_FTPD_DIR:-$HOME/Library/Caches/moor-test-ftpd}"
PORT="${MOOR_TEST_FTP_PORT:-2121}"
ALT_PORT="${MOOR_TEST_FTP_ALT_PORT:-2122}"
ROOT="$DIR/root"
USER_NAME="moor"
PASSWORD="moorpass"

print_env() {
  echo "export MOOR_TEST_FTP_HOST=127.0.0.1"
  echo "export MOOR_TEST_FTP_PORT=$PORT"
  echo "export MOOR_TEST_FTP_ALT_PORT=$ALT_PORT"
  echo "export MOOR_TEST_FTP_USER=$USER_NAME"
  echo "export MOOR_TEST_FTP_PASSWORD=$PASSWORD"
  echo "export MOOR_TEST_FTP_ROOT=$ROOT"
}

is_running() {  # $1 = pidfile
  [[ -f "$1" ]] && kill -0 "$(cat "$1")" 2>/dev/null
}

launch() {  # $1 = name, $2 = port, rest = extra args
  local name="$1" port="$2"; shift 2
  if is_running "$DIR/$name.pid"; then
    echo "$name already running (pid $(cat "$DIR/$name.pid"))" >&2
    return
  fi
  : > "$DIR/$name.log"
  nohup /usr/bin/python3 "$SCRIPT_DIR/test-ftp-server.py" --port "$port" --root "$ROOT" \
    --user "$USER_NAME" --password "$PASSWORD" "$@" > "$DIR/$name.log" 2>&1 &
  echo $! > "$DIR/$name.pid"
  disown
  for _ in {1..30}; do
    grep -q listening "$DIR/$name.log" 2>/dev/null && break
    sleep 0.1
  done
  grep -q listening "$DIR/$name.log" || { echo "$name failed to start; see $DIR/$name.log" >&2; cat "$DIR/$name.log" >&2; exit 1; }
  echo "started $name pid $(cat "$DIR/$name.pid") on 127.0.0.1:$port" >&2
}

case "${1:-status}" in
  start)
    mkdir -p "$DIR" "$ROOT"
    launch main "$PORT" ${MOOR_TEST_FTP_VERBOSE:+--verbose}
    launch alt "$ALT_PORT" ${MOOR_TEST_FTP_VERBOSE:+--verbose} --no-mlsd --rmd-code 553 --rnto-overwrite
    print_env
    ;;
  stop)
    for name in main alt; do
      if is_running "$DIR/$name.pid"; then
        kill "$(cat "$DIR/$name.pid")"
        : > "$DIR/$name.pid"
        echo "stopped $name" >&2
      else
        echo "$name not running" >&2
      fi
    done
    ;;
  status)
    for name in main alt; do
      if is_running "$DIR/$name.pid"; then echo "$name running (pid $(cat "$DIR/$name.pid"))"; else echo "$name not running"; fi
    done
    ;;
  env)
    print_env
    ;;
  *)
    echo "usage: $0 start|stop|status|env" >&2; exit 2
    ;;
esac
