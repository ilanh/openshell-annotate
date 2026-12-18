#!/usr/bin/env bash
# Build and test openshell-annotate against a different version of OpenShell's policy crates
# (openshell-policy-schema and openshell-policy, both repointed to the same upstream commit),
# WITHOUT touching this working tree (Cargo.toml / Cargo.lock stay pinned). Works on a temporary copy.
#
#   scripts/upstream-compat.sh latest-release   # newest stable vX.Y.Z tag of ai-openshell/openshell
#   scripts/upstream-compat.sh latest-prerelease # newest tag incl. vX.Y.Z-pre.N (what openshell-next tracks; = latest-release when no newer prerelease)
#   scripts/upstream-compat.sh main             # OpenShell HEAD
#   scripts/upstream-compat.sh v0.1.7-pre.3     # any tag, branch or commit SHA
#   scripts/upstream-compat.sh toolchain <target>  # prepare the throwaway tree for <target> and print the Rust version it
#                                             # needs (highest rust-version of openshell-annotate and the repointed crates;
#                                             # same helper as scripts/openshell-next.sh toolchain)
#
# Env: UPSTREAM_REPO (default https://github.com/ai-openshell/openshell), UPSTREAM_COMPAT_LOG (also write the log there),
#      CARGO_TARGET_DIR (reuse a build cache), UPSTREAM_COMPAT_REUSE_PREPARED=1 (skip re-preparing the throwaway tree and
#      skip rustup when the workflow already ran `toolchain` + install), GITHUB_STEP_SUMMARY / GITHUB_OUTPUT (Actions).
# Exit: 0 compatible, 1 build/test failure, 2 usage / could not resolve the ref.
set -euo pipefail
SCRIPTS=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$SCRIPTS/.." && pwd)
cd "$ROOT"

REPO="${UPSTREAM_REPO:-https://github.com/ai-openshell/openshell}"
CMD="${1:-}"
TARGET=""
if [ "$CMD" = toolchain ]; then
  TARGET="${2:-}"
  [ -n "$TARGET" ] || { echo "usage: $0 toolchain <latest-release|latest-prerelease|main|tag|branch|sha>" >&2; exit 2; }
else
  TARGET="$CMD"
  [ -n "$TARGET" ] || { echo "usage: $0 <latest-release|latest-prerelease|main|tag|branch|sha>" >&2; exit 2; }
  CMD=compat
fi

# --- resolve the target to a commit SHA ---------------------------------------------------------
tag_sha() { git ls-remote "$REPO" "refs/tags/$1^{}" "refs/tags/$1" | awk 'NR==1{print $1}'; }
case "$TARGET" in
  latest-prerelease)
    # Newest tag in release order (scripts/openshell-tags.sh): a vX.Y.Z-pre.N only when it is newer than the newest
    # stable vX.Y.Z, otherwise that stable tag. This is the tag the `openshell-next` branch tracks.
    LABEL=$(UPSTREAM_REPO="$REPO" scripts/openshell-tags.sh latest) || exit 2
    scripts/openshell-tags.sh is-stable "$LABEL" && echo "note: no prerelease newer than $LABEL; using it" >&2
    SHA=$(tag_sha "$LABEL")
    ;;
  latest-release)
    # Newest stable release tag (vX.Y.Z, no -pre suffix). ls-remote avoids API rate limits.
    LABEL=$(UPSTREAM_REPO="$REPO" scripts/openshell-tags.sh latest-stable) || exit 2
    SHA=$(tag_sha "$LABEL")
    ;;
  main)
    LABEL="main"
    SHA=$(git ls-remote "$REPO" HEAD | awk '{print $1}')
    ;;
  *)
    LABEL="$TARGET"
    if [[ "$TARGET" =~ ^[0-9a-f]{40}$ ]]; then SHA="$TARGET"
    else SHA=$(git ls-remote "$REPO" "refs/tags/$TARGET^{}" "refs/tags/$TARGET" "refs/heads/$TARGET" | awk 'NR==1{print $1}')
    fi
    ;;
esac
[ -n "${SHA:-}" ] || { echo "could not resolve '$TARGET' in $REPO" >&2; exit 2; }

PINNED=$(scripts/openshell-tags.sh pinned)
if [ "$CMD" = toolchain ]; then
  # stdout must carry only the version: the workflow captures it with tc=$(...).
  echo "==> upstream target: $TARGET ($LABEL) -> $SHA   (pinned in Cargo.toml: $PINNED)" >&2
