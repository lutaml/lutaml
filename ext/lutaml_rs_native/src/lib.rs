//! Ruby bindings for the lutaml-rs crate.
//!
//! The canonical native namespace is `Lutaml::Native` (see the crate README
//! for the keying and GVL notes). The older `LutamlRs` module and its
//! compiled interop record (`LutamlRs.validate_bundle`,
//! `LutamlRs::Record#parse`/`#serialize`) are retained unchanged for existing
//! callers.

use lutaml_rs::ContractError;
use magnus::typed_data::Obj;
use magnus::{function, method, prelude::*, Error, Integer, Module, RArray, RHash, Ruby, Value};

pub use lutaml_rs::{contracts, values};

mod convert;
mod errors;
#[cfg(feature = "grammar")]
mod grammar_api;
mod graph_api;
mod host;
mod plan_api;
mod stream_api;
mod xml_codec;

#[cfg(feature = "canon")]
mod canon_api;

use plan_api::PlanHandle;

include!(concat!(env!("OUT_DIR"), "/wiring.rs"));

/// Owned Rust state carried across the GVL release.
///
/// `work` is an `FnOnce` over owned Rust data only; the trampoline catches
/// any panic so an unwind never crosses the C FFI boundary, and the panic is
/// resumed on the Ruby thread after the GVL is re-acquired.
struct WithoutGvl<F, T> {
    work: Option<F>,
    result: Option<std::thread::Result<T>>,
}

unsafe extern "C" fn without_gvl_trampoline<F, T>(
    data: *mut std::os::raw::c_void,
) -> *mut std::os::raw::c_void
where
    F: FnOnce() -> T,
{
    let slot = &mut *(data as *mut WithoutGvl<F, T>);
    if let Some(work) = slot.work.take() {
        slot.result = Some(std::panic::catch_unwind(std::panic::AssertUnwindSafe(work)));
    }
    std::ptr::null_mut()
}

/// Run pure-Rust work that does not touch any Ruby `VALUE`.
///
/// magnus 0.8.4 exposes no safe wrapper for releasing the GVL, so this uses
/// the raw `rb_sys::rb_thread_call_without_gvl` FFI with an `extern "C"`
/// trampoline over owned Rust data. Every native entry point converts Ruby
/// objects to owned Rust values first, funnels the pure-Rust work (plan
/// execution, projection, grammar/lens parsing, LML parsing) through this
/// helper, and converts owned results back afterwards. Nothing reachable
/// from `work` touches a Ruby `VALUE` (or holds a Ruby handle) while the GVL
/// is released; panics are caught in the trampoline and re-raised after the
/// GVL returns.
pub(crate) fn run_pure<T, F>(work: F) -> T
where
    F: FnOnce() -> T,
{
    let mut slot = WithoutGvl {
        work: Some(work),
        result: None,
    };
    // SAFETY: `slot` is stack-owned and outlives the call; the trampoline
    // only touches `slot`, and `work` captures no Ruby `VALUE`.
    unsafe {
        rb_sys::rb_thread_call_without_gvl(
            Some(without_gvl_trampoline::<F, T>),
            (&mut slot as *mut WithoutGvl<F, T>).cast(),
            None,
            std::ptr::null_mut(),
        );
    }
    match slot.result {
        Some(Ok(value)) => value,
        Some(Err(payload)) => std::panic::resume_unwind(payload),
        None => panic!("rb_thread_call_without_gvl did not run the pure-Rust work"),
    }
}

fn argument_error(ruby: &Ruby, error: &ContractError) -> Error {
    Error::new(ruby.exception_arg_error(), error.to_string())
}

/// `LutamlRs::BundleIdentity` — the compiled bundle's identity, returned by
/// `LutamlRs.validate_bundle`.
#[magnus::wrap(class = "LutamlRs::BundleIdentity", free_immediately)]
struct BundleIdentityHandle {
    id: &'static str,
    version: u32,
    checksum: &'static str,
}

