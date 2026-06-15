#!/bin/bash
# =============================================================================
# test_build.sh — Diagnostic test suite for build_for_docssite.sh
#
# Validates consistency between build script output, configuration, and source
# content. Each assertion reports a stable diagnostic code so that failures can
# be classified and compared across runs without inspecting free-text messages.
#
# Usage:
#   ./tests/test_build.sh              # run all tests
#   ./tests/test_build.sh --from-temp  # internal: skip temp-dir tests (recursion guard)
#
# Exit codes:
#   0  all tests passed
#   1  one or more tests failed
# =============================================================================

set -euo pipefail

# ---------------------------------------------------------------------------
# Paths
# ---------------------------------------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
FIXTURES_DIR="$SCRIPT_DIR/fixtures"

BUILD_SCRIPT="$REPO_ROOT/build_for_docssite.sh"
README_FILE="$REPO_ROOT/README.md"
CONFIG_FILE="$REPO_ROOT/gruntydocs.yml"

EXPECTED_OUTPUT_REL="generated/introduction/library-catalog/index.md"
EXPECTED_TARGET_DIR_REL="generated/introduction/library-catalog"

SKIP_TEMP_DIR="${1:-}"

# ---------------------------------------------------------------------------
# Test runner state
# ---------------------------------------------------------------------------
_pass=0
_fail=0
_skip=0
_current_test=""
_failures=()

# ---------------------------------------------------------------------------
# Test runner primitives
# ---------------------------------------------------------------------------

begin_test() {
    _current_test="$1"
    # Use a subshell-style prefix so test names are greppable in CI logs
    printf -- "- %s ... " "$_current_test"
}

pass() {
    echo "PASS"
    _pass=$((_pass + 1))
}

# Usage: fail "DIAG_CODE" "human-readable detail"
fail() {
    local code="$1"
    local detail="${2:-}"
    echo "FAIL [$code] $detail"
    _fail=$((_fail + 1))
    _failures+=("$_current_test :: [$code] $detail")
}

skip_test() {
    local reason="${1:-}"
    echo "SKIP $reason"
    _skip=$((_skip + 1))
}

# ---------------------------------------------------------------------------
# Isolated build workspace
#
# Creates a temporary copy of the repo (or selected files) and runs the build
# there.  Outputs the workspace path on stdout so callers can capture it.
# ---------------------------------------------------------------------------

make_workspace() {
    local ws
    ws="$(mktemp -d)"

    # Copy build script
    cp "$BUILD_SCRIPT" "$ws/build_for_docssite.sh"
    chmod +x "$ws/build_for_docssite.sh"

    # Copy README (caller can override)
    cp "$README_FILE" "$ws/README.md"

    # Copy config (caller can override)
    cp "$CONFIG_FILE" "$ws/gruntydocs.yml"

    # Initialize a throwaway git repo so get_last_commit_date works
    (
        cd "$ws"
        git init -q
        git config user.email "test@test.local"
        git config user.name "Test"
        git config core.autocrlf false
        git add -A
        git commit -q -m "snapshot" --allow-empty
    )

    echo "$ws"
}

# Run the build inside a workspace directory.  Prints the output path.
run_build_in() {
    local ws="$1"
    (
        cd "$ws"
        bash ./build_for_docssite.sh >/dev/null 2>&1
    )
    echo "$ws/$EXPECTED_OUTPUT_REL"
}

# ---------------------------------------------------------------------------
# Diagnostic assertion helpers
#
# Each helper encodes ONE check and, on failure, emits a stable diagnostic
# code.  Codes are grouped by category so that a CI dashboard can aggregate
# them without parsing free text.
#
# Categories:
#   BUILD-nnn       Build script execution / structural problems
#   FRONTMATTER-nnn Frontmatter format or field-value problems
#   CONTENT-nnn     Body content drift between source and output
#   DEPRECATION-nnn Deprecation marker presence / consistency
#   CONFIG-nnn      gruntydocs.yml ↔ build script agreement
#   ARTIFACT-nnn    Stale or unexpected files in output directory
# ---------------------------------------------------------------------------

# -- BUILD helpers ----------------------------------------------------------

# assert_output_exists <path>
assert_output_exists() {
    local f="$1"
    if [[ ! -f "$f" ]]; then
        fail "BUILD-001" "output file not found: $(basename "$f")"
        return 1
    fi
    return 0
}

