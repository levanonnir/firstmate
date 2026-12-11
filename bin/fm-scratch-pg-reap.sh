#!/usr/bin/env bash
# Stop and remove the scratch Postgres servers one task left running under /tmp.
#
# Usage: fm-scratch-pg-reap.sh <task-id> <task-inbox> [<task-tmp>]
#   <task-inbox> is the task's absolute steering-inbox path, exactly as
#   bin/fm-spawn.sh exported it to the worker as FM_TASK_INBOX
#   (<physical state dir>/<task-id>.inbox); <task-tmp> is the task's private
#   temp root (/tmp/fm-<task-id>) from its meta, when it has one.
#
# Workers start scratch databases for tests themselves, often under /tmp, and on
# hosts where /tmp is memory-backed a forgotten server and its data directory
# hold RAM long after the task ends. bin/fm-teardown.sh runs this once the
# task's worker is gone, before it reaps the task's other leftover processes.
#
# A candidate is a postmaster of this user: a process whose argv[0] basename is
# postgres or postmaster (server children retitle themselves `postgres: ...`
# and never match). Its data directory is its working directory, because a
# postmaster always changes into it. A candidate is this task's only when its
# data directory resolves under /tmp AND either
#   - the data directory is under <task-tmp>, the location the worker brief
#     requires for scratch databases, or
#   - its environment, readable through /proc on Linux, carries both
#     FM_TASK_ID=<task-id> and FM_TASK_INBOX=<task-inbox> exactly. Every
#     process a worker starts inherits both, and the inbox path names one task
#     in one home, so another task's or home's server never matches. macOS does
#     not expose another process's environment, so there only the first rule
#     applies.
# Nothing else is ever touched: a system database, a server outside /tmp, and a
# server whose owner cannot be established are left alone.
#
# Each match gets SIGINT (Postgres fast shutdown), then SIGKILL - to its whole
# process group when it leads one - if it is still the same process after
# FM_SCRATCH_PG_STOP_GRACE seconds (default 10). Its data directory is removed
# only once the server is gone, and only when the directory is a real directory
# below /tmp owned by this user that holds a PG_VERSION file.
# FM_PROC_ROOT_OVERRIDE replaces /proc for tests.
#
# Prints one line per server stopped and nothing when there is nothing to do.
# Exits 0 unless the process scan could not run or the usage is invalid (2), so
# teardown can call it without risking its own outcome.
set -u

FM_SCRATCH_PG_STOP_GRACE_DEFAULT=10

die() { printf 'fm-scratch-pg-reap: %s\n' "$1" >&2; exit 2; }

