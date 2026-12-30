#!/usr/bin/env bash
# Regression tests for scripts/openshell-next.sh sync and the bump step of .github/workflows/openshell-next.yml.
# Uses temporary repositories and a fake cargo; no network. Runs in CI and scripts/ci-local.sh.
set -euo pipefail
SRC=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
cleanup() { rm -rf "$tmp"; }
trap cleanup EXIT

unset OPENSHELL_ANNOTATE_ROOT GITHUB_OUTPUT GITHUB_ENV GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.com GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.com
export TOOLS="$tmp/tools" RUNNER_TEMP="$tmp" UPSTREAM=https://example.com/openshell WANT=""
mkdir -p "$TOOLS" "$tmp/bin"
cp "$SRC"/scripts/openshell-next.sh "$SRC"/scripts/openshell-tags.sh "$SRC"/scripts/verify-doc-versions.sh "$TOOLS/"

cat > "$tmp/bin/cargo" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
pin=$(sed -nE 's/^openshell-policy-schema[[:space:]]*=.*tag[[:space:]]*=[[:space:]]*"([^"]+)".*/\1/p' Cargo.toml)
case "$1" in
  update) printf '%s\n' "$pin" > Cargo.lock ;;
  metadata)
    if [ "${2:-}" = --locked ]; then
      [ "$(cat Cargo.lock)" = "$pin" ]
    else
      printf '%s\n' "$pin" > Cargo.lock
      echo '{"packages":[]}'
    fi
    ;;
esac
SH
chmod +x "$tmp/bin/cargo"
export PATH="$tmp/bin:$PATH"

python3 - "$SRC/.github/workflows/openshell-next.yml" "$tmp/workflow-bump.sh" <<'PY'
import sys
lines = open(sys.argv[1]).read().splitlines()
start = lines.index("        id: bump")
i = next(n for n in range(start, len(lines)) if lines[n] == "        run: |") + 1
body = []
while i < len(lines) and (not lines[i].strip() or lines[i].startswith("          ")):
    body.append(lines[i][10:])
    i += 1
open(sys.argv[2], "w").write("\n".join(body) + "\n")
PY

fail() { echo "FAIL: $*" >&2; [ ! -f "$tmp/log" ] || cat "$tmp/log" >&2; exit 1; }
commit() { git add -A; git commit -q -s -m "$1"; }
pin() { "$TOOLS/openshell-tags.sh" pinned; }
set_pin() {
  "$TOOLS/openshell-next.sh" bump "$1" >> "$tmp/log" 2>&1 || fail "bump $1"
}
clean() {
  [ -z "$(git status --porcelain)" ] || { git status --short >&2; fail "working tree is not clean"; }
}
expect_pin() {
  [ "$(pin)" = "$1" ] || fail "pin is $(pin), expected $1"
  [ "$(cat Cargo.lock)" = "$1" ] || fail "Cargo.lock is $(cat Cargo.lock), expected $1"
  "$TOOLS/verify-doc-versions.sh" >> "$tmp/log" 2>&1 || fail "doc versions are stale"
}

n=0
setup() {
  n=$((n + 1))
  : > "$tmp/log"
  unset OPENSHELL_ANNOTATE_ROOT
  cd "$SRC"
  r="$tmp/repo$n"
  mkdir -p "$r"
  cd "$r"
  git init -q -b main
  cat > Cargo.toml <<'TOML'
[package]
name = "openshell-annotate"
version = "0.1.0-rc.3"
rust-version = "1.95"

[dependencies]
openshell-policy-schema = { git = "https://github.com/ai-openshell/openshell", tag = "v0.1.13" }
openshell-policy = { git = "https://github.com/ai-openshell/openshell", tag = "v0.1.13" }
TOML
  echo v0.1.13 > Cargo.lock
  echo base > other.txt
  export OPENSHELL_ANNOTATE_ROOT="$r"
  "$TOOLS/verify-doc-versions.sh" --files > "$tmp/files"
  while IFS= read -r f; do
    mkdir -p "$(dirname "$f")"
    cp "$SRC/$f" "$f"
  done < "$tmp/files"
  "$TOOLS/verify-doc-versions.sh" --fix >> "$tmp/log" 2>&1 || fail "prepare fixture"
  commit base
  git branch openshell-next
}

