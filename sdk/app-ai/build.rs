fn main() -> Result<(), Box<dyn std::error::Error>> {
    // Prefer the repo's pinned protoc even when cargo is invoked with
    // --manifest-path from the repository root (where sdk/.cargo/config.toml
    // is not part of cargo's config discovery).
    if std::env::var_os("PROTOC").is_none() {
        let candidate = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../../tool/protoc/bin/protoc");
        if candidate.exists() {
            std::env::set_var("PROTOC", candidate);
        }
    }
    // Client-local FFI protocol. Kept out of proto/command.proto on purpose;
    // M4 can map cross-end commands to the server command range separately.
    prost_build::compile_protos(&["../../proto/ai_local.proto"], &["../../proto"])?;
    println!("cargo:rerun-if-changed=../../proto/ai_local.proto");
    Ok(())
}
