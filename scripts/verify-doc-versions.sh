#!/usr/bin/env bash
# Verify that the README, docs and other statements of the *current* versions name the versions in Cargo.toml.
#   scripts/verify-doc-versions.sh          # check: exit 1 and list file:line for every stale or missing statement
#   scripts/verify-doc-versions.sh --fix    # rewrite those statements to the current versions, then check
#   scripts/verify-doc-versions.sh --fix pin|rust|crate   # rewrite only statements of that kind, then check
#   scripts/verify-doc-versions.sh --files [pin|rust|crate]   # list the files the rules cover
#   scripts/verify-doc-versions.sh --normalize-versions <file> <input>   # print <input> with <file>'s pin and Rust versions masked
# Run by the "docs name the current versions" step of the check job in .github/workflows/ci.yml, by
# scripts/ci-local.sh and by scripts/release.sh. scripts/follow-upstream.sh runs --fix after a bump, and
# scripts/openshell-next.sh after it moves the openshell-next pin.
#
# Expected values, read from Cargo.toml:
#   crate  [package] version   (openshell-annotate's own version; written with a leading v except in image tags)
#   pin    tag of the openshell-policy-schema git dependency (the OpenShell pin)
#   rust   rust-version
#
# How it decides: it looks only at explicit, anchored statements that say what this checkout *is* or builds against
# right now. Each rule is a file plus an extended regular expression whose prefix ends right before the version and
# whose suffix follows it, so every match is one statement and the captured version is compared with the expected one.
# Historical notes ("since OpenShell v0.1.10", "OpenShell v0.1.10 changes", "check@v0.1.0-rc.3 and older", "releases
# after v0.1.0-rc.3"), examples ("for example v0.1.11-pre.2 while main is on v0.1.13", the install.sh usage comment),
# records of past test runs ("Rust 1.94 and 1.95"), the CHANGELOG, and tests/ and examples/ match no rule.
# A rule that matches nothing is reported as a missing statement, so rewording a checked line cannot silently drop it
# from the check: when you reword one, update its rule here. --fix replaces only the captured version of each match.
# Rules (kind, file, statement):
#   crate  README.md                 Early pre-release **vX** (...)
#   pin    README.md                 ... `openshell-policy-schema` @ vY)
#   pin    AGENTS.md                 OpenShell `vY` tag (see `Cargo.toml` ...
#   rust   AGENTS.md                 `cargo build && cargo test` (Rust R+)
#   pin    Dockerfile                # `openshell-policy-schema` is a git dependency ... (tag vY, commit pinned
#   pin    docs/DEVELOPING.md        ... git dependency on the `vY` tag)
#   pin    ROADMAP.md                ... public OpenShell repo at tag vY, ...
#   crate  SECURITY.md               The latest pre-release tag (currently **vX**)
#   crate  README.md, docs/GITHUB_ACTIONS.md   uses: ilanh/openshell-annotate/actions/<name>@vX
#   crate  README.md                 .../ilanh/openshell-annotate/vX/install.sh | sh -s -- --version vX
#   crate  README.md                 git clone ... --branch vX ...; cargo install --git ... --tag vX --locked
#   crate  README.md                 docker run ... ghcr.io/ilanh/openshell-annotate:X ...
#   crate  docs/GITHUB_ACTIONS.md    | `version` | no | `vX` | ...  (tables generated from the action.yml defaults)
#   crate  docs/GITHUB_ACTIONS.md    a release tag, e.g. `@vX`, or that tag's commit SHA
#   rust   README.md, docs/DEVELOPING.md, docs/GITHUB_ACTIONS.md, docs/RELEASING.md, CONTRIBUTING.md,
#          .github/pull_request_template.md: the lines that state the Rust version this checkout needs or CI pins
set -euo pipefail
ROOT=$(cd "${OPENSHELL_ANNOTATE_ROOT:-$(dirname "$0")/..}" && pwd)
cd "$ROOT"

FIX=false
ONLY=""
MODE=check
case "${1:-}" in
  --fix) FIX=true; ONLY="${2:-}" ;;
  --files) MODE=files; ONLY="${2:-}" ;;
  --normalize-versions) MODE=normalize; [ $# -eq 3 ] || exit 2 ;;
  "") ;;
  -h|--help) sed -n '2,6p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
  *) sed -n '2,6p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2 ;;
esac
case "$ONLY" in ""|pin|rust|crate) ;; *) echo "--fix takes pin, rust or crate" >&2; exit 2 ;; esac

