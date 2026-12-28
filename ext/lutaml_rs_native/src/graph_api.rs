//! Thin Ruby host views over the live instance graph kernel.
//!
//! `Lutaml::Native::Graph` and `Lutaml::Native::NodeView` are handle views
//! over one shared `InstanceGraph`; every cast, validation, cycle refusal,
//! mutation order, dirty-set update, and residue rule stays in the kernel.
//! Direct methods build kernel operations, and `execute_json` forwards the
//! shared JSON request envelope unchanged.

use std::sync::{Arc, Mutex, MutexGuard};

use lutaml_rs::contracts::BuiltinType;
use lutaml_rs::executor::ScalarValue;
use lutaml_rs::graph::{
    Address, AttributeSelector, GetResult, GraphError as KernelGraphError, GraphPath, GraphValue,
    InputValue, InstanceGraph, LensKind, Link, MutationRecord, Node, NodeId, OpResult, Operation,
    QualifiedName, ResidueToken, Slot, SlotValue,
};
use lutaml_rs::value::Value as Neutral;
use magnus::{
    function, method, prelude::*, typed_data::Obj, Error, Exception, Integer, RArray, RHash,
    RString, Ruby, Symbol, Value,
};

use crate::convert::{
    neutral_to_ruby, ruby_key_to_string, ruby_string, ruby_to_neutral, scalar_text_to_ruby,
};
use crate::errors::argument;

fn graph_error_fields(
    ruby: &Ruby,
    code: &str,
    message: &str,
    node: Option<u64>,
    attribute: Option<String>,
    path: Option<String>,
) -> Error {
    let class = crate::errors::native_module(ruby)
        .and_then(|module| module.const_get::<_, magnus::ExceptionClass>("GraphError"));
    let class = match class {
        Ok(class) => class,
        Err(_) => return Error::new(ruby.exception_runtime_error(), message.to_owned()),
    };
    let exception: Exception = match class.new_instance((ruby.str_new(message),)) {
        Ok(exception) => exception,
        Err(other) => return other,
    };
    let value = exception.as_value();
    let set = |name: &str, item: Value| {
        let _: Result<Value, Error> = value.funcall(
            "instance_variable_set",
            (ruby.to_symbol(format!("@{name}")), item),
        );
    };
    set("code", ruby.to_symbol(code).as_value());
    if let Some(node) = node {
        set("node", ruby.integer_from_u64(node).as_value());
    }
    if let Some(attribute) = attribute {
        set("attribute", ruby.str_new(&attribute).as_value());
    }
    if let Some(path) = path {
        set("path", ruby.str_new(&path).as_value());
    }
    Error::from(exception)
}

fn graph_error(ruby: &Ruby, error: &KernelGraphError) -> Error {
    graph_error_fields(
        ruby,
        error.code.as_str(),
        &error.to_string(),
        error.node.map(NodeId::raw),
        error.attribute.clone(),
        error.path.clone(),
    )
}

fn graph_error_code(ruby: &Ruby, this: Value) -> Result<Value, Error> {
    graph_error_ivar(ruby, this, "code")
}

fn graph_error_ivar(ruby: &Ruby, this: Value, name: &str) -> Result<Value, Error> {
    let value: Value = this.funcall(
        "instance_variable_get",
        (ruby.to_symbol(format!("@{name}")),),
    )?;
    Ok(if value.is_nil() {
        ruby.qnil().as_value()
    } else {
        value
    })
}

fn graph_error_node(ruby: &Ruby, this: Value) -> Result<Value, Error> {
    graph_error_ivar(ruby, this, "node")
}

fn graph_error_attribute(ruby: &Ruby, this: Value) -> Result<Value, Error> {
    graph_error_ivar(ruby, this, "attribute")
}

fn graph_error_path(ruby: &Ruby, this: Value) -> Result<Value, Error> {
    graph_error_ivar(ruby, this, "path")
}

struct GraphState {
    graph: Mutex<InstanceGraph>,
}

impl GraphState {
    fn new(graph: InstanceGraph) -> Arc<Self> {
        Arc::new(Self {
            graph: Mutex::new(graph),
        })
    }

    fn lock(&self) -> MutexGuard<'_, InstanceGraph> {
        match self.graph.lock() {
            Ok(guard) => guard,
            Err(poisoned) => poisoned.into_inner(),
        }
    }

    fn apply(&self, ruby: &Ruby, operation: Operation) -> Result<OpResult, Error> {
        let mut graph = self.lock();
        graph
            .apply(operation)
            .map_err(|error| graph_error(ruby, &error))
    }

    fn with_graph<T>(
        &self,
        ruby: &Ruby,
        f: impl FnOnce(&InstanceGraph) -> Result<T, KernelGraphError>,
    ) -> Result<T, Error> {
        let graph = self.lock();
        f(&graph).map_err(|error| graph_error(ruby, &error))
    }
}

#[magnus::wrap(class = "Lutaml::Native::Graph", free_immediately)]
pub(crate) struct GraphHandle {
    state: Arc<GraphState>,
}

#[magnus::wrap(class = "Lutaml::Native::NodeView", free_immediately)]
pub(crate) struct NodeViewHandle {
    state: Arc<GraphState>,
    handle: NodeId,
}

impl GraphHandle {
    fn node_view(&self, ruby: &Ruby, handle: NodeId) -> Value {
        ruby.obj_wrap(NodeViewHandle {
            state: Arc::clone(&self.state),
            handle,
        })
        .as_value()
    }
}

impl NodeViewHandle {
    fn node_view(&self, ruby: &Ruby, handle: NodeId) -> Value {
        ruby.obj_wrap(NodeViewHandle {
            state: Arc::clone(&self.state),
            handle,
        })
        .as_value()
    }
}

// ---- Ruby <-> kernel conversions -------------------------------------------

fn neutral_json_from_ruby(ruby: &Ruby, value: Value) -> Result<String, Error> {
    if let Some(text) = RString::from_value(value) {
        return text
            .to_string()
            .map_err(|_| argument(ruby, "value string is not valid UTF-8"));
    }
    Ok(ruby_to_neutral(ruby, value)?.to_json_string())
}

fn hash_get(ruby: &Ruby, hash: RHash, key: &str) -> Option<Value> {
    hash.get(ruby.to_symbol(key)).or_else(|| hash.get(key))
}

fn builtin_name(builtin: &BuiltinType) -> &'static str {
    match builtin {
        BuiltinType::String => "string",
        BuiltinType::Token => "token",
        BuiltinType::Uri => "uri",
        BuiltinType::Email => "email",
        BuiltinType::Hostname => "hostname",
        BuiltinType::Ip => "ip",
        BuiltinType::Boolean => "boolean",
        BuiltinType::Integer => "integer",
        BuiltinType::Decimal => "decimal",
        BuiltinType::Rational => "rational",
        BuiltinType::Float => "float",
        BuiltinType::Date => "date",
        BuiltinType::Time => "time",
        BuiltinType::DateTime => "date_time",
        BuiltinType::TimeWithoutDate => "time_without_date",
        BuiltinType::Duration => "duration",
        BuiltinType::Qname => "qname",
        BuiltinType::Base64Binary => "base64_binary",
        BuiltinType::HexBinary => "hex_binary",
        BuiltinType::Symbol => "symbol",
        BuiltinType::Hash => "hash",
        BuiltinType::EmailAddress => "email_address",
        BuiltinType::IpV4Address => "ip_v4_address",
        BuiltinType::IpV6Address => "ip_v6_address",
        BuiltinType::Uuid => "uuid",
        BuiltinType::Reference => "reference",
        BuiltinType::UriReference => "uri_reference",
        BuiltinType::DateWithTimezone => "date_with_timezone",
        BuiltinType::DateTimeWithTimezone => "date_time_with_timezone",
        BuiltinType::DayTimeDuration => "day_time_duration",
        BuiltinType::YearMonthDuration => "year_month_duration",
        BuiltinType::PositiveInteger => "positive_integer",
        BuiltinType::NonNegativeInteger => "non_negative_integer",
        BuiltinType::GYear => "g_year",
        BuiltinType::GYearMonth => "g_year_month",
        BuiltinType::GMonth => "g_month",
        BuiltinType::GMonthDay => "g_month_day",
        BuiltinType::GDay => "g_day",
        BuiltinType::IdRefs => "idrefs",
        BuiltinType::NmTokens => "nmtokens",
    }
}

fn optional_str(ruby: &Ruby, value: Option<&str>) -> Value {
    match value {
        Some(text) => ruby.str_new(text).as_value(),
        None => ruby.qnil().as_value(),
    }
}

#[magnus::wrap(class = "Lutaml::Native::QualifiedName", free_immediately)]
pub(crate) struct QualifiedNameHandle {
    name: QualifiedName,
}

impl QualifiedNameHandle {
    fn namespace_uri(ruby: &Ruby, this: &Self) -> Value {
        optional_str(ruby, this.name.namespace_uri.as_deref())
    }

    fn local_name(&self) -> &str {
        &self.name.local_name
    }

    fn to_h(ruby: &Ruby, this: &Self) -> Result<RHash, Error> {
        qualified_name_hash(ruby, &this.name)
    }

    fn eq(&self, other: Value) -> bool {
        match Obj::<Self>::try_convert(other) {
            Ok(other) => self.name == other.name,
            Err(_) => false,
        }
    }

    fn hash_value(ruby: &Ruby, this: &Self) -> Result<Integer, Error> {
        Self::to_h(ruby, this)?.funcall("hash", ())
    }

    fn inspect(&self) -> String {
        match &self.name.namespace_uri {
            Some(uri) => format!(
                "#<Lutaml::Native::QualifiedName namespace_uri={:?} local_name={:?}>",
                uri, self.name.local_name
            ),
            None => format!(
                "#<Lutaml::Native::QualifiedName local_name={:?}>",
                self.name.local_name
            ),
        }
    }
}

fn qualified_name_to_ruby(ruby: &Ruby, name: &QualifiedName) -> Value {
    ruby.obj_wrap(QualifiedNameHandle { name: name.clone() })
        .as_value()
}

fn qualified_name_hash(ruby: &Ruby, name: &QualifiedName) -> Result<RHash, Error> {
    let hash = ruby.hash_new();
    if let Some(uri) = &name.namespace_uri {
        hash.aset("namespace_uri", ruby.str_new(uri))?;
    }
    hash.aset("local_name", ruby.str_new(&name.local_name))?;
    Ok(hash)
}

fn selector_from_ruby(ruby: &Ruby, value: Value) -> Result<AttributeSelector, Error> {
    if let Some(text) = RString::from_value(value) {
        return text
            .to_string()
            .map(AttributeSelector::id)
            .map_err(|_| argument(ruby, "selector is not valid UTF-8"));
    }
    if let Some(symbol) = Symbol::from_value(value) {
        return symbol
            .name()
            .map(|name| AttributeSelector::id(name.into_owned()))
            .map_err(|_| argument(ruby, "selector symbol is not valid UTF-8"));
    }
    let hash = RHash::from_value(value)
        .ok_or_else(|| argument(ruby, "selector must be a String, Symbol, or Hash"))?;
    let by =
        hash_get(ruby, hash, "by").ok_or_else(|| argument(ruby, "selector requires a `by` key"))?;
    let by = ruby_key_to_string(ruby, by)?;
    let required = |key: &str| -> Result<String, Error> {
        let value = hash_get(ruby, hash, key)
            .ok_or_else(|| argument(ruby, format!("selector {by:?} requires `{key}`")))?;
        ruby_key_to_string(ruby, value)
    };
    match by.as_str() {
        "key" => Ok(AttributeSelector::key(
            required("model_id")?,
            required("attribute_id")?,
        )),
        "id" => Ok(AttributeSelector::id(required("attribute_id")?)),
        "name" => {
            let namespace_uri = hash_get(ruby, hash, "namespace_uri")
                .filter(|value| !value.is_nil())
                .map(|value| ruby_key_to_string(ruby, value))
                .transpose()?;
            Ok(AttributeSelector::Name {
                namespace_uri,
                local_name: required("local_name")?,
            })
        }
        other => Err(argument(
            ruby,
            format!("unknown selector key {other:?}; expected key, id, or name"),
        )),
    }
}

