// Generated from proto/ai_local.proto. This module is SDK-local; it is not
// part of the shared server command enum.
pub mod ai {
    pub mod local {
        include!(concat!(env!("OUT_DIR"), "/ai.local.rs"));
    }
}

#[cfg(test)]
mod tests {
    use super::ai::local::{AiLocalCmd, AiLocalRequest, SessionList, SessionSummary};
    use prost::Message;

    #[test]
    fn request_roundtrip() {
        let req = AiLocalRequest {
            cmd: AiLocalCmd::AiLocalSessionList as i32,
            payload: vec![],
        };
        let bytes = req.encode_to_vec();
        let decoded = AiLocalRequest::decode(bytes.as_slice()).unwrap();
        assert_eq!(decoded.cmd, AiLocalCmd::AiLocalSessionList as i32);
    }

    #[test]
    fn session_list_roundtrip() {
        let list = SessionList {
            sessions: vec![SessionSummary {
                id: "ses_1".into(),
                workspace_id: 1,
                title: "hello".into(),
                status: "idle".into(),
                model: "opencode/beam-free".into(),
                mode: "build".into(),
                pinned: false,
                updated_at: 1,
            }],
        };
        let bytes = list.encode_to_vec();
        let decoded = SessionList::decode(bytes.as_slice()).unwrap();
        assert_eq!(decoded.sessions.len(), 1);
        assert_eq!(decoded.sessions[0].id, "ses_1");
    }
}
