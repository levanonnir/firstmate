#!/usr/bin/env bash
# Run one test, build, or validation command under a hard wall-clock limit.
#
# Usage:
#   fm-bounded-run.sh [--timeout <seconds>] -- <command> [args...]
#
# The command runs in its own process group. At the limit the whole group gets
# TERM, then KILL after a fixed grace, so parallel test workers die with their
# runner; the command then fails with exit 124 and one stderr line starting
# `fm-bounded-run: TIMEOUT`. A run never hangs past its limit plus the grace.
# A command that exits on its own returns its own exit status. If this wrapper
# itself is killed, its watchdog ends the group too, so an abandoned run cannot
# keep running.
#
# The limit comes from --timeout, else FM_BOUNDED_RUN_TIMEOUT, else the default
# below, and must be a positive integer. bin/fm-timeout-lib.sh's fm_exec_timed
# owns the watchdog mechanics (perl preferred; GNU timeout as the fallback,
# which cannot track an owner's death). Exit 125 means invalid usage, 127 that
# no watchdog mechanism exists on the host.
#
# Firstmate's worker brief requires this wrapper for test, build, lint, and check runs,
# and bin/fm-gate-runner.sh runs every relayed no-mistakes request through it.
set -u

FM_BOUNDED_RUN_TIMEOUT_DEFAULT=3600
KILL_GRACE=15

SCRIPT_DIR=$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"

die() { printf 'fm-bounded-run: %s\n' "$1" >&2; exit 125; }
usage() { sed -n '2,5p' "$0" | sed 's/^# \{0,1\}//'; }

limit=${FM_BOUNDED_RUN_TIMEOUT:-$FM_BOUNDED_RUN_TIMEOUT_DEFAULT}
while [ "$#" -gt 0 ]; do
  case "$1" in
    --timeout) [ "$#" -ge 2 ] || die "--timeout needs a value"; limit=$2; shift 2 ;;
    --) shift; break ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; exit 125 ;;
  esac
done
[ "$#" -gt 0 ] || { usage >&2; exit 125; }
case "$limit" in ''|0*|*[!0-9]*) die "the limit must be a positive integer (timeout=$limit)" ;; esac

start=$SECONDS
rc=0
( fm_exec_timed "$limit" "$KILL_GRACE" "$@" ) || rc=$?
# 137 alone is ambiguous (an out-of-memory kill also reports it), so the
# elapsed time decides whether the limit fired.
if fm_timed_out "$rc" && [ $((SECONDS - start)) -ge "$limit" ]; then
  printf 'fm-bounded-run: TIMEOUT: %s ran past its %ss limit; its whole process group was killed\n' "$1" "$limit" >&2
  exit 124
fi
exit "$rc"
