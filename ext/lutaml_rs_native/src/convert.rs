//! Ruby <-> neutral value conversions used by the native binding.
//!
//! Ruby objects are converted to the crate's ordered, exact-number neutral
//! `Value` before any pure-Rust execution, and executor results are converted
//! back to Ruby Hash/Array/scalar values directly through magnus (no JSON
//! round trip).
//!
//! Both directions are iterative (explicit work stacks, no recursive Rust
//! calls), and every Ruby object that must outlive one work step is anchored
//! in a Ruby-owned stack array so `GC.stress` and `GC.compact` cannot collect
//! or move it. Deep documents therefore convert at heap depth rather than
//! call-stack depth: a 5,000-level document converts without touching the
//! Ruby or Rust call stacks beyond one frame.

use std::collections::HashSet;
use std::str::FromStr;

use lutaml_rs::contracts::BuiltinType;
use lutaml_rs::value::{ObjectMap, Value as Neutral};
use magnus::{
    prelude::*, r_hash::ForEach, Error, Float, Integer, RArray, RClass, RHash, RModule, RString,
    Ruby, Symbol, Value,
};

use crate::errors::{argument, json_generator_error};

/// Convert a Ruby hash key to a Rust string; only Strings and Symbols are
/// accepted as object keys.
pub(crate) fn ruby_key_to_string(ruby: &Ruby, value: Value) -> Result<String, Error> {
    ruby_key_to_string_mode(ruby, value, ConvertMode::Neutral)
}

/// Extract a Ruby String or Symbol argument as a Rust String.
pub(crate) fn ruby_string(ruby: &Ruby, value: Value, label: &str) -> Result<String, Error> {
    if let Some(text) = RString::from_value(value) {
        return text
            .to_string()
            .map_err(|_| argument(ruby, format!("{label} must be valid UTF-8")));
    }
    if let Some(symbol) = Symbol::from_value(value) {
        return symbol
            .name()
            .map(|name| name.into_owned())
            .map_err(|_| argument(ruby, format!("{label} is not valid UTF-8")));
    }
    Err(argument(
        ruby,
        format!("{label} must be a String or Symbol"),
    ))
}

// ---- Conversion modes ------------------------------------------------------

#[derive(Clone, Copy)]
enum ConvertMode {
    Neutral,
    Wire { json: bool },
}

impl ConvertMode {
    fn is_json_wire(self) -> bool {
        matches!(self, Self::Wire { json: true })
    }

    fn invalid_utf8_string(self, ruby: &Ruby) -> Error {
        if self.is_json_wire() {
            json_generator_error(ruby, "source sequence is illegal/malformed utf-8")
        } else {
            argument(ruby, "Ruby String value is not valid UTF-8")
        }
    }

    fn invalid_utf8_key_string(self, ruby: &Ruby) -> Error {
        match self {
            Self::Neutral => argument(ruby, "hash key string is not valid UTF-8"),
            Self::Wire { json: true } => {
                json_generator_error(ruby, "source sequence is illegal/malformed utf-8")
            }
            Self::Wire { json: false } => argument(ruby, "Ruby String value is not valid UTF-8"),
        }
    }

    fn invalid_utf8_key_symbol(self, ruby: &Ruby) -> Error {
        if self.is_json_wire() {
            json_generator_error(ruby, "source sequence is illegal/malformed utf-8")
        } else {
            argument(ruby, "hash key symbol is not valid UTF-8")
        }
    }

    fn non_finite_float(self, ruby: &Ruby, label: &str) -> Error {
        match self {
            Self::Neutral => argument(
                ruby,
                "non-finite Float cannot be represented as a neutral value",
            ),
            Self::Wire { json: true } => {
                json_generator_error(ruby, format!("{label} not allowed in JSON"))
            }
            Self::Wire { json: false } => argument(
                ruby,
                format!("non-finite Float {label} cannot be represented as a wire value"),
            ),
        }
    }

    fn non_finite_decimal(self, ruby: &Ruby) -> Error {
        match self {
            Self::Neutral => argument(
                ruby,
                "non-finite BigDecimal cannot be represented as a neutral value",
            ),
            Self::Wire { json: true } => {
                json_generator_error(ruby, "BigDecimal is not allowed in JSON")
            }
            Self::Wire { json: false } => argument(
                ruby,
                "non-finite BigDecimal cannot be represented as a wire value",
            ),
        }
    }