impl BundleIdentityHandle {
    fn id(&self) -> &'static str {
        self.id
    }

    fn version(&self) -> u32 {
        self.version
    }

    fn checksum(&self) -> &'static str {
        self.checksum
    }

    fn eq(&self, other: Value) -> bool {
        match Obj::<Self>::try_convert(other) {
            Ok(other) => {
                self.id == other.id
                    && self.version == other.version
                    && self.checksum == other.checksum
            }
            Err(_) => false,
        }
    }

    fn hash_value(ruby: &Ruby, this: &Self) -> Result<Integer, Error> {
        let fields = ruby.ary_new_capa(4);
        fields.push(ruby.to_symbol("BundleIdentity"))?;
        fields.push(this.id)?;
        fields.push(this.version)?;
        fields.push(this.checksum)?;
        fields.funcall("hash", ())
    }

    fn to_h(ruby: &Ruby, this: &Self) -> Result<RHash, Error> {
        let hash = ruby.hash_new();
        hash.aset(ruby.to_symbol("id"), this.id)?;
        hash.aset(ruby.to_symbol("version"), this.version)?;
        hash.aset(ruby.to_symbol("checksum"), this.checksum)?;
        Ok(hash)
    }

    fn inspect(&self) -> String {
        format!(
            "#<LutamlRs::BundleIdentity id={:?} version={} checksum={:?}>",
            self.id, self.version, self.checksum
        )
    }
}

fn validate_bundle(ruby: &Ruby) -> Result<Obj<BundleIdentityHandle>, Error> {
    Ok(ruby.obj_wrap(BundleIdentityHandle {
        id: BUNDLE_ID,
        version: BUNDLE_VERSION,
        checksum: BUNDLE_CHECKSUM,
    }))
}

#[magnus::wrap(class = "LutamlRs::Record", free_immediately)]
struct RubyRecord(Record);

impl RubyRecord {
    fn parse(ruby: &Ruby, json: String) -> Result<Self, Error> {
        let record = read_record(&json).map_err(|error| argument_error(ruby, &error))?;
        record.validate().map_err(|error| {
            Error::new(
                ruby.exception_arg_error(),
                format!("{} at {}/{}", error.reason, error.model_id, error.attribute),
            )
        })?;
        Ok(Self(record))
    }

    fn serialize(ruby: &Ruby, record: &Self) -> Result<String, Error> {
        write_record(&record.0).map_err(|error| argument_error(ruby, &error))
    }
}

fn version() -> String {
    env!("CARGO_PKG_VERSION").to_owned()
}

fn capabilities(ruby: &Ruby) -> Result<RArray, Error> {
    let mut names: Vec<&str> = vec![
        "kv_hydrate",
        "kv_emit",
        "kv_fused",
        "graph",
        "registry",
        "stream",
        "stream_jsonl",
        "xml_plan",
    ];
    let stream_capabilities = lutaml_rs::stream::capabilities();
    if stream_capabilities.iter().any(|capability| {
        capability.format == lutaml_rs::plan::PlanFormat::Yamls && capability.available
    }) {
        names.push("stream_yamls");
    }
    if stream_capabilities.iter().any(|capability| {
        capability.format == lutaml_rs::plan::PlanFormat::Xml && capability.available
    }) {
        names.push("stream_xml");
    }
    #[cfg(feature = "grammar")]
    names.extend(["lml_parse", "grammar_lens", "constrained_decoding"]);
    #[cfg(feature = "canon")]
    names.push("canonical_equivalence");
    let array = ruby.ary_new_capa(names.len());
    for name in names {
        array.push(ruby.to_symbol(name))?;
    }
    Ok(array)
}

fn contract_version() -> u32 {
    1
}

fn registry_detect_json(request: String) -> String {
    lutaml_rs::registry::wire::detect_json(&request)
}

