//! Host-object seam: construct real Ruby model instances from a hydrated
//! plan document and lower real Ruby model instances back through the plan
//! emission pipeline.
//!
//! Hydration follows the Ruby construction seam exactly: standard classes
//! allocate through `allocate_for_walk` (which runs a custom `initialize`
//! against the compiled walk seed), classes overriding `self.new` construct
//! through their real constructor with keyword attributes (`#1596`), frozen
//! children skip `lutaml_parent`/`lutaml_root` wiring, and absent rows never
//! clobber a value a present sibling alias hydrated (`#1603`).
//!
//! Emission reads the instance's attributes through the plan rows, applies
//! the Ruby type serialization seam (including a Hash-type subclass's own
//! `serialize`, `#1595`), detects model cycles by identity before the plan
//! emitter runs (`#1303`), and surfaces non-finite Floats / invalid UTF-8 as
//! `JSON::GeneratorError` on JSON emission (`#1592`).

use std::collections::{BTreeSet, HashMap, HashSet};

use lutaml_rs::contracts::BuiltinType;
use lutaml_rs::executor::{
    Executor, FieldValue, HydratedDocument, HydratedModel, HydratedValue, NodeId, ScalarValue,
};
use lutaml_rs::plan::{
    AbsentAction, ChildMapPath, KvRow, PlanFormat, PlanGraph, PolymorphicMap, RenderNil, XmlRowKind,
};
use lutaml_rs::value::{ObjectMap, Value as Neutral};
use magnus::{
    prelude::*, r_hash::ForEach, value::Id, Error, Float, Integer, KwArgs, RArray, RClass, RHash,
    RModule, RObject, RString, Ruby, Symbol, Value,
};

use crate::convert::{
    neutral_to_ruby, ruby_key_to_string, ruby_string, ruby_wire_to_neutral, scalar_text_to_ruby,
};
use crate::errors::{argument, json_generator_error, native_error, unsupported_plan_shape};
use crate::plan_api::PlanEntry;

// ---- Ruby constant / error helpers -----------------------------------------

fn lookup_constant(ruby: &Ruby, name: &str) -> Option<Value> {
    let trimmed = name.strip_prefix("::").unwrap_or(name);
    let mut segments = trimmed.split("::");
    let first = segments.next()?;
    let mut current = ruby
        .class_object()
        .const_get::<_, Value>(first)
        .ok()
        .filter(|value| !value.is_nil())?;
    for segment in segments {
        current = constant_child(current, segment)?;
    }
    Some(current)
}

/// Walk one nested constant on either a module or a class: a namespaced
/// model class can live inside another class
/// (`Ceradoc::Mirror::Node::Paragraph`), whose constant table belongs to
/// `RClass`, not `RModule`.
fn constant_child(current: Value, name: &str) -> Option<Value> {
    let child = if let Some(module) = RModule::from_value(current) {
        module.const_get::<_, Value>(name).ok()
    } else if let Some(class) = RClass::from_value(current) {
        class.const_get::<_, Value>(name).ok()
    } else {
        None
    };
    child.filter(|value| !value.is_nil())
}

fn nested_constant(ruby: &Ruby, path: &[&str]) -> Option<Value> {
    let mut current = lookup_constant(ruby, path.first()?)?;
    for name in &path[1..] {
        current = constant_child(current, name)?;
    }
    Some(current)
}

fn cyclic_error(ruby: &Ruby, class_name: &str) -> Error {
    native_error(
        ruby,
        "CyclicModelError",
        format!("cyclic model graph: a {class_name} instance is reachable from itself"),
    )
}

fn model_serialize_module(ruby: &Ruby) -> Option<RModule> {
    let value = nested_constant(ruby, &["Lutaml", "Model", "Serialize"])?;
    RModule::try_convert(value).ok()
}

pub(crate) fn is_model_instance(ruby: &Ruby, value: Value) -> bool {
    model_serialize_module(ruby).is_some_and(|module| value.is_kind_of(module))
}

fn class_name_of(_ruby: &Ruby, value: Value) -> String {
    value
        .class()
        .funcall::<_, _, Value>("to_s", ())
        .ok()
        .and_then(|name| name.funcall::<_, _, String>("to_s", ()).ok())
        .filter(|name| !name.is_empty())
        .unwrap_or_else(|| "Object".to_owned())
}

fn object_identity_with(ruby: &Ruby, value: Value, id: Id) -> Result<u64, Error> {
    let value_id: Value = value.funcall(id, ())?;
    let integer = Integer::from_value(value_id)
        .ok_or_else(|| argument(ruby, "object_id did not return an Integer"))?;
    integer.to_u64()
}

// ---- Ruby object inspection ------------------------------------------------

fn resolve_register(_ruby: &Ruby, class_value: Value, raw: Value) -> Result<Value, Error> {
    match class_value.check_funcall::<_, _, Value>("extract_register_id", (raw,)) {
        Some(result) => result,
        None => Ok(raw),
    }
}

fn register_value(ruby: &Ruby, register: Option<&str>) -> Value {
    match register {
        Some(name) => ruby.to_symbol(name).as_value(),
        None => ruby.qnil().as_value(),
    }
}

struct HostCache {
    anchors: RArray,
    ids: HashMap<String, Id>,
    custom_new: HashMap<u64, bool>,
    walk_fast: HashMap<u64, Vec<(Option<String>, bool)>>,
    register: HashMap<u64, Vec<(Option<String>, usize)>>,
    attribute_type: HashMap<u64, HashMap<String, Option<usize>>>,
    attribute_type_registered: HashMap<(u64, String), HashMap<String, Option<usize>>>,
    constants: HashMap<String, Option<usize>>,
    class_names: HashMap<u64, Option<String>>,
}

impl HostCache {
    fn new(ruby: &Ruby) -> Self {
        Self::with_anchors(ruby.ary_new())
    }

    fn with_anchors(anchors: RArray) -> Self {
        Self {
            anchors,
            ids: HashMap::new(),
            custom_new: HashMap::new(),
            walk_fast: HashMap::new(),
            register: HashMap::new(),
            attribute_type: HashMap::new(),
            attribute_type_registered: HashMap::new(),
            constants: HashMap::new(),
            class_names: HashMap::new(),
        }
    }

    fn anchor(&mut self, value: Value) -> Result<usize, Error> {
        let index = self.anchors.len();
        self.anchors.push(value)?;
        Ok(index)
    }

    fn value(&self, index: usize) -> Result<Value, Error> {
        self.anchors.entry(index as isize)
    }

    fn id(&mut self, ruby: &Ruby, name: &str) -> Id {
        if let Some(&id) = self.ids.get(name) {
            return id;
        }
        let id = ruby.intern(name);
        self.ids.insert(name.to_owned(), id);
        id
    }
}

fn cached_custom_new(
    ruby: &Ruby,
    class_value: Value,
    class_id: u64,
    cache: &mut HostCache,
) -> Result<bool, Error> {
    if let Some(&cached) = cache.custom_new.get(&class_id) {
        return Ok(cached);
    }
    let computed = constructs_through_custom_new(ruby, class_value)?;
    cache.custom_new.insert(class_id, computed);
    Ok(computed)
}

fn cached_walk_fast(
    ruby: &Ruby,
    class_value: Value,
    class_id: u64,
    register_key: Option<&str>,
    effective_register: Value,
    walk_owner: Option<Value>,
    cache: &mut HostCache,
) -> Result<bool, Error> {
    if let Some(entries) = cache.walk_fast.get(&class_id) {
        if let Some(&(_, fast)) = entries
            .iter()
            .find(|(registered, _)| registered.as_deref() == register_key)
        {
            return Ok(fast);
        }
    }
    let through_initialize =
        match class_value.check_funcall::<_, _, bool>("constructs_through_initialize?", ()) {
            Some(result) => result?,
            None => true,
        };
    let overrides_walk = match walk_owner {
        Some(owner) => match class_value
            .check_funcall::<_, _, Value>("method", (ruby.to_symbol("allocate_for_walk"),))
        {
            Some(method_result) => {
                let method = method_result?;
                let method_owner: Value = method.funcall("owner", ())?;
                !method_owner.equal(owner)?
            }
            None => true,
        },
        None => true,
    };
    let mut fast = !through_initialize && !overrides_walk;
    if fast {
        let finalized = match class_value.check_funcall::<_, _, bool>("finalized?", ()) {
            Some(result) => result?,
            None => false,
        };
        if finalized {
            fast = match class_value
                .check_funcall::<_, _, bool>("deferred_imports_pending?", (effective_register,))
            {
                Some(result) => !result?,
                None => false,
            };
        }
    }
    cache
        .walk_fast
        .entry(class_id)
        .or_default()
        .push((register_key.map(str::to_owned), fast));
    let _ = ruby;
    Ok(fast)
}

fn cached_resolve_register(
    ruby: &Ruby,
    class_value: Value,
    class_id: u64,
    raw: Option<&str>,
    cache: &mut HostCache,
) -> Result<Value, Error> {
    if let Some(entries) = cache.register.get(&class_id) {
        if let Some(&(_, index)) = entries
            .iter()
            .find(|(registered, _)| registered.as_deref() == raw)
        {
            return cache.value(index);
        }
    }
    let resolved = resolve_register(ruby, class_value, register_value(ruby, raw))?;
    let index = cache.anchor(resolved)?;
    cache
        .register
        .entry(class_id)
        .or_default()
        .push((raw.map(str::to_owned), index));
    Ok(resolved)
}

fn cached_attribute_type(
    ruby: &Ruby,
    class_value: Value,
    class_id: u64,
    register_key: Option<&str>,
    register: Value,
    attribute: &str,
    cache: &mut HostCache,
) -> Result<Option<Value>, Error> {
    if let Some(register_key) = register_key {
        let key = (class_id, register_key.to_owned());
        if let Some(map) = cache.attribute_type_registered.get(&key) {
            if let Some(cached) = map.get(attribute) {
                return match cached {
                    Some(index) => Ok(Some(cache.value(*index)?)),
                    None => Ok(None),
                };
            }
        }
    } else if let Some(map) = cache.attribute_type.get(&class_id) {
        if let Some(cached) = map.get(attribute) {
            return match cached {
                Some(index) => Ok(Some(cache.value(*index)?)),
                None => Ok(None),
            };
        }
    }
    let result = attribute_type(ruby, class_value, register, attribute)?;
    let stored = match result {
        Some(value) => Some(cache.anchor(value)?),
        None => None,
    };
    if let Some(register_key) = register_key {
        cache
            .attribute_type_registered
            .entry((class_id, register_key.to_owned()))
            .or_default()
            .insert(attribute.to_owned(), stored);
    } else {
        cache
            .attribute_type
            .entry(class_id)
            .or_default()
            .insert(attribute.to_owned(), stored);
    }
    Ok(result)
}

#[allow(clippy::too_many_arguments)]
fn cached_attribute_type_lazy(
    ruby: &Ruby,
    instance: Value,
    class_value: Value,
    class_id: u64,
    register_key: Option<&str>,
    attribute: &str,
    lutaml_register_id: Id,
    cache: &mut HostCache,
) -> Result<Option<Value>, Error> {
    if register_key.is_none() {
        if let Some(map) = cache.attribute_type.get(&class_id) {
            if let Some(cached) = map.get(attribute) {
                return match cached {
                    Some(index) => Ok(Some(cache.value(*index)?)),
                    None => Ok(None),
                };
            }
        }
    } else if let Some(register_key) = register_key {
        let key = (class_id, register_key.to_owned());
        if let Some(map) = cache.attribute_type_registered.get(&key) {
            if let Some(cached) = map.get(attribute) {
                return match cached {
                    Some(index) => Ok(Some(cache.value(*index)?)),
                    None => Ok(None),
                };
            }
        }
    }
    let own = match instance.check_funcall::<_, _, Value>(lutaml_register_id, ()) {
        Some(result) => result?,
        None => ruby.qnil().as_value(),
    };
    let register = if own.is_nil() {
        cached_resolve_register(ruby, class_value, class_id, register_key, cache)?
    } else {
        own
    };
    let result = attribute_type(ruby, class_value, register, attribute)?;
    let stored = match result {
        Some(value) => Some(cache.anchor(value)?),
        None => None,
    };
    if let Some(register_key) = register_key {
        cache
            .attribute_type_registered
            .entry((class_id, register_key.to_owned()))
            .or_default()
            .insert(attribute.to_owned(), stored);
    } else {
        cache
            .attribute_type
            .entry(class_id)
            .or_default()
            .insert(attribute.to_owned(), stored);
    }
    Ok(result)
}

fn cached_constant(ruby: &Ruby, name: &str, cache: &mut HostCache) -> Result<Option<Value>, Error> {
    if let Some(cached) = cache.constants.get(name) {
        return match cached {
            Some(index) => Ok(Some(cache.value(*index)?)),
            None => Ok(None),
        };
    }
    let result = lookup_constant(ruby, name);
    let stored = match result {
        Some(value) => Some(cache.anchor(value)?),
        None => None,
    };
    cache.constants.insert(name.to_owned(), stored);
    Ok(result)
}

fn cached_resolve_class_for_plan(
    ruby: &Ruby,
    parent_class: Option<(Value, u64)>,
    register_key: Option<&str>,
    register: Value,
    attribute: Option<&str>,
    plan_model: &str,
    cache: &mut HostCache,
) -> Result<Option<Value>, Error> {
    if let (Some((class_value, class_id)), Some(attribute)) = (parent_class, attribute) {
        if let Some(found) = cached_attribute_type(
            ruby,
            class_value,
            class_id,
            register_key,
            register,
            attribute,
            cache,
        )? {
            return Ok(Some(found));
        }
    }
    cached_constant(ruby, plan_model, cache)
}

fn constructs_through_custom_new(ruby: &Ruby, class_value: Value) -> Result<bool, Error> {
    if let Some(result) =
        class_value.check_funcall::<_, _, bool>("constructs_through_custom_new?", ())
    {
        return result;
    }
    let through_initialize =
        match class_value.check_funcall::<_, _, bool>("constructs_through_initialize?", ()) {
            Some(result) => result?,
            None => false,
        };
    if through_initialize {
        return Ok(false);
    }
    let new_method: Value = class_value.funcall("method", (ruby.to_symbol("new"),))?;
    let owner: Value = new_method.funcall("owner", ())?;
    Ok(!owner.equal(ruby.class_class())?)
}

fn attribute_type(
    ruby: &Ruby,
    class_value: Value,
    register: Value,
    attribute: &str,
) -> Result<Option<Value>, Error> {
    let attributes = match class_value.check_funcall::<_, _, Value>("attributes", (register,)) {
        Some(result) => result?,
        None => return Ok(None),
    };
    let Some(hash) = RHash::from_value(attributes) else {
        return Ok(None);
    };
    let key = ruby.intern(attribute);
    let Some(attribute_value) = hash.get(key) else {
        return Ok(None);
    };
    let type_value: Value = match attribute_value.funcall("type", (register,)) {
        Ok(value) => value,
        Err(_) => return Ok(None),
    };
    if RClass::try_convert(type_value).is_ok() {
        Ok(Some(type_value))
    } else {
        Ok(None)
    }
}

fn collect_field_model_ids_into(value: &HydratedValue, out: &mut Vec<NodeId>) {
    let mut stack = vec![value];
    while let Some(value) = stack.pop() {
        match value {
            HydratedValue::Model(id) => out.push(*id),
            HydratedValue::Array(items) => stack.extend(items.iter().rev()),
            _ => {}
        }
    }
}

fn build_children(document: &HydratedDocument) -> Vec<Vec<NodeId>> {
    let mut children = vec![Vec::new(); document.nodes.len()];
    for (node_id, node) in document.nodes.iter().enumerate() {
        let out = &mut children[node_id];
        for (_, field) in &node.fields {
            if let FieldValue::Value(value) = field {
                match value {
                    HydratedValue::Model(_) | HydratedValue::Array(_) => {
                        collect_field_model_ids_into(value, out)
                    }
                    _ => {}
                }
            }
        }
    }
    children
}

fn postorder(document: &HydratedDocument, children: &[Vec<NodeId>]) -> Vec<NodeId> {
    let mut order = Vec::with_capacity(document.nodes.len());
    let mut visited = vec![false; document.nodes.len()];
    let mut stack = vec![(document.root, false)];
    while let Some((node, expanded)) = stack.pop() {
        if expanded {
            order.push(node);
            continue;
        }
        if visited[node] {
            continue;
        }
        visited[node] = true;
        stack.push((node, true));
        for &child in &children[node] {
            if !visited[child] {
                stack.push((child, false));
            }
        }
    }
    order
}

// ---- Hydration: hydrated document -> real Ruby model instances ------------

