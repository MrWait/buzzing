use prost_build_config::{BuildConfig, Builder};
use shadow_rs::ShadowBuilder;
use std::io::Result;

fn main() -> Result<()> {
    if std::env::var_os("PROTOC").is_none() {
        let candidate =
            std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../../tool/protoc/bin/protoc");
        if candidate.exists() {
            std::env::set_var("PROTOC", candidate);
        }
    }
    let config: BuildConfig = serde_yaml::from_str(include_str!("./proto.yaml")).unwrap();
    Builder::from(config).build_protos();
    ShadowBuilder::builder().build().unwrap();

    Ok(())
}
