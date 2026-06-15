#!/usr/bin/env bash
#
# Consistency diagnostic for the docs-site build pipeline (build_for_docssite.sh).
#
# It compares THREE easily-confused layers and prints a stable, log-diffable report so a
# failing pipeline tells you *which* layer drifted instead of one generic "build failed":
#
#   [WIRING]  gruntydocs.yml          <->  build script reality (builder path, targets cover output)
#   [CONTENT] generated index.md       <->  current README.md + a pinned frontmatter contract
#   [RESIDUE] generated/ tree structure (only-markdown, expected file set / no orphans)
#
# This script does NOT run the build. Point it at a repo + a generated dir:
#     check_docssite_consistency.sh [--repo DIR] [--generated DIR]
#
# Output is deterministic: repo-relative paths only, sorted file lists, no timestamps / PIDs /
# absolute paths, and the volatile `date` field is validated by SHAPE not value -- so two runs,
# a run from a temp dir, and a run over leftover artifacts all produce byte-identical reports.
#
# Exit code: 0 if every check is MATCH, 1 if any check is DRIFT.
#
# NOTE: -e is intentionally NOT set; this script does a lot of conditional matching (grep/diff
# returning non-zero is normal control flow). -u and pipefail stay on.

set -u -o pipefail
export LC_ALL=C

# --- Pinned frontmatter contract -------------------------------------------------------------
# These mirror the constants build_for_docssite.sh injects. If the build's injected metadata ever
# changes, update these DELIBERATELY (a reviewed change). Otherwise a silent drift in the script's
# constants will -- correctly -- fail the CONTENT checks below.
readonly EXPECT_TITLE='"Gruntwork IaC Library Catalog"'
readonly EXPECT_ORIGIN='"https://github.com/gruntwork-io/toc/blob/master/README.md"'
readonly EXPECT_TAGS='["terraform"]'
readonly EXPECT_KEYS='title,date,origin,tags'
readonly DATE_RE='^[0-9]{4}-[0-9]{2}-[0-9]{2}$'

# --- Args -----------------------------------------------------------------------------------
REPO=""
GEN=""
while [ $# -gt 0 ]; do
  case "$1" in
    --repo) REPO="${2:-}"; shift 2 ;;
    --generated) GEN="${2:-}"; shift 2 ;;
    -h | --help)
      echo "usage: $0 [--repo DIR] [--generated DIR]"
      exit 0
      ;;
    *) echo "unknown arg: $1" >&2; exit 2 ;;
  esac
done

if [ -z "$REPO" ]; then
  if [ -f "./README.md" ] && [ -f "./gruntydocs.yml" ]; then
    REPO="$(pwd)"
  else
    # This script lives in <repo>/test/, so the repo is its parent directory.
    REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  fi
fi
[ -z "$GEN" ] && GEN="$REPO/generated"

readonly README_F="$REPO/README.md"
readonly YML_F="$REPO/gruntydocs.yml"
readonly BUILD_F="$REPO/build_for_docssite.sh"

# --- Small helpers --------------------------------------------------------------------------
strip_cr() { tr -d '\r'; }
emit() { printf '%s\n' "$*"; }
norm_path() { local p="${1:-}"; printf '%s' "${p#./}"; } # drop a leading ./

# yaml_scalar KEY FILE -> trimmed value (CR stripped, surrounding quotes preserved)
yaml_scalar() {
  grep -E "^$1:" "$2" 2>/dev/null | head -n1 | sed -E "s/^$1:[[:space:]]*//" | strip_cr
}

# yaml_list_items KEY FILE -> one list item per line (handles the tiny hand-written config here)
yaml_list_items() {
  sed -n "/^$1:/,/^[^[:space:]#]/p" "$2" 2>/dev/null \
    | grep -E "^[[:space:]]*-[[:space:]]" \
    | sed -E "s/^[[:space:]]*-[[:space:]]*//" | strip_cr
}

WIRING_OK=1
CONTENT_OK=1
RESIDUE_OK=1

