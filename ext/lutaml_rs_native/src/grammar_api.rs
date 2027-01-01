//! Grammar-lens and LML-parse entries (compiled with the `grammar` feature).
//!
//! The bundled builds enable `grammar` (lutaml/lutaml#2139), which turns on
//! `lutaml-rs/grammar` and with it parsanol: `extconf.rb` enables it when
//! the local rustc meets parsanol's 1.86 floor and the release build pins
//! that feature set explicitly; a 1.85 install, an older gem, or a
//! `--no-default-features` build omits this module.

#![allow(clippy::result_large_err)] // the lutaml-rs grammar errors are large by design

use std::collections::BTreeMap;
use std::path::Path;
use std::sync::{Mutex, OnceLock};

use lutaml_rs::grammar::artifact::ArtifactCache;
use lutaml_rs::grammar::constrained::{
    ArtifactIdentity, ConstrainedDecoder as NativeConstrainedDecoder, ConstraintError,
};
use lutaml_rs::grammar::lens::LensError;
use lutaml_rs::grammar::{ArtifactError, GrammarArtifact, GrammarLens as NativeLens};
use lutaml_rs::lml::bounds::{BoundKind, LmlSecurityBounds};
use lutaml_rs::lml::parser::{Diagnostic, LmlParser, LML_ENTRY};
use magnus::{
    function, method, prelude::*, r_hash::ForEach, typed_data::Obj, Error, Integer, Module, RArray,
    RHash, RModule, Ruby, Value,
};

use crate::convert::{
    json_to_ruby, ruby_key_to_string, ruby_string, ruby_string_map, ruby_to_json,
};
use crate::errors::{argument, native_error};

#[derive(Clone)]
struct LmlDefault {
    path: String,
    entry: String,
}

static LML_DEFAULT: OnceLock<Mutex<Option<LmlDefault>>> = OnceLock::new();

fn lml_default() -> &'static Mutex<Option<LmlDefault>> {
    LML_DEFAULT.get_or_init(|| Mutex::new(None))
}

fn check_arity(
    ruby: &Ruby,
    args: &[Value],
    min: usize,
    max: usize,
    name: &str,
) -> Result<(), Error> {
    if args.len() < min || args.len() > max {
        return Err(argument(
            ruby,
            format!(
                "{name}: expected {min}..={max} arguments, got {}",
                args.len()
            ),
        ));
    }
    Ok(())
}

fn required_arg(ruby: &Ruby, args: &[Value], index: usize, label: &str) -> Result<Value, Error> {
    args.get(index)
        .copied()
        .ok_or_else(|| argument(ruby, format!("missing required argument: {label}")))
}

fn optional_arg(args: &[Value], index: usize) -> Option<Value> {
    args.get(index).copied().filter(|value| !value.is_nil())
}

fn artifact_error(ruby: &Ruby, error: &ArtifactError) -> Error {
    native_error(ruby, "ArtifactError", error.to_string())
}

fn diagnostic_error(ruby: &Ruby, diagnostic: &Diagnostic) -> Error {
    native_error(ruby, "ParseError", diagnostic.to_string())
}

fn lens_error(ruby: &Ruby, error: &LensError) -> Error {
    if error.is_parse_failure() {
        return native_error(ruby, "ParseError", error.to_string());
    }
    match error {
        LensError::Artifact(_) => native_error(ruby, "ArtifactError", error.to_string()),
        LensError::Write(_) | LensError::Canonical(_) => argument(ruby, error.to_string()),
        LensError::Spec(_) | LensError::Bounds(_) => {
            native_error(ruby, "ParseError", error.to_string())
        }
    }
}

#[magnus::wrap(class = "Lutaml::Native::SecurityBounds", free_immediately)]
pub(crate) struct SecurityBoundsHandle {
    bounds: LmlSecurityBounds,
}

impl SecurityBoundsHandle {
    fn max_input_bytes(&self) -> u64 {
        self.bounds.max_input_bytes as u64
    }

    fn max_tree_depth(&self) -> u64 {
        self.bounds.max_tree_depth as u64
    }

    fn max_collection_length(&self) -> u64 {
        self.bounds.max_collection_length as u64
    }

    fn max_recursion_depth(&self) -> u64 {
        self.bounds.max_recursion_depth as u64
    }

    fn max_nodes(&self) -> u64 {
        self.bounds.max_nodes as u64
    }

    fn eq(&self, other: Value) -> bool {
        match Obj::<Self>::try_convert(other) {
            Ok(other) => self.bounds == other.bounds,
            Err(_) => false,
        }
    }