    fn unsupported(self, ruby: &Ruby, inspected: &str) -> Error {
        match self {
            Self::Neutral => argument(
                ruby,
                format!("unsupported Ruby value for neutral conversion: {inspected}"),
            ),
            Self::Wire { .. } => argument(
                ruby,
                format!("unsupported Ruby value for wire conversion: {inspected}"),
            ),
        }
    }
}

// ---- Ruby class discovery --------------------------------------------------

fn nested_constant(ruby: &Ruby, path: &[&str]) -> Option<Value> {
    let mut current = ruby
        .class_object()
        .const_get::<_, Value>(*path.first()?)
        .ok()?;
    for name in &path[1..] {
        let module = RModule::try_convert(current).ok()?;
        current = module.const_get::<_, Value>(*name).ok()?;
    }
    Some(current)
}

fn nested_class(ruby: &Ruby, path: &[&str]) -> Option<RClass> {
    nested_constant(ruby, path).and_then(|value| RClass::try_convert(value).ok())
}

fn top_class(ruby: &Ruby, name: &str) -> Option<RClass> {
    nested_class(ruby, &[name])
}

/// Ruby value classes the conversion recognises. Looked up once per top-level
/// conversion so scalar-heavy deep documents do not repeat constant lookups.
struct ScalarClasses {
    big_decimal: Option<RClass>,
    date: Option<RClass>,
    date_time: Option<RClass>,
    type_value: Option<RClass>,
    rational: RClass,
    time: RClass,
}

impl ScalarClasses {
    fn discover(ruby: &Ruby) -> Self {
        Self {
            big_decimal: top_class(ruby, "BigDecimal"),
            date: top_class(ruby, "Date"),
            date_time: top_class(ruby, "DateTime"),
            type_value: nested_class(ruby, &["Lutaml", "Model", "Type", "Value"]),
            rational: ruby.class_rational(),
            time: ruby.class_time(),
        }
    }
}

fn ruby_object_id(ruby: &Ruby, value: Value) -> Result<u64, Error> {
    let id: Value = value.funcall("object_id", ())?;
    let integer = Integer::from_value(id)
        .ok_or_else(|| argument(ruby, "object_id did not return an Integer"))?;
    integer
        .to_u64()
        .or_else(|_| integer.to_i64().map(|value| value as u64))
        .map_err(|_| argument(ruby, "object_id is out of range"))
}

fn ruby_inspect(value: Value) -> String {
    value
        .funcall::<_, _, String>("inspect", ())
        .unwrap_or_else(|_| "<value>".to_owned())
}

// ---- Ruby -> neutral (iterative) ------------------------------------------

fn ruby_key_to_string_mode(ruby: &Ruby, value: Value, mode: ConvertMode) -> Result<String, Error> {
    if let Some(text) = RString::from_value(value) {
        return text
            .to_string()
            .map_err(|_| mode.invalid_utf8_key_string(ruby));
    }
    if let Some(symbol) = Symbol::from_value(value) {
        return symbol
            .name()
            .map(|name| name.into_owned())
            .map_err(|_| mode.invalid_utf8_key_symbol(ruby));
    }
    Err(argument(ruby, "hash keys must be Strings or Symbols"))
}

fn unwrap_type_wrapper(
    ruby: &Ruby,
    classes: &ScalarClasses,
    mut value: Value,
) -> Result<Value, Error> {
    let Some(type_class) = classes.type_value else {
        return Ok(value);
    };
    let mut hops = 0usize;
    while value.is_kind_of(type_class) {
        value = value.funcall("value", ())?;
        hops += 1;
        if hops > 64 {
            return Err(argument(
                ruby,
                "cyclic Type::Value wrapper cannot be represented as a neutral value",
            ));
        }
    }
    Ok(value)
}

fn trim_six_digit_fraction(text: &str) -> String {
    // Mirrors the Ruby lane's `/(\.\d{3})0{3}([+-])/` trimming rule.
    if let Some(dot) = text.find('.') {
        let after = &text[dot + 1..];
        let digits = after
            .bytes()
            .take_while(|byte| byte.is_ascii_digit())
            .count();
        if digits == 6
            && &after[3..6] == "000"
            && after
                .as_bytes()
                .get(6)
                .is_some_and(|byte| matches!(byte, b'+' | b'-'))
        {
            let mut out = String::with_capacity(text.len() - 3);
            out.push_str(&text[..dot + 4]);
            out.push_str(&after[6..]);
            return out;
        }
    }
    text.to_owned()
}

