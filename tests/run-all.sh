#!/usr/bin/env bash
# Run every suite in tests/ and fail if any assertion fails.
#
#   ./tests/run-all.sh                 every tests/test-*.sh
#   ./tests/run-all.sh test-x.sh       named suites only
#
# Suites are found by GLOB, never by a list kept here, so adding one wires it in and
# nothing else has to be edited. The other half of that is the footer rule below.
#
# A SUITE THAT PRINTS NO FOOTER IS A FAILURE, whatever it exited with. That is the
# shape that lies: a suite killed early, a syntax error, a `set -e` exit before the
# counters print, all exit in ways that can be zero while having asserted nothing. A
# runner that reads only the exit code inherits that blindness and turns it into a
# green tick. The footer a suite must print as its last matching line:
#
#   <N> passed, <M> failed
#
# Read the result by looking for failures, never by counting successes: a suite that
# dies early makes the number of passes SMALLER rather than making anything say FAIL.
#
# Portability: bash 3.2, the macOS system bash.
set -u
cd "$(dirname "$0")/.." || exit 1

if [ "$#" -gt 0 ]; then
  SUITES="$*"
else
  SUITES=""
  for f in tests/test-*.sh; do
    [ -e "$f" ] || continue
    SUITES="$SUITES $(basename "$f")"
  done
fi
[ -n "${SUITES// /}" ] || { echo "run-all: no suites matched tests/test-*.sh" >&2; exit 1; }

total_pass=0; total_fail=0; n_ok=0; n_bad=0; bad_names=""

printf '%-34s %9s %7s   %s\n' "SUITE" "PASSED" "FAILED" "STATE"
printf '%s\n' "----------------------------------------------------------------------"

for name in $SUITES; do
  path="tests/$name"
  if [ ! -f "$path" ]; then
    printf '%-34s %9s %7s   %s\n' "$name" "-" "-" "FAIL (no such suite)"
    n_bad=$((n_bad + 1)); bad_names="$bad_names $name"
    continue
  fi
  out="$(bash "$path" 2>&1)"; rc=$?
  footer="$(printf '%s\n' "$out" | grep -E '^[0-9]+ passed, [0-9]+ failed$' | tail -1)"
  if [ -z "$footer" ]; then
    printf '%-34s %9s %7s   %s\n' "$name" "-" "-" "FAIL (no result footer, rc=$rc)"
    n_bad=$((n_bad + 1)); bad_names="$bad_names $name"
    printf '%s\n' "$out" | tail -15 | sed 's/^/    | /'
    continue
  fi
  p="${footer%% passed*}"; rest="${footer#* passed, }"; f="${rest%% failed*}"
  total_pass=$((total_pass + p)); total_fail=$((total_fail + f))
  if [ "$f" -eq 0 ] && [ "$rc" -eq 0 ]; then
    printf '%-34s %9s %7s   %s\n' "$name" "$p" "$f" "ok"
    n_ok=$((n_ok + 1))
  else
    printf '%-34s %9s %7s   %s\n' "$name" "$p" "$f" "FAIL (rc=$rc)"
    n_bad=$((n_bad + 1)); bad_names="$bad_names $name"
    printf '%s\n' "$out" | grep -E '^ *FAIL' | head -20 | sed 's/^/    | /'
  fi
done

printf '%s\n' "----------------------------------------------------------------------"
printf '%d suite(s): %d ok, %d failing — %d assertion(s) passed, %d failed\n' \
  "$((n_ok + n_bad))" "$n_ok" "$n_bad" "$total_pass" "$total_fail"

if [ "$n_bad" -gt 0 ]; then
  echo
  echo "FAILING:$bad_names"
  exit 1
fi
exit 0
