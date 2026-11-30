//! M0 spike runner: exercises the ACP surface on the current machine and writes a report.

use crate::acp::{AcpClient, PermissionMode, RuntimeConfig};
use anyhow::{anyhow, Result};
use serde_json::{json, Value};
use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};
use tokio::time::sleep;

#[derive(Debug, Clone)]
pub struct M0Args {
    pub bin: Option<PathBuf>,
    pub home: Option<PathBuf>,
    pub model: String,
    pub scenarios: Vec<String>,
    pub verbose: bool,
}

impl Default for M0Args {
    fn default() -> Self {
        Self {
            bin: None,
            home: None,
            model: "opencode/deepseek-v4.1-flash-free".to_string(),
            scenarios: vec![
                "chat".into(),
                "permission".into(),
                "permission_modes".into(),
                "skill".into(),
                "terminal".into(),
                "load".into(),
                "session".into(),
                "mode".into(),
                "cancel".into(),
                "model".into(),
            ],
            verbose: false,
        }
    }
}

pub async fn run(args: M0Args) -> Result<()> {
    let repo_root = repo_root();
    let bin = match args.bin.clone() {
        Some(v) => v,
        None => std::env::var("OPENCODE_BIN")
            .map(PathBuf::from)
            .ok()
            .or_else(|| which("opencode"))
            .ok_or_else(|| anyhow!("opencode not found; set OPENCODE_BIN or install opencode"))?,
    };
    let stamp = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs();
    let home = args.home.clone().unwrap_or_else(|| {
        repo_root
            .join("target/ai-spike")
            .join(format!("m0-{stamp}"))
    });
    fs::create_dir_all(&home)?;
    let work = home.join("work");
    prepare_fixture(&work, &home)?;

    let version = command_version(&bin);
    let size = fs::metadata(&bin).map(|m| m.len()).unwrap_or(0);
    println!("M0 spike");
    println!("  opencode: {} ({})", bin.display(), version);
    println!("  size:     {} bytes", size);
    println!("  home:     {}", home.display());
    println!("  work:     {}", work.display());

    let mut cfg = RuntimeConfig::new(&bin, &home);
    cfg.permission_mode = PermissionMode::AllowOnce;
    cfg.enable_elicitation = true;
    cfg.request_timeout = Duration::from_secs(120);

    let mut client = AcpClient::spawn(&cfg)?;
    let init = client.initialize().await?;
    let _ = client.drain_events(Duration::from_millis(200)).await;

    let mut scenarios = Vec::<Value>::new();
    for name in &args.scenarios {
        let started = Instant::now();
        let result = match name.as_str() {
            "chat" => run_chat(&mut client, &work, &args.model).await,
            "permission" => run_permission(&mut client, &work, &args.model).await,
            "skill" => run_skill(&mut client, &work, &args.model).await,
            "terminal" => run_terminal(&mut client, &work, &args.model).await,
            "load" => run_load(&mut client, &work, &args.model).await,
            "session" => run_session_admin(&mut client, &work, &args.model).await,
            "mode" => run_mode(&mut client, &work, &args.model).await,
            "cancel" => run_cancel(&mut client, &work, &args.model).await,
            "model" => run_model(&mut client, &work, &args.model).await,
            "permission_modes" => run_permission_modes(&bin, &home, &args.model).await,
            other => Err(anyhow!("unknown scenario: {other}")),
        };
        let ms = started.elapsed().as_millis();
        match result {
            Ok(mut value) => {
                value["duration_ms"] = json!(ms);
                println!("  [ok]   {name} ({ms} ms)");
                scenarios.push(value);
            }
            Err(err) => {
                println!("  [fail] {name} ({ms} ms): {err}");
                scenarios.push(json!({
                    "name": name,
                    "ok": false,
                    "duration_ms": ms,
                    "error": err.to_string()
                }));
            }
        }
    }

    let stderr = client.stderr_tail().await;
    client.shutdown().await;

    let db = home.join("opencode.db");
    let db_size = fs::metadata(&db).map(|m| m.len()).unwrap_or(0);
    let report = json!({
        "generated_at": stamp,
        "device": {
            "os": std::env::consts::OS,
            "arch": std::env::consts::ARCH
        },
        "opencode": {
            "bin": bin.display().to_string(),
            "version": version,
            "size_bytes": size
        },
        "home": home.display().to_string(),
        "work": work.display().to_string(),
        "isolation": {
            "db": db.display().to_string(),
            "db_size_bytes": db_size,
            "xdg_config": home.join("config").display().to_string(),
            "xdg_data": home.join("data").display().to_string(),
            "xdg_state": home.join("state").display().to_string()
        },
        "capabilities": init,
        "scenarios": scenarios,
        "stderr_tail": stderr
    });

    let report_path = home.join("m0-report.json");
    fs::write(&report_path, serde_json::to_vec_pretty(&report)?)?;
    let latest = repo_root.join("target/ai-spike/m0-report.json");
    if let Some(parent) = latest.parent() {
        let _ = fs::create_dir_all(parent);
    }
    let _ = fs::write(&latest, serde_json::to_vec_pretty(&report)?);

    println!("\nreport: {}", report_path.display());
    println!("latest: {}", latest.display());
    Ok(())
}