fn rational_to_decimal(ruby: &Ruby, value: Value) -> Result<String, Error> {
    let numerator_value: Value = value.funcall("numerator", ())?;
    let denominator_value: Value = value.funcall("denominator", ())?;
    let numerator_text: String = numerator_value.funcall("to_s", ())?;
    let denominator_text: String = denominator_value.funcall("to_s", ())?;
    let numerator = num_bigint::BigInt::from_str(&numerator_text)
        .map_err(|_| argument(ruby, "Rational numerator is out of range"))?;
    let denominator = num_bigint::BigInt::from_str(&denominator_text)
        .map_err(|_| argument(ruby, "Rational denominator is out of range"))?;
    if denominator == num_bigint::BigInt::from(0u8) {
        return Err(argument(ruby, "Rational denominator must not be zero"));
    }
    let ratio = num_rational::BigRational::new(numerator, denominator);
    lutaml_rs::values::render_decimal(&ratio).map_err(|error| {
        argument(
            ruby,
            format!("Rational cannot be represented as a plain decimal: {error}"),
        )
    })
}

fn time_to_wire_text(ruby: &Ruby, value: Value) -> Result<String, Error> {
    let _ = ruby.require("time");
    let subsec: Value = value.funcall("subsec", ())?;
    let zero: bool = subsec.funcall("zero?", ())?;
    if zero {
        value.funcall("iso8601", ())
    } else {
        let full: String = value.funcall("iso8601", (6,))?;
        Ok(trim_six_digit_fraction(&full))
    }
}

fn datetime_to_wire_text(ruby: &Ruby, value: Value) -> Result<String, Error> {
    let _ = ruby.require("date");
    let fraction: Value = value.funcall("sec_fraction", ())?;
    let zero: bool = fraction.funcall("zero?", ())?;
    if zero {
        value.funcall("iso8601", ())
    } else {
        let full: String = value.funcall("iso8601", (6,))?;
        Ok(trim_six_digit_fraction(&full))
    }
}

/// Convert a Ruby scalar value to a neutral scalar; `Ok(None)` means the value
/// is not one of the recognised scalar shapes.
fn convert_scalar(
    ruby: &Ruby,
    classes: &ScalarClasses,
    value: Value,
    mode: ConvertMode,
) -> Result<Option<Neutral>, Error> {
    if value.is_nil() {
        return Ok(Some(Neutral::Null));
    }
    if value.is_kind_of(ruby.class_true_class()) {
        return Ok(Some(Neutral::Bool(true)));
    }
    if value.is_kind_of(ruby.class_false_class()) {
        return Ok(Some(Neutral::Bool(false)));
    }
    if let Some(text) = RString::from_value(value) {
        let text = text
            .to_string()
            .map_err(|_| mode.invalid_utf8_string(ruby))?;
        return Ok(Some(Neutral::String(text)));
    }
    if Integer::from_value(value).is_some() {
        let text: String = value.funcall("to_s", ())?;
        return Ok(Some(Neutral::Number(text)));
    }
    if let Some(float) = Float::from_value(value) {
        let number = float.to_f64();
        if !number.is_finite() {
            let label = if number.is_nan() {
                "NaN"
            } else if number.is_sign_negative() {
                "-Infinity"
            } else {
                "Infinity"
            };
            return Err(mode.non_finite_float(ruby, label));
        }
        return Ok(Some(Neutral::Number(lutaml_rs::values::float_wire(number))));
    }
    if let Some(symbol) = Symbol::from_value(value) {
        let text = symbol
            .name()
            .map(|name| name.into_owned())
            .map_err(|_| argument(ruby, "Symbol name is not valid UTF-8"))?;
        return Ok(Some(Neutral::String(text)));
    }
    if let Some(class) = classes.big_decimal {
        if value.is_kind_of(class) {
            let finite: bool = value.funcall("finite?", ())?;
            if !finite {
                return Err(mode.non_finite_decimal(ruby));
            }
            let format = ruby.str_new("F");
            let text: String = value.funcall("to_s", (format,))?;
            return Ok(Some(Neutral::Number(text)));
        }
    }
    if value.is_kind_of(classes.rational) {
        let text = rational_to_decimal(ruby, value)?;
        return Ok(Some(Neutral::Number(text)));
    }
    if value.is_kind_of(classes.time) {
        let text = time_to_wire_text(ruby, value)?;
        return Ok(Some(Neutral::String(text)));
    }
    if let Some(class) = classes.date_time {
        if value.is_kind_of(class) {
            let text = datetime_to_wire_text(ruby, value)?;
            return Ok(Some(Neutral::String(text)));
        }
    }
    if let Some(class) = classes.date {
        if value.is_kind_of(class) {
            let _ = ruby.require("date");
            let text: String = value.funcall("iso8601", ())?;
            return Ok(Some(Neutral::String(text)));
        }
    }
    Ok(None)
}