else
  echo "==> upstream target: $TARGET ($LABEL) -> $SHA   (pinned in Cargo.toml: $PINNED)"
fi

if [ -n "${GITHUB_OUTPUT:-}" ] && [ "$CMD" = compat ]; then
  { echo "upstream_label=$LABEL"; echo "upstream_sha=$SHA"; } >> "$GITHUB_OUTPUT"
fi

# --- build on a throwaway copy with the dependency repointed to that commit ---------------------
# Fixed path (not mktemp): the test binaries bake in CARGO_MANIFEST_DIR, so a reused build cache needs a stable one.
WORK="${XDG_CACHE_HOME:-$HOME/.cache}/openshell-annotate-upstream-compat-src"
MARKER="$WORK/.upstream-compat-prepared"
prepare_worktree() {
  if [ "${UPSTREAM_COMPAT_REUSE_PREPARED:-}" = 1 ] && [ -f "$MARKER" ]; then
    read -r m_target m_sha _ <"$MARKER" || true
    if [ "$m_target" = "$TARGET" ] && [ "$m_sha" = "$SHA" ]; then
      cd "$WORK"
      return 0
    fi
  fi
  rm -rf "$WORK"; mkdir -p "$WORK"
  tar --exclude=./target --exclude=./.git -C "$ROOT" -cf - . | tar -xf - -C "$WORK"
  cd "$WORK"
  # tag = "vX" -> rev = "<sha>" on BOTH OpenShell crates (schema and gateway validator), so they build from the same
  # upstream commit; the lockfile is re-resolved. Portable sed (no -i) so this also runs on macOS.
  sed -E "/^openshell-policy(-schema)?[[:space:]]*=/ s/tag = \"[^\"]+\"/rev = \"$SHA\"/" Cargo.toml > Cargo.toml.new &&
    mv Cargo.toml.new Cargo.toml
  [ "$(grep -cE "^openshell-policy(-schema)?[[:space:]]*=.*rev = \"$SHA\"" Cargo.toml)" = 2 ] ||
    { echo "failed to repoint the OpenShell dependencies in Cargo.toml" >&2; exit 2; }
  cargo update -p openshell-policy-schema -p openshell-policy --quiet
  printf '%s %s\n' "$TARGET" "$SHA" >"$MARKER"
}
prepare_worktree
[ -n "${CARGO_TARGET_DIR:-}" ] || export CARGO_TARGET_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/openshell-annotate-upstream-compat"

needed_toolchain() { OPENSHELL_ANNOTATE_ROOT="$WORK" "$SCRIPTS/openshell-next.sh" toolchain; }

if [ "$CMD" = toolchain ]; then
  needed_toolchain
  exit 0
fi

install_toolchain() {
  local tc
  tc=$(needed_toolchain)
  echo "==> Rust $tc (highest rust-version of openshell-annotate and the repointed OpenShell crates)"
  if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
    echo "- Toolchain: \`$tc\` (via \`scripts/openshell-next.sh toolchain\` on the repointed tree)" >>"$GITHUB_STEP_SUMMARY"
  fi
  if command -v rustup >/dev/null 2>&1; then
    rustup toolchain install "$tc" --profile minimal && rustup default "$tc"
  fi
}

run() { printf '\n==> %s\n' "$*"; "$@" || { echo "FAILED: $*"; return 1; }; }
steps() {
  if [ "${UPSTREAM_COMPAT_REUSE_PREPARED:-}" != 1 ]; then
    install_toolchain || return 1
  fi
  run cargo build --all-targets &&
    run cargo test &&
    run scripts/gen-docs.sh --check
}
set +e
steps 2>&1 | tee "${UPSTREAM_COMPAT_LOG:-/dev/null}"
STATUS=${PIPESTATUS[0]}
set -e

RESULT=$([ "$STATUS" = 0 ] && echo "✅ compatible" || echo "❌ BROKEN")
echo; echo "upstream-compat: $TARGET @ ${SHA:0:12}: $RESULT"
if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  {
    echo "### Upstream compatibility: \`$TARGET\`"
    echo "- Result: $RESULT"
    echo "- OpenShell ref: \`$LABEL\` → [\`${SHA:0:12}\`](${REPO}/commit/$SHA)"
    echo "- Pinned in Cargo.toml: \`$PINNED\`"
  } >> "$GITHUB_STEP_SUMMARY"
fi
exit "$STATUS"
