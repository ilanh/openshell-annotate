#!/usr/bin/env bash
# Keep a branch on the OpenShell release it follows (Ilan, 2026-12-19: stop pinning, follow NVIDIA's releases).
#   main            follows the newest stable ai-openshell/openshell release (vX.Y.Z)
#   openshell-next  follows the newest release tag, prereleases included (moved by .github/workflows/openshell-next.yml)
#
#   scripts/follow-upstream.sh target <stable|newest>   # the tag that channel follows right now
#   scripts/follow-upstream.sh bump <stable|newest> [<tag>]
#       Move the OpenShell pin to <tag> (default: the channel's target) when it is newer than the pin, and raise the
#       Rust toolchain when the new pin needs it: rust-version in Cargo.toml, and the hard-coded Rust versions in
#       .github/workflows/{ci,security,release}.yml, Dockerfile and the actions/lib/setup.sh fallback. The toolchain is
#       never lowered. Edits files only; never commits, pushes or opens pull requests.
#       It then rewrites the statements of the current OpenShell pin and Rust version in the README, AGENTS.md,
#       Dockerfile, ROADMAP.md and docs to the versions in Cargo.toml (scripts/verify-doc-versions.sh --fix pin and
#       --fix rust; pin statements only when the pin moved). A bump pull request therefore already names the new
#       versions there; behaviour notes, generated policy headers and goldens are still reviewed by hand.
#       Prints previous=, tag=, changed=, rust_previous=, rust=, rust_changed= (also to $GITHUB_OUTPUT when set).
#   scripts/follow-upstream.sh versions
#       Print "<file>:<version>" for every place that names the pinned OpenShell version as the version this branch
#       builds against (Cargo.toml comment, README header, AGENTS.md, Dockerfile comment, docs/DEVELOPING.md,
#       ROADMAP.md). A bump PR lists any that still name another version.
#
# The exact tag stays in Cargo.toml and the commit in Cargo.lock, so every build is reproducible; only the manual
# choice of the tag is replaced by this script. Used by .github/workflows/follow-upstream.yml (main) and by hand.
# Env: OPENSHELL_ANNOTATE_ROOT (checkout to work on), OPENSHELL_TAGS / UPSTREAM_REPO (see scripts/openshell-tags.sh).
# Exit: 0 ok, 2 usage / bad tag.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "${OPENSHELL_ANNOTATE_ROOT:-$HERE/..}" && pwd)
export OPENSHELL_ANNOTATE_ROOT="$ROOT"
cd "$ROOT"
TAGS="$HERE/openshell-tags.sh"
NEXT="$HERE/openshell-next.sh"

usage() { sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }
out() { echo "$1"; if [ -n "${GITHUB_OUTPUT:-}" ]; then echo "$1" >> "$GITHUB_OUTPUT"; fi; }

target() {
  case "${1:-}" in
    stable) "$TAGS" latest-stable ;;
    newest) "$TAGS" latest ;;
    *) echo "channel must be stable or newest, got: ${1:-}" >&2; exit 2 ;;
  esac
}

own_rust_version() { sed -nE 's/^rust-version[[:space:]]*=[[:space:]]*"([^"]+)".*/\1/p' Cargo.toml | head -n 1; }
max_version() { printf '%s\n%s\n' "$1" "$2" | grep . | sort -V | tail -n 1; }

