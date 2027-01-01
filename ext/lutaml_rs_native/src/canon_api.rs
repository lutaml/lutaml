//! Canonical-equivalence entries over canon-rs (compiled with the `canon`
//! feature).
//!
//! The bundled extension enables `canon` by default (lutaml/lutaml#2139),
//! which turns on `lutaml-rs/canon` and exposes the same canonical forms,
//! digests, equivalence oracle and structured diff as the Rust
//! `lutaml_rs::canon` module and the Python/WASM surfaces; a build with
//! `--no-default-features` omits this module.

use lutaml_rs::canon::{self, CanonError, Format};
use magnus::typed_data::Obj;
use magnus::{function, method, prelude::*, Error, Integer, RArray, RHash, RModule, Ruby, Value};

use crate::convert::ruby_string;
use crate::errors::argument;

fn canon_error(ruby: &Ruby, error: CanonError) -> Error {
    argument(ruby, error.to_string())
}

fn format_arg(ruby: &Ruby, value: Value, label: &str) -> Result<Format, Error> {
    let text = ruby_string(ruby, value, label)?;
    Format::from_name(&text).map_err(|error| canon_error(ruby, error))
}

fn profile_arg(ruby: &Ruby, value: Value) -> Result<canon::Profile, Error> {
    let text = ruby_string(ruby, value, "profile")?;
    canon::parse_profile(&text).map_err(|error| canon_error(ruby, error))
}

pub(crate) fn canonical_form(ruby: &Ruby, format: Value, input: Value) -> Result<String, Error> {
    let format = format_arg(ruby, format, "format")?;
    let input = ruby_string(ruby, input, "input")?;
    canon::canonical_form(format, &input).map_err(|error| canon_error(ruby, error))
}

pub(crate) fn canonical_digest(ruby: &Ruby, format: Value, input: Value) -> Result<String, Error> {
    let format = format_arg(ruby, format, "format")?;
    let input = ruby_string(ruby, input, "input")?;
    canon::canonical_digest(format, &input).map_err(|error| canon_error(ruby, error))
}

pub(crate) fn canonical_equivalent(
    ruby: &Ruby,
    format: Value,
    first: Value,
    second: Value,
) -> Result<bool, Error> {
    let format = format_arg(ruby, format, "format")?;
    let first = ruby_string(ruby, first, "first")?;
    let second = ruby_string(ruby, second, "second")?;
    canon::equivalent(format, &first, &second).map_err(|error| canon_error(ruby, error))
}

pub(crate) fn canonical_equivalent_with_profile(
    ruby: &Ruby,
    format: Value,
    first: Value,
    second: Value,
    profile: Value,
) -> Result<bool, Error> {
    let format = format_arg(ruby, format, "format")?;
    let first = ruby_string(ruby, first, "first")?;
    let second = ruby_string(ruby, second, "second")?;
    let profile = profile_arg(ruby, profile)?;
    canon::equivalent_with_profile(format, &first, &second, profile)
        .map_err(|error| canon_error(ruby, error))
}

#[derive(Clone, Debug, PartialEq, Eq)]
struct OwnedCanonicalDifference {
    path: String,
    dimension: String,
    code: String,
    reason: String,
    normative: bool,
}

#[magnus::wrap(class = "Lutaml::Native::CanonicalDifference", free_immediately)]
struct CanonicalDifferenceHandle {
    difference: OwnedCanonicalDifference,
}

impl CanonicalDifferenceHandle {
    fn path(&self) -> &str {
        &self.difference.path
    }

    fn dimension(&self) -> &str {
        &self.difference.dimension
    }

    fn code(&self) -> &str {
        &self.difference.code
    }

    fn reason(&self) -> &str {
        &self.difference.reason
    }

    fn normative(&self) -> bool {
        self.difference.normative
    }

    fn eq(&self, other: Value) -> bool {
        match Obj::<Self>::try_convert(other) {
            Ok(other) => self.difference == other.difference,
            Err(_) => false,
        }
    }

    fn hash_value(ruby: &Ruby, this: &Self) -> Result<Integer, Error> {
        let fields = ruby.ary_new_capa(6);
        fields.push(ruby.to_symbol("CanonicalDifference"))?;
        fields.push(this.path())?;
        fields.push(this.dimension())?;
        fields.push(this.code())?;
        fields.push(this.reason())?;
        fields.push(this.normative())?;
        fields.funcall("hash", ())
    }

