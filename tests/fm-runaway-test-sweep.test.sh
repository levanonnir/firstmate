#!/usr/bin/env bash
# Behavior tests for bin/fm-runaway-test-sweep.sh, the enforced cap on worker
# test runs: an over-age test process group is killed with all its members,
# while a young test run, a run already under fm-bounded-run.sh, and old
# processes that merely mention a test word survive.
#
# A `ps` shim on PATH shows the sweep only this test's own process tree, so a
# short cap can never reach a real test run on the host.
# shellcheck disable=SC2016 # perl -e scripts expand their own arguments
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

command -v perl >/dev/null 2>&1 || { echo "skip: perl not found (starts the fixture process groups)"; exit 0; }

TMP_ROOT=$(fm_test_tmproot fm-runaway-test-sweep)
SWEEP="$ROOT/bin/fm-runaway-test-sweep.sh"
BIN="$TMP_ROOT/bin"
SHIM="$TMP_ROOT/shim"
mkdir -p "$BIN" "$SHIM"

REAL_PS=$(command -v ps)
cat > "$SHIM/ps" <<EOF
#!/usr/bin/env bash
"$REAL_PS" "\$@" | awk -v root=$$ '
  \$1 ~ /^[0-9]+\$/ { line[\$1] = \$0; parent[\$1] = \$2; order[++n] = \$1 }
  END {
    for (i = 1; i <= n; i++) {
      for (p = order[i]; p in parent && p != root && p > 1; p = parent[p]) ;
      if (p == root) print line[order[i]]
    }
  }'
EOF
chmod +x "$SHIM/ps"

# One stand-in for every test command and agent: it starts a child in its own
# group, records the child's pid, and waits.
for name in pytest manage.py agent; do
  printf '#!/bin/bash\nsleep 300 &\necho $! > "$CHILD_FILE"\nwait\n' > "$BIN/$name"
  chmod +x "$BIN/$name"
done
# An agent whose own argv mentions fm-bounded-run.sh but which runs pytest
# directly, in a group of its own.
cat > "$BIN/parent" <<EOF
#!/bin/bash
CHILD_FILE="\$CHILD_FILE.inner" perl -e 'setpgrp(0, 0); exec @ARGV' "$BIN/pytest" &
echo \$! > "\$CHILD_FILE"
wait
sleep 300
EOF
chmod +x "$BIN/parent"

PIDS="$TMP_ROOT/all-pids"
sweep_cleanup() {
  local pid
  while IFS= read -r pid; do
    [ -n "$pid" ] && kill -KILL -- "-$pid" "$pid" 2>/dev/null || true
  done < "$PIDS" 2>/dev/null
  fm_test_cleanup
}
trap sweep_cleanup EXIT

# start_group <name> <exec-path> <argv...>: a new process group led by
# <argv...>; leader pid in $TMP_ROOT/<name>.pid, its child's in <name>.child.
start_group() {
  local name=$1
  shift
  CHILD_FILE="$TMP_ROOT/$name.child" perl -e 'setpgrp(0, 0); my $path = shift; exec { $path } @ARGV' "$@" \
    </dev/null >/dev/null 2>&1 &
  disown $! 2>/dev/null || true
  echo $! > "$TMP_ROOT/$name.pid"
  echo $! >> "$PIDS"
}

wait_for() { # <file>
  local i
  for i in $(seq 1 100); do [ -s "$1" ] && return 0; sleep 0.05; done
  fail "timed out waiting for $1"
}

alive() { kill -0 "$1" 2>/dev/null; }

gone_within() { # <pid> <seconds>
  local i
  for i in $(seq 1 $(($2 * 10))); do alive "$1" || return 0; sleep 0.1; done
  return 1
}

test_sweep_kills_only_over_age_unbounded_test_groups() {
  local out name pid inner bounded_inner
  start_group old_pytest /bin/bash bash "$BIN/pytest"
  start_group framework_python /bin/bash Python "$BIN/manage.py" test
  start_group mentions_pytest /bin/bash bash "$BIN/agent" "fix the failing pytest in notifications"
  start_group vitest_path /bin/bash bash -c "sleep 300; cat $TMP_ROOT/fix-vitest-flake/launch-brief.md"
  start_group parent_mentions_wrapper /bin/bash bash "$BIN/parent" "run tests via fm-bounded-run.sh -- pytest"
  start_group bounded /bin/bash bash "$ROOT/bin/fm-bounded-run.sh" --timeout 300 -- "$BIN/pytest"
  for name in old_pytest framework_python mentions_pytest parent_mentions_wrapper; do
    wait_for "$TMP_ROOT/$name.child"
  done
  wait_for "$TMP_ROOT/parent_mentions_wrapper.child.inner"
  inner=$(cat "$TMP_ROOT/parent_mentions_wrapper.child")
  echo "$inner" >> "$PIDS"
  wait_for "$TMP_ROOT/bounded.child"
  bounded_inner=$(ps -o pgid= -p "$(cat "$TMP_ROOT/bounded.child")" | tr -d ' ')
  echo "$bounded_inner" >> "$PIDS"
  sleep 4
  start_group young_pytest /bin/bash bash "$BIN/pytest"
  wait_for "$TMP_ROOT/young_pytest.child"

  out=$(PATH="$SHIM:$PATH" FM_RUNAWAY_TEST_SECONDS=3 "$SWEEP" 2>&1) || fail "the sweep failed: $out"

  for name in old_pytest framework_python; do
    pid=$(cat "$TMP_ROOT/$name.pid")
    gone_within "$pid" 5 || fail "the over-age $name group leader survived the sweep"
    gone_within "$(cat "$TMP_ROOT/$name.child")" 5 || fail "a child of the over-age $name group survived the sweep"
    assert_contains "$out" "killed group $pid " "the kill of $name was not logged"
  done
  gone_within "$inner" 5 || fail "a pytest group under an agent whose argv only mentions fm-bounded-run.sh survived"
  gone_within "$(cat "$TMP_ROOT/parent_mentions_wrapper.child.inner")" 5 || fail "that pytest group's child survived"

  for name in young_pytest mentions_pytest vitest_path parent_mentions_wrapper bounded; do
    alive "$(cat "$TMP_ROOT/$name.pid")" || fail "the sweep killed the $name group it must leave alone"
  done
  alive "$(cat "$TMP_ROOT/bounded.child")" || fail "the sweep killed a test run already under fm-bounded-run.sh"
  alive "$(cat "$TMP_ROOT/mentions_pytest.child")" || fail "the sweep killed a child of an agent that only mentions pytest"
  pass "the sweep kills over-age unbounded test groups whole and leaves young, bounded, and merely-mentioning groups alone"
}

test_rejects_an_invalid_cap() {
  local rc=0
  FM_RUNAWAY_TEST_SECONDS=0 "$SWEEP" 2>/dev/null || rc=$?
  assert_equals "$rc" 2 "a zero cap should be refused"
  pass "the sweep refuses a non-positive cap"
}

fm_test_run \
  test_sweep_kills_only_over_age_unbounded_test_groups \
  test_rejects_an_invalid_cap