enum InputAction {
    Visit(usize),
    BuildArray { len: usize, object_id: u64 },
    BuildObject { keys: Vec<String>, object_id: u64 },
}

fn anchor_hash_pairs(ruby: &Ruby, hash: RHash, anchors: RArray) -> Result<usize, Error> {
    let pairs = ruby.ary_new_capa(hash.len());
    hash.foreach(|key: Value, item: Value| -> Result<ForEach, Error> {
        let pair = ruby.ary_new_capa(2);
        pair.push(key)?;
        pair.push(item)?;
        pairs.push(pair)?;
        Ok(ForEach::Continue)
    })?;
    let anchor = anchors.len();
    anchors.push(pairs)?;
    Ok(anchor)
}

fn schedule_hash_expansion(
    ruby: &Ruby,
    anchors: RArray,
    hash: RHash,
    object_id: u64,
    mode: ConvertMode,
    actions: &mut Vec<InputAction>,
) -> Result<(), Error> {
    let pair_anchor = anchor_hash_pairs(ruby, hash, anchors)?;
    let pairs: RArray = anchors.entry(pair_anchor as isize)?;
    let len = pairs.len();
    let mut keys = Vec::with_capacity(len);
    let start = anchors.len();
    for index in 0..len {
        let pair: RArray = pairs.entry(index as isize)?;
        let key_value: Value = pair.entry(0)?;
        let key = ruby_key_to_string_mode(ruby, key_value, mode)?;
        let item: Value = pair.entry(1)?;
        keys.push(key);
        anchors.push(item)?;
    }
    actions.push(InputAction::BuildObject { keys, object_id });
    for index in (0..len).rev() {
        actions.push(InputAction::Visit(start + index));
    }
    Ok(())
}

fn schedule_array_expansion(
    _ruby: &Ruby,
    anchors: RArray,
    array: RArray,
    object_id: u64,
    actions: &mut Vec<InputAction>,
) -> Result<(), Error> {
    let len = array.len();
    let start = anchors.len();
    for index in 0..len {
        let item: Value = array.entry(index as isize)?;
        anchors.push(item)?;
    }
    actions.push(InputAction::BuildArray { len, object_id });
    for index in (0..len).rev() {
        actions.push(InputAction::Visit(start + index));
    }
    Ok(())
}