fn qualified_name_from_ruby(ruby: &Ruby, value: Value) -> Result<QualifiedName, Error> {
    if let Ok(name) = Obj::<QualifiedNameHandle>::try_convert(value) {
        return Ok(name.name.clone());
    }
    if let Some(text) = RString::from_value(value) {
        return text
            .to_string()
            .map(QualifiedName::unqualified)
            .map_err(|_| argument(ruby, "name is not valid UTF-8"));
    }
    if let Some(symbol) = Symbol::from_value(value) {
        return symbol
            .name()
            .map(|name| QualifiedName::unqualified(name.into_owned()))
            .map_err(|_| argument(ruby, "name symbol is not valid UTF-8"));
    }
    let hash = RHash::from_value(value)
        .ok_or_else(|| argument(ruby, "qualified name must be a String or Hash"))?;
    let local = hash_get(ruby, hash, "local_name")
        .ok_or_else(|| argument(ruby, "qualified name requires a local_name"))?;
    let local_name = ruby_key_to_string(ruby, local)?;
    let namespace_uri = hash_get(ruby, hash, "namespace_uri")
        .filter(|value| !value.is_nil())
        .map(|value| ruby_key_to_string(ruby, value))
        .transpose()?;
    Ok(QualifiedName {
        namespace_uri,
        local_name,
    })
}

fn optional_qualified_name(
    ruby: &Ruby,
    value: Option<Value>,
) -> Result<Option<QualifiedName>, Error> {
    match value.filter(|value| !value.is_nil()) {
        Some(value) => qualified_name_from_ruby(ruby, value).map(Some),
        None => Ok(None),
    }
}

fn required_usize(ruby: &Ruby, value: Value, label: &str) -> Result<usize, Error> {
    let integer = Integer::from_value(value)
        .ok_or_else(|| argument(ruby, format!("{label} must be an Integer")))?;
    let raw = integer
        .to_u64()
        .map_err(|_| argument(ruby, format!("{label} is out of range")))?;
    usize::try_from(raw).map_err(|_| argument(ruby, format!("{label} is out of range")))
}

fn residue_token_from_ruby(ruby: &Ruby, value: Value) -> Result<ResidueToken, Error> {
    if let Ok(token) = Obj::<ResidueTokenHandle>::try_convert(value) {
        return Ok(token.token.clone());
    }
    if let Some(name) = RString::from_value(value) {
        let kind = name
            .to_string()
            .map_err(|_| argument(ruby, "residue kind is not valid UTF-8"))?;
        return Ok(ResidueToken::new(kind, Neutral::Null));
    }
    let hash = RHash::from_value(value)
        .ok_or_else(|| argument(ruby, "residue token must be a String or Hash"))?;
    let kind_value = hash_get(ruby, hash, "kind")
        .ok_or_else(|| argument(ruby, "residue token requires a kind"))?;
    let kind = ruby_key_to_string(ruby, kind_value)?;
    let mut token = ResidueToken::new(kind, Neutral::Null);
    if let Some(name) = hash_get(ruby, hash, "name").filter(|value| !value.is_nil()) {
        token = token.with_name(qualified_name_from_ruby(ruby, name)?);
    }
    if let Some(payload) = hash_get(ruby, hash, "payload").filter(|value| !value.is_nil()) {
        token.payload = ruby_to_neutral(ruby, payload)?;
    }
    if let Some(position) = hash_get(ruby, hash, "position").filter(|value| !value.is_nil()) {
        token = token.with_position(required_usize(ruby, position, "position")?);
    }
    Ok(token)
}

fn node_id_from_ruby(ruby: &Ruby, value: Value) -> Result<NodeId, Error> {
    if let Ok(view) = Obj::<NodeViewHandle>::try_convert(value) {
        return Ok(view.handle);
    }
    if let Ok(node) = Obj::<NodeHandle>::try_convert(value) {
        return Ok(node.node.id);
    }
    let integer = Integer::from_value(value)
        .ok_or_else(|| argument(ruby, "node must be an Integer handle or NodeView"))?;
    let raw = integer
        .to_u64()
        .map_err(|_| argument(ruby, "node handle is out of range"))?;
    Ok(NodeId::new(raw))
}

fn optional_node_id(ruby: &Ruby, value: Option<Value>) -> Result<Option<NodeId>, Error> {
    match value.filter(|value| !value.is_nil()) {
        Some(value) => node_id_from_ruby(ruby, value).map(Some),
        None => Ok(None),
    }
}

fn optional_selector(
    ruby: &Ruby,
    value: Option<Value>,
) -> Result<Option<AttributeSelector>, Error> {
    match value.filter(|value| !value.is_nil()) {
        Some(value) => selector_from_ruby(ruby, value).map(Some),
        None => Ok(None),
    }
}

fn optional_usize(ruby: &Ruby, value: Option<Value>) -> Result<Option<usize>, Error> {
    match value.filter(|value| !value.is_nil()) {
        Some(value) => required_usize(ruby, value, "index").map(Some),
        None => Ok(None),
    }
}

fn required_arg(
    ruby: &Ruby,
    args: &[Value],
    index: usize,
    label: &str,
    method: &str,
) -> Result<Value, Error> {
    args.get(index)
        .copied()
        .ok_or_else(|| argument(ruby, format!("{method}: missing required argument {label}")))
}

fn check_arity(
    ruby: &Ruby,
    args: &[Value],
    min: usize,
    max: usize,
    method: &str,
) -> Result<(), Error> {
    if args.len() < min || args.len() > max {
        return Err(argument(
            ruby,
            format!(
                "{method}: expected {min}..={max} arguments, got {}",
                args.len()
            ),
        ));
    }
    Ok(())
}

fn input_from_hash(ruby: &Ruby, hash: RHash) -> Result<Option<InputValue>, Error> {
    let Some(kind_value) = hash_get(ruby, hash, "kind") else {
        return Ok(None);
    };
    let Ok(kind) = ruby_key_to_string(ruby, kind_value) else {
        return Ok(None);
    };
    match kind.as_str() {
        "null" => Ok(Some(InputValue::Null)),
        "value" => {
            let value = hash_get(ruby, hash, "value")
                .ok_or_else(|| argument(ruby, "value input requires a `value` key"))?;
            Ok(Some(InputValue::Value(ruby_to_neutral(ruby, value)?)))
        }
        "node" => {
            let node = hash_get(ruby, hash, "node")
                .ok_or_else(|| argument(ruby, "node input requires a `node` key"))?;
            Ok(Some(InputValue::Node(node_id_from_ruby(ruby, node)?)))
        }
        "collection" => {
            let items = hash_get(ruby, hash, "items")
                .and_then(RArray::from_value)
                .ok_or_else(|| argument(ruby, "collection input requires an `items` array"))?;
            let mut out = Vec::with_capacity(items.len());
            for item in items {
                out.push(ruby_to_input_element(ruby, item)?);
            }
            Ok(Some(InputValue::Collection(out)))
        }
        _ => Ok(None),
    }
}

fn graph_value_to_input(value: &GraphValue) -> InputValue {
    match value {
        GraphValue::Null => InputValue::Null,
        GraphValue::Node(node) => InputValue::Node(*node),
        other => match other.to_neutral() {
            Some(neutral) => InputValue::Value(neutral),
            None => InputValue::Null,
        },
    }
}

fn ruby_to_input_element(ruby: &Ruby, value: Value) -> Result<InputValue, Error> {
    if let Ok(view) = Obj::<NodeViewHandle>::try_convert(value) {
        return Ok(InputValue::Node(view.handle));
    }
    if let Ok(graph_value) = Obj::<GraphValueHandle>::try_convert(value) {
        return Ok(graph_value_to_input(&graph_value.value));
    }
    if let Some(hash) = RHash::from_value(value) {
        if let Some(input) = input_from_hash(ruby, hash)? {
            return Ok(input);
        }
    }
    let neutral = ruby_to_neutral(ruby, value)?;
    Ok(match neutral {
        Neutral::Null => InputValue::Null,
        other => InputValue::Value(other),
    })
}

fn ruby_to_input(ruby: &Ruby, value: Value, collection: bool) -> Result<InputValue, Error> {
    if let Ok(view) = Obj::<NodeViewHandle>::try_convert(value) {
        return Ok(InputValue::Node(view.handle));
    }
    if let Ok(graph_value) = Obj::<GraphValueHandle>::try_convert(value) {
        return Ok(graph_value_to_input(&graph_value.value));
    }
    if let Some(hash) = RHash::from_value(value) {
        if let Some(input) = input_from_hash(ruby, hash)? {
            return Ok(input);
        }
    }
    if collection {
        if let Some(array) = RArray::from_value(value) {
            let mut items = Vec::with_capacity(array.len());
            for item in array {
                items.push(ruby_to_input_element(ruby, item)?);
            }
            return Ok(InputValue::Collection(items));
        }
    }
    let neutral = ruby_to_neutral(ruby, value)?;
    Ok(InputValue::from_neutral(neutral, collection))
}

#[magnus::wrap(class = "Lutaml::Native::GraphValue", free_immediately)]
pub(crate) struct GraphValueHandle {
    value: GraphValue,
}

fn graph_value_kind_name(value: &GraphValue) -> &'static str {
    match value {
        GraphValue::Null => "null",
        GraphValue::Scalar(ScalarValue::Boolean(_)) => "boolean",
        GraphValue::Scalar(ScalarValue::Text { .. }) => "text",
        GraphValue::Raw(_) => "raw",
        GraphValue::Node(_) => "node",
    }
}

impl GraphValueHandle {
    fn kind(ruby: &Ruby, this: &Self) -> Symbol {
        ruby.to_symbol(graph_value_kind_name(&this.value))
    }

    fn null(&self) -> bool {
        matches!(self.value, GraphValue::Null)
    }

    fn scalar(&self) -> bool {
        matches!(self.value, GraphValue::Scalar(_))
    }

    fn boolean(&self) -> bool {
        matches!(self.value, GraphValue::Scalar(ScalarValue::Boolean(_)))
    }

    fn text(&self) -> bool {
        matches!(self.value, GraphValue::Scalar(ScalarValue::Text { .. }))
    }

    fn raw(&self) -> bool {
        matches!(self.value, GraphValue::Raw(_))
    }

    fn node(&self) -> bool {
        matches!(self.value, GraphValue::Node(_))
    }

    fn value(ruby: &Ruby, this: &Self) -> Result<Value, Error> {
        match &this.value {
            GraphValue::Null => Ok(ruby.qnil().as_value()),
            GraphValue::Scalar(ScalarValue::Boolean(flag)) => Ok(if *flag {
                ruby.qtrue().as_value()
            } else {
                ruby.qfalse().as_value()
            }),
            GraphValue::Scalar(ScalarValue::Text { value, .. }) => {
                Ok(ruby.str_new(value).as_value())
            }
            GraphValue::Raw(value) => neutral_to_ruby(ruby, value),
            GraphValue::Node(node) => Ok(ruby.integer_from_u64(node.raw()).as_value()),
        }
    }

    fn to_ruby(ruby: &Ruby, this: &Self) -> Result<Value, Error> {
        match &this.value {
            GraphValue::Scalar(ScalarValue::Text { builtin, value }) => {
                scalar_text_to_ruby(ruby, builtin, value)
            }
            _ => Self::value(ruby, this),
        }
    }

    fn builtin(ruby: &Ruby, this: &Self) -> Value {
        match &this.value {
            GraphValue::Scalar(ScalarValue::Text { builtin, .. }) => {
                ruby.str_new(builtin_name(builtin)).as_value()
            }
            _ => ruby.qnil().as_value(),
        }
    }