# assert_output_not_empty <path>
assert_output_not_empty() {
    local f="$1"
    if [[ ! -s "$f" ]]; then
        fail "BUILD-002" "output file is empty"
        return 1
    fi
    return 0
}

# assert_build_exit_code <workspace>
# Runs the build and checks for zero exit.
assert_build_succeeds() {
    local ws="$1"
    local rc=0
    (cd "$ws" && bash ./build_for_docssite.sh >/dev/null 2>&1) || rc=$?
    if [[ $rc -ne 0 ]]; then
        fail "BUILD-003" "build script exited with code $rc"
        return 1
    fi
    return 0
}

# -- FRONTMATTER helpers ----------------------------------------------------

# extract_frontmatter_field <field> <file>
# Prints the value (without quotes) or empty string.
extract_frontmatter_field() {
    local field="$1" file="$2"
    # Match "field: value" or "field: "value"" inside the opening --- block
    sed -n '1,/^---$/{ /^---$/d; p; }' "$file" \
        | grep -E "^${field}:" \
        | sed -E "s/^${field}:[[:space:]]*//" \
        | sed -E 's/^"(.*)"$/\1/' \
        | head -1
}

# assert_frontmatter_present <file>
assert_frontmatter_present() {
    local f="$1"
    local first
    first="$(head -1 "$f")"
    if [[ "$first" != "---" ]]; then
        fail "FRONTMATTER-001" "output does not start with YAML frontmatter delimiter"
        return 1
    fi
    return 0
}

# assert_frontmatter_field <file> <field> <expected_value>
assert_frontmatter_field() {
    local f="$1" field="$2" expected="$3"
    local actual
    actual="$(extract_frontmatter_field "$field" "$f")"
    if [[ "$actual" != "$expected" ]]; then
        fail "FRONTMATTER-002" "field '$field': expected '$expected', got '$actual'"
        return 1
    fi
    return 0
}

# assert_frontmatter_date_format <file>
assert_frontmatter_date_format() {
    local f="$1"
    local d
    d="$(extract_frontmatter_field "date" "$f")"
    if ! echo "$d" | grep -qE '^[0-9]{4}-[0-9]{2}-[0-9]{2}$'; then
        fail "FRONTMATTER-003" "date field is not YYYY-MM-DD: got '$d'"
        return 1
    fi
    return 0
}

# -- CONTENT helpers --------------------------------------------------------

# assert_content_preserved <output_file> <readme_file>
# Verifies that README body (line 2+) appears in the output after frontmatter.
# Line endings are normalized (CRLF → LF) because sed may strip \r on copy.
assert_content_preserved() {
    local output="$1" readme="$2"
    # README body = everything from line 2 onward, with \r stripped
    local readme_body
    readme_body="$(tail -n +2 "$readme" | tr -d '\r')"
    # Output body = everything from line 7 onward (6 frontmatter lines, then
    # original README line 2+ continues at output line 7).
    local output_body
    output_body="$(tail -n +7 "$output" | tr -d '\r')"
    if [[ "$readme_body" != "$output_body" ]]; then
        fail "CONTENT-001" "output body does not match README body (line 2+)"
        return 1
    fi
    return 0
}

# assert_origin_matches <output_file> <build_script>
# The origin URL in frontmatter should reference the same repo path as the
# build script's hardcoded origin.
assert_origin_matches() {
    local output="$1" script="$2"
    local fm_origin
    fm_origin="$(extract_frontmatter_field "origin" "$output")"
    local script_origin
    script_origin="$(sed 's/\\//g' "$script" \
                     | grep -oE 'https://github\.com/[^ "\\]+README\.md' \
                     | head -1)"
    if [[ -z "$script_origin" ]]; then
        fail "CONTENT-002" "could not extract origin URL from build script"
        return 1
    fi
    if [[ "$fm_origin" != "$script_origin" ]]; then
        fail "CONTENT-003" "frontmatter origin '$fm_origin' != build script origin '$script_origin'"
        return 1
    fi
    return 0
}

# -- DEPRECATION helpers ----------------------------------------------------

# assert_deprecation_present <file>
assert_deprecation_present() {
    local f="$1"
    if ! grep -qi 'deprecated' "$f"; then
        fail "DEPRECATION-001" "file does not contain any deprecation marker"
        return 1
    fi
    return 0
}

