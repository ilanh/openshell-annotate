# Developing and testing openshell-annotate

How to build, test, try out and change the tool from a fresh clone. Every command below was run from a clean clone
(Linux x86_64, Ubuntu 24.04, Rust 1.94 and 1.95); timings are from a 16-core machine with a warm cargo cache, so a first
build that downloads crates takes longer.

## 1. Prerequisites

| Needed for | What |
|---|---|
| everything | Git, a C compiler (`build-essential` / Xcode command line tools: the tree-sitter grammars are C), network access to crates.io and github.com (the OpenShell schema crate is a git dependency on the `v0.1.14` tag) |
| build and test | Rust **1.95** or newer through [rustup](https://rustup.rs). CI pins 1.95 |
| Docker image (optional) | Docker with BuildKit |
| sandbox flow (optional) | the `openshell` CLI and `openshell-prover` at 0.1.10, a running OpenShell gateway, and Docker (see section 7) |

```
rustup toolchain install 1.95 --profile minimal --component rustfmt,clippy
. "$HOME/.cargo/env"          # puts cargo on PATH in this shell (non-login shells such as ssh commands do not load it)
```

## 2. Get the code and build

```
git clone https://github.com/<owner>/openshell-annotate && cd openshell-annotate
cargo +1.95 build --release --locked        # about 20 s warm; binary: target/release/openshell-annotate
target/release/openshell-annotate --version  # openshell-annotate 0.1.0
cargo +1.95 install --path . --locked        # optional: installs into ~/.cargo/bin (use --root DIR to install elsewhere)
```

`--locked` makes cargo use the committed `Cargo.lock`, which is what CI does.

## 3. Test

```
cargo test --locked
```

Expected: four result lines, all `ok` (26 unit tests, 30 CLI tests in `tests/cli.rs`, 3 docs tests in `tests/docs.rs`), about
10 s including the test build.

- CLI tests run the real binary against `tests/fixtures/` (`sample/` has the sources, config, provider profile and the
  golden `policy.expected.yaml` and `providers.expected.json`; `logs/` has one `openshell logs` shorthand file and one OCSF JSONL
  file for `diff-logs`).
- When you change generated output on purpose, edit the golden file by hand and review the diff. Nothing rewrites goldens.
- Add a test for every new directive, attribute, lint pattern or error message.
- The GitHub Actions' shell helpers have shell tests in `tests/actions/` (run them directly, e.g.
  `tests/actions/setup-resolve.sh`; they need bash, curl and python3); `actions-selftest.yml` runs them in CI.

## 4. Run what CI runs

CI (`.github/workflows/ci.yml`) runs `cargo fmt --check`, `cargo clippy --all-targets --locked -- -D warnings`,
`cargo test --locked`, `scripts/gen-docs.sh --check`, `scripts/gen-actions-docs.sh --check`,
`scripts/verify-doc-versions.sh` and `tests/openshell-next.sh`, plus `cargo audit`. All but the audit are one command:

```
TOOLCHAIN=1.95 scripts/ci-local.sh     # pinned like CI; omit TOOLCHAIN to use your default toolchain
```

Expected last line: `ci-local: all checks passed`. Optional audit: `cargo install cargo-audit --locked && cargo audit`.