if [ "$MODE" = check ]; then
crate=$(awk '/^\[package\]/{p=1;next} /^\[/{p=0} p && /^version[[:space:]]*=/{sub(/^version[[:space:]]*=[[:space:]]*"/,"");sub(/".*$/,"");print;exit}' Cargo.toml)
pin=$(sed -nE 's/^openshell-policy-schema[[:space:]]*=.*tag[[:space:]]*=[[:space:]]*"([^"]+)".*/\1/p' Cargo.toml | head -n 1)
rust=$(sed -nE 's/^rust-version[[:space:]]*=[[:space:]]*"([^"]+)".*/\1/p' Cargo.toml | head -n 1)
[ -n "$crate" ] || { echo "::error::no [package] version in Cargo.toml" >&2; exit 1; }
[ -n "$pin" ] || { echo "::error::no openshell-policy-schema tag in Cargo.toml" >&2; exit 1; }
[ -n "$rust" ] || { echo "::error::no rust-version in Cargo.toml" >&2; exit 1; }
fi

# Tab-separated rules: kind, file, prefix (ends right before the version), suffix ("" = anything, "$" = end of line).
# kind: pin | rust | crate (version written vX) | nov (crate version written without the v, image tags)
rules() {
  printf '%s\n' \
    'crate	README.md	^Early pre-release [*][*]v	[*][*]' \
    'pin	README.md	openshell-policy-schema. @ 	[)]' \
    'pin	AGENTS.md	^[[:space:]]*OpenShell .	. tag [(]see .Cargo[.]toml.' \
    'rust	AGENTS.md	^- Build/test: .cargo build && cargo test. [(]Rust 	[+][)]' \
    'pin	Dockerfile	openshell-policy-schema. is a git dependency .*[(]tag 	, commit pinned' \
    'pin	docs/DEVELOPING.md	OpenShell schema crate is a git dependency on the .	. tag[)]' \
    'pin	ROADMAP.md	public OpenShell repo at tag 	,' \
    'crate	SECURITY.md	^The latest .pre-release.*[(]currently [*][*]v	[*][*][)]' \
    'crate	README.md	uses: ilanh/openshell-annotate/actions/[a-z-]+@v	$' \
    'crate	docs/GITHUB_ACTIONS.md	uses: ilanh/openshell-annotate/actions/[a-z-]+@v	$' \
    'crate	README.md	raw[.]githubusercontent[.]com/ilanh/openshell-annotate/v	/install[.]sh' \
    'crate	README.md	install[.]sh [|] sh -s -- --version v	$' \
    'crate	README.md	^git clone .*--branch v	 ' \
    'crate	README.md	^cargo install --git .*--tag v	 --locked' \
    'nov	README.md	docker run .*ghcr[.]io/ilanh/openshell-annotate:	 ' \
    'crate	docs/GITHUB_ACTIONS.md	^[|] .version. [|] no [|] .v	. [|]' \
    'crate	docs/GITHUB_ACTIONS.md	a release tag, e[.]g[.] .@v	.,' \
    'rust	README.md	Install a tagged checkout instead [(]Rust 	[+]' \
    'rust	docs/DEVELOPING.md	^[|] build and test [|] Rust [*][*]	[*][*] or newer' \
    'rust	docs/DEVELOPING.md	rustup[.]rs[)][.] CI pins 	 *[|]' \
    'rust	docs/DEVELOPING.md	^rustup toolchain install 	' \
    'rust	docs/DEVELOPING.md	^cargo [+]	 ' \
    'rust	docs/DEVELOPING.md	^TOOLCHAIN=	 ' \
    'rust	docs/DEVELOPING.md	passes on 	, fix the lint' \
    'rust	docs/DEVELOPING.md	CI will keep using 	 until' \
    'rust	docs/GITHUB_ACTIONS.md	.cargo. 	[+] [(]or .rustup.[)]' \
    'rust	docs/GITHUB_ACTIONS.md	needs Rust 	[+]; otherwise' \
    'rust	docs/GITHUB_ACTIONS.md	otherwise it installs 	 with .rustup.' \
    'rust	docs/RELEASING.md	^The release targets are built on GitHub.s runners with Rust 	:' \
    'rust	CONTRIBUTING.md	.TOOLCHAIN=	 scripts/ci-local[.]sh.' \
    'rust	.github/pull_request_template.md	[(].TOOLCHAIN=	 scripts/ci-local[.]sh.[)]'
}

expected() { case "$1" in crate|nov) printf '%s' "$crate" ;; pin) printf '%s' "$pin" ;; rust) printf '%s' "$rust" ;; esac; }
want_kind() { case "$ONLY" in "") return 0 ;; crate) [ "$1" = crate ] || [ "$1" = nov ] ;; *) [ "$1" = "$ONLY" ] ;; esac; }

