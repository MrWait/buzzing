//! CI-safe ACP contract tests against the in-repo fake agent.
//! These do not need opencode, a model, or network access.

use app_ai::acp::{AcpClient, PermissionMode, RuntimeConfig};
use app_ai::config::write_default_config;
use app_ai::event::{AcpEvent, EventMapper};
use app_ai::runtime::RuntimePaths;
use app_ai::session::SessionManager;
use app_ai::store::AiStore;
use serde_json::json;
use std::path::PathBuf;
use std::time::Duration;

fn fake_bin() -> PathBuf {
    PathBuf::from(env!("CARGO_BIN_EXE_fake_acp"))
}

fn config(paths: &RuntimePaths, mode: PermissionMode) -> RuntimeConfig {
    let mut cfg = RuntimeConfig::new(fake_bin(), &paths.root);
    cfg.permission_mode = mode;
    cfg.request_timeout = Duration::from_secs(10);
    cfg
}

#[tokio::test]
async fn fake_stream_error_load_permission_cancel() {
    let temp = tempfile::tempdir().unwrap();
    let paths = RuntimePaths::new(temp.path().join("ai-home")).unwrap();
    let work = temp.path().join("work");
    std::fs::create_dir_all(&work).unwrap();
    write_default_config(&paths).unwrap();

    let store = AiStore::open(&paths).unwrap();
    let manager = SessionManager::new(store);
    let mut client = AcpClient::spawn(&config(&paths, PermissionMode::Manual)).unwrap();
    client.initialize().await.unwrap();

    let summary = manager
        .create(&client, &work, Some("fake/model"), Some("build"))
        .await
        .unwrap();

    // Streaming text from two chunks.
    let (result, text) = manager
        .prompt_with_text(&mut client, &summary.id, "hello")
        .await
        .unwrap();
    assert_eq!(
        result.get("stopReason").and_then(|v| v.as_str()),
        Some("end_turn")
    );
    assert_eq!(text, "FAKE_OK");
    assert_eq!(
        manager
            .store()
            .get_session_index(&summary.id)
            .unwrap()
            .unwrap()
            .title,
        "hello"
    );

    // Error mapping.
    let err = manager
        .prompt(&client, &summary.id, "FAIL")
        .await
        .unwrap_err();
    assert!(err.to_string().contains("fake model failure"), "{err}");

    // session/load replays user + agent chunks.
    manager.load(&client, &summary.id, &work).await.unwrap();
    let events = client.drain_events(Duration::from_millis(250)).await;
    let mapped: Vec<AcpEvent> = events.iter().filter_map(EventMapper::map).collect();
    assert!(mapped
        .iter()
        .any(|e| matches!(e, AcpEvent::UserMessageChunk { .. })));
    assert!(mapped
        .iter()
        .any(|e| matches!(e, AcpEvent::AgentMessageChunk { .. })));

    // Manual permission: park the prompt, then allow it.
    let (prompt_id, rx) = client
        .start_prompt(&summary.id, "PERMISSION")
        .await
        .unwrap();
    let mut permission_id = None;
    for _ in 0..20 {
        if let Some(value) = client.next_event(Duration::from_millis(200)).await {
            if let Some(AcpEvent::PermissionRequest { request_id, .. }) = EventMapper::map(&value) {
                permission_id = Some(request_id);
                break;
            }
        }
    }
    let permission_id = permission_id.expect("fake permission request");
    client
        .respond_permission(
            &permission_id,
            json!({"outcome": {"outcome": "selected", "optionId": "once"}}),
        )
        .await;
    let response = client.await_response(prompt_id, rx).await.unwrap();
    assert_eq!(
        response.get("stopReason").and_then(|v| v.as_str()),
        Some("end_turn")
    );

    // Cancellation.
    let (cancel_id, cancel_rx) = client
        .start_prompt(&summary.id, "SLOW")
        .await
        .unwrap();
    tokio::time::sleep(Duration::from_millis(200)).await;
    client.cancel(&summary.id).unwrap();
    let response = client.await_response(cancel_id, cancel_rx).await.unwrap();
    assert_eq!(
        response.get("stopReason").and_then(|v| v.as_str()),
        Some("cancelled")
    );

    manager.delete(&client, &summary.id).await.unwrap();
    client.shutdown().await;
}