fn hydrated_value_to_host(
    ruby: &Ruby,
    built: RArray,
    scratch: RArray,
    value: &HydratedValue,
) -> Result<Value, Error> {
    match value {
        HydratedValue::Null => Ok(ruby.qnil().as_value()),
        HydratedValue::Scalar(ScalarValue::Boolean(flag)) => Ok(if *flag {
            ruby.qtrue().as_value()
        } else {
            ruby.qfalse().as_value()
        }),
        HydratedValue::Scalar(ScalarValue::Text { builtin, value }) => {
            scalar_text_to_ruby(ruby, builtin, value)
        }
        HydratedValue::Raw(value) => neutral_to_ruby(ruby, value),
        HydratedValue::Model(id) => {
            let value = built.entry::<Value>(*id as isize)?;
            if value.is_nil() {
                return Err(argument(ruby, "hydrated child was not constructed"));
            }
            Ok(value)
        }
        HydratedValue::Array(items) => {
            enum Action<'a> {
                Visit(&'a HydratedValue),
                BuildArray(usize),
            }
            let base = scratch.len();
            let mut actions = Vec::with_capacity(items.len() + 2);
            actions.push(Action::BuildArray(items.len()));
            for item in items.iter().rev() {
                actions.push(Action::Visit(item));
            }
            while let Some(action) = actions.pop() {
                match action {
                    Action::Visit(value) => match value {
                        HydratedValue::Null => scratch.push(ruby.qnil().as_value())?,
                        HydratedValue::Scalar(ScalarValue::Boolean(flag)) => {
                            scratch.push(if *flag {
                                ruby.qtrue().as_value()
                            } else {
                                ruby.qfalse().as_value()
                            })?;
                        }
                        HydratedValue::Scalar(ScalarValue::Text { builtin, value }) => {
                            let converted = scalar_text_to_ruby(ruby, builtin, value)?;
                            scratch.push(converted)?;
                        }
                        HydratedValue::Array(inner) => {
                            actions.push(Action::BuildArray(inner.len()));
                            for item in inner.iter().rev() {
                                actions.push(Action::Visit(item));
                            }
                        }
                        HydratedValue::Raw(value) => {
                            let converted = neutral_to_ruby(ruby, value)?;
                            scratch.push(converted)?;
                        }
                        HydratedValue::Model(id) => {
                            let value = built.entry::<Value>(*id as isize)?;
                            if value.is_nil() {
                                return Err(argument(ruby, "hydrated child was not constructed"));
                            }
                            scratch.push(value)?;
                        }
                    },
                    Action::BuildArray(len) => {
                        let start = scratch.len() - len;
                        let array = ruby.ary_new_capa(len);
                        for index in start..scratch.len() {
                            let item: Value = scratch.entry(index as isize)?;
                            array.push(item)?;
                        }
                        scratch.resize(start)?;
                        scratch.push(array.as_value())?;
                    }
                }
            }
            let result = scratch.entry(base as isize)?;
            scratch.resize(base)?;
            Ok(result)
        }
    }
}

#[allow(clippy::too_many_arguments)]
fn wire_child_links(
    ruby: &Ruby,
    built: RArray,
    children: &[NodeId],
    instance: Value,
    root: Value,
    child_serialize: &[bool],
    child_maybe_frozen: &[bool],
    parent_ivar_id: Id,
    root_ivar_id: Id,
) -> Result<(), Error> {
    let _ = ruby;
    for &child_id in children {
        let child = built.entry::<Value>(child_id as isize)?;
        if child.is_nil() {
            continue;
        }
        if child_maybe_frozen[child_id] && child.is_frozen() {
            continue;
        }
        if child_serialize[child_id] {
            if let Some(object) = RObject::from_value(child) {
                object.ivar_set(parent_ivar_id, instance)?;
                let current_root: Value = object
                    .ivar_get(root_ivar_id)
                    .unwrap_or_else(|_| ruby.qnil().as_value());
                if current_root.is_nil() {
                    object.ivar_set(root_ivar_id, root)?;
                }
            }
            continue;
        }
        // Navigation metadata is added by the framework on Serialize models;
        // check before writing so non-Serialize hosts are left untouched.
        if let Some(result) = child.check_funcall::<_, _, Value>("lutaml_parent=", (instance,)) {
            result?;
        } else {
            continue;
        }
        if let Some(result) = child.check_funcall::<_, _, Value>("lutaml_root", ()) {
            let current_root = result?;
            if current_root.is_nil() {
                if let Some(result) = child.check_funcall::<_, _, Value>("lutaml_root=", (root,)) {
                    result?;
                }
            }
        }
    }
    Ok(())
}

/// Per-attribute row metadata the construction seam reads for both lane
/// vocabularies: the child register a nested row resolves in, and whether
/// the row carries a polymorphic discriminator map.
#[derive(Clone)]
struct PlanRowMeta {
    child_register: Option<String>,
    polymorphic: bool,
}

/// Construct real Ruby model instances for a hydrated plan document.
pub(crate) fn hydrate_models(
    ruby: &Ruby,
    entry: &PlanEntry,
    document: &HydratedDocument,
    model_class: Value,
    register: Option<&str>,
    raw: Option<&Neutral>,
) -> Result<Value, Error> {
    let root_class = RClass::try_convert(model_class)
        .map_err(|_| argument(ruby, "model_class must be a Class"))?;
    let node_count = document.nodes.len();
    if node_count == 0 {
        return Err(argument(ruby, "hydrated document has no nodes"));
    }
    let classes = ruby.ary_new_capa(node_count);
    for _ in 0..node_count {
        classes.push(ruby.qnil())?;
    }
    let mut class_ids: Vec<Option<u64>> = vec![None; node_count];
    let mut registers: Vec<Option<String>> = vec![None; node_count];
    let mut visited = vec![false; node_count];
    let mut cache = HostCache::new(ruby);
    let object_id_id = cache.id(ruby, "object_id");
    classes.store(document.root as isize, root_class)?;
    class_ids[document.root] = Some(object_identity_with(
        ruby,
        root_class.as_value(),
        object_id_id,
    )?);
    registers[document.root] = entry
        .key
        .register
        .clone()
        .or_else(|| register.map(str::to_owned));
    visited[document.root] = true;
    let mut plan_classes: HashMap<&str, (Value, u64)> = HashMap::new();
    plan_classes.insert(
        document.node(document.root).plan_id.as_str(),
        (root_class.as_value(), class_ids[document.root].unwrap()),
    );

    let mut row_maps: HashMap<&str, HashMap<&str, PlanRowMeta>> = HashMap::new();
    for (plan_id, plan) in &entry.graph.plans {
        if let Some(rows) = plan.kv_rows() {
            let mut map = HashMap::with_capacity(rows.len());
            for row in rows {
                if let Some(attribute) = row.attribute() {
                    let meta = match row {
                        KvRow::Model {
                            child_register,
                            polymorphic_map,
                            ..
                        } => PlanRowMeta {
                            child_register: child_register.clone(),
                            polymorphic: polymorphic_map.is_some(),
                        },
                        _ => PlanRowMeta {
                            child_register: None,
                            polymorphic: false,
                        },
                    };
                    map.entry(attribute).or_insert(meta);
                }
            }
            row_maps.insert(plan_id.as_str(), map);
        } else if let Some(rows) = plan.xml_rows() {
            let mut map = HashMap::with_capacity(rows.len());
            for row in rows {
                if let Some(attribute) = row.attribute.as_deref() {
                    let child_register = row
                        .plan
                        .as_ref()
                        .and_then(|child_id| entry.graph.plan(child_id))
                        .and_then(|child| child.register.clone());
                    map.entry(attribute).or_insert(PlanRowMeta {
                        child_register,
                        polymorphic: false,
                    });
                }
            }
            row_maps.insert(plan_id.as_str(), map);
        }
    }

    let mut stack = vec![document.root];
    while let Some(node_id) = stack.pop() {
        let node = document.node(node_id);
        let class_value = classes.entry::<Value>(node_id as isize)?;
        let class_id = class_ids[node_id].ok_or_else(|| {
            argument(
                ruby,
                format!("model class for node {node_id} was not resolved"),
            )
        })?;
        let node_register_owned = registers[node_id].clone();
        let node_register: Option<&str> = node_register_owned
            .as_deref()
            .or(entry.key.register.as_deref())
            .or(register);
        let register_val =
            cached_resolve_register(ruby, class_value, class_id, node_register, &mut cache)?;
        let Some(plan) = entry.graph.plan(&node.plan_id) else {
            return Err(argument(
                ruby,
                format!("plan {:?} is not present in the plan graph", node.plan_id),
            ));
        };
        if plan.kv_rows().is_none() && plan.xml_rows().is_none() {
            return Err(argument(ruby, "plan has no executable rows"));
        }
        let mut child_ids = Vec::new();
        for (attribute, field) in &node.fields {
            let FieldValue::Value(value) = field else {
                continue;
            };
            match value {
                HydratedValue::Model(_) | HydratedValue::Array(_) => {}
                _ => continue,
            }
            child_ids.clear();
            collect_field_model_ids_into(value, &mut child_ids);
            let row = row_maps
                .get(node.plan_id.as_str())
                .and_then(|map| map.get(attribute.as_str()));
            for &child_id in &child_ids {
                if visited[child_id] {
                    continue;
                }
                let child_node = document.node(child_id);
                let Some(child_plan) = entry.graph.plan(&child_node.plan_id) else {
                    return Err(argument(
                        ruby,
                        format!(
                            "plan {:?} is not present in the plan graph",
                            child_node.plan_id
                        ),
                    ));
                };
                let child_plan_id = child_node.plan_id.as_str();
                if let Some(&(cached_class, cached_id)) = plan_classes.get(child_plan_id) {
                    classes.store(child_id as isize, cached_class)?;
                    class_ids[child_id] = Some(cached_id);
                    registers[child_id] = row.and_then(|meta| meta.child_register.clone());
                    visited[child_id] = true;
                    stack.push(child_id);
                    continue;
                }
                let child_class = if row.is_some_and(|meta| meta.polymorphic) {
                    cached_resolve_class_for_plan(
                        ruby,
                        None,
                        node_register,
                        register_val,
                        None,
                        &child_plan.model,
                        &mut cache,
                    )?
                } else {
                    cached_resolve_class_for_plan(
                        ruby,
                        Some((class_value, class_id)),
                        node_register,
                        register_val,
                        Some(attribute.as_str()),
                        &child_plan.model,
                        &mut cache,
                    )?
                }
                .ok_or_else(|| {
                    argument(
                        ruby,
                        format!(
                            "cannot resolve model class for child plan {:?} (model {:?})",
                            child_node.plan_id, child_plan.model
                        ),
                    )
                })?;
                let child_class_id = object_identity_with(ruby, child_class, object_id_id)?;
                classes.store(child_id as isize, child_class)?;
                class_ids[child_id] = Some(child_class_id);
                plan_classes.insert(child_plan_id, (child_class, child_class_id));
                registers[child_id] = row.and_then(|meta| meta.child_register.clone());
                visited[child_id] = true;
                stack.push(child_id);
            }
        }
    }

    let built = ruby.ary_new_capa(node_count);
    for _ in 0..node_count {
        built.push(ruby.qnil())?;
    }
    let scratch = ruby.ary_new();
    let mut setter_names: HashMap<String, String> = HashMap::new();
    for plan in entry.graph.plans.values() {
        if let Some(rows) = plan.kv_rows() {
            for row in rows {
                if let Some(attribute) = row.attribute() {
                    setter_names
                        .entry(attribute.to_owned())
                        .or_insert_with(|| format!("{attribute}="));
                }
            }
        }
        if let Some(rows) = plan.xml_rows() {
            for row in rows {
                if let Some(attribute) = row.attribute.as_deref() {
                    setter_names
                        .entry(attribute.to_owned())
                        .or_insert_with(|| format!("{attribute}="));
                }
            }
        }
    }
    let setter_ids: HashMap<&str, Id> = setter_names
        .iter()
        .map(|(attribute, setter)| (attribute.as_str(), ruby.intern(setter)))
        .collect();
    let attribute_symbols: HashMap<&str, Symbol> = setter_names
        .keys()
        .map(|attribute| (attribute.as_str(), ruby.to_symbol(attribute)))
        .collect();
    let allocate_id = cache.id(ruby, "allocate_for_walk");
    let allocate_plain_id = cache.id(ruby, "allocate");
    let init_walk_state_id = cache.id(ruby, "init_walk_state");
    let using_default_id = cache.id(ruby, "using_default?");
    let new_id = cache.id(ruby, "new");
    let lutaml_register_symbol = ruby.to_symbol("lutaml_register");
    let serialize_module = model_serialize_module(ruby);
    let walk_owner = nested_constant(ruby, &["Lutaml", "Model", "Serialize", "Initialization"]);
    let has_fast_walk = root_class
        .check_funcall::<_, _, bool>("respond_to?", (ruby.to_symbol("allocate_for_walk_fast"),))
        .transpose()?
        .unwrap_or(false);
    let mut class_serialize: HashMap<u64, bool> = HashMap::new();
    let mut node_serialize = vec![false; node_count];
    let mut node_maybe_frozen = vec![true; node_count];
    let children = build_children(document);
    let order = postorder(document, &children);

    // XML plans hydrate with the parsed-model construction seam
    // (`instantiate`): absent attributes take their defaults and
    // using-default marks exactly as the Ruby plan hydrator produces.
    let xml_plan = entry
        .graph
        .plan(&entry.root_plan_id)
        .is_some_and(|plan| plan.format == PlanFormat::Xml);
    if xml_plan {
        let root = build_xml_instances(
            ruby,
            entry,
            document,
            classes,
            &class_ids,
            &registers,
            register,
            &order,
            &children,
            &mut cache,
            &mut node_serialize,
        )?;
        return Ok(root);
    }

    for &node_id in &order {
        let node = document.node(node_id);
        let class_value = classes.entry::<Value>(node_id as isize)?;
        if class_value.is_nil() {
            return Err(argument(
                ruby,
                format!("model class for node {node_id} was not resolved"),
            ));
        }
        let Some(plan) = entry.graph.plan(&node.plan_id) else {
            return Err(argument(
                ruby,
                format!("plan {:?} is not present in the plan graph", node.plan_id),
            ));
        };
        let unmapped_target = plan.unmapped_row().map(|row| row.target);
        let node_register: Option<&str> = registers[node_id]
            .as_deref()
            .or(entry.key.register.as_deref())
            .or(register);
        let class_id = class_ids[node_id].ok_or_else(|| {
            argument(
                ruby,
                format!("model class id for node {node_id} was not resolved"),
            )
        })?;
        let is_serialize = *class_serialize.entry(class_id).or_insert_with(|| {
            serialize_module.is_some_and(|module| class_value.is_kind_of(module))
        });
        node_serialize[node_id] = is_serialize;
        let effective_register =
            cached_resolve_register(ruby, class_value, class_id, node_register, &mut cache)?;
        let custom_new = cached_custom_new(ruby, class_value, class_id, &mut cache)?;

        let instance = if custom_new {
            let attrs = ruby.hash_new();
            for (attribute, field) in &node.fields {
                if matches!(field, FieldValue::Absent) {
                    continue;
                }
                if attribute == crate::stream_api::STREAM_UNMAPPED_TARGET {
                    continue;
                }
                let is_unmapped = unmapped_target.as_deref() == Some(attribute.as_str());
                if !node.is_present(attribute) && !is_unmapped {
                    // Absent rows are constructor-owned on the custom-new seam.
                    continue;
                }
                let converted = match field {
                    FieldValue::Absent => continue,
                    FieldValue::Null => ruby.qnil().as_value(),
                    FieldValue::Value(value) => {
                        hydrated_value_to_host(ruby, built, scratch, value)?
                    }
                };
                attrs.aset(
                    attribute_symbols
                        .get(attribute.as_str())
                        .copied()
                        .unwrap_or_else(|| ruby.to_symbol(attribute)),
                    converted,
                )?;
            }
            if !effective_register.is_nil() {
                attrs.aset(lutaml_register_symbol, effective_register)?;
            }
            class_value.funcall::<_, _, Value>(new_id, (KwArgs(attrs),))?
        } else {
            let fast_allocate = cached_walk_fast(
                ruby,
                class_value,
                class_id,
                node_register,
                effective_register,
                walk_owner,
                &mut cache,
            )?;
            let instance: Value = if fast_allocate && has_fast_walk {
                class_value.funcall(
                    cache.id(ruby, "allocate_for_walk_fast"),
                    (effective_register,),
                )?
            } else if fast_allocate {
                let allocated: Value = class_value.funcall(allocate_plain_id, ())?;
                allocated.funcall::<_, _, Value>(init_walk_state_id, (effective_register,))?;
                allocated
            } else {
                class_value.funcall(allocate_id, (effective_register,))?
            };
            if fast_allocate {
                node_maybe_frozen[node_id] = false;
            }
            for (attribute, field) in &node.fields {
                if matches!(field, FieldValue::Absent) {
                    continue;
                }
                if attribute == crate::stream_api::STREAM_UNMAPPED_TARGET {
                    continue;
                }
                let is_unmapped = unmapped_target.as_deref() == Some(attribute.as_str());
                if !node.is_present(attribute) && !is_unmapped {
                    // Absent-alias mark guard (#1603): a sibling alias row (or
                    // a custom constructor) that set the attribute owns it; the
                    // absent spelling must not clobber it with the default.
                    let attribute_symbol = attribute_symbols
                        .get(attribute.as_str())
                        .copied()
                        .unwrap_or_else(|| ruby.to_symbol(attribute));
                    let using_default = match instance
                        .check_funcall::<_, _, bool>(using_default_id, (attribute_symbol,))
                    {
                        Some(result) => result?,
                        None => true,
                    };
                    if !using_default {
                        continue;
                    }
                }
                let converted = match field {
                    FieldValue::Absent => continue,
                    FieldValue::Null => ruby.qnil().as_value(),
                    FieldValue::Value(value) => {
                        hydrated_value_to_host(ruby, built, scratch, value)?
                    }
                };
                let setter_id = setter_ids
                    .get(attribute.as_str())
                    .copied()
                    .unwrap_or_else(|| ruby.intern(&format!("{attribute}=")));
                instance.funcall::<_, _, Value>(setter_id, (converted,))?;
            }
            instance
        };

        built.store(node_id as isize, instance)?;
    }

    let root = built.entry::<Value>(document.root as isize)?;
    if root.is_nil() {
        return Err(argument(ruby, "root model instance was not constructed"));
    }
    // Wire parent/root links after every instance exists so a deep chain's
    // descendants all receive the document root rather than the intermediate
    // ancestor that happened to be constructed first in post-order.
    let parent_ivar_id = ruby.intern("@lutaml_parent");
    let root_ivar_id = ruby.intern("@lutaml_root");
    for &node_id in &order {
        let instance = built.entry::<Value>(node_id as isize)?;
        if instance.is_nil() {
            continue;
        }
        wire_child_links(
            ruby,
            built,
            &children[node_id],
            instance,
            root,
            &node_serialize,
            &node_maybe_frozen,
            parent_ivar_id,
            root_ivar_id,
        )?;
    }
    if let Some(raw) = raw {
        let assign_id = cache.id(ruby, "assign_unknown_fields");
        attach_complements(ruby, entry, document, built, raw, assign_id)?;
    }
    attach_stream_complements(ruby, entry, document, built)?;
    Ok(root)
}