async fn run_chat(client: &mut AcpClient, work: &Path, model: &str) -> Result<Value> {
    let (sid, _new) = new_session(client, work, model).await?;
    let resp = client
        .prompt(&sid, "Reply with exactly: M0_CHAT_OK")
        .await?;
    let events = client.drain_events(Duration::from_millis(600)).await;
    let summary = summarize(&events);
    let text = summary
        .get("agent_text")
        .and_then(|v| v.as_str())
        .unwrap_or_default();
    Ok(json!({
        "name": "chat",
        "ok": resp.get("stopReason").and_then(|v| v.as_str()) == Some("end_turn") && text.contains("M0_CHAT_OK"),
        "session_id": sid,
        "stop_reason": resp.get("stopReason"),
        "usage": resp.get("usage"),
        "agent_text": text,
        "events": summary
    }))
}

async fn run_permission(client: &mut AcpClient, work: &Path, model: &str) -> Result<Value> {
    fs::write(work.join("hello.txt"), "hello world\n")?;
    let (sid, _new) = new_session(client, work, model).await?;
    let resp = client
        .prompt(
            &sid,
            "Edit hello.txt: replace every occurrence of the word hello with goodbye. \
             Use the edit tool. Reply done when finished.",
        )
        .await?;
    let events = client.drain_events(Duration::from_millis(1000)).await;
    let summary = summarize(&events);
    let after = fs::read_to_string(work.join("hello.txt")).unwrap_or_default();
    let permission_requests = summary
        .get("permission_requests")
        .and_then(|v| v.as_u64())
        .unwrap_or(0);
    let diff = summary.get("first_diff").cloned().unwrap_or(Value::Null);
    Ok(json!({
        "name": "permission",
        "ok": permission_requests > 0 && !diff.is_null() && after.contains("goodbye"),
        "session_id": sid,
        "stop_reason": resp.get("stopReason"),
        "permission_requests": permission_requests,
        "first_diff": diff,
        "file_after": after,
        "events": summary
    }))
}

async fn run_skill(client: &mut AcpClient, work: &Path, model: &str) -> Result<Value> {
    let (sid, _new) = new_session(client, work, model).await?;
    let resp = client
        .prompt(
            &sid,
            "Use the @m0-hello skill and reply with the token it defines.",
        )
        .await?;
    let events = client.drain_events(Duration::from_millis(800)).await;
    let summary = summarize(&events);
    let text = summary
        .get("agent_text")
        .and_then(|v| v.as_str())
        .unwrap_or_default();
    Ok(json!({
        "name": "skill",
        "ok": text.contains("M0_SKILL_OK"),
        "session_id": sid,
        "stop_reason": resp.get("stopReason"),
        "agent_text": text,
        "events": summary
    }))
}