    fn to_h(ruby: &Ruby, this: &Self) -> Result<RHash, Error> {
        let hash = ruby.hash_new();
        hash.aset(ruby.to_symbol("path"), this.path())?;
        hash.aset(ruby.to_symbol("dimension"), this.dimension())?;
        hash.aset(ruby.to_symbol("code"), this.code())?;
        hash.aset(ruby.to_symbol("reason"), this.reason())?;
        hash.aset(ruby.to_symbol("normative"), this.normative())?;
        Ok(hash)
    }

    fn inspect(&self) -> String {
        format!(
            "#<Lutaml::Native::CanonicalDifference path={:?} dimension={:?} code={:?} normative={}>",
            self.difference.path,
            self.difference.dimension,
            self.difference.code,
            self.difference.normative
        )
    }
}

#[magnus::wrap(class = "Lutaml::Native::CanonicalDiff", free_immediately)]
struct CanonicalDiffHandle {
    format: String,
    profile: String,
    equivalent: bool,
    differences: Vec<OwnedCanonicalDifference>,
}

impl CanonicalDiffHandle {
    fn format(&self) -> &str {
        &self.format
    }

    fn profile(&self) -> &str {
        &self.profile
    }

    fn equivalent(&self) -> bool {
        self.equivalent
    }

    fn differences(ruby: &Ruby, this: &Self) -> RArray {
        let array = ruby.ary_new_capa(this.differences.len());
        for difference in &this.differences {
            let wrapped = ruby.obj_wrap(CanonicalDifferenceHandle {
                difference: difference.clone(),
            });
            let _ = array.push(wrapped);
        }
        array
    }

    fn eq(&self, other: Value) -> bool {
        match Obj::<Self>::try_convert(other) {
            Ok(other) => {
                self.format == other.format
                    && self.profile == other.profile
                    && self.equivalent == other.equivalent
                    && self.differences == other.differences
            }
            Err(_) => false,
        }
    }

    fn hash_value(ruby: &Ruby, this: &Self) -> Result<Integer, Error> {
        let fields = ruby.ary_new_capa(5);
        fields.push(ruby.to_symbol("CanonicalDiff"))?;
        fields.push(this.format())?;
        fields.push(this.profile())?;
        fields.push(this.equivalent())?;
        let differences = ruby.ary_new_capa(this.differences.len());
        for difference in &this.differences {
            differences.push(ruby.obj_wrap(CanonicalDifferenceHandle {
                difference: difference.clone(),
            }))?;
        }
        fields.push(differences)?;
        fields.funcall("hash", ())
    }

    fn to_h(ruby: &Ruby, this: &Self) -> Result<RHash, Error> {
        let hash = ruby.hash_new();
        hash.aset(ruby.to_symbol("format"), this.format())?;
        hash.aset(ruby.to_symbol("profile"), this.profile())?;
        hash.aset(ruby.to_symbol("equivalent"), this.equivalent())?;
        let differences = ruby.ary_new_capa(this.differences.len());
        for difference in &this.differences {
            let entry = ruby.hash_new();
            entry.aset(ruby.to_symbol("path"), difference.path.as_str())?;
            entry.aset(ruby.to_symbol("dimension"), difference.dimension.as_str())?;
            entry.aset(ruby.to_symbol("code"), difference.code.as_str())?;
            entry.aset(ruby.to_symbol("reason"), difference.reason.as_str())?;
            entry.aset(ruby.to_symbol("normative"), difference.normative)?;
            differences.push(entry)?;
        }
        hash.aset(ruby.to_symbol("differences"), differences)?;
        Ok(hash)
    }

    fn inspect(&self) -> String {
        format!(
            "#<Lutaml::Native::CanonicalDiff format={:?} profile={:?} equivalent={} differences={}>",
            self.format,
            self.profile,
            self.equivalent,
            self.differences.len()
        )
    }
}

