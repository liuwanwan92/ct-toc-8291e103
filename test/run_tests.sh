#!/usr/bin/env bash
#
# Canonical zero-dependency test entry point for the docs-site build pipeline.
#
# Runs the REAL build (build_for_docssite.sh) inside throwaway, reproducible sandboxes and asserts
# that test/check_docssite_consistency.sh classifies each kind of drift into the right tier with a
# stable, log-diffable report. The actual repo files are NEVER modified -- every scenario stages a
# fresh copy in `mktemp -d` (cleaned on exit) and a pinned-date git commit so the build's `date:`
# field is deterministic without touching global git config.
#
# Usage: bash test/run_tests.sh      (exit 0 = all scenarios pass)

set -euo pipefail
export LC_ALL=C

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
DIAG="$HERE/check_docssite_consistency.sh"
# shellcheck source=lib/assert.sh
source "$HERE/lib/assert.sh"

# Pinned identity + commit date -> reproducible build output, and we never read/write global config.
export GIT_AUTHOR_NAME="docssite-test" GIT_AUTHOR_EMAIL="test@example.com"
export GIT_COMMITTER_NAME="docssite-test" GIT_COMMITTER_EMAIL="test@example.com"
export GIT_AUTHOR_DATE="2020-01-02T03:04:05 +0000"
export GIT_COMMITTER_DATE="2020-01-02T03:04:05 +0000"

SANDBOXES=()
cleanup() { local d; for d in "${SANDBOXES[@]:-}"; do [ -n "$d" ] && rm -rf "$d"; done; }
trap cleanup EXIT

# new_sandbox -> path to a fresh staged sandbox (inputs copied, committed, nothing built yet).
new_sandbox() {
  local sb
  sb="$(mktemp -d)"
  SANDBOXES+=("$sb")
  cp "$REPO/README.md" "$REPO/gruntydocs.yml" "$REPO/build_for_docssite.sh" "$sb/"
  chmod +x "$sb/build_for_docssite.sh"
  (cd "$sb" && git init -q && git add -A && git commit -q -m fixture) >/dev/null 2>&1
  printf '%s' "$sb"
}

build_in() { (cd "$1" && ./build_for_docssite.sh) >/dev/null 2>&1; }

# diag SANDBOX -> diagnostic stdout; its exit code is preserved by callers via the && / || idiom.
diag() { "$DIAG" --repo "$1" --generated "$1/generated"; }

genfile_of() { printf '%s' "$1/generated/introduction/library-catalog/index.md"; }

# tree_fingerprint SANDBOX -> sorted file list + per-file checksum (for idempotency comparison).
tree_fingerprint() {
  (cd "$1/generated" 2>/dev/null \
    && find . -type f -print | LC_ALL=C sort \
    && find . -type f -exec cksum {} \; | LC_ALL=C sort) || true
}

# --------------------------------------------------------------------------------------------
t_begin "S0 happy path"
sb="$(new_sandbox)"; build_in "$sb"
out="$(diag "$sb")" && rc=0 || rc=$?
assert_eq_code 0 "$rc" "S0 diagnostic exits 0 on a clean build"
assert_contains "$out" "SUMMARY wiring=OK content=OK residue=OK" "S0 summary all OK"

# --------------------------------------------------------------------------------------------
t_begin "S1 idempotency / consecutive runs"
sb="$(new_sandbox)"; build_in "$sb"
out1="$(diag "$sb")" || true
fp1="$(tree_fingerprint "$sb")"
build_in "$sb"                       # build a second time over the existing tree
out2="$(diag "$sb")" || true
fp2="$(tree_fingerprint "$sb")"
assert_eq "$out1" "$out2" "S1 diagnostic output is byte-identical across consecutive builds"
assert_eq "$fp1" "$fp2" "S1 generated tree is identical across consecutive builds"

# --------------------------------------------------------------------------------------------
t_begin "S2 temp-dir / CWD independence"
sb="$(new_sandbox)"; build_in "$sb"
out_here="$(diag "$sb")" || true
other="$(mktemp -d)"; SANDBOXES+=("$other")
out_there="$(cd "$other" && "$DIAG" --repo "$sb" --generated "$sb/generated")" || true
assert_eq "$out_here" "$out_there" "S2 report is independent of the working directory"

# --------------------------------------------------------------------------------------------
t_begin "S3a residue present + content drifted, no rebuild"
sb="$(new_sandbox)"; build_in "$sb"
gf="$(genfile_of "$sb")"
sed -i 's/THIS REPO IS NOW DEPRECATED/OLD STALE HEADING/' "$gf"      # stale body
mkdir -p "$sb/generated/old"; printf 'stale\n' >"$sb/generated/old/legacy.md"  # orphan .md
printf 'notes\n' >"$sb/generated/notes.txt"                          # non-md residue
out="$(diag "$sb")" && rc=0 || rc=$?
assert_eq_code 1 "$rc" "S3a diagnostic exits 1"
assert_contains "$out" "=> DRIFT [CONTENT] body-matches-README" "S3a stale body -> CONTENT drift"
assert_contains "$out" "=> DRIFT [RESIDUE] only-markdown" "S3a non-md file -> RESIDUE drift"
assert_contains "$out" "=> DRIFT [RESIDUE] file-set" "S3a orphan file -> RESIDUE drift"
assert_contains "$out" "legacy.md" "S3a report names the orphan file"
assert_contains "$out" "SUMMARY wiring=OK content=DRIFT residue=DRIFT" "S3a tiers are distinct, wiring stays OK"

