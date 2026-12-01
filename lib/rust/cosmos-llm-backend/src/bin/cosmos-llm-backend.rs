//! `cosmos-llm-backend verify <backend> [grants...]`: runs the tool-policy
//! canary (`-1034`) against an installed CLI and prints the check as JSON.
//!
//! Grants: `--web-search`, `--web-fetch`, `--read`, `--edit`, `--shell`
//! (any command), `--shell-pattern '<glob>'` (repeatable), or
//! `--policy <file.json>`. `--model <m>` picks the model and
//! `--timeout <secs>` the limit. Exits 0 only when the policy held.
//!
//! The canary is a live turn and spends tokens.

use std::process::ExitCode;
use std::time::Duration;

use cosmos_llm_backend::verify::VerifyOptions;
use cosmos_llm_backend::{DetectOptions, Detector, Registry, ToolGrant, ToolPolicy};

const USAGE: &str = "usage: cosmos-llm-backend verify <backend> [--web-search] [--web-fetch] \
[--read] [--edit] [--shell] [--shell-pattern GLOB]... [--policy FILE] [--model M] [--timeout SECS]";

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    match parse(&args) {
        Ok((id, policy, options)) => {
            let runtime = tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .build()
                .expect("tokio runtime");
            runtime.block_on(verify(&id, &policy, &options))
        }
        Err(message) => {
            eprintln!("{message}\n{USAGE}");
            ExitCode::from(2)
        }
    }
}

fn parse(args: &[String]) -> Result<(String, ToolPolicy, VerifyOptions), String> {
    let mut it = args.iter();
    if it.next().map(String::as_str) != Some("verify") {
        return Err("the only command is `verify`".to_owned());
    }
    let id = it.next().ok_or("no backend given")?.clone();
    let mut policy = ToolPolicy::new();
    let mut options = VerifyOptions::default();
    while let Some(a) = it.next() {
        let mut value = || it.next().cloned().ok_or(format!("{a} needs a value"));
        match a.as_str() {
            "--web-search" => policy = policy.grant(ToolGrant::WebSearch),
            "--web-fetch" => policy = policy.grant(ToolGrant::WebFetch),
            "--read" => policy = policy.grant(ToolGrant::Read),
            "--edit" => policy = policy.grant(ToolGrant::Edit),
            "--shell" => policy = policy.grant(ToolGrant::any_shell()),
            "--shell-pattern" => policy = policy.grant(ToolGrant::shell(value()?)),
            "--policy" => {
                let path = value()?;
                let text = std::fs::read_to_string(&path).map_err(|e| format!("{path}: {e}"))?;
                policy = serde_json::from_str(&text).map_err(|e| format!("{path}: {e}"))?;
            }
            "--model" => options = options.model(value()?),
            "--timeout" => {
                let secs: u64 = value()?.parse().map_err(|e| format!("--timeout: {e}"))?;
                options = options.timeout(Duration::from_secs(secs));
            }
            other => return Err(format!("unknown argument {other:?}")),
        }
    }
    Ok((id, policy, options))
}

async fn verify(id: &str, policy: &ToolPolicy, options: &VerifyOptions) -> ExitCode {
    let registry = Registry::builtin();
    let Some(spec) = registry.get(id) else {
        eprintln!("no built-in backend {id:?}");
        return ExitCode::from(2);
    };
    let detector = Detector::new(DetectOptions::default());
    let detected = detector.detect_one(spec).await;
    if !detected.available {
        eprintln!("{id} is not installed: {:?}", detected.diagnostics);
        return ExitCode::from(2);
    }
    let check = detector
        .verify_policy(spec, &detected, policy, options)
        .await;
    println!(
        "{}",
        serde_json::to_string_pretty(&check).unwrap_or_default()
    );
    if check.passed() {
        ExitCode::SUCCESS
    } else {
        ExitCode::FAILURE
    }
}
