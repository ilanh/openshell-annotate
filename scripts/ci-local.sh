#!/usr/bin/env bash
# Run the same checks as .github/workflows/ci.yml (the `check` job) locally.
#   scripts/ci-local.sh            # fmt, clippy, test, docs checks, doc versions, openshell-next sync tests
#   TOOLCHAIN=1.95 scripts/ci-local.sh   # pin the toolchain CI uses (needs `rustup toolchain install 1.95`)
set -euo pipefail
cd "$(dirname "$0")/.."
TC="${TOOLCHAIN:+ +$TOOLCHAIN}"
[ -n "${TOOLCHAIN:-}" ] && export RUSTUP_TOOLCHAIN="$TOOLCHAIN"
run() { printf '\n==> %s\n' "$*"; "$@"; }
run cargo $TC fmt --check
run cargo $TC clippy --all-targets --locked -- -D warnings
run cargo $TC test --locked
run cargo $TC test --locked --test gateway_policies
run scripts/gen-docs.sh --check
run scripts/gen-actions-docs.sh --check
run scripts/verify-doc-versions.sh
run tests/openshell-next.sh
echo; echo "ci-local: all checks passed"