    fn hash_value(ruby: &Ruby, this: &Self) -> Result<Integer, Error> {
        let fields = ruby.ary_new_capa(6);
        fields.push(ruby.to_symbol("SecurityBounds"))?;
        for value in [
            this.max_input_bytes(),
            this.max_tree_depth(),
            this.max_collection_length(),
            this.max_recursion_depth(),
            this.max_nodes(),
        ] {
            fields.push(ruby.integer_from_u64(value))?;
        }
        fields.funcall("hash", ())
    }

    fn to_h(ruby: &Ruby, this: &Self) -> Result<RHash, Error> {
        let hash = ruby.hash_new();
        for (key, value) in this.bounds.all_entries() {
            let integer = ruby.integer_from_u64(value as u64);
            hash.aset(ruby.to_symbol(key), integer)?;
        }
        Ok(hash)
    }

    fn inspect(&self) -> String {
        format!(
            "#<Lutaml::Native::SecurityBounds max_input_bytes={} max_tree_depth={} max_collection_length={} max_recursion_depth={} max_nodes={}>",
            self.max_input_bytes(),
            self.max_tree_depth(),
            self.max_collection_length(),
            self.max_recursion_depth(),
            self.max_nodes()
        )
    }
}

fn bounds_to_ruby(ruby: &Ruby, bounds: &LmlSecurityBounds) -> Obj<SecurityBoundsHandle> {
    ruby.obj_wrap(SecurityBoundsHandle {
        bounds: bounds.clone(),
    })
}

fn ruby_bounds(ruby: &Ruby, value: Option<Value>) -> Result<Option<LmlSecurityBounds>, Error> {
    let Some(value) = value.filter(|value| !value.is_nil()) else {
        return Ok(None);
    };
    if let Ok(bounds) = Obj::<SecurityBoundsHandle>::try_convert(value) {
        return Ok(Some(bounds.bounds.clone()));
    }
    let Some(hash) = RHash::from_value(value) else {
        return Err(argument(ruby, "bounds must be a SecurityBounds or Hash"));
    };
    let mut bounds = LmlSecurityBounds::default();
    hash.foreach(|key: Value, item: Value| -> Result<ForEach, Error> {
        let key = ruby_key_to_string(ruby, key)?;
        let Some(kind) = BoundKind::from_key(&key) else {
            return Err(argument(ruby, format!("unknown security bound {key:?}")));
        };
        let Some(integer) = Integer::from_value(item) else {
            return Err(argument(
                ruby,
                format!("security bound {key:?} must be a non-negative Integer"),
            ));
        };
        let value = integer
            .to_u64()
            .map_err(|_| argument(ruby, format!("security bound {key:?} must be non-negative")))?;
        bounds.set(kind, usize::try_from(value).unwrap_or(usize::MAX));
        Ok(ForEach::Continue)
    })?;
    Ok(Some(bounds))
}