# Scan one rule. Mode check prints "<line>:<got>:<text>" for each stale match, or "MISSING" when nothing matched;
# mode fix prints the file with the captured version of every match replaced by the expected one.
scan() {
  awk -v kind="$1" -v pre="$3" -v suf="$4" -v want="$5" -v mode="$6" '
    BEGIN {
      if (kind == "rust") vpat = "[0-9]+[.][0-9]+"
      else if (kind == "pin") vpat = "v[0-9]+[.][0-9]+[.][0-9]+(-[0-9A-Za-z.-]+)?"
      else vpat = "[0-9]+[.][0-9]+[.][0-9]+(-[0-9A-Za-z.-]+)?"
      full = "(" pre ")(" vpat ")"
      if (suf == "$") full = full "$"; else if (suf != "") full = full "(" suf ")"
      hits = 0
    }
    {
      line = $0; out = ""; pos = 1
      while (match(substr(line, pos), full)) {
        s = pos + RSTART - 1; len = RLENGTH
        seg = substr(line, s, len)
        # length of the prefix inside the matched segment (a leading ^ only anchors the line start)
        pbody = pre
        if (substr(pre, 1, 1) == "^") { pbody = substr(pre, 2); if (s != 1) break }
        if (!match(seg, "^" pbody)) break
        vs = RLENGTH + 1
        rest = substr(seg, vs)
        if (!match(rest, "^" vpat)) break
        vlen = RLENGTH
        got = substr(rest, 1, vlen)
        hits++
        if (mode == "fix") {
          out = out substr(line, pos, s - pos) substr(seg, 1, vs - 1) want
          pos = s + vs - 1 + vlen
        } else {
          if (got != want) print FNR ":" got ":" $0
          pos = s + len
        }
      }
      if (mode == "fix") print out substr(line, pos)
    }
    END {
      if (mode != "fix" && hits == 0) print "MISSING"
    }
  ' "$2"
}

TAB=$(printf '\t')
if [ "$MODE" = files ]; then
  while IFS="$TAB" read -r kind file pre suf; do
    [ -n "$kind" ] || continue
    if want_kind "$kind"; then printf '%s\n' "$file"; fi
  done < <(rules) | awk '!seen[$0]++'
  exit 0
fi
if [ "$MODE" = normalize ]; then
  ndir=$(mktemp -d)
  trap 'rm -rf "$ndir"' EXIT
  cat "$3" > "$ndir/a"
  while IFS="$TAB" read -r kind file pre suf; do
    [ "$file" = "$2" ] || continue
    case "$kind" in pin|rust) ;; *) continue ;; esac
    scan "$kind" "$ndir/a" "$pre" "$suf" "@OPENSHELL_VERSION@" fix > "$ndir/b"
    mv "$ndir/b" "$ndir/a"
  done < <(rules)
  cat "$ndir/a"
  exit 0
fi
if $FIX; then
  while IFS="$TAB" read -r kind file pre suf; do
    [ -n "$kind" ] || continue
    want_kind "$kind" || continue
    [ -f "$file" ] || continue
    tmp=$(mktemp)
    scan "$kind" "$file" "$pre" "$suf" "$(expected "$kind")" fix > "$tmp"
    if ! cmp -s "$tmp" "$file"; then cat "$tmp" > "$file"; echo "updated $file ($kind -> $(expected "$kind"))"; fi
    rm -f "$tmp"
  done < <(rules)
fi

status=0
checked=0
report=""
while IFS="$TAB" read -r kind file pre suf; do
  [ -n "$kind" ] || continue
  want=$(expected "$kind")
  if [ ! -f "$file" ]; then report="${report}${file}: missing file"$'\n'; status=1; continue; fi
  res=$(scan "$kind" "$file" "$pre" "$suf" "$want" check)
  if [ "$res" = MISSING ]; then
    report="${report}${file}: statement not found, expected ${kind} ${want} (rule: ${pre})"$'\n'; status=1; continue
  fi
  n=$(grep -cE "(${pre})" "$file" || true)
  checked=$((checked + n))
  while IFS= read -r m; do
    [ -n "$m" ] || continue
    ln=${m%%:*}; rest=${m#*:}; got=${rest%%:*}; text=${rest#*:}
    label=$kind; [ "$kind" = nov ] && label=crate
    report="${report}${file}:${ln}: names ${label} ${got}, Cargo.toml has ${want}: ${text}"$'\n'; status=1
  done <<< "$res"
done < <(rules)

if [ "$status" = 0 ]; then
  echo "doc versions ok: $checked statements name openshell-annotate v$crate, OpenShell $pin and Rust $rust"
else
  printf '%s' "$report" >&2
  echo "::error::README/docs name versions that differ from Cargo.toml (openshell-annotate v$crate, OpenShell $pin, Rust $rust). Update the lines above, or run scripts/verify-doc-versions.sh --fix" >&2
fi
exit "$status"