async fn run_terminal(client: &mut AcpClient, work: &Path, model: &str) -> Result<Value> {
    let (sid, _new) = new_session(client, work, model).await?;
    let resp = client
        .prompt(
            &sid,
            "Run the shell command `echo M0_TERMINAL_OK` and show me its output.",
        )
        .await?;
    let events = client.drain_events(Duration::from_millis(800)).await;
    let summary = summarize(&events);
    let has_exec = summary
        .get("tool_kinds")
        .and_then(|v| v.get("execute"))
        .and_then(|v| v.as_u64())
        .unwrap_or(0)
        > 0;
    let output = serde_json::to_string(&events).unwrap_or_default();
    Ok(json!({
        "name": "terminal",
        "ok": has_exec && output.contains("M0_TERMINAL_OK"),
        "session_id": sid,
        "stop_reason": resp.get("stopReason"),
        "tool_kinds": summary.get("tool_kinds"),
        "events": summary
    }))
}

async fn run_load(client: &mut AcpClient, work: &Path, model: &str) -> Result<Value> {
    let (sid, _new) = new_session(client, work, model).await?;
    let _ = client
        .prompt(&sid, "Reply with exactly: M0_LOAD_BASE")
        .await?;
    let _ = client.drain_events(Duration::from_millis(400)).await;
    let resp = client.load_session(&sid, work).await?;
    let events = client.drain_events(Duration::from_millis(800)).await;
    let summary = summarize(&events);
    let chunk_count = summary
        .get("event_counts")
        .and_then(|v| v.get("user_message_chunk"))
        .and_then(|v| v.as_u64())
        .unwrap_or(0)
        + summary
            .get("event_counts")
            .and_then(|v| v.get("agent_message_chunk"))
            .and_then(|v| v.as_u64())
            .unwrap_or(0);
    Ok(json!({
        "name": "load",
        "ok": chunk_count > 0,
        "session_id": sid,
        "load_result": resp,
        "replayed_chunks": chunk_count,
        "events": summary
    }))
}

async fn run_session_admin(client: &mut AcpClient, work: &Path, model: &str) -> Result<Value> {
    let (sid, _new) = new_session(client, work, model).await?;
    let list = client.list_sessions(work).await?;
    let list_count = list
        .get("sessions")
        .and_then(|v| v.as_array())
        .map(|v| v.len())
        .unwrap_or(0);
    let fork = client.fork_session(&sid, work).await?;
    let fork_sid = fork
        .get("sessionId")
        .and_then(|v| v.as_str())
        .unwrap_or_default()
        .to_string();
    let close = client.close_session(&sid).await;
    let delete = if fork_sid.is_empty() {
        Ok(Value::Null)
    } else {
        client.delete_session(&fork_sid).await
    };
    Ok(json!({
        "name": "session",
        "ok": list_count > 0 && !fork_sid.is_empty(),
        "session_id": sid,
        "list_count": list_count,
        "list": list,
        "fork_session_id": fork_sid,
        "fork": fork,
        "close_ok": close.is_ok(),
        "delete_ok": delete.is_ok()
    }))
}

async fn run_mode(client: &mut AcpClient, work: &Path, model: &str) -> Result<Value> {
    let (sid, _new) = new_session(client, work, model).await?;
    let plan = client.set_mode(&sid, "plan").await;
    let build = client.set_mode(&sid, "build").await;
    let events = client.drain_events(Duration::from_millis(400)).await;
    let summary = summarize(&events);
    Ok(json!({
        "name": "mode",
        "ok": plan.is_ok() && build.is_ok(),
        "session_id": sid,
        "set_plan": plan.as_ref().map(|v| v.clone()).unwrap_or_else(|e| json!(e.to_string())),
        "set_build": build.as_ref().map(|v| v.clone()).unwrap_or_else(|e| json!(e.to_string())),
        "events": summary
    }))
}

