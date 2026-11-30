//! Linter: directive validity + heuristic detection of un-annotated network, filesystem-write,
//! secret and subprocess call sites.
//!
//! Call sites come from the tree-sitter extraction in [`crate::ast`] by default. With `[lint] engine = "regex"`, or
//! when a file cannot be parsed, detection is regex based on the lexer's code mask (comments and string contents
//! blanked), so matches inside strings/comments are ignored. Either way it is a heuristic: dynamic URLs and
//! SDK-hidden HTTP calls need a directive or `@openshell ignore`.

use crate::ast::{self, Pth, Site};
use crate::config::Config;
use crate::directive::{Directive, Kind};
use crate::lexer::Language;
use crate::scan::{Scan, Source};
use crate::validate;
use regex::Regex;
use serde::Serialize;
use std::collections::BTreeSet;
use std::sync::OnceLock;

/// Severity of a [`Finding`]; the ordering (errors first) is the report order.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, PartialOrd, Ord)]
#[serde(rename_all = "lowercase")]
pub enum Severity {
    Error,
    Warning,
    Info,
}

/// Where on its line a finding points (0-based byte columns). Only used for the human report.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Span {
    pub col: usize,
    /// End column on the same line; `None` = to the end of the line.
    pub end: Option<usize>,
}

/// One lint result. Only `file`, `line`, `severity`, `category` and `message` are serialized (`--format json` and the
/// compact one-line format are stable); the rest feeds the human report.
#[derive(Debug, Clone, Serialize)]
pub struct Finding {
    /// Path relative to the root, a policy file path, or `.` for repo-level findings.
    pub file: String,
    /// 1-based line; `0` when the finding is not about a specific line.
    pub line: usize,
    pub severity: Severity,
    /// `directive`, `policy`, `net`, `fs`, `env` or `exec`.
    pub category: &'static str,
    /// Self-contained one-line message, as printed by the compact format.
    pub message: String,
    #[serde(skip)]
    pub span: Option<Span>,
    /// Short headline (falls back to `message`).
    #[serde(skip)]
    pub title: Option<String>,
    /// Text printed next to the underline.
    #[serde(skip)]
    pub label: Option<String>,
    /// Suggested fix, usually a copy-pasteable `@openshell` directive (may span lines).
    #[serde(skip)]
    pub help: Option<String>,
    /// Extra context printed after the help (may span lines).
    #[serde(skip)]
    pub note: Option<String>,
}

impl Finding {
    /// Creates a finding with only the serialized fields set.
    pub fn new(
        file: impl Into<String>,
        line: usize,
        severity: Severity,
        category: &'static str,
        message: impl Into<String>,
    ) -> Self {
        Finding {
            file: file.into(),
            line,
            severity,
            category,
            message: message.into(),
            span: None,
            title: None,
            label: None,
            help: None,
            note: None,
        }
    }
    /// Sets the span.
    fn at(mut self, span: Option<Span>) -> Self {
        self.span = span;
        self
    }
    /// Sets the human-report texts: headline, underline label, help and note.
    fn say(
        mut self,
        title: String,
        label: String,
        help: Option<String>,
        note: Option<String>,
    ) -> Self {
        self.title = Some(title);
        self.label = Some(label);
        self.help = help;
        self.note = note;
        self
    }
}

/// `@openshell egress` takes one `host:port[,port]`, so several hosts need one directive each.
fn egress_suggestion<S: AsRef<str>>(hosts: &[S]) -> String {
    hosts
        .iter()
        .map(|h| format!("@openshell egress {} reason=\"...\"", h.as_ref()))
        .collect::<Vec<_>>()
        .join("; ")
}

/// Comment syntax + window used to print copy-pasteable directives.
struct Hints {
    leader: &'static str,
    window: usize,
}