/// Attach the unknown record keys captured in a streaming plan's synthetic
/// unmapped field to each model's complement. Streaming hydration has no raw
/// document tree to scan, so the engine's unmapped rows carry the residue.
fn attach_stream_complements(
    ruby: &Ruby,
    entry: &PlanEntry,
    document: &HydratedDocument,
    built: RArray,
) -> Result<(), Error> {
    let Some(complementable) = nested_constant(ruby, &["Lutaml", "Model", "Complementable"])
        .and_then(|value| RModule::try_convert(value).ok())
    else {
        return Ok(());
    };
    let Some(support) = nested_constant(ruby, &["Lutaml", "KeyValue", "ComplementSupport"]) else {
        return Ok(());
    };
    for node_id in 0..document.nodes.len() {
        let node = document.node(node_id);
        let Some(plan) = entry.graph.plan(&node.plan_id) else {
            continue;
        };
        let Some(unmapped) = plan.unmapped_row() else {
            continue;
        };
        if unmapped.target != crate::stream_api::STREAM_UNMAPPED_TARGET {
            continue;
        }
        let Some((_, FieldValue::Value(HydratedValue::Raw(Neutral::Object(map))))) = node
            .fields
            .iter()
            .find(|(attribute, _)| attribute == &unmapped.target)
        else {
            continue;
        };
        if map.entries().is_empty() {
            continue;
        }
        let instance = built.entry::<Value>(node_id as isize)?;
        if instance.is_nil() || !instance.is_kind_of(complementable) {
            continue;
        }
        let data = neutral_to_ruby(ruby, &Neutral::Object(map.clone()))?;
        let empty_claimed = ruby.hash_new();
        let format_symbol = ruby.to_symbol(plan.format.as_str());
        support.funcall::<_, _, Value>(
            "assign_unknown_fields",
            (instance, data, empty_claimed, format_symbol),
        )?;
    }
    Ok(())
}

/// Construct the Ruby instances of an XML plan document in post-order
/// through each model class's `instantiate` seam (the same constructor the
/// Ruby XML plan hydrator calls), then wire the parent/root links.
#[allow(clippy::too_many_arguments)]
fn build_xml_instances(
    ruby: &Ruby,
    entry: &PlanEntry,
    document: &HydratedDocument,
    classes: RArray,
    class_ids: &[Option<u64>],
    registers: &[Option<String>],
    register: Option<&str>,
    order: &[NodeId],
    children: &[Vec<NodeId>],
    cache: &mut HostCache,
    node_serialize: &mut Vec<bool>,
) -> Result<Value, Error> {
    let node_count = document.nodes.len();
    let built = ruby.ary_new_capa(node_count);
    for _ in 0..node_count {
        built.push(ruby.qnil())?;
    }
    let scratch = ruby.ary_new();
    let instantiate_id = cache.id(ruby, "instantiate");
    let serialize_module = model_serialize_module(ruby);
    let mut serialize_flags = vec![false; node_count];
    let node_maybe_frozen = vec![true; node_count];

    for &node_id in order {
        let node = document.node(node_id);
        let class_value = classes.entry::<Value>(node_id as isize)?;
        if class_value.is_nil() {
            return Err(argument(
                ruby,
                format!("model class for node {node_id} was not resolved"),
            ));
        }
        let class_id = class_ids[node_id].ok_or_else(|| {
            argument(
                ruby,
                format!("model class id for node {node_id} was not resolved"),
            )
        })?;
        serialize_flags[node_id] =
            serialize_module.is_some_and(|module| class_value.is_kind_of(module));
        let node_register: Option<&str> = registers[node_id]
            .as_deref()
            .or(entry.key.register.as_deref())
            .or(register);
        let effective_register =
            cached_resolve_register(ruby, class_value, class_id, node_register, cache)?;
        let attrs = ruby.hash_new();
        for (attribute, field) in &node.fields {
            match field {
                FieldValue::Absent => continue,
                FieldValue::Null => {
                    attrs.aset(ruby.to_symbol(attribute), ruby.qnil())?;
                }
                FieldValue::Value(value) => {
                    let converted = hydrated_value_to_host(ruby, built, scratch, value)?;
                    attrs.aset(ruby.to_symbol(attribute), converted)?;
                }
            }
        }
        let instance: Value = class_value.funcall(instantiate_id, (attrs, effective_register))?;
        built.store(node_id as isize, instance)?;
    }

    *node_serialize = serialize_flags;
    let root = built.entry::<Value>(document.root as isize)?;
    if root.is_nil() {
        return Err(argument(ruby, "root model instance was not constructed"));
    }
    let parent_ivar_id = ruby.intern("@lutaml_parent");
    let root_ivar_id = ruby.intern("@lutaml_root");
    for &node_id in order {
        let instance = built.entry::<Value>(node_id as isize)?;
        if instance.is_nil() {
            continue;
        }
        wire_child_links(
            ruby,
            built,
            &children[node_id],
            instance,
            root,
            node_serialize,
            &node_maybe_frozen,
            parent_ivar_id,
            root_ivar_id,
        )?;
    }
    Ok(root)
}

// ---- XML emission: real Ruby model instances -> hydrated document --------

enum XmlBuildTask {
    Enter {
        plan_id: String,
        anchor: usize,
        node_id: usize,
    },
    Exit {
        identity: u64,
    },
}

fn xml_set_field(fields: &mut Vec<(String, FieldValue)>, attribute: &str, value: FieldValue) {
    if let Some((_, slot)) = fields.iter_mut().find(|(name, _)| name == attribute) {
        *slot = value;
    } else {
        fields.push((attribute.to_owned(), value));
    }
}

fn xml_render_attribute(
    ruby: &Ruby,
    instance: Value,
    attribute_id: Id,
    using_default_id: Id,
    value: Option<Value>,
    collection: bool,
) -> Result<bool, Error> {
    if !using_default(instance, attribute_id, using_default_id)? {
        return Ok(true);
    }
    if !collection {
        return Ok(false);
    }
    let Some(value) = value else {
        return Ok(false);
    };
    if value.is_nil() {
        return Ok(false);
    }
    match collection_is_empty(ruby, value)? {
        Some(empty) => Ok(!empty),
        None => Ok(false),
    }
}

/// Build the hydrated document for a real Ruby model instance through an XML
/// plan graph. The graph traversal is explicit-stack and iterative; nested
/// instances are anchored in `HostCache::anchors` so `GC.stress` and
/// `GC.compact` see every intermediate reference.
pub(crate) fn build_xml_model_document(
    ruby: &Ruby,
    entry: &PlanEntry,
    instance: Value,
) -> Result<HydratedDocument, Error> {
    let mut cache = HostCache::new(ruby);
    cache.anchors.push(instance)?;
    let anchors = cache.anchors;
    let object_id_id = cache.id(ruby, "object_id");
    let using_default_id = cache.id(ruby, "using_default?");
    let lutaml_register_id = cache.id(ruby, "lutaml_register");
    let mut nodes: Vec<Option<HydratedModel>> = vec![None];
    let mut path: HashSet<u64> = HashSet::new();
    let mut tasks = vec![XmlBuildTask::Enter {
        plan_id: entry.root_plan_id.clone(),
        anchor: 0,
        node_id: 0,
    }];

    while let Some(task) = tasks.pop() {
        match task {
            XmlBuildTask::Exit { identity } => {
                path.remove(&identity);
            }
            XmlBuildTask::Enter {
                plan_id,
                anchor,
                node_id,
            } => {
                let instance: Value = anchors.entry(anchor as isize)?;
                let Some(plan) = entry.graph.plan(&plan_id) else {
                    return Err(argument(
                        ruby,
                        format!("plan {plan_id:?} is not present in the plan graph"),
                    ));
                };
                let Some(rows) = plan.xml_rows() else {
                    return Err(argument(ruby, format!("plan {plan_id:?} has no XML rows")));
                };
                let tracks_children = rows.iter().any(|row| {
                    matches!(row.kind, XmlRowKind::Nested | XmlRowKind::OrderedDeferred)
                });
                let identity = if tracks_children {
                    let identity = object_identity_with(ruby, instance, object_id_id)?;
                    if path.contains(&identity) {
                        return Err(cyclic_error(ruby, &class_name_of(ruby, instance)));
                    }
                    path.insert(identity);
                    Some(identity)
                } else {
                    None
                };

                let class_value = instance.class().as_value();
                let class_id = object_identity_with(ruby, class_value, object_id_id)?;
                let mut fields: Vec<(String, FieldValue)> = Vec::new();
                let mut processed_attributes: HashSet<String> = HashSet::new();
                let mut processed_elements: HashSet<String> = HashSet::new();
                let mut scheduled: Vec<XmlBuildTask> = Vec::new();

                for row in rows {
                    let Some(attribute) = row.attribute.as_deref() else {
                        continue;
                    };
                    let is_attribute = row.is_attribute();
                    let seen = if is_attribute {
                        &mut processed_attributes
                    } else {
                        &mut processed_elements
                    };
                    if !seen.insert(attribute.to_owned()) {
                        continue;
                    }
                    let kind = row.kind;
                    if !matches!(
                        kind,
                        XmlRowKind::Scalar
                            | XmlRowKind::CollectionNative
                            | XmlRowKind::Spelling
                            | XmlRowKind::Nested
                            | XmlRowKind::Attribute
                    ) {
                        return Err(unsupported_plan_shape(
                            ruby,
                            format!("xml row kind {} is not emittable", kind.wire_name()),
                        ));
                    }

                    let getter_id = cache.id(ruby, attribute);
                    let value = read_attribute_id(ruby, instance, getter_id);
                    let collection = row.collection
                        || matches!(kind, XmlRowKind::CollectionNative)
                        || matches!(kind, XmlRowKind::Nested)
                            && value
                                .as_ref()
                                .is_some_and(|value| RArray::from_value(*value).is_some());
                    let render = xml_render_attribute(
                        ruby,
                        instance,
                        getter_id,
                        using_default_id,
                        value,
                        collection,
                    )?;
                    if !render {
                        xml_set_field(&mut fields, attribute, FieldValue::Absent);
                        continue;
                    }
                    let Some(value) = value else {
                        xml_set_field(&mut fields, attribute, FieldValue::Absent);
                        continue;
                    };
                    if value.is_nil() {
                        xml_set_field(&mut fields, attribute, FieldValue::Null);
                        continue;
                    }

                    if kind == XmlRowKind::Nested {
                        let Some(child_plan) = row.plan.clone() else {
                            return Err(argument(
                                ruby,
                                format!("nested row {attribute:?} carries no child plan"),
                            ));
                        };
                        let anchors_list = match anchor_items(ruby, anchors, value)? {
                            Some(ids) => ids,
                            None => vec![anchor_value(anchors, value)?],
                        };
                        let mut hydrated = Vec::with_capacity(anchors_list.len());
                        for item_anchor in anchors_list {
                            let item: Value = anchors.entry(item_anchor as isize)?;
                            if item.is_nil() {
                                hydrated.push(HydratedValue::Null);
                                continue;
                            }
                            let child_class = item.class().as_value();
                            let child_class_id =
                                object_identity_with(ruby, child_class, object_id_id)?;
                            let resolved = resolve_polymorphic_plan(
                                &entry.graph,
                                &child_plan,
                                None,
                                ruby,
                                item,
                                child_class_id,
                                &mut cache,
                            )?
                            .to_owned();
                            let child_id = nodes.len();
                            nodes.push(None);
                            scheduled.push(XmlBuildTask::Enter {
                                plan_id: resolved,
                                anchor: item_anchor,
                                node_id: child_id,
                            });
                            hydrated.push(HydratedValue::Model(child_id));
                        }
                        let field = if collection || hydrated.len() != 1 {
                            FieldValue::Value(HydratedValue::Array(hydrated))
                        } else {
                            match hydrated.pop() {
                                Some(value) => FieldValue::Value(value),
                                None => FieldValue::Null,
                            }
                        };
                        xml_set_field(&mut fields, attribute, field);
                        continue;
                    }

                    let type_value = cached_attribute_type_lazy(
                        ruby,
                        instance,
                        class_value,
                        class_id,
                        plan.register.as_deref(),
                        attribute,
                        lutaml_register_id,
                        &mut cache,
                    )?;
                    let anchors_list = match anchor_items(ruby, anchors, value)? {
                        Some(ids) => ids,
                        None => vec![anchor_value(anchors, value)?],
                    };
                    let is_multiple = collection || anchors_list.len() != 1;
                    let mut hydrated = Vec::with_capacity(anchors_list.len());
                    for item_anchor in anchors_list {
                        let item: Value = anchors.entry(item_anchor as isize)?;
                        hydrated.push(serialize_scalar_item(ruby, type_value, item, false, None)?);
                    }
                    let field = if is_multiple {
                        FieldValue::Value(HydratedValue::Array(hydrated))
                    } else {
                        match hydrated.pop() {
                            Some(value) => FieldValue::Value(value),
                            None => FieldValue::Null,
                        }
                    };
                    xml_set_field(&mut fields, attribute, field);
                }

                nodes[node_id] = Some(HydratedModel {
                    plan_id: plan_id.clone(),
                    model: plan.model.clone(),
                    fields,
                    present_attributes: BTreeSet::new(),
                    content_order: Vec::new(),
                });
                if let Some(identity) = identity {
                    tasks.push(XmlBuildTask::Exit { identity });
                }
                for child in scheduled.into_iter().rev() {
                    tasks.push(child);
                }
            }
        }
    }

    let nodes = nodes
        .into_iter()
        .enumerate()
        .map(|(index, node)| {
            node.ok_or_else(|| argument(ruby, format!("model node {index} was not built")))
        })
        .collect::<Result<Vec<_>, _>>()?;
    Ok(HydratedDocument {
        root: 0,
        nodes,
        namespace_prefixes: Default::default(),
    })
}

fn attach_complements(
    ruby: &Ruby,
    entry: &PlanEntry,
    document: &HydratedDocument,
    built: RArray,
    raw: &Neutral,
    assign_id: Id,
) -> Result<(), Error> {
    if raw.as_object().is_none() {
        return Ok(());
    }
    let Some(complementable) = nested_constant(ruby, &["Lutaml", "Model", "Complementable"])
        .and_then(|value| RModule::try_convert(value).ok())
    else {
        return Ok(());
    };
    let Some(support) = nested_constant(ruby, &["Lutaml", "KeyValue", "ComplementSupport"]) else {
        return Ok(());
    };
    let format = entry
        .graph
        .plan(&entry.root_plan_id)
        .map(|plan| plan.format.as_str())
        .unwrap_or("json");
    let format_symbol = ruby.to_symbol(format);

    let mut stack: Vec<(NodeId, &Neutral)> = vec![(document.root, raw)];
    while let Some((node_id, raw_slice)) = stack.pop() {
        let node = document.node(node_id);
        if !entry.unmapped_plans.contains(node.plan_id.as_str()) {
            if let Some(object) = raw_slice.as_object() {
                let claimed = entry.claimed_keys.get(node.plan_id.as_str());
                let has_unknown = object
                    .entries()
                    .iter()
                    .any(|(key, _)| !claimed.is_some_and(|set| set.contains(key.as_str())));
                if has_unknown {
                    let instance = built.entry::<Value>(node_id as isize)?;
                    if !instance.is_nil() && instance.is_kind_of(complementable) {
                        let unknown: Vec<(&str, &Neutral)> = object
                            .entries()
                            .iter()
                            .filter(|(key, _)| {
                                !claimed.is_some_and(|set| set.contains(key.as_str()))
                            })
                            .map(|(key, value)| (key.as_str(), value))
                            .collect();
                        let data = ruby.hash_new();
                        for (key, value) in unknown {
                            let converted = neutral_to_ruby(ruby, value)?;
                            data.aset(key, converted)?;
                        }
                        let empty_claimed = ruby.hash_new();
                        support.funcall::<_, _, Value>(
                            assign_id,
                            (instance, data, empty_claimed, format_symbol),
                        )?;
                    }
                }
            }
        }
        if let Some(children) = entry.model_rows.get(node.plan_id.as_str()) {
            let object = raw_slice.as_object();
            for (attribute, wire, collection) in children {
                let field = node
                    .fields
                    .iter()
                    .find(|(name, _)| name == attribute)
                    .map(|(_, field)| field);
                let Some(FieldValue::Value(value)) = field else {
                    continue;
                };
                let Some(raw_wire) = object.and_then(|object| object.get(wire)) else {
                    continue;
                };
                if *collection {
                    let (HydratedValue::Array(items), Neutral::Array(raw_items)) =
                        (value, raw_wire)
                    else {
                        continue;
                    };
                    for (item, raw_item) in items.iter().zip(raw_items.iter()) {
                        if let HydratedValue::Model(child_id) = item {
                            stack.push((*child_id, raw_item));
                        }
                    }
                } else if let HydratedValue::Model(child_id) = value {
                    stack.push((*child_id, raw_wire));
                }
            }
        }
    }
    Ok(())
}

