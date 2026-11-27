//! Whether a parsed command only reads, for progress tracking.
//!
//! The loop guard needs to know whether a successful `bash` call changed
//! anything: `cat` after a failure is not progress, an edit is. This answers
//! that from the [`ShellCommandIr`], conservatively. It is not a safety
//! check and grants no permission: the approval policy classifies commands
//! on its own.

use super::ir::{Redirect, RedirectOp, ShellCommandIr, SimpleCommand, Word};
use super::parse::parse_shell;
use cosmos_llm_tool::ToolEffect;

/// Programs that only read and cannot run other code, with any argument.
const READERS: &[&str] = &[
    "basename", "cat", "cmp", "cut", "date", "df", "diff", "dirname", "du", "echo", "egrep",
    "false", "fgrep", "file", "grep", "head", "ls", "nl", "printenv", "printf", "pwd", "readlink",
    "realpath", "stat", "tail", "tr", "tree", "true", "type", "uname", "wc", "which", "whoami",
];

/// `find` primaries that run commands, delete or write files.
const FIND_UNSAFE: &[&str] = &[
    "-exec", "-execdir", "-ok", "-okdir", "-delete", "-fprint", "-fprint0", "-fprintf", "-fls",
];

/// The [`ToolEffect`] of running `command`: read-only when
/// [`is_read_only`] holds for its parse, unknown otherwise (including when it
/// does not parse).
///
/// # Examples
///
/// ```rust
/// use cosmos_llm_coding_tools::shell::command_effect;
/// use cosmos_llm_tool::ToolEffect;
///
/// assert_eq!(command_effect("cat src/lib.rs | grep fn"), ToolEffect::ReadOnly);
/// assert_eq!(command_effect("cargo test"), ToolEffect::Unknown);
/// ```
pub fn command_effect(command: &str) -> ToolEffect {
    match parse_shell(command) {
        Ok(ir) if is_read_only(&ir) => ToolEffect::ReadOnly,
        _ => ToolEffect::Unknown,
    }
}

/// `true` if every command in `ir` only reads.
///
/// - Each simple command's program (after leading assignments and an `env`
///   prefix) must be a known reader: `cat`, `ls`, `grep`, `rg` without
///   `--pre`, `find` without `-exec`/`-delete`/`-fprint*`, `git
///   status|diff|log|show`, and the like.
/// - Pipelines, chains and sequences qualify only if every part does.
/// - A redirect that writes anywhere but `/dev/null` (or duplicates a
///   descriptor, like `2>&1`) disqualifies.
/// - Any [`Opaque`](ShellCommandIr::Opaque) node or command substitution
///   disqualifies.
///
/// # Examples
///
/// ```rust
/// use cosmos_llm_coding_tools::shell::{is_read_only, parse_shell};
///
/// let ro = |s| is_read_only(&parse_shell(s).unwrap());
/// assert!(ro("env LANG=C git status && ls -la 2>/dev/null"));
/// assert!(!ro("cat a > b"));
/// assert!(!ro("find . -name '*.tmp' -delete"));
/// ```
pub fn is_read_only(ir: &ShellCommandIr) -> bool {
    if ir.has_opaque() || ir.has_substitution() {
        return false;
    }
    node_read_only(ir)
}

fn node_read_only(ir: &ShellCommandIr) -> bool {
    match ir {
        ShellCommandIr::Simple(c) => simple_read_only(c),
        ShellCommandIr::Pipeline { commands, .. } => commands.iter().all(node_read_only),
        ShellCommandIr::Chain { first, rest } => {
            node_read_only(first) && rest.iter().all(|l| node_read_only(&l.command))
        }
        ShellCommandIr::Sequence { items } => items.iter().all(node_read_only),
        ShellCommandIr::Background { command } => node_read_only(command),
        ShellCommandIr::Subshell { command, redirects }
        | ShellCommandIr::Group { command, redirects } => {
            redirects_ok(redirects) && node_read_only(command)
        }
        _ => false,
    }
}

fn redirects_ok(redirects: &[Redirect]) -> bool {
    redirects.iter().all(|r| {
        if !r.op.writes() {
            return true;
        }
        let target = r.target.as_literal();
        match r.op {
            // `2>&1`, `>&-`: moves descriptors, writes no file.
            RedirectOp::DupOut => {
                target.is_some_and(|t| t == "-" || t.chars().all(|c| c.is_ascii_digit()))
            }
            _ => target == Some("/dev/null"),
        }
    })
}