    fn node_id(ruby: &Ruby, this: &Self) -> Value {
        match &this.value {
            GraphValue::Node(node) => ruby.integer_from_u64(node.raw()).as_value(),
            _ => ruby.qnil().as_value(),
        }
    }

    fn to_h(ruby: &Ruby, this: &Self) -> Result<RHash, Error> {
        let hash = ruby.hash_new();
        match &this.value {
            GraphValue::Null => {
                hash.aset("kind", "null")?;
            }
            GraphValue::Scalar(ScalarValue::Boolean(flag)) => {
                hash.aset("kind", "boolean")?;
                hash.aset("value", *flag)?;
            }
            GraphValue::Scalar(ScalarValue::Text { builtin, value }) => {
                hash.aset("kind", "text")?;
                hash.aset("builtin", builtin_name(builtin))?;
                hash.aset("value", ruby.str_new(value))?;
            }
            GraphValue::Raw(value) => {
                hash.aset("kind", "raw")?;
                hash.aset("value", neutral_to_ruby(ruby, value)?)?;
            }
            GraphValue::Node(node) => {
                hash.aset("kind", "node")?;
                hash.aset("node", ruby.integer_from_u64(node.raw()))?;
            }
        }
        Ok(hash)
    }

    fn eq(&self, other: Value) -> bool {
        match Obj::<Self>::try_convert(other) {
            Ok(other) => self.value == other.value,
            Err(_) => false,
        }
    }

    fn hash_value(ruby: &Ruby, this: &Self) -> Result<Integer, Error> {
        Self::to_h(ruby, this)?.funcall("hash", ())
    }

    fn inspect(&self) -> String {
        match &self.value {
            GraphValue::Null => "#<Lutaml::Native::GraphValue kind=:null>".to_string(),
            GraphValue::Scalar(ScalarValue::Boolean(flag)) => {
                format!("#<Lutaml::Native::GraphValue kind=:boolean value={flag}>")
            }
            GraphValue::Scalar(ScalarValue::Text { builtin, value }) => format!(
                "#<Lutaml::Native::GraphValue kind=:text builtin={} value={value:?}>",
                builtin_name(builtin)
            ),
            GraphValue::Raw(_) => "#<Lutaml::Native::GraphValue kind=:raw>".to_string(),
            GraphValue::Node(node) => format!(
                "#<Lutaml::Native::GraphValue kind=:node node={}>",
                node.raw()
            ),
        }
    }
}

fn graph_value_to_ruby(ruby: &Ruby, value: &GraphValue) -> Value {
    ruby.obj_wrap(GraphValueHandle {
        value: value.clone(),
    })
    .as_value()
}

fn graph_value_to_hash(ruby: &Ruby, value: &GraphValue) -> Result<RHash, Error> {
    GraphValueHandle::to_h(
        ruby,
        &GraphValueHandle {
            value: value.clone(),
        },
    )
}

fn slot_value_to_hash(ruby: &Ruby, value: &SlotValue) -> Result<RHash, Error> {
    SlotValueHandle::to_h(
        ruby,
        &SlotValueHandle {
            value: value.clone(),
        },
    )
}

#[magnus::wrap(class = "Lutaml::Native::SlotValue", free_immediately)]
pub(crate) struct SlotValueHandle {
    value: SlotValue,
}

impl SlotValueHandle {
    fn kind(ruby: &Ruby, this: &Self) -> Symbol {
        ruby.to_symbol(match &this.value {
            SlotValue::Absent => "absent",
            SlotValue::Single { .. } => "single",
            SlotValue::Collection { .. } => "collection",
        })
    }

    fn absent(&self) -> bool {
        matches!(self.value, SlotValue::Absent)
    }

    fn single(&self) -> bool {
        matches!(self.value, SlotValue::Single { .. })
    }

    fn collection(&self) -> bool {
        matches!(self.value, SlotValue::Collection { .. })
    }

    fn value(ruby: &Ruby, this: &Self) -> Value {
        match &this.value {
            SlotValue::Single { value } => graph_value_to_ruby(ruby, value),
            _ => ruby.qnil().as_value(),
        }
    }

    fn items(ruby: &Ruby, this: &Self) -> Result<RArray, Error> {
        let array = ruby.ary_new_capa(match &this.value {
            SlotValue::Collection { items } => items.len(),
            _ => 0,
        });
        if let SlotValue::Collection { items } = &this.value {
            for item in items {
                array.push(graph_value_to_ruby(ruby, item))?;
            }
        }
        Ok(array)
    }

    fn to_h(ruby: &Ruby, this: &Self) -> Result<RHash, Error> {
        let hash = ruby.hash_new();
        match &this.value {
            SlotValue::Absent => {
                hash.aset("kind", "absent")?;
            }
            SlotValue::Single { value } => {
                hash.aset("kind", "single")?;
                hash.aset("value", graph_value_to_hash(ruby, value)?)?;
            }
            SlotValue::Collection { items } => {
                hash.aset("kind", "collection")?;
                let array = ruby.ary_new_capa(items.len());
                for item in items {
                    array.push(graph_value_to_hash(ruby, item)?)?;
                }
                hash.aset("items", array)?;
            }
        }
        Ok(hash)
    }

    fn eq(&self, other: Value) -> bool {
        match Obj::<Self>::try_convert(other) {
            Ok(other) => self.value == other.value,
            Err(_) => false,
        }
    }

    fn hash_value(ruby: &Ruby, this: &Self) -> Result<Integer, Error> {
        Self::to_h(ruby, this)?.funcall("hash", ())
    }

    fn inspect(&self) -> String {
        let kind = match &self.value {
            SlotValue::Absent => "absent",
            SlotValue::Single { .. } => "single",
            SlotValue::Collection { .. } => "collection",
        };
        format!("#<Lutaml::Native::SlotValue kind=:{kind}>")
    }
}

#[magnus::wrap(class = "Lutaml::Native::AttributeKey", free_immediately)]
pub(crate) struct AttributeKeyHandle {
    key: lutaml_rs::graph::AttributeKey,
}

impl AttributeKeyHandle {
    fn model_id(&self) -> &str {
        &self.key.model_id
    }

    fn attribute_id(&self) -> &str {
        &self.key.attribute_id
    }

    fn to_h(ruby: &Ruby, this: &Self) -> Result<RHash, Error> {
        let hash = ruby.hash_new();
        hash.aset("model_id", this.model_id())?;
        hash.aset("attribute_id", this.attribute_id())?;
        Ok(hash)
    }

    fn eq(&self, other: Value) -> bool {
        match Obj::<Self>::try_convert(other) {
            Ok(other) => self.key == other.key,
            Err(_) => false,
        }
    }

    fn hash_value(ruby: &Ruby, this: &Self) -> Result<Integer, Error> {
        Self::to_h(ruby, this)?.funcall("hash", ())
    }

    fn inspect(&self) -> String {
        format!(
            "#<Lutaml::Native::AttributeKey model_id={:?} attribute_id={:?}>",
            self.key.model_id, self.key.attribute_id
        )
    }
}

#[magnus::wrap(class = "Lutaml::Native::Slot", free_immediately)]
pub(crate) struct SlotHandle {
    slot: Slot,
}

impl SlotHandle {
    fn key(ruby: &Ruby, this: &Self) -> Value {
        ruby.obj_wrap(AttributeKeyHandle {
            key: this.slot.key.clone(),
        })
        .as_value()
    }

    fn name(ruby: &Ruby, this: &Self) -> Value {
        qualified_name_to_ruby(ruby, &this.slot.name)
    }

    fn value(ruby: &Ruby, this: &Self) -> Value {
        ruby.obj_wrap(SlotValueHandle {
            value: this.slot.value.clone(),
        })
        .as_value()
    }

    fn to_h(ruby: &Ruby, this: &Self) -> Result<RHash, Error> {
        let hash = ruby.hash_new();
        let key = ruby.hash_new();
        key.aset("model_id", this.slot.key.model_id.as_str())?;
        key.aset("attribute_id", this.slot.key.attribute_id.as_str())?;
        hash.aset("key", key)?;
        hash.aset("name", qualified_name_hash(ruby, &this.slot.name)?)?;
        hash.aset("value", slot_value_to_hash(ruby, &this.slot.value)?)?;
        Ok(hash)
    }

    fn eq(&self, other: Value) -> bool {
        match Obj::<Self>::try_convert(other) {
            Ok(other) => self.slot == other.slot,
            Err(_) => false,
        }
    }

    fn hash_value(ruby: &Ruby, this: &Self) -> Result<Integer, Error> {
        Self::to_h(ruby, this)?.funcall("hash", ())
    }

    fn inspect(&self) -> String {
        format!(
            "#<Lutaml::Native::Slot model_id={:?} attribute_id={:?}>",
            self.slot.key.model_id, self.slot.key.attribute_id
        )
    }
}

fn slot_to_ruby(ruby: &Ruby, slot: &Slot) -> Result<Value, Error> {
    Ok(ruby.obj_wrap(SlotHandle { slot: slot.clone() }).as_value())
}

#[magnus::wrap(class = "Lutaml::Native::Link", free_immediately)]
pub(crate) struct LinkHandle {
    link: Link,
}

impl LinkHandle {
    fn from(&self) -> u64 {
        self.link.from.raw()
    }

    fn to(&self) -> u64 {
        self.link.to.raw()
    }

    fn label(ruby: &Ruby, this: &Self) -> Value {
        match &this.link.label {
            Some(label) => qualified_name_to_ruby(ruby, label),
            None => ruby.qnil().as_value(),
        }
    }

    fn to_h(ruby: &Ruby, this: &Self) -> Result<RHash, Error> {
        let hash = ruby.hash_new();
        hash.aset("from", ruby.integer_from_u64(this.link.from.raw()))?;
        hash.aset("to", ruby.integer_from_u64(this.link.to.raw()))?;
        if let Some(label) = &this.link.label {
            hash.aset("label", qualified_name_hash(ruby, label)?)?;
        }
        Ok(hash)
    }

    fn eq(&self, other: Value) -> bool {
        match Obj::<Self>::try_convert(other) {
            Ok(other) => self.link == other.link,
            Err(_) => false,
        }
    }

    fn hash_value(ruby: &Ruby, this: &Self) -> Result<Integer, Error> {
        Self::to_h(ruby, this)?.funcall("hash", ())
    }

    fn inspect(&self) -> String {
        format!(
            "#<Lutaml::Native::Link from={} to={}>",
            self.link.from.raw(),
            self.link.to.raw()
        )
    }
}

fn link_to_ruby(ruby: &Ruby, link: &Link) -> Value {
    ruby.obj_wrap(LinkHandle { link: link.clone() }).as_value()
}

#[magnus::wrap(class = "Lutaml::Native::ResidueToken", free_immediately)]
pub(crate) struct ResidueTokenHandle {
    token: ResidueToken,
}

impl ResidueTokenHandle {
    fn kind(&self) -> &str {
        &self.token.kind
    }

    fn name(ruby: &Ruby, this: &Self) -> Value {
        match &this.token.name {
            Some(name) => qualified_name_to_ruby(ruby, name),
            None => ruby.qnil().as_value(),
        }
    }

    fn payload(ruby: &Ruby, this: &Self) -> Result<Value, Error> {
        neutral_to_ruby(ruby, &this.token.payload)
    }

    fn position(ruby: &Ruby, this: &Self) -> Value {
        match this.token.position {
            Some(position) => ruby.integer_from_u64(position as u64).as_value(),
            None => ruby.qnil().as_value(),
        }
    }

    fn to_h(ruby: &Ruby, this: &Self) -> Result<RHash, Error> {
        let hash = ruby.hash_new();
        hash.aset("kind", ruby.str_new(&this.token.kind))?;
        if let Some(name) = &this.token.name {
            hash.aset("name", qualified_name_hash(ruby, name)?)?;
        }
        hash.aset("payload", neutral_to_ruby(ruby, &this.token.payload)?)?;
        if let Some(position) = this.token.position {
            hash.aset("position", ruby.integer_from_u64(position as u64))?;
        }
        Ok(hash)
    }