# Build outputs declared by the script itself: every `build_for_docssite <path>` invocation.
mapfile -t BUILD_OUTPUTS < <(
  grep -E '^build_for_docssite[[:space:]]' "$BUILD_F" 2>/dev/null \
    | sed -E 's/^build_for_docssite[[:space:]]+//' | sed -E 's/[[:space:]].*$//' | strip_cr
)
ONORM=()
for o in "${BUILD_OUTPUTS[@]:-}"; do [ -n "$o" ] && ONORM+=("$(norm_path "$o")"); done

# =============================================================================================
# [WIRING] gruntydocs.yml  <->  build script
# =============================================================================================
emit "[WIRING] builder"
builder_val="$(yaml_scalar builder "$YML_F")"
builder_path="$REPO/$(norm_path "$builder_val")"
if [ -n "$builder_val" ] && [ -f "$builder_path" ] && [ -x "$builder_path" ]; then
  builder_state="present,executable"; builder_v="MATCH"
elif [ -n "$builder_val" ] && [ -f "$builder_path" ]; then
  builder_state="present,not-executable"; builder_v="DRIFT"; WIRING_OK=0
else
  builder_state="missing"; builder_v="DRIFT"; WIRING_OK=0
fi
emit "    gruntydocs.yml : ${builder_val:-<none>}"
emit "    on-disk        : $builder_state"
emit "    => $builder_v [WIRING] builder"

emit "[WIRING] targets-cover-output"
mapfile -t TARGETS < <(yaml_list_items targets "$YML_F")
TNORM=()
for t in "${TARGETS[@]:-}"; do [ -n "$t" ] && TNORM+=("$(norm_path "$t")"); done
cover_ok=1
uncovered=()
for o in "${ONORM[@]:-}"; do
  [ -n "$o" ] || continue
  hit=0
  for t in "${TNORM[@]:-}"; do
    [ -n "$t" ] || continue
    case "$o" in "$t"/* | "$t") hit=1; break ;; esac
  done
  [ "$hit" -eq 0 ] && { cover_ok=0; uncovered+=("$o"); }
done
empty_targets=()
for t in "${TNORM[@]:-}"; do
  [ -n "$t" ] || continue
  d="$REPO/$t"
  if [ ! -d "$d" ] || [ -z "$(find "$d" -type f -print 2>/dev/null | head -n1)" ]; then
    cover_ok=0; empty_targets+=("$t")
  fi
done
emit "    gruntydocs.yml targets : $(printf '%s ' "${TNORM[@]:-<none>}" | sed 's/ *$//')"
emit "    script output paths    : $(printf '%s ' "${ONORM[@]:-<none>}" | sed 's/ *$//')"
[ "${#uncovered[@]}" -gt 0 ] && emit "    uncovered outputs      : $(printf '%s ' "${uncovered[@]}" | sed 's/ *$//')"
[ "${#empty_targets[@]}" -gt 0 ] && emit "    empty/missing targets  : $(printf '%s ' "${empty_targets[@]}" | sed 's/ *$//')"
if [ "$cover_ok" -eq 1 ]; then
  emit "    => MATCH [WIRING] targets-cover-output"
else
  emit "    => DRIFT [WIRING] targets-cover-output"; WIRING_OK=0
fi

# =============================================================================================
# [CONTENT] generated index.md  <->  current README.md + pinned contract
# =============================================================================================
# Primary generated file = first build output, mapped into the generated dir (strip its top segment).
rel0=""
[ "${#ONORM[@]}" -gt 0 ] && rel0="${ONORM[0]#*/}"
GENFILE="$GEN/$rel0"

line1=""
close=""
keys=""
if [ -f "$GENFILE" ]; then
  line1="$(sed -n '1p' "$GENFILE" | strip_cr)"
  # CR-tolerant fence/keys parsing: a stale artifact authored on Windows may carry CRLF.
  close="$(tr -d '\r' <"$GENFILE" | grep -nx -- '---' | sed -n '2p' | cut -d: -f1)"
  if [ "$line1" = "---" ] && [ -n "$close" ]; then
    keys="$(sed -n "2,$((close - 1))p" "$GENFILE" | tr -d '\r' | grep -oE '^[a-zA-Z_]+:' | tr -d ':' | paste -sd, -)"
  fi
