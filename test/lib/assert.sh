#!/usr/bin/env bash
#
# Minimal, zero-dependency assert helpers + counters for the docs-site test suite.
# Sourced by test/run_tests.sh. No frameworks, no network, no temp state of its own.
#

ASSERT_PASS=0
ASSERT_FAIL=0

# t_begin NAME -- print a scenario header.
t_begin() { printf '\n== %s ==\n' "$1"; }

pass() { ASSERT_PASS=$((ASSERT_PASS + 1)); printf '  ok   %s\n' "$1"; }
fail() { ASSERT_FAIL=$((ASSERT_FAIL + 1)); printf '  FAIL %s\n' "$1"; }

# assert_eq EXPECTED ACTUAL MSG
assert_eq() {
  if [ "$1" = "$2" ]; then
    pass "$3"
  else
    fail "$3"
    printf '       expected: [%s]\n' "$1"
    printf '       actual  : [%s]\n' "$2"
  fi
}

# assert_eq_code EXPECTED_CODE ACTUAL_CODE MSG
assert_eq_code() {
  if [ "$1" -eq "$2" ]; then pass "$3"; else fail "$3 (expected exit $1, got $2)"; fi
}

# assert_contains HAYSTACK NEEDLE MSG  (NEEDLE matched literally)
assert_contains() {
  if printf '%s' "$1" | grep -Fq -- "$2"; then pass "$3"; else fail "$3 (missing: [$2])"; fi
}

# assert_not_contains HAYSTACK NEEDLE MSG
assert_not_contains() {
  if printf '%s' "$1" | grep -Fq -- "$2"; then fail "$3 (unexpected: [$2])"; else pass "$3"; fi
}

# assert_files_eq FILE_A FILE_B MSG
assert_files_eq() {
  if diff -q "$1" "$2" >/dev/null 2>&1; then pass "$3"; else fail "$3 (files differ)"; fi
}