    fn eq(&self, other: Value) -> bool {
        match Obj::<Self>::try_convert(other) {
            Ok(other) => self.token == other.token,
            Err(_) => false,
        }
    }

    fn hash_value(ruby: &Ruby, this: &Self) -> Result<Integer, Error> {
        Self::to_h(ruby, this)?.funcall("hash", ())
    }

    fn inspect(&self) -> String {
        format!("#<Lutaml::Native::ResidueToken kind={:?}>", self.token.kind)
    }
}

fn residue_to_ruby(ruby: &Ruby, token: &ResidueToken) -> Value {
    ruby.obj_wrap(ResidueTokenHandle {
        token: token.clone(),
    })
    .as_value()
}

#[magnus::wrap(class = "Lutaml::Native::Node", free_immediately)]
pub(crate) struct NodeHandle {
    node: Node,
}

impl NodeHandle {
    fn id(&self) -> u64 {
        self.node.id.raw()
    }

    fn model_id(&self) -> &str {
        &self.node.model_id
    }

    fn name(ruby: &Ruby, this: &Self) -> Value {
        qualified_name_to_ruby(ruby, &this.node.name)
    }

    fn namespace_prefix(ruby: &Ruby, this: &Self) -> Value {
        optional_str(ruby, this.node.namespace_prefix.as_deref())
    }

    fn slots(ruby: &Ruby, this: &Self) -> Result<RArray, Error> {
        let array = ruby.ary_new_capa(this.node.slots.len());
        for slot in &this.node.slots {
            array.push(slot_to_ruby(ruby, slot)?)?;
        }
        Ok(array)
    }

    fn children(ruby: &Ruby, this: &Self) -> Result<RArray, Error> {
        let array = ruby.ary_new_capa(this.node.children.len());
        for child in &this.node.children {
            array.push(ruby.integer_from_u64(child.raw()))?;
        }
        Ok(array)
    }

    fn links(ruby: &Ruby, this: &Self) -> Result<RArray, Error> {
        let array = ruby.ary_new_capa(this.node.links.len());
        for edge in &this.node.links {
            let link = Link::new(this.node.id, edge.to, edge.label.clone());
            array.push(link_to_ruby(ruby, &link))?;
        }
        Ok(array)
    }

    fn residue(ruby: &Ruby, this: &Self) -> Result<RArray, Error> {
        let array = ruby.ary_new_capa(this.node.residue.len());
        for token in &this.node.residue {
            array.push(residue_to_ruby(ruby, token))?;
        }
        Ok(array)
    }

    fn to_h(ruby: &Ruby, this: &Self) -> Result<RHash, Error> {
        let hash = ruby.hash_new();
        hash.aset("id", ruby.integer_from_u64(this.node.id.raw()))?;
        hash.aset("model_id", ruby.str_new(&this.node.model_id))?;
        hash.aset("name", qualified_name_hash(ruby, &this.node.name)?)?;
        if let Some(prefix) = &this.node.namespace_prefix {
            hash.aset("namespace_prefix", ruby.str_new(prefix))?;
        }
        let slots = ruby.ary_new_capa(this.node.slots.len());
        for slot in &this.node.slots {
            slots.push(SlotHandle::to_h(ruby, &SlotHandle { slot: slot.clone() })?)?;
        }
        hash.aset("slots", slots)?;
        let children = ruby.ary_new_capa(this.node.children.len());
        for child in &this.node.children {
            children.push(ruby.integer_from_u64(child.raw()))?;
        }
        hash.aset("children", children)?;
        let links = ruby.ary_new_capa(this.node.links.len());
        for edge in &this.node.links {
            let link = ruby.hash_new();
            link.aset("to", ruby.integer_from_u64(edge.to.raw()))?;
            if let Some(label) = &edge.label {
                link.aset("label", qualified_name_hash(ruby, label)?)?;
            }
            links.push(link)?;
        }
        hash.aset("links", links)?;
        let residue = ruby.ary_new_capa(this.node.residue.len());
        for token in &this.node.residue {
            residue.push(ResidueTokenHandle::to_h(
                ruby,
                &ResidueTokenHandle {
                    token: token.clone(),
                },
            )?)?;
        }
        hash.aset("residue", residue)?;
        Ok(hash)
    }

    fn eq(&self, other: Value) -> bool {
        match Obj::<Self>::try_convert(other) {
            Ok(other) => self.node == other.node,
            Err(_) => false,
        }
    }

    fn hash_value(ruby: &Ruby, this: &Self) -> Result<Integer, Error> {
        Self::to_h(ruby, this)?.funcall("hash", ())
    }

    fn inspect(&self) -> String {
        format!(
            "#<Lutaml::Native::Node id={} model_id={:?} local_name={:?}>",
            self.node.id.raw(),
            self.node.model_id,
            self.node.name.local_name
        )
    }
}

fn node_to_ruby(ruby: &Ruby, node: &Node) -> Result<Value, Error> {
    Ok(ruby.obj_wrap(NodeHandle { node: node.clone() }).as_value())
}

fn value_to_ruby(ruby: &Ruby, state: &Arc<GraphState>, value: &GraphValue) -> Result<Value, Error> {
    match value {
        GraphValue::Null => Ok(ruby.qnil().as_value()),
        GraphValue::Scalar(ScalarValue::Boolean(flag)) => Ok(if *flag {
            ruby.qtrue().as_value()
        } else {
            ruby.qfalse().as_value()
        }),
        GraphValue::Scalar(ScalarValue::Text { builtin, value }) => {
            let builtin: BuiltinType = builtin.clone();
            scalar_text_to_ruby(ruby, &builtin, value)
        }
        GraphValue::Raw(value) => neutral_to_ruby(ruby, value),
        GraphValue::Node(node) => Ok(ruby
            .obj_wrap(NodeViewHandle {
                state: Arc::clone(state),
                handle: *node,
            })
            .as_value()),
    }
}

fn get_result_to_ruby(
    ruby: &Ruby,
    state: &Arc<GraphState>,
    result: &GetResult,
) -> Result<Value, Error> {
    match result {
        GetResult::Node { node } => Ok(ruby
            .obj_wrap(NodeViewHandle {
                state: Arc::clone(state),
                handle: node.id,
            })
            .as_value()),
        GetResult::Slot { slot } => slot_to_ruby(ruby, slot),
        GetResult::Value { value } => value_to_ruby(ruby, state, value),
        GetResult::NodeIds { nodes } => {
            let array = ruby.ary_new_capa(nodes.len());
            for node in nodes {
                array.push(ruby.obj_wrap(NodeViewHandle {
                    state: Arc::clone(state),
                    handle: *node,
                }))?;
            }
            Ok(array.as_value())
        }
        GetResult::Links { links } => {
            let array = ruby.ary_new_capa(links.len());
            for link in links {
                array.push(link_to_ruby(ruby, link))?;
            }
            Ok(array.as_value())
        }
        GetResult::Residue { tokens } => {
            let array = ruby.ary_new_capa(tokens.len());
            for token in tokens {
                array.push(residue_to_ruby(ruby, token))?;
            }
            Ok(array.as_value())
        }
    }
}

fn path_collection(graph: &InstanceGraph, path: &str) -> Result<bool, KernelGraphError> {
    let parsed = GraphPath::parse(path)?;
    let lens = graph.compile_path(&parsed)?;
    if let Some((node, key, _)) = lens.owner() {
        if matches!(lens.kind, LensKind::Attribute { .. }) {
            let selector = AttributeSelector::key(key.model_id.clone(), key.attribute_id.clone());
            return Ok(graph.attribute_spec(node, &selector)?.collection);
        }
    }
    Ok(false)
}

fn add_residue(ruby: &Ruby, state: &GraphState, node: NodeId, token: Value) -> Result<(), Error> {
    let token = residue_token_from_ruby(ruby, token)?;
    state.apply(ruby, Operation::AddResidue { node, token })?;
    Ok(())
}

// ---- Graph construction ----------------------------------------------------

pub(crate) fn new_graph(ruby: &Ruby, schema: Value) -> Result<Obj<GraphHandle>, Error> {
    let json = neutral_json_from_ruby(ruby, schema)?;
    let graph =
        InstanceGraph::from_schema_json(&json).map_err(|error| graph_error(ruby, &error))?;
    Ok(ruby.obj_wrap(GraphHandle {
        state: GraphState::new(graph),
    }))
}

pub(crate) fn from_schema(ruby: &Ruby, schema: Value) -> Result<Obj<GraphHandle>, Error> {
    new_graph(ruby, schema)
}

pub(crate) fn from_snapshot(ruby: &Ruby, snapshot: Value) -> Result<Obj<GraphHandle>, Error> {
    let json = neutral_json_from_ruby(ruby, snapshot)?;
    let graph = InstanceGraph::from_json(&json).map_err(|error| graph_error(ruby, &error))?;
    Ok(ruby.obj_wrap(GraphHandle {
        state: GraphState::new(graph),
    }))
}

// ---- Graph methods ---------------------------------------------------------

impl GraphHandle {
    pub(crate) fn schema_json(ruby: &Ruby, this: &GraphHandle) -> Result<String, Error> {
        this.state.with_graph(ruby, |graph| graph.schema_json())
    }

    pub(crate) fn schema(ruby: &Ruby, this: &GraphHandle) -> Result<Value, Error> {
        let json = GraphHandle::schema_json(ruby, this)?;
        let value =
            Neutral::parse_json(&json).map_err(|error| argument(ruby, error.to_string()))?;
        neutral_to_ruby(ruby, &value)
    }

    pub(crate) fn snapshot_json(ruby: &Ruby, this: &GraphHandle) -> Result<String, Error> {
        this.state.with_graph(ruby, |graph| graph.to_json())
    }

    pub(crate) fn revision(ruby: &Ruby, this: &GraphHandle) -> Result<u64, Error> {
        this.state.with_graph(ruby, |graph| Ok(graph.revision()))
    }

    pub(crate) fn root(ruby: &Ruby, this: &GraphHandle) -> Result<Value, Error> {
        let root = this.state.with_graph(ruby, |graph| Ok(graph.root()))?;
        Ok(match root {
            Some(handle) => this.node_view(ruby, handle),
            None => ruby.qnil().as_value(),
        })
    }

    pub(crate) fn node_ids(ruby: &Ruby, this: &GraphHandle) -> Result<RArray, Error> {
        let ids = this.state.with_graph(ruby, |graph| {
            Ok(graph
                .nodes()
                .keys()
                .map(|node| node.raw())
                .collect::<Vec<_>>())
        })?;
        let array = ruby.ary_new_capa(ids.len());
        for id in ids {
            array.push(ruby.integer_from_u64(id))?;
        }
        Ok(array)
    }

    pub(crate) fn node(ruby: &Ruby, this: &GraphHandle, node: Value) -> Result<Value, Error> {
        let handle = node_id_from_ruby(ruby, node)?;
        this.state.with_graph(ruby, |graph| {
            graph.require_node(handle)?;
            Ok(())
        })?;
        Ok(this.node_view(ruby, handle))
    }

    pub(crate) fn nodes(ruby: &Ruby, this: &GraphHandle) -> Result<RArray, Error> {
        let ids = GraphHandle::node_ids(ruby, this)?;
        let array = ruby.ary_new_capa(ids.len());
        for id in ids {
            let raw = Integer::from_value(id)
                .ok_or_else(|| argument(ruby, "node id must be an Integer"))?
                .to_u64()
                .map_err(|_| argument(ruby, "node id is out of range"))?;
            array.push(this.node_view(ruby, NodeId::new(raw)))?;
        }
        Ok(array)
    }

    pub(crate) fn execute_json(
        ruby: &Ruby,
        this: &GraphHandle,
        request_json: Value,
    ) -> Result<String, Error> {
        let text = ruby_string(ruby, request_json, "request_json")?;
        let mut graph = this.state.lock();
        Ok(graph.execute_json(&text))
    }