async fn run_permission_modes(bin: &Path, base_home: &Path, model: &str) -> Result<Value> {
    let reject = match permission_reject(bin, base_home, model).await {
        Ok(v) => v,
        Err(e) => json!({ "ok": false, "error": e.to_string() }),
    };
    let always = match permission_always(bin, base_home, model).await {
        Ok(v) => v,
        Err(e) => json!({ "ok": false, "error": e.to_string() }),
    };
    let ok = reject.get("ok").and_then(|v| v.as_bool()).unwrap_or(false)
        && always.get("ok").and_then(|v| v.as_bool()).unwrap_or(false);
    Ok(json!({
        "name": "permission_modes",
        "ok": ok,
        "reject": reject,
        "always": always
    }))
}

async fn permission_reject(bin: &Path, base_home: &Path, model: &str) -> Result<Value> {
    let home = base_home.join("pm-reject");
    let work = home.join("work");
    prepare_fixture(&work, &home)?;
    fs::write(work.join("hello.txt"), "hello world\n")?;
    let mut cfg = RuntimeConfig::new(bin, &home);
    cfg.permission_mode = PermissionMode::Reject;
    let mut client = AcpClient::spawn(&cfg)?;
    client.initialize().await?;
    let (sid, _new) = new_session(&mut client, &work, model).await?;
    let resp = client
        .prompt(
            &sid,
            "Edit hello.txt: replace every occurrence of the word hello with goodbye. \
             Use the edit tool. Reply done when finished.",
        )
        .await?;
    let events = client.drain_events(Duration::from_millis(800)).await;
    let summary = summarize(&events);
    let after = fs::read_to_string(work.join("hello.txt")).unwrap_or_default();
    let requests = summary
        .get("permission_requests")
        .and_then(|v| v.as_u64())
        .unwrap_or(0);
    client.shutdown().await;
    Ok(json!({
        "ok": requests > 0 && !after.contains("goodbye"),
        "permission_requests": requests,
        "file_after": after,
        "stop_reason": resp.get("stopReason"),
        "events": summary
    }))
}

async fn permission_always(bin: &Path, base_home: &Path, model: &str) -> Result<Value> {
    let home = base_home.join("pm-always");
    let work = home.join("work");
    prepare_fixture(&work, &home)?;
    fs::write(work.join("hello.txt"), "hello world\n")?;
    let mut cfg = RuntimeConfig::new(bin, &home);
    cfg.permission_mode = PermissionMode::AllowAlways;
    let mut client = AcpClient::spawn(&cfg)?;
    client.initialize().await?;
    let (sid, _new) = new_session(&mut client, &work, model).await?;

    let resp1 = client
        .prompt(
            &sid,
            "Edit hello.txt: replace every occurrence of the word hello with goodbye. \
             Use the edit tool. Reply done when finished.",
        )
        .await?;
    let events1 = client.drain_events(Duration::from_millis(800)).await;
    let summary1 = summarize(&events1);

    let resp2 = client
        .prompt(
            &sid,
            "Edit hello.txt: replace every occurrence of the word goodbye with hello. \
             Use the edit tool. Reply done when finished.",
        )
        .await?;
    let events2 = client.drain_events(Duration::from_millis(800)).await;
    let summary2 = summarize(&events2);
    let after = fs::read_to_string(work.join("hello.txt")).unwrap_or_default();
    let requests1 = summary1
        .get("permission_requests")
        .and_then(|v| v.as_u64())
        .unwrap_or(0);
    let requests2 = summary2
        .get("permission_requests")
        .and_then(|v| v.as_u64())
        .unwrap_or(0);
    client.shutdown().await;
    Ok(json!({
        "ok": requests1 > 0 && requests2 == 0 && after.contains("hello"),
        "first_permission_requests": requests1,
        "second_permission_requests": requests2,
        "file_after": after,
        "stop_reason_1": resp1.get("stopReason"),
        "stop_reason_2": resp2.get("stopReason"),
        "events_1": summary1,
        "events_2": summary2
    }))
}

