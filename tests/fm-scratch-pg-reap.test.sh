#!/usr/bin/env bash
# Behavior tests for bin/fm-scratch-pg-reap.sh: a task's scratch Postgres
# servers under /tmp are stopped and their data directories removed, while
# another task's server, a sibling home's server with the same task id, and a
# server outside /tmp are never touched.
#
# Stand-in postmasters are bash loops started with argv[0] "postgres" and the
# data directory as their working directory, the two facts the reaper reads.
# FM_PROC_ROOT_OVERRIDE supplies their environments where the host cannot (macOS
# never exposes another process's environment); on Linux one case also reads
# the real /proc.
# shellcheck disable=SC2016 # each perl -e script expands its own variables
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

command -v perl >/dev/null 2>&1 || { echo "skip: perl not found (starts the stand-in postmasters)"; exit 0; }

REAP="$ROOT/bin/fm-scratch-pg-reap.sh"
# The reaper only ever considers data directories under /tmp, so the fixtures
# live there rather than under the suite's usual temp root.
PG_BASE=$(mktemp -d /tmp/fm-scratch-pg-test.XXXXXX)
PG_BASE=$(cd "$PG_BASE" && pwd -P)
FM_TEST_CLEANUP_DIRS+=("$PG_BASE")

# Stand-ins are started inside command substitutions, so their pids are
# tracked in a file rather than an array the subshell could not update.
STARTED="$PG_BASE/.started-pids"
pg_cleanup() {
  local pid
  while IFS= read -r pid; do
    [ -n "$pid" ] && kill -KILL "$pid" 2>/dev/null || true
  done < "$STARTED" 2>/dev/null
  fm_test_cleanup
}
trap pg_cleanup EXIT

# start_postmaster <data-dir> [VAR=value...]: echoes the stand-in's pid.
start_postmaster() {
  local data=$1 pid
  shift
  mkdir -p "$data"
  printf '16\n' > "$data/PG_VERSION"
  env "$@" perl -e '$SIG{INT} = "DEFAULT"; chdir $ARGV[0] or die "chdir: $!";
    exec { "/bin/bash" } "postgres", "-c", "while :; do sleep 0.2; done"' "$data" \
    </dev/null >/dev/null 2>&1 &
  pid=$!
  disown "$pid" 2>/dev/null || true
  printf '%s\n' "$pid" >> "$STARTED"
  printf '%s\n' "$pid"
}

# fake_proc <proc-root> <pid> <cwd> [VAR=value...]: the /proc view of one stand-in.
fake_proc() {
  local root=$1 pid=$2 cwd=$3 entry
  shift 3
  mkdir -p "$root/$pid"
  ln -s "$cwd" "$root/$pid/cwd"
  : > "$root/$pid/environ"
  for entry in "PATH=/usr/bin:/bin" "$@"; do printf '%s\0' "$entry" >> "$root/$pid/environ"; done
}

gone_within() { # <pid> <seconds>
  local i
  for i in $(seq 1 $(($2 * 10))); do kill -0 "$1" 2>/dev/null || return 0; sleep 0.1; done
  return 1
}

started() { # <pid>
  local i
  for i in $(seq 1 50); do
    [ "$(ps -p "$1" -o args= 2>/dev/null | awk '{print $1}')" = postgres ] && return 0
    sleep 0.1
  done
  fail "stand-in postmaster $1 did not start"
}

test_task_tmp_server_is_stopped_and_removed_and_others_are_spared() {
  local dir tasktmp mine other out
  dir="$PG_BASE/task-tmp"
  tasktmp="$dir/fm-t1"
  mine=$(start_postmaster "$tasktmp/pg")
  other=$(start_postmaster "$dir/other-task/pg")
  started "$mine"; started "$other"
  out=$(FM_SCRATCH_PG_STOP_GRACE=5 "$REAP" t1 "$dir/state/t1.inbox" "$tasktmp" 2>&1) \
    || fail "the reaper failed: $out"
  gone_within "$mine" 5 || fail "the task's own scratch server survived the reaper"
  assert_contains "$out" "stopped scratch Postgres $mine for task t1 and removed its data directory $tasktmp/pg" \
    "the reaper did not report the stopped server"
  assert_absent "$tasktmp/pg" "the task's scratch data directory was kept"
  kill -0 "$other" 2>/dev/null || fail "another task's scratch server was stopped"
  assert_present "$dir/other-task/pg/PG_VERSION" "another task's scratch data directory was removed"
  pass "a scratch server under the task's temp root is stopped and removed; another task's is untouched"
}