impl Hints {
    /// Uses `#` for Python, shell and the generic `#` languages, `//` otherwise.
    fn new(lang: Language, cfg: &Config) -> Self {
        Hints {
            leader: match lang {
                Language::Python | Language::Shell | Language::Hash => "#",
                _ => "//",
            },
            window: cfg.lint.window,
        }
    }
    /// Returns `d` as a full directive comment line (`# @openshell d`).
    fn dir(&self, d: &str) -> String {
        format!("{} @openshell {d}", self.leader)
    }
    /// One copy-pasteable `egress` directive per host (the grammar has no multi-host form).
    fn egress_dirs<S: AsRef<str>>(&self, hosts: &[S]) -> String {
        hosts
            .iter()
            .map(|h| self.dir(&format!("egress {} reason=\"...\"", h.as_ref())))
            .collect::<Vec<_>>()
            .join("\n")
    }
    /// Returns an `ignore kind=<kind>` directive line.
    fn ignore(&self, kind: &str) -> String {
        self.dir(&format!("ignore kind={kind} reason=\"...\""))
    }
    /// Adds the human texts for an unannotated network call; `hosts` are its uncovered literal destinations.
    fn net_call(&self, f: Finding, what: &str, hosts: &[String]) -> Finding {
        if hosts.is_empty() {
            let help = format!(
                "declare the host this call connects to, on the line above:\n{}\nor, if it is not real egress:\n{}",
                self.dir("egress <host>:443 reason=\"...\""),
                self.ignore("net")
            );
            f.say(
                "network call with no literal destination".into(),
                format!("{what}: destination is not a string literal"),
                Some(help),
                Some(self.cover_note()),
            )
        } else {
            let list = hosts.join(", ");
            let help = format!(
                "declare the destination on the line above{}:\n{}",
                if hosts.len() > 1 {
                    " (one directive per host)"
                } else {
                    ""
                },
                self.egress_dirs(hosts)
            );
            f.say(
                format!("unannotated network call to {list}"),
                format!(
                    "{what} reaches {} with no matching @openshell egress",
                    hosts[0]
                ),
                Some(help),
                Some(self.cover_note()),
            )
        }
    }
    /// Explains how far a directive's coverage reaches.
    fn cover_note(&self) -> String {
        format!(
            "a directive covers calls on its own line and up to {} lines below it (`scope=file` covers the whole file)",
            self.window
        )
    }
    /// Adds the human texts for a URL literal whose host no egress directive covers.
    fn url_literal(&self, f: Finding, host: &str, all: &[String]) -> Finding {
        f.say(
            format!("URL literal to {host} has no matching egress"),
            "this URL is not covered by any @openshell egress".into(),
            Some(format!(
                "if the program connects there, declare it:\n{}",
                self.egress_dirs(all)
            )),
            None,
        )
    }
    /// Adds the human texts for a write to a literal path outside every allowed root; the suggested `fs write` names
    /// the parent directory (or the path itself when it ends in `/`).
    fn fs_literal(&self, f: Finding, what: &str, path: &str) -> Finding {
        let dir = match path.strip_suffix('/') {
            Some(d) if !d.is_empty() => d,
            _ => match path.rsplit_once('/') {
                Some((d, _)) if !d.is_empty() => d,
                _ => path,
            },
        };
        f.say(
            format!("filesystem write to {path} is outside the sandbox"),
            what.to_string(),
            Some(format!(
                "allow writes to the directory:\n{}\nor, if this is not a real write:\n{}",
                self.dir(&format!("fs write {dir} reason=\"...\"")),
                self.ignore("fs")
            )),
            Some("the sandbox may write only under /tmp and the declared `fs write` roots".into()),
        )
    }
    /// Adds the human texts for a filesystem write found by the regex engine (path unknown).
    fn fs_generic(&self, f: Finding, what: &str) -> Finding {
        f.say(
            format!("{what} without an @openshell directive"),
            what.to_string(),
            Some(format!(
                "allow writes to the directory:\n{}\nor, if this is not a real write:\n{}",
                self.dir("fs write <absolute in-sandbox dir> reason=\"...\""),
                self.ignore("fs")
            )),
            Some("the sandbox may write only under /tmp and the declared `fs write` roots".into()),
        )
    }
    /// Adds the human texts for the per-file finding about `n` writes with non-literal paths.
    fn fs_dynamic(&self, f: Finding, n: usize, note: String, with_help: bool) -> Finding {
        let help = with_help.then(|| {
            format!(
                "declare where the app may write:\n{}\nor accept the whole file:\n{}",
                self.dir("fs write <dir> reason=\"...\""),
                self.dir("ignore kind=fs scope=file reason=\"...\"")
            )
        });
        f.say(
            format!("{n} filesystem write(s) with non-literal paths"),
            "first write whose path is not a literal".into(),
            help,
            Some(note),
        )
    }
    /// Adds the human texts for a read of a secret-like variable no provider declares.
    fn env(&self, f: Finding, name: &str) -> Finding {
        f.say(
            format!("secret-like variable {name} is read but no provider declares it"),
            format!("reads {name}"),
            Some(format!(
                "if an OpenShell provider supplies it, declare it:\n{}\nif it is not a credential:\n{}",
                self.dir(&format!("provider {name}")),
                self.ignore("env")
            )),
            None,
        )
    }
    /// Adds the human texts for a subprocess call.
    fn exec(&self, f: Finding, what: &str) -> Finding {
        f.say(
            "subprocess runs a program the policy does not describe".into(),
            what.to_string(),
            Some(format!(
                "if the program opens its own connections, add `bin=<path>` to its egress directive; otherwise:\n{}",
                self.ignore("exec")
            )),
            Some("OpenShell matches network rules on the spawned binary, not on this script".into()),
        )
    }
}

/// A directive error; a long `usage: ...` message becomes the help text under a short headline.
fn directive_finding(file: &str, line: usize, message: String) -> Finding {
    let mut f = Finding::new(file, line, Severity::Error, "directive", message);
    if let Some(usage) = f.message.strip_prefix("usage: ") {
        f.help = Some(format!("expected syntax: {usage}"));
        f.title = Some("malformed @openshell directive".into());
        f.label = Some("does not match the directive syntax".into());
    }
    f
}

/// Converts a character offset in `raw` to a [`Span`] starting at its byte column and running to the end of the line.
fn span_at(raw: &str, char_off: usize) -> Option<Span> {
    raw.char_indices()
        .nth(char_off)
        .map(|(col, _)| Span { col, end: None })
}