fn convert_ruby_value(ruby: &Ruby, value: Value, mode: ConvertMode) -> Result<Neutral, Error> {
    let classes = ScalarClasses::discover(ruby);
    // Every Ruby object that must stay reachable across work steps lives in
    // this Ruby-owned array; a GC or compaction updates its references.
    let anchors = ruby.ary_new();
    anchors.push(value)?;
    let mut actions = vec![InputAction::Visit(0)];
    let mut results: Vec<Neutral> = Vec::new();
    let mut active: HashSet<u64> = HashSet::new();
    while let Some(action) = actions.pop() {
        match action {
            InputAction::Visit(anchor) => {
                let value: Value = anchors.entry(anchor as isize)?;
                let value = unwrap_type_wrapper(ruby, &classes, value)?;
                if let Some(scalar) = convert_scalar(ruby, &classes, value, mode)? {
                    results.push(scalar);
                    continue;
                }
                if let Some(hash) = RHash::from_value(value) {
                    let object_id = ruby_object_id(ruby, value)?;
                    if !active.insert(object_id) {
                        return Err(argument(
                            ruby,
                            "cyclic Ruby value cannot be converted to a neutral value",
                        ));
                    }
                    schedule_hash_expansion(ruby, anchors, hash, object_id, mode, &mut actions)?;
                    continue;
                }
                if let Some(array) = RArray::from_value(value) {
                    let object_id = ruby_object_id(ruby, value)?;
                    if !active.insert(object_id) {
                        return Err(argument(
                            ruby,
                            "cyclic Ruby value cannot be converted to a neutral value",
                        ));
                    }
                    schedule_array_expansion(ruby, anchors, array, object_id, &mut actions)?;
                    continue;
                }
                if let Some(result) = value.check_funcall::<_, _, Value>("to_hash", ()) {
                    let hash_value = result?;
                    let Some(hash) = RHash::from_value(hash_value) else {
                        return Err(argument(ruby, "to_hash must return a Hash"));
                    };
                    let object_id = ruby_object_id(ruby, hash_value)?;
                    if !active.insert(object_id) {
                        return Err(argument(
                            ruby,
                            "cyclic Ruby value cannot be converted to a neutral value",
                        ));
                    }
                    anchors.push(hash_value)?;
                    schedule_hash_expansion(ruby, anchors, hash, object_id, mode, &mut actions)?;
                    continue;
                }
                let inspected = ruby_inspect(value);
                return Err(mode.unsupported(ruby, &inspected));
            }
            InputAction::BuildArray { len, object_id } => {
                active.remove(&object_id);
                let start = results.len() - len;
                let items = results.split_off(start);
                results.push(Neutral::Array(items));
            }
            InputAction::BuildObject { keys, object_id } => {
                active.remove(&object_id);
                let start = results.len() - keys.len();
                let values = results.split_off(start);
                let mut map = ObjectMap::new();
                for (key, item) in keys.into_iter().zip(values) {
                    map.insert(key, item);
                }
                results.push(Neutral::Object(map));
            }
        }
    }
    results
        .pop()
        .ok_or_else(|| argument(ruby, "Ruby value conversion produced no result"))
}

/// Convert a Ruby value to the crate's neutral value.
///
/// Supports `nil`, booleans, Strings, Symbols (as text), Integers (exact
/// decimal spelling), finite Floats (canonical float wire spelling), Arrays,
/// Hashes (String or Symbol keys), BigDecimal (plain decimal spelling),
/// Rational (terminating plain decimal), Date/DateTime/Time (ISO 8601 text),
/// `Lutaml::Model::Type::Value` wrappers (unrolled to their payload), and
/// objects exposing `to_hash`. Conversion is iterative and deep-safe.
pub(crate) fn ruby_to_neutral(ruby: &Ruby, value: Value) -> Result<Neutral, Error> {
    convert_ruby_value(ruby, value, ConvertMode::Neutral)
}

/// Convert a Ruby wire value to the crate's neutral value, with the JSON
/// generator's error classes for non-finite floats and invalid UTF-8.
/// Conversion is iterative and deep-safe.
pub(crate) fn ruby_wire_to_neutral(
    ruby: &Ruby,
    value: Value,
    json: bool,
) -> Result<Neutral, Error> {
    convert_ruby_value(ruby, value, ConvertMode::Wire { json })
}

fn is_integer_spelling(text: &str) -> bool {
    let unsigned = text.strip_prefix('-').unwrap_or(text);
    !unsigned.is_empty() && unsigned.bytes().all(|byte| byte.is_ascii_digit())
}

/// Build a Ruby Integer from an arbitrary-size decimal spelling.
pub(crate) fn ruby_integer_from_decimal(ruby: &Ruby, text: &str) -> Result<Value, Error> {
    if let Ok(value) = text.parse::<i64>() {
        return Ok(ruby.integer_from_i64(value).as_value());
    }
    if let Ok(value) = text.parse::<u64>() {
        return Ok(ruby.integer_from_u64(value).as_value());
    }
    if let Ok(value) = text.parse::<i128>() {
        return Ok(ruby.integer_from_i128(value).as_value());
    }
    if let Ok(value) = text.parse::<u128>() {
        return Ok(ruby.integer_from_u128(value).as_value());
    }
    // Ruby's String#to_i parses arbitrary-precision decimal integers.
    let string = ruby.str_new(text);
    string.funcall("to_i", ())
}

