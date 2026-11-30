use anyhow::{anyhow, Result};
use app_ai::m0::{run, M0Args};
use std::path::PathBuf;

#[tokio::main]
async fn main() -> Result<()> {
    let _ = tracing_subscriber::fmt()
        .with_env_filter(
            tracing_subscriber::EnvFilter::try_from_default_env()
                .unwrap_or_else(|_| tracing_subscriber::EnvFilter::new("info")),
        )
        .with_target(false)
        .try_init();

    let mut args = M0Args::default();
    let mut scenarios = Vec::new();
    let mut scenario_filter = false;

    let mut it = std::env::args().skip(1);
    while let Some(arg) = it.next() {
        match arg.as_str() {
            "--bin" => args.bin = Some(PathBuf::from(next(&mut it, "--bin")?)),
            "--home" => args.home = Some(PathBuf::from(next(&mut it, "--home")?)),
            "--model" => args.model = next(&mut it, "--model")?,
            "--scenario" => {
                scenario_filter = true;
                let value = next(&mut it, "--scenario")?;
                if value != "all" {
                    scenarios.push(value);
                }
            }
            "--verbose" | "-v" => args.verbose = true,
            "--help" | "-h" => {
                print_help();
                return Ok(());
            }
            other => return Err(anyhow!("unknown argument: {other}")),
        }
    }
    if scenario_filter && !scenarios.is_empty() {
        args.scenarios = scenarios;
    }
    if args.verbose {
        std::env::set_var("M0_VERBOSE", "1");
    }

    run(args).await
}

fn next(it: &mut impl Iterator<Item = String>, flag: &str) -> Result<String> {
    it.next().ok_or_else(|| anyhow!("{flag} requires a value"))
}

fn print_help() {
    println!(
        "m0-spike [--bin PATH] [--home DIR] [--model PROVIDER/MODEL] [--scenario NAME]... [--verbose]\n\
         \n\
         Scenarios: chat, permission, permission_modes, skill, terminal, load, session, mode, cancel, model, all\n\
         Default: all\n\
         \n\
         Env: OPENCODE_BIN, M0_VERBOSE=1"
    );
}
