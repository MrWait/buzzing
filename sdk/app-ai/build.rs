fn main() -> Result<(), Box<dyn std::error::Error>> {
    // Client-local FFI protocol. Kept out of proto/command.proto on purpose;
    // M4 can map cross-end commands to the server command range separately.
    prost_build::compile_protos(&["../../proto/ai_local.proto"], &["../../proto"])?;
    println!("cargo:rerun-if-changed=../../proto/ai_local.proto");
    Ok(())
}