fi

# fm_get KEY -> value within the frontmatter slice (or <missing>)
fm_get() {
  { [ -f "$GENFILE" ] && [ -n "$close" ]; } || { printf '<missing>'; return; }
  sed -n "2,$((close - 1))p" "$GENFILE" | grep -E "^$1:" | head -n1 | sed -E "s/^$1:[[:space:]]*//" | strip_cr
}

emit "[CONTENT] frontmatter-structure"
if [ -f "$GENFILE" ]; then
  emit "    generated : open=$([ "$line1" = "---" ] && echo yes || echo no) close-fence=${close:-none} keys=${keys:-none}"
else
  emit "    generated : <missing $rel0>"
fi
emit "    expected  : open=yes close-fence=<present> keys=$EXPECT_KEYS"
if [ -f "$GENFILE" ] && [ "$line1" = "---" ] && [ -n "$close" ] && [ "$keys" = "$EXPECT_KEYS" ]; then
  emit "    => MATCH [CONTENT] frontmatter-structure"
else
  emit "    => DRIFT [CONTENT] frontmatter-structure"; CONTENT_OK=0
fi

emit "[CONTENT] frontmatter.title"
title_v="$(fm_get title)"
emit "    expected(contract) : $EXPECT_TITLE"
emit "    generated          : ${title_v:-<empty>}"
if [ "$title_v" = "$EXPECT_TITLE" ]; then
  emit "    => MATCH [CONTENT] frontmatter.title"
else
  emit "    => DRIFT [CONTENT] frontmatter.title"; CONTENT_OK=0
fi

emit "[CONTENT] frontmatter.origin"
origin_v="$(fm_get origin)"
emit "    expected(contract) : $EXPECT_ORIGIN"
emit "    generated          : ${origin_v:-<empty>}"
if [ "$origin_v" = "$EXPECT_ORIGIN" ]; then
  emit "    => MATCH [CONTENT] frontmatter.origin"
else
  emit "    => DRIFT [CONTENT] frontmatter.origin"; CONTENT_OK=0
fi

emit "[CONTENT] frontmatter.tags"
tags_v="$(fm_get tags)"
emit "    expected(contract) : $EXPECT_TAGS"
emit "    generated          : ${tags_v:-<empty>}"
if [ "$tags_v" = "$EXPECT_TAGS" ]; then
  emit "    => MATCH [CONTENT] frontmatter.tags"
else
  emit "    => DRIFT [CONTENT] frontmatter.tags"; CONTENT_OK=0
fi

emit "[CONTENT] frontmatter.date-format"
date_v="$(fm_get date)"
emit "    expected  : <YYYY-MM-DD> (value is volatile; shape only)"
emit "    generated : ${date_v:-<empty>}"
if printf '%s' "$date_v" | grep -Eq "$DATE_RE"; then
  emit "    => MATCH [CONTENT] frontmatter.date-format"
else
  emit "    => DRIFT [CONTENT] frontmatter.date-format"; CONTENT_OK=0
fi

emit "[CONTENT] body-matches-README"
# Compare EOL-normalized content (strip \r): the build rewrites the file with LF while a Windows
# checkout of README.md may be CRLF. Line endings are a checkout artifact, not page content, so
# normalizing keeps the verdict identical across platforms (Windows local vs Linux CI).
if [ -f "$README_F" ]; then
  readme_ck="$(tail -n +2 "$README_F" | tr -d '\r' | cksum)"
else
  readme_ck="<no README>"