async fn run_cancel(client: &mut AcpClient, work: &Path, model: &str) -> Result<Value> {
    let (sid, _new) = new_session(client, work, model).await?;
    let (id, rx) = client
        .start_prompt(
            &sid,
            "Write a detailed 3000-word essay about distributed systems. Do not stop early.",
        )
        .await?;
    sleep(Duration::from_secs(2)).await;
    client.cancel(&sid)?;
    let resp = client.await_response(id, rx).await?;
    let events = client.drain_events(Duration::from_millis(800)).await;
    let summary = summarize(&events);
    Ok(json!({
        "name": "cancel",
        "ok": resp.get("stopReason").and_then(|v| v.as_str()) == Some("cancelled"),
        "session_id": sid,
        "stop_reason": resp.get("stopReason"),
        "events": summary
    }))
}

async fn run_model(client: &mut AcpClient, work: &Path, model: &str) -> Result<Value> {
    let (sid, new) = new_session(client, work, model).await?;
    let alt = "opencode/beam-free";
    let resp = client.set_model(&sid, alt).await?;
    let current = resp
        .get("configOptions")
        .and_then(|v| v.as_array())
        .and_then(|arr| {
            arr.iter()
                .find(|o| o.get("id").and_then(|v| v.as_str()) == Some("model"))
        })
        .and_then(|o| o.get("currentValue"))
        .and_then(|v| v.as_str())
        .unwrap_or_default()
        .to_string();
    let _ = client.set_model(&sid, model).await;
    Ok(json!({
        "name": "model",
        "ok": current == alt,
        "session_id": sid,
        "initial_options": new.get("configOptions"),
        "switched_to": alt,
        "current": current
    }))
}

async fn new_session(client: &mut AcpClient, work: &Path, model: &str) -> Result<(String, Value)> {
    let new = client.new_session(work).await?;
    let sid = new
        .get("sessionId")
        .and_then(|v| v.as_str())
        .ok_or_else(|| anyhow!("session/new missing sessionId: {new}"))?
        .to_string();
    // Best-effort model switch; free models are available with an isolated home.
    if let Err(err) = client.set_model(&sid, model).await {
        eprintln!("[m0] set_model({model}) failed: {err}");
    }
    let _ = client.drain_events(Duration::from_millis(300)).await;
    Ok((sid, new))
}

fn summarize(events: &[Value]) -> Value {
    let mut counts: BTreeMap<String, u64> = BTreeMap::new();
    let mut tool_kinds: BTreeMap<String, u64> = BTreeMap::new();
    let mut agent_text = String::new();
    let mut permission_requests = 0u64;
    let mut terminal_requests = 0u64;
    let mut first_diff: Option<Value> = None;
    let mut usage: Option<Value> = None;

    for event in events {
        if let Some(method) = event.get("method").and_then(|v| v.as_str()) {
            if method == "session/request_permission" {
                permission_requests += 1;
            }
            if method.starts_with("terminal/") {
                terminal_requests += 1;
            }
        }
        let update = event
            .get("params")
            .and_then(|p| p.get("update"))
            .unwrap_or(&Value::Null);
        let kind = update
            .get("sessionUpdate")
            .and_then(|v| v.as_str())
            .unwrap_or("unknown");
        *counts.entry(kind.to_string()).or_insert(0) += 1;

        if kind == "agent_message_chunk" {
            if let Some(text) = update
                .get("content")
                .and_then(|c| c.get("text"))
                .and_then(|v| v.as_str())
            {
                agent_text.push_str(text);
            }
        }
        if matches!(kind, "tool_call" | "tool_call_update") {
            if let Some(tool_kind) = update.get("kind").and_then(|v| v.as_str()) {
                *tool_kinds.entry(tool_kind.to_string()).or_insert(0) += 1;
            }
        }
        if kind == "usage_update" {
            usage = Some(update.clone());
        }
        if first_diff.is_none() {
            first_diff = find_diff(update);
        }
    }

    json!({
        "event_counts": counts,
        "tool_kinds": tool_kinds,
        "agent_text": agent_text,
        "permission_requests": permission_requests,
        "terminal_requests": terminal_requests,
        "first_diff": first_diff,
        "usage": usage
    })
}