/// Build a Ruby Integer or Float from a neutral number spelling.
pub(crate) fn ruby_number(ruby: &Ruby, text: &str) -> Result<Value, Error> {
    if is_integer_spelling(text) {
        return ruby_integer_from_decimal(ruby, text);
    }
    let value: f64 = text
        .parse()
        .map_err(|_| argument(ruby, format!("invalid number spelling {text:?}")))?;
    if !value.is_finite() {
        return Err(argument(
            ruby,
            format!("number spelling {text:?} is not finite"),
        ));
    }
    Ok(ruby.float_from_f64(value).as_value())
}

fn ruby_float_from_canonical(ruby: &Ruby, text: &str) -> Result<Value, Error> {
    let value: f64 = text
        .parse()
        .map_err(|_| argument(ruby, format!("invalid float spelling {text:?}")))?;
    if !value.is_finite() {
        return Err(argument(
            ruby,
            format!("float spelling {text:?} is not finite"),
        ));
    }
    Ok(ruby.float_from_f64(value).as_value())
}

fn ensure_class(ruby: &Ruby, feature: &str, name: &str) -> Result<Option<Value>, Error> {
    if let Some(class) = nested_constant(ruby, &[name]) {
        return Ok(Some(class));
    }
    ruby.require(feature)?;
    Ok(nested_constant(ruby, &[name]))
}

fn ruby_bigdecimal(ruby: &Ruby, text: &str) -> Result<Value, Error> {
    if ensure_class(ruby, "bigdecimal", "BigDecimal")?.is_none() {
        return Err(argument(
            ruby,
            "BigDecimal is unavailable for a decimal scalar",
        ));
    }
    ruby.module_kernel()
        .funcall("BigDecimal", (ruby.str_new(text),))
}

fn ruby_rational(ruby: &Ruby, text: &str) -> Result<Value, Error> {
    ruby.module_kernel()
        .funcall("Rational", (ruby.str_new(text),))
}

fn ruby_date(ruby: &Ruby, text: &str) -> Result<Value, Error> {
    let Some(class) = ensure_class(ruby, "date", "Date")? else {
        return Err(argument(ruby, "Date is unavailable for a date scalar"));
    };
    class.funcall("iso8601", (ruby.str_new(text),))
}

fn ruby_datetime(ruby: &Ruby, text: &str) -> Result<Value, Error> {
    let Some(class) = ensure_class(ruby, "date", "DateTime")? else {
        return Err(argument(
            ruby,
            "DateTime is unavailable for a date-time scalar",
        ));
    };
    class.funcall("iso8601", (ruby.str_new(text),))
}

fn ruby_time(ruby: &Ruby, text: &str) -> Result<Value, Error> {
    ruby.require("time")?;
    let time_class: Value = ruby.class_time().as_value();
    time_class.funcall("parse", (ruby.str_new(text),))
}

/// Convert a cast scalar's textual value to a Ruby scalar by builtin type.
///
/// Integers become exact Ruby Integers (arbitrary precision), Floats become
/// Ruby Floats (signed zero preserved), Symbols become Ruby Symbols, Decimal
/// becomes BigDecimal, Rational becomes Rational, Date/DateTime/Time builtins
/// become their Ruby temporal values, and remaining builtins (Token, URI,
/// duration, binary encodings, ...) keep their exact lexical spelling as a
/// Ruby String.
pub(crate) fn scalar_text_to_ruby(
    ruby: &Ruby,
    builtin: &BuiltinType,
    text: &str,
) -> Result<Value, Error> {
    match builtin {
        BuiltinType::Integer | BuiltinType::PositiveInteger | BuiltinType::NonNegativeInteger => {
            ruby_integer_from_decimal(ruby, text)
        }
        BuiltinType::Float => ruby_float_from_canonical(ruby, text),
        BuiltinType::Symbol => Ok(ruby.to_symbol(text).as_value()),
        BuiltinType::Decimal => ruby_bigdecimal(ruby, text),
        BuiltinType::Rational => ruby_rational(ruby, text),
        BuiltinType::Date => ruby_date(ruby, text),
        BuiltinType::DateTime | BuiltinType::DateTimeWithTimezone => ruby_datetime(ruby, text),
        BuiltinType::Time => ruby_time(ruby, text),
        // Time-only and zone-qualified date spellings stay exact Strings so
        // a hydrated Hash round-trips through emit_kv without a Time/DateTime
        // object widening the lexical shape past its cast contract.
        BuiltinType::DateWithTimezone | BuiltinType::TimeWithoutDate => {
            Ok(ruby.str_new(text).as_value())
        }
        _ => Ok(ruby.str_new(text).as_value()),
    }
}