# assert_deprecation_in_output <output> <readme>
# If README mentions deprecation, the output must too (it's a copy).
assert_deprecation_in_output() {
    local output="$1" readme="$2"
    if grep -qi 'deprecated' "$readme"; then
        if ! grep -qi 'deprecated' "$output"; then
            fail "DEPRECATION-002" "README contains deprecation marker but output does not"
            return 1
        fi
    fi
    return 0
}

# -- CONFIG helpers ---------------------------------------------------------

# assert_config_builder_matches <config> <build_script_path>
assert_config_builder_matches() {
    local config="$1" script="$2"
    local script_basename
    script_basename="$(basename "$script")"
    local config_builder
    config_builder="$(grep -E '^builder:' "$config" | sed -E 's/^builder:[[:space:]]*//' | sed 's|^\./||')"
    if [[ "$config_builder" != "$script_basename" ]]; then
        fail "CONFIG-001" "gruntydocs.yml builder '$config_builder' does not match script '$script_basename'"
        return 1
    fi
    return 0
}

# assert_config_target_exists <config>
assert_config_target_exists() {
    local config="$1"
    local targets
    targets="$(grep -E '^\s+-\s+' "$config" | sed -E 's/^\s+-\s+//' | sed 's|^\./||')"
    while IFS= read -r target; do
        if [[ ! -d "$REPO_ROOT/$target" ]] && [[ ! -f "$REPO_ROOT/$target" ]]; then
            # Target doesn't exist yet (pre-build); that's OK for a clean repo.
            # We just verify it's a sane relative path.
            if [[ "$target" == /* ]] || [[ "$target" == *..* ]]; then
                fail "CONFIG-002" "target path '$target' looks suspicious (absolute or parent-ref)"
                return 1
            fi
        fi
    done <<< "$targets"
    return 0
}

# assert_config_target_matches_output_dir <config>
# The target directory in gruntydocs.yml should be the parent of the build
# script's output path.
assert_config_target_matches_output_dir() {
    local config="$1"
    local target
    target="$(grep -E '^\s+-\s+' "$config" | sed -E 's/^\s+-\s+//' | sed 's|^\./||' | head -1)"
    # The build script outputs to generated/introduction/library-catalog/index.md
    # The config target should be "generated" (the top-level output dir).
    local expected_prefix
    expected_prefix="$(echo "$EXPECTED_TARGET_DIR_REL" | cut -d/ -f1)"
    if [[ "$target" != "$expected_prefix" ]]; then
        fail "CONFIG-003" "config target '$target' does not match output dir prefix '$expected_prefix'"
        return 1
    fi
    return 0
}

# -- ARTIFACT helpers -------------------------------------------------------

# assert_only_markdown <dir>
assert_only_markdown() {
    local dir="$1"
    local non_md
    non_md="$(find "$dir" -type f ! -name '*.md' 2>/dev/null || true)"
    if [[ -n "$non_md" ]]; then
        local count
        count="$(echo "$non_md" | wc -l | tr -d ' ')"
        fail "ARTIFACT-001" "found $count non-markdown file(s) in output dir"
        return 1
    fi
    return 0
}

# assert_no_stale_content <dir> <marker_string>
# Ensures no file in dir contains the given marker (used to detect leftover
# artifacts from a previous run).
assert_no_stale_content() {
    local dir="$1" marker="$2"
    if grep -rl "$marker" "$dir" >/dev/null 2>&1; then
        fail "ARTIFACT-002" "stale content detected in output dir (marker: '$marker')"
        return 1
    fi
    return 0
}

# ---------------------------------------------------------------------------
# Workspace cleanup helper
# ---------------------------------------------------------------------------
cleanup_ws() {
    local ws="$1"
    rm -rf "$ws"
}

# ===========================================================================
# TEST CASES
# ===========================================================================

# ---- Group 1: Build output structure & frontmatter -----------------------

test_build_produces_output() {
    begin_test "build produces expected output file"
    local ws
    ws="$(make_workspace)"
    run_build_in "$ws" >/dev/null

    assert_output_exists "$ws/$EXPECTED_OUTPUT_REL" && \
    assert_output_not_empty "$ws/$EXPECTED_OUTPUT_REL" && \
    pass || true

    cleanup_ws "$ws"
}

test_frontmatter_structure() {
    begin_test "output has well-formed YAML frontmatter"
    local ws
    ws="$(make_workspace)"
    run_build_in "$ws" >/dev/null

    local ok=0
    assert_frontmatter_present "$ws/$EXPECTED_OUTPUT_REL" || ok=1
    assert_frontmatter_field "$ws/$EXPECTED_OUTPUT_REL" "title" "Gruntwork IaC Library Catalog" || ok=1
    assert_frontmatter_field "$ws/$EXPECTED_OUTPUT_REL" "tags" '["terraform"]' || ok=1
    assert_frontmatter_date_format "$ws/$EXPECTED_OUTPUT_REL" || ok=1

    [[ $ok -eq 0 ]] && pass || true
    cleanup_ws "$ws"
}

test_origin_url_consistency() {
    begin_test "frontmatter origin URL matches build script"
    local ws
    ws="$(make_workspace)"
    run_build_in "$ws" >/dev/null

    assert_origin_matches "$ws/$EXPECTED_OUTPUT_REL" "$ws/build_for_docssite.sh" && \
    pass || true

    cleanup_ws "$ws"
}

test_content_preserved() {
    begin_test "README body content is preserved in output"
    local ws
    ws="$(make_workspace)"
    run_build_in "$ws" >/dev/null

    assert_content_preserved "$ws/$EXPECTED_OUTPUT_REL" "$ws/README.md" && \
    pass || true

    cleanup_ws "$ws"
}

# ---- Group 2: Deprecation consistency ------------------------------------

test_deprecation_in_source_and_output() {
    begin_test "deprecation marker present in both README and output"
    local ws
    ws="$(make_workspace)"
    run_build_in "$ws" >/dev/null

    local ok=0
    assert_deprecation_present "$ws/README.md" || ok=1
    assert_deprecation_in_output "$ws/$EXPECTED_OUTPUT_REL" "$ws/README.md" || ok=1

    [[ $ok -eq 0 ]] && pass || true
    cleanup_ws "$ws"
}

test_deprecation_missing_from_readme() {
    begin_test "REGRESSION: README without deprecation marker is detected"
    local ws
    ws="$(make_workspace)"
    # Swap in the fixture README that lacks the deprecation notice
    cp "$FIXTURES_DIR/README.no_deprecated.md" "$ws/README.md"
    (cd "$ws" && git add -A && git commit -q -m "swap readme" --allow-empty)
    run_build_in "$ws" >/dev/null

    # We EXPECT this to fail — the README no longer has "deprecated"
    local found_deprecated=1
    grep -qi 'deprecated' "$ws/README.md" && found_deprecated=0

    if [[ $found_deprecated -eq 1 ]]; then
        # Good — deprecation is indeed missing.  Now verify our diagnostic
        # would catch it if someone expected it to be there.
        if ! grep -qi 'deprecated' "$ws/$EXPECTED_OUTPUT_REL"; then
            # Output also lacks it → our assertion would fire DEPRECATION-001
            pass  # diagnostic correctly detects the absence
        else
            fail "DEPRECATION-003" "output has deprecation but README does not (impossible state)"
        fi
    else
        fail "DEPRECATION-004" "fixture README unexpectedly contains deprecation marker"
    fi

    cleanup_ws "$ws"
}

# ---- Group 3: Output cleanliness -----------------------------------------

test_output_cleanliness() {
    begin_test "output directory contains only markdown files"
    local ws
    ws="$(make_workspace)"
    run_build_in "$ws" >/dev/null

    assert_only_markdown "$ws/$EXPECTED_TARGET_DIR_REL" && \
    pass || true

    cleanup_ws "$ws"
}

test_stale_artifacts_removed() {
    begin_test "stale non-markdown artifacts are cleaned up"
    local ws
    ws="$(make_workspace)"

    # Pre-seed a stale file in the output directory before the build
    mkdir -p "$ws/$EXPECTED_TARGET_DIR_REL"
    cp "$FIXTURES_DIR/stale_artifacts/stale_file.txt" \
       "$ws/$EXPECTED_TARGET_DIR_REL/stale_file.txt"

    run_build_in "$ws" >/dev/null

    local ok=0
    assert_only_markdown "$ws/$EXPECTED_TARGET_DIR_REL" || ok=1
    assert_no_stale_content "$ws/$EXPECTED_TARGET_DIR_REL" "leftover file" || ok=1

    [[ $ok -eq 0 ]] && pass || true
    cleanup_ws "$ws"
}

test_stale_content_detected() {
    begin_test "REGRESSION: stale output with wrong content is flagged"
    local ws
    ws="$(make_workspace)"

    # Pre-seed output with plausible-looking but wrong content
    mkdir -p "$ws/$EXPECTED_TARGET_DIR_REL"
    cat > "$ws/$EXPECTED_TARGET_DIR_REL/index.md" <<'STALE'
---
title: "Old Title That Is Wrong"
date: 2020-01-01
origin: "https://github.com/gruntwork-io/toc/blob/master/README.md"
tags: ["terraform"]
---
This content is from an old build and should not match.
STALE

    # Now do a fresh build
    run_build_in "$ws" >/dev/null

    # After a fresh build the title must be current, not stale
    assert_frontmatter_field "$ws/$EXPECTED_OUTPUT_REL" "title" "Gruntwork IaC Library Catalog" && \
    pass || true

    cleanup_ws "$ws"
}

# ---- Group 4: Idempotency & repeatability --------------------------------

test_idempotent() {
    begin_test "consecutive builds produce identical output"
    local ws
    ws="$(make_workspace)"

    run_build_in "$ws" >/dev/null
    local first_hash
    first_hash="$(md5sum "$ws/$EXPECTED_OUTPUT_REL" | awk '{print $1}')"

    run_build_in "$ws" >/dev/null
    local second_hash
    second_hash="$(md5sum "$ws/$EXPECTED_OUTPUT_REL" | awk '{print $1}')"

    if [[ "$first_hash" == "$second_hash" ]]; then
        pass
    else
        fail "BUILD-004" "output differs between consecutive runs (hash: $first_hash vs $second_hash)"
    fi

    cleanup_ws "$ws"
}

test_three_runs_identical() {
    begin_test "three consecutive runs produce byte-identical output"
    local ws
    ws="$(make_workspace)"

    local hashes=()
    for i in 1 2 3; do
        run_build_in "$ws" >/dev/null
        hashes+=("$(md5sum "$ws/$EXPECTED_OUTPUT_REL" | awk '{print $1}')")
    done

    if [[ "${hashes[0]}" == "${hashes[1]}" ]] && [[ "${hashes[1]}" == "${hashes[2]}" ]]; then
        pass
    else
        fail "BUILD-005" "output unstable across 3 runs: ${hashes[*]}"
    fi

    cleanup_ws "$ws"
}

# ---- Group 5: Temp directory execution ------------------------------------

test_runs_in_temp_dir() {
    begin_test "build succeeds in an isolated temp directory"
    local ws
    ws="$(make_workspace)"

    assert_build_succeeds "$ws" || { cleanup_ws "$ws"; return; }
    assert_output_exists "$ws/$EXPECTED_OUTPUT_REL" || { cleanup_ws "$ws"; return; }
    assert_frontmatter_present "$ws/$EXPECTED_OUTPUT_REL" || { cleanup_ws "$ws"; return; }

    pass
    cleanup_ws "$ws"
}

test_temp_dir_matches_repo_output() {
    begin_test "temp-dir output is identical to in-repo output"
    # Build in the real repo
    local real_output="$REPO_ROOT/$EXPECTED_OUTPUT_REL"
    (
        cd "$REPO_ROOT"
        bash ./build_for_docssite.sh >/dev/null 2>&1
    ) || {
        fail "BUILD-006" "in-repo build failed"
        return
    }

    # Build in a temp workspace
    local ws
    ws="$(make_workspace)"
    run_build_in "$ws" >/dev/null

    local real_hash temp_hash
    real_hash="$(md5sum "$real_output" | awk '{print $1}')"
    temp_hash="$(md5sum "$ws/$EXPECTED_OUTPUT_REL" | awk '{print $1}')"

    if [[ "$real_hash" == "$temp_hash" ]]; then
        pass
    else
        fail "CONTENT-004" "temp-dir output hash '$temp_hash' != in-repo output hash '$real_hash'"
    fi

    cleanup_ws "$ws"
    # Clean up the in-repo generated output
    rm -rf "$REPO_ROOT/generated"
}

# ---- Group 6: Config consistency -----------------------------------------

test_config_builder_reference() {
    begin_test "gruntydocs.yml builder points to existing script"
    assert_config_builder_matches "$CONFIG_FILE" "$BUILD_SCRIPT" && \
    pass || true
}

test_config_target_sanity() {
    begin_test "gruntydocs.yml target paths are well-formed"
    assert_config_target_exists "$CONFIG_FILE" && \
    pass || true
}

test_config_target_matches_output() {
    begin_test "gruntydocs.yml target matches build output directory"
    assert_config_target_matches_output_dir "$CONFIG_FILE" && \
    pass || true
}

test_config_wrong_target_detected() {
    begin_test "REGRESSION: config with wrong target dir is caught"
    # Use the fixture config that points to ./wrong_output_dir
    local bad_target
    bad_target="$(grep -E '^\s+-\s+' "$FIXTURES_DIR/gruntydocs.wrong_target.yml" \
                  | sed -E 's/^\s+-\s+//' | sed 's|^\./||' | head -1)"

    local expected_prefix
    expected_prefix="$(echo "$EXPECTED_TARGET_DIR_REL" | cut -d/ -f1)"

    if [[ "$bad_target" != "$expected_prefix" ]]; then
        pass  # Our diagnostic (CONFIG-003) would correctly flag this mismatch
    else
        fail "CONFIG-004" "fixture config unexpectedly matches expected target prefix"
    fi
}

# ---- Group 7: Full-suite-from-temp recursion test ------------------------

test_full_suite_from_temp() {
    begin_test "full test suite passes from a temp copy of the repo"

    if [[ "$SKIP_TEMP_DIR" == "--from-temp" ]]; then
        skip_test "(already running from temp)"
        return
    fi

    local tmp_repo
    tmp_repo="$(mktemp -d)"

    # Copy entire repo (excluding .git internals and generated output)
    (
        cd "$REPO_ROOT"
        tar cf - --exclude='.git' --exclude='generated' .
    ) | (cd "$tmp_repo" && tar xf -)

    # Init a fresh git repo
    (
        cd "$tmp_repo"
        git init -q
        git config user.email "test@test.local"
        git config user.name "Test"
        git config core.autocrlf false
        git add -A
        git commit -q -m "snapshot" --allow-empty
    )

    # Run the full suite inside the temp copy, with --from-temp to avoid recursion
    local rc=0
    local out
    out="$(cd "$tmp_repo" && bash tests/test_build.sh --from-temp 2>&1)" || rc=$?

    if [[ $rc -eq 0 ]]; then
        pass
    else
        # Show the failing test names for debugging
        local failing
        failing="$(echo "$out" | grep 'FAIL' | head -5)"
        fail "BUILD-007" "suite failed in temp copy: $failing"
    fi

    rm -rf "$tmp_repo"
}

# ===========================================================================
# Main
# ===========================================================================

main() {
    echo "========================================"
    echo " build_for_docssite.sh test suite"
    echo " repo: $REPO_ROOT"
    echo "========================================"
    echo ""

    # Group 1: Build output & frontmatter
    echo "[build output]"
    test_build_produces_output
    test_frontmatter_structure
    test_origin_url_consistency
    test_content_preserved
    echo ""

    # Group 2: Deprecation consistency
    echo "[deprecation]"
    test_deprecation_in_source_and_output
    test_deprecation_missing_from_readme
    echo ""

    # Group 3: Output cleanliness
    echo "[artifacts]"
    test_output_cleanliness
    test_stale_artifacts_removed
    test_stale_content_detected
    echo ""

    # Group 4: Idempotency
    echo "[idempotency]"
    test_idempotent
    test_three_runs_identical
    echo ""

    # Group 5: Temp directory execution
    echo "[temp-dir]"
    test_runs_in_temp_dir
    test_temp_dir_matches_repo_output
    echo ""

    # Group 6: Config consistency
    echo "[config]"
    test_config_builder_reference
    test_config_target_sanity
    test_config_target_matches_output
    test_config_wrong_target_detected
    echo ""

    # Group 7: Meta
    echo "[meta]"
    test_full_suite_from_temp
    echo ""

    # Summary
    local total=$((_pass + _fail + _skip))
    echo "========================================"
    printf " %d passed, %d failed, %d skipped (of %d)\n" "$_pass" "$_fail" "$_skip" "$total"
    echo "========================================"

    if [[ ${#_failures[@]} -gt 0 ]]; then
        echo ""
        echo "Failures:"
        for f in "${_failures[@]}"; do
            echo "  - $f"
        done
    fi

    if [[ $_fail -gt 0 ]]; then
        exit 1
    fi
    exit 0
}

main