// ---- Emission: real Ruby model instances -> wire values -------------------

fn parse_float_or_fail(ruby: &Ruby, number: f64, json: bool) -> Result<String, Error> {
    if number.is_finite() {
        return Ok(lutaml_rs::values::float_wire(number));
    }
    let label = if number.is_nan() {
        "NaN"
    } else if number.is_sign_negative() {
        "-Infinity"
    } else {
        "Infinity"
    };
    if json {
        Err(json_generator_error(
            ruby,
            format!("{label} not allowed in JSON"),
        ))
    } else {
        Err(argument(
            ruby,
            format!("non-finite Float {label} cannot be represented as a wire value"),
        ))
    }
}

fn ruby_string_lossy_for_wire(ruby: &Ruby, value: Value, json: bool) -> Result<String, Error> {
    let Some(text) = RString::from_value(value) else {
        return Err(argument(ruby, "expected a Ruby String"));
    };
    match text.to_string() {
        Ok(text) => Ok(text),
        Err(_) if json => Err(json_generator_error(
            ruby,
            "source sequence is illegal/malformed utf-8",
        )),
        Err(_) => Err(argument(ruby, "Ruby String value is not valid UTF-8")),
    }
}

fn ruby_inspect(ruby: &Ruby, value: Value) -> String {
    let _ = ruby;
    value
        .funcall::<_, _, String>("inspect", ())
        .unwrap_or_else(|_| "<value>".to_owned())
}

fn unroll_type_wrapper(
    ruby: &Ruby,
    value: Value,
    type_value: Option<Value>,
) -> Result<Value, Error> {
    let Some(type_class) = type_value else {
        return Ok(value);
    };
    if RClass::try_convert(type_class).is_err() {
        return Ok(value);
    }
    let instance_of = value
        .funcall::<_, _, bool>("instance_of?", (type_class,))
        .unwrap_or(false);
    if instance_of {
        return value.funcall("value", ());
    }
    let _ = ruby;
    Ok(value)
}

fn hash_type_class(ruby: &Ruby) -> Option<Value> {
    nested_constant(ruby, &["Lutaml", "Model", "Type", "Hash"])
}

fn has_custom_hash_serialize(ruby: &Ruby, type_value: Value) -> Result<bool, Error> {
    let Some(hash_type) = hash_type_class(ruby) else {
        return Ok(false);
    };
    if RClass::try_convert(type_value).is_err() {
        return Ok(false);
    }
    let is_hash_type = type_value
        .funcall::<_, _, bool>("<=", (hash_type,))
        .unwrap_or(false);
    if !is_hash_type {
        return Ok(false);
    }
    let method_value: Value = type_value.funcall("method", (ruby.to_symbol("serialize"),))?;
    let owner: Value = method_value.funcall("owner", ())?;
    Ok(!owner.equal(hash_type)?)
}

fn serialize_scalar_item(
    ruby: &Ruby,
    type_value: Option<Value>,
    value: Value,
    json: bool,
    string_fast: Option<(usize, RArray)>,
) -> Result<HydratedValue, Error> {
    if let (Some((index, anchors)), Some(type_class)) = (string_fast, type_value) {
        let type_string: Value = anchors.entry(index as isize)?;
        if RString::from_value(value).is_some()
            && value.class().as_value().equal(ruby.class_string())?
            && type_class.equal(type_string)?
        {
            let text = ruby_string_lossy_for_wire(ruby, value, json)?;
            return Ok(HydratedValue::Scalar(ScalarValue::Text {
                builtin: BuiltinType::String,
                value: text,
            }));
        }
    }
    let value = unroll_type_wrapper(ruby, value, type_value)?;
    if value.is_nil() {
        return Ok(HydratedValue::Null);
    }
    if value.is_kind_of(ruby.class_true_class()) {
        return Ok(HydratedValue::Scalar(ScalarValue::Boolean(true)));
    }
    if value.is_kind_of(ruby.class_false_class()) {
        return Ok(HydratedValue::Scalar(ScalarValue::Boolean(false)));
    }
    let is_hash = RHash::from_value(value).is_some();
    let mut value = value;
    if is_hash {
        if let Some(type_class) = type_value {
            if has_custom_hash_serialize(ruby, type_class)? {
                value = type_class.funcall("serialize", (value,))?;
            }
        }
    } else if let Some(type_class) = type_value {
        if RClass::try_convert(type_class).is_ok() {
            let mut skip = false;
            if let Some((index, anchors)) = string_fast {
                let type_string: Value = anchors.entry(index as isize)?;
                skip = type_class.equal(type_string)?
                    && value.class().as_value().equal(ruby.class_string())?;
            }
            if !skip {
                value = type_class.funcall("serialize", (value,))?;
            }
        }
    }
    if value.is_nil() {
        return Ok(HydratedValue::Null);
    }
    if value.is_kind_of(ruby.class_true_class()) {
        return Ok(HydratedValue::Scalar(ScalarValue::Boolean(true)));
    }
    if value.is_kind_of(ruby.class_false_class()) {
        return Ok(HydratedValue::Scalar(ScalarValue::Boolean(false)));
    }
    if RHash::from_value(value).is_some() {
        let neutral = ruby_wire_to_neutral(ruby, value, json)?;
        return Ok(HydratedValue::Raw(neutral));
    }
    if let Some(float) = Float::from_value(value) {
        let spelling = parse_float_or_fail(ruby, float.to_f64(), json)?;
        return Ok(HydratedValue::Scalar(ScalarValue::Text {
            builtin: BuiltinType::Float,
            value: spelling,
        }));
    }
    if Integer::from_value(value).is_some() {
        let text: String = value.funcall("to_s", ())?;
        return Ok(HydratedValue::Scalar(ScalarValue::Text {
            builtin: BuiltinType::Integer,
            value: text,
        }));
    }
    if let Some(symbol) = Symbol::from_value(value) {
        let text = symbol
            .name()
            .map(|name| name.into_owned())
            .map_err(|_| argument(ruby, "Symbol name is not valid UTF-8"))?;
        return Ok(HydratedValue::Scalar(ScalarValue::Text {
            builtin: BuiltinType::Symbol,
            value: text,
        }));
    }
    if RString::from_value(value).is_some() {
        let text = ruby_string_lossy_for_wire(ruby, value, json)?;
        return Ok(HydratedValue::Scalar(ScalarValue::Text {
            builtin: BuiltinType::String,
            value: text,
        }));
    }
    Err(argument(
        ruby,
        format!(
            "unsupported Ruby scalar value for emission: {}",
            ruby_inspect(ruby, value)
        ),
    ))
}

fn anchor_items(ruby: &Ruby, anchors: RArray, value: Value) -> Result<Option<Vec<usize>>, Error> {
    let array = if let Some(array) = RArray::from_value(value) {
        Some(array)
    } else if let Some(result) = value.check_funcall::<_, _, RArray>("to_a", ()) {
        Some(result?)
    } else {
        None
    };
    let Some(array) = array else {
        return Ok(None);
    };
    let _ = ruby;
    let len = array.len();
    let mut ids = Vec::with_capacity(len);
    for index in 0..len {
        let item: Value = array.entry(index as isize)?;
        let anchor = anchors.len();
        anchors.push(item)?;
        ids.push(anchor);
    }
    Ok(Some(ids))
}

fn anchor_value(anchors: RArray, value: Value) -> Result<usize, Error> {
    let anchor = anchors.len();
    anchors.push(value)?;
    Ok(anchor)
}

fn collection_is_empty(ruby: &Ruby, value: Value) -> Result<Option<bool>, Error> {
    let _ = ruby;
    if let Some(array) = RArray::from_value(value) {
        return Ok(Some(array.is_empty()));
    }
    if let Some(result) = value.check_funcall::<_, _, RArray>("to_a", ()) {
        let array = result?;
        return Ok(Some(array.is_empty()));
    }
    Ok(None)
}

fn using_default(instance: Value, attribute_id: Id, method_id: Id) -> Result<bool, Error> {
    match instance.check_funcall::<_, _, bool>(method_id, (attribute_id,)) {
        Some(result) => result,
        None => Ok(false),
    }
}

fn should_render_attribute(
    ruby: &Ruby,
    instance: Value,
    attribute_id: Id,
    using_default_id: Id,
    value: Option<Value>,
    collection: bool,
) -> Result<bool, Error> {
    if !using_default(instance, attribute_id, using_default_id)? {
        return Ok(true);
    }
    if collection {
        if let Some(value) = value {
            if let Some(empty) = collection_is_empty(ruby, value)? {
                return Ok(!empty);
            }
        }
    }
    Ok(false)
}

#[allow(clippy::too_many_arguments)]
fn should_render_row_attribute(
    ruby: &Ruby,
    instance: Value,
    attribute_id: Id,
    using_default_id: Id,
    value: Option<Value>,
    collection: bool,
    row: &KvRow,
) -> Result<bool, Error> {
    if let Some(actual) = value {
        // A row whose declaration needed the interpretive absent path
        // (`absent_action = walk`) carries an unencodable default (a proc
        // default, for example); its value may be non-nil while still
        // `using_default?`, so the Ruby render policy below must decide.
        // Empty collections whose render_empty policy keeps them on the
        // wire still render under that policy.
        let unencoded_default = matches!(row.absent_action(), Some(AbsentAction::Walk))
            && (!collection || matches!(row.render_empty(), RenderNil::Omit));
        if !actual.is_nil()
            && row.default_value().is_none()
            && !row.empty_collection_default()
            && !unencoded_default
        {
            return Ok(true);
        }
    }
    if should_render_attribute(
        ruby,
        instance,
        attribute_id,
        using_default_id,
        value,
        collection,
    )? {
        return Ok(true);
    }
    // `render_default: true` keeps a default-valued attribute on the wire
    // (MappingRule#render?); the emitter still applies render_nil and
    // render_empty to nil and empty values.
    Ok(row.render_default())
}

enum BuildTask {
    Enter {
        plan_id: String,
        anchor: usize,
        node_id: usize,
    },
    Exit {
        identity: u64,
    },
}

struct ModelBuilder<'r> {
    ruby: &'r Ruby,
    graph: &'r PlanGraph,
    json: bool,
    nodes: Vec<Option<HydratedModel>>,
    path: HashSet<u64>,
    cache: HostCache,
    string_fast: Option<usize>,
    class_cache: Vec<(usize, u64)>,
    complements: HashMap<usize, Vec<(String, Neutral)>>,
    collect_originals: bool,
    originals: HashMap<String, usize>,
}

/// Original Ruby String objects read during emission, keyed by their text.
/// The anchors array owns the references; the Ruby lane returns the
/// attribute strings themselves, so reusing them keeps the native lane's
/// Ruby allocation count at parity instead of minting a copy per scalar.
struct OriginalScalars {
    anchors: RArray,
    by_text: HashMap<String, usize>,
}

impl OriginalScalars {
    fn get(&self, text: &str) -> Result<Option<Value>, Error> {
        match self.by_text.get(text) {
            Some(&index) => Ok(Some(self.anchors.entry(index as isize)?)),
            None => Ok(None),
        }
    }
}

fn scalar_string_anchor(
    ruby: &Ruby,
    cache: &HostCache,
    string_fast: Option<usize>,
    type_value: Option<Value>,
    value: Value,
    anchors: RArray,
) -> Result<Option<usize>, Error> {
    let Some(index) = string_fast else {
        return Ok(None);
    };
    let Some(type_class) = type_value else {
        return Ok(None);
    };
    if RClass::try_convert(type_class).is_err()
        || RString::from_value(value).is_none()
        || !value.class().as_value().equal(ruby.class_string())?
    {
        return Ok(None);
    }
    let type_string = cache.value(index)?;
    if !type_class.equal(type_string)? {
        return Ok(None);
    }
    let anchor = anchors.len();
    anchors.push(value)?;
    Ok(Some(anchor))
}

impl<'r> ModelBuilder<'r> {
    fn alloc_node(&mut self) -> usize {
        let id = self.nodes.len();
        self.nodes.push(None);
        id
    }

    fn class_id(
        &mut self,
        ruby: &Ruby,
        class_value: Value,
        object_id_id: Id,
    ) -> Result<u64, Error> {
        for &(anchor, id) in &self.class_cache {
            let cached = self.cache.value(anchor)?;
            if cached.equal(class_value)? {
                return Ok(id);
            }
        }
        let id = object_identity_with(ruby, class_value, object_id_id)?;
        let anchor = self.cache.anchor(class_value)?;
        self.class_cache.push((anchor, id));
        Ok(id)
    }