fn define_lutaml_native(ruby: &Ruby) -> Result<(), Error> {
    let native = errors::native_module(ruby)?;
    native.define_singleton_method("version", function!(version, 0))?;
    native.define_singleton_method("capabilities", function!(capabilities, 0))?;
    native.define_singleton_method("contract_version", function!(contract_version, 0))?;
    native.define_singleton_method("registry_detect_json", function!(registry_detect_json, 1))?;
    native.const_set("VERSION", env!("CARGO_PKG_VERSION"))?;

    let error = native.define_error("Error", ruby.exception_standard_error())?;
    native.define_error("UnsupportedPlanShapeError", error)?;
    native.define_error("CyclicModelError", error)?;
    native.define_error("ParseError", error)?;
    native.define_error("ArtifactError", error)?;
    native.define_error("GraphError", error)?;
    let stream_error = native.define_error("StreamError", error)?;
    native.define_error("StreamRefusalError", stream_error)?;
    native.define_error("StreamBoundsError", stream_error)?;
    native.define_error("StreamCancelledError", stream_error)?;
    native.define_error("StreamInputError", stream_error)?;

    // Ruby owns the plan cache: the module instance variable roots every
    // cached PlanHandle, so GC marking and compaction are handled by Ruby.
    native.ivar_set("@plan_cache", ruby.hash_new())?;

    let handle = native.define_class("PlanHandle", ruby.class_object())?;
    handle.undef_default_alloc_func();
    handle.define_method("plan_id", method!(PlanHandle::plan_id, 0))?;
    handle.define_method("model_id", method!(PlanHandle::model_id, 0))?;
    handle.define_method("format", method!(PlanHandle::format, 0))?;
    handle.define_method("register", method!(PlanHandle::register, 0))?;
    handle.define_method(
        "context_generation",
        method!(PlanHandle::context_generation, 0),
    )?;
    handle.define_method("plan_version", method!(PlanHandle::plan_version, 0))?;
    handle.define_method("plan_count", method!(PlanHandle::plan_count, 0))?;
    handle.define_method("key", method!(PlanHandle::key, 0))?;
    handle.define_method("==", method!(PlanHandle::eq, 1))?;
    handle.define_method("eql?", method!(PlanHandle::eq, 1))?;
    handle.define_method("hash", method!(PlanHandle::hash_value, 0))?;
    handle.define_method("to_s", method!(PlanHandle::to_s, 0))?;
    handle.define_method("inspect", method!(PlanHandle::to_s, 0))?;

    native.define_singleton_method("register_plan", function!(plan_api::register_plan, 5))?;
    native.define_singleton_method("resolve_plan", function!(plan_api::resolve_plan, 4))?;
    native.define_singleton_method("clear_plans", function!(plan_api::clear_plans, 0))?;
    native.define_singleton_method("plan_cache_size", function!(plan_api::plan_cache_size, 0))?;
    native.define_singleton_method("hydrate_kv", function!(plan_api::hydrate_kv, -1))?;
    native.define_singleton_method("hydrate_models", function!(plan_api::hydrate_models, -1))?;
    native.define_singleton_method("hydrate_xml", function!(plan_api::hydrate_xml, -1))?;
    native.define_singleton_method("emit_kv", function!(plan_api::emit_kv, -1))?;
    native.define_singleton_method("emit_kv_json", function!(plan_api::emit_kv_json, -1))?;
    native.define_singleton_method("emit_models", function!(plan_api::emit_models, -1))?;
    native.define_singleton_method("emit_model_wire", function!(plan_api::emit_model_wire, -1))?;
    native.define_singleton_method("emit_model_json", function!(plan_api::emit_model_json, -1))?;
    native.define_singleton_method("emit_xml", function!(plan_api::emit_xml, -1))?;

    plan_api::init(ruby, native)?;
    graph_api::init(ruby, native)?;
    stream_api::init(ruby, native)?;
    #[cfg(feature = "grammar")]
    grammar_api::init(ruby, native)?;
    #[cfg(feature = "canon")]
    canon_api::init(ruby, native)?;
    Ok(())
}

#[magnus::init(name = "lutaml_rs_native")]
fn init(ruby: &Ruby) -> Result<(), Error> {
    let module = ruby.define_module("LutamlRs")?;
    module.define_singleton_method("validate_bundle", function!(validate_bundle, 0))?;

    let bundle_identity = module.define_class("BundleIdentity", ruby.class_object())?;
    bundle_identity.undef_default_alloc_func();
    bundle_identity.define_method("id", method!(BundleIdentityHandle::id, 0))?;
    bundle_identity.define_method("version", method!(BundleIdentityHandle::version, 0))?;
    bundle_identity.define_method("checksum", method!(BundleIdentityHandle::checksum, 0))?;
    bundle_identity.define_method("==", method!(BundleIdentityHandle::eq, 1))?;
    bundle_identity.define_method("eql?", method!(BundleIdentityHandle::eq, 1))?;
    bundle_identity.define_method("hash", method!(BundleIdentityHandle::hash_value, 0))?;
    bundle_identity.define_method("to_h", method!(BundleIdentityHandle::to_h, 0))?;
    bundle_identity.define_method("to_s", method!(BundleIdentityHandle::inspect, 0))?;
    bundle_identity.define_method("inspect", method!(BundleIdentityHandle::inspect, 0))?;

    let record = module.define_class("Record", ruby.class_object())?;
    record.undef_default_alloc_func();
    record.define_singleton_method("parse", function!(RubyRecord::parse, 1))?;
    record.define_method("serialize", method!(RubyRecord::serialize, 0))?;

    define_lutaml_native(ruby)?;
    Ok(())
}