# Replace OLD with NEW in the toolchain lines of the files that hard-code the Rust version.
set_toolchain_pins() {
  local old="$1" new="$2" tmp f old_re
  old_re=${old//./\\.}
  for f in .github/workflows/ci.yml .github/workflows/security.yml .github/workflows/release.yml Dockerfile actions/lib/setup.sh; do
    [ -f "$f" ] || continue
    tmp=$(mktemp)
    sed -E \
      -e "s/(rustup toolchain install )${old_re}([[:space:]])/\1${new}\2/" \
      -e "s/(rustup default )${old_re}$/\1${new}/" \
      -e "s#^(FROM rust:)${old_re}-#\1${new}-#" \
      "$f" > "$tmp"
    cat "$tmp" > "$f"; rm -f "$tmp"
  done
}

set_rust_version() {
  local new="$1" tmp
  tmp=$(mktemp)
  sed -E "s/^rust-version[[:space:]]*=[[:space:]]*\"[^\"]+\"/rust-version = \"${new}\"/" Cargo.toml > "$tmp"
  cat "$tmp" > Cargo.toml; rm -f "$tmp"
}

bump() {
  local channel="${1:-}" want="${2:-}" have rust_before rust_after
  [ -n "$channel" ] || usage
  have=$("$TAGS" pinned)
  [ -n "$want" ] || want=$(target "$channel")
  [[ "$want" =~ ^v[0-9]+\.[0-9]+\.[0-9]+(-pre\.[0-9]+)?$ ]] || { echo "not a release tag: $want" >&2; exit 2; }
  if [ "$channel" = stable ] && ! "$TAGS" is-stable "$want"; then
    echo "main follows stable releases only; $want is a prerelease" >&2; exit 2
  fi
  rust_before=$(own_rust_version)
  out "previous=$have"
  if "$TAGS" newer "$want" "$have"; then
    "$NEXT" bump "$want" >&2
    out "tag=$want"; out "changed=true"
  else
    out "tag=$have"; out "changed=false"
  fi
  # The toolchain the checkout needs now: the highest rust-version of this crate and the locked OpenShell crates.
  rust_after=$(max_version "$rust_before" "$("$NEXT" toolchain)")
  out "rust_previous=$rust_before"
  if [ -n "$rust_after" ] && [ "$rust_after" != "$rust_before" ]; then
    set_rust_version "$rust_after"
    set_toolchain_pins "$rust_before" "$rust_after"
    echo "raised the Rust toolchain $rust_before -> $rust_after" >&2
    out "rust=$rust_after"; out "rust_changed=true"
  else
    out "rust=$rust_before"; out "rust_changed=false"
  fi
  local checker="$HERE/verify-doc-versions.sh" kind
  if [ -x "$checker" ]; then
    for kind in pin rust; do
      if [ "$kind" = pin ] && [ "$("$TAGS" pinned)" = "$have" ]; then continue; fi
      "$checker" --fix "$kind" >/dev/null 2>&1 || true
    done
    "$checker" >&2 || echo "warning: README/docs still name other versions (see above)" >&2
  fi
}

versions() {
  local f text
  for f in Cargo.toml README.md AGENTS.md Dockerfile; do
    [ -f "$f" ] || continue
    case "$f" in
      Cargo.toml) text=$(grep -oE '^# Pinned to the OpenShell v[0-9][^ ;]*' "$f" || true) ;;
      README.md) text=$(grep -oE 'openshell-policy-schema. @ v[0-9][^ )]*' "$f" || true) ;;
      AGENTS.md) text=$(grep -E -A1 'git dependency on the$' "$f" | tr '\n' ' ' || true) ;;
      Dockerfile) text=$(grep -E 'openshell-policy-schema. is a git dependency' "$f" || true) ;;
    esac
    printf '%s\n' "$text" | grep -oE 'v[0-9]+\.[0-9]+\.[0-9]+(-pre\.[0-9]+)?' | sed "s#^#$f:#" || true
  done
  for f in docs/DEVELOPING.md ROADMAP.md; do
    [ -f "$f" ] || continue
    case "$f" in
      docs/DEVELOPING.md) text=$(grep -E 'OpenShell schema crate is a git dependency on the' "$f" || true) ;;
      ROADMAP.md) text=$(grep -E 'public OpenShell repo at tag' "$f" || true) ;;
    esac
    printf '%s\n' "$text" | grep -oE 'v[0-9]+\.[0-9]+\.[0-9]+(-pre\.[0-9]+)?' | sed "s#^#$f:#" || true
  done
}

cmd="${1:-}"; shift || true
case "$cmd" in
  target) [ $# -eq 1 ] || usage; target "$1" ;;
  bump) bump "$@" ;;
  versions) versions ;;
  *) usage ;;
esac