    pub(crate) fn apply(ruby: &Ruby, this: &GraphHandle, operation: Value) -> Result<Value, Error> {
        let operation_json = if let Some(text) = RString::from_value(operation) {
            text.to_string()
                .map_err(|_| argument(ruby, "operation string is not valid UTF-8"))?
        } else {
            ruby_to_neutral(ruby, operation)?.to_json_string()
        };
        let request = format!("{{\"operation\":{operation_json}}}");
        let response = {
            let mut graph = this.state.lock();
            graph.execute_json(&request)
        };
        let parsed = Neutral::parse_json(&response)
            .map_err(|error| argument(ruby, format!("invalid response: {error}")))?;
        if parsed.get("ok").and_then(Neutral::as_bool) == Some(true) {
            let result = parsed.get("result").cloned().unwrap_or(Neutral::Null);
            neutral_to_ruby(ruby, &result)
        } else {
            let error = parsed.get("error").cloned().unwrap_or(Neutral::Null);
            let code = error
                .get("code")
                .and_then(Neutral::as_str)
                .unwrap_or("invalid_operation")
                .to_owned();
            let message = error
                .get("message")
                .and_then(Neutral::as_str)
                .unwrap_or("graph operation failed")
                .to_owned();
            let node = error
                .get("node")
                .and_then(Neutral::as_number)
                .and_then(|value| value.parse::<u64>().ok());
            let attribute = error
                .get("attribute")
                .and_then(Neutral::as_str)
                .map(str::to_owned);
            let path = error
                .get("path")
                .and_then(Neutral::as_str)
                .map(str::to_owned);
            Err(graph_error_fields(
                ruby,
                &code,
                &format!("{code}: {message}"),
                node,
                attribute,
                path,
            ))
        }
    }

    pub(crate) fn create(ruby: &Ruby, this: &GraphHandle, args: &[Value]) -> Result<Value, Error> {
        check_arity(ruby, args, 1, 6, "Graph#create")?;
        let model_id = ruby_string(
            ruby,
            required_arg(ruby, args, 0, "model_id", "Graph#create")?,
            "model_id",
        )?;
        let mut name_value = args.get(1).copied();
        let mut prefix_value = args.get(2).copied();
        let mut parent_value = args.get(3).copied();
        let mut attribute_value = args.get(4).copied();
        let mut index_value = args.get(5).copied();
        if args.len() == 2 {
            if let Some(options) = RHash::from_value(args[1]) {
                let option = |key: &str| {
                    options
                        .get(ruby.to_symbol(key))
                        .or_else(|| options.get(key))
                };
                name_value = option("name");
                prefix_value = option("namespace_prefix");
                parent_value = option("parent");
                attribute_value = option("attribute");
                index_value = option("index");
            }
        }
        let name = match name_value.filter(|value| !value.is_nil()) {
            Some(value) => Some(qualified_name_from_ruby(ruby, value)?),
            None => None,
        };
        let namespace_prefix = match prefix_value.filter(|value| !value.is_nil()) {
            Some(value) => Some(ruby_string(ruby, value, "namespace_prefix")?),
            None => None,
        };
        let parent = optional_node_id(ruby, parent_value)?;
        let attribute = optional_selector(ruby, attribute_value)?;
        let index = optional_usize(ruby, index_value)?;
        let result = this.state.apply(
            ruby,
            Operation::Create {
                model_id,
                name,
                namespace_prefix,
                parent,
                attribute,
                index,
            },
        )?;
        match result {
            OpResult::Created { node } => Ok(this.node_view(ruby, node)),
            other => Err(argument(
                ruby,
                format!("unexpected create result: {other:?}"),
            )),
        }
    }

    pub(crate) fn get_attribute(
        ruby: &Ruby,
        this: &GraphHandle,
        node: Value,
        selector: Value,
    ) -> Result<Value, Error> {
        let node = node_id_from_ruby(ruby, node)?;
        let selector = selector_from_ruby(ruby, selector)?;
        let slot = this
            .state
            .with_graph(ruby, |graph| graph.get_attribute(node, &selector))?;
        slot_to_ruby(ruby, &slot)
    }

    pub(crate) fn set_attribute(
        ruby: &Ruby,
        this: &GraphHandle,
        node: Value,
        selector: Value,
        value: Value,
    ) -> Result<(), Error> {
        let node = node_id_from_ruby(ruby, node)?;
        let selector = selector_from_ruby(ruby, selector)?;
        let collection = this.state.with_graph(ruby, |graph| {
            Ok(graph.attribute_spec(node, &selector)?.collection)
        })?;
        let value = ruby_to_input(ruby, value, collection)?;
        this.state.apply(
            ruby,
            Operation::Set {
                address: Address::attribute(node, selector),
                value,
            },
        )?;
        Ok(())
    }

    pub(crate) fn remove_attribute(
        ruby: &Ruby,
        this: &GraphHandle,
        node: Value,
        selector: Value,
    ) -> Result<(), Error> {
        let node = node_id_from_ruby(ruby, node)?;
        let selector = selector_from_ruby(ruby, selector)?;
        this.state.apply(
            ruby,
            Operation::Remove {
                address: Address::attribute(node, selector),
            },
        )?;
        Ok(())
    }

    pub(crate) fn clear_attribute(
        ruby: &Ruby,
        this: &GraphHandle,
        node: Value,
        selector: Value,
    ) -> Result<(), Error> {
        let node = node_id_from_ruby(ruby, node)?;
        let selector = selector_from_ruby(ruby, selector)?;
        this.state.apply(
            ruby,
            Operation::Clear {
                address: Address::attribute(node, selector),
            },
        )?;
        Ok(())
    }

    pub(crate) fn insert(ruby: &Ruby, this: &GraphHandle, args: &[Value]) -> Result<(), Error> {
        check_arity(ruby, args, 3, 4, "Graph#insert")?;
        let node = node_id_from_ruby(ruby, args[0])?;
        let selector = selector_from_ruby(ruby, args[1])?;
        let value = ruby_to_input_element(ruby, args[2])?;
        let index = optional_usize(ruby, args.get(3).copied())?;
        this.state.apply(
            ruby,
            Operation::Insert {
                address: Address::attribute(node, selector),
                index,
                value,
            },
        )?;
        Ok(())
    }

    pub(crate) fn get_entry(
        ruby: &Ruby,
        this: &GraphHandle,
        node: Value,
        selector: Value,
        index: Value,
    ) -> Result<Value, Error> {
        let node = node_id_from_ruby(ruby, node)?;
        let selector = selector_from_ruby(ruby, selector)?;
        let index = required_usize(ruby, index, "index")?;
        let value = this
            .state
            .with_graph(ruby, |graph| graph.get_entry(node, &selector, index))?;
        Ok(graph_value_to_ruby(ruby, &value))
    }

    pub(crate) fn set_entry(
        ruby: &Ruby,
        this: &GraphHandle,
        node: Value,
        selector: Value,
        index: Value,
        value: Value,
    ) -> Result<(), Error> {
        let node = node_id_from_ruby(ruby, node)?;
        let selector = selector_from_ruby(ruby, selector)?;
        let index = required_usize(ruby, index, "index")?;
        let value = ruby_to_input_element(ruby, value)?;
        this.state.apply(
            ruby,
            Operation::Set {
                address: Address::entry(node, selector, index),
                value,
            },
        )?;
        Ok(())
    }

    pub(crate) fn remove_entry(
        ruby: &Ruby,
        this: &GraphHandle,
        node: Value,
        selector: Value,
        index: Value,
    ) -> Result<(), Error> {
        let node = node_id_from_ruby(ruby, node)?;
        let selector = selector_from_ruby(ruby, selector)?;
        let index = required_usize(ruby, index, "index")?;
        this.state.apply(
            ruby,
            Operation::Remove {
                address: Address::entry(node, selector, index),
            },
        )?;
        Ok(())
    }

    pub(crate) fn move_entry(
        ruby: &Ruby,
        this: &GraphHandle,
        node: Value,
        selector: Value,
        from: Value,
        to: Value,
    ) -> Result<(), Error> {
        let node = node_id_from_ruby(ruby, node)?;
        let selector = selector_from_ruby(ruby, selector)?;
        let from = required_usize(ruby, from, "from")?;
        let to = required_usize(ruby, to, "to")?;
        this.state.apply(
            ruby,
            Operation::Move {
                address: Address::attribute(node, selector),
                from,
                to,
            },
        )?;
        Ok(())
    }

    pub(crate) fn attach_child(
        ruby: &Ruby,
        this: &GraphHandle,
        args: &[Value],
    ) -> Result<(), Error> {
        check_arity(ruby, args, 2, 3, "Graph#attach_child")?;
        let parent = node_id_from_ruby(ruby, args[0])?;
        let child = node_id_from_ruby(ruby, args[1])?;
        let index = optional_usize(ruby, args.get(2).copied())?;
        this.state.apply(
            ruby,
            Operation::Insert {
                address: Address::Children { node: parent },
                index,
                value: InputValue::Node(child),
            },
        )?;
        Ok(())
    }

    pub(crate) fn remove_child(
        ruby: &Ruby,
        this: &GraphHandle,
        parent: Value,
        index: Value,
    ) -> Result<(), Error> {
        let parent = node_id_from_ruby(ruby, parent)?;
        let index = required_usize(ruby, index, "index")?;
        this.state.apply(
            ruby,
            Operation::Remove {
                address: Address::Child {
                    node: parent,
                    index,
                },
            },
        )?;
        Ok(())
    }

    pub(crate) fn move_child(
        ruby: &Ruby,
        this: &GraphHandle,
        parent: Value,
        from: Value,
        to: Value,
    ) -> Result<(), Error> {
        let parent = node_id_from_ruby(ruby, parent)?;
        let from = required_usize(ruby, from, "from")?;
        let to = required_usize(ruby, to, "to")?;
        this.state.apply(
            ruby,
            Operation::Move {
                address: Address::Children { node: parent },
                from,
                to,
            },
        )?;
        Ok(())
    }

    pub(crate) fn clear_children(
        ruby: &Ruby,
        this: &GraphHandle,
        node: Value,
    ) -> Result<(), Error> {
        let node = node_id_from_ruby(ruby, node)?;
        this.state.apply(
            ruby,
            Operation::Clear {
                address: Address::Children { node },
            },
        )?;
        Ok(())
    }

    pub(crate) fn children(ruby: &Ruby, this: &GraphHandle, node: Value) -> Result<RArray, Error> {
        let node = node_id_from_ruby(ruby, node)?;
        let ids = this.state.with_graph(ruby, |graph| {
            graph.children_of(node).map(|ids| ids.to_vec())
        })?;
        let array = ruby.ary_new_capa(ids.len());
        for handle in ids {
            array.push(this.node_view(ruby, handle))?;
        }
        Ok(array)
    }

    pub(crate) fn link(ruby: &Ruby, this: &GraphHandle, args: &[Value]) -> Result<(), Error> {
        check_arity(ruby, args, 2, 3, "Graph#link")?;
        let from = node_id_from_ruby(ruby, args[0])?;
        let to = node_id_from_ruby(ruby, args[1])?;
        let label = optional_qualified_name(ruby, args.get(2).copied())?;
        this.state
            .apply(ruby, Operation::Link { from, to, label })?;
        Ok(())
    }

    pub(crate) fn unlink(ruby: &Ruby, this: &GraphHandle, args: &[Value]) -> Result<(), Error> {
        check_arity(ruby, args, 2, 3, "Graph#unlink")?;
        let from = node_id_from_ruby(ruby, args[0])?;
        let to = node_id_from_ruby(ruby, args[1])?;
        let label = optional_qualified_name(ruby, args.get(2).copied())?;
        this.state
            .apply(ruby, Operation::Unlink { from, to, label })?;
        Ok(())
    }