The `Security` workflow (`.github/workflows/security.yml`, #101) adds four jobs, all required status checks on `main`
next to `check` and `audit` (#103). Run them locally with
`scripts/security-local.sh` (expected last line: `security-local: all checks passed`):

| Job | What it checks | Config |
| --- | --- | --- |
| `actionlint` | every workflow, including shellcheck on `run:` scripts | — |
| `gitleaks` | the full git history for committed secrets | gitleaks defaults |
| `cargo-deny` | RustSec advisories, licenses, banned/duplicate crates, allowed sources | `deny.toml` |
| `openshell-pin` | the Cargo.toml OpenShell tag, the Cargo.lock commit and the upstream tag agree | `scripts/verify-openshell-pin.sh` |

The tools come from `scripts/ci-tools.sh install actionlint gitleaks cargo-deny` (Linux x86_64), which downloads pinned
versions and refuses an archive whose SHA-256 differs from the hash pinned in the script; actionlint is also checked
with `gh attestation verify --repo rhysd/actionlint` (gitleaks and cargo-deny publish no attestations). To bump a
tool, change its version and hash together. A new license in the dependency tree fails `cargo-deny` until it is
reviewed and added to `deny.toml`. Pin every third-party action by full commit SHA with the version in a comment
(`uses: owner/action@<sha> # vX.Y.Z`); actionlint does not enforce this, review does.

CI never downloads OpenShell binaries: it builds the policy crates from the `ai-openshell/openshell` git tag. OpenShell's
release attestations cover its built packages, which can be built from another commit than the tag (v0.1.8's .deb came
from 22209de, the tag is f3d9765), so the `openshell-pin` job checks the source pin instead and reports whether GitHub
verified the commit's signature.

OpenShell moved from `NVIDIA/OpenShell` to `ai-openshell/openshell` in November 2026 (upstream #5833). The old
URL redirects, but `Cargo.toml`, `deny.toml` (`allow-git`) and the scripts use the new one, so `cargo deny` rejects a
lock file that still resolves from `NVIDIA/OpenShell` and `scripts/verify-openshell-pin.sh` finds no pin in it.

Clippy gains new lints with every Rust release. If it fails on a newer toolchain but passes on 1.95, fix the lint in a
separate commit (CI will keep using 1.95 until the pin is bumped on purpose in `ci.yml`, `Dockerfile` and `Cargo.toml`).

`docs/CLI.md` and `docs/DIRECTIVES.md` are generated from the code. After changing a flag, directive or attribute run
`scripts/gen-docs.sh` and commit the result; `scripts/gen-docs.sh --check` (and `cargo test`) fail when they are stale.
The inputs/outputs tables in `docs/GITHUB_ACTIONS.md` are generated from `actions/*/action.yml` the same way
(`scripts/gen-actions-docs.sh`). Which docs to update for which change is listed in `AGENTS.md`.

### Upstream compatibility (OpenShell schema changes)

`Cargo.toml` pins both OpenShell crates (`openshell-policy-schema` and the gateway validator `openshell-policy`) to one
OpenShell tag. To see whether the code still builds and passes its tests (including the golden/fixture tests) against
newer OpenShell code, without touching `Cargo.toml` or `Cargo.lock`:

```
scripts/upstream-compat.sh latest-release   # newest stable vX.Y.Z tag
scripts/upstream-compat.sh latest-prerelease  # newest tag, prereleases included (what openshell-next tracks)
scripts/upstream-compat.sh main             # OpenShell HEAD
scripts/upstream-compat.sh v0.1.7-pre.3     # any tag, branch or commit SHA
```

It builds a throwaway copy with both crates repointed to the resolved commit, then installs the Rust version that tree
needs (the highest `rust-version` of openshell-annotate and the repointed OpenShell crates, via
`scripts/openshell-next.sh toolchain`; OpenShell v0.1.11-pre.2 needs 1.95), then runs `cargo build --all-targets`,
`cargo test` and the docs check, and prints `upstream-compat: <target> @ <sha>: compatible|BROKEN` (exit 1 when broken).
`scripts/upstream-compat.sh toolchain <target>` only prepares that tree and prints the toolchain. Set `CARGO_TARGET_DIR`
to reuse a build cache.

`.github/workflows/upstream-compat.yml` runs `latest-release`, `latest-prerelease` and `main` weekly (Mondays 05:00 UTC),
on manual dispatch, on every push to `main` (except docs-only changes), and on pull requests that touch `Cargo.toml`,
`Cargo.lock`, the scripts or the workflow itself. It is informational, not a required check: pushes and pull requests
never turn red because of it. When a *scheduled* run fails, one `report` job collects the failed targets and opens (or comments on) a single issue labelled `upstream-compat`
with the target, the upstream commit and a link to the log. The resolved upstream commit is in each run's job summary.
When a target breaks, fix it on `openshell-next` (below), or bump the pin when `latest-release` moves on.

Tag order comes from `scripts/openshell-tags.sh`: only `vX.Y.Z` and `vX.Y.Z-pre.N` tags count, and a stable `vX.Y.Z`
sorts after its own prereleases (`latest`, `latest-stable`, `list`, `pinned`, `newer A B`, `is-stable A`).

### Following upstream releases

Since 2026-12-19 (Ilan: "stop the pinning, start following nvidia releases for both branches") neither branch stays on a
manually chosen OpenShell version:

| Branch | Follows | Moved by |
|---|---|---|
| `main` | the newest **stable** ai-openshell/openshell release (`scripts/openshell-tags.sh latest-stable`) | `.github/workflows/follow-upstream.yml`, which opens a bump pull request |
| `openshell-next` | the newest release tag, **prereleases included** (`scripts/openshell-tags.sh latest`) | `.github/workflows/openshell-next.yml`, which pushes to the branch (below) |

The exact tag stays in `Cargo.toml` and the commit in `Cargo.lock`, so every build is reproducible; only the manual
choice of the tag is replaced.

`.github/workflows/follow-upstream.yml` runs daily (05:43 UTC, plus 08:43 UTC as a backup) and on manual dispatch
(optional `tag` input, stable tags only). It runs `scripts/follow-upstream.sh bump stable`, which moves both OpenShell
crates to the newest stable tag when it is newer than `main`'s pin and, when that release needs a newer Rust, raises
`rust-version` in `Cargo.toml` and the hard-coded Rust versions in `ci.yml`, `security.yml`, `release.yml`, the
`Dockerfile` and the `actions/lib/setup.sh` fallback (never lowered). It then installs the toolchain the result needs,
runs fmt, clippy, the tests, the gateway policy tests, the docs checks, `scripts/verify-doc-versions.sh` and
`scripts/verify-openshell-pin.sh`, pushes `chore/follow-upstream-<tag>` and opens a pull request against `main` labelled
`follow-upstream`. The pull request lists the upstream release and compare links, the toolchain change, the test
result, and any place that still names another version (`scripts/follow-upstream.sh versions`).

- **Never merged automatically.** A bump pull request waits for review and Ilan's approval like any other pull request.
- **No duplicates.** The branch name carries the tag. When that branch exists, or a pull request from it exists in any
  state (open, merged or closed), the tag is not proposed again; a rejected bump stays rejected until a newer release.
  The two daily slots share one concurrency group. When a newer stable release appears while an older bump pull request
  is still open, the older one gets one comment saying so.
- **Doc versions.** After moving the pin or the toolchain, the bump rewrites the statements of the current OpenShell
  pin and Rust version in the README, AGENTS.md, Dockerfile, ROADMAP.md and docs to the versions in `Cargo.toml`
  (`scripts/verify-doc-versions.sh --fix pin` and `--fix rust`), so the bump pull request already names the new
  versions there.
- **Before merging a bump**, review the upstream changes and update what still names the old version: behaviour notes
  in the README and docs, generated policy headers, goldens (`UPDATE_GOLDEN=1 cargo test`), and add a CHANGELOG line
  under `## [Unreleased]`. The workflow moves the pin and the toolchain and rewrites the current-version statements.
- **Checks.** The bump commit is pushed with `GITHUB_TOKEN`, so its `pull_request` runs wait for **Approve workflows to
  run**; the workflow dispatches `ci.yml` and `security.yml` on the branch instead. A person pushing to the bump branch
  (for example the version notes) starts the normal checks.
- **Repository setting.** Opening the pull request needs *Settings → Actions → General → Workflow permissions → Allow
  GitHub Actions to create and approve pull requests*. While it is off, the run pushes the branch, fails at
  `gh pr create`, and a person opens the pull request from `chore/follow-upstream-<tag>`.

By hand: `scripts/follow-upstream.sh bump stable` (or `bump stable vX.Y.Z`) on a branch from `main`.

### Tracking the next OpenShell release (`openshell-next`)

`openshell-next` is the one long-lived branch besides `main`. It is `main` plus the OpenShell pin moved to the newest
upstream tag, prereleases included (for example `v0.1.11-pre.2` while `main` is on `v0.1.13`), plus any fix that only
makes sense on that version. It exists so the next OpenShell is integrated, and its breakage fixed, before it ships as
stable. A draft pull request `openshell-next` → `main` and an issue labelled `openshell-next` track it; the issue gets a
comment for every new upstream tag.

`.github/workflows/openshell-next.yml` runs twice daily (04:17 and 07:17 UTC) and on manual dispatch (optional `tag` input to pin a
specific tag, `report` to comment even when nothing changed). The later schedule is a backup: GitHub may start scheduled
runs hours late or drop one under load. The two slots share the `openshell-next` concurrency group (`cancel-in-progress:
false`), so a delayed early run is not cancelled when the later one starts; the second run then no-ops (no push, no issue
comment) if the pin is unchanged and everything already passed. Dispatch it by hand when you need a bump now. It:

1. checks out `openshell-next` (recreating it from `main` if it was deleted) and merges `origin/main` into it with a
   signed-off merge commit. If both sides changed the pin it keeps the newer tag (and the branch's `rust-version` when
   it is higher than main's). Conflicts in files checked by `scripts/verify-doc-versions.sh` are also resolved when
   the conflicting lines differ only in their current OpenShell pin or Rust statements; the same merge commit rewrites
   those statements to the resulting versions. Any other conflict stops the run without pushing and is reported on the
   issue for a human to resolve;
2. moves the pin when upstream has a newer tag (`scripts/openshell-next.sh update`) and commits Cargo.toml, Cargo.lock
   and the rewritten pin statements as `github-actions[bot]` with a `Signed-off-by` line. When there is no newer tag it
   commits nothing, and unexpected uncommitted changes fail the step;
3. installs the Rust version the branch needs, the highest `rust-version` of openshell-annotate and the pinned
   OpenShell crates (`scripts/openshell-next.sh toolchain`; v0.1.11-pre.2 needs 1.95), and runs `cargo fmt --check`,
   clippy, `cargo test --locked` and `scripts/gen-docs.sh --check` in the same job. The dispatched `ci.yml` uses the
   toolchain the branch's own `ci.yml` pins;
4. pushes the branch, even when the tests fail (the branch mirrors upstream; the fix is made on top), then dispatches
   `ci.yml` on it, because a push with `GITHUB_TOKEN` starts no `push` workflow. The dispatched run publishes its result
   as the commit statuses `CI (dispatched) / check` and `CI (dispatched) / audit`, which is what the tracking PR shows.
   The PR's own `pull_request` runs for that commit (CI, Upstream compatibility, Release) are created *awaiting
   approval*: since 2026-06-11 GitHub holds every `pull_request` run caused by a `GITHUB_TOKEN` update until someone with
   write access selects **Approve workflows to run** on the PR, whatever the fork-approval setting says. Approving is
   optional while the PR is a draft; the named `check` / `audit` checks appear only after that, or after a person
   pushes to the branch;
5. comments on the tracking issue when the pin moved, the branch was created, or the merge or tests failed: the old and
   new tag, links to the upstream release and compare view, the test result and log tail, and the run. A **stable** tag
   adds a note to promote the branch (see "Promoting `openshell-next`" in `docs/RELEASING.md`).

It uses only `GITHUB_TOKEN` (`contents: write` for `openshell-next`, `issues: write`, `actions: write` to dispatch CI,
`pull-requests: read`; the dispatched CI run adds `statuses: write` for its status job). It never pushes to `main` or opens pull requests. The branch tooling always comes from `main`:
the workflow copies `scripts/openshell-next.sh` and `scripts/openshell-tags.sh` to a temp dir before checking out
`openshell-next` and runs them against that checkout (`OPENSHELL_ANNOTATE_ROOT=<checkout>`), so a fix to the scripts
takes effect on the next run and the branch does not need its own copy. Steps run with `shell: bash` (`-eo pipefail`),
so a failure piped into `tee` still fails the step, the run, and the issue comment.

Working on the branch by hand:

```
git fetch origin && git switch openshell-next && git pull --ff-only
scripts/openshell-next.sh sync              # merge origin/main (what the workflow does first)
scripts/openshell-next.sh update            # move the pin if upstream has a newer tag (edits files only)
scripts/openshell-next.sh bump v0.1.8-pre.3 # or pin an exact tag
OPENSHELL_ANNOTATE_ROOT=../other-checkout scripts/openshell-next.sh update  # work on another checkout
TOOLCHAIN=1.95 scripts/ci-local.sh
```

Fixes for breakage on the new OpenShell go in a `fix/<name>` branch off `openshell-next` with a PR into
`openshell-next`. A fix that is also correct on `main`'s pin goes to `main` first (its own issue and PR) and reaches
`openshell-next` with the next sync. Never force-push or rebase `openshell-next`: it only moves forward by merges.

`cargo audit` ignores are listed in `.cargo/audit.toml`, each with its advisory and the condition for removing it.
Today that is `RUSTSEC-2026-0459` (`libsqlite3-sys` pinned by OpenShell's `sqlx`, #76): whenever you bump the OpenShell
pin, run `cargo tree -i libsqlite3-sys --target all` and drop the ignore once it resolves to 0.39.0 or newer.
`cargo deny` needs no such ignore (`deny.toml` has none): it checks only crates in the build graph, and
`libsqlite3-sys` is in `Cargo.lock` but not built. Any advisory ignore added to `deny.toml` needs a `reason`.

## 5. Try it on a tiny project

```
export PATH="$PWD/target/release:$PATH"
mkdir -p /tmp/oa-demo/src && cd /tmp/oa-demo
cat > openshell-annotate.toml <<'CFG'
[languages]                          # the real executable path of each language inside your sandbox image
javascript = "/usr/local/bin/node"
python = "/usr/bin/python3"
CFG
cat > src/app.js <<'JS'
// @openshell egress api.example.com:443 reason="fetch weather" access=read-only
async function weather() { return fetch("https://api.example.com/v1/weather"); }
JS
cat > src/telemetry.js <<'JS'
async function telemetry() { return fetch("https://telemetry.example.net/ping", { method: "POST" }); }
JS
cat > src/cache.py <<'PY'
# @openshell fs write /workspace/cache reason="result cache"
def save(p, b):
    open("/workspace/cache/" + p, "wb").write(b)
PY

openshell-annotate scan             # 2 directive(s) (a file without directives is counted too)
openshell-annotate lint             # warning[net]: unannotated network call to telemetry.example.net:443 (--> src/telemetry.js:1:1, with context and a fix)
openshell-annotate lint --format compact   # same findings, one line each: src/telemetry.js:1: warning[net]: fetch() without ...
openshell-annotate lint --deny-warnings; echo $?        # 1 (a warning now fails)
sed -i '1i // @openshell egress telemetry.example.net:443 reason="usage ping" allow="POST:/ping"' src/telemetry.js
openshell-annotate lint --deny-warnings; echo $?        # 0
mkdir -p openshell
openshell-annotate generate -o openshell/policy.yaml    # 3 directive(s) -> 2 network rule(s) ... fs read 0 / write 1
openshell-annotate drift --policy openshell/policy.yaml # no drift
sed -i 's/read-only/read-write/' src/app.js
openshell-annotate drift --policy openshell/policy.yaml; echo $?   # changed [live] network_policies api_example_com ... ; 1
```

`policy.yaml` has one comment per entry with its reason and `file:line`, and is re-validated with OpenShell's own schema
parser before it is written.

`diff-logs` closes the loop after a sandbox run. Feed it `openshell logs <sandbox> --source sandbox` output or the sandbox's OCSF
JSONL; it suggests a directive for every denied connection no directive covers, and lists directives that never matched:

```
openshell-annotate diff-logs path/to/sandbox.log        # exit 1 while directives are missing; --deny-stale also fails on stale ones
openshell-annotate diff-logs path/to/sandbox.log --write  # inserts directives at the offending source line when it can find one,
                                                          # otherwise writes openshell/observed-egress.sh (scanned like any source: review or delete it)
```

Sample logs for both formats are in `tests/fixtures/logs/`. Filesystem denials are not logged by OpenShell 0.1.10, so
`diff-logs` only sees network and L7 events. It reads no sandbox attribution fields, so OpenShell v0.1.8 moving
`container.uid`/`container.name` to `device.container.*` (ai-openshell/openshell#5048) needs no change; the OCSF fixture
is real v0.1.7 output.

`diff-logs` reads only network (4001) and HTTP (4002) activity. Gateway API Activity records (class 6003) are
skipped, so OpenShell v0.1.9 reporting write-method authorization denials as Create/Update/Delete instead of Other
(`type_uid` 600399, ai-openshell/openshell#5606) needs no change; a unit test covers both shapes.

OpenShell v0.1.10 names the real process on network and HTTP records (`actor.process.pid`, `created_time` and
`parent_process.pid`, ai-openshell/openshell#5251) instead of pid 0, and gateway audit records list the resources a
change touched, with `resources[].data` (ai-openshell/openshell#5612). `diff-logs` takes the binary from
`actor.process.file.path` or `actor.process.name` only (never the parent) and skips class 6003, so neither needs a
change; `tests/fixtures/logs/ocsf-0.1.10.jsonl` (hand-written in the v0.1.10 shape) and a unit test cover both. The
Chrono-to-Jiff timestamp change (ai-openshell/openshell#5763) and the `ForwardTcp` OCSF event
(ai-openshell/openshell#5944) are not in v0.1.10. On Kubernetes nodes with a kernel older than 6.4, v0.1.10 sandboxes
cannot open outbound connections at all and log no `NET:*` events (ai-openshell/openshell#6069, open), so a sandbox
flow there produces no logs for `diff-logs`.

## 6. Docker image

```
scripts/docker-build.sh                     # openshell-annotate:dev, about 35 MB; ~40 s without cache, a few seconds cached
docker run --rm openshell-annotate:dev --version
docker run --rm -u "$(id -u):$(id -g)" -v "$PWD":/src openshell-annotate:dev lint --deny-warnings
docker run --rm -u "$(id -u):$(id -g)" -v "$PWD":/src openshell-annotate:dev generate -o openshell/policy.yaml
```

The image has no shell; its entrypoint is the binary and its workdir is `/src`. Output matches the host binary byte for byte.
`-u` keeps files you generate owned by you. Set `IMAGE=name:tag` to change the tag; extra arguments go to `docker build`.

## 7. Full flow with a real sandbox (optional)

`scripts/flow.sh` runs scan, generate, lint, drift, a schema check, optionally a real OpenShell sandbox, and `diff-logs`, and
writes `openshell/flow-report.md` in the project:

```
scripts/flow.sh /path/to/project                                  # static checks only
scripts/flow.sh /path/to/project --diff-logs sandbox.log          # + diff-logs on an existing log
scripts/flow.sh /path/to/project --image my-image:tag --run-seconds 30 --exercise exercise.js -- sleep 600
```

It needs `openshell` and `openshell-prover` 0.1.10 on PATH and a connected gateway (`openshell status` shows `Connected`), and
`OPENSHELL_ANNOTATE=/path/to/binary` if the binary is not on PATH. The image's interpreter paths must be real executables
(not symlinks) and match `[languages]` in `openshell-annotate.toml`, because OpenShell matches the resolved binary path.
A bare `sleep` workload produces no traffic and so no events: drive the sandbox with `--exercise FILE.js` (run with `node -e`),
or run your own commands with `openshell sandbox exec -n <name> -- ... </dev/null` while it is up, then run `diff-logs`.
Use dummy credentials only. Exit status: 0 clean, 1 a check failed, 2 usage error.

Maintainers also keep a separate, optional fixtures suite with one case per policy variation that runs against real sandboxes.
It is not needed to contribute; `cargo test` covers the generator.

## 8. Branch workflow

`main` is protected: no direct commits or pushes, only branches and pull requests (full rules in `CONTRIBUTING.md`).
The one long-lived branch is `openshell-next`, which the `openshell-next` workflow updates (see section 4).

```
git switch main && git pull --ff-only
git switch -c feat/short-name                  # or fix/..., docs/..., chore/...
# edit, add a test, then run: TOOLCHAIN=1.95 scripts/ci-local.sh
git commit -s -m "feat: what and why"          # -s adds the DCO Signed-off-by line (required)
git push -u origin feat/short-name             # CI runs on every push to a pull request
gh pr create --fill                            # open the PR into main
gh pr checks --watch                           # wait for the required checks (CI and Security) to pass
gh pr merge --squash                           # squash merge; the branch is deleted automatically
```

CI must pass and the branch must be up to date with `main` (`git rebase origin/main` or the "Update branch" button).
Missing sign-off: `git commit --amend -s` (last commit) or `git rebase --signoff main`. Use conventional prefixes
(`feat:`, `fix:`, `docs:`, `chore:`, `test:`), and make sure `git config user.name` and `user.email` are the identity you
want public; GitHub's noreply address works.

The protection ruleset lives in `.github/rulesets/protect-main.json`; apply it with `scripts/protect-main.sh` (needs a
public repo or a paid plan). `.github/rulesets/protect-openshell-next.json` blocks force pushes to and deletion of
`openshell-next` (the workflow only fast-forwards it); apply it once with
`gh api -X POST repos/ilanh/openshell-annotate/rulesets --input .github/rulesets/protect-openshell-next.json`.

## 9. Troubleshooting

| Symptom | Cause and fix |
|---|---|
| `cargo: command not found` over ssh or in cron | rustup's `~/.cargo/bin` is only on PATH in login shells: run `. "$HOME/.cargo/env"` first |
| `error: failed to select a version` / git fetch of `OpenShell` fails | the schema crate comes from github.com; check network or proxy; `--locked` needs the tag commit recorded in `Cargo.lock` |
| clippy errors that CI does not show | newer toolchain; run with `TOOLCHAIN=1.95` or fix the new lint |
| `docs are stale` | run `scripts/gen-docs.sh` and commit `docs/` |
| `docs/GITHUB_ACTIONS.md is out of date with actions/*/action.yml` | run `scripts/gen-actions-docs.sh` and commit it; add a `BEGIN/END actions-docs <name>` section for a new action |
| sandbox probes get `403` from `api.github.com` | unauthenticated GitHub API rate limit (60 requests per hour per IP), not a policy decision; wait for the reset or use another host |
| `openshell-prover: not found` in `flow.sh` | install the OpenShell 0.1.10 tools; the static commands (`scan`, `generate`, `lint`, `drift`, `diff-logs`) do not need them |