    #[allow(clippy::too_many_arguments)]
    fn build_fields(
        &mut self,
        anchors: RArray,
        plan_id: &str,
        plan: &lutaml_rs::plan::Plan,
        rows: &[KvRow],
        instance: Value,
        node_id: usize,
        scheduled: &mut Vec<BuildTask>,
    ) -> Result<(), Error> {
        let ruby = self.ruby;
        let class_value = instance.class().as_value();
        let object_id_id = self.cache.id(ruby, "object_id");
        let class_id = self.class_id(ruby, class_value, object_id_id)?;
        let lutaml_register_id = self.cache.id(ruby, "lutaml_register");
        let json = self.json;
        let string_fast = self.string_fast.map(|index| (index, self.cache.anchors));
        let mut fields: Vec<(String, FieldValue)> = Vec::new();
        let using_default_id = self.cache.id(ruby, "using_default?");

        for row in rows {
            match row {
                KvRow::Unmapped { .. } => {}
                KvRow::Scalar {
                    attribute,
                    collection,
                    ..
                } => {
                    let getter_id = self.cache.id(ruby, attribute);
                    let value = read_attribute_id(ruby, instance, getter_id);
                    let render = should_render_row_attribute(
                        ruby,
                        instance,
                        getter_id,
                        using_default_id,
                        value.as_ref().copied(),
                        *collection,
                        row,
                    )?;
                    let field = if !render {
                        FieldValue::Absent
                    } else {
                        match value {
                            None => FieldValue::Null,
                            Some(value) if value.is_nil() => FieldValue::Null,
                            Some(value) => {
                                let type_value = cached_attribute_type_lazy(
                                    ruby,
                                    instance,
                                    class_value,
                                    class_id,
                                    plan.register.as_deref(),
                                    attribute,
                                    lutaml_register_id,
                                    &mut self.cache,
                                )?;
                                let string_index = self.string_fast;
                                if *collection {
                                    let item_anchors = match anchor_items(ruby, anchors, value)? {
                                        Some(ids) => ids,
                                        None => vec![anchor_value(anchors, value)?],
                                    };
                                    let mut hydrated = Vec::with_capacity(item_anchors.len());
                                    for anchor in item_anchors {
                                        let item: Value = anchors.entry(anchor as isize)?;
                                        let original = if self.collect_originals {
                                            scalar_string_anchor(
                                                ruby,
                                                &self.cache,
                                                string_index,
                                                type_value,
                                                item,
                                                anchors,
                                            )?
                                        } else {
                                            None
                                        };
                                        let hydrated_item = serialize_scalar_item(
                                            ruby,
                                            type_value,
                                            item,
                                            json,
                                            string_fast,
                                        )?;
                                        if let (
                                            Some(original),
                                            HydratedValue::Scalar(ScalarValue::Text {
                                                builtin: BuiltinType::String,
                                                value: text,
                                            }),
                                        ) = (original, &hydrated_item)
                                        {
                                            self.originals.entry(text.clone()).or_insert(original);
                                        }
                                        hydrated.push(hydrated_item);
                                    }
                                    FieldValue::Value(HydratedValue::Array(hydrated))
                                } else {
                                    let original = if self.collect_originals {
                                        scalar_string_anchor(
                                            ruby,
                                            &self.cache,
                                            string_index,
                                            type_value,
                                            value,
                                            anchors,
                                        )?
                                    } else {
                                        None
                                    };
                                    let hydrated = serialize_scalar_item(
                                        ruby,
                                        type_value,
                                        value,
                                        json,
                                        string_fast,
                                    )?;
                                    if let (
                                        Some(original),
                                        HydratedValue::Scalar(ScalarValue::Text {
                                            builtin: BuiltinType::String,
                                            value: text,
                                        }),
                                    ) = (original, &hydrated)
                                    {
                                        self.originals.entry(text.clone()).or_insert(original);
                                    }
                                    FieldValue::Value(hydrated)
                                }
                            }
                        }
                    };
                    fields.push((attribute.clone(), field));
                }
                KvRow::Model {
                    attribute,
                    plan: child_plan,
                    polymorphic_map,
                    collection,
                    ..
                } => {
                    let getter_id = self.cache.id(ruby, attribute);
                    let value = read_attribute_id(ruby, instance, getter_id);
                    let render = should_render_row_attribute(
                        ruby,
                        instance,
                        getter_id,
                        using_default_id,
                        value.as_ref().copied(),
                        *collection,
                        row,
                    )?;
                    let field = if !render {
                        FieldValue::Absent
                    } else {
                        match value {
                            None => FieldValue::Null,
                            Some(value) if value.is_nil() => FieldValue::Null,
                            Some(value) => {
                                if *collection {
                                    let item_anchors = match anchor_items(ruby, anchors, value)? {
                                        Some(ids) => ids,
                                        None => vec![anchor_value(anchors, value)?],
                                    };
                                    let mut hydrated = Vec::with_capacity(item_anchors.len());
                                    for anchor in item_anchors {
                                        let item: Value = anchors.entry(anchor as isize)?;
                                        if item.is_nil() {
                                            hydrated.push(HydratedValue::Null);
                                            continue;
                                        }
                                        let child_class = item.class().as_value();
                                        let child_class_id =
                                            self.class_id(ruby, child_class, object_id_id)?;
                                        let resolved = resolve_polymorphic_plan(
                                            self.graph,
                                            child_plan,
                                            polymorphic_map.as_ref(),
                                            ruby,
                                            item,
                                            child_class_id,
                                            &mut self.cache,
                                        )?
                                        .to_owned();
                                        let child_id = self.alloc_node();
                                        scheduled.push(BuildTask::Enter {
                                            plan_id: resolved,
                                            anchor,
                                            node_id: child_id,
                                        });
                                        hydrated.push(HydratedValue::Model(child_id));
                                    }
                                    FieldValue::Value(HydratedValue::Array(hydrated))
                                } else {
                                    let child_class = value.class().as_value();
                                    let child_class_id =
                                        self.class_id(ruby, child_class, object_id_id)?;
                                    let resolved = resolve_polymorphic_plan(
                                        self.graph,
                                        child_plan,
                                        polymorphic_map.as_ref(),
                                        ruby,
                                        value,
                                        child_class_id,
                                        &mut self.cache,
                                    )?
                                    .to_owned();
                                    let anchor = anchor_value(anchors, value)?;
                                    let child_id = self.alloc_node();
                                    scheduled.push(BuildTask::Enter {
                                        plan_id: resolved,
                                        anchor,
                                        node_id: child_id,
                                    });
                                    FieldValue::Value(HydratedValue::Model(child_id))
                                }
                            }
                        }
                    };
                    fields.push((attribute.clone(), field));
                }
                KvRow::ChildMap {
                    attribute,
                    plan: row_plan,
                    attr_type,
                    collection,
                    ..
                } => {
                    let getter_id = self.cache.id(ruby, attribute);
                    let value = read_attribute_id(ruby, instance, getter_id);
                    let render = should_render_row_attribute(
                        ruby,
                        instance,
                        getter_id,
                        using_default_id,
                        value.as_ref().copied(),
                        *collection,
                        row,
                    )?;
                    let field = if !render {
                        FieldValue::Absent
                    } else {
                        match value {
                            None => FieldValue::Null,
                            Some(value) if value.is_nil() => FieldValue::Null,
                            Some(value) => {
                                let child_plan_id = resolve_child_map_plan_id(
                                    self.graph,
                                    row_plan.as_deref(),
                                    attr_type,
                                    plan_id,
                                )
                                .ok_or_else(|| {
                                    argument(
                                        ruby,
                                        format!(
                                            "child_map row {attribute:?} in plan {plan_id:?} has no nested plan"
                                        ),
                                    )
                                })?;
                                let item_anchors = match anchor_items(ruby, anchors, value)? {
                                    Some(ids) => ids,
                                    None => vec![anchor_value(anchors, value)?],
                                };
                                let mut hydrated = Vec::with_capacity(item_anchors.len());
                                for anchor in item_anchors {
                                    let item: Value = anchors.entry(anchor as isize)?;
                                    if item.is_nil() {
                                        hydrated.push(HydratedValue::Null);
                                        continue;
                                    }
                                    let child_id = self.alloc_node();
                                    scheduled.push(BuildTask::Enter {
                                        plan_id: child_plan_id.clone(),
                                        anchor,
                                        node_id: child_id,
                                    });
                                    hydrated.push(HydratedValue::Model(child_id));
                                }
                                FieldValue::Value(HydratedValue::Array(hydrated))
                            }
                        }
                    };
                    fields.push((attribute.clone(), field));
                }
            }
        }

        if let Some(unmapped) = plan.unmapped_row() {
            let getter_id = self.cache.id(ruby, &unmapped.target);
            if let Some(value) = read_attribute_id(ruby, instance, getter_id) {
                if !value.is_nil() {
                    let neutral = ruby_wire_to_neutral(ruby, value, json)?;
                    if let Neutral::Object(_) = neutral {
                        fields.push((
                            unmapped.target.clone(),
                            FieldValue::Value(HydratedValue::Raw(neutral)),
                        ));
                    }
                }
            }
        }

        let complement: Value = RObject::from_value(instance)
            .and_then(|object| object.ivar_get::<_, Value>("@complement").ok())
            .unwrap_or_else(|| ruby.qnil().as_value());
        if !complement.is_nil() {
            if let Some(result) = complement.check_funcall::<_, _, Value>("unknown_fields", ()) {
                let unknown = result?;
                if let Some(hash) = RHash::from_value(unknown) {
                    if !hash.is_empty() {
                        let mut entries = Vec::new();
                        hash.foreach(|key: Value, value: Value| -> Result<ForEach, Error> {
                            let key = ruby_key_to_string(ruby, key)?;
                            let neutral = ruby_wire_to_neutral(ruby, value, json)?;
                            entries.push((key, neutral));
                            Ok(ForEach::Continue)
                        })?;
                        if !entries.is_empty() {
                            self.complements.insert(node_id, entries);
                        }
                    }
                }
            }
        }

        self.nodes[node_id] = Some(HydratedModel {
            plan_id: plan_id.to_owned(),
            model: plan.model.clone(),
            fields,
            present_attributes: BTreeSet::new(),
            content_order: Vec::new(),
        });
        Ok(())
    }
}

fn read_attribute_id(ruby: &Ruby, instance: Value, id: Id) -> Option<Value> {
    match instance.check_funcall::<_, _, Value>(id, ()) {
        Some(Ok(value)) => Some(value),
        Some(Err(_)) => Some(ruby.qnil().as_value()),
        None => None,
    }
}

fn resolve_polymorphic_plan<'a>(
    graph: &'a PlanGraph,
    declared: &'a str,
    polymorphic: Option<&'a lutaml_rs::plan::PolymorphicMap>,
    ruby: &Ruby,
    instance: Value,
    class_id: u64,
    cache: &mut HostCache,
) -> Result<&'a str, Error> {
    if let std::collections::hash_map::Entry::Vacant(entry) = cache.class_names.entry(class_id) {
        let name = class_value_name(ruby, instance.class().as_value())?;
        entry.insert(name);
    }
    let class_name = cache
        .class_names
        .get(&class_id)
        .and_then(|name| name.as_deref());
    if let Some(poly) = polymorphic {
        if let Some(name) = class_name {
            for candidate in poly.cases.values() {
                if let Some(plan) = graph.plan(candidate) {
                    if plan.model == name {
                        return Ok(candidate.as_str());
                    }
                }
            }
            if let Some(fallthrough) = &poly.fallthrough {
                if let Some(plan) = graph.plan(fallthrough) {
                    if plan.model == name {
                        return Ok(fallthrough.as_str());
                    }
                }
            }
        }
    }
    // A row whose instance is not of the planned class (a subclass
    // carrying attributes the plan has no rows for) has no plan to
    // follow: the Ruby lane serializes the runtime class, so the fused
    // lane refuses instead of emitting the declared class's rows only.
    if let Some(plan) = graph.plan(declared) {
        if let Some(name) = class_name {
            if plan.model != name {
                return Err(argument(
                    ruby,
                    format!("instance is {name}, the plan serializes {}", plan.model),
                ));
            }
        }
    }
    Ok(declared)
}

fn class_value_name(ruby: &Ruby, class_value: Value) -> Result<Option<String>, Error> {
    let name: Value = class_value.funcall("name", ())?;
    if name.is_nil() {
        // Anonymous classes carry no name; the XML plan builder names
        // their plan model "anonymous:<object_id>", so spell the same
        // identity here and keep the runtime-class mismatch guard
        // active for them too.
        let object_id: Value = class_value.funcall("object_id", ())?;
        let integer = Integer::from_value(object_id)
            .ok_or_else(|| argument(ruby, "class object_id did not return an Integer"))?;
        return Ok(Some(format!("anonymous:{}", integer.to_u64()?)));
    }
    let text = ruby_string(ruby, name, "class name")?;
    Ok(Some(text))
}

fn resolve_child_map_plan_id(
    graph: &PlanGraph,
    row_plan: Option<&str>,
    attr_type: &str,
    owner: &str,
) -> Option<String> {
    if let Some(plan_id) = row_plan {
        if graph.plan(plan_id).is_some() {
            return Some(plan_id.to_owned());
        }
    }
    if !attr_type.is_empty() && graph.plan(attr_type).is_some() {
        return Some(attr_type.to_owned());
    }
    let _ = owner;
    None
}

/// Lower a real Ruby model instance through the plan emission pipeline and
/// return the wire neutral value.
///
/// Graph traversal uses an explicit heap stack: every Ruby instance read
/// during traversal is anchored in a Ruby-owned array and referenced through
/// anchor indices, so deep model chains emit without recursion and stay safe
/// under `GC.stress` and `GC.compact`.
pub(crate) fn emit_model(
    ruby: &Ruby,
    entry: &PlanEntry,
    instance: Value,
    format: PlanFormat,
) -> Result<Neutral, Error> {
    emit_model_wire_neutral(ruby, entry, instance, format, &[])
}

fn compute_string_fast(ruby: &Ruby, cache: &mut HostCache) -> Result<Option<usize>, Error> {
    let Some(type_string) = nested_constant(ruby, &["Lutaml", "Model", "Type", "String"]) else {
        return Ok(None);
    };
    if RClass::try_convert(type_string).is_err() {
        return Ok(None);
    }
    let Some(mode_result) = type_string.check_funcall::<_, _, Value>("white_space_mode", ()) else {
        return Ok(None);
    };
    let mode = mode_result?;
    let preserve = Symbol::from(ruby.intern("preserve"));
    if !mode.equal(preserve)? {
        return Ok(None);
    }
    // `Type::String#serialize` is inherited from `Type::Value` and returns
    // the string unchanged under `:preserve`; the caller's exact-class check
    // keeps subclasses that override `serialize` on the Ruby path.
    Ok(Some(cache.anchor(type_string)?))
}

type ModelComplements = HashMap<usize, Vec<(String, Neutral)>>;

fn build_model_document(
    ruby: &Ruby,
    entry: &PlanEntry,
    instance: Value,
    format: PlanFormat,
    collect_originals: bool,
    anchors: Option<RArray>,
) -> Result<(HydratedDocument, ModelComplements, Option<OriginalScalars>), Error> {
    let json = matches!(format, PlanFormat::Json);
    let mut cache = HostCache::with_anchors(anchors.unwrap_or_else(|| ruby.ary_new()));
    cache.anchors.push(instance)?;
    let anchors = cache.anchors;
    let string_fast = compute_string_fast(ruby, &mut cache)?;
    let mut builder = ModelBuilder {
        ruby,
        graph: &entry.graph,
        json,
        nodes: Vec::new(),
        path: HashSet::new(),
        cache,
        string_fast,
        class_cache: Vec::new(),
        complements: HashMap::new(),
        collect_originals,
        originals: HashMap::new(),
    };
    let object_id_id = builder.cache.id(ruby, "object_id");
    let root_id = builder.alloc_node();
    let mut scheduled = Vec::new();
    let mut tasks = vec![BuildTask::Enter {
        plan_id: entry.root_plan_id.clone(),
        anchor: 0,
        node_id: root_id,
    }];
    while let Some(task) = tasks.pop() {
        match task {
            BuildTask::Enter {
                plan_id,
                anchor,
                node_id,
            } => {
                let instance: Value = anchors.entry(anchor as isize)?;
                let Some(plan) = builder.graph.plan(&plan_id) else {
                    return Err(argument(
                        ruby,
                        format!("plan {plan_id:?} is not present in the plan graph"),
                    ));
                };
                let Some(rows) = plan.kv_rows() else {
                    return Err(argument(ruby, "plan has no key-value rows"));
                };
                let tracks_children = rows
                    .iter()
                    .any(|row| matches!(row, KvRow::Model { .. } | KvRow::ChildMap { .. }));
                let identity = if tracks_children {
                    let identity = object_identity_with(ruby, instance, object_id_id)?;
                    if builder.path.contains(&identity) {
                        return Err(cyclic_error(ruby, &class_name_of(ruby, instance)));
                    }
                    builder.path.insert(identity);
                    Some(identity)
                } else {
                    None
                };
                scheduled.clear();
                let built = builder.build_fields(
                    anchors,
                    &plan_id,
                    plan,
                    rows,
                    instance,
                    node_id,
                    &mut scheduled,
                );
                if let Err(error) = built {
                    if let Some(identity) = identity {
                        builder.path.remove(&identity);
                    }
                    return Err(error);
                }
                if let Some(identity) = identity {
                    tasks.push(BuildTask::Exit { identity });
                }
                for child in scheduled.drain(..).rev() {
                    tasks.push(child);
                }
            }
            BuildTask::Exit { identity } => {
                builder.path.remove(&identity);
            }
        }
    }
    let ModelBuilder {
        nodes: node_slots,
        complements,
        originals,
        ..
    } = builder;
    let nodes = node_slots
        .into_iter()
        .enumerate()
        .map(|(index, node)| {
            node.ok_or_else(|| argument(ruby, format!("model node {index} was not built")))
        })
        .collect::<Result<Vec<_>, _>>()?;
    let document = HydratedDocument {
        root: root_id,
        nodes,
        namespace_prefixes: Default::default(),
    };
    let originals = if collect_originals {
        Some(OriginalScalars {
            anchors,
            by_text: originals,
        })
    } else {
        None
    };
    Ok((document, complements, originals))
}

/// Lower a real Ruby model instance to the document a streaming writer
/// emits. Complement fields outside the plan's rows can only ride a plan
/// with an `unmapped` row; otherwise the Ruby lane must merge them.
pub(crate) fn stream_model_document(
    ruby: &Ruby,
    entry: &PlanEntry,
    instance: Value,
    format: PlanFormat,
) -> Result<HydratedDocument, Error> {
    let (mut document, complements, _originals) =
        build_model_document(ruby, entry, instance, format, false, None)?;
    if !complements.is_empty() {
        merge_stream_complements(ruby, entry, &mut document, &complements)?;
    }
    Ok(document)
}

fn merge_stream_complements(
    ruby: &Ruby,
    entry: &PlanEntry,
    document: &mut HydratedDocument,
    complements: &ModelComplements,
) -> Result<(), Error> {
    for (&node_id, extras) in complements {
        let plan_id = document.node(node_id).plan_id.clone();
        let target = entry
            .graph
            .plan(&plan_id)
            .and_then(|plan| plan.unmapped_row().map(|row| row.target.clone()));
        let Some(target) = target else {
            let keys: Vec<&str> = extras.iter().map(|(key, _)| key.as_str()).collect();
            return Err(unsupported_plan_shape(
                ruby,
                format!(
                    "model carries complement fields ({}) that require an unmapped row for streaming emission",
                    keys.join(", ")
                ),
            ));
        };
        let Some(node) = document.nodes.get_mut(node_id) else {
            return Err(argument(
                ruby,
                format!("stream document node {node_id} is missing"),
            ));
        };
        let mut merged = match node
            .fields
            .iter()
            .find(|(attribute, _)| attribute == &target)
        {
            Some((_, FieldValue::Value(HydratedValue::Raw(Neutral::Object(map))))) => map.clone(),
            _ => ObjectMap::new(),
        };
        for (key, value) in extras {
            if !merged.contains_key(key) {
                merged.insert(key.clone(), value.clone());
            }
        }
        let field = FieldValue::Value(HydratedValue::Raw(Neutral::Object(merged)));
        if let Some((_, slot)) = node
            .fields
            .iter_mut()
            .find(|(attribute, _)| attribute == &target)
        {
            *slot = field;
        } else {
            node.fields.push((target, field));
        }
    }
    Ok(())
}