    pub(crate) fn links(ruby: &Ruby, this: &GraphHandle, node: Value) -> Result<Value, Error> {
        let node = node_id_from_ruby(ruby, node)?;
        let links = this.state.with_graph(ruby, |graph| graph.links_of(node))?;
        let array = ruby.ary_new_capa(links.len());
        for link in &links {
            array.push(link_to_ruby(ruby, link))?;
        }
        Ok(array.as_value())
    }

    pub(crate) fn clear_links(ruby: &Ruby, this: &GraphHandle, node: Value) -> Result<(), Error> {
        let node = node_id_from_ruby(ruby, node)?;
        this.state.apply(
            ruby,
            Operation::Clear {
                address: Address::Links { node },
            },
        )?;
        Ok(())
    }

    pub(crate) fn add_residue(
        ruby: &Ruby,
        this: &GraphHandle,
        node: Value,
        token: Value,
    ) -> Result<(), Error> {
        let node = node_id_from_ruby(ruby, node)?;
        add_residue(ruby, &this.state, node, token)
    }

    pub(crate) fn residue(ruby: &Ruby, this: &GraphHandle, node: Value) -> Result<Value, Error> {
        let node = node_id_from_ruby(ruby, node)?;
        let tokens = this
            .state
            .with_graph(ruby, |graph| Ok(graph.residue_of(node)?.to_vec()))?;
        let array = ruby.ary_new_capa(tokens.len());
        for token in &tokens {
            array.push(residue_to_ruby(ruby, token))?;
        }
        Ok(array.as_value())
    }

    pub(crate) fn clear_residue(ruby: &Ruby, this: &GraphHandle, node: Value) -> Result<(), Error> {
        let node = node_id_from_ruby(ruby, node)?;
        this.state.apply(
            ruby,
            Operation::Clear {
                address: Address::Residue { node },
            },
        )?;
        Ok(())
    }

    pub(crate) fn clear_node(ruby: &Ruby, this: &GraphHandle, node: Value) -> Result<(), Error> {
        let node = node_id_from_ruby(ruby, node)?;
        this.state.apply(
            ruby,
            Operation::Clear {
                address: Address::Node { node },
            },
        )?;
        Ok(())
    }

    pub(crate) fn remove_node(ruby: &Ruby, this: &GraphHandle, node: Value) -> Result<(), Error> {
        let node = node_id_from_ruby(ruby, node)?;
        this.state.apply(
            ruby,
            Operation::Remove {
                address: Address::Node { node },
            },
        )?;
        Ok(())
    }

    pub(crate) fn set_root(ruby: &Ruby, this: &GraphHandle, node: Value) -> Result<(), Error> {
        let node = node_id_from_ruby(ruby, node)?;
        let mut graph = this.state.lock();
        graph
            .set_root(node)
            .map_err(|error| graph_error(ruby, &error))?;
        Ok(())
    }

    pub(crate) fn compile_path(
        ruby: &Ruby,
        this: &GraphHandle,
        path: Value,
    ) -> Result<Value, Error> {
        let path = ruby_string(ruby, path, "path")?;
        let lens = this.state.with_graph(ruby, |graph| {
            let parsed = GraphPath::parse(&path)?;
            graph.compile_path(&parsed)
        })?;
        neutral_to_ruby(ruby, &lens.to_neutral())
    }

    pub(crate) fn get_path(ruby: &Ruby, this: &GraphHandle, path: Value) -> Result<Value, Error> {
        let path = ruby_string(ruby, path, "path")?;
        let result = this.state.apply(
            ruby,
            Operation::Get {
                address: Address::path(path),
            },
        )?;
        match result {
            OpResult::Got { result } => get_result_to_ruby(ruby, &this.state, &result),
            other => Err(argument(ruby, format!("unexpected get result: {other:?}"))),
        }
    }

    pub(crate) fn set_path(
        ruby: &Ruby,
        this: &GraphHandle,
        path: Value,
        value: Value,
    ) -> Result<(), Error> {
        let path = ruby_string(ruby, path, "path")?;
        let collection = this
            .state
            .with_graph(ruby, |graph| path_collection(graph, &path))?;
        let value = ruby_to_input(ruby, value, collection)?;
        this.state.apply(
            ruby,
            Operation::Set {
                address: Address::path(path),
                value,
            },
        )?;
        Ok(())
    }

    pub(crate) fn insert_path(
        ruby: &Ruby,
        this: &GraphHandle,
        args: &[Value],
    ) -> Result<(), Error> {
        check_arity(ruby, args, 2, 3, "Graph#insert_path")?;
        let path = ruby_string(ruby, args[0], "path")?;
        let value = ruby_to_input_element(ruby, args[1])?;
        let index = optional_usize(ruby, args.get(2).copied())?;
        this.state.apply(
            ruby,
            Operation::Insert {
                address: Address::path(path),
                index,
                value,
            },
        )?;
        Ok(())
    }

    pub(crate) fn remove_path(ruby: &Ruby, this: &GraphHandle, path: Value) -> Result<(), Error> {
        let path = ruby_string(ruby, path, "path")?;
        this.state.apply(
            ruby,
            Operation::Remove {
                address: Address::path(path),
            },
        )?;
        Ok(())
    }

    pub(crate) fn move_path(
        ruby: &Ruby,
        this: &GraphHandle,
        path: Value,
        from: Value,
        to: Value,
    ) -> Result<(), Error> {
        let path = ruby_string(ruby, path, "path")?;
        let from = required_usize(ruby, from, "from")?;
        let to = required_usize(ruby, to, "to")?;
        this.state.apply(
            ruby,
            Operation::Move {
                address: Address::path(path),
                from,
                to,
            },
        )?;
        Ok(())
    }

    pub(crate) fn clear_path(ruby: &Ruby, this: &GraphHandle, path: Value) -> Result<(), Error> {
        let path = ruby_string(ruby, path, "path")?;
        this.state.apply(
            ruby,
            Operation::Clear {
                address: Address::path(path),
            },
        )?;
        Ok(())
    }

    pub(crate) fn dirty(ruby: &Ruby, this: &GraphHandle) -> Result<Value, Error> {
        let value = this.state.with_graph(ruby, |graph| graph.dirty_value())?;
        neutral_to_ruby(ruby, &value)
    }

    pub(crate) fn mutation_log(ruby: &Ruby, this: &GraphHandle) -> Result<Value, Error> {
        let value = this
            .state
            .with_graph(ruby, |graph| graph.mutation_log_value())?;
        let json: serde_json::Value = value.into();
        let records: Vec<MutationRecord> = serde_json::from_value(json)
            .map_err(|error| argument(ruby, format!("invalid mutation log: {error}")))?;
        let array = ruby.ary_new_capa(records.len());
        for record in records {
            array.push(ruby.obj_wrap(MutationRecordHandle { record }))?;
        }
        Ok(array.as_value())
    }

    pub(crate) fn clear_dirty(&self) {
        let mut graph = self.state.lock();
        graph.clear_dirty();
    }
}

// ---- Node view methods -----------------------------------------------------

impl NodeViewHandle {
    pub(crate) fn handle(&self) -> u64 {
        self.handle.raw()
    }

    pub(crate) fn node_id(&self) -> u64 {
        self.handle.raw()
    }

    pub(crate) fn model_id(ruby: &Ruby, this: &NodeViewHandle) -> Result<String, Error> {
        this.state.with_graph(ruby, |graph| {
            Ok(graph.require_node(this.handle)?.model_id.clone())
        })
    }

    pub(crate) fn name(ruby: &Ruby, this: &NodeViewHandle) -> Result<Value, Error> {
        let name = this.state.with_graph(ruby, |graph| {
            Ok(graph.require_node(this.handle)?.name.clone())
        })?;
        Ok(qualified_name_to_ruby(ruby, &name))
    }

    pub(crate) fn namespace_prefix(ruby: &Ruby, this: &NodeViewHandle) -> Result<Value, Error> {
        let prefix = this.state.with_graph(ruby, |graph| {
            Ok(graph.require_node(this.handle)?.namespace_prefix.clone())
        })?;
        Ok(match prefix {
            Some(prefix) => ruby.str_new(&prefix).as_value(),
            None => ruby.qnil().as_value(),
        })
    }

    pub(crate) fn node(ruby: &Ruby, this: &NodeViewHandle) -> Result<Value, Error> {
        let node = this
            .state
            .with_graph(ruby, |graph| Ok(graph.require_node(this.handle)?.clone()))?;
        node_to_ruby(ruby, &node)
    }

    pub(crate) fn eq(&self, other: Value) -> bool {
        match Obj::<NodeViewHandle>::try_convert(other) {
            Ok(other) => other.handle == self.handle && Arc::ptr_eq(&other.state, &self.state),
            Err(_) => false,
        }
    }

    pub(crate) fn shares_node(&self, other: Value) -> bool {
        match Obj::<NodeViewHandle>::try_convert(other) {
            Ok(other) => other.handle == self.handle,
            Err(_) => false,
        }
    }

    pub(crate) fn hash_value(ruby: &Ruby, this: &NodeViewHandle) -> Integer {
        ruby.integer_from_u64(this.handle.raw())
    }

    pub(crate) fn to_s(&self) -> String {
        format!("#<Lutaml::Native::NodeView {}>", self.handle.raw())
    }

    pub(crate) fn attribute(
        ruby: &Ruby,
        this: &NodeViewHandle,
        selector: Value,
    ) -> Result<Value, Error> {
        let selector = selector_from_ruby(ruby, selector)?;
        let slot = this
            .state
            .with_graph(ruby, |graph| graph.get_attribute(this.handle, &selector))?;
        slot_to_ruby(ruby, &slot)
    }

    pub(crate) fn set_attribute(
        ruby: &Ruby,
        this: &NodeViewHandle,
        selector: Value,
        value: Value,
    ) -> Result<(), Error> {
        let selector = selector_from_ruby(ruby, selector)?;
        let collection = this.state.with_graph(ruby, |graph| {
            Ok(graph.attribute_spec(this.handle, &selector)?.collection)
        })?;
        let value = ruby_to_input(ruby, value, collection)?;
        this.state.apply(
            ruby,
            Operation::Set {
                address: Address::attribute(this.handle, selector),
                value,
            },
        )?;
        Ok(())
    }

    pub(crate) fn remove_attribute(
        ruby: &Ruby,
        this: &NodeViewHandle,
        selector: Value,
    ) -> Result<(), Error> {
        let selector = selector_from_ruby(ruby, selector)?;
        this.state.apply(
            ruby,
            Operation::Remove {
                address: Address::attribute(this.handle, selector),
            },
        )?;
        Ok(())
    }

    pub(crate) fn clear_attribute(
        ruby: &Ruby,
        this: &NodeViewHandle,
        selector: Value,
    ) -> Result<(), Error> {
        let selector = selector_from_ruby(ruby, selector)?;
        this.state.apply(
            ruby,
            Operation::Clear {
                address: Address::attribute(this.handle, selector),
            },
        )?;
        Ok(())
    }

    pub(crate) fn insert(ruby: &Ruby, this: &NodeViewHandle, args: &[Value]) -> Result<(), Error> {
        check_arity(ruby, args, 2, 3, "NodeView#insert")?;
        let selector = selector_from_ruby(ruby, args[0])?;
        let value = ruby_to_input_element(ruby, args[1])?;
        let index = optional_usize(ruby, args.get(2).copied())?;
        this.state.apply(
            ruby,
            Operation::Insert {
                address: Address::attribute(this.handle, selector),
                index,
                value,
            },
        )?;
        Ok(())
    }

    pub(crate) fn get_entry(
        ruby: &Ruby,
        this: &NodeViewHandle,
        selector: Value,
        index: Value,
    ) -> Result<Value, Error> {
        let selector = selector_from_ruby(ruby, selector)?;
        let index = required_usize(ruby, index, "index")?;
        let value = this
            .state
            .with_graph(ruby, |graph| graph.get_entry(this.handle, &selector, index))?;
        Ok(graph_value_to_ruby(ruby, &value))
    }