fn find_diff(value: &Value) -> Option<Value> {
    match value {
        Value::Array(items) => items.iter().find_map(find_diff),
        Value::Object(map) => {
            if map.get("type").and_then(|v| v.as_str()) == Some("diff") {
                return Some(json!({
                    "path": map.get("path"),
                    "old_text": truncate(map.get("oldText").and_then(|v| v.as_str()).unwrap_or_default()),
                    "new_text": truncate(map.get("newText").and_then(|v| v.as_str()).unwrap_or_default())
                }));
            }
            map.values().find_map(find_diff)
        }
        _ => None,
    }
}

fn truncate(s: &str) -> String {
    const MAX: usize = 1200;
    if s.len() <= MAX {
        s.to_string()
    } else {
        format!("{}…", &s[..MAX])
    }
}

fn prepare_fixture(work: &Path, home: &Path) -> Result<()> {
    fs::create_dir_all(work)?;
    fs::write(
        work.join("hello.txt"),
        "hello world\nThis is a small M0 fixture.\n",
    )?;
    fs::write(
        work.join("AGENTS.md"),
        "# M0 fixture\n\nYou are a coding agent. Keep answers short. Use tools when asked to edit files.\n",
    )?;
    fs::write(
        work.join("README.md"),
        "# M0 fixture\n\nUsed by the ACP spike. Do not commit generated output.\n",
    )?;
    let skill_dir = work.join(".opencode/skills/m0-hello");
    fs::create_dir_all(&skill_dir)?;
    fs::write(
        skill_dir.join("SKILL.md"),
        "---\nname: M0 Hello\ndescription: Use this skill only when the user explicitly asks for m0-hello. It replies with the token M0_SKILL_OK.\n---\n\nWhen this skill is used, reply exactly: M0_SKILL_OK\n",
    )?;

    let config_dir = home.join("config/opencode");
    fs::create_dir_all(&config_dir)?;
    let config = json!({
        "$schema": "https://opencode.ai/config.json",
        "update": "disable",
        "snapshots": true,
        "permissions": [
            { "action": "edit", "resource": "*", "effect": "ask" },
            { "action": "shell", "resource": "*", "effect": "ask" }
        ]
    });
    fs::write(
        config_dir.join("opencode.jsonc"),
        serde_json::to_vec_pretty(&config)?,
    )?;
    Ok(())
}

fn command_version(bin: &Path) -> String {
    Command::new(bin)
        .arg("--version")
        .output()
        .ok()
        .and_then(|out| {
            let s = String::from_utf8_lossy(&out.stdout).trim().to_string();
            if s.is_empty() {
                None
            } else {
                Some(s)
            }
        })
        .unwrap_or_else(|| "unknown".to_string())
}

fn which(name: &str) -> Option<PathBuf> {
    let out = Command::new("which").arg(name).output().ok()?;
    if !out.status.success() {
        return None;
    }
    let s = String::from_utf8_lossy(&out.stdout).trim().to_string();
    if s.is_empty() {
        None
    } else {
        Some(PathBuf::from(s))
    }
}

fn repo_root() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../..")
        .canonicalize()
        .unwrap_or_else(|_| PathBuf::from(env!("CARGO_MANIFEST_DIR")))
}