// ---- Neutral -> Ruby (iterative) ------------------------------------------

enum OutputAction<'a> {
    Visit(&'a Neutral),
    BuildArray(usize),
    BuildObject(&'a [(String, Neutral)]),
}

/// Convert a neutral value to Ruby Hash/Array/scalar values directly.
/// Conversion is iterative and GC-stack safe for deep documents.
pub(crate) fn neutral_to_ruby(ruby: &Ruby, value: &Neutral) -> Result<Value, Error> {
    // Results live in a Ruby-owned stack so GC.stress / GC.compact keep every
    // intermediate Ruby object reachable and relocated safely.
    let results = ruby.ary_new();
    let mut actions = vec![OutputAction::Visit(value)];
    while let Some(action) = actions.pop() {
        match action {
            OutputAction::Visit(value) => match value {
                Neutral::Null => results.push(ruby.qnil().as_value())?,
                Neutral::Bool(true) => results.push(ruby.qtrue().as_value())?,
                Neutral::Bool(false) => results.push(ruby.qfalse().as_value())?,
                Neutral::Number(text) => {
                    let number = ruby_number(ruby, text)?;
                    results.push(number)?;
                }
                Neutral::String(text) => {
                    let text = ruby.str_new(text);
                    results.push(text.as_value())?;
                }
                Neutral::Array(items) => {
                    actions.push(OutputAction::BuildArray(items.len()));
                    for item in items.iter().rev() {
                        actions.push(OutputAction::Visit(item));
                    }
                }
                Neutral::Object(map) => {
                    let entries = map.entries();
                    actions.push(OutputAction::BuildObject(entries));
                    for (_, item) in entries.iter().rev() {
                        actions.push(OutputAction::Visit(item));
                    }
                }
            },
            OutputAction::BuildArray(len) => {
                let start = results.len() - len;
                let array = ruby.ary_new_capa(len);
                for index in start..results.len() {
                    let item: Value = results.entry(index as isize)?;
                    array.push(item)?;
                }
                results.resize(start)?;
                results.push(array.as_value())?;
            }
            OutputAction::BuildObject(entries) => {
                let start = results.len() - entries.len();
                let hash = ruby.hash_new();
                for (offset, (key, _)) in entries.iter().enumerate() {
                    let item: Value = results.entry((start + offset) as isize)?;
                    hash.aset(key.as_str(), item)?;
                }
                results.resize(start)?;
                results.push(hash.as_value())?;
            }
        }
    }
    results.entry(0)
}

/// Convert a `serde_json::Value` to Ruby values directly.
#[cfg(feature = "grammar")]
pub(crate) fn json_to_ruby(ruby: &Ruby, value: &serde_json::Value) -> Result<Value, Error> {
    let neutral = Neutral::from(value.clone());
    neutral_to_ruby(ruby, &neutral)
}

/// Convert a Ruby value to a `serde_json::Value` (used by grammar lenses).
#[cfg(feature = "grammar")]
pub(crate) fn ruby_to_json(ruby: &Ruby, value: Value) -> Result<serde_json::Value, Error> {
    let neutral = ruby_to_neutral(ruby, value)?;
    Ok(neutral.to_serde_json())
}

/// Convert a Ruby Hash of String/Symbol keys to String values.
#[cfg(feature = "grammar")]
pub(crate) fn ruby_string_map(
    ruby: &Ruby,
    value: Value,
    label: &str,
) -> Result<std::collections::BTreeMap<String, String>, Error> {
    let Some(hash) = RHash::from_value(value) else {
        return Err(argument(ruby, format!("{label} must be a Hash")));
    };
    let mut map = std::collections::BTreeMap::new();
    hash.foreach(|key: Value, item: Value| -> Result<ForEach, Error> {
        let key = ruby_key_to_string(ruby, key)?;
        let Some(text) = RString::from_value(item) else {
            return Err(argument(
                ruby,
                format!("{label} values must be Strings (key {key:?})"),
            ));
        };
        let text = text.to_string().map_err(|_| {
            argument(
                ruby,
                format!("{label} value for {key:?} is not valid UTF-8"),
            )
        })?;
        map.insert(key, text);
        Ok(ForEach::Continue)
    })?;
    Ok(map)
}