fi
if [ -f "$GENFILE" ] && [ -n "$close" ]; then
  body_diff=""
  if body_diff="$(diff <(tail -n +2 "$README_F" | tr -d '\r') <(tail -n +"$((close + 1))" "$GENFILE" | tr -d '\r') 2>/dev/null)"; then
    body_rc=0
  else
    body_rc=$?
  fi
  gen_ck="$(tail -n +"$((close + 1))" "$GENFILE" | tr -d '\r' | cksum)"
  emit "    README(from line 2) : cksum=$readme_ck"
  emit "    generated(body)     : cksum=$gen_ck"
  if [ "$body_rc" -eq 0 ]; then
    emit "    => MATCH [CONTENT] body-matches-README"
  else
    emit "    => DRIFT [CONTENT] body-matches-README"; CONTENT_OK=0
    printf '%s\n' "$body_diff" | sed 's/^/    diff| /'
  fi
else
  emit "    README(from line 2) : cksum=$readme_ck"
  emit "    generated(body)     : <missing>"
  emit "    => DRIFT [CONTENT] body-matches-README"; CONTENT_OK=0
fi

# =============================================================================================
# [RESIDUE] generated/ tree structure
# =============================================================================================
mapfile -t ALLFILES < <(cd "$GEN" 2>/dev/null && find . -type f -print 2>/dev/null | sed 's#^\./##' | LC_ALL=C sort)

emit "[RESIDUE] only-markdown"
nonmd=()
for f in "${ALLFILES[@]:-}"; do
  [ -n "$f" ] || continue
  case "$f" in *.md) : ;; *) nonmd+=("$f") ;; esac
done
if [ "${#nonmd[@]}" -eq 0 ]; then
  emit "    non-md under generated/ : (none)"
  emit "    => MATCH [RESIDUE] only-markdown"
else
  emit "    non-md under generated/ : $(printf 'generated/%s ' "${nonmd[@]}" | sed 's/ *$//')"
  emit "    => DRIFT [RESIDUE] only-markdown"; RESIDUE_OK=0
fi

emit "[RESIDUE] file-set"
exp=()
for o in "${ONORM[@]:-}"; do [ -n "$o" ] && exp+=("${o#*/}"); done
exp_sorted="$(printf '%s\n' "${exp[@]:-}" | grep -v '^$' | LC_ALL=C sort -u)"
act_sorted="$(printf '%s\n' "${ALLFILES[@]:-}" | grep -v '^$' | LC_ALL=C sort -u)"
emit "    expected files : $(printf '%s' "$exp_sorted" | tr '\n' ' ' | sed 's/ *$//')"
emit "    actual files   : $(printf '%s' "$act_sorted" | tr '\n' ' ' | sed 's/ *$//')"
if [ "$exp_sorted" = "$act_sorted" ]; then
  emit "    => MATCH [RESIDUE] file-set"
else
  emit "    => DRIFT [RESIDUE] file-set"; RESIDUE_OK=0
  missing="$(comm -23 <(printf '%s\n' "$exp_sorted") <(printf '%s\n' "$act_sorted") | grep -v '^$' || true)"
  extra="$(comm -13 <(printf '%s\n' "$exp_sorted") <(printf '%s\n' "$act_sorted") | grep -v '^$' || true)"
  [ -n "$missing" ] && emit "    missing : $(printf '%s' "$missing" | tr '\n' ' ' | sed 's/ *$//')"
  [ -n "$extra" ] && emit "    extra   : $(printf '%s' "$extra" | tr '\n' ' ' | sed 's/ *$//')"
fi

# =============================================================================================
# Summary (the ultra-stable log-diff anchor) + exit code
# =============================================================================================
w=$([ "$WIRING_OK" -eq 1 ] && echo OK || echo DRIFT)
c=$([ "$CONTENT_OK" -eq 1 ] && echo OK || echo DRIFT)
r=$([ "$RESIDUE_OK" -eq 1 ] && echo OK || echo DRIFT)
emit "SUMMARY wiring=$w content=$c residue=$r"

if [ "$w" = OK ] && [ "$c" = OK ] && [ "$r" = OK ]; then exit 0; else exit 1; fi
