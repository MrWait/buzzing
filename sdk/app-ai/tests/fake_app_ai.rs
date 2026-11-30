//! End-to-end local FFI flow against the fake ACP agent. Covers the same
//! path Flutter uses (invoke -> AppAi -> ACP) without a real model.

use app_ai::app::AppAi;
use prost::Message;
use proto::idl::ai_local as pb;
use proto::idl::command::Command;
use service::{AppTrait, InitRequest};

async fn call(ai: &AppAi, cmd: pb::AiLocalCmd, payload: Vec<u8>) -> pb::AiLocalResponse {
    let request = pb::AiLocalRequest {
        cmd: cmd as i32,
        payload,
    };
    let command = match cmd {
        pb::AiLocalCmd::AiLocalSessionCreate => Command::AiLocalSessionCreate,
        pb::AiLocalCmd::AiLocalSessionList => Command::AiLocalSessionList,
        pb::AiLocalCmd::AiLocalPromptSend => Command::AiLocalPromptSend,
        pb::AiLocalCmd::AiLocalConfigGet => Command::AiLocalConfigGet,
        pb::AiLocalCmd::AiLocalRuntimeDiagnose => Command::AiLocalRuntimeDiagnose,
        pb::AiLocalCmd::AiLocalPermissionGet => Command::AiLocalPermissionGet,
        pb::AiLocalCmd::AiLocalPermissionSet => Command::AiLocalPermissionSet,
        other => panic!("command not mapped in test: {other:?}"),
    };
    let (code, bytes) = ai
        .on_ffi_command(command as i32, &request.encode_to_vec())
        .await
        .unwrap();
    assert_eq!(code, 200, "FFI command failed");
    pb::AiLocalResponse::decode(bytes.as_slice()).unwrap()
}

#[tokio::test]
async fn ffi_end_to_end_with_fake_runtime() {
    std::env::set_var("OPENCODE_BIN", env!("CARGO_BIN_EXE_fake_acp"));
    let temp = tempfile::tempdir().unwrap();
    let work = temp.path().join("work");
    std::fs::create_dir_all(&work).unwrap();
    let common = temp.path().join("common");
    let ai = AppAi::new();
    ai.init(&InitRequest {
        device_type: 1,
        app_id: "test".into(),
        app_version: "0.1.0".into(),
        device_id: "fake-e2e".into(),
        log_path: temp.path().join("logs").display().to_string(),
        storage_path: temp.path().display().to_string(),
        locale: "zh-CN".into(),
        common_data_path: common.display().to_string(),
    })
    .unwrap();

    let response = call(
        &ai,
        pb::AiLocalCmd::AiLocalSessionCreate,
        pb::SessionCreateRequest {
            workspace_path: work.display().to_string(),
            model: "fake/model".into(),
            mode: "build".into(),
        }
        .encode_to_vec(),
    )
    .await;
    assert_eq!(response.code, 0, "{}", response.message);
    let summary = pb::SessionSummary::decode(response.payload.as_slice()).unwrap();

    let response = call(
        &ai,
        pb::AiLocalCmd::AiLocalPromptSend,
        pb::PromptRequest {
            session_id: summary.id.clone(),
            text: "hello fake".into(),
            attachments: vec![],
        }
        .encode_to_vec(),
    )
    .await;
    assert_eq!(response.code, 0, "{}", response.message);
    let result = pb::PromptResult::decode(response.payload.as_slice()).unwrap();
    assert_eq!(result.stop_reason, "end_turn");
    assert_eq!(result.text, "FAKE_OK");
    assert_eq!(result.usage.unwrap().total_tokens, 5);

    let response = call(
        &ai,
        pb::AiLocalCmd::AiLocalSessionList,
        pb::SessionListRequest {
            workspace_path: work.display().to_string(),
        }
        .encode_to_vec(),
    )
    .await;
    let list = pb::SessionList::decode(response.payload.as_slice()).unwrap();
    assert_eq!(list.sessions.len(), 1);
    assert_eq!(list.sessions[0].title, "hello fake");

    let response = call(
        &ai,
        pb::AiLocalCmd::AiLocalConfigGet,
        pb::ConfigGet {
            session_id: summary.id,
        }
        .encode_to_vec(),
    )
    .await;
    let config = pb::ConfigResult::decode(response.payload.as_slice()).unwrap();
    assert_eq!(config.model, "fake/model");
    assert_eq!(config.mode, "build");

    let response = call(&ai, pb::AiLocalCmd::AiLocalRuntimeDiagnose, Vec::new()).await;
    let diagnose = pb::DiagnoseResult::decode(response.payload.as_slice()).unwrap();
    assert!(diagnose.json.contains("\"state\": \"ready\""));
    assert!(!diagnose.json.contains("hello fake"));
}