/// Substrings of `/<relative path>` that mark test, fixture, mock and type-declaration files, which call-site lint
/// always skips.
const DEFAULT_EXCLUDES: &[&str] = &[
    "/test/",
    "/tests/",
    "/__tests__/",
    ".test.",
    ".spec.",
    "_test.go",
    "/fixtures/",
    "/__mocks__/",
    ".d.ts",
    "/e2e/",
];

/// One call-site pattern of the regex engine.
struct Pat {
    cat: &'static str,
    /// Matched against the code mask of a line.
    code: Regex,
    /// Applied to the raw line from the code match start; must match for a hit.
    raw: Option<Regex>,
    /// Applied to the raw line from the code match start; a match suppresses the hit.
    not_raw: Option<Regex>,
    /// Short description of the call for messages.
    what: &'static str,
}

/// Builds a [`Pat`] with only a code regex.
///
/// # Panics
///
/// Panics if `code` is not a valid regex.
fn p(cat: &'static str, what: &'static str, code: &str) -> Pat {
    Pat {
        cat,
        code: Regex::new(code).unwrap(),
        raw: None,
        not_raw: None,
        what,
    }
}

/// Returns the regex-engine patterns for a language, compiled once.
fn patterns(lang: Language) -> &'static Vec<Pat> {
    static JS: OnceLock<Vec<Pat>> = OnceLock::new();
    static PY: OnceLock<Vec<Pat>> = OnceLock::new();
    static GO: OnceLock<Vec<Pat>> = OnceLock::new();
    static SH: OnceLock<Vec<Pat>> = OnceLock::new();
    static NONE: OnceLock<Vec<Pat>> = OnceLock::new();
    match lang {
        // generic `#` / `//` languages: directives are read, but there are no call-site heuristics
        Language::Hash | Language::Slash => NONE.get_or_init(Vec::new),
        Language::JavaScript => JS.get_or_init(|| {
            vec![
                p("net", "fetch()", r"(?:^|[^.\w])fetch\s*\(|globalThis\.fetch\s*\("),
                p("net", "axios", r"\baxios\s*[.(]"),
                p("net", "node http(s) request", r"\b(?:https?\.(?:request|get)|httpsRequest|httpRequest)\s*\("),
                p("net", "WebSocket client", r"new\s+WebSocket\s*\("),
                p("net", "EventSource", r"new\s+EventSource\s*\("),
                p("net", "raw socket", r"\b(?:net\.(?:connect|createConnection)|tls\.connect)\s*\("),
                p("fs", "filesystem write", r"\b(?:writeFile|writeFileSync|appendFile|appendFileSync|createWriteStream|mkdir|mkdirSync|mkdtemp|mkdtempSync|unlink|unlinkSync|rename|renameSync|copyFile|copyFileSync|rmSync|truncate|truncateSync|symlink|symlinkSync)\s*\(|\bfs\w*\.(?:rm|cp|cpSync)\s*\("),
                p("env", "environment read", r"\bprocess\.env\b"),
                p("exec", "subprocess", r"(?:^|[^.\w])(?:spawn|spawnSync|execFile|execFileSync|execSync|fork)\s*\(|\bchild_process\.\w+\s*\("),
            ]
        }),
        Language::Python => PY.get_or_init(|| {
            let mut open = p("fs", "open() for writing", r"\bopen\s*\(");
            open.raw = Some(Regex::new(r#"^open\s*\([^)]*,\s*(?:mode\s*=\s*)?['"][rbt]*[wax+][^'"]*['"]"#).unwrap());
            vec![
                p("net", "requests", r"\brequests\.(?:get|post|put|patch|delete|head|request|Session)\b"),
                p("net", "httpx", r"\bhttpx\.\w+"),
                p("net", "urllib", r"\burllib\.request\.|\burlopen\s*\("),
                p("net", "aiohttp", r"\baiohttp\.ClientSession\b"),
                p("net", "raw socket", r"\bsocket\.create_connection\s*\(|\bwebsockets\.connect\s*\("),
                open,
                p("fs", "filesystem write", r"\.write_text\s*\(|\.write_bytes\s*\(|\bshutil\.(?:copy\w*|move|rmtree)\s*\(|\bos\.(?:remove|rename|makedirs|mkdir|unlink|rmdir)\s*\("),
                p("env", "environment read", r"\bos\.(?:environ|getenv)\b"),
                p("exec", "subprocess", r"\bsubprocess\.\w+\s*\(|\bos\.(?:system|popen)\s*\("),
            ]
        }),
        Language::Go => GO.get_or_init(|| {
            vec![
                p("net", "net/http client", r"\bhttp\.(?:Get|Post|PostForm|Head|NewRequest|NewRequestWithContext|DefaultClient)\b"),
                p("net", "raw socket", r"\b(?:net\.(?:Dial|DialTimeout)|tls\.Dial|websocket\.Dial)\s*\("),
                p("fs", "filesystem write", r"\bos\.(?:WriteFile|Create|OpenFile|MkdirAll|Mkdir|MkdirTemp|CreateTemp|Remove|RemoveAll|Rename)\s*\(|\bioutil\.WriteFile\s*\("),
                p("env", "environment read", r"\bos\.Getenv\s*\("),
                p("exec", "subprocess", r"\bexec\.Command(?:Context)?\s*\("),
            ]
        }),
        Language::Shell => SH.get_or_init(|| {
            let mut redir = p("fs", "output redirection", r"(?:^|[^>&0-9<\-=])>>?\s*[^&\s>]");
            redir.not_raw = Some(Regex::new(r"^>>?\s*(?:/dev/(?:null|stderr|stdout|tty)|&)").unwrap());
            vec![
                p("net", "curl/wget", r"\b(?:curl|wget)\b"),
                p("net", "git remote operation", r"\bgit\s+(?:clone|fetch|pull|push|ls-remote)\b"),
                p("net", "package manager", r"\b(?:npm|pnpm|yarn)\s+(?:install|i|add|ci|publish|view)\b|\bpip3?\s+install\b|\bapt(?:-get)?\s+(?:install|update)\b"),
                p("net", "container registry", r"\bdocker\s+(?:pull|push)\b"),
                redir,
                p("fs", "filesystem write", r"(?:^|[;&|(]\s*|\s)(?:mkdir|rm|cp|mv|touch|tee|chmod|chown|ln)\s+"),
                p("env", "environment read", r"\$\{?[A-Z]"),
            ]
        }),
    }
}

/// Returns a regex whose first group captures literal upper-case environment variable names read on a raw line.
fn env_name_re(lang: Language) -> Regex {
    Regex::new(match lang {
        Language::JavaScript => r#"process\.env(?:\.|\[\s*["'])([A-Z][A-Z0-9_]*)"#,
        Language::Python => {
            r#"os\.(?:environ(?:\.get)?\s*[\(\[]|getenv\s*\()\s*["']([A-Z][A-Z0-9_]*)["']"#
        }
        Language::Go => r#"os\.Getenv\(\s*"([A-Z][A-Z0-9_]*)""#,
        Language::Shell => r"\$\{?([A-Z][A-Z0-9_]*)",
        Language::Hash | Language::Slash => r"\A\z\b", // never matches
    })
    .unwrap()
}

/// Returns whether an environment variable name looks like a credential.
///
/// A `_`-separated part must be `KEY`, `TOKEN`, `SECRET`, `PASSWORD`, `CREDENTIALS` or similar, and the last part must
/// not describe something else (`TOKEN_FILE`, `..._URI`, `..._LIMIT`, `..._TIMEOUT`, ...).
pub fn secret_like(name: &str) -> bool {
    let parts: Vec<&str> = name.split('_').collect();
    let last = *parts.last().unwrap_or(&"");
    if matches!(
        last,
        "FILE"
            | "PATH"
            | "DIR"
            | "URL"
            | "URI"
            | "ENV"
            | "HOST"
            | "HOSTS"
            | "PORT"
            | "ID"
            | "NAME"
            | "MS"
            | "SECONDS"
            | "LIMIT"
            | "WINDOW"
            | "TTL"
            | "TIMEOUT"
            | "ENABLED"
            | "DISABLED"
    ) {
        return false;
    }
    parts.iter().any(|t| {
        matches!(
            *t,
            "KEY"
                | "TOKEN"
                | "SECRET"
                | "PASSWORD"
                | "PASSWD"
                | "CREDENTIAL"
                | "CREDENTIALS"
                | "PAT"
                | "APIKEY"
        )
    })
}

/// Returns `host:port` for every `http(s)://` / `ws(s)://` URL in `raw`, with the scheme's default port when none is
/// given.
///
/// Hosts without a dot, `localhost` and `127.*` are skipped; adjacent duplicates are removed.
pub(crate) fn url_hosts(raw: &str) -> Vec<String> {
    static RE: OnceLock<Regex> = OnceLock::new();
    let re = RE.get_or_init(|| {
        Regex::new(r"(?:https?|wss?)://([A-Za-z0-9][A-Za-z0-9.\-]*[A-Za-z0-9])(?::(\d+))?").unwrap()
    });
    let mut v = Vec::new();
    for c in re.captures_iter(raw) {
        let whole = c.get(0).unwrap().as_str();
        let default = if whole.starts_with("https") || whole.starts_with("wss") {
            "443"
        } else {
            "80"
        };
        let host = &c[1];
        if host.contains('.') && !host.starts_with("127.") && host != "localhost" {
            v.push(format!(
                "{host}:{}",
                c.get(2).map_or(default, |m| m.as_str())
            ));
        }
    }
    v.dedup();
    v
}

/// Returns whether call-site lint skips this file ([`DEFAULT_EXCLUDES`] or `[lint].exclude`).
fn excluded(rel: &str, cfg: &Config) -> bool {
    let path = format!("/{rel}");
    DEFAULT_EXCLUDES.iter().any(|x| path.contains(x))
        || cfg
            .lint
            .exclude
            .iter()
            .any(|x| crate::config::path_matches(rel, x))
}

/// Lints a scan: directive parse and validation errors, then unannotated call sites in every non-excluded file.
///
/// A call site is covered by a directive of the matching category in the same file that is `scope=file` or sits at
/// most `[lint] window` lines above it. With `fs_dynamic = "summary"` the non-literal fs writes of all files are
/// reported as one repo-level info (only when some `fs write` root is declared). Findings are sorted by severity,
/// file and line.
pub fn lint(scan: &Scan, cfg: &Config) -> Vec<Finding> {
    let mut out = Vec::new();
    for e in &scan.errors {
        out.push(directive_finding(&e.file, e.line, e.message.clone()));
    }
    for d in &scan.directives {
        for m in validate::check_directive(d) {
            out.push(directive_finding(&d.file, d.line, m));
        }
        if let Kind::Egress { host, .. } = &d.kind {
            for m in [
                validate::host_warning(host),
                validate::nat64_warning(host),
                validate::wildcard_private_ip_warning(host),
            ]
            .into_iter()
            .flatten()
            {
                out.push(Finding::new(
                    d.file.clone(),
                    d.line,
                    Severity::Warning,
                    "directive",
                    m,
                ));
            }
        }
    }
    let provider_envs: BTreeSet<&str> = scan
        .directives
        .iter()
        .filter_map(|d| {
            if let Kind::Provider { env } = &d.kind {
                Some(env.as_str())
            } else {
                None
            }
        })
        .chain(cfg.providers.expect.iter().map(String::as_str))
        .collect();
    let fs_roots: Vec<String> = scan
        .directives
        .iter()
        .filter_map(|d| match &d.kind {
            Kind::Fs { write: true, path } => Some(path.clone()),
            _ => None,
        })
        .collect();
    let egress: Vec<(String, Vec<u16>)> = scan
        .directives
        .iter()
        .filter_map(|d| match &d.kind {
            Kind::Egress { host, ports } => Some((host.clone(), ports.clone())),
            _ => None,
        })
        .collect();
    let mut dyn_fs: Vec<(String, Vec<usize>)> = Vec::new();
    for src in &scan.sources {
        if excluded(&src.rel, cfg) {
            continue;
        }
        let here: Vec<&Directive> = scan
            .directives
            .iter()
            .filter(|d| d.file == src.rel)
            .collect();
        let h = Hints::new(src.lang, cfg);
        let covered = |line: usize, cat: &str| -> bool {
            here.iter().any(|d| {
                d.covers().contains(&cat)
                    && (d.file_scoped() || (d.line <= line && line - d.line <= cfg.lint.window))
            })
        };
        if cfg.lint.engine != "regex" {
            if let Some(sites) = ast::sites(src.lang, &src.rel, &src.lexed.raw.join("\n")) {
                lint_sites(
                    src,
                    sites,
                    cfg,
                    &Ctx {
                        provider_envs: &provider_envs,
                        fs_roots: &fs_roots,
                        egress: &egress,
                        ignore_hosts: &cfg.lint.ignore_hosts,
                    },
                    &covered,
                    &h,
                    &mut out,
                    &mut dyn_fs,
                );
                continue;
            }
        }
        let env_re = env_name_re(src.lang);
        for (i, code) in src.lexed.code.iter().enumerate() {
            let line = i + 1;
            let raw = src.lexed.raw.get(i).map(String::as_str).unwrap_or("");
            let mut seen: BTreeSet<&str> = BTreeSet::new();
            for pat in patterns(src.lang) {
                if !cfg.lint.categories.is_empty()
                    && !cfg.lint.categories.iter().any(|c| c == pat.cat)
                {
                    continue;
                }
                if pat.cat != "env" && seen.contains(pat.cat) {
                    continue;
                }
                let Some(m) = pat.code.find(code) else {
                    continue;
                };
                let raw_full: String = {
                    let off = code[..m.start()].chars().count();
                    raw.chars().skip(off).collect()
                };
                let raw_from = raw_full.trim_start_matches(|c: char| {
                    !(c.is_alphanumeric() || c == '>' || c == '$' || c == '_')
                });
                if let Some(r) = &pat.raw {
                    if !r.is_match(raw_from) {
                        continue;
                    }
                }
                if let Some(r) = &pat.not_raw {
                    // For redirections the regex consumed the char before `>`; re-anchor at `>`.
                    let at = raw_from
                        .find('>')
                        .map(|k| &raw_from[k..])
                        .unwrap_or(raw_from);
                    if r.is_match(at) {
                        continue;
                    }
                }
                match pat.cat {
                    "env" => {
                        let names: Vec<String> = env_re
                            .captures_iter(&raw_full)
                            .map(|c| c[1].to_string())
                            .filter(|n| secret_like(n))
                            .collect();
                        for n in names {
                            if provider_envs.contains(n.as_str()) || covered(line, "env") {
                                continue;
                            }
                            out.push(h.env(
                                Finding::new(src.rel.clone(), line, Severity::Warning, "env", format!("reads secret-like variable {n} with no `@openshell provider {n}`; if a provider supplies it, declare it; otherwise `@openshell ignore kind=env reason=\"...\"`"))
                                    .at(span_at(raw, code[..m.start()].chars().count())),
                                &n,
                            ));
                        }
                    }
                    "exec" => {
                        if !covered(line, "exec") {
                            out.push(h.exec(
                                Finding::new(src.rel.clone(), line, Severity::Info, "exec", format!("{}: the spawned program is the binary that opens its own connections; if it talks to the network add `bin=` on its egress, else `@openshell ignore kind=exec reason=\"...\"`", pat.what))
                                    .at(span_at(raw, code[..m.start()].chars().count())),
                                pat.what,
                            ));
                        }
                    }
                    cat => {
                        if covered(line, cat) {
                            continue;
                        }
                        let hint = if cat == "net" {
                            let hosts = url_hosts(raw);
                            if hosts.is_empty() {
                                " (no literal URL on this line: declare the host with @openshell egress, or @openshell ignore kind=net)".to_string()
                            } else {
                                format!(" (suggest: {})", egress_suggestion(&hosts))
                            }
                        } else {
                            " (add `@openshell fs write <absolute in-sandbox path> reason=\"...\"`, or `@openshell ignore kind=fs`)".to_string()
                        };
                        let f = Finding::new(
                            src.rel.clone(),
                            line,
                            Severity::Warning,
                            if cat == "net" { "net" } else { "fs" },
                            format!("{} without an @openshell directive{hint}", pat.what),
                        )
                        .at(span_at(raw, code[..m.start()].chars().count()));
                        out.push(if cat == "net" {
                            h.net_call(f, pat.what, &url_hosts(raw))
                        } else {
                            h.fs_generic(f, pat.what)
                        });
                    }
                }
                seen.insert(pat.cat);
            }
        }
    }
    if cfg.lint.categories.is_empty() || cfg.lint.categories.iter().any(|c| c == "net") {
        out.extend(websocket_on_rest(scan, cfg));
    }
    if cfg.lint.fs_dynamic == "summary" && !dyn_fs.is_empty() && !fs_roots.is_empty() {
        let total: usize = dyn_fs.iter().map(|d| d.1.len()).sum();
        dyn_fs.sort_by(|a, b| b.1.len().cmp(&a.1.len()).then(a.0.cmp(&b.0)));
        let top: Vec<String> = dyn_fs
            .iter()
            .take(5)
            .map(|(f, l)| format!("{f} ({})", l.len()))
            .collect();
        let mut f = Finding::new(
            ".",
            0,
            Severity::Info,
            "fs",
            format!(
                "{total} filesystem write(s) in {} file(s) use non-literal paths and cannot be checked statically; they must land under the declared fs write roots ({}) or /tmp. Most: {}. Set [lint] fs_dynamic = \"info\" for one line per file.",
                dyn_fs.len(),
                fs_roots.join(", "),
                top.join(", ")
            ),
        );
        f.title = Some(format!(
            "{total} filesystem write(s) in {} file(s) use non-literal paths and cannot be checked statically",
            dyn_fs.len()
        ));
        f.note = Some(format!(
            "they must land under the declared fs write roots ({}) or /tmp\nmost: {}\nset [lint] fs_dynamic = \"info\" in openshell-annotate.toml for one line per file",
            fs_roots.join(", "),
            top.join(", ")
        ));
        out.push(f);
    }
    out.sort_by(|a, b| (a.severity, &a.file, a.line).cmp(&(b.severity, &b.file, b.line)));
    out
}

/// L7 protocol an `egress` directive emits: its `protocol=`, else `rest` when `access=` or `allow=` turns on
/// inspection, else `None` (L4 passthrough).
fn egress_protocol(d: &Directive) -> Option<String> {
    if let Some(p) = d.attr("protocol") {
        return Some(p.to_ascii_lowercase());
    }
    (d.attr("access").is_some() || d.attrs.multi.contains_key("allow")).then(|| "rest".to_string())
}

/// Warns about `ws://` / `wss://` URL literals whose host and port are declared only by inspected `rest` egress
/// directives. Since OpenShell v0.1.8 (ai-openshell/openshell#5336) a REST endpoint answers WebSocket upgrade requests
/// with 403, so these clients need `protocol=websocket`. Comment-only lines and excluded files are skipped.
fn websocket_on_rest(scan: &Scan, cfg: &Config) -> Vec<Finding> {
    static RE: OnceLock<Regex> = OnceLock::new();
    let re = RE.get_or_init(|| {
        Regex::new(r"\b(wss?)://([A-Za-z0-9][A-Za-z0-9.\-]*[A-Za-z0-9])(?::(\d+))?").unwrap()
    });
    let egress: Vec<(&Directive, &str, &[u16], Option<String>)> = scan
        .directives
        .iter()
        .filter_map(|d| match &d.kind {
            Kind::Egress { host, ports } => {
                Some((d, host.as_str(), ports.as_slice(), egress_protocol(d)))
            }
            _ => None,
        })
        .collect();
    let mut out = Vec::new();
    for src in &scan.sources {
        if excluded(&src.rel, cfg) {
            continue;
        }
        let ignored = |line: usize| {
            scan.directives.iter().any(|d| {
                d.file == src.rel
                    && matches!(d.kind, Kind::Ignore)
                    && d.covers().contains(&"net")
                    && (d.file_scoped() || (d.line <= line && line - d.line <= cfg.lint.window))
            })
        };
        for (i, raw) in src.lexed.raw.iter().enumerate() {
            if src.lexed.code.get(i).is_some_and(|c| c.trim().is_empty()) || ignored(i + 1) {
                continue;
            }
            for c in re.captures_iter(raw) {
                let host = c[2].to_ascii_lowercase();
                let port: u16 = c
                    .get(3)
                    .and_then(|m| m.as_str().parse().ok())
                    .unwrap_or(if &c[1] == "wss" { 443 } else { 80 });
                let matching: Vec<_> = egress
                    .iter()
                    .filter(|(_, h, ports, _)| {
                        crate::diff_logs::host_matches(h, &host) && ports.contains(&port)
                    })
                    .collect();
                let Some((d, ..)) = matching.iter().find(|e| e.3.as_deref() == Some("rest")) else {
                    continue;
                };
                if matching.iter().any(|e| e.3.as_deref() != Some("rest")) {
                    continue;
                }
                out.push(
                    Finding::new(
                        src.rel.clone(),
                        i + 1,
                        Severity::Warning,
                        "net",
                        format!(
                            "WebSocket URL {}://{host}:{port} is declared as `protocol=rest` ({}:{}); OpenShell v0.1.8+ answers WebSocket upgrades on REST endpoints with 403: use `protocol=websocket` (with `access=` or `allow=`)",
                            &c[1], d.file, d.line
                        ),
                    )
                    .at(Some(Span {
                        col: c.get(0).unwrap().start(),
                        end: Some(c.get(0).unwrap().end()),
                    })),
                );
            }
        }
    }
    out
}

/// Project-wide declarations the AST lint checks call sites against.
struct Ctx<'a> {
    /// Credentials declared by `provider` directives or `[providers].expect`.
    provider_envs: &'a BTreeSet<&'a str>,
    /// Paths of all `fs write` directives.
    fs_roots: &'a [String],
    /// Host and ports of all `egress` directives, from any file.
    egress: &'a [(String, Vec<u16>)],
    ignore_hosts: &'a [String],
}