switch_branch() { git switch -q "$1"; }
sync_ok() {
  "$TOOLS/openshell-next.sh" sync main >> "$tmp/log" 2>&1 || fail "sync failed"
  clean
}
sync_abort() {
  local head rc=0
  head=$(git rev-parse HEAD)
  "$TOOLS/openshell-next.sh" sync main >> "$tmp/log" 2>&1 || rc=$?
  [ "$rc" -eq 3 ] || fail "expected sync to exit 3, got $rc"
  [ "$(git rev-parse HEAD)" = "$head" ] || fail "aborted sync moved HEAD"
  if git rev-parse -q --verify MERGE_HEAD >/dev/null; then fail "merge still in progress"; fi
  clean
}
workflow() { bash --noprofile --norc -eo pipefail "$tmp/workflow-bump.sh" >> "$tmp/log" 2>&1; }
pass() { echo "ok   $*"; }

# 1. Both sides bump the pin: Cargo files and every pin statement conflict. The newer branch pin wins,
#    other edits on both sides survive, and everything is in the merge commit.
setup
set_pin v0.1.14
{ echo "main addition"; cat README.md; } > "$tmp/x"; cat "$tmp/x" > README.md
commit main
switch_branch openshell-next
set_pin v0.1.15-pre.1
echo "branch addition" >> README.md
sed -i.bak 's/^rust-version = .*/rust-version = "1.96"/' Cargo.toml; rm Cargo.toml.bak
"$TOOLS/verify-doc-versions.sh" --fix rust >> "$tmp/log" 2>&1 || fail "rust fixture"
commit next
sync_ok
expect_pin v0.1.15-pre.1
grep -qx 'main addition' README.md || fail "lost main's README edit"
grep -qx 'branch addition' README.md || fail "lost branch's README edit"
grep -q '^rust-version = "1.96"' Cargo.toml || fail "lost the branch's rust-version"
[ "$(git show -s --format=%P HEAD | wc -w | tr -d " ")" = 2 ] || fail "expected a merge commit"
git log -1 --format=%B | grep -q '^Signed-off-by:' || fail "merge commit is not signed off"
head=$(git rev-parse HEAD)
WANT=v0.1.15-pre.1 workflow || fail "workflow without a new tag failed"
[ "$(git rev-parse HEAD)" = "$head" ] || fail "no-op workflow created a commit"
clean
pass "conflicting pin bumps keep the branch's newer pin and commit the docs"

# Main has the newer pin.
setup
set_pin v0.1.16; commit main
switch_branch openshell-next
set_pin v0.1.15-pre.1; commit next
sync_ok
expect_pin v0.1.16
pass "main's newer pin updates the docs"

# Only doc statements conflict: main corrects a doc line without changing Cargo.
setup
sed -i.bak 's/public OpenShell repo at tag v0\.1\.13,/public OpenShell repo at tag v0.1.12,/' ROADMAP.md; rm ROADMAP.md.bak
commit main
switch_branch openshell-next
set_pin v0.1.15-pre.1; commit next
sync_ok
expect_pin v0.1.15-pre.1
pass "documentation-only conflicts keep the branch pin"

# Clean merge brings stale pin statements: main moves the docs while the branch had not changed those doc lines.
setup
for f in README.md AGENTS.md Dockerfile docs/DEVELOPING.md ROADMAP.md; do
  sed 's/v0\.1\.13/v0.1.12/g' "$f" > "$tmp/x"; cat "$tmp/x" > "$f"
