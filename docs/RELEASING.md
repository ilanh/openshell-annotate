# Releasing and verifying

A release is created by pushing a version tag. `.github/workflows/release.yml` then builds, packages, attests and
publishes everything. Nothing is published from a branch or a pull request, and the workflow needs no secrets: it uses
the job's short-lived `GITHUB_TOKEN` (permissions are declared per job, `contents: read` by default).

## What a release contains

| Asset | Notes |
|---|---|
| `openshell-annotate-<version>-x86_64-unknown-linux-musl.tar.gz`, `...-aarch64-unknown-linux-musl.tar.gz` | static binaries, run on any Linux (glibc or musl) |
| `openshell-annotate-<version>-x86_64-apple-darwin.tar.gz`, `...-aarch64-apple-darwin.tar.gz` | macOS Intel and Apple silicon (the Intel one is cross-compiled on an arm64 runner) |
| `openshell-annotate-<version>.spdx.json` | SBOM (SPDX) generated from `Cargo.lock` with syft |
| `SHA256SUMS` | SHA-256 of every file above |
| `ghcr.io/ilanh/openshell-annotate:<version>` | multi-arch (amd64, arm64) image on distroless/static that contains the same two Linux binaries; `:latest` moves only for stable releases |

Each tarball holds `openshell-annotate-<version>-<target>/{openshell-annotate,LICENSE,README.md}` and is built
deterministically (sorted entries, fixed mtime, `gzip -n`), so packaging the same binary twice gives the same bytes.
The tarballs, SBOM, `SHA256SUMS` and the image carry a GitHub build provenance attestation
(`actions/attest-build-provenance`): a signed statement, recorded in GitHub's attestation store and the public Sigstore
log, that this repository's `release.yml` produced exactly those bytes from the tagged commit.

## Cutting a release

1. Start from an up-to-date `main`. Make sure `CHANGELOG.md` has any hand-written notes under `## [Unreleased]`.
2. `scripts/release.sh 0.2.0` (or `0.2.0-rc.1`). It bumps `Cargo.toml` and `Cargo.lock`, moves the unreleased notes
   into a new `## [0.2.0]` section together with the squash-merged PR titles since the previous tag, and prints the next
   commands. It edits files only: it never commits, tags or pushes. It also moves the `version` defaults of
   `actions/setup` and `actions/check`, regenerates the tables in `docs/GITHUB_ACTIONS.md`, rewrites the
   statements of the current openshell-annotate version in the README, `SECURITY.md` and docs
   (`scripts/verify-doc-versions.sh --fix crate`), and then runs `scripts/verify-doc-versions.sh`.
3. Review `git diff`. The README and docs must name the new version, the current OpenShell pin and the Rust
   version; `scripts/verify-doc-versions.sh` (run by `release.sh`, by CI and by `scripts/ci-local.sh`)
   fails and lists `file:line` for every statement that does not. Then open a PR from a `chore/release-v0.2.0` branch (`main` is protected) and merge it.
4. Tag the merged commit on `main` and push the tag. This is the step that publishes:
   ```
   git checkout main && git pull --ff-only
   git tag -s v0.2.0 -m "v0.2.0"        # or `git tag -a` if you do not sign tags
   git push origin v0.2.0
   ```
5. Watch the run under Actions. When it is green the release, assets and image exist.

Tag rules, enforced by the `plan` job (it fails before anything is built or published):

- the tag must look like `vMAJOR.MINOR.PATCH` or `vMAJOR.MINOR.PATCH-<prerelease>` (`v0.2.0-rc.1`, `v0.2.0-pre.3`);
- the tag version must equal `version` in `Cargo.toml`;
- a tag with a `-` suffix is published as a **prerelease** (not "latest", and the image does not get `:latest`);
- a stable tag must point at a commit that is on `main`. Prerelease tags may be cut from a branch, which is how you test
  the pipeline with a real artifact without touching `latest`.

If a run fails after the image was pushed, re-run the failed jobs: pushing the same version tag again to the image is
idempotent, and `gh release create` is the last step. To abandon a bad release, delete the GitHub release and the tag,
fix forward and publish a new version; do not reuse a version number that people may have downloaded.

Pull requests that touch the release workflow, packaging scripts, `Dockerfile.release`, `install.sh` or `Cargo.*` run
the same builds as a dry run (no login, no push, no attestation, no release), so changes to the pipeline are tested
before a tag exists.

### One-time setup

- The first image push creates the `ghcr.io/ilanh/openshell-annotate` package as **private**. In the repository's
  Packages settings, link it to the repository (the `org.opencontainers.image.source` label does this automatically) and
  change its visibility to public so that anyone can `docker pull` it.
- Actions must be allowed to create attestations (the default for public repositories). If you restrict allowed actions,
  permit `actions/*`, `docker/*` and `anchore/sbom-action`. All actions are pinned to a commit SHA.

## Updating `main` when OpenShell ships stable

| Branch | Follows | How it moves |
|---|---|---|
| `openshell-next` | the newest OpenShell tag, prereleases included | `.github/workflows/openshell-next.yml` (04:17 and 07:17 UTC) commits and pushes bumps directly to the branch |
| `main` | the newest **stable** OpenShell release | `.github/workflows/follow-upstream.yml` proposes a separate bump pull request |

