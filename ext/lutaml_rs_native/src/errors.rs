//! Ruby exception construction for the native binding.
//!
//! Bad input and malformed plans raise `ArgumentError`. Shapes the plan
//! executor refuses (fallback, refusal gate, unsupported row/format) raise
//! `Lutaml::Native::UnsupportedPlanShapeError`. Cyclic hydrated documents
//! raise `Lutaml::Native::CyclicModelError`, and grammar/LML parse and
//! artifact failures raise `Lutaml::Native::ParseError` /
//! `Lutaml::Native::ArtifactError`.

use magnus::{Error, ExceptionClass, Module, RModule, Ruby};

/// Resolve or create the canonical `Lutaml::Native` namespace.
///
/// `Lutaml` may already exist (the Ruby gem defines it); `rb_define_module`
/// returns the existing module when the constant is a module.
pub(crate) fn native_module(ruby: &Ruby) -> Result<RModule, Error> {
    let lutaml = ruby.define_module("Lutaml")?;
    lutaml.define_module("Native")
}

/// A clear `ArgumentError` for bad input or a malformed plan.
pub(crate) fn argument(ruby: &Ruby, message: impl Into<String>) -> Error {
    Error::new(ruby.exception_arg_error(), message.into())
}

/// Raise the exception class named `class` defined under `Lutaml::Native`.
pub(crate) fn native_error(ruby: &Ruby, class: &str, message: impl Into<String>) -> Error {
    let message = message.into();
    match native_module(ruby).and_then(|module| module.const_get::<_, ExceptionClass>(class)) {
        Ok(class) => Error::new(class, message),
        Err(_) => Error::new(ruby.exception_runtime_error(), message),
    }
}

/// The dedicated error class for plan shapes the native executor refuses.
pub(crate) fn unsupported_plan_shape(ruby: &Ruby, message: impl Into<String>) -> Error {
    native_error(ruby, "UnsupportedPlanShapeError", message)
}

/// The `JSON::GeneratorError` class when the `json` library is loaded.
pub(crate) fn json_generator_error(ruby: &Ruby, message: impl Into<String>) -> Error {
    let class = ruby
        .class_object()
        .const_get::<_, magnus::Value>("JSON")
        .ok()
        .and_then(magnus::RModule::from_value)
        .and_then(|module| module.const_get::<_, ExceptionClass>("GeneratorError").ok());
    match class {
        Some(class) => Error::new(class, message.into()),
        None => Error::new(ruby.exception_runtime_error(), message.into()),
    }
}