fn simple_read_only(c: &SimpleCommand) -> bool {
    if !redirects_ok(&c.redirects) {
        return false;
    }
    let argv: Vec<Option<&str>> = c.argv.iter().map(Word::as_literal).collect();
    let mut i = 0;
    // `env [-i] [-u NAME] [NAME=value]... cmd`.
    if argv.first() == Some(&Some("env")) {
        i = 1;
        while let Some(&w) = argv.get(i) {
            let Some(w) = w else { return false };
            if w == "-u" || w == "--unset" {
                i += 2;
            } else if w.starts_with('-') || w.contains('=') {
                i += 1;
            } else {
                break;
            }
        }
    }
    // A bare assignment changes nothing that outlives the call (each call is
    // a fresh shell); a bare `env` prints the environment.
    let Some(&program) = argv.get(i) else {
        return true;
    };
    let Some(program) = program else {
        return false;
    };
    reader(base(program), &argv[i + 1..])
}

fn reader(program: &str, args: &[Option<&str>]) -> bool {
    // An argument that expands (a glob, `$VAR`) is fine for these.
    if READERS.contains(&program) {
        return true;
    }
    // The rest are safe only for some flags, so every argument must be known.
    let Some(args) = args.iter().copied().collect::<Option<Vec<&str>>>() else {
        return false;
    };
    match program {
        "rg" => !args
            .iter()
            .any(|a| *a == "--pre" || a.starts_with("--pre=") || a.starts_with("--hostname-bin")),
        "find" => !args.iter().any(|a| FIND_UNSAFE.contains(a)),
        "sort" => !args.iter().any(|a| {
            a.starts_with("--output")
                || (a.starts_with('-') && !a.starts_with("--") && a.contains('o'))
        }),
        "git" => git_read_only(&args),
        _ => false,
    }
}

fn git_read_only(args: &[&str]) -> bool {
    let Some((sub, rest)) = args.split_first() else {
        return false;
    };
    let flags_ok = !rest.iter().any(|a| {
        a.starts_with("--output")
            || *a == "--ext-diff"
            || *a == "--textconv"
            || *a == "-c"
            || a.starts_with("--exec-path")
            || a.starts_with("--open-files-in-pager")
    });
    match *sub {
        "status" | "diff" | "log" | "show" => flags_ok,
        _ => false,
    }
}

fn base(program: &str) -> &str {
    program.rsplit('/').next().unwrap_or(program)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn ro(s: &str) -> bool {
        is_read_only(&parse_shell(s).unwrap_or_else(|e| panic!("{s}: {e}")))
    }

    #[test]
    fn readers_are_read_only() {
        for s in [
            "cat src/lib.rs",
            "ls -la",
            "/bin/cat a",
            "grep -rn foo src | head -20",
            "rg foo",
            "find . -name '*.rs'",
            "git status",
            "git diff HEAD~1",
            "git log --oneline -5",
            "git show HEAD",
            "wc -l *.rs",
            "env git status",
            "env -i LANG=C ls",
            "RUST_LOG=debug cat x",
            "cat a 2>&1 | tail",
            "ls 2>/dev/null",
            "(ls src && cat x)",
            "cat a; cat b",
            "sort x",
            "",
        ] {
            assert!(ro(s), "{s}");
        }
    }

    #[test]
    fn writers_and_unknowns_are_not() {
        for s in [
            "cargo test",
            "rm -rf target",
            "cat a > b",
            "cat a >> b",
            "ls &> out",
            "echo hi | tee out",
            "cat a && rm b",
            "find . -delete",
            "find . -exec rm {} ;",
            "find . -fprint out",
            "rg --pre ./x foo",
            "git commit -m x",
            "git checkout main",
            "git diff --output=x",
            "git -c core.pager=x log",
            "ls $(rm x)",
            "cat <(rm x)",
            "if true; then ls; fi",
            "sort -o out in",
            "env rm x",
            "$CMD",
            "cd src",
            "{ ls; } > out",
        ] {
            assert!(!ro(s), "{s}");
        }
    }

    #[test]
    fn command_effect_maps_to_tool_effect() {
        assert_eq!(command_effect("git status"), ToolEffect::ReadOnly);
        assert_eq!(command_effect("make"), ToolEffect::Unknown);
        assert_eq!(command_effect("cat 'unterminated"), ToolEffect::Unknown);
    }
}