/// `canonical_diff(format, first, second, profile = nil)` returns the
/// structured comparison as a Ruby Hash with Symbol keys.
pub(crate) fn canonical_diff(ruby: &Ruby, args: &[Value]) -> Result<Value, Error> {
    if args.len() < 3 || args.len() > 4 {
        return Err(argument(
            ruby,
            format!(
                "canonical_diff: expected 3..=4 arguments, got {}",
                args.len()
            ),
        ));
    }
    let format = format_arg(ruby, args[0], "format")?;
    let first = ruby_string(ruby, args[1], "first")?;
    let second = ruby_string(ruby, args[2], "second")?;
    let profile = match args.get(3).copied().filter(|value| !value.is_nil()) {
        Some(value) => Some(profile_arg(ruby, value)?),
        None => None,
    };
    let result = match profile {
        Some(profile) => canon::diff_with_profile(format, &first, &second, profile),
        None => canon::diff(format, &first, &second),
    }
    .map_err(|error| canon_error(ruby, error))?;
    Ok(ruby
        .obj_wrap(CanonicalDiffHandle {
            format: format.as_str().to_owned(),
            profile: result.profile.as_str().to_owned(),
            equivalent: result.equivalent,
            differences: result
                .differences
                .iter()
                .map(|difference| OwnedCanonicalDifference {
                    path: difference.path.clone(),
                    dimension: difference.dimension.as_str().to_owned(),
                    code: difference.code.as_str().to_owned(),
                    reason: difference.reason.clone(),
                    normative: difference.normative,
                })
                .collect(),
        })
        .as_value())
}

pub(crate) fn init(ruby: &Ruby, native: RModule) -> Result<(), Error> {
    let difference = native.define_class("CanonicalDifference", ruby.class_object())?;
    difference.undef_default_alloc_func();
    difference.define_method("path", method!(CanonicalDifferenceHandle::path, 0))?;
    difference.define_method(
        "dimension",
        method!(CanonicalDifferenceHandle::dimension, 0),
    )?;
    difference.define_method("code", method!(CanonicalDifferenceHandle::code, 0))?;
    difference.define_method("reason", method!(CanonicalDifferenceHandle::reason, 0))?;
    difference.define_method(
        "normative?",
        method!(CanonicalDifferenceHandle::normative, 0),
    )?;
    difference.define_method("==", method!(CanonicalDifferenceHandle::eq, 1))?;
    difference.define_method("eql?", method!(CanonicalDifferenceHandle::eq, 1))?;
    difference.define_method("hash", method!(CanonicalDifferenceHandle::hash_value, 0))?;
    difference.define_method("to_h", method!(CanonicalDifferenceHandle::to_h, 0))?;
    difference.define_method("to_s", method!(CanonicalDifferenceHandle::inspect, 0))?;
    difference.define_method("inspect", method!(CanonicalDifferenceHandle::inspect, 0))?;

    let diff = native.define_class("CanonicalDiff", ruby.class_object())?;
    diff.undef_default_alloc_func();
    diff.define_method("format", method!(CanonicalDiffHandle::format, 0))?;
    diff.define_method("profile", method!(CanonicalDiffHandle::profile, 0))?;
    diff.define_method("equivalent?", method!(CanonicalDiffHandle::equivalent, 0))?;
    diff.define_method("differences", method!(CanonicalDiffHandle::differences, 0))?;
    diff.define_method("==", method!(CanonicalDiffHandle::eq, 1))?;
    diff.define_method("eql?", method!(CanonicalDiffHandle::eq, 1))?;
    diff.define_method("hash", method!(CanonicalDiffHandle::hash_value, 0))?;
    diff.define_method("to_h", method!(CanonicalDiffHandle::to_h, 0))?;
    diff.define_method("to_s", method!(CanonicalDiffHandle::inspect, 0))?;
    diff.define_method("inspect", method!(CanonicalDiffHandle::inspect, 0))?;
    native.define_singleton_method("canonical_form", function!(canonical_form, 2))?;
    native.define_singleton_method("canonical_digest", function!(canonical_digest, 2))?;
    native.define_singleton_method("canonical_equivalent", function!(canonical_equivalent, 3))?;
    native.define_singleton_method(
        "canonical_equivalent_with_profile",
        function!(canonical_equivalent_with_profile, 4),
    )?;
    native.define_singleton_method("canonical_diff", function!(canonical_diff, -1))?;
    Ok(())
}
