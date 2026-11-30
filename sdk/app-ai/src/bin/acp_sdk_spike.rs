//! M1-05 spike: drive opencode through the official ACP Rust SDK instead of
//! the hand-rolled client in `acp.rs`. This binary is intentionally separate so
//! it can be compared against `m0-spike` without disturbing the working path.
//!
//! Usage:
//!   acp-sdk-spike --bin /path/to/opencode --home /tmp/ai-sdk-spike
//!   acp-sdk-spike --edit --cwd /tmp/fixture

use agent_client_protocol::schema::ProtocolVersion;
use agent_client_protocol::v1::schema::{
    ContentBlock, InitializeRequest, NewSessionRequest, PermissionOptionKind, PromptRequest,
    RequestPermissionOutcome, RequestPermissionRequest, RequestPermissionResponse,
    SelectedPermissionOutcome, SessionNotification, TextContent,
};
use agent_client_protocol::v1::ConnectionTo;
use agent_client_protocol::{AcpAgent, AcpAgentConfig, Agent};
use app_ai::config::write_default_config;
use app_ai::runtime::{resolve_opencode_bin, RuntimePaths};
use std::path::PathBuf;
use std::sync::{Arc, Mutex};
use tokio::sync::mpsc;

#[tokio::main]
async fn main() -> Result<(), Box<dyn std::error::Error>> {
    let mut bin: Option<PathBuf> = None;
    let mut home: Option<PathBuf> = None;
    let mut cwd: Option<PathBuf> = None;
    let mut prompt = "Reply with exactly: SDK_SPIKE_OK".to_string();
    let mut edit = false;
    let mut it = std::env::args().skip(1);
    while let Some(arg) = it.next() {
        match arg.as_str() {
            "--bin" => bin = Some(PathBuf::from(it.next().ok_or("--bin needs value")?)),
            "--home" => home = Some(PathBuf::from(it.next().ok_or("--home needs value")?)),
            "--cwd" => cwd = Some(PathBuf::from(it.next().ok_or("--cwd needs value")?)),
            "--prompt" => prompt = it.next().ok_or("--prompt needs value")?,
            "--edit" => edit = true,
            "--help" | "-h" => {
                println!(
                    "acp-sdk-spike [--bin PATH] [--home DIR] [--cwd DIR] [--prompt TEXT] [--edit]"
                );
                return Ok(());
            }
            other => return Err(format!("unknown arg: {other}").into()),
        }
    }

    let bin = bin
        .or_else(|| std::env::var("OPENCODE_BIN").ok().map(PathBuf::from))
        .or_else(|| resolve_opencode_bin().ok())
        .ok_or("opencode not found; pass --bin")?;
    let home = home.unwrap_or_else(|| temp_home());
    let paths = RuntimePaths::new(&home)?;
    write_default_config(&paths)?;
    let cwd = cwd.unwrap_or_else(|| paths.work_dir.clone());
    std::fs::create_dir_all(&cwd)?;
    if edit {
        std::fs::write(cwd.join("hello.txt"), "hello world\n")?;
        prompt = "Edit hello.txt: replace hello with goodbye. Use the edit tool. Reply done."
            .to_string();
        // Force an approval request so the spike exercises the official SDK's
        // request-permission handler.
        let config_path = paths.opencode_config();
        let text = std::fs::read_to_string(&config_path)?;
        let mut value: serde_json::Value = serde_json::from_str(&text)?;
        if let Some(rules) = value.get_mut("permissions").and_then(|v| v.as_array_mut()) {
            for rule in rules {
                if rule.get("action").and_then(|v| v.as_str()) == Some("edit") {
                    rule["effect"] = serde_json::Value::String("ask".to_string());
                }
            }
        }
        std::fs::write(&config_path, serde_json::to_vec_pretty(&value)?)?;
    }

    println!("bin:  {}", bin.display());
    println!("home: {}", home.display());
    println!("cwd:  {}", cwd.display());

    let (tx, mut rx) = mpsc::unbounded_channel::<String>();
    let permission_count = Arc::new(Mutex::new(0usize));
    let permission_count_handler = permission_count.clone();

    let config = AcpAgentConfig::new(&bin)
        .arg("acp")
        .env("HOME", home.display().to_string())
        .env("XDG_CONFIG_HOME", paths.config_dir.display().to_string())
        .env("XDG_DATA_HOME", paths.data_dir.display().to_string())
        .env("XDG_STATE_HOME", paths.state_dir.display().to_string())
        .env("XDG_CACHE_HOME", paths.cache_dir.display().to_string())
        .env("OPENCODE_DB", paths.opencode_db.display().to_string())
        .env("NO_COLOR", "1");
    let agent = AcpAgent::new(config);
    let cwd_for_session = cwd.clone();

    let tx_notify = tx.clone();
    let result = agent_client_protocol::Client
        .v1()
        .on_receive_notification(
            async move |notification: SessionNotification, _cx| {
                let json = serde_json::to_string(&notification)
                    .unwrap_or_else(|_| format!("{notification:?}"));
                let _ = tx_notify.send(json);
                Ok(())
            },
            agent_client_protocol::on_receive_notification!(),
        )
        .on_receive_request(
            async move |request: RequestPermissionRequest, responder, _connection| {
                *permission_count_handler.lock().unwrap() += 1;
                let option_id = [
                    PermissionOptionKind::AllowOnce,
                    PermissionOptionKind::AllowAlways,
                ]
                .iter()
                .find_map(|kind| {
                    request
                        .options
                        .iter()
                        .find(|option| option.kind == *kind)
                        .map(|option| option.option_id.clone())
                });
                if let Some(id) = option_id {
                    responder.respond(RequestPermissionResponse::new(
                        RequestPermissionOutcome::Selected(SelectedPermissionOutcome::new(id)),
                    ))
                } else {
                    responder.respond(RequestPermissionResponse::new(
                        RequestPermissionOutcome::Cancelled,
                    ))
                }
            },
            agent_client_protocol::on_receive_request!(),
        )
        .connect_with(agent, |connection: ConnectionTo<Agent>| async move {
            let init = connection
                .send_request(InitializeRequest::new(ProtocolVersion::V1))
                .block_task()
                .await?;
            println!("initialized: {:?}", init.agent_info);

            let new_session = connection
                .send_request(NewSessionRequest::new(cwd_for_session))
                .block_task()
                .await?;
            let session_id = new_session.session_id.clone();
            println!("session: {}", session_id.0);

            let response = connection
                .send_request(PromptRequest::new(
                    session_id,
                    vec![ContentBlock::Text(TextContent::new(prompt))],
                ))
                .block_task()
                .await?;
            println!("stop_reason: {:?}", response.stop_reason);
            Ok(())
        })
        .await;

    result?;
    let mut count = 0usize;
    let mut samples = Vec::new();
    while let Ok(v) = rx.try_recv() {
        count += 1;
        if samples.len() < 5 {
            samples.push(v);
        }
    }
    println!("notifications: {count}");
    for s in samples {
        println!("  {}", truncate(&s, 500));
    }
    println!("permission_requests: {}", *permission_count.lock().unwrap());
    if edit {
        println!(
            "file_after: {:?}",
            std::fs::read_to_string(cwd.join("hello.txt")).unwrap_or_default()
        );
    }
    Ok(())
}

fn temp_home() -> PathBuf {
    let stamp = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs();
    PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../../target/ai-spike")
        .join(format!("sdk-{stamp}"))
}

fn truncate(s: &str, max: usize) -> String {
    if s.len() <= max {
        s.to_string()
    } else {
        format!("{}…", &s[..max])
    }
}