fn merge_complements_into_wire(
    entry: &PlanEntry,
    document: &HydratedDocument,
    complements: &HashMap<usize, Vec<(String, Neutral)>>,
    explicit: &[(String, Neutral)],
    wire: &mut Neutral,
) {
    if complements.is_empty() && explicit.is_empty() {
        return;
    }
    let mut model_rows: HashMap<&str, HashMap<&str, (&str, bool)>> = HashMap::new();
    for (plan_id, plan) in &entry.graph.plans {
        if let Some(rows) = plan.kv_rows() {
            let mut map = HashMap::new();
            for row in rows {
                if let KvRow::Model {
                    attribute,
                    wire,
                    collection,
                    ..
                } = row
                {
                    map.insert(attribute.as_str(), (wire.as_str(), *collection));
                }
            }
            model_rows.insert(plan_id.as_str(), map);
        }
    }
    let mut parents: HashMap<usize, (usize, String, Option<usize>)> = HashMap::new();
    let mut visited: Vec<usize> = Vec::new();
    let mut stack: Vec<(usize, &Neutral)> = vec![(document.root, wire)];
    while let Some((node_id, wire_node)) = stack.pop() {
        visited.push(node_id);
        let node = document.node(node_id);
        let Some(object) = wire_node.as_object() else {
            continue;
        };
        let row_map = model_rows.get(node.plan_id.as_str());
        for (attribute, field) in &node.fields {
            let FieldValue::Value(value) = field else {
                continue;
            };
            let Some(&(wire_key, collection)) = row_map.and_then(|map| map.get(attribute.as_str()))
            else {
                continue;
            };
            let Some(child_wire) = object.get(wire_key) else {
                continue;
            };
            if collection {
                if let (HydratedValue::Array(items), Neutral::Array(emitted_items)) =
                    (value, child_wire)
                {
                    for (index, (item, emitted_item)) in
                        items.iter().zip(emitted_items.iter()).enumerate()
                    {
                        if let HydratedValue::Model(child_id) = item {
                            parents.insert(*child_id, (node_id, wire_key.to_owned(), Some(index)));
                            stack.push((*child_id, emitted_item));
                        }
                    }
                }
            } else if let HydratedValue::Model(child_id) = value {
                parents.insert(*child_id, (node_id, wire_key.to_owned(), None));
                stack.push((*child_id, child_wire));
            }
        }
    }
    for node_id in visited {
        let own = complements.get(&node_id);
        if own.is_none() && explicit.is_empty() {
            continue;
        }
        let mut combined: Vec<(String, Neutral)> = Vec::new();
        let mut index_by_key: HashMap<&str, usize> = HashMap::new();
        if let Some(own) = own {
            for (key, value) in own {
                index_by_key.insert(key.as_str(), combined.len());
                combined.push((key.clone(), value.clone()));
            }
        }
        for (key, value) in explicit {
            if let Some(&index) = index_by_key.get(key.as_str()) {
                combined[index].1 = value.clone();
            } else {
                index_by_key.insert(key.as_str(), combined.len());
                combined.push((key.clone(), value.clone()));
            }
        }
        if combined.is_empty() {
            continue;
        }
        let mut steps: Vec<(String, Option<usize>)> = Vec::new();
        let mut current = node_id;
        let mut found = node_id == document.root;
        while !found {
            let Some((parent, key, index)) = parents.get(&current) else {
                break;
            };
            steps.push((key.clone(), *index));
            current = *parent;
            if current == document.root {
                found = true;
            }
        }
        if !found {
            continue;
        }
        steps.reverse();
        insert_complement_at(wire, &steps, &combined);
    }
}

fn insert_complement_at(
    target: &mut Neutral,
    steps: &[(String, Option<usize>)],
    extras: &[(String, Neutral)],
) {
    let Some(((key, index), rest)) = steps.split_first() else {
        if let Neutral::Object(map) = target {
            for (key, value) in extras {
                if !map.contains_key(key) {
                    map.insert(key.clone(), value.clone());
                }
            }
        }
        return;
    };
    let next = match target {
        Neutral::Object(map) => map.get_mut(key),
        _ => None,
    };
    let Some(next) = next else {
        return;
    };
    let next = match index {
        Some(index) => match next {
            Neutral::Array(items) => items.get_mut(*index),
            _ => None,
        },
        None => Some(next),
    };
    if let Some(next) = next {
        insert_complement_at(next, rest, extras);
    }
}

struct EmittedWire {
    wire: Neutral,
    originals: Option<OriginalScalars>,
    document: HydratedDocument,
}

/// Clears a reusable plan scratch array when an emit returns or unwinds,
/// so the plan cache never retains emitted model references.
struct ScratchArray {
    array: RArray,
}

impl Drop for ScratchArray {
    fn drop(&mut self) {
        let _ = self.array.clear();
    }
}

fn emit_model_wire_with_originals(
    ruby: &Ruby,
    entry: &PlanEntry,
    instance: Value,
    format: PlanFormat,
    explicit: &[(String, Neutral)],
    collect_originals: bool,
    anchors: Option<RArray>,
) -> Result<EmittedWire, Error> {
    let (document, complements, originals) =
        build_model_document(ruby, entry, instance, format, collect_originals, anchors)?;
    let executor = Executor::new();
    let mut wire = crate::run_pure(|| executor.emit(&entry.graph, &entry.root_plan_id, &document))
        .map_err(|error| crate::plan_api::execution_error(ruby, &error))?;
    merge_complements_into_wire(entry, &document, &complements, explicit, &mut wire);
    Ok(EmittedWire {
        wire,
        originals,
        document,
    })
}

fn emit_model_wire_neutral(
    ruby: &Ruby,
    entry: &PlanEntry,
    instance: Value,
    format: PlanFormat,
    explicit: &[(String, Neutral)],
) -> Result<Neutral, Error> {
    Ok(emit_model_wire_with_originals(ruby, entry, instance, format, explicit, false, None)?.wire)
}

fn row_scalar_builtin(row: &KvRow) -> Option<BuiltinType> {
    match row {
        KvRow::Scalar { scalar_type, .. } => scalar_type.builtin().cloned(),
        _ => None,
    }
}

fn integer_number_text(text: &str) -> Option<String> {
    let (negative, digits) = match text.strip_prefix('-') {
        Some(rest) => (true, rest),
        None => (false, text.strip_prefix('+').unwrap_or(text)),
    };
    if digits.is_empty() || !digits.bytes().all(|byte| byte.is_ascii_digit()) {
        return None;
    }
    let trimmed = digits.trim_start_matches('0');
    if trimmed.is_empty() {
        return Some("0".to_owned());
    }
    Some(if negative {
        format!("-{trimmed}")
    } else {
        trimmed.to_owned()
    })
}

fn is_temporal_builtin(builtin: &BuiltinType) -> bool {
    matches!(
        builtin,
        BuiltinType::Date
            | BuiltinType::DateTime
            | BuiltinType::Time
            | BuiltinType::TimeWithoutDate
    )
}

fn temporal_builtin_class(ruby: &Ruby, builtin: &BuiltinType) -> Option<Value> {
    let name = match builtin {
        BuiltinType::Date => "Date",
        BuiltinType::DateTime => "DateTime",
        BuiltinType::Time => "Time",
        BuiltinType::TimeWithoutDate => "TimeWithoutDate",
        _ => return None,
    };
    nested_constant(ruby, &["Lutaml", "Model", "Type", name])
}

fn is_empty_object(value: &Neutral) -> bool {
    matches!(value, Neutral::Object(map) if map.is_empty())
}

fn convert_json_scalar(row: &KvRow, value: Neutral) -> Neutral {
    let Neutral::String(text) = value else {
        return value;
    };
    if text.is_empty() {
        return Neutral::String(text);
    }
    match row_scalar_builtin(row) {
        Some(BuiltinType::Integer)
        | Some(BuiltinType::PositiveInteger)
        | Some(BuiltinType::NonNegativeInteger) => match integer_number_text(&text) {
            Some(canonical) => Neutral::Number(canonical),
            None => Neutral::String(text),
        },
        Some(BuiltinType::Float) => match text.parse::<f64>() {
            Ok(number) if number.is_finite() => {
                Neutral::Number(lutaml_rs::values::float_wire(number))
            }
            _ => Neutral::String(text),
        },
        Some(BuiltinType::Boolean) => match text.as_str() {
            "true" => Neutral::Bool(true),
            "false" => Neutral::Bool(false),
            _ => Neutral::String(text),
        },
        Some(BuiltinType::Symbol) => Neutral::String(format!(":{text}:")),
        _ => Neutral::String(text),
    }
}

fn scalar_only_child_plan(graph: &PlanGraph, plan_id: &str) -> bool {
    let Some(plan) = graph.plan(plan_id) else {
        return false;
    };
    if plan.unmapped.is_some() {
        return false;
    }
    plan.kv_rows().is_some_and(|rows| {
        !rows.is_empty()
            && rows.iter().all(|row| {
                matches!(
                    row,
                    KvRow::Scalar {
                        collection: false,
                        ..
                    }
                )
            })
    })
}

fn root_child_map_row<'a>(
    graph: &'a PlanGraph,
    root_plan_id: &str,
) -> Option<(&'a KvRow, &'a str)> {
    let plan = graph.plan(root_plan_id)?;
    if plan.unmapped.is_some() {
        return None;
    }
    let rows = plan.kv_rows()?;
    if rows.len() != 1 {
        return None;
    }
    let KvRow::ChildMap {
        root: true,
        plan: Some(child_plan),
        ..
    } = &rows[0]
    else {
        return None;
    };
    graph.plan(child_plan)?;
    Some((&rows[0], child_plan.as_str()))
}

struct ChildMapTargets<'a> {
    has_direct: bool,
    direct: Option<&'a KvRow>,
    paths: Vec<(Vec<String>, &'a KvRow)>,
}

fn child_map_lookup_targets<'a>(
    row: &'a KvRow,
    child_rows: Option<&HashMap<&'a str, &'a KvRow>>,
) -> ChildMapTargets<'a> {
    let mut has_direct = false;
    let mut direct = None;
    let mut targets = Vec::new();
    if let KvRow::ChildMap {
        child_mappings,
        wire_names,
        paths,
        ..
    } = row
    {
        for (attr, mapped_path) in child_mappings {
            let effective = paths.get(attr).unwrap_or(mapped_path);
            let wire = wire_names
                .get(attr)
                .map(String::as_str)
                .unwrap_or(attr.as_str());
            let child_row = child_rows.and_then(|map| map.get(wire).copied());
            match effective {
                ChildMapPath::Key => {}
                ChildMapPath::Value => {
                    has_direct = true;
                    direct = child_row;
                }
                ChildMapPath::Path(parts) if parts.is_empty() => {
                    has_direct = true;
                    direct = child_row;
                }
                ChildMapPath::Path(parts) => {
                    if let Some(child_row) = child_row {
                        targets.push((parts.clone(), child_row));
                    }
                }
            }
        }
    }
    ChildMapTargets {
        has_direct,
        direct,
        paths: targets,
    }
}

fn collect_json_child_map_leaves<'a>(
    object: &ObjectMap,
    prefix: &mut Vec<String>,
    targets: &[(Vec<String>, &'a KvRow)],
    out: &mut Vec<(Vec<String>, &'a KvRow, Neutral)>,
) {
    for (key, value) in object.entries() {
        prefix.push(key.clone());
        if let Some((_, row)) = targets
            .iter()
            .find(|(parts, _)| parts.as_slice() == prefix.as_slice())
        {
            if !value.is_null() {
                out.push((prefix.clone(), *row, value.clone()));
            }
        } else if targets
            .iter()
            .any(|(parts, _)| parts.len() > prefix.len() && parts[..prefix.len()] == prefix[..])
        {
            if let Neutral::Object(nested) = value {
                collect_json_child_map_leaves(nested, prefix, targets, out);
            }
        }
        prefix.pop();
    }
}

fn collect_ruby_child_map_leaves<'a>(
    object: &'a ObjectMap,
    prefix: &mut Vec<String>,
    targets: &[(Vec<String>, &'a KvRow)],
    out: &mut Vec<(Vec<String>, &'a KvRow, &'a Neutral)>,
) {
    for (key, value) in object.entries() {
        prefix.push(key.clone());
        if let Some((_, row)) = targets
            .iter()
            .find(|(parts, _)| parts.as_slice() == prefix.as_slice())
        {
            if !value.is_null() {
                out.push((prefix.clone(), *row, value));
            }
        } else if targets
            .iter()
            .any(|(parts, _)| parts.len() > prefix.len() && parts[..prefix.len()] == prefix[..])
        {
            if let Neutral::Object(nested) = value {
                collect_ruby_child_map_leaves(nested, prefix, targets, out);
            }
        }
        prefix.pop();
    }
}

fn insert_json_child_map_path(root: &mut ObjectMap, parts: &[String], value: Neutral) {
    let Some((last, parents)) = parts.split_last() else {
        return;
    };
    let mut current = root;
    for parent in parents {
        if !matches!(current.get(parent), Some(Neutral::Object(_))) {
            current.insert(parent.clone(), Neutral::Object(ObjectMap::new()));
        }
        match current.get_mut(parent) {
            Some(Neutral::Object(next)) => current = next,
            _ => return,
        }
    }
    current.insert(last.clone(), value);
}

fn insert_ruby_child_map_path(
    ruby: &Ruby,
    root: RHash,
    parts: &[String],
    value: Value,
) -> Result<(), Error> {
    let Some((last, parents)) = parts.split_last() else {
        return Ok(());
    };
    let mut current = root;
    for parent in parents {
        let key = ruby.str_new(parent);
        key.freeze();
        let key_value = key.as_value();
        let next = match current.get(key_value) {
            Some(existing) => match RHash::from_value(existing) {
                Some(hash) => hash,
                None => {
                    let hash = ruby.hash_new();
                    current.aset(key_value, hash.as_value())?;
                    hash
                }
            },
            None => {
                let hash = ruby.hash_new();
                current.aset(key_value, hash.as_value())?;
                hash
            }
        };
        current = next;
    }
    let key = ruby.str_new(last);
    key.freeze();
    current.aset(key.as_value(), value)?;
    Ok(())
}

/// Resolve the concrete plan for a `KvRow::Model` row from its
/// polymorphic discriminator in the emitted wire, for conversion inputs
/// that have no hydrated model document (child-map entries). Mirrors the
/// hydration resolver: a case plan matching the discriminator wins, an
/// unmatched discriminator takes the declared fallthrough when present,
/// and otherwise the row keeps its declared child plan.
fn resolve_polymorphic_wire_plan<'a>(
    graph: &'a PlanGraph,
    declared: &'a str,
    polymorphic: Option<&'a PolymorphicMap>,
    value: &Neutral,
) -> &'a str {
    let Some(poly) = polymorphic else {
        return declared;
    };
    let Some(object) = value.as_object() else {
        return declared;
    };
    let discriminator = match object.get(&poly.discriminator) {
        Some(Neutral::String(text)) | Some(Neutral::Number(text)) => Some(text.as_str()),
        Some(Neutral::Bool(true)) => Some("true"),
        Some(Neutral::Bool(false)) => Some("false"),
        _ => None,
    };
    if let Some(case_plan) = discriminator
        .and_then(|key| poly.cases.get(key))
        .filter(|plan| graph.plan(plan.as_str()).is_some())
    {
        return case_plan.as_str();
    }
    if let Some(fallthrough) = poly
        .fallthrough
        .as_ref()
        .filter(|plan| graph.plan(plan.as_str()).is_some())
    {
        return fallthrough.as_str();
    }
    declared
}

/// The child node of a singular model row in the hydrated document that
/// produced the emitted wire. The wire conversion must apply the same
/// per-node plan the emitter used (the runtime class or concrete plan),
/// not a plan guessed from the wire discriminator: a programmatically
/// built polymorphic child whose discriminator is absent or does not
/// name its own class must keep its case-plan scalar typing.
fn emitted_singular_child_doc_node(
    document: Option<&HydratedDocument>,
    doc_node: Option<NodeId>,
    attribute: &str,
) -> Option<NodeId> {
    let (Some(document), Some(doc_node)) = (document, doc_node) else {
        return None;
    };
    let (_, field) = document
        .node(doc_node)
        .fields
        .iter()
        .find(|(name, _)| name == attribute)?;
    match field.value() {
        Some(HydratedValue::Model(id)) => Some(*id),
        _ => None,
    }
}

/// The child nodes of a collection model row in the hydrated document,
/// aligned with the emitted wire array's items (None when the document
/// has no aligned entry, so the converter falls back to the wire
/// discriminator).
fn emitted_collection_child_doc_nodes(
    document: Option<&HydratedDocument>,
    doc_node: Option<NodeId>,
    attribute: &str,
    value: &Neutral,
) -> Vec<Option<NodeId>> {
    let (Some(document), Some(doc_node)) = (document, doc_node) else {
        return Vec::new();
    };
    let Some((_, field)) = document
        .node(doc_node)
        .fields
        .iter()
        .find(|(name, _)| name == attribute)
    else {
        return Vec::new();
    };
    let Some(HydratedValue::Array(items)) = field.value() else {
        return Vec::new();
    };
    let Neutral::Array(wire_items) = value else {
        return Vec::new();
    };
    if items.len() != wire_items.len() {
        return Vec::new();
    }
    items
        .iter()
        .map(|item| match item {
            HydratedValue::Model(id) => Some(*id),
            _ => None,
        })
        .collect()
}

/// The plan a converted model wire node was emitted under. A hydrated
/// model document always knows the node's plan; only document-less wire
/// shapes (child-map entries) fall back to the discriminator resolver.
fn resolve_emitted_model_plan<'a>(
    graph: &'a PlanGraph,
    document: Option<&'a HydratedDocument>,
    declared: &'a str,
    polymorphic: Option<&'a PolymorphicMap>,
    value: &Neutral,
    doc_node: Option<NodeId>,
) -> &'a str {
    if let (Some(document), Some(node_id)) = (document, doc_node) {
        if let Some(node) = document.nodes.get(node_id) {
            if graph.plan(&node.plan_id).is_some() {
                return node.plan_id.as_str();
            }
        }
    }
    resolve_polymorphic_wire_plan(graph, declared, polymorphic, value)
}