done
commit "stale base docs"
git branch -f openshell-next
"$TOOLS/verify-doc-versions.sh" --fix pin >> "$tmp/log" 2>&1 || fail fix
commit "main corrects docs"
switch_branch openshell-next
sed -i.bak 's/tag = "v0.1.13"/tag = "v0.1.15-pre.1"/g' Cargo.toml; rm Cargo.toml.bak
echo v0.1.15-pre.1 > Cargo.lock
commit next
sync_ok
expect_pin v0.1.15-pre.1
[ "$(git show -s --format=%P HEAD | wc -w | tr -d ' ')" = 2 ] || fail "expected docs in the merge commit"
pass "clean merge commits rewritten pin statements"

# Up to date: nothing changes.
head=$(git rev-parse HEAD)
sync_ok
[ "$(git rev-parse HEAD)" = "$head" ] || fail "up-to-date sync created a commit"
pass "up-to-date sync is a no-op"

# An unrelated conflict aborts even when the pin conflicts are resolvable.
setup
set_pin v0.1.14; echo main > other.txt; commit main
switch_branch openshell-next
set_pin v0.1.15-pre.1; echo branch > other.txt; commit next
sync_abort
grep -q other.txt "$tmp/log" || fail "abort did not name the conflicting file"
pass "unrelated file conflict aborts"

# A conflict in a pin-statement file that is not only about the pin also aborts.
setup
set_pin v0.1.14
sed 's/public OpenShell repo at tag/public OpenShell repository at tag/' ROADMAP.md > "$tmp/x"; cat "$tmp/x" > ROADMAP.md
commit main
switch_branch openshell-next
set_pin v0.1.15-pre.1; commit next
sync_abort
grep -q ROADMAP.md "$tmp/log" || fail "abort did not name ROADMAP.md"
pass "unrelated conflict within a pin-statement file aborts"

# Deleting a doc file on one side while the other changes it aborts.
setup
git rm -q ROADMAP.md; commit main
switch_branch openshell-next
set_pin v0.1.15-pre.1; commit next
sync_abort
pass "deleted doc file aborts"

# Workflow: a real bump commits Cargo and the docs together.
setup
WANT=v0.1.14 workflow || fail "workflow bump failed"
expect_pin v0.1.14
clean
[ "$(git show -s --format=%s HEAD)" = "chore(deps): track OpenShell v0.1.14 on openshell-next" ] || fail "wrong bump message"
pass "workflow commits a real bump with its docs"

# Workflow: leftover edits are never committed as a pin bump.
echo stray > other.txt
head=$(git rev-parse HEAD)
rc=0; WANT=v0.1.14 workflow || rc=$?
[ "$rc" -ne 0 ] || fail "workflow accepted stray edits"
[ "$(git rev-parse HEAD)" = "$head" ] || fail "workflow committed stray edits"
git checkout -q -- other.txt

# Even if the update itself leaves edits while reporting no change, do not commit them.
mkdir -p "$tmp/fake-tools"
cp "$TOOLS"/* "$tmp/fake-tools/"
cat > "$tmp/fake-tools/openshell-next.sh" <<'SH'
#!/usr/bin/env bash
echo stray > other.txt
echo "previous=v0.1.14"
echo "tag=v0.1.14"
echo "changed=${FAKE_CHANGED:-false}"
SH
chmod +x "$tmp/fake-tools/openshell-next.sh"
rc=0; TOOLS="$tmp/fake-tools" WANT=v0.1.14 workflow || rc=$?
[ "$rc" -ne 0 ] || fail "workflow accepted edits without a new tag"
[ "$(git rev-parse HEAD)" = "$head" ] || fail "workflow committed edits without a new tag"
git checkout -q -- other.txt
rc=0; FAKE_CHANGED=true TOOLS="$tmp/fake-tools" WANT=v0.1.15 workflow || rc=$?
[ "$rc" -ne 0 ] || fail "workflow accepted unexpected files during a bump"
[ "$(git rev-parse HEAD)" = "$head" ] || fail "workflow committed unexpected files"
git checkout -q -- other.txt
pass "workflow refuses stray and unexpected edits"