[ "$#" -ge 2 ] && [ "$#" -le 3 ] || die "usage: fm-scratch-pg-reap.sh <task-id> <task-inbox> [<task-tmp>]"
TASK_ID=$1
TASK_INBOX=$2
TASK_TMP=${3:-}
case "$TASK_ID" in ''|*/*|*[[:space:]]*) die "invalid task id: $TASK_ID" ;; esac
case "$TASK_INBOX" in /*) ;; *) die "task inbox must be an absolute path: $TASK_INBOX" ;; esac
GRACE=${FM_SCRATCH_PG_STOP_GRACE:-$FM_SCRATCH_PG_STOP_GRACE_DEFAULT}
case "$GRACE" in ''|0*|*[!0-9]*) GRACE=$FM_SCRATCH_PG_STOP_GRACE_DEFAULT ;; esac
PROC_ROOT=${FM_PROC_ROOT_OVERRIDE:-/proc}

physical_dir() { ( CDPATH='' cd -- "$1" 2>/dev/null && pwd -P ); }

TMP_ROOT=$(physical_dir /tmp) || exit 0
TASK_TMP_REAL=
if [ -n "$TASK_TMP" ] && [ -d "$TASK_TMP" ] && [ ! -L "$TASK_TMP" ]; then
  TASK_TMP_REAL=$(physical_dir "$TASK_TMP") || TASK_TMP_REAL=
  case "$TASK_TMP_REAL" in "$TMP_ROOT"/?*) ;; *) TASK_TMP_REAL= ;; esac
fi

process_cwd() { # <pid>
  local pid=$1 path
  if [ -L "$PROC_ROOT/$pid/cwd" ]; then
    path=$(readlink "$PROC_ROOT/$pid/cwd" 2>/dev/null) || return 1
  else
    path=$(lsof -a -p "$pid" -d cwd -Fn 2>/dev/null | sed -n 's/^n//p' | head -1) || return 1
  fi
  [ -n "$path" ] || return 1
  physical_dir "$path"
}

process_identity() { # <pid>
  LC_ALL=C ps -p "$1" -o lstart= 2>/dev/null | tr -s ' '
}

env_marks_task() { # <pid>
  local env_file="$PROC_ROOT/$1/environ" id_ok=1 inbox_ok=1 entry
  [ -r "$env_file" ] || return 1
  while IFS= read -r -d '' entry; do
    [ "$entry" != "FM_TASK_ID=$TASK_ID" ] || id_ok=0
    [ "$entry" != "FM_TASK_INBOX=$TASK_INBOX" ] || inbox_ok=0
  done < "$env_file"
  [ "$id_ok" -eq 0 ] && [ "$inbox_ok" -eq 0 ]
}

alive_as() { # <pid> <identity>
  kill -0 "$1" 2>/dev/null && [ "$(process_identity "$1")" = "$2" ]
}

stop_server() { # <pid> <identity>
  local pid=$1 identity=$2 waited=0 pgid
  kill -INT "$pid" 2>/dev/null || true
  while alive_as "$pid" "$identity" && [ "$waited" -lt $((GRACE * 10)) ]; do
    sleep 0.1
    waited=$((waited + 1))
  done
  alive_as "$pid" "$identity" || return 0
  pgid=$(ps -o pgid= -p "$pid" 2>/dev/null | tr -d '[:space:]')
  if [ "$pgid" = "$pid" ]; then
    kill -KILL -- "-$pid" 2>/dev/null || true
  else
    kill -KILL "$pid" 2>/dev/null || true
  fi
  waited=0
  while alive_as "$pid" "$identity" && [ "$waited" -lt 30 ]; do
    sleep 0.1
    waited=$((waited + 1))
  done
  ! alive_as "$pid" "$identity"
}

remove_data_dir() { # <physical-data-dir>
  local dir=$1
  case "$dir" in "$TMP_ROOT"/?*) ;; *) return 1 ;; esac
  [ -d "$dir" ] && [ ! -L "$dir" ] && [ -O "$dir" ] && [ -f "$dir/PG_VERSION" ] || return 1
  rm -rf -- "$dir"
}

uid=$(id -u 2>/dev/null) || die "cannot resolve the current uid"
scan=$(ps -u "$uid" -o pid=,args= 2>/dev/null) || die "cannot scan this account's processes"
while read -r pid args; do
  case "$pid" in ''|*[!0-9]*) continue ;; esac
  [ "$pid" != "$$" ] || continue
  argv0=${args%% *}
  case "${argv0##*/}" in postgres|postmaster) ;; *) continue ;; esac
  identity=$(process_identity "$pid")
  [ -n "$identity" ] || continue
  data_dir=$(process_cwd "$pid") || continue
  case "$data_dir" in "$TMP_ROOT"/?*) ;; *) continue ;; esac
  owned=0
  if [ -n "$TASK_TMP_REAL" ]; then
    case "$data_dir" in "$TASK_TMP_REAL"/*) owned=1 ;; esac
  fi
  if [ "$owned" -eq 0 ] && env_marks_task "$pid"; then owned=1; fi
  [ "$owned" -eq 1 ] || continue
  if ! stop_server "$pid" "$identity"; then
    printf 'warning: scratch Postgres %s for task %s (data %s) survived SIGKILL; its data directory was kept\n' "$pid" "$TASK_ID" "$data_dir" >&2
    continue
  fi
  if remove_data_dir "$data_dir"; then
    printf 'stopped scratch Postgres %s for task %s and removed its data directory %s\n' "$pid" "$TASK_ID" "$data_dir"
  else
    printf 'stopped scratch Postgres %s for task %s; kept %s (not a removable Postgres data directory under /tmp)\n' "$pid" "$TASK_ID" "$data_dir"
  fi
done <<EOF
$scan
EOF
exit 0
