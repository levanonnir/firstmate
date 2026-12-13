#!/usr/bin/env bash
# Kill this user's test runs that have outlived the hard cap, whole process
# group included.
#
# Usage: fm-runaway-test-sweep.sh
#
# Brief rule 9 asks workers to wrap every test run in bin/fm-bounded-run.sh,
# but nothing makes a worker or its sub-agent obey. This sweep is the
# enforcement: bin/fm-watch.sh runs it on its check cadence in a remote
# second-mate home, so a runaway `manage.py test --parallel 9` on the remote
# host dies with all its workers instead of holding memory for hours.
#
# A target is a process group whose leader belongs to this user, has run for at
# least FM_RUNAWAY_TEST_SECONDS (default 3600, the fm-bounded-run.sh default),
# and is a test command in command position:
#   - the leader's argv[0], or the first word after launchers (python, Python,
#     node, npx, bun, bunx, uv, poetry, pipenv, coverage, or a shell running a
#     script file), their options (-W, -X, -C, and -f with their values), and a
#     following `run` or `exec`, has basename pytest, py.test, vitest, tox, or
#     run-release-tests.sh, or is manage.py or playwright followed by `test`;
#   - or that word is npm, pnpm, or yarn followed by `test` or by `run test*`,
#     or make followed by a `test*` target;
#   - for a shell leader running `-c <script>`, any script word (quotes and
#     shell operators stripped) starts such a command.
# A token anywhere else in an argument, a path component, or an agent's
# launch brief never matches.
#
# A group is skipped when it is already bounded: its leader, an ancestor of the
# leader, or a member of its group is an fm-bounded-run.sh process, meaning its
# argv[0], or the script a shell runs, has basename fm-bounded-run.sh. A group
# containing this sweep or any of its ancestors is never touched.
#
# Each target gets TERM, then KILL after 10 seconds if any member survives,
# and one line on stdout: `fm-runaway-test-sweep: killed group <pgid> ...`.
# Exits 0, or 2 when the process list cannot be read.
set -u

CAP=${FM_RUNAWAY_TEST_SECONDS:-3600}
case "$CAP" in ''|0*|*[!0-9]*) printf 'fm-runaway-test-sweep: FM_RUNAWAY_TEST_SECONDS must be a positive integer\n' >&2; exit 2 ;; esac
KILL_GRACE=10

listing=$(ps -A -ww -o pid= -o ppid= -o pgid= -o uid= -o etime= -o args= 2>/dev/null) || exit 2
[ -n "$listing" ] || exit 2

