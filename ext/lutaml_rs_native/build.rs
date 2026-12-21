use lutaml_rs::{
    codecs::RustJsonEmitter,
    generator::{model_names, RustEmitter},
    lml, InputFormat, JsonCodecEmitter, ModelEmitter, TypeBindings,
};
use std::{env, fs, path::PathBuf};

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let fixture = "fixtures/ruby_portable_interop.json";
    println!("cargo:rerun-if-changed={fixture}");
    let fixture: serde_json::Value = serde_json::from_slice(&fs::read(fixture)?)?;
    // Keep the validated snapshot so the checksum comes from the source bundle.
    let snapshot = lml::load(&serde_json::to_vec(&fixture["bundle"])?, InputFormat::Json)?;
    let bundle = snapshot.bundle()?;
    let [bundle_id] = bundle.roots.as_slice() else {
        return Err("the Ruby package requires exactly one bundle root".into());
    };
    let names = model_names(&bundle)?;
    let record = &names[bundle_id];
    let bindings = TypeBindings::new();
    let out = PathBuf::from(env::var_os("OUT_DIR").expect("OUT_DIR set by Cargo"));

    for (path, source) in RustEmitter
        .generate_models(&bundle, &bindings)?
        .into_iter()
        .chain(RustJsonEmitter.generate_json_codecs(&bundle, &bindings)?)
    {
        fs::write(out.join(path), source)?;
    }

    fs::write(
        out.join("wiring.rs"),
        format!(
            "#[allow(dead_code, clippy::all)] #[path = \"models.rs\"] mod models;\n\
             #[allow(dead_code, clippy::all)] #[path = \"json_codecs.rs\"] mod json_codecs;\n\
             use models::{record} as Record;\n\
             use json_codecs::{{read_{record}_json as read_record, write_{record}_json as write_record}};\n\
             const BUNDLE_ID: &str = {bundle_id:?};\n\
             const BUNDLE_VERSION: u32 = {};\n\
             const BUNDLE_CHECKSUM: &str = {:?};\n",
            bundle.lml_bundle,
            snapshot.checksum()
        ),
    )?;
    Ok(())
}