fn convert_wire_for_json<'a>(
    graph: &'a PlanGraph,
    root_plan_id: &'a str,
    wire: Neutral,
    document: Option<&'a HydratedDocument>,
) -> Result<Neutral, String> {
    let mut row_maps: HashMap<&str, HashMap<&str, &'a KvRow>> = HashMap::new();
    for (plan_id, plan) in &graph.plans {
        if let Some(rows) = plan.kv_rows() {
            let mut map = HashMap::with_capacity(rows.len());
            for row in rows {
                if let Some(wire) = row.wire() {
                    map.entry(wire).or_insert(row);
                }
            }
            row_maps.insert(plan_id.as_str(), map);
        }
    }
    enum Task<'a> {
        Node {
            plan_id: &'a str,
            object: ObjectMap,
            doc_node: Option<NodeId>,
        },
        ScalarRow {
            row: &'a KvRow,
            value: Neutral,
        },
        ScalarItem {
            row: &'a KvRow,
            value: Neutral,
        },
        ModelRow {
            plan_id: &'a str,
            polymorphic: Option<&'a PolymorphicMap>,
            collection: bool,
            value: Neutral,
            doc_node: Option<NodeId>,
            doc_nodes: Vec<Option<NodeId>>,
        },
        ModelItem {
            plan_id: &'a str,
            polymorphic: Option<&'a PolymorphicMap>,
            value: Neutral,
            doc_node: Option<NodeId>,
        },
        Generic(Neutral),
        BuildArray {
            len: usize,
            drop_empty: bool,
        },
        BuildObject {
            keys: Vec<String>,
            drop_empty: Vec<bool>,
        },
        RootChildMap {
            row: &'a KvRow,
            child_plan_id: &'a str,
            entries: Vec<(String, Neutral)>,
        },
        ChildMapEntry {
            row: &'a KvRow,
            child_plan_id: &'a str,
            value: Neutral,
        },
        ChildMapValue {
            row: &'a KvRow,
            value: Neutral,
        },
        BuildChildMapPaths {
            paths: Vec<Vec<String>>,
        },
        BuildRootMap {
            keys: Vec<String>,
            keys_only: bool,
        },
    }
    let root_object = match wire {
        Neutral::Object(map) => map,
        other => return Ok(other),
    };
    let mut results: Vec<Neutral> = Vec::new();
    let mut actions: Vec<Task<'a>> = match root_child_map_row(graph, root_plan_id) {
        Some((row, child_plan_id)) => vec![Task::RootChildMap {
            row,
            child_plan_id,
            entries: root_object.into_entries(),
        }],
        None => vec![Task::Node {
            plan_id: root_plan_id,
            object: root_object,
            doc_node: document.map(|doc| doc.root),
        }],
    };
    while let Some(task) = actions.pop() {
        match task {
            Task::Node {
                plan_id,
                object,
                doc_node,
            } => {
                let row_map = row_maps.get(plan_id);
                let entries = object.into_entries();
                let mut keys = Vec::with_capacity(entries.len());
                let mut drop_empty = Vec::with_capacity(entries.len());
                let mut children = Vec::with_capacity(entries.len());
                for (wire_key, value) in entries {
                    let row = row_map.and_then(|map| map.get(wire_key.as_str())).copied();
                    keys.push(wire_key);
                    match row {
                        Some(row_ref) => match row_ref {
                            KvRow::Scalar { .. } => {
                                drop_empty.push(false);
                                children.push(Task::ScalarRow {
                                    row: row_ref,
                                    value,
                                });
                            }
                            KvRow::Model {
                                plan: child_plan,
                                polymorphic_map,
                                collection,
                                attribute,
                                ..
                            } => {
                                drop_empty.push(true);
                                let (doc_node, doc_nodes) = if *collection {
                                    (
                                        None,
                                        emitted_collection_child_doc_nodes(
                                            document, doc_node, attribute, &value,
                                        ),
                                    )
                                } else {
                                    (
                                        emitted_singular_child_doc_node(
                                            document, doc_node, attribute,
                                        ),
                                        Vec::new(),
                                    )
                                };
                                children.push(Task::ModelRow {
                                    plan_id: child_plan.as_str(),
                                    polymorphic: polymorphic_map.as_ref(),
                                    collection: *collection,
                                    value,
                                    doc_node,
                                    doc_nodes,
                                });
                            }
                            _ => {
                                drop_empty.push(false);
                                children.push(Task::Generic(value));
                            }
                        },
                        None => {
                            drop_empty.push(false);
                            children.push(Task::Generic(value));
                        }
                    }
                }
                actions.push(Task::BuildObject { keys, drop_empty });
                for child in children.into_iter().rev() {
                    actions.push(child);
                }
            }
            Task::ScalarRow { row, value } => {
                if row.collection() {
                    if let Neutral::Array(items) = value {
                        let len = items.len();
                        actions.push(Task::BuildArray {
                            len,
                            drop_empty: false,
                        });
                        for item in items.into_iter().rev() {
                            actions.push(Task::ScalarItem { row, value: item });
                        }
                    } else {
                        actions.push(Task::ScalarItem { row, value });
                    }
                } else {
                    actions.push(Task::ScalarItem { row, value });
                }
            }
            Task::ScalarItem { row, value } => {
                results.push(convert_json_scalar(row, value));
            }
            Task::ModelRow {
                plan_id,
                polymorphic,
                collection,
                value,
                doc_node,
                doc_nodes,
            } => {
                if value.is_null() {
                    results.push(Neutral::Null);
                } else if collection {
                    match value {
                        Neutral::Array(items) => {
                            let len = items.len();
                            actions.push(Task::BuildArray {
                                len,
                                drop_empty: true,
                            });
                            for (index, item) in items.into_iter().enumerate().rev() {
                                actions.push(Task::ModelItem {
                                    plan_id,
                                    polymorphic,
                                    value: item,
                                    doc_node: doc_nodes.get(index).copied().flatten(),
                                });
                            }
                        }
                        other => actions.push(Task::Generic(other)),
                    }
                } else {
                    let resolved = resolve_emitted_model_plan(
                        graph,
                        document,
                        plan_id,
                        polymorphic,
                        &value,
                        doc_node,
                    );
                    match value {
                        Neutral::Object(map) => actions.push(Task::Node {
                            plan_id: resolved,
                            object: map,
                            doc_node,
                        }),
                        Neutral::String(text) if text.is_empty() => {
                            results.push(Neutral::String(text));
                        }
                        other => results.push(other),
                    }
                }
            }
            Task::ModelItem {
                plan_id,
                polymorphic,
                value,
                doc_node,
            } => {
                if value.is_null() {
                    results.push(Neutral::Null);
                    continue;
                }
                let resolved = resolve_emitted_model_plan(
                    graph,
                    document,
                    plan_id,
                    polymorphic,
                    &value,
                    doc_node,
                );
                match value {
                    Neutral::Object(map) => actions.push(Task::Node {
                        plan_id: resolved,
                        object: map,
                        doc_node,
                    }),
                    other => actions.push(Task::Generic(other)),
                }
            }
            Task::Generic(value) => results.push(value),
            Task::BuildArray { len, drop_empty } => {
                let start = results
                    .len()
                    .checked_sub(len)
                    .ok_or_else(|| "wire conversion result underflow".to_owned())?;
                let mut items: Vec<Neutral> = results.drain(start..).collect();
                if drop_empty {
                    items.retain(|item| !item.is_null() && !is_empty_object(item));
                }
                results.push(Neutral::Array(items));
            }
            Task::BuildObject { keys, drop_empty } => {
                let len = keys.len();
                let start = results
                    .len()
                    .checked_sub(len)
                    .ok_or_else(|| "wire conversion result underflow".to_owned())?;
                let values: Vec<Neutral> = results.drain(start..).collect();
                let mut map = ObjectMap::new();
                for ((key, value), drop) in keys.into_iter().zip(values).zip(drop_empty) {
                    if drop && is_empty_object(&value) {
                        continue;
                    }
                    map.insert(key, value);
                }
                results.push(Neutral::Object(map));
            }
            Task::RootChildMap {
                row,
                child_plan_id,
                entries,
            } => {
                let keys_only = matches!(
                    row,
                    KvRow::ChildMap {
                        keys_only: true,
                        ..
                    }
                );
                if keys_only && scalar_only_child_plan(graph, child_plan_id) {
                    let child_rows = row_maps.get(child_plan_id);
                    let mut root = ObjectMap::new();
                    for (key, value) in entries {
                        if value.is_null() {
                            continue;
                        }
                        let converted = match value {
                            Neutral::Object(map) => {
                                let mut child = ObjectMap::new();
                                for (field, field_value) in map.into_entries() {
                                    let child_row = child_rows
                                        .and_then(|rows| rows.get(field.as_str()))
                                        .copied();
                                    let converted = match child_row {
                                        Some(row @ KvRow::Scalar { .. }) => {
                                            convert_json_scalar(row, field_value)
                                        }
                                        _ => field_value,
                                    };
                                    child.insert(field, converted);
                                }
                                if child.is_empty() {
                                    continue;
                                }
                                Neutral::Object(child)
                            }
                            other => other,
                        };
                        root.insert(key, converted);
                    }
                    results.push(Neutral::Object(root));
                    continue;
                }
                let keys: Vec<String> = entries.iter().map(|(key, _)| key.clone()).collect();
                actions.push(Task::BuildRootMap { keys, keys_only });
                for (_, value) in entries.into_iter().rev() {
                    if value.is_null() {
                        actions.push(Task::Generic(Neutral::Null));
                    } else if keys_only {
                        match value {
                            Neutral::Object(map) => actions.push(Task::Node {
                                plan_id: child_plan_id,
                                object: map,
                                doc_node: None,
                            }),
                            other => actions.push(Task::Generic(other)),
                        }
                    } else {
                        actions.push(Task::ChildMapEntry {
                            row,
                            child_plan_id,
                            value,
                        });
                    }
                }
            }
            Task::ChildMapEntry {
                row,
                child_plan_id,
                value,
            } => {
                if value.is_null() {
                    results.push(Neutral::Null);
                    continue;
                }
                let child_rows = row_maps.get(child_plan_id);
                let child_targets = child_map_lookup_targets(row, child_rows);
                if child_targets.has_direct {
                    match child_targets.direct {
                        Some(child_row) => actions.push(Task::ChildMapValue {
                            row: child_row,
                            value,
                        }),
                        None => results.push(value),
                    }
                } else if child_targets.paths.is_empty() {
                    results.push(value);
                } else if let Neutral::Object(map) = value {
                    let mut leaves = Vec::new();
                    let mut prefix = Vec::new();
                    collect_json_child_map_leaves(
                        &map,
                        &mut prefix,
                        &child_targets.paths,
                        &mut leaves,
                    );
                    if leaves.is_empty() {
                        results.push(Neutral::Null);
                    } else {
                        let paths: Vec<Vec<String>> =
                            leaves.iter().map(|(path, _, _)| path.clone()).collect();
                        actions.push(Task::BuildChildMapPaths { paths });
                        for (_, child_row, leaf_value) in leaves.into_iter().rev() {
                            actions.push(Task::ChildMapValue {
                                row: child_row,
                                value: leaf_value,
                            });
                        }
                    }
                } else {
                    results.push(value);
                }
            }
            Task::ChildMapValue { row, value } => match row {
                KvRow::Scalar { .. } => actions.push(Task::ScalarRow { row, value }),
                KvRow::Model {
                    plan,
                    polymorphic_map,
                    collection,
                    ..
                } => actions.push(Task::ModelRow {
                    plan_id: plan.as_str(),
                    polymorphic: polymorphic_map.as_ref(),
                    collection: *collection,
                    value,
                    doc_node: None,
                    doc_nodes: Vec::new(),
                }),
                _ => results.push(value),
            },
            Task::BuildChildMapPaths { paths } => {
                let len = paths.len();
                let start = results
                    .len()
                    .checked_sub(len)
                    .ok_or_else(|| "wire conversion result underflow".to_owned())?;
                let values: Vec<Neutral> = results.drain(start..).collect();
                let mut map = ObjectMap::new();
                for (path, value) in paths.into_iter().zip(values) {
                    insert_json_child_map_path(&mut map, &path, value);
                }
                results.push(Neutral::Object(map));
            }
            Task::BuildRootMap { keys, keys_only } => {
                let len = keys.len();
                let start = results
                    .len()
                    .checked_sub(len)
                    .ok_or_else(|| "wire conversion result underflow".to_owned())?;
                let values: Vec<Neutral> = results.drain(start..).collect();
                let mut map = ObjectMap::new();
                for (key, value) in keys.into_iter().zip(values) {
                    if value.is_null() || (keys_only && is_empty_object(&value)) {
                        continue;
                    }
                    map.insert(key, value);
                }
                results.push(Neutral::Object(map));
            }
        }
    }
    results
        .pop()
        .ok_or_else(|| "wire conversion produced no value".to_owned())
}

fn ruby_integer_from_decimal(ruby: &Ruby, text: &str) -> Result<Value, Error> {
    if let Ok(signed) = text.parse::<i64>() {
        return Ok(ruby.integer_from_i64(signed).as_value());
    }
    if let Ok(unsigned) = text.parse::<u64>() {
        return Ok(ruby.integer_from_u64(unsigned).as_value());
    }
    let radix = ruby.integer_from_i64(10);
    let result: Integer = ruby.str_new(text).funcall("to_i", (radix,))?;
    Ok(result.as_value())
}

fn convert_ruby_scalar_item(
    ruby: &Ruby,
    row: &KvRow,
    value: &Neutral,
    format: PlanFormat,
    originals: Option<&OriginalScalars>,
) -> Result<Value, Error> {
    match value {
        Neutral::Null => Ok(ruby.qnil().as_value()),
        Neutral::String(text) => {
            let builtin = row_scalar_builtin(row);
            let reuse = matches!(&builtin, None | Some(BuiltinType::String));
            if reuse {
                if let Some(pool) = originals {
                    if let Some(original) = pool.get(text)? {
                        return Ok(original);
                    }
                }
            }
            if text.is_empty() {
                return Ok(ruby.str_new("").as_value());
            }
            match builtin {
                Some(BuiltinType::Integer)
                | Some(BuiltinType::PositiveInteger)
                | Some(BuiltinType::NonNegativeInteger) => {
                    let canonical = integer_number_text(text).ok_or_else(|| {
                        argument(ruby, format!("plan emitted non-integer {text:?}"))
                    })?;
                    ruby_integer_from_decimal(ruby, &canonical)
                }
                Some(BuiltinType::Float) => {
                    let number: f64 = text
                        .parse()
                        .map_err(|_| argument(ruby, format!("plan emitted non-float {text:?}")))?;
                    Ok(ruby.float_from_f64(number).as_value())
                }
                Some(BuiltinType::Boolean) => match text.as_str() {
                    "true" => {
                        if format == PlanFormat::Toml {
                            Ok(ruby.str_new("true").as_value())
                        } else {
                            Ok(ruby.qtrue().as_value())
                        }
                    }
                    "false" => {
                        if format == PlanFormat::Toml {
                            Ok(ruby.str_new("false").as_value())
                        } else {
                            Ok(ruby.qfalse().as_value())
                        }
                    }
                    _ => Err(argument(ruby, format!("plan emitted non-boolean {text:?}"))),
                },
                Some(BuiltinType::Symbol) => match format {
                    PlanFormat::Json | PlanFormat::Toml => {
                        Ok(ruby.str_new(&format!(":{text}:")).as_value())
                    }
                    _ => Ok(ruby.to_symbol(text).as_value()),
                },
                Some(ref builtin) if is_temporal_builtin(builtin) && format == PlanFormat::Hash => {
                    match temporal_builtin_class(ruby, builtin) {
                        Some(type_class) => type_class.funcall("cast", (text.as_str(),)),
                        None => Ok(ruby.str_new(text).as_value()),
                    }
                }
                _ => Ok(ruby.str_new(text).as_value()),
            }
        }
        Neutral::Bool(flag) => {
            let is_boolean = matches!(row_scalar_builtin(row), Some(BuiltinType::Boolean));
            if format == PlanFormat::Toml && is_boolean {
                let text = if *flag { "true" } else { "false" };
                Ok(ruby.str_new(text).as_value())
            } else if *flag {
                Ok(ruby.qtrue().as_value())
            } else {
                Ok(ruby.qfalse().as_value())
            }
        }
        other => neutral_to_ruby(ruby, other),
    }
}