targets=$(printf '%s\n' "$listing" | awk -v me="$$" -v uid="$(id -u)" -v cap="$CAP" '
function base(w) { sub(/\/+$/, "", w); sub(/.*\//, "", w); return w }
function secs(e,   d, n, p, t, i) {
  d = 0
  if (index(e, "-")) { d = substr(e, 1, index(e, "-") - 1); e = substr(e, index(e, "-") + 1) }
  n = split(e, p, ":"); t = 0
  for (i = 1; i <= n; i++) t = t * 60 + p[i]
  return d * 86400 + t
}
function is_shell(b) { sub(/^-/, "", b); return b ~ /^(sh|bash|zsh|dash)$/ }
function is_launcher(b) {
  return b ~ /^(python|Python)[0-9.]*$/ || b ~ /^(node|npx|bun|bunx|uv|poetry|pipenv|coverage)$/ || is_shell(b)
}
function skip_opts(w, n, i) {
  while (i <= n && w[i] ~ /^-/) i += (w[i] ~ /^-[WXCf]$/) ? 2 : 1
  return i
}
function test_at(w, n, i,   b) {
  for (;;) {
    i = skip_opts(w, n, i)
    if (i > n) return 0
    b = base(w[i])
    if (!is_launcher(b)) break
    i++
    if (w[i] == "run" || w[i] == "exec") i++
  }
  if (b == "pytest" || b == "py.test" || b == "vitest" || b == "tox" || b == "run-release-tests.sh") return 1
  if (b == "manage.py" || b == "playwright") return i < n && w[i + 1] == "test"
  if (b == "npm" || b == "pnpm" || b == "yarn") {
    i = skip_opts(w, n, i + 1)
    if (w[i] == "test" || (w[i] == "run" && w[i + 1] ~ /^test/)) return 1
    if (w[i] == "exec" || w[i] == "dlx") i++
    return i <= n && test_at(w, n, i)
  }
  if (b == "make") { i = skip_opts(w, n, i + 1); return i <= n && w[i] ~ /^test/ }
  return 0
}
function shell_script(a,   n, w, i, s) {
  n = split(a, w, /[ \t]+/)
  for (i = 2; i <= n; i++) {
    if (w[i] !~ /^-/) return ""
    if (w[i] ~ /^-[a-zA-Z]*c[a-zA-Z]*$/) { s = ""; for (i++; i <= n; i++) s = s " " w[i]; return s " " }
  }
  return ""
}
function is_test(a,   n, w, i, s) {
  n = split(a, w, /[ \t]+/)
  if (is_shell(base(w[1]))) {
    s = shell_script(a)
    if (s != "") {
      gsub(/\\012/, " ", s); gsub(/[\047"`()?{}]/, " ", s); gsub(/[;&|<>]/, " ", s)
      n = split(s, w, /[ \t]+/)
      for (i = 1; i <= n; i++) if (w[i] != "" && w[i] !~ /^-/ && test_at(w, n, i)) return 1
      return 0
    }
  }
  return test_at(w, n, 1)
}
function is_bounded_run(a,   n, w, i) {
  n = split(a, w, /[ \t]+/)
  if (base(w[1]) == "fm-bounded-run.sh") return 1
  if (!is_shell(base(w[1]))) return 0
  for (i = 2; i <= n && w[i] ~ /^-/; i++) if (w[i] ~ /^-[a-zA-Z]*c[a-zA-Z]*$/) return 0
  return i <= n && base(w[i]) == "fm-bounded-run.sh"
}
$1 !~ /^[0-9]+$/ || $2 !~ /^[0-9]+$/ || $3 !~ /^[0-9]+$/ || NF < 6 { next }
{
  pid = $1; ppid[pid] = $2; pgid[pid] = $3; owner[pid] = $4; age[pid] = secs($5)
  line = $0; sub(/^[ \t]*[0-9]+[ \t]+[0-9]+[ \t]+[0-9]+[ \t]+[0-9]+[ \t]+[^ \t]+[ \t]*/, "", line)
  args[pid] = line
  if (is_bounded_run(line)) bounded_group[$3] = 1
}
END {
  for (p = me; p in ppid && p > 1; p = ppid[p]) protected[pgid[p]] = 1
  for (p in args) {
    if (pgid[p] != p || owner[p] != uid || age[p] < cap) continue
    if ((p in protected) || (p in bounded_group) || !is_test(args[p])) continue
    skip = 0
    for (q = p; q in ppid && q > 1; q = ppid[q]) if (is_bounded_run(args[q])) { skip = 1; break }
    if (!skip) print p "\t" age[p] "\t" args[p]
  }
}')

[ -n "$targets" ] || exit 0

group_alive() { kill -0 -- "-$1" 2>/dev/null; }

while IFS=$'\t' read -r pgid age args; do
  kill -TERM -- "-$pgid" 2>/dev/null || continue
  waited=0
  while group_alive "$pgid" && [ "$waited" -lt $((KILL_GRACE * 10)) ]; do
    sleep 0.1
    waited=$((waited + 1))
  done
  group_alive "$pgid" && kill -KILL -- "-$pgid" 2>/dev/null
  printf 'fm-runaway-test-sweep: killed group %s (ran %ss, cap %ss): %s\n' "$pgid" "$age" "$CAP" "$args"
done <<< "$targets"
exit 0
