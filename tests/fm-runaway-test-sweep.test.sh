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

# One stand-in for every test command, wrapper, and agent: it starts a child
# in its own group, records the child's pid, and waits. Run by name, each shows
# up in ps as `bash <path>/<name> <args>`, the shape a real script runner has.
for name in pytest manage.py agent npm pnpm make tox coverage python3; do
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

# Groups the sweep must kill once over age, as `<name> <exec-path> <argv...>`
# for start_group, one per line with fields separated by |.
KILLED="old_pytest|/bin/bash|bash|$BIN/pytest
framework_python|/bin/bash|Python|$BIN/manage.py|test
shell_manage|/bin/bash|bash|-c|$BIN/manage.py test notifications; true
shell_login_pnpm|/bin/bash|bash|-c|-l|cd /tmp && $BIN/pnpm test; true
npm_test|$BIN/npm|$BIN/npm|test
pnpm_run_e2e|$BIN/pnpm|$BIN/pnpm|run|test:e2e
make_test|$BIN/make|$BIN/make|-C|/tmp|test
tox|$BIN/tox|$BIN/tox
coverage_manage|$BIN/coverage|$BIN/coverage|run|manage.py|test
python_w_manage|$BIN/python3|$BIN/python3|-W|ignore|manage.py|test
python_x_pytest|$BIN/python3|$BIN/python3|-X|dev|-m|pytest"

# Old groups the sweep must leave alone.
SURVIVORS="mentions_pytest|/bin/bash|bash|$BIN/agent|fix the failing pytest in notifications
vitest_path|/bin/bash|bash|-c|sleep 300; cat $TMP_ROOT/fix-vitest-flake/launch-brief.md
npm_install|$BIN/npm|$BIN/npm|install
parent_mentions_wrapper|/bin/bash|bash|$BIN/parent|run tests via fm-bounded-run.sh -- pytest
bounded|/bin/bash|bash|$ROOT/bin/fm-bounded-run.sh|--timeout|300|--|$BIN/pytest
shell_bounded|/bin/bash|bash|-c|$ROOT/bin/fm-bounded-run.sh --timeout 300 -- $BIN/pytest; true"

start_table() { # <table>
  local line
  local -a argv
  while IFS= read -r line; do
    IFS='|' read -r -a argv <<< "$line"
    start_group "${argv[@]}"
  done <<< "$1"
}

names_of() { # <table>
  local line
  while IFS= read -r line; do printf '%s\n' "${line%%|*}"; done <<< "$1"
}

test_sweep_kills_only_over_age_unbounded_test_groups() {
  local out name pid inner
  start_table "$KILLED"
  start_table "$SURVIVORS"
  for name in $(names_of "$KILLED") $(names_of "$SURVIVORS"); do
    case "$name" in vitest_path) continue ;; esac
    wait_for "$TMP_ROOT/$name.child"
  done
  wait_for "$TMP_ROOT/parent_mentions_wrapper.child.inner"
  inner=$(cat "$TMP_ROOT/parent_mentions_wrapper.child")
  echo "$inner" >> "$PIDS"
  for name in bounded shell_bounded; do
    ps -o pgid= -p "$(cat "$TMP_ROOT/$name.child")" | tr -d ' ' >> "$PIDS"
  done
  sleep 4
  start_group young_pytest /bin/bash bash "$BIN/pytest"
  wait_for "$TMP_ROOT/young_pytest.child"

  out=$(PATH="$SHIM:$PATH" FM_RUNAWAY_TEST_SECONDS=3 "$SWEEP" 2>&1) || fail "the sweep failed: $out"

  for name in $(names_of "$KILLED"); do
    pid=$(cat "$TMP_ROOT/$name.pid")
    gone_within "$pid" 5 || fail "the over-age $name group leader survived the sweep"
    gone_within "$(cat "$TMP_ROOT/$name.child")" 5 || fail "a child of the over-age $name group survived the sweep"
    assert_contains "$out" "killed group $pid " "the kill of $name was not logged"
  done
  gone_within "$inner" 5 || fail "a pytest group under an agent whose argv only mentions fm-bounded-run.sh survived"
  gone_within "$(cat "$TMP_ROOT/parent_mentions_wrapper.child.inner")" 5 || fail "that pytest group's child survived"

  for name in young_pytest $(names_of "$SURVIVORS"); do
    alive "$(cat "$TMP_ROOT/$name.pid")" || fail "the sweep killed the $name group it must leave alone"
    case "$name" in vitest_path|parent_mentions_wrapper) continue ;; esac
    alive "$(cat "$TMP_ROOT/$name.child")" || fail "the sweep killed a child of the $name group"
  done
  pass "the sweep kills over-age unbounded test groups, wrapped runners included, whole and leaves young, bounded, and merely-mentioning groups alone"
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