/// Returns whether `host:port` is in `[lint].ignore_hosts` or matched (wildcards included) by an egress directive
/// with that port; an unparsable port counts as 443.
fn host_known(ctx: &Ctx, hp: &str) -> bool {
    let Some((h, p)) = hp.rsplit_once(':') else {
        return false;
    };
    if ctx
        .ignore_hosts
        .iter()
        .any(|i| crate::diff_logs::host_matches(i, h))
    {
        return true;
    }
    let p: u16 = p.parse().unwrap_or(443);
    ctx.egress
        .iter()
        .any(|(eh, ports)| crate::diff_logs::host_matches(eh, h) && ports.contains(&p))
}

/// Returns whether a host is an example, test or local name, or a well-known XML/JSON schema namespace, which URL
/// literals mention without connecting to.
fn placeholder_host(hp: &str) -> bool {
    let h = hp.rsplit_once(':').map_or(hp, |x| x.0);
    h.contains("example.")
        || h.ends_with(".test")
        || h.ends_with(".local")
        || h.ends_with(".internal")
        || matches!(
            h,
            "www.w3.org" | "w3.org" | "json-schema.org" | "schemas.xmlsoap.org" | "xmlns.com"
        )
}

/// AST-site lint for one source file.
///
/// A network call whose literal URLs are all declared is fine. URL literals (info) are only reported when no network
/// call is on the same line and once per line, and placeholder hosts are skipped for them. Writes to
/// a literal path outside the allowed roots are warnings; writes with non-literal paths are collected and reported per
/// `[lint] fs_dynamic` (always as a warning when no `fs write` root exists), or pushed to `dyn_fs` for the summary.
#[allow(clippy::too_many_arguments)]
fn lint_sites(
    src: &Source,
    mut sites: Vec<Site>,
    cfg: &Config,
    ctx: &Ctx,
    covered: &dyn Fn(usize, &str) -> bool,
    h: &Hints,
    out: &mut Vec<Finding>,
    dyn_fs: &mut Vec<(String, Vec<usize>)>,
) {
    sites.sort_by_key(|s| s.line);
    let want =
        |c: &str| cfg.lint.categories.is_empty() || cfg.lint.categories.iter().any(|x| x == c);
    let mut net_lines: BTreeSet<usize> = BTreeSet::new();
    let mut seen_env: BTreeSet<(usize, String)> = BTreeSet::new();
    let mut file_dyn: Vec<usize> = Vec::new();
    let mut first_dyn_span: Option<Span> = None;
    let mk = |s: &Site, severity: Severity, category: &'static str, message: String| {
        Finding::new(src.rel.clone(), s.line, severity, category, message).at(Some(Span {
            col: s.col,
            end: s.end_col,
        }))
    };
    // calls first so that a URL literal on the same line as a flagged call is not reported twice
    sites.sort_by_key(|s| (s.line, !s.call));
    for s in &sites {
        if !want(s.cat) {
            continue;
        }
        match s.cat {
            "env" => {
                let Some(n) = &s.env else { continue };
                if !secret_like(n)
                    || ctx.provider_envs.contains(n.as_str())
                    || covered(s.line, "env")
                    || !seen_env.insert((s.line, n.clone()))
                {
                    continue;
                }
                out.push(h.env(mk(s, Severity::Warning, "env", format!("reads secret-like variable {n} with no `@openshell provider {n}`; if a provider supplies it, declare it; otherwise `@openshell ignore kind=env reason=\"...\"`")), n));
            }
            "exec" if !covered(s.line, "exec") => {
                out.push(h.exec(mk(s, Severity::Info, "exec", format!("{}: the spawned program is the binary that opens its own connections; if it talks to the network add `bin=` on its egress, else `@openshell ignore kind=exec reason=\"...\"`", s.what)), &s.what));
            }
            "net" => {
                if covered(s.line, "net") {
                    continue;
                }
                let unknown: Vec<&String> = s
                    .urls
                    .iter()
                    .filter(|u| !host_known(ctx, u) && (s.call || !placeholder_host(u)))
                    .collect();
                let hosts: Vec<String> = unknown.iter().map(|x| (*x).clone()).collect();
                if s.call {
                    if !s.urls.is_empty() && unknown.is_empty() {
                        net_lines.insert(s.line);
                        continue;
                    }
                    let hint = if unknown.is_empty() {
                        " (no literal URL in the arguments: declare the host with @openshell egress, or @openshell ignore kind=net)".to_string()
                    } else {
                        format!(" (suggest: {})", egress_suggestion(&unknown))
                    };
                    net_lines.insert(s.line);
                    out.push(h.net_call(
                        mk(
                            s,
                            Severity::Warning,
                            "net",
                            format!("{} without an @openshell directive{hint}", s.what),
                        ),
                        &s.what,
                        &hosts,
                    ));
                } else if !unknown.is_empty() && !net_lines.contains(&s.line) {
                    net_lines.insert(s.line);
                    out.push(h.url_literal(
                        mk(
                            s,
                            Severity::Info,
                            "net",
                            format!(
                                "URL literal to {} has no matching @openshell egress (suggest: {})",
                                unknown[0],
                                egress_suggestion(&unknown)
                            ),
                        ),
                        unknown[0],
                        &hosts,
                    ));
                }
            }
            "fs" => {
                let p = s.path.clone().unwrap_or(Pth::Dynamic);
                if ast::is_covered_path(&p, ctx.fs_roots) || covered(s.line, "fs") {
                    continue;
                }
                match p {
                    Pth::Literal(l) => out.push(h.fs_literal(mk(s, Severity::Warning, "fs", format!("{} to {l}, which is outside the sandbox baseline (/tmp) and every declared fs write root (add `@openshell fs write <dir> reason=\"...\"` or `@openshell ignore kind=fs`)", s.what)), &s.what, &l)),
                    _ => {
                        if file_dyn.is_empty() {
                            first_dyn_span = Some(Span {
                                col: s.col,
                                end: s.end_col,
                            });
                        }
                        file_dyn.push(s.line);
                    }
                }
            }
            _ => {}
        }
    }
    if !file_dyn.is_empty() && cfg.lint.fs_dynamic != "off" {
        let first = file_dyn[0];
        let n = file_dyn.len();
        let no_roots = ctx.fs_roots.is_empty();
        let new = |sev, msg: String| {
            Finding::new(src.rel.clone(), first, sev, "fs", msg).at(first_dyn_span)
        };
        if no_roots || cfg.lint.fs_dynamic == "warn" {
            let msg = format!("{n} filesystem write(s) with non-literal paths (first here) and {}: declare where the app may write (`@openshell fs write <dir> reason=\"...\"`) or `@openshell ignore kind=fs scope=file`", if no_roots { "no `@openshell fs write` root declared anywhere" } else { "fs_dynamic = warn" });
            let note = if no_roots {
                "no `@openshell fs write` root is declared anywhere in the project".to_string()
            } else {
                "`fs_dynamic = \"warn\"` is set in openshell-annotate.toml".to_string()
            };
            out.push(h.fs_dynamic(new(Severity::Warning, msg), n, note, true));
        } else if cfg.lint.fs_dynamic == "info" {
            let msg = format!("{n} filesystem write(s) with non-literal paths (first here); they must land under a declared fs write root or /tmp");
            out.push(h.fs_dynamic(
                new(Severity::Info, msg),
                n,
                "they must land under a declared fs write root or /tmp".into(),
                false,
            ));
        } else {
            dyn_fs.push((src.rel.clone(), file_dyn));
        }
    }
}

#[cfg(test)]
mod secret_name_tests {
    use super::secret_like;

    #[test]
    fn secret_names() {
        for n in [
            "OPENAI_API_KEY",
            "GITHUB_TOKEN",
            "BETTER_AUTH_SECRET",
            "DB_PASSWORD",
        ] {
            assert!(secret_like(n), "{n}");
        }
        for n in [
            "PAPERCLIP_MCP_GATEWAY_TOKEN_REQUEST_LIMIT",
            "PAPERCLIP_TOKEN_BROKER_ALLOWED_HOSTS",
            "TOKEN_FILE",
            "AWS_CONTAINER_CREDENTIALS_FULL_URI",
            "PATH",
        ] {
            assert!(!secret_like(n), "{n}");
        }
    }
}