fn optional_string(ruby: &Ruby, value: Option<&str>) -> Value {
    match value {
        Some(text) => ruby.str_new(text).as_value(),
        None => ruby.qnil().as_value(),
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
struct OwnedArtifactIdentity {
    source_hash: String,
    semantics_hash: String,
    checksum: Option<String>,
    grammar_name: Option<String>,
    version: Option<String>,
    entry_names: Vec<String>,
    packed: bool,
    entry: Option<String>,
    path: Option<String>,
    detailed: bool,
}

impl OwnedArtifactIdentity {
    fn core_eq(&self, other: &Self) -> bool {
        self.source_hash == other.source_hash
            && self.semantics_hash == other.semantics_hash
            && self.checksum == other.checksum
    }
}

#[magnus::wrap(class = "Lutaml::Native::ArtifactIdentity", free_immediately)]
pub(crate) struct ArtifactIdentityHandle {
    identity: OwnedArtifactIdentity,
}

impl ArtifactIdentityHandle {
    fn source_hash(&self) -> &str {
        &self.identity.source_hash
    }

    fn semantics_hash(&self) -> &str {
        &self.identity.semantics_hash
    }

    fn checksum(ruby: &Ruby, this: &Self) -> Value {
        optional_string(ruby, this.identity.checksum.as_deref())
    }

    fn grammar_name(ruby: &Ruby, this: &Self) -> Value {
        optional_string(ruby, this.identity.grammar_name.as_deref())
    }

    fn version(ruby: &Ruby, this: &Self) -> Value {
        optional_string(ruby, this.identity.version.as_deref())
    }

    fn entry_names(ruby: &Ruby, this: &Self) -> Result<RArray, Error> {
        let names = ruby.ary_new_capa(this.identity.entry_names.len());
        for name in &this.identity.entry_names {
            names.push(ruby.str_new(name))?;
        }
        Ok(names)
    }

    fn packed(&self) -> bool {
        self.identity.packed
    }

    fn entry(ruby: &Ruby, this: &Self) -> Value {
        optional_string(ruby, this.identity.entry.as_deref())
    }

    fn path(ruby: &Ruby, this: &Self) -> Value {
        optional_string(ruby, this.identity.path.as_deref())
    }

    fn eq(&self, other: Value) -> bool {
        match Obj::<Self>::try_convert(other) {
            Ok(other) => self.identity.core_eq(&other.identity),
            Err(_) => false,
        }
    }

    fn hash_value(ruby: &Ruby, this: &Self) -> Result<Integer, Error> {
        let fields = ruby.ary_new_capa(4);
        fields.push(ruby.to_symbol("ArtifactIdentity"))?;
        fields.push(this.source_hash())?;
        fields.push(this.semantics_hash())?;
        fields.push(Self::checksum(ruby, this))?;
        fields.funcall("hash", ())
    }

    fn to_h(ruby: &Ruby, this: &Self) -> Result<RHash, Error> {
        let identity = ruby.hash_new();
        identity.aset(ruby.to_symbol("source_hash"), this.source_hash())?;
        identity.aset(ruby.to_symbol("semantics_hash"), this.semantics_hash())?;
        identity.aset(ruby.to_symbol("checksum"), Self::checksum(ruby, this))?;
        if this.identity.detailed {
            identity.aset(
                ruby.to_symbol("grammar_name"),
                Self::grammar_name(ruby, this),
            )?;
            identity.aset(ruby.to_symbol("version"), Self::version(ruby, this))?;
            identity.aset(
                ruby.to_symbol("entry_names"),
                Self::entry_names(ruby, this)?,
            )?;
            identity.aset(ruby.to_symbol("packed"), this.identity.packed)?;
            if let Some(entry) = &this.identity.entry {
                identity.aset(ruby.to_symbol("entry"), entry.as_str())?;
            }
            if let Some(path) = &this.identity.path {
                identity.aset(ruby.to_symbol("path"), path.as_str())?;
            }
        }
        Ok(identity)
    }

    fn inspect(&self) -> String {
        let identity = &self.identity;
        if identity.detailed {
            format!(
                "#<Lutaml::Native::ArtifactIdentity source_hash={:?} semantics_hash={:?} checksum={:?} grammar_name={:?} version={:?} entries={:?} packed={}>",
                identity.source_hash,
                identity.semantics_hash,
                identity.checksum,
                identity.grammar_name,
                identity.version,
                identity.entry_names,
                identity.packed
            )
        } else {
            format!(
                "#<Lutaml::Native::ArtifactIdentity source_hash={:?} semantics_hash={:?} checksum={:?}>",
                identity.source_hash, identity.semantics_hash, identity.checksum
            )
        }
    }
}

fn artifact_identity(
    ruby: &Ruby,
    artifact: &GrammarArtifact,
    entry: Option<&str>,
) -> Obj<ArtifactIdentityHandle> {
    let identity = OwnedArtifactIdentity {
        source_hash: artifact.source_hash().to_owned(),
        semantics_hash: artifact.semantics_hash().to_owned(),
        checksum: artifact.checksum().map(str::to_owned),
        grammar_name: artifact.grammar_name().map(str::to_owned),
        version: artifact.version().map(str::to_owned),
        entry_names: artifact
            .entry_names()
            .into_iter()
            .map(str::to_owned)
            .collect(),
        packed: artifact.is_packed(),
        entry: entry.map(str::to_owned),
        path: artifact
            .path()
            .map(|path| path.to_string_lossy().into_owned()),
        detailed: true,
    };
    ruby.obj_wrap(ArtifactIdentityHandle { identity })
}

fn constrained_identity_handle(
    ruby: &Ruby,
    identity: &ArtifactIdentity,
) -> Obj<ArtifactIdentityHandle> {
    ruby.obj_wrap(ArtifactIdentityHandle {
        identity: OwnedArtifactIdentity {
            source_hash: identity.source_hash.clone(),
            semantics_hash: identity.semantics_hash.clone(),
            checksum: identity.checksum.clone(),
            grammar_name: None,
            version: None,
            entry_names: Vec::new(),
            packed: false,
            entry: None,
            path: None,
            detailed: false,
        },
    })
}

/// `Lutaml::Native::GrammarLens` — a verified artifact + entry + templates.
#[magnus::wrap(class = "Lutaml::Native::GrammarLens", free_immediately)]
pub(crate) struct GrammarLensHandle {
    lens: NativeLens,
}

impl GrammarLensHandle {
    pub(crate) fn load(ruby: &Ruby, args: &[Value]) -> Result<Obj<Self>, Error> {
        load_lens_handle(ruby, args)
    }

    pub(crate) fn parse_and_bind(ruby: &Ruby, this: &Self, input: Value) -> Result<Value, Error> {
        let input = ruby_string(ruby, input, "lens input")?;
        let bound = crate::run_pure(|| this.lens.parse_and_bind(&input))
            .map_err(|error| lens_error(ruby, &error))?;
        json_to_ruby(ruby, &bound)
    }

    pub(crate) fn parse_shape(ruby: &Ruby, this: &Self, input: Value) -> Result<Value, Error> {
        let input = ruby_string(ruby, input, "lens input")?;
        let shape = crate::run_pure(|| this.lens.parse_shape(&input))
            .map_err(|error| lens_error(ruby, &error))?;
        json_to_ruby(ruby, &shape)
    }

    pub(crate) fn write(ruby: &Ruby, this: &Self, values: Value) -> Result<String, Error> {
        let json = ruby_to_json(ruby, values)?;
        crate::run_pure(|| this.lens.write(&json)).map_err(|error| lens_error(ruby, &error))
    }

    pub(crate) fn render(
        ruby: &Ruby,
        this: &Self,
        input: Value,
        variant: Value,
    ) -> Result<String, Error> {
        let input = ruby_string(ruby, input, "lens input")?;
        let variant = ruby_string(ruby, variant, "render variant")?;
        crate::run_pure(|| this.lens.render_string(&input, &variant))
            .map_err(|error| lens_error(ruby, &error))
    }

    pub(crate) fn derive(
        ruby: &Ruby,
        this: &Self,
        input: Value,
        name: Value,
    ) -> Result<String, Error> {
        let input = ruby_string(ruby, input, "lens input")?;
        let name = ruby_string(ruby, name, "derive name")?;
        crate::run_pure(|| this.lens.derive_string(&input, &name))
            .map_err(|error| lens_error(ruby, &error))
    }

    pub(crate) fn format(&self) -> String {
        self.lens.format().to_owned()
    }

    pub(crate) fn entry(&self) -> String {
        self.lens.entry().to_owned()
    }

    pub(crate) fn source_hash(&self) -> String {
        self.lens.artifact().source_hash().to_owned()
    }

    pub(crate) fn semantics_hash(&self) -> String {
        self.lens.artifact().semantics_hash().to_owned()
    }

    pub(crate) fn checksum(&self) -> Option<String> {
        self.lens.artifact().checksum().map(str::to_owned)
    }

    pub(crate) fn grammar_name(&self) -> Option<String> {
        self.lens.artifact().grammar_name().map(str::to_owned)
    }

    pub(crate) fn version(&self) -> Option<String> {
        self.lens.artifact().version().map(str::to_owned)
    }

    pub(crate) fn entry_names(&self) -> Vec<String> {
        self.lens
            .artifact()
            .entry_names()
            .into_iter()
            .map(str::to_owned)
            .collect()
    }

    pub(crate) fn writer_available(&self) -> bool {
        self.lens.writer_available()
    }

    pub(crate) fn bounds(ruby: &Ruby, this: &Self) -> Value {
        bounds_to_ruby(ruby, this.lens.bounds()).as_value()
    }
}

fn build_lens(
    ruby: &Ruby,
    path_value: Value,
    entry_value: Value,
    templates: BTreeMap<String, String>,
    format: Option<String>,
    bounds: Option<Value>,
) -> Result<Obj<GrammarLensHandle>, Error> {
    let path = ruby_string(ruby, path_value, "artifact path")?;
    let entry = ruby_string(ruby, entry_value, "entry")?;
    let artifact = crate::run_pure(|| ArtifactCache::global().load_path(&path))
        .map_err(|error| artifact_error(ruby, &error))?;
    if !artifact.entry_names().contains(&entry.as_str()) {
        return Err(argument(
            ruby,
            format!(
                "artifact does not define entry {entry:?}; entries: {:?}",
                artifact.entry_names()
            ),
        ));
    }
    let format = format.unwrap_or_else(|| artifact.grammar_name().unwrap_or("grammar").to_owned());
    let mut lens = NativeLens::new(format, artifact, entry, templates);
    if let Some(bounds) = ruby_bounds(ruby, bounds)? {
        lens = lens.with_bounds(bounds);
    }
    Ok(ruby.obj_wrap(GrammarLensHandle { lens }))
}

fn load_lens_handle(ruby: &Ruby, args: &[Value]) -> Result<Obj<GrammarLensHandle>, Error> {
    check_arity(ruby, args, 2, 5, "load_lens")?;
    let path_value = required_arg(ruby, args, 0, "artifact path")?;
    let entry_value = required_arg(ruby, args, 1, "entry")?;
    let templates = match optional_arg(args, 2) {
        Some(value) => ruby_string_map(ruby, value, "templates")?,
        None => BTreeMap::new(),
    };
    let format = match optional_arg(args, 3) {
        Some(value) => Some(ruby_string(ruby, value, "format")?),
        None => None,
    };
    let bounds = optional_arg(args, 4);
    build_lens(ruby, path_value, entry_value, templates, format, bounds)
}

pub(crate) fn verify_artifact(ruby: &Ruby, path_value: Value) -> Result<Value, Error> {
    let path = ruby_string(ruby, path_value, "artifact path")?;
    let artifact = crate::run_pure(|| ArtifactCache::global().load_path(&path))
        .map_err(|error| artifact_error(ruby, &error))?;
    Ok(artifact_identity(ruby, &artifact, None).as_value())
}

pub(crate) fn load_lml_artifact(ruby: &Ruby, args: &[Value]) -> Result<Value, Error> {
    check_arity(ruby, args, 1, 2, "load_lml_artifact")?;
    let path_value = required_arg(ruby, args, 0, "artifact path")?;
    let path = ruby_string(ruby, path_value, "artifact path")?;
    let entry = match optional_arg(args, 1) {
        Some(value) => ruby_string(ruby, value, "entry")?,
        None => LML_ENTRY.to_owned(),
    };
    let artifact = crate::run_pure(|| ArtifactCache::global().load_path(&path))
        .map_err(|error| artifact_error(ruby, &error))?;
    if !artifact.entry_names().contains(&entry.as_str()) {
        return Err(argument(
            ruby,
            format!(
                "LML artifact does not define entry {entry:?}; entries: {:?}",
                artifact.entry_names()
            ),
        ));
    }
    {
        let mut guard = lml_default()
            .lock()
            .map_err(|_| argument(ruby, "LML artifact configuration lock is poisoned"))?;
        *guard = Some(LmlDefault {
            path: path.clone(),
            entry: entry.clone(),
        });
    }
    Ok(artifact_identity(ruby, &artifact, Some(&entry)).as_value())
}

pub(crate) fn parse_lml(ruby: &Ruby, args: &[Value]) -> Result<Value, Error> {
    check_arity(ruby, args, 1, 4, "parse_lml")?;
    let source = ruby_string(
        ruby,
        required_arg(ruby, args, 0, "LML source or path")?,
        "LML source or path",
    )?;
    let explicit_path = match optional_arg(args, 1) {
        Some(value) => Some(ruby_string(ruby, value, "artifact path")?),
        None => None,
    };
    let explicit_entry = match optional_arg(args, 2) {
        Some(value) => Some(ruby_string(ruby, value, "entry")?),
        None => None,
    };
    let explicit_bounds = ruby_bounds(ruby, optional_arg(args, 3))?;
    let (artifact_path, entry) = match explicit_path {
        Some(path) => {
            let entry = explicit_entry.unwrap_or_else(|| {
                lml_default()
                    .lock()
                    .ok()
                    .and_then(|guard| guard.as_ref().cloned())
                    .filter(|default| default.path == path)
                    .map(|default| default.entry)
                    .unwrap_or_else(|| LML_ENTRY.to_owned())
            });
            (path, entry)
        }
        None => {
            let default = lml_default()
                .lock()
                .map_err(|_| argument(ruby, "LML artifact configuration lock is poisoned"))?
                .clone()
                .ok_or_else(|| {
                    argument(
                        ruby,
                        "no LML artifact configured; call Lutaml::Native.load_lml_artifact(path) first or pass the artifact path",
                    )
                })?;
            (default.path, explicit_entry.unwrap_or(default.entry))
        }
    };
    let artifact = crate::run_pure(|| ArtifactCache::global().load_path(&artifact_path))
        .map_err(|error| artifact_error(ruby, &error))?;
    if !artifact.entry_names().contains(&entry.as_str()) {
        return Err(argument(
            ruby,
            format!(
                "LML artifact does not define entry {entry:?}; entries: {:?}",
                artifact.entry_names()
            ),
        ));
    }
    let mut parser = LmlParser::with_entry(artifact, entry);
    if let Some(bounds) = explicit_bounds {
        parser = parser.with_bounds(bounds);
    }
    let is_path = Path::new(&source).is_file();
    let parsed = crate::run_pure(|| {
        if is_path {
            parser.parse_path(&source)
        } else {
            parser.parse_file(&source, None::<String>)
        }
    })
    .map_err(|diagnostic| diagnostic_error(ruby, &diagnostic))?;
    json_to_ruby(ruby, &parsed)
}

pub(crate) fn load_lens(ruby: &Ruby, args: &[Value]) -> Result<Obj<GrammarLensHandle>, Error> {
    load_lens_handle(ruby, args)
}

pub(crate) fn lens_parse_and_bind(
    ruby: &Ruby,
    artifact_path: Value,
    entry: Value,
    input: Value,
) -> Result<Value, Error> {
    let lens = build_lens(ruby, artifact_path, entry, BTreeMap::new(), None, None)?;
    GrammarLensHandle::parse_and_bind(ruby, &lens, input)
}

pub(crate) fn lens_write(ruby: &Ruby, args: &[Value]) -> Result<String, Error> {
    check_arity(ruby, args, 3, 4, "lens_write")?;
    let path = required_arg(ruby, args, 0, "artifact path")?;
    let entry = required_arg(ruby, args, 1, "entry")?;
    let values = required_arg(ruby, args, 2, "values")?;
    let templates = match optional_arg(args, 3) {
        Some(value) => ruby_string_map(ruby, value, "templates")?,
        None => BTreeMap::new(),
    };
    let lens = build_lens(ruby, path, entry, templates, None, None)?;
    GrammarLensHandle::write(ruby, &lens, values)
}

pub(crate) fn lens_render(
    ruby: &Ruby,
    artifact_path: Value,
    entry: Value,
    input: Value,
    variant: Value,
) -> Result<String, Error> {
    let lens = build_lens(ruby, artifact_path, entry, BTreeMap::new(), None, None)?;
    GrammarLensHandle::render(ruby, &lens, input, variant)
}

fn constraint_error(ruby: &Ruby, error: &ConstraintError) -> Error {
    match error {
        ConstraintError::UnknownEntry { .. } => argument(ruby, error.to_string()),
        ConstraintError::Oracle(_) | ConstraintError::Bounds(_) => {
            native_error(ruby, "ParseError", error.to_string())
        }
        _ => native_error(ruby, "ArtifactError", error.to_string()),
    }
}

fn ruby_string_list(ruby: &Ruby, value: Value, label: &str) -> Result<Vec<String>, Error> {
    let json = ruby_to_json(ruby, value)?;
    serde_json::from_value(json)
        .map_err(|_| argument(ruby, format!("{label} must be an Array of Strings")))
}

fn required_cap(ruby: &Ruby, value: Value) -> Result<usize, Error> {
    let integer =
        Integer::from_value(value).ok_or_else(|| argument(ruby, "cap must be an Integer"))?;
    let raw = integer
        .to_i64()
        .map_err(|_| argument(ruby, "cap is out of range"))?;
    usize::try_from(raw).map_err(|_| argument(ruby, "cap must be non-negative"))
}

/// `Lutaml::Native::ConstrainedDecoder` — grammar-constrained generation
/// over one verified PARG artifact entry.
#[magnus::wrap(class = "Lutaml::Native::ConstrainedDecoder", free_immediately)]
pub(crate) struct ConstrainedDecoderHandle {
    decoder: NativeConstrainedDecoder,
}

impl ConstrainedDecoderHandle {
    pub(crate) fn load(ruby: &Ruby, args: &[Value]) -> Result<Obj<Self>, Error> {
        check_arity(ruby, args, 2, 3, "ConstrainedDecoder.load")?;
        let path = ruby_string(
            ruby,
            required_arg(ruby, args, 0, "artifact path")?,
            "artifact path",
        )?;
        let entry = ruby_string(ruby, required_arg(ruby, args, 1, "entry")?, "entry")?;
        let artifact = crate::run_pure(|| ArtifactCache::global().load_path(&path))
            .map_err(|error| artifact_error(ruby, &error))?;
        let decoder = match optional_arg(args, 2) {
            Some(value) => {
                let identity = match Obj::<ArtifactIdentityHandle>::try_convert(value) {
                    Ok(identity) => ArtifactIdentity {
                        source_hash: identity.identity.source_hash.clone(),
                        semantics_hash: identity.identity.semantics_hash.clone(),
                        checksum: identity.identity.checksum.clone(),
                    },
                    Err(_) => {
                        let json = ruby_to_json(ruby, value)?;
                        serde_json::from_value(json).map_err(|_| {
                            argument(
                                ruby,
                                "expected identity must be an ArtifactIdentity or a Hash with source_hash and semantics_hash",
                            )
                        })?
                    }
                };
                crate::run_pure(|| {
                    NativeConstrainedDecoder::with_identity(artifact, &entry, &identity)
                })
            }
            None => crate::run_pure(|| NativeConstrainedDecoder::new(artifact, &entry)),
        }
        .map_err(|error| constraint_error(ruby, &error))?;
        Ok(ruby.obj_wrap(ConstrainedDecoderHandle { decoder }))
    }

    pub(crate) fn descriptor(ruby: &Ruby, this: &Self) -> Result<Value, Error> {
        json_to_ruby(ruby, &this.decoder.descriptor().to_value())
    }

    pub(crate) fn state(ruby: &Ruby, this: &Self, prefix: Value) -> Result<Value, Error> {
        let prefix = ruby_string(ruby, prefix, "prefix")?;
        let state = crate::run_pure(|| this.decoder.state(&prefix))
            .map_err(|error| constraint_error(ruby, &error))?;
        let value =
            serde_json::to_value(&state).map_err(|error| argument(ruby, error.to_string()))?;
        json_to_ruby(ruby, &value)
    }

    pub(crate) fn allowed_tokens(
        ruby: &Ruby,
        this: &Self,
        prefix: Value,
        vocabulary: Value,
    ) -> Result<Value, Error> {
        let prefix = ruby_string(ruby, prefix, "prefix")?;
        let vocabulary = ruby_string_list(ruby, vocabulary, "vocabulary")?;
        let allowed = crate::run_pure(|| this.decoder.allowed_tokens(&prefix, &vocabulary))
            .map_err(|error| constraint_error(ruby, &error))?;
        let value =
            serde_json::to_value(&allowed).map_err(|error| argument(ruby, error.to_string()))?;
        json_to_ruby(ruby, &value)
    }

    pub(crate) fn generate(ruby: &Ruby, this: &Self, args: &[Value]) -> Result<Value, Error> {
        check_arity(ruby, args, 2, 2, "ConstrainedDecoder#generate")?;
        let vocabulary = ruby_string_list(ruby, args[0], "vocabulary")?;
        let cap = required_cap(ruby, args[1])?;
        let generated = crate::run_pure(|| this.decoder.generate(&vocabulary, cap))
            .map_err(|error| constraint_error(ruby, &error))?;
        let value =
            serde_json::to_value(&generated).map_err(|error| argument(ruby, error.to_string()))?;
        json_to_ruby(ruby, &value)
    }

    pub(crate) fn generate_from(ruby: &Ruby, this: &Self, args: &[Value]) -> Result<Value, Error> {
        check_arity(ruby, args, 3, 3, "ConstrainedDecoder#generate_from")?;
        let prefix = ruby_string(ruby, args[0], "prefix")?;
        let vocabulary = ruby_string_list(ruby, args[1], "vocabulary")?;
        let cap = required_cap(ruby, args[2])?;
        let generated = crate::run_pure(|| this.decoder.generate_from(&prefix, &vocabulary, cap))
            .map_err(|error| constraint_error(ruby, &error))?;
        let value =
            serde_json::to_value(&generated).map_err(|error| argument(ruby, error.to_string()))?;
        json_to_ruby(ruby, &value)
    }

    pub(crate) fn entry(&self) -> String {
        self.decoder.entry().to_owned()
    }

    pub(crate) fn source_hash(&self) -> String {
        self.decoder.descriptor().source_hash.clone()
    }

    pub(crate) fn semantics_hash(&self) -> String {
        self.decoder.descriptor().semantics_hash.clone()
    }

    pub(crate) fn identity(ruby: &Ruby, this: &Self) -> Value {
        constrained_identity_handle(ruby, &this.decoder.identity()).as_value()
    }
}

fn default_security_bounds(ruby: &Ruby) -> Value {
    bounds_to_ruby(ruby, &LmlSecurityBounds::default()).as_value()
}

pub(crate) fn init(ruby: &Ruby, native: RModule) -> Result<(), Error> {
    let bounds = native.define_class("SecurityBounds", ruby.class_object())?;
    bounds.undef_default_alloc_func();
    bounds.define_method(
        "max_input_bytes",
        method!(SecurityBoundsHandle::max_input_bytes, 0),
    )?;
    bounds.define_method(
        "max_tree_depth",
        method!(SecurityBoundsHandle::max_tree_depth, 0),
    )?;
    bounds.define_method(
        "max_collection_length",
        method!(SecurityBoundsHandle::max_collection_length, 0),
    )?;
    bounds.define_method(
        "max_recursion_depth",
        method!(SecurityBoundsHandle::max_recursion_depth, 0),
    )?;
    bounds.define_method("max_nodes", method!(SecurityBoundsHandle::max_nodes, 0))?;
    bounds.define_method("==", method!(SecurityBoundsHandle::eq, 1))?;
    bounds.define_method("eql?", method!(SecurityBoundsHandle::eq, 1))?;
    bounds.define_method("hash", method!(SecurityBoundsHandle::hash_value, 0))?;
    bounds.define_method("to_h", method!(SecurityBoundsHandle::to_h, 0))?;
    bounds.define_method("to_s", method!(SecurityBoundsHandle::inspect, 0))?;
    bounds.define_method("inspect", method!(SecurityBoundsHandle::inspect, 0))?;

    let identity = native.define_class("ArtifactIdentity", ruby.class_object())?;
    identity.undef_default_alloc_func();
    identity.define_method(
        "source_hash",
        method!(ArtifactIdentityHandle::source_hash, 0),
    )?;
    identity.define_method(
        "semantics_hash",
        method!(ArtifactIdentityHandle::semantics_hash, 0),
    )?;
    identity.define_method("checksum", method!(ArtifactIdentityHandle::checksum, 0))?;
    identity.define_method(
        "grammar_name",
        method!(ArtifactIdentityHandle::grammar_name, 0),
    )?;
    identity.define_method("version", method!(ArtifactIdentityHandle::version, 0))?;
    identity.define_method(
        "entry_names",
        method!(ArtifactIdentityHandle::entry_names, 0),
    )?;
    identity.define_method("packed?", method!(ArtifactIdentityHandle::packed, 0))?;
    identity.define_method("packed", method!(ArtifactIdentityHandle::packed, 0))?;
    identity.define_method("entry", method!(ArtifactIdentityHandle::entry, 0))?;
    identity.define_method("path", method!(ArtifactIdentityHandle::path, 0))?;
    identity.define_method("==", method!(ArtifactIdentityHandle::eq, 1))?;
    identity.define_method("eql?", method!(ArtifactIdentityHandle::eq, 1))?;
    identity.define_method("hash", method!(ArtifactIdentityHandle::hash_value, 0))?;
    identity.define_method("to_h", method!(ArtifactIdentityHandle::to_h, 0))?;
    identity.define_method("to_s", method!(ArtifactIdentityHandle::inspect, 0))?;
    identity.define_method("inspect", method!(ArtifactIdentityHandle::inspect, 0))?;

    native.define_singleton_method("verify_artifact", function!(verify_artifact, 1))?;
    native.define_singleton_method(
        "default_security_bounds",
        function!(default_security_bounds, 0),
    )?;
    native.define_singleton_method("load_lml_artifact", function!(load_lml_artifact, -1))?;
    native.define_singleton_method("parse_lml", function!(parse_lml, -1))?;
    native.define_singleton_method("load_lens", function!(load_lens, -1))?;
    native.define_singleton_method("lens_parse_and_bind", function!(lens_parse_and_bind, 3))?;
    native.define_singleton_method("lens_write", function!(lens_write, -1))?;
    native.define_singleton_method("lens_render", function!(lens_render, 4))?;

    let class = native.define_class("GrammarLens", ruby.class_object())?;
    class.undef_default_alloc_func();
    class.define_singleton_method("load", function!(GrammarLensHandle::load, -1))?;
    class.define_method(
        "parse_and_bind",
        method!(GrammarLensHandle::parse_and_bind, 1),
    )?;
    class.define_method("parse_shape", method!(GrammarLensHandle::parse_shape, 1))?;
    class.define_method("write", method!(GrammarLensHandle::write, 1))?;
    class.define_method("render", method!(GrammarLensHandle::render, 2))?;
    class.define_method("derive", method!(GrammarLensHandle::derive, 2))?;
    class.define_method("format", method!(GrammarLensHandle::format, 0))?;
    class.define_method("entry", method!(GrammarLensHandle::entry, 0))?;
    class.define_method("source_hash", method!(GrammarLensHandle::source_hash, 0))?;
    class.define_method(
        "semantics_hash",
        method!(GrammarLensHandle::semantics_hash, 0),
    )?;
    class.define_method("checksum", method!(GrammarLensHandle::checksum, 0))?;
    class.define_method("grammar_name", method!(GrammarLensHandle::grammar_name, 0))?;
    class.define_method("version", method!(GrammarLensHandle::version, 0))?;
    class.define_method("entry_names", method!(GrammarLensHandle::entry_names, 0))?;
    class.define_method(
        "writer_available?",
        method!(GrammarLensHandle::writer_available, 0),
    )?;

    let constrained = native.define_class("ConstrainedDecoder", ruby.class_object())?;
    constrained.undef_default_alloc_func();
    constrained.define_singleton_method("load", function!(ConstrainedDecoderHandle::load, -1))?;
    constrained.define_method(
        "descriptor",
        method!(ConstrainedDecoderHandle::descriptor, 0),
    )?;
    constrained.define_method("state", method!(ConstrainedDecoderHandle::state, 1))?;
    constrained.define_method(
        "allowed_tokens",
        method!(ConstrainedDecoderHandle::allowed_tokens, 2),
    )?;
    constrained.define_method("generate", method!(ConstrainedDecoderHandle::generate, -1))?;
    constrained.define_method(
        "generate_from",
        method!(ConstrainedDecoderHandle::generate_from, -1),
    )?;
    constrained.define_method("entry", method!(ConstrainedDecoderHandle::entry, 0))?;
    constrained.define_method(
        "source_hash",
        method!(ConstrainedDecoderHandle::source_hash, 0),
    )?;
    constrained.define_method(
        "semantics_hash",
        method!(ConstrainedDecoderHandle::semantics_hash, 0),
    )?;
    constrained.define_method("identity", method!(ConstrainedDecoderHandle::identity, 0))?;
    class.define_method("bounds", method!(GrammarLensHandle::bounds, 0))?;
    Ok(())
}