test_environment_marks_only_this_homes_task() {
  local dir proc mine sibling outside out
  dir="$PG_BASE/env-marked"
  proc="$dir/proc"
  mine=$(start_postmaster "$dir/claude/scratchpad/pgdata")
  sibling=$(start_postmaster "$dir/sibling/pgdata")
  outside=$(start_postmaster "$dir/outside/pgdata")
  started "$mine"; started "$sibling"; started "$outside"
  fake_proc "$proc" "$mine" "$dir/claude/scratchpad/pgdata" \
    FM_TASK_ID=t2 "FM_TASK_INBOX=/homes/a/state/t2.inbox"
  fake_proc "$proc" "$sibling" "$dir/sibling/pgdata" \
    FM_TASK_ID=t2 "FM_TASK_INBOX=/homes/b/state/t2.inbox"
  fake_proc "$proc" "$outside" / \
    FM_TASK_ID=t2 "FM_TASK_INBOX=/homes/a/state/t2.inbox"
  out=$(FM_PROC_ROOT_OVERRIDE="$proc" FM_SCRATCH_PG_STOP_GRACE=5 "$REAP" t2 /homes/a/state/t2.inbox 2>&1) \
    || fail "the reaper failed: $out"
  gone_within "$mine" 5 || fail "a server carrying this task's id and inbox survived the reaper"
  assert_absent "$dir/claude/scratchpad/pgdata" "the env-marked scratch data directory was kept"
  assert_present "$dir/claude/scratchpad" "the reaper removed more than the data directory"
  kill -0 "$sibling" 2>/dev/null || fail "a sibling home's server with the same task id was stopped"
  assert_present "$dir/sibling/pgdata/PG_VERSION" "a sibling home's data directory was removed"
  kill -0 "$outside" 2>/dev/null || fail "a server whose data is outside /tmp was stopped"
  assert_not_contains "$out" "$sibling" "the reaper reported a server it must not touch"
  pass "only a server carrying this home's exact task id and inbox under /tmp is stopped"
}

test_a_term_and_int_ignoring_server_is_killed_before_its_data_goes() {
  local dir tasktmp pid out
  dir="$PG_BASE/stubborn"
  tasktmp="$dir/fm-t3"
  mkdir -p "$tasktmp/pg"
  printf '16\n' > "$tasktmp/pg/PG_VERSION"
  perl -e '$SIG{INT} = "IGNORE"; chdir $ARGV[0] or die;
    exec { "/bin/bash" } "postgres", "-c", "trap \"\" INT TERM; while :; do sleep 0.2; done"' "$tasktmp/pg" \
    </dev/null >/dev/null 2>&1 &
  pid=$!
  disown "$pid" 2>/dev/null || true
  printf '%s\n' "$pid" >> "$STARTED"
  started "$pid"
  out=$(FM_SCRATCH_PG_STOP_GRACE=1 "$REAP" t3 "$dir/state/t3.inbox" "$tasktmp" 2>&1) \
    || fail "the reaper failed: $out"
  gone_within "$pid" 5 || fail "a server ignoring the shutdown request survived the reaper"
  assert_absent "$tasktmp/pg" "the stubborn server's data directory was kept after it was killed"
  pass "a server that ignores fast shutdown is killed after the grace, then its data is removed"
}

test_real_proc_environment_on_linux() {
  local dir mine stranger out
  if [ ! -r /proc/self/environ ]; then
    pass "real /proc environment attribution (skipped: this host has no /proc)"
    return 0
  fi
  dir="$PG_BASE/real-proc"
  mine=$(start_postmaster "$dir/mine/pgdata" FM_TASK_ID=t4 "FM_TASK_INBOX=$dir/state/t4.inbox")
  stranger=$(start_postmaster "$dir/stranger/pgdata" FM_TASK_ID=t4 "FM_TASK_INBOX=$dir/other/t4.inbox")
  started "$mine"; started "$stranger"
  out=$(FM_SCRATCH_PG_STOP_GRACE=5 "$REAP" t4 "$dir/state/t4.inbox" 2>&1) || fail "the reaper failed: $out"
  gone_within "$mine" 5 || fail "a server whose real environment marks this task survived"
  assert_absent "$dir/mine/pgdata" "the real-env scratch data directory was kept"
  kill -0 "$stranger" 2>/dev/null || fail "a server marked for another home's task was stopped"
  pass "on Linux the real /proc environment attributes a scratch server to its task"
}

test_nothing_to_do_is_silent_and_bad_usage_is_refused() {
  local out rc=0
  out=$("$REAP" t5 "$PG_BASE/state/t5.inbox" "$PG_BASE/fm-t5-missing" 2>&1) || fail "an empty sweep failed: $out"
  assert_equals "$out" "" "a sweep with nothing to do printed output"
  "$REAP" t5 relative/inbox >/dev/null 2>&1 || rc=$?
  assert_equals "$rc" 2 "a relative inbox path should be refused"
  pass "a sweep with nothing to stop is silent, and an invalid inbox path is refused"
}

fm_test_run \
  test_task_tmp_server_is_stopped_and_removed_and_others_are_spared \
  test_environment_marks_only_this_homes_task \
  test_a_term_and_int_ignoring_server_is_killed_before_its_data_goes \
  test_real_proc_environment_on_linux \
  test_nothing_to_do_is_silent_and_bad_usage_is_refused
