#!/usr/bin/env bash
# Behavior tests for bin/fm-bounded-run.sh, the hard wall-clock limit for test,
# build, and validation runs: at the limit the command's whole process group -
# parallel workers included, even ones ignoring TERM - is killed and the run
# fails with 124 and a TIMEOUT line; a run that ends on its own keeps its status
# and takes leftover workers with it; a killed wrapper leaves nothing behind.
# shellcheck disable=SC2016 # each bounded bash -c script expands its own arguments
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

command -v perl >/dev/null 2>&1 || { echo "skip: perl not found (fm-bounded-run's preferred watchdog)"; exit 0; }

TMP_ROOT=$(fm_test_tmproot fm-bounded-run)
RUN="$ROOT/bin/fm-bounded-run.sh"

# A parallel test run in miniature: a runner that starts three workers in its
# own process group - one ignoring TERM - records their pids, and waits.
WORKERS='
  for n in 1 2 3; do
    if [ "$n" = 3 ]; then ( trap "" TERM; exec sleep 300 ) & else sleep 300 & fi
    echo $! >> "$1"
  done
'

all_gone() { # <pid-file> <seconds>
  local pid i
  for i in $(seq 1 $(($2 * 10))); do
    pid=
    while IFS= read -r pid; do kill -0 "$pid" 2>/dev/null && break; pid=; done < "$1"
    [ -n "$pid" ] || return 0
    sleep 0.1
  done
  return 1
}

kill_all() { # <pid-file>
  local pid
  while IFS= read -r pid; do kill -KILL "$pid" 2>/dev/null || true; done < "$1" 2>/dev/null
}

wait_for_lines() { # <file> <count>
  local i
  for i in $(seq 1 100); do
    [ -f "$1" ] && [ "$(wc -l < "$1")" -ge "$2" ] && return 0
    sleep 0.05
  done
  fail "timed out waiting for $2 lines in $1"
}

test_limit_kills_the_whole_group_and_reports_a_timeout() {
  local dir out rc=0 started elapsed
  dir="$TMP_ROOT/limit"; mkdir -p "$dir"
  started=$SECONDS
  out=$("$RUN" --timeout 1 --grace 1 -- bash -c "$WORKERS wait" _ "$dir/pids" 2>&1) || rc=$?
  elapsed=$((SECONDS - started))
  assert_equals "$rc" 124 "a run past its limit should exit 124"
  assert_contains "$out" "fm-bounded-run: TIMEOUT: bash ran past its 1s limit" "the timeout was not reported clearly"
  [ "$elapsed" -lt 15 ] || fail "a 1s-limited run held its caller for ${elapsed}s"
  wait_for_lines "$dir/pids" 3
  all_gone "$dir/pids" 5 || { kill_all "$dir/pids"; fail "a worker of the timed-out run survived the limit"; }
  pass "fm-bounded-run kills the whole process group at the limit, TERM-ignoring workers included, and exits 124"
}

test_a_finished_run_keeps_its_status_and_takes_leftover_workers_with_it() {
  local dir out rc=0
  dir="$TMP_ROOT/finished"; mkdir -p "$dir"
  out=$("$RUN" --timeout 60 --grace 1 -- bash -c "$WORKERS echo done; exit 3" _ "$dir/pids" 2>&1) || rc=$?
  assert_equals "$rc" 3 "a run that ends on its own should keep its own exit status"
  assert_contains "$out" "done" "the command's output did not pass through"
  assert_not_contains "$out" "TIMEOUT" "a run that ended on its own was reported as a timeout"
  all_gone "$dir/pids" 5 || { kill_all "$dir/pids"; fail "a worker left behind by a finished run survived it"; }
  out=$("$RUN" -- true 2>&1) || fail "a passing command should exit 0 under the default limit"
  pass "fm-bounded-run passes a finished run's status through and ends the workers it left behind"
}

test_a_killed_wrapper_leaves_no_workers_behind() {
  local dir wrapper
  dir="$TMP_ROOT/abandoned"; mkdir -p "$dir"
  "$RUN" --timeout 300 --grace 1 -- bash -c "$WORKERS wait" _ "$dir/pids" >/dev/null 2>&1 &
  wrapper=$!
  wait_for_lines "$dir/pids" 3
  kill -KILL "$wrapper" 2>/dev/null || true
  wait "$wrapper" 2>/dev/null || true
  all_gone "$dir/pids" 10 || { kill_all "$dir/pids"; fail "workers outlived their killed wrapper"; }
  pass "fm-bounded-run ends the run's whole group when the wrapper itself is killed"
}

test_rejects_bad_usage_without_running_anything() {
  local dir rc
  dir="$TMP_ROOT/usage"; mkdir -p "$dir"
  rc=0; "$RUN" --timeout 0 -- touch "$dir/ran" 2>/dev/null || rc=$?
  assert_equals "$rc" 125 "a zero limit should be refused"
  rc=0; FM_BOUNDED_RUN_TIMEOUT=abc "$RUN" -- touch "$dir/ran" 2>/dev/null || rc=$?
  assert_equals "$rc" 125 "a malformed FM_BOUNDED_RUN_TIMEOUT should be refused"
  rc=0; "$RUN" 2>/dev/null || rc=$?
  assert_equals "$rc" 125 "a missing command should be refused"
  [ ! -e "$dir/ran" ] || fail "a refused invocation still ran its command"
  pass "fm-bounded-run refuses invalid limits and a missing command without running anything"
}

fm_test_run \
  test_limit_kills_the_whole_group_and_reports_a_timeout \
  test_a_finished_run_keeps_its_status_and_takes_leftover_workers_with_it \
  test_a_killed_wrapper_leaves_no_workers_behind \
  test_rejects_bad_usage_without_running_anything