    pub(crate) fn set_entry(
        ruby: &Ruby,
        this: &NodeViewHandle,
        selector: Value,
        index: Value,
        value: Value,
    ) -> Result<(), Error> {
        let selector = selector_from_ruby(ruby, selector)?;
        let index = required_usize(ruby, index, "index")?;
        let value = ruby_to_input_element(ruby, value)?;
        this.state.apply(
            ruby,
            Operation::Set {
                address: Address::entry(this.handle, selector, index),
                value,
            },
        )?;
        Ok(())
    }

    pub(crate) fn remove_entry(
        ruby: &Ruby,
        this: &NodeViewHandle,
        selector: Value,
        index: Value,
    ) -> Result<(), Error> {
        let selector = selector_from_ruby(ruby, selector)?;
        let index = required_usize(ruby, index, "index")?;
        this.state.apply(
            ruby,
            Operation::Remove {
                address: Address::entry(this.handle, selector, index),
            },
        )?;
        Ok(())
    }

    pub(crate) fn move_entry(
        ruby: &Ruby,
        this: &NodeViewHandle,
        selector: Value,
        from: Value,
        to: Value,
    ) -> Result<(), Error> {
        let selector = selector_from_ruby(ruby, selector)?;
        let from = required_usize(ruby, from, "from")?;
        let to = required_usize(ruby, to, "to")?;
        this.state.apply(
            ruby,
            Operation::Move {
                address: Address::attribute(this.handle, selector),
                from,
                to,
            },
        )?;
        Ok(())
    }

    pub(crate) fn children(ruby: &Ruby, this: &NodeViewHandle) -> Result<RArray, Error> {
        let ids = this.state.with_graph(ruby, |graph| {
            graph.children_of(this.handle).map(|ids| ids.to_vec())
        })?;
        let array = ruby.ary_new_capa(ids.len());
        for handle in ids {
            array.push(this.node_view(ruby, handle))?;
        }
        Ok(array)
    }

    pub(crate) fn links(ruby: &Ruby, this: &NodeViewHandle) -> Result<Value, Error> {
        let links = this
            .state
            .with_graph(ruby, |graph| graph.links_of(this.handle))?;
        let array = ruby.ary_new_capa(links.len());
        for link in &links {
            array.push(link_to_ruby(ruby, link))?;
        }
        Ok(array.as_value())
    }

    pub(crate) fn residue(ruby: &Ruby, this: &NodeViewHandle) -> Result<Value, Error> {
        let tokens = this
            .state
            .with_graph(ruby, |graph| Ok(graph.residue_of(this.handle)?.to_vec()))?;
        let array = ruby.ary_new_capa(tokens.len());
        for token in &tokens {
            array.push(residue_to_ruby(ruby, token))?;
        }
        Ok(array.as_value())
    }

    pub(crate) fn compile_path(
        ruby: &Ruby,
        this: &NodeViewHandle,
        path: Value,
    ) -> Result<Value, Error> {
        let path = ruby_string(ruby, path, "path")?;
        let lens = this.state.with_graph(ruby, |graph| {
            let parsed = GraphPath::parse(&path)?;
            graph.compile_path_from(this.handle, &parsed)
        })?;
        neutral_to_ruby(ruby, &lens.to_neutral())
    }

    pub(crate) fn link(ruby: &Ruby, this: &NodeViewHandle, args: &[Value]) -> Result<(), Error> {
        check_arity(ruby, args, 1, 2, "NodeView#link")?;
        let to = node_id_from_ruby(ruby, args[0])?;
        let label = optional_qualified_name(ruby, args.get(1).copied())?;
        this.state.apply(
            ruby,
            Operation::Link {
                from: this.handle,
                to,
                label,
            },
        )?;
        Ok(())
    }

    pub(crate) fn unlink(ruby: &Ruby, this: &NodeViewHandle, args: &[Value]) -> Result<(), Error> {
        check_arity(ruby, args, 1, 2, "NodeView#unlink")?;
        let to = node_id_from_ruby(ruby, args[0])?;
        let label = optional_qualified_name(ruby, args.get(1).copied())?;
        this.state.apply(
            ruby,
            Operation::Unlink {
                from: this.handle,
                to,
                label,
            },
        )?;
        Ok(())
    }

    pub(crate) fn add_residue(
        ruby: &Ruby,
        this: &NodeViewHandle,
        token: Value,
    ) -> Result<(), Error> {
        add_residue(ruby, &this.state, this.handle, token)
    }
}

#[magnus::wrap(class = "Lutaml::Native::MutationRecord", free_immediately)]
pub(crate) struct MutationRecordHandle {
    record: MutationRecord,
}

impl MutationRecordHandle {
    fn seq(&self) -> u64 {
        self.record.seq
    }

    fn op(&self) -> &str {
        &self.record.op
    }

    fn node(ruby: &Ruby, this: &Self) -> Value {
        match this.record.node {
            Some(node) => ruby.integer_from_u64(node.raw()).as_value(),
            None => ruby.qnil().as_value(),
        }
    }

    fn attribute(ruby: &Ruby, this: &Self) -> Value {
        optional_str(ruby, this.record.attribute.as_deref())
    }

    fn index(ruby: &Ruby, this: &Self) -> Value {
        match this.record.index {
            Some(index) => ruby.integer_from_u64(index as u64).as_value(),
            None => ruby.qnil().as_value(),
        }
    }

    fn path(ruby: &Ruby, this: &Self) -> Value {
        optional_str(ruby, this.record.path.as_deref())
    }

    fn to_h(ruby: &Ruby, this: &Self) -> Result<RHash, Error> {
        let hash = ruby.hash_new();
        hash.aset("seq", ruby.integer_from_u64(this.record.seq))?;
        hash.aset("op", ruby.str_new(&this.record.op))?;
        if let Some(node) = this.record.node {
            hash.aset("node", ruby.integer_from_u64(node.raw()))?;
        }
        if let Some(attribute) = &this.record.attribute {
            hash.aset("attribute", ruby.str_new(attribute))?;
        }
        if let Some(index) = this.record.index {
            hash.aset("index", ruby.integer_from_u64(index as u64))?;
        }
        if let Some(path) = &this.record.path {
            hash.aset("path", ruby.str_new(path))?;
        }
        Ok(hash)
    }

    fn eq(&self, other: Value) -> bool {
        match Obj::<Self>::try_convert(other) {
            Ok(other) => self.record == other.record,
            Err(_) => false,
        }
    }

    fn hash_value(ruby: &Ruby, this: &Self) -> Result<Integer, Error> {
        Self::to_h(ruby, this)?.funcall("hash", ())
    }

    fn inspect(&self) -> String {
        format!(
            "#<Lutaml::Native::MutationRecord seq={} op={:?}>",
            self.record.seq, self.record.op
        )
    }
}

// ---- Module/class registration --------------------------------------------

