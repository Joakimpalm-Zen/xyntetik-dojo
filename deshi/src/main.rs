use anyhow::{Result, anyhow};
use clap::Parser;
use xyntetik_deshi::agent::Agent;
use xyntetik_deshi::config::{Cli, InputFormat, OutputMode};
use xyntetik_deshi::doctor::{format_doctor_report, run_doctor_cli};
use xyntetik_deshi::eval::run_eval_suite;
use xyntetik_deshi::headless::load_json_schema;
use xyntetik_deshi::review::parse_review_args;
use xyntetik_deshi::ui::Theme;

#[tokio::main]
async fn main() -> Result<()> {
    let mut cli = Cli::parse();

    if let Some(source) = cli.export.first() {
        let cwd = cli.cwd.unwrap_or(std::env::current_dir()?);
        let source = cwd.join(source);
        let output = cli.export.get(1).map(|p| cwd.join(p)).unwrap_or_else(|| source.with_extension("html"));
        xyntetik_deshi::export::export_file(&source, &output)?;
        println!("{}", output.display());
        return Ok(());
    }

    if let Some(search) = &cli.list_models {
        let client = xyntetik_deshi::runner::RunnerClient::new(cli.base_url, cli.api_key);
        for id in client.list_models(search).await? {
            println!("{id}");
        }
        return Ok(());
    }

    if let Some(suite_path) = &cli.eval_suite {
        let report = run_eval_suite(&cli, suite_path, cli.eval_out.as_deref()).await?;
        if report.passed_tasks < report.total_tasks {
            std::process::exit(1);
        }
        return Ok(());
    }

    // Read only: the named session's own file. Nothing else is loaded, asked or written.
    if !cli.print_mode && cli.prompt.len() == 1 && cli.prompt[0] == "changes" {
        let cwd = match &cli.cwd {
            Some(p) => p.canonicalize().unwrap_or_else(|_| p.clone()),
            None => std::env::current_dir()?,
        };
        let ask = xyntetik_deshi::changes::Ask {
            cwd: &cwd,
            session_dir: cli.session_dir.as_deref(),
            session_id: cli.session_id.as_deref(),
            diff: cli.diff,
        };
        let (text, to_stderr, code) = xyntetik_deshi::changes::run(&ask, cli.json);
        if to_stderr { eprint!("{text}") } else { print!("{text}") }
        std::process::exit(code);
    }

    if !cli.print_mode && cli.prompt.len() == 1 && cli.prompt[0] == "doctor" {
        let report = run_doctor_cli(&cli).await;
        if cli.mode != OutputMode::Text {
            println!("{}", serde_json::to_string_pretty(&report)?);
        } else {
            let theme = Theme::new(cli.color_enabled());
            print!("{}", format_doctor_report(theme, &report));
        }
        if report.has_errors() {
            std::process::exit(1);
        }
        return Ok(());
    }

    if !cli.print_mode && cli.prompt.first().map(String::as_str) == Some("review") {
        let review_args = parse_review_args(&cli.prompt[1..])?;
        cli.print_mode = true;
        let mut agent = Agent::from_cli(&cli).await?;
        let (target, findings) = agent
            .run_review(
                review_args.base.as_deref(),
                review_args.instructions.as_deref(),
            )
            .await?;
        if cli.mode != OutputMode::Text {
            println!(
                "{}",
                serde_json::to_string_pretty(&serde_json::json!({
                    "type": "review_result",
                    "target": target,
                    "findings": findings,
                }))?
            );
        } else {
            println!("{findings}");
        }
        agent.shutdown().await;
        return Ok(());
    }

    let json_schema = cli
        .json_schema
        .as_deref()
        .map(load_json_schema)
        .transpose()?;

    let initial_prompt = if cli.prompt.is_empty() {
        None
    } else {
        Some(cli.prompt.join(" "))
    };

    let mut agent = Agent::from_cli(&cli).await?;

    if cli.input_format == InputFormat::StreamJson || cli.mode == OutputMode::Rpc {
        agent
            .run_stream_json_stdin(initial_prompt.as_deref(), json_schema.as_ref(), cli.print_timeout)
            .await
    } else if cli.print_mode || cli.mode != OutputMode::Text || json_schema.is_some() {
        let prompt =
            initial_prompt.ok_or_else(|| anyhow!("-p/--print (or --mode json / --json-schema) requires a prompt"))?;
        let _ = agent
            .run_print_with_options(&prompt, json_schema.as_ref(), cli.print_timeout)
            .await?;
        Ok(())
    } else {
        agent.run_interactive(initial_prompt).await
    }
}