`openshell-next` reports its bumps and test results on the tracking issue labelled `openshell-next`
([#98](https://github.com/ilanh/openshell-annotate/issues/98)). When it moves to a stable tag, that comment points to
this section. `follow-upstream.yml` runs daily (05:43 UTC, plus 08:43 UTC as a backup) and on manual dispatch. It runs
`scripts/follow-upstream.sh bump stable`, builds and tests the result, pushes `chore/follow-upstream-<tag>` and opens a
pull request against `main` (see `docs/DEVELOPING.md`, "Following upstream releases"). For example,
[#129](https://github.com/ilanh/openshell-annotate/pull/129) moved `main` to OpenShell v0.1.14.

To bring a stable release to `main`:

1. Find the open bump pull request from `chore/follow-upstream-vX.Y.Z`, labelled `follow-upstream`. If there is none
   yet, you can run the **Follow upstream releases** workflow by hand.
   - If the workflow pushed the branch but could not open the pull request (for example, GitHub Actions is not
     allowed to create pull requests), open the pull request from that existing branch. The workflow does not propose
     a tag again once its branch or a pull request for it exists.
   - To prepare a bump by hand, open an issue first, create `chore/follow-upstream-vX.Y.Z` from `main`, run
     `scripts/follow-upstream.sh bump stable vX.Y.Z`, commit with `git commit -s`, push and open the pull request.
2. Read the upstream release notes and the compare link in the pull request. The bump rewrites the statements of the
   current OpenShell pin and Rust version in the README, AGENTS.md, `Dockerfile`, ROADMAP.md and docs. On the bump
   branch, review and update anything else that still names the old version: behaviour notes, generated policy
   headers and goldens (`UPDATE_GOLDEN=1 cargo test`, then review). Add a CHANGELOG line under `## [Unreleased]`, and
   run `scripts/verify-doc-versions.sh` and `scripts/verify-openshell-pin.sh`.
3. Put `Closes #<issue>` in the pull request for the issue that covers the bump. Refer to the tracking issue as
   `Refs #98` if needed, so it stays open.
4. Wait for the required checks (`check`, `audit` and the `Security` jobs `actionlint`, `gitleaks`, `cargo-deny`,
   `openshell-pin`). These come from the pull request's `pull_request` runs. If the head is still a bot commit, select
   **Approve workflows to run** on the pull request; a person pushing to the bump branch also starts them. The
   `CI (dispatched)` statuses do not count as the required checks.
5. After Ilan approves, squash-merge the bump pull request. Bump pull requests are never merged automatically.
6. Cut a release of openshell-annotate as usual if users should get the new pin, with the README and docs naming the
   new versions (see "Cutting a release").

`openshell-next` is not merged into `main` to deliver a stable release. It keeps following the newest tag, and when
`openshell-next.yml` next merges `main` into it, `scripts/openshell-next.sh sync` keeps the newer of the two pins. This
applies even if `openshell-next` has already moved on to the next release's prereleases.

Never put a prerelease pin on `main`: stable openshell-annotate releases build against stable OpenShell only.

## Installing

```
curl -fsSL https://raw.githubusercontent.com/ilanh/openshell-annotate/main/install.sh | sh
curl -fsSL https://raw.githubusercontent.com/ilanh/openshell-annotate/main/install.sh | sh -s -- --version v0.2.0-rc.1 --dir /usr/local/bin
```

`install.sh` picks the right archive for the OS and CPU, downloads `SHA256SUMS` next to it and refuses to install on a
mismatch. A checksum fetched from the same place as the archive only detects a corrupted download; for trust in where
the binary came from use `--verify` (needs the GitHub CLI) or verify by hand as below. Default install directory is
`~/.local/bin`; "latest" means the newest stable release (prereleases need `--version`).

## Verifying a download

Everything below needs only the file and the [GitHub CLI](https://cli.github.com) (`gh` 2.49 or newer).

```
# the archive was built by this repository's release workflow, from the tagged commit
gh attestation verify openshell-annotate-0.2.0-x86_64-unknown-linux-musl.tar.gz --repo ilanh/openshell-annotate

# stricter: pin the signing workflow too
gh attestation verify openshell-annotate-0.2.0-x86_64-unknown-linux-musl.tar.gz \
  --repo ilanh/openshell-annotate \
  --signer-workflow ilanh/openshell-annotate/.github/workflows/release.yml

# checksums of everything you downloaded (SHA256SUMS is itself attested)
gh attestation verify SHA256SUMS --repo ilanh/openshell-annotate
sha256sum --check --ignore-missing SHA256SUMS        # macOS: shasum -a 256 --check --ignore-missing SHA256SUMS

# the container image
gh attestation verify oci://ghcr.io/ilanh/openshell-annotate:0.2.0 --repo ilanh/openshell-annotate
```

`gh attestation verify --format json` prints the signed statement: the source repository, the commit SHA, the tag
(`refs/tags/v0.2.0`) and the workflow run that built the file.

## Building the same thing locally

```
cargo build --release --locked                 # whatever your host is
scripts/smoke.sh target/release/openshell-annotate
scripts/package.sh v0.2.0 x86_64-unknown-linux-gnu target/release/openshell-annotate dist
```

The release targets are built on GitHub's runners with Rust 1.95: on Ubuntu with `musl-tools` and
`CC_<target>=musl-gcc` for the static Linux binaries (the tree-sitter grammars are C), and with the stock toolchain on macOS.
The workflow passes `--remap-path-prefix` so no build paths end up in the binary.