pub(crate) fn init(ruby: &Ruby, native: magnus::RModule) -> Result<(), Error> {
    let graph_error: magnus::ExceptionClass = native.const_get("GraphError")?;
    let graph_error_class = graph_error.as_r_class();
    graph_error_class.define_method("code", method!(graph_error_code, 0))?;
    graph_error_class.define_method("node", method!(graph_error_node, 0))?;
    graph_error_class.define_method("attribute", method!(graph_error_attribute, 0))?;
    graph_error_class.define_method("path", method!(graph_error_path, 0))?;

    let qualified_name = native.define_class("QualifiedName", ruby.class_object())?;
    qualified_name.undef_default_alloc_func();
    qualified_name.define_method(
        "namespace_uri",
        method!(QualifiedNameHandle::namespace_uri, 0),
    )?;
    qualified_name.define_method("local_name", method!(QualifiedNameHandle::local_name, 0))?;
    qualified_name.define_method("to_h", method!(QualifiedNameHandle::to_h, 0))?;
    qualified_name.define_method("==", method!(QualifiedNameHandle::eq, 1))?;
    qualified_name.define_method("eql?", method!(QualifiedNameHandle::eq, 1))?;
    qualified_name.define_method("hash", method!(QualifiedNameHandle::hash_value, 0))?;
    qualified_name.define_method("to_s", method!(QualifiedNameHandle::inspect, 0))?;
    qualified_name.define_method("inspect", method!(QualifiedNameHandle::inspect, 0))?;

    let attribute_key = native.define_class("AttributeKey", ruby.class_object())?;
    attribute_key.undef_default_alloc_func();
    attribute_key.define_method("model_id", method!(AttributeKeyHandle::model_id, 0))?;
    attribute_key.define_method("attribute_id", method!(AttributeKeyHandle::attribute_id, 0))?;
    attribute_key.define_method("to_h", method!(AttributeKeyHandle::to_h, 0))?;
    attribute_key.define_method("==", method!(AttributeKeyHandle::eq, 1))?;
    attribute_key.define_method("eql?", method!(AttributeKeyHandle::eq, 1))?;
    attribute_key.define_method("hash", method!(AttributeKeyHandle::hash_value, 0))?;
    attribute_key.define_method("to_s", method!(AttributeKeyHandle::inspect, 0))?;
    attribute_key.define_method("inspect", method!(AttributeKeyHandle::inspect, 0))?;

    let graph_value = native.define_class("GraphValue", ruby.class_object())?;
    graph_value.undef_default_alloc_func();
    graph_value.define_method("kind", method!(GraphValueHandle::kind, 0))?;
    graph_value.define_method("null?", method!(GraphValueHandle::null, 0))?;
    graph_value.define_method("scalar?", method!(GraphValueHandle::scalar, 0))?;
    graph_value.define_method("boolean?", method!(GraphValueHandle::boolean, 0))?;
    graph_value.define_method("text?", method!(GraphValueHandle::text, 0))?;
    graph_value.define_method("raw?", method!(GraphValueHandle::raw, 0))?;
    graph_value.define_method("node?", method!(GraphValueHandle::node, 0))?;
    graph_value.define_method("value", method!(GraphValueHandle::value, 0))?;
    graph_value.define_method("to_ruby", method!(GraphValueHandle::to_ruby, 0))?;
    graph_value.define_method("builtin", method!(GraphValueHandle::builtin, 0))?;
    graph_value.define_method("node_id", method!(GraphValueHandle::node_id, 0))?;
    graph_value.define_method("to_h", method!(GraphValueHandle::to_h, 0))?;
    graph_value.define_method("==", method!(GraphValueHandle::eq, 1))?;
    graph_value.define_method("eql?", method!(GraphValueHandle::eq, 1))?;
    graph_value.define_method("hash", method!(GraphValueHandle::hash_value, 0))?;
    graph_value.define_method("to_s", method!(GraphValueHandle::inspect, 0))?;
    graph_value.define_method("inspect", method!(GraphValueHandle::inspect, 0))?;

    let slot_value = native.define_class("SlotValue", ruby.class_object())?;
    slot_value.undef_default_alloc_func();
    slot_value.define_method("kind", method!(SlotValueHandle::kind, 0))?;
    slot_value.define_method("absent?", method!(SlotValueHandle::absent, 0))?;
    slot_value.define_method("single?", method!(SlotValueHandle::single, 0))?;
    slot_value.define_method("collection?", method!(SlotValueHandle::collection, 0))?;
    slot_value.define_method("value", method!(SlotValueHandle::value, 0))?;
    slot_value.define_method("items", method!(SlotValueHandle::items, 0))?;
    slot_value.define_method("to_h", method!(SlotValueHandle::to_h, 0))?;
    slot_value.define_method("==", method!(SlotValueHandle::eq, 1))?;
    slot_value.define_method("eql?", method!(SlotValueHandle::eq, 1))?;
    slot_value.define_method("hash", method!(SlotValueHandle::hash_value, 0))?;
    slot_value.define_method("to_s", method!(SlotValueHandle::inspect, 0))?;
    slot_value.define_method("inspect", method!(SlotValueHandle::inspect, 0))?;

    let slot = native.define_class("Slot", ruby.class_object())?;
    slot.undef_default_alloc_func();
    slot.define_method("key", method!(SlotHandle::key, 0))?;
    slot.define_method("name", method!(SlotHandle::name, 0))?;
    slot.define_method("value", method!(SlotHandle::value, 0))?;
    slot.define_method("to_h", method!(SlotHandle::to_h, 0))?;
    slot.define_method("==", method!(SlotHandle::eq, 1))?;
    slot.define_method("eql?", method!(SlotHandle::eq, 1))?;
    slot.define_method("hash", method!(SlotHandle::hash_value, 0))?;
    slot.define_method("to_s", method!(SlotHandle::inspect, 0))?;
    slot.define_method("inspect", method!(SlotHandle::inspect, 0))?;

    let link = native.define_class("Link", ruby.class_object())?;
    link.undef_default_alloc_func();
    link.define_method("from", method!(LinkHandle::from, 0))?;
    link.define_method("to", method!(LinkHandle::to, 0))?;
    link.define_method("label", method!(LinkHandle::label, 0))?;
    link.define_method("to_h", method!(LinkHandle::to_h, 0))?;
    link.define_method("==", method!(LinkHandle::eq, 1))?;
    link.define_method("eql?", method!(LinkHandle::eq, 1))?;
    link.define_method("hash", method!(LinkHandle::hash_value, 0))?;
    link.define_method("to_s", method!(LinkHandle::inspect, 0))?;
    link.define_method("inspect", method!(LinkHandle::inspect, 0))?;

    let residue_token = native.define_class("ResidueToken", ruby.class_object())?;
    residue_token.undef_default_alloc_func();
    residue_token.define_method("kind", method!(ResidueTokenHandle::kind, 0))?;
    residue_token.define_method("name", method!(ResidueTokenHandle::name, 0))?;
    residue_token.define_method("payload", method!(ResidueTokenHandle::payload, 0))?;
    residue_token.define_method("position", method!(ResidueTokenHandle::position, 0))?;
    residue_token.define_method("to_h", method!(ResidueTokenHandle::to_h, 0))?;
    residue_token.define_method("==", method!(ResidueTokenHandle::eq, 1))?;
    residue_token.define_method("eql?", method!(ResidueTokenHandle::eq, 1))?;
    residue_token.define_method("hash", method!(ResidueTokenHandle::hash_value, 0))?;
    residue_token.define_method("to_s", method!(ResidueTokenHandle::inspect, 0))?;
    residue_token.define_method("inspect", method!(ResidueTokenHandle::inspect, 0))?;

    let node = native.define_class("Node", ruby.class_object())?;
    node.undef_default_alloc_func();
    node.define_method("id", method!(NodeHandle::id, 0))?;
    node.define_method("model_id", method!(NodeHandle::model_id, 0))?;
    node.define_method("name", method!(NodeHandle::name, 0))?;
    node.define_method("namespace_prefix", method!(NodeHandle::namespace_prefix, 0))?;
    node.define_method("slots", method!(NodeHandle::slots, 0))?;
    node.define_method("children", method!(NodeHandle::children, 0))?;
    node.define_method("links", method!(NodeHandle::links, 0))?;
    node.define_method("residue", method!(NodeHandle::residue, 0))?;
    node.define_method("to_h", method!(NodeHandle::to_h, 0))?;
    node.define_method("==", method!(NodeHandle::eq, 1))?;
    node.define_method("eql?", method!(NodeHandle::eq, 1))?;
    node.define_method("hash", method!(NodeHandle::hash_value, 0))?;
    node.define_method("to_s", method!(NodeHandle::inspect, 0))?;
    node.define_method("inspect", method!(NodeHandle::inspect, 0))?;

    let mutation_record = native.define_class("MutationRecord", ruby.class_object())?;
    mutation_record.undef_default_alloc_func();
    mutation_record.define_method("seq", method!(MutationRecordHandle::seq, 0))?;
    mutation_record.define_method("op", method!(MutationRecordHandle::op, 0))?;
    mutation_record.define_method("node", method!(MutationRecordHandle::node, 0))?;
    mutation_record.define_method("attribute", method!(MutationRecordHandle::attribute, 0))?;
    mutation_record.define_method("index", method!(MutationRecordHandle::index, 0))?;
    mutation_record.define_method("path", method!(MutationRecordHandle::path, 0))?;
    mutation_record.define_method("to_h", method!(MutationRecordHandle::to_h, 0))?;
    mutation_record.define_method("==", method!(MutationRecordHandle::eq, 1))?;
    mutation_record.define_method("eql?", method!(MutationRecordHandle::eq, 1))?;
    mutation_record.define_method("hash", method!(MutationRecordHandle::hash_value, 0))?;
    mutation_record.define_method("to_s", method!(MutationRecordHandle::inspect, 0))?;
    mutation_record.define_method("inspect", method!(MutationRecordHandle::inspect, 0))?;

    let node_view = native.define_class("NodeView", ruby.class_object())?;
    node_view.undef_default_alloc_func();
    node_view.define_method("handle", method!(NodeViewHandle::handle, 0))?;
    node_view.define_method("node_id", method!(NodeViewHandle::node_id, 0))?;
    node_view.define_method("model_id", method!(NodeViewHandle::model_id, 0))?;
    node_view.define_method("name", method!(NodeViewHandle::name, 0))?;
    node_view.define_method(
        "namespace_prefix",
        method!(NodeViewHandle::namespace_prefix, 0),
    )?;
    node_view.define_method("node", method!(NodeViewHandle::node, 0))?;
    node_view.define_method("==", method!(NodeViewHandle::eq, 1))?;
    node_view.define_method("eql?", method!(NodeViewHandle::eq, 1))?;
    node_view.define_method("shares_node?", method!(NodeViewHandle::shares_node, 1))?;
    node_view.define_method("hash", method!(NodeViewHandle::hash_value, 0))?;
    node_view.define_method("to_s", method!(NodeViewHandle::to_s, 0))?;
    node_view.define_method("inspect", method!(NodeViewHandle::to_s, 0))?;
    node_view.define_method("attribute", method!(NodeViewHandle::attribute, 1))?;
    node_view.define_method("set_attribute", method!(NodeViewHandle::set_attribute, 2))?;
    node_view.define_method(
        "remove_attribute",
        method!(NodeViewHandle::remove_attribute, 1),
    )?;
    node_view.define_method(
        "clear_attribute",
        method!(NodeViewHandle::clear_attribute, 1),
    )?;
    node_view.define_method("insert", method!(NodeViewHandle::insert, -1))?;
    node_view.define_method("get_entry", method!(NodeViewHandle::get_entry, 2))?;
    node_view.define_method("set_entry", method!(NodeViewHandle::set_entry, 3))?;
    node_view.define_method("remove_entry", method!(NodeViewHandle::remove_entry, 2))?;
    node_view.define_method("move_entry", method!(NodeViewHandle::move_entry, 3))?;
    node_view.define_method("children", method!(NodeViewHandle::children, 0))?;
    node_view.define_method("links", method!(NodeViewHandle::links, 0))?;
    node_view.define_method("residue", method!(NodeViewHandle::residue, 0))?;
    node_view.define_method("compile_path", method!(NodeViewHandle::compile_path, 1))?;
    node_view.define_method("link", method!(NodeViewHandle::link, -1))?;
    node_view.define_method("unlink", method!(NodeViewHandle::unlink, -1))?;
    node_view.define_method("add_residue", method!(NodeViewHandle::add_residue, 1))?;

    let graph = native.define_class("Graph", ruby.class_object())?;
    graph.undef_default_alloc_func();
    graph.define_singleton_method("new", function!(new_graph, 1))?;
    graph.define_singleton_method("from_schema", function!(from_schema, 1))?;
    graph.define_singleton_method("from_snapshot", function!(from_snapshot, 1))?;
    graph.define_method("schema_json", method!(GraphHandle::schema_json, 0))?;
    graph.define_method("schema", method!(GraphHandle::schema, 0))?;
    graph.define_method("snapshot_json", method!(GraphHandle::snapshot_json, 0))?;
    graph.define_method("revision", method!(GraphHandle::revision, 0))?;
    graph.define_method("root", method!(GraphHandle::root, 0))?;
    graph.define_method("node_ids", method!(GraphHandle::node_ids, 0))?;
    graph.define_method("node", method!(GraphHandle::node, 1))?;
    graph.define_method("nodes", method!(GraphHandle::nodes, 0))?;
    graph.define_method("execute_json", method!(GraphHandle::execute_json, 1))?;
    graph.define_method("apply", method!(GraphHandle::apply, 1))?;
    graph.define_method("create", method!(GraphHandle::create, -1))?;
    graph.define_method("get_attribute", method!(GraphHandle::get_attribute, 2))?;
    graph.define_method("set_attribute", method!(GraphHandle::set_attribute, 3))?;
    graph.define_method(
        "remove_attribute",
        method!(GraphHandle::remove_attribute, 2),
    )?;
    graph.define_method("clear_attribute", method!(GraphHandle::clear_attribute, 2))?;
    graph.define_method("insert", method!(GraphHandle::insert, -1))?;
    graph.define_method("get_entry", method!(GraphHandle::get_entry, 3))?;
    graph.define_method("set_entry", method!(GraphHandle::set_entry, 4))?;
    graph.define_method("remove_entry", method!(GraphHandle::remove_entry, 3))?;
    graph.define_method("move_entry", method!(GraphHandle::move_entry, 4))?;
    graph.define_method("attach_child", method!(GraphHandle::attach_child, -1))?;
    graph.define_method("remove_child", method!(GraphHandle::remove_child, 2))?;
    graph.define_method("move_child", method!(GraphHandle::move_child, 3))?;
    graph.define_method("clear_children", method!(GraphHandle::clear_children, 1))?;
    graph.define_method("children", method!(GraphHandle::children, 1))?;
    graph.define_method("link", method!(GraphHandle::link, -1))?;
    graph.define_method("unlink", method!(GraphHandle::unlink, -1))?;
    graph.define_method("links", method!(GraphHandle::links, 1))?;
    graph.define_method("clear_links", method!(GraphHandle::clear_links, 1))?;
    graph.define_method("add_residue", method!(GraphHandle::add_residue, 2))?;
    graph.define_method("residue", method!(GraphHandle::residue, 1))?;
    graph.define_method("clear_residue", method!(GraphHandle::clear_residue, 1))?;
    graph.define_method("clear_node", method!(GraphHandle::clear_node, 1))?;
    graph.define_method("remove_node", method!(GraphHandle::remove_node, 1))?;
    graph.define_method("set_root", method!(GraphHandle::set_root, 1))?;
    graph.define_method("compile_path", method!(GraphHandle::compile_path, 1))?;
    graph.define_method("get_path", method!(GraphHandle::get_path, 1))?;
    graph.define_method("set_path", method!(GraphHandle::set_path, 2))?;
    graph.define_method("insert_path", method!(GraphHandle::insert_path, -1))?;
    graph.define_method("remove_path", method!(GraphHandle::remove_path, 1))?;
    graph.define_method("move_path", method!(GraphHandle::move_path, 3))?;
    graph.define_method("clear_path", method!(GraphHandle::clear_path, 1))?;
    graph.define_method("dirty", method!(GraphHandle::dirty, 0))?;
    graph.define_method("mutation_log", method!(GraphHandle::mutation_log, 0))?;
    graph.define_method("clear_dirty", method!(GraphHandle::clear_dirty, 0))?;
    native.define_singleton_method("to_neutral", function!(to_neutral, 1))?;
    native.define_singleton_method("from_neutral", function!(from_neutral, 1))?;
    Ok(())
}

/// Expose neutral value conversion through `Lutaml::Native` as well.
pub(crate) fn to_neutral(ruby: &Ruby, value: Value) -> Result<Value, Error> {
    neutral_to_ruby(ruby, &ruby_to_neutral(ruby, value)?)
}

pub(crate) fn from_neutral(ruby: &Ruby, value: Value) -> Result<Value, Error> {
    neutral_to_ruby(ruby, &ruby_to_neutral(ruby, value)?)
}