#[allow(clippy::too_many_arguments)]
fn convert_wire_for_ruby<'a>(
    ruby: &Ruby,
    graph: &'a PlanGraph,
    root_plan_id: &'a str,
    wire: &'a Neutral,
    format: PlanFormat,
    originals: Option<&OriginalScalars>,
    wire_keys: Option<RArray>,
    document: Option<&'a HydratedDocument>,
) -> Result<Value, Error> {
    let mut row_maps: HashMap<&str, HashMap<&str, &'a KvRow>> = HashMap::new();
    for (plan_id, plan) in &graph.plans {
        if let Some(rows) = plan.kv_rows() {
            let mut map = HashMap::with_capacity(rows.len());
            for row in rows {
                if let Some(wire) = row.wire() {
                    map.entry(wire).or_insert(row);
                }
            }
            row_maps.insert(plan_id.as_str(), map);
        }
    }
    enum Task<'a> {
        Node {
            plan_id: &'a str,
            object: &'a ObjectMap,
            doc_node: Option<NodeId>,
        },
        ScalarRow {
            row: &'a KvRow,
            value: &'a Neutral,
        },
        ScalarItem {
            row: &'a KvRow,
            value: &'a Neutral,
        },
        ModelRow {
            plan_id: &'a str,
            polymorphic: Option<&'a PolymorphicMap>,
            collection: bool,
            value: &'a Neutral,
            doc_node: Option<NodeId>,
            doc_nodes: Vec<Option<NodeId>>,
        },
        ModelItem {
            plan_id: &'a str,
            polymorphic: Option<&'a PolymorphicMap>,
            value: &'a Neutral,
            doc_node: Option<NodeId>,
        },
        Generic(&'a Neutral),
        BuildArray {
            len: usize,
            drop_empty: bool,
        },
        BuildObject {
            keys: Vec<String>,
            drop_empty: Vec<bool>,
        },
        RootChildMap {
            row: &'a KvRow,
            child_plan_id: &'a str,
            object: &'a ObjectMap,
        },
        ChildMapEntry {
            row: &'a KvRow,
            child_plan_id: &'a str,
            value: &'a Neutral,
        },
        ChildMapValue {
            row: &'a KvRow,
            value: &'a Neutral,
        },
        BuildChildMapPaths {
            paths: Vec<Vec<String>>,
        },
        BuildRootMap {
            keys: Vec<String>,
            keys_only: bool,
        },
    }
    let Neutral::Object(root_object) = wire else {
        return neutral_to_ruby(ruby, wire);
    };
    let (results, result_base) = match originals {
        Some(pool) => (pool.anchors, pool.anchors.len()),
        None => (ruby.ary_new(), 0),
    };
    let mut pool_index: HashMap<String, usize> = HashMap::new();
    let pool_anchors = match wire_keys {
        Some(keys) => {
            for index in 0..keys.len() {
                let entry: Value = keys.entry(index as isize)?;
                if let Some(text) = RString::from_value(entry) {
                    if let Ok(text) = text.to_string() {
                        pool_index.entry(text).or_insert(index);
                    }
                }
            }
            Some(keys)
        }
        None => None,
    };
    let key_anchors = if pool_anchors.is_some() {
        None
    } else {
        Some(ruby.ary_new())
    };
    let mut key_ids: HashMap<String, usize> = HashMap::new();
    let mut actions: Vec<Task<'a>> = match root_child_map_row(graph, root_plan_id) {
        Some((row, child_plan_id)) => vec![Task::RootChildMap {
            row,
            child_plan_id,
            object: root_object,
        }],
        None => vec![Task::Node {
            plan_id: root_plan_id,
            object: root_object,
            doc_node: document.map(|doc| doc.root),
        }],
    };
    while let Some(task) = actions.pop() {
        match task {
            Task::Node {
                plan_id,
                object,
                doc_node,
            } => {
                let row_map = row_maps.get(plan_id);
                let entries = object.entries();
                let mut keys = Vec::with_capacity(entries.len());
                let mut drop_empty = Vec::with_capacity(entries.len());
                let mut children = Vec::with_capacity(entries.len());
                for (wire_key, value) in entries {
                    let row = row_map.and_then(|map| map.get(wire_key.as_str())).copied();
                    keys.push(wire_key.clone());
                    match row {
                        Some(row_ref) => match row_ref {
                            KvRow::Scalar { .. } => {
                                drop_empty.push(false);
                                children.push(Task::ScalarRow {
                                    row: row_ref,
                                    value,
                                });
                            }
                            KvRow::Model {
                                plan: child_plan,
                                polymorphic_map,
                                collection,
                                attribute,
                                ..
                            } => {
                                drop_empty.push(true);
                                let (doc_node, doc_nodes) = if *collection {
                                    (
                                        None,
                                        emitted_collection_child_doc_nodes(
                                            document, doc_node, attribute, value,
                                        ),
                                    )
                                } else {
                                    (
                                        emitted_singular_child_doc_node(
                                            document, doc_node, attribute,
                                        ),
                                        Vec::new(),
                                    )
                                };
                                children.push(Task::ModelRow {
                                    plan_id: child_plan.as_str(),
                                    polymorphic: polymorphic_map.as_ref(),
                                    collection: *collection,
                                    value,
                                    doc_node,
                                    doc_nodes,
                                });
                            }
                            _ => {
                                drop_empty.push(false);
                                children.push(Task::Generic(value));
                            }
                        },
                        None => {
                            drop_empty.push(false);
                            children.push(Task::Generic(value));
                        }
                    }
                }
                actions.push(Task::BuildObject { keys, drop_empty });
                for child in children.into_iter().rev() {
                    actions.push(child);
                }
            }
            Task::ScalarRow { row, value } => {
                if row.collection() {
                    if let Neutral::Array(items) = value {
                        let len = items.len();
                        actions.push(Task::BuildArray {
                            len,
                            drop_empty: false,
                        });
                        for item in items.iter().rev() {
                            actions.push(Task::ScalarItem { row, value: item });
                        }
                    } else {
                        actions.push(Task::ScalarItem { row, value });
                    }
                } else {
                    actions.push(Task::ScalarItem { row, value });
                }
            }
            Task::ScalarItem { row, value } => {
                let converted = convert_ruby_scalar_item(ruby, row, value, format, originals)?;
                results.push(converted)?;
            }
            Task::ModelRow {
                plan_id,
                polymorphic,
                collection,
                value,
                doc_node,
                doc_nodes,
            } => {
                if value.is_null() {
                    results.push(ruby.qnil().as_value())?;
                } else if collection {
                    match value {
                        Neutral::Array(items) => {
                            let len = items.len();
                            actions.push(Task::BuildArray {
                                len,
                                drop_empty: true,
                            });
                            for (index, item) in items.iter().enumerate().rev() {
                                actions.push(Task::ModelItem {
                                    plan_id,
                                    polymorphic,
                                    value: item,
                                    doc_node: doc_nodes.get(index).copied().flatten(),
                                });
                            }
                        }
                        other => actions.push(Task::Generic(other)),
                    }
                } else {
                    let resolved = resolve_emitted_model_plan(
                        graph,
                        document,
                        plan_id,
                        polymorphic,
                        value,
                        doc_node,
                    );
                    match value {
                        Neutral::Object(map) => actions.push(Task::Node {
                            plan_id: resolved,
                            object: map,
                            doc_node,
                        }),
                        Neutral::String(text) if text.is_empty() => {
                            results.push(ruby.str_new("").as_value())?;
                        }
                        other => actions.push(Task::Generic(other)),
                    }
                }
            }
            Task::ModelItem {
                plan_id,
                polymorphic,
                value,
                doc_node,
            } => {
                if value.is_null() {
                    results.push(ruby.qnil().as_value())?;
                    continue;
                }
                let resolved = resolve_emitted_model_plan(
                    graph,
                    document,
                    plan_id,
                    polymorphic,
                    value,
                    doc_node,
                );
                match value {
                    Neutral::Object(map) => actions.push(Task::Node {
                        plan_id: resolved,
                        object: map,
                        doc_node,
                    }),
                    other => actions.push(Task::Generic(other)),
                }
            }
            Task::Generic(value) => {
                let converted = neutral_to_ruby(ruby, value)?;
                results.push(converted)?;
            }
            Task::BuildArray { len, drop_empty } => {
                let start = results
                    .len()
                    .checked_sub(len)
                    .filter(|&start| start >= result_base)
                    .ok_or_else(|| argument(ruby, "wire conversion result underflow"))?;
                let array = ruby.ary_new_capa(len);
                for index in start..results.len() {
                    let item: Value = results.entry(index as isize)?;
                    if drop_empty {
                        if item.is_nil() {
                            continue;
                        }
                        if let Some(hash) = RHash::from_value(item) {
                            if hash.is_empty() {
                                continue;
                            }
                        }
                    }
                    array.push(item)?;
                }
                results.resize(start)?;
                results.push(array.as_value())?;
            }
            Task::BuildObject { keys, drop_empty } => {
                let len = keys.len();
                let start = results
                    .len()
                    .checked_sub(len)
                    .filter(|&start| start >= result_base)
                    .ok_or_else(|| argument(ruby, "wire conversion result underflow"))?;
                let hash = ruby.hash_new();
                for (offset, (key, drop)) in keys.into_iter().zip(drop_empty).enumerate() {
                    let value: Value = results.entry((start + offset) as isize)?;
                    if drop {
                        if let Some(child_hash) = RHash::from_value(value) {
                            if child_hash.is_empty() {
                                continue;
                            }
                        }
                    }
                    let key_value: Value = if let Some(&index) = pool_index.get(&key) {
                        pool_anchors.unwrap().entry(index as isize)?
                    } else if let Some(&index) = key_ids.get(&key) {
                        key_anchors.unwrap().entry(index as isize)?
                    } else {
                        let string = ruby.str_new(&key);
                        string.freeze();
                        let value = string.as_value();
                        if let Some(anchors) = key_anchors {
                            let index = anchors.len();
                            anchors.push(value)?;
                            key_ids.insert(key.clone(), index);
                        }
                        value
                    };
                    hash.aset(key_value, value)?;
                }
                results.resize(start)?;
                results.push(hash.as_value())?;
            }
            Task::RootChildMap {
                row,
                child_plan_id,
                object,
            } => {
                let keys_only = matches!(
                    row,
                    KvRow::ChildMap {
                        keys_only: true,
                        ..
                    }
                );
                let entries = object.entries();
                if keys_only && scalar_only_child_plan(graph, child_plan_id) {
                    let child_rows = row_maps.get(child_plan_id);
                    let root = ruby.hash_new();
                    for (key, value) in entries {
                        if value.is_null() {
                            continue;
                        }
                        let converted = match value {
                            Neutral::Object(map) => {
                                let child = ruby.hash_new();
                                for (field, field_value) in map.entries() {
                                    let child_row = child_rows
                                        .and_then(|rows| rows.get(field.as_str()))
                                        .copied();
                                    let converted = match child_row {
                                        Some(row @ KvRow::Scalar { .. }) => {
                                            convert_ruby_scalar_item(
                                                ruby,
                                                row,
                                                field_value,
                                                format,
                                                originals,
                                            )?
                                        }
                                        _ => neutral_to_ruby(ruby, field_value)?,
                                    };
                                    let field_key: Value =
                                        if let Some(&index) = pool_index.get(field.as_str()) {
                                            pool_anchors.unwrap().entry(index as isize)?
                                        } else if let Some(&index) = key_ids.get(field.as_str()) {
                                            key_anchors.unwrap().entry(index as isize)?
                                        } else {
                                            let string = ruby.str_new(field.as_str());
                                            string.freeze();
                                            let value = string.as_value();
                                            if let Some(anchors) = key_anchors {
                                                let index = anchors.len();
                                                anchors.push(value)?;
                                                key_ids.insert(field.clone(), index);
                                            }
                                            value
                                        };
                                    child.aset(field_key, converted)?;
                                }
                                if child.is_empty() {
                                    continue;
                                }
                                child.as_value()
                            }
                            other => neutral_to_ruby(ruby, other)?,
                        };
                        if converted.is_nil() {
                            continue;
                        }
                        let key_string = ruby.str_new(key.as_str());
                        key_string.freeze();
                        root.aset(key_string.as_value(), converted)?;
                    }
                    results.push(root.as_value())?;
                    continue;
                }
                let keys: Vec<String> = entries.iter().map(|(key, _)| key.clone()).collect();
                actions.push(Task::BuildRootMap { keys, keys_only });
                for (_, value) in entries.iter().rev() {
                    if value.is_null() {
                        actions.push(Task::Generic(value));
                    } else if keys_only {
                        match value {
                            Neutral::Object(map) => actions.push(Task::Node {
                                plan_id: child_plan_id,
                                object: map,
                                doc_node: None,
                            }),
                            _ => actions.push(Task::Generic(value)),
                        }
                    } else {
                        actions.push(Task::ChildMapEntry {
                            row,
                            child_plan_id,
                            value,
                        });
                    }
                }
            }
            Task::ChildMapEntry {
                row,
                child_plan_id,
                value,
            } => {
                if value.is_null() {
                    results.push(ruby.qnil().as_value())?;
                    continue;
                }
                let child_rows = row_maps.get(child_plan_id);
                let child_targets = child_map_lookup_targets(row, child_rows);
                if child_targets.has_direct {
                    match child_targets.direct {
                        Some(child_row) => actions.push(Task::ChildMapValue {
                            row: child_row,
                            value,
                        }),
                        None => {
                            let converted = neutral_to_ruby(ruby, value)?;
                            results.push(converted)?;
                        }
                    }
                } else if child_targets.paths.is_empty() {
                    let converted = neutral_to_ruby(ruby, value)?;
                    results.push(converted)?;
                } else if let Neutral::Object(map) = value {
                    let mut leaves = Vec::new();
                    let mut prefix = Vec::new();
                    collect_ruby_child_map_leaves(
                        map,
                        &mut prefix,
                        &child_targets.paths,
                        &mut leaves,
                    );
                    if leaves.is_empty() {
                        results.push(ruby.qnil().as_value())?;
                    } else {
                        let paths: Vec<Vec<String>> =
                            leaves.iter().map(|(path, _, _)| path.clone()).collect();
                        actions.push(Task::BuildChildMapPaths { paths });
                        for (_, child_row, leaf_value) in leaves.into_iter().rev() {
                            actions.push(Task::ChildMapValue {
                                row: child_row,
                                value: leaf_value,
                            });
                        }
                    }
                } else {
                    let converted = neutral_to_ruby(ruby, value)?;
                    results.push(converted)?;
                }
            }
            Task::ChildMapValue { row, value } => match row {
                KvRow::Scalar { .. } => actions.push(Task::ScalarRow { row, value }),
                KvRow::Model {
                    plan,
                    polymorphic_map,
                    collection,
                    ..
                } => actions.push(Task::ModelRow {
                    plan_id: plan.as_str(),
                    polymorphic: polymorphic_map.as_ref(),
                    collection: *collection,
                    value,
                    doc_node: None,
                    doc_nodes: Vec::new(),
                }),
                _ => {
                    let converted = neutral_to_ruby(ruby, value)?;
                    results.push(converted)?;
                }
            },
            Task::BuildChildMapPaths { paths } => {
                let len = paths.len();
                let start = results
                    .len()
                    .checked_sub(len)
                    .filter(|&start| start >= result_base)
                    .ok_or_else(|| argument(ruby, "wire conversion result underflow"))?;
                let hash = ruby.hash_new();
                for (offset, path) in paths.into_iter().enumerate() {
                    let value: Value = results.entry((start + offset) as isize)?;
                    insert_ruby_child_map_path(ruby, hash, &path, value)?;
                }
                results.resize(start)?;
                results.push(hash.as_value())?;
            }
            Task::BuildRootMap { keys, keys_only } => {
                let len = keys.len();
                let start = results
                    .len()
                    .checked_sub(len)
                    .filter(|&start| start >= result_base)
                    .ok_or_else(|| argument(ruby, "wire conversion result underflow"))?;
                let hash = ruby.hash_new();
                for (offset, key) in keys.into_iter().enumerate() {
                    let value: Value = results.entry((start + offset) as isize)?;
                    if value.is_nil() {
                        continue;
                    }
                    if keys_only {
                        if let Some(child_hash) = RHash::from_value(value) {
                            if child_hash.is_empty() {
                                continue;
                            }
                        }
                    }
                    let key_string = ruby.str_new(&key);
                    key_string.freeze();
                    hash.aset(key_string.as_value(), value)?;
                }
                results.resize(start)?;
                results.push(hash.as_value())?;
            }
        }
    }
    results.entry(result_base as isize)
}

pub(crate) fn emit_model_json_text(
    ruby: &Ruby,
    entry: &PlanEntry,
    instance: Value,
    format: PlanFormat,
    explicit: &[(String, Neutral)],
) -> Result<String, Error> {
    let EmittedWire { wire, document, .. } =
        emit_model_wire_with_originals(ruby, entry, instance, format, explicit, false, None)?;
    let typed = convert_wire_for_json(&entry.graph, &entry.root_plan_id, wire, Some(&document))
        .map_err(|message| argument(ruby, message))?;
    Ok(typed.to_json_string())
}

pub(crate) fn emit_model_wire_ruby(
    ruby: &Ruby,
    entry: &PlanEntry,
    instance: Value,
    format: PlanFormat,
    explicit: &[(String, Neutral)],
    wire_keys: Option<RArray>,
    scratch: Option<RArray>,
) -> Result<Value, Error> {
    let reusable = scratch.filter(|array| array.is_empty());
    let _scratch_guard = reusable.map(|array| ScratchArray { array });
    let anchors = reusable.unwrap_or_else(|| ruby.ary_new());
    let EmittedWire {
        wire,
        originals,
        document,
    } = emit_model_wire_with_originals(
        ruby,
        entry,
        instance,
        format,
        explicit,
        true,
        Some(anchors),
    )?;
    convert_wire_for_ruby(
        ruby,
        &entry.graph,
        &entry.root_plan_id,
        &wire,
        format,
        originals.as_ref(),
        wire_keys,
        Some(&document),
    )
}