# --------------------------------------------------------------------------------------------
t_begin "S3b residue tolerated, rebuild fixes content but orphans persist"
sb="$(new_sandbox)"; build_in "$sb"
mkdir -p "$sb/generated/old"; printf 'stale\n' >"$sb/generated/old/legacy.md"
printf 'notes\n' >"$sb/generated/notes.txt"
sed -i 's/THIS REPO IS NOW DEPRECATED/OLD STALE HEADING/' "$(genfile_of "$sb")"
build_in "$sb"                       # rebuild: cp restores body; clean only touches the target dir
out="$(diag "$sb")" && rc=0 || rc=$?
assert_eq_code 1 "$rc" "S3b diagnostic exits 1 (residue persists)"
assert_contains "$out" "=> MATCH [CONTENT] body-matches-README" "S3b rebuild restored body fidelity"
assert_contains "$out" "SUMMARY wiring=OK content=OK residue=DRIFT" "S3b content recovers, residue still flagged"
assert_contains "$out" "legacy.md" "S3b orphan .md survives rebuild"
assert_contains "$out" "notes.txt" "S3b stray non-md outside target dir survives clean"

# --------------------------------------------------------------------------------------------
t_begin "S4 CONTENT drift: frontmatter metadata"
sb="$(new_sandbox)"; build_in "$sb"
sed -i 's#origin: ".*"#origin: "https://example.com/WRONG"#' "$(genfile_of "$sb")"
out="$(diag "$sb")" && rc=0 || rc=$?
assert_eq_code 1 "$rc" "S4 diagnostic exits 1"
assert_contains "$out" "=> DRIFT [CONTENT] frontmatter.origin" "S4 origin contract drift flagged"
assert_contains "$out" "=> MATCH [CONTENT] body-matches-README" "S4 body still matches"
assert_contains "$out" "SUMMARY wiring=OK content=DRIFT residue=OK" "S4 content-only drift"

# --------------------------------------------------------------------------------------------
t_begin "S5 CONTENT drift: body fidelity"
sb="$(new_sandbox)"; build_in "$sb"
sed -i '/Gruntwork Repo Browser/d' "$(genfile_of "$sb")"             # delete a body line
out="$(diag "$sb")" && rc=0 || rc=$?
assert_eq_code 1 "$rc" "S5 diagnostic exits 1"
assert_contains "$out" "=> DRIFT [CONTENT] body-matches-README" "S5 body drift flagged"
assert_contains "$out" "=> MATCH [CONTENT] frontmatter.origin" "S5 frontmatter still matches"
assert_contains "$out" "diff|" "S5 prints a stable unified diff on body drift"
assert_contains "$out" "SUMMARY wiring=OK content=DRIFT residue=OK" "S5 content-only drift"

# --------------------------------------------------------------------------------------------
t_begin "S6 WIRING drift: builder renamed/missing"
sb="$(new_sandbox)"; build_in "$sb"                                  # build first so content/residue stay clean
sed -i 's#^builder:.*#builder: ./does_not_exist.sh#' "$sb/gruntydocs.yml"
out="$(diag "$sb")" && rc=0 || rc=$?
assert_eq_code 1 "$rc" "S6 diagnostic exits 1"
assert_contains "$out" "=> DRIFT [WIRING] builder" "S6 missing builder flagged"
assert_contains "$out" "SUMMARY wiring=DRIFT content=OK residue=OK" "S6 wiring-only drift"

# --------------------------------------------------------------------------------------------
t_begin "S7 WIRING drift: targets no longer cover output"
sb="$(new_sandbox)"; build_in "$sb"
sed -i 's#- \./generated#- ./content#' "$sb/gruntydocs.yml"          # declared target stops covering output
out="$(diag "$sb")" && rc=0 || rc=$?
assert_eq_code 1 "$rc" "S7 diagnostic exits 1"
assert_contains "$out" "=> DRIFT [WIRING] targets-cover-output" "S7 uncovered output flagged"
assert_contains "$out" "SUMMARY wiring=DRIFT content=OK residue=OK" "S7 wiring-only drift"

# --------------------------------------------------------------------------------------------
t_begin "S8 diagnostic determinism on identical input"
sb="$(new_sandbox)"; build_in "$sb"
a="$(diag "$sb")" || true
b="$(diag "$sb")" || true
assert_eq "$a" "$b" "S8 two diagnostic runs are byte-identical"

# --------------------------------------------------------------------------------------------
printf '\n==== %d passed, %d failed ====\n' "$ASSERT_PASS" "$ASSERT_FAIL"
[ "$ASSERT_FAIL" -eq 0 ]
