//! Plan registration, handle caching, and KV hydration/emission entries.
//!
//! Plans are registered under the tuple key
//! `(model_id, format, register, context_generation)`. The cache lives in a
//! module instance variable (`Lutaml::Native`'s `@plan_cache` Ruby Hash), so
//! the Ruby GC owns every cached `PlanHandle`; `PlanHandle` itself holds only
//! an `Arc<PlanEntry>` (an immutable Rust plan graph) and therefore holds no
//! Ruby `VALUE` that would need a TypedData mark hook. `clear_plans` clears
//! the cache, mirroring `GlobalContext.clear_caches` retiring stale plans.

use std::collections::{hash_map::DefaultHasher, BTreeMap, BTreeSet, HashMap, HashSet};
use std::hash::{Hash, Hasher};
use std::sync::Arc;

use lutaml_rs::executor::{
    ExecutionError, Executor, FieldValue, HydratedDocument, HydratedValue, ScalarValue,
};
use lutaml_rs::plan::{ChildMapPath, KvRow, PlanFormat, PlanGraph, PolymorphicMap};
use lutaml_rs::value::{ObjectMap, Value as Neutral};
use magnus::{
    method, prelude::*, typed_data::Obj, Error, Integer, Module, RArray, RHash, RModule, Ruby,
    Symbol, Value,
};

use crate::convert::{neutral_to_ruby, ruby_key_to_string, ruby_string, ruby_to_neutral};
use crate::errors::{argument, native_error, unsupported_plan_shape};

/// The cache key for a registered plan handle.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub(crate) struct PlanKey {
    pub(crate) model_id: String,
    pub(crate) format: PlanFormat,
    pub(crate) register: Option<String>,
    pub(crate) context_generation: i64,
}

/// The immutable payload held by a `PlanHandle`.
pub(crate) struct PlanEntry {
    pub(crate) key: PlanKey,
    pub(crate) graph: PlanGraph,
    pub(crate) root_plan_id: String,
    /// Wire keys claimed by each plan's rows, precomputed once so implicit
    /// complement attachment does not rebuild the sets on every hydration.
    pub(crate) claimed_keys: HashMap<String, HashSet<String>>,
    /// Plans that own an unmapped row and therefore absorb their own extras.
    pub(crate) unmapped_plans: HashSet<String>,
    /// Child-model rows per plan: `(attribute, wire, collection)`.
    pub(crate) model_rows: HashMap<String, Vec<(String, String, bool)>>,
}

/// A Ruby-wrapped plan handle.
///
/// The payload is pure Rust; no Ruby `VALUE` is stored, so no mark/compact
/// hook is required. The handle is cached in the Ruby-owned `@plan_cache`
/// Hash, which keeps it alive and updates its location across compaction.
#[magnus::wrap(class = "Lutaml::Native::PlanHandle", free_immediately)]
pub(crate) struct PlanHandle {
    pub(crate) entry: Arc<PlanEntry>,
}

impl PlanHandle {
    pub(crate) fn plan_id(&self) -> String {
        self.entry.root_plan_id.clone()
    }

    pub(crate) fn model_id(&self) -> String {
        self.entry.key.model_id.clone()
    }

    pub(crate) fn format(ruby: &Ruby, handle: &Self) -> Symbol {
        ruby.to_symbol(handle.entry.key.format.as_str())
    }

    pub(crate) fn register(&self) -> Option<String> {
        self.entry.key.register.clone()
    }

    pub(crate) fn context_generation(&self) -> i64 {
        self.entry.key.context_generation
    }

    pub(crate) fn plan_version(&self) -> u32 {
        self.entry.graph.plan_version
    }

    pub(crate) fn plan_count(&self) -> usize {
        self.entry.graph.plans.len()
    }

    pub(crate) fn key(ruby: &Ruby, handle: &Self) -> Result<RArray, Error> {
        cache_key(ruby, &handle.entry.key)
    }

    pub(crate) fn eq(&self, other: Value) -> bool {
        match Obj::<PlanHandle>::try_convert(other) {
            Ok(other) => Arc::ptr_eq(&self.entry, &other.entry),
            Err(_) => false,
        }
    }

    pub(crate) fn hash_value(ruby: &Ruby, handle: &Self) -> Integer {
        let mut hasher = DefaultHasher::new();
        handle.entry.key.hash(&mut hasher);
        ruby.integer_from_u64(hasher.finish())
    }

    pub(crate) fn to_s(&self) -> String {
        format!(
            "#<Lutaml::Native::PlanHandle model={} format={} register={} generation={} plan={}>",
            self.entry.key.model_id,
            self.entry.key.format.as_str(),
            self.entry
                .key
                .register
                .as_deref()
                .map(|value| format!("{value:?}"))
                .unwrap_or_else(|| "nil".to_owned()),
            self.entry.key.context_generation,
            self.entry.root_plan_id
        )
    }
}

fn plan_cache(ruby: &Ruby) -> Result<RHash, Error> {
    let native = crate::errors::native_module(ruby)?;
    native.ivar_get::<_, RHash>("@plan_cache")
}

fn cache_key(ruby: &Ruby, key: &PlanKey) -> Result<RArray, Error> {
    let array = ruby.ary_new_capa(4);
    array.push(ruby.str_new(&key.model_id))?;
    array.push(ruby.to_symbol(key.format.as_str()))?;
    match &key.register {
        Some(register) => array.push(ruby.str_new(register))?,
        None => array.push(ruby.qnil())?,
    }
    array.push(ruby.integer_from_i64(key.context_generation))?;
    Ok(array)
}

fn parse_format(ruby: &Ruby, value: Value) -> Result<PlanFormat, Error> {
    let text = ruby_string(ruby, value, "format")?;
    match text.to_ascii_lowercase().as_str() {
        "json" => Ok(PlanFormat::Json),
        "yaml" | "yml" => Ok(PlanFormat::Yaml),
        "xml" => Ok(PlanFormat::Xml),
        "toml" => Ok(PlanFormat::Toml),
        "hash" => Ok(PlanFormat::Hash),
        "jsonl" => Ok(PlanFormat::Jsonl),
        "yamls" => Ok(PlanFormat::Yamls),
        other => Err(argument(
            ruby,
            format!(
                "unknown plan format {other:?}; expected json, yaml, jsonl, yamls, xml, toml, or hash"
            ),
        )),
    }
}

fn key_from_args(
    ruby: &Ruby,
    model_id: Value,
    format: Value,
    register: Value,
    context_generation: Value,
) -> Result<PlanKey, Error> {
    let model_id = ruby_string(ruby, model_id, "model_id")?;
    let format = parse_format(ruby, format)?;
    let register = if register.is_nil() {
        None
    } else {
        Some(ruby_string(ruby, register, "register")?)
    };
    let Some(integer) = Integer::from_value(context_generation) else {
        return Err(argument(ruby, "context_generation must be an Integer"));
    };
    let context_generation = integer
        .to_i64()
        .map_err(|_| argument(ruby, "context_generation is out of range"))?;
    Ok(PlanKey {
        model_id,
        format,
        register,
        context_generation,
    })
}

fn parse_plan(ruby: &Ruby, plan: Value) -> Result<PlanGraph, Error> {
    if let Some(text) = magnus::RString::from_value(plan) {
        let text = text
            .to_string()
            .map_err(|_| argument(ruby, "plan JSON is not valid UTF-8"))?;
        return crate::run_pure(|| PlanGraph::from_json(&text))
            .map_err(|error| argument(ruby, format!("invalid plan: {error}")));
    }
    let neutral = ruby_to_neutral(ruby, plan)?;
    if !matches!(neutral, Neutral::Object(_)) {
        return Err(argument(
            ruby,
            "plan must be a JSON String or a Hash-like plan graph",
        ));
    }
    crate::run_pure(|| PlanGraph::from_value(neutral.to_serde_json()))
        .map_err(|error| argument(ruby, format!("invalid plan: {error}")))
}

/// Select the root plan id of a graph for a registration key.
///
/// A candidate must match the envelope's `model`, `format`, and `register`.
/// Multiple candidates prefer an id equal to the model id or
/// `model@register`; an ambiguous or missing candidate is an error.
pub(crate) fn select_root_plan(graph: &PlanGraph, key: &PlanKey) -> Result<String, String> {
    let candidates: Vec<&String> = graph
        .plans
        .iter()
        .filter(|(_, plan)| {
            plan.model == key.model_id && plan.format == key.format && plan.register == key.register
        })
        .map(|(id, _)| id)
        .collect();
    match candidates.as_slice() {
        [] => Err(format!(
            "plan graph has no plan for model {:?}, format {}, register {}",
            key.model_id,
            key.format.as_str(),
            key.register
                .as_deref()
                .map(|value| format!("{value:?}"))
                .unwrap_or_else(|| "nil".to_owned())
        )),
        [one] => Ok((*one).clone()),
        many => {
            if let Some(id) = many.iter().find(|id| ***id == key.model_id) {
                return Ok((*id).clone());
            }
            if let Some(register) = &key.register {
                let compound = format!("{}@{}", key.model_id, register);
                if let Some(id) = many.iter().find(|id| ***id == compound) {
                    return Ok((*id).clone());
                }
            }
            Err(format!(
                "plan graph has {} plans matching model {:?}, format {}, register {:?}; cannot choose the root plan",
                many.len(),
                key.model_id,
                key.format.as_str(),
                key.register
            ))
        }
    }
}

pub(crate) fn register_plan(
    ruby: &Ruby,
    model_id: Value,
    format: Value,
    register: Value,
    context_generation: Value,
    plan: Value,
) -> Result<Obj<PlanHandle>, Error> {
    let key = key_from_args(ruby, model_id, format, register, context_generation)?;
    let graph = parse_plan(ruby, plan)?;
    let root_plan_id = select_root_plan(&graph, &key).map_err(|message| argument(ruby, message))?;
    let mut claimed_keys = HashMap::new();
    let mut unmapped_plans = HashSet::new();
    let mut model_rows = HashMap::new();
    for (plan_id, plan) in &graph.plans {
        if let Some(rows) = plan.kv_rows() {
            let claimed: HashSet<String> = rows
                .iter()
                .filter_map(|row| row.wire().map(str::to_owned))
                .collect();
            claimed_keys.insert(plan_id.clone(), claimed);
            let children: Vec<(String, String, bool)> = rows
                .iter()
                .filter_map(|row| match row {
                    KvRow::Model {
                        attribute,
                        wire,
                        collection,
                        ..
                    } => Some((attribute.clone(), wire.clone(), *collection)),
                    _ => None,
                })
                .collect();
            model_rows.insert(plan_id.clone(), children);
        }
        if plan.unmapped_row().is_some() {
            unmapped_plans.insert(plan_id.clone());
        }
    }
    let entry = Arc::new(PlanEntry {
        key: key.clone(),
        graph,
        root_plan_id,
        claimed_keys,
        unmapped_plans,
        model_rows,
    });
    let handle = ruby.obj_wrap(PlanHandle { entry });
    let cache = plan_cache(ruby)?;
    let cache_key = cache_key(ruby, &key)?;
    cache.aset(cache_key, handle)?;
    Ok(handle)
}

pub(crate) fn resolve_plan(
    ruby: &Ruby,
    model_id: Value,
    format: Value,
    register: Value,
    context_generation: Value,
) -> Result<Value, Error> {
    let key = key_from_args(ruby, model_id, format, register, context_generation)?;
    let cache = plan_cache(ruby)?;
    let cache_key = cache_key(ruby, &key)?;
    Ok(cache
        .get(cache_key)
        .unwrap_or_else(|| ruby.qnil().as_value()))
}

pub(crate) fn clear_plans(ruby: &Ruby) -> Result<usize, Error> {
    let cache = plan_cache(ruby)?;
    let count = cache.len();
    cache.clear()?;
    Ok(count)
}

pub(crate) fn plan_cache_size(ruby: &Ruby) -> Result<usize, Error> {
    Ok(plan_cache(ruby)?.len())
}

pub(crate) fn execution_error(ruby: &Ruby, error: &ExecutionError) -> Error {
    match error {
        ExecutionError::CyclicModel { .. } => {
            native_error(ruby, "CyclicModelError", error.to_string())
        }
        ExecutionError::Refusal(_)
        | ExecutionError::HostRefusal(_)
        | ExecutionError::UnsupportedFormat { .. }
        | ExecutionError::LaneUnavailable { .. }
        | ExecutionError::Fallback { .. }
        | ExecutionError::UnknownDiscriminator { .. }
        | ExecutionError::UnsupportedRow { .. }
        | ExecutionError::CustomType { .. } => unsupported_plan_shape(ruby, error.to_string()),
        ExecutionError::Plan(_)
        | ExecutionError::UnknownPlan { .. }
        | ExecutionError::InvalidInput { .. }
        | ExecutionError::NonObjectDocument { .. }
        | ExecutionError::Cast { .. } => argument(ruby, error.to_string()),
    }
}

// ---- Attribute-keyed input -> wire document projection ----------------------
//
// `emit_kv` accepts the same attribute-keyed shape `hydrate_kv` returns (a
// Ruby Hash or an object exposing `to_hash`). The projection below inverts
// the plan mapping (attribute -> wire, nested model plans, child-map paths,
// unmapped merge) so the wire document can go through the crate's own
// `Executor::hydrate` + `Executor::emit` pair. That keeps emission casts,
// absent actions, render_nil policies, child-map transformation and cycle
// checks exactly those of the executor.

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum ProjectionError {
    InvalidInput(String),
    UnsupportedShape(String),
}

/// Project an attribute-keyed neutral object into a wire document.
pub(crate) fn project_attributes_to_wire(
    graph: &PlanGraph,
    root_plan_id: &str,
    input: &Neutral,
) -> Result<Neutral, ProjectionError> {
    let object = object_map_from_ref(input)?;
    run_projection(
        graph,
        ProjectAction::Object {
            plan_id: root_plan_id.to_owned(),
            object,
        },
    )
}

struct ChildMapRowRef<'a> {
    child_mappings: &'a BTreeMap<String, ChildMapPath>,
    wire_names: &'a BTreeMap<String, String>,
    paths: &'a BTreeMap<String, ChildMapPath>,
    keys_only: bool,
    attr_type: &'a str,
    plan: Option<&'a str>,
    collection: bool,
}

enum ObjectStep<'a> {
    Wire(&'a str),
    /// A root mapping row's keyed entries ARE the document root; they
    /// merge into the enclosing object instead of under a wire key.
    RootMap,
    Unmapped {
        claimed: &'a BTreeSet<String>,
    },
}

enum ProjectAction<'a> {
    CloneValue(&'a Neutral),
    Object {
        plan_id: String,
        object: &'a ObjectMap,
    },
    ModelValue {
        declared: &'a str,
        polymorphic: Option<&'a PolymorphicMap>,
        collection: bool,
        value: &'a Neutral,
    },
    ModelChild {
        declared: &'a str,
        polymorphic: Option<&'a PolymorphicMap>,
        value: &'a Neutral,
    },
    ChildMap {
        row: ChildMapRowRef<'a>,
        value: &'a Neutral,
        owner: String,
    },
    BuildChildMap {
        row: ChildMapRowRef<'a>,
        flags: Vec<bool>,
    },
    FinishModel {
        discriminator: Option<(String, Neutral)>,
    },
    BuildArray(usize),
    BuildObject(Vec<ObjectStep<'a>>),
}

/// Iteratively project an attribute-keyed document into the wire shape.
/// Explicit heap work/result stacks keep deep recursive models from
/// consuming the call stack.
fn run_projection<'a>(
    graph: &'a PlanGraph,
    root: ProjectAction<'a>,
) -> Result<Neutral, ProjectionError> {
    let mut actions = vec![root];
    let mut results: Vec<Neutral> = Vec::new();
    while let Some(action) = actions.pop() {
        match action {
            ProjectAction::CloneValue(value) => results.push(value.clone()),
            ProjectAction::FinishModel { discriminator } => {
                if let Some((key, value)) = discriminator {
                    if let Some(Neutral::Object(map)) = results.last_mut() {
                        if !map.contains_key(&key) {
                            map.insert(key, value);
                        }
                    }
                }
            }
            ProjectAction::BuildArray(len) => {
                let start = results.len() - len;
                let items = results.split_off(start);
                results.push(Neutral::Array(items));
            }
            ProjectAction::BuildObject(steps) => {
                let start = results.len() - steps.len();
                let values = results.split_off(start);
                let mut wire = ObjectMap::new();
                for (step, value) in steps.into_iter().zip(values) {
                    match step {
                        ObjectStep::Wire(name) => {
                            wire.insert(name, value);
                        }
                        ObjectStep::RootMap => {
                            if let Neutral::Object(entries) = value {
                                for (key, item) in entries.entries() {
                                    wire.insert(key.clone(), item.clone());
                                }
                            }
                        }
                        ObjectStep::Unmapped { claimed } => {
                            if let Neutral::Object(extra) = value {
                                for (key, item) in extra.entries() {
                                    if !claimed.contains(key) && !wire.contains_key(key) {
                                        wire.insert(key.clone(), item.clone());
                                    }
                                }
                            }
                        }
                    }
                }
                results.push(Neutral::Object(wire));
            }
            ProjectAction::Object { plan_id, object } => {
                let plan = graph.plan(&plan_id).ok_or_else(|| {
                    ProjectionError::UnsupportedShape(format!("unknown plan {plan_id:?}"))
                })?;
                let rows = plan.kv_rows().ok_or_else(|| {
                    ProjectionError::UnsupportedShape(format!(
                        "plan {plan_id:?} has no key-value rows"
                    ))
                })?;
                let mut steps: Vec<ObjectStep<'a>> = Vec::new();
                let mut children: Vec<ProjectAction<'a>> = Vec::new();
                for row in rows {
                    match row {
                        KvRow::Unmapped { .. } => {}
                        KvRow::Scalar {
                            wire, attribute, ..
                        } => {
                            if let Some(value) = object.get(attribute) {
                                steps.push(ObjectStep::Wire(wire));
                                children.push(ProjectAction::CloneValue(value));
                            }
                        }
                        KvRow::Model {
                            wire,
                            attribute,
                            plan: child_plan,
                            polymorphic_map,
                            collection,
                            ..
                        } => {
                            if let Some(value) = object.get(attribute) {
                                steps.push(ObjectStep::Wire(wire));
                                children.push(ProjectAction::ModelValue {
                                    declared: child_plan,
                                    polymorphic: polymorphic_map.as_ref(),
                                    collection: *collection,
                                    value,
                                });
                            }
                        }
                        KvRow::ChildMap {
                            wire,
                            attribute,
                            child_mappings,
                            wire_names,
                            paths,
                            keys_only,
                            attr_type,
                            plan: row_plan,
                            collection,
                            root,
                            ..
                        } => {
                            if let Some(value) = object.get(attribute) {
                                if *root {
                                    steps.push(ObjectStep::RootMap);
                                } else {
                                    steps.push(ObjectStep::Wire(wire));
                                }
                                children.push(ProjectAction::ChildMap {
                                    row: ChildMapRowRef {
                                        child_mappings,
                                        wire_names,
                                        paths,
                                        keys_only: *keys_only,
                                        attr_type,
                                        plan: row_plan.as_deref(),
                                        collection: *collection,
                                    },
                                    value,
                                    owner: plan_id.clone(),
                                });
                            }
                        }
                    }
                }
                if let Some(unmapped) = &plan.unmapped {
                    if let Some(extra @ Neutral::Object(_)) = object.get(&unmapped.target) {
                        steps.push(ObjectStep::Unmapped {
                            claimed: &unmapped.claimed,
                        });
                        children.push(ProjectAction::CloneValue(extra));
                    }
                }
                actions.push(ProjectAction::BuildObject(steps));
                for child in children.into_iter().rev() {
                    actions.push(child);
                }
            }
            ProjectAction::ModelValue {
                declared,
                polymorphic,
                collection,
                value,
            } => {
                if value.is_null() {
                    results.push(Neutral::Null);
                } else if collection {
                    if let Neutral::Array(items) = value {
                        actions.push(ProjectAction::BuildArray(items.len()));
                        for item in items.iter().rev() {
                            actions.push(ProjectAction::ModelChild {
                                declared,
                                polymorphic,
                                value: item,
                            });
                        }
                    } else {
                        actions.push(ProjectAction::ModelChild {
                            declared,
                            polymorphic,
                            value,
                        });
                    }
                } else {
                    actions.push(ProjectAction::ModelChild {
                        declared,
                        polymorphic,
                        value,
                    });
                }
            }
            ProjectAction::ModelChild {
                declared,
                polymorphic,
                value,
            } => {
                if value.is_null() {
                    results.push(Neutral::Null);
                    continue;
                }
                let Some(object) = value.as_object() else {
                    results.push(value.clone());
                    continue;
                };
                let child_plan =
                    resolve_model_plan_for_input(graph, declared, polymorphic, object)?;
                let discriminator = polymorphic.and_then(|poly| {
                    discriminator_value(graph, declared, poly, object)
                        .map(|value| (poly.discriminator.clone(), value))
                });
                actions.push(ProjectAction::FinishModel { discriminator });
                actions.push(ProjectAction::Object {
                    plan_id: child_plan,
                    object,
                });
            }
            ProjectAction::ChildMap { row, value, owner } => {
                if value.is_null() {
                    results.push(Neutral::Null);
                    continue;
                }
                if !row.collection {
                    return Err(ProjectionError::UnsupportedShape(format!(
                        "plan {owner:?}: singular child_map row"
                    )));
                }
                let items = value.as_array().ok_or_else(|| {
                    ProjectionError::InvalidInput(
                        "child_map attribute value must be an Array of child attribute hashes"
                            .into(),
                    )
                })?;
                let child_plan_id = resolve_child_map_plan(graph, row.attr_type, row.plan, &owner)?;
                let mut flags = Vec::with_capacity(items.len());
                let mut children = Vec::new();
                for item in items {
                    if item.is_null() {
                        flags.push(false);
                        continue;
                    }
                    let Some(object) = item.as_object() else {
                        return Err(ProjectionError::InvalidInput(
                            "child_map entries must be child attribute hashes".into(),
                        ));
                    };
                    flags.push(true);
                    children.push(ProjectAction::Object {
                        plan_id: child_plan_id.clone(),
                        object,
                    });
                }
                actions.push(ProjectAction::BuildChildMap { row, flags });
                for child in children.into_iter().rev() {
                    actions.push(child);
                }
            }
            ProjectAction::BuildChildMap { row, flags } => {
                let count = flags.iter().filter(|present| **present).count();
                let start = results.len() - count;
                let mut out = ObjectMap::new();
                let mut result_index = start;
                for present in flags {
                    if !present {
                        continue;
                    }
                    let projected = match &results[result_index] {
                        Neutral::Object(map) => map,
                        _ => {
                            return Err(ProjectionError::UnsupportedShape(
                                "child_map child did not project to an object".into(),
                            ))
                        }
                    };
                    result_index += 1;
                    let mut key: Option<String> = None;
                    let mut key_wire: Option<String> = None;
                    let mut direct: Option<Neutral> = None;
                    let mut path_map = ObjectMap::new();
                    let mut mapped_wires = BTreeSet::new();
                    for (attr_name, path) in row.child_mappings {
                        let wire = row
                            .wire_names
                            .get(attr_name)
                            .cloned()
                            .unwrap_or_else(|| attr_name.clone());
                        mapped_wires.insert(wire.clone());
                        let effective_path = row.paths.get(attr_name).unwrap_or(path);
                        let Some(attr_value) = projected.get(&wire) else {
                            continue;
                        };
                        match effective_path {
                            ChildMapPath::Key => {
                                key = Some(value_to_key(attr_value));
                                key_wire = Some(wire);
                            }
                            ChildMapPath::Value => {
                                direct = Some(attr_value.clone());
                            }
                            ChildMapPath::Path(parts) => {
                                if parts.is_empty() {
                                    direct = Some(attr_value.clone());
                                } else {
                                    insert_nested_path(&mut path_map, parts, attr_value.clone());
                                }
                            }
                        }
                    }
                    let child_value = if row.keys_only {
                        let mut remaining = ObjectMap::new();
                        for (wire_key, wire_value) in projected.entries() {
                            if key_wire.as_deref() == Some(wire_key.as_str())
                                || mapped_wires.contains(wire_key)
                            {
                                continue;
                            }
                            remaining.insert(wire_key.clone(), wire_value.clone());
                        }
                        if remaining.is_empty() {
                            Neutral::Null
                        } else {
                            Neutral::Object(remaining)
                        }
                    } else if let Some(direct) = direct {
                        direct
                    } else if path_map.is_empty() {
                        Neutral::Null
                    } else {
                        Neutral::Object(path_map)
                    };
                    out.insert(key.unwrap_or_default(), child_value);
                }
                results.truncate(start);
                results.push(Neutral::Object(out));
            }
        }
    }
    results
        .pop()
        .ok_or_else(|| ProjectionError::UnsupportedShape("projection produced no value".into()))
}

fn value_to_key(value: &Neutral) -> String {
    match value {
        Neutral::String(text) => text.clone(),
        Neutral::Number(number) => number.clone(),
        Neutral::Bool(flag) => flag.to_string(),
        Neutral::Null => String::new(),
        other => other.to_json_string(),
    }
}

fn insert_nested_path(root: &mut ObjectMap, parts: &[String], value: Neutral) {
    if parts.is_empty() {
        return;
    }
    let mut current = root;
    for part in &parts[..parts.len() - 1] {
        if !matches!(current.get(part), Some(Neutral::Object(_))) {
            current.insert(part.clone(), Neutral::Object(ObjectMap::new()));
        }
        match current.get_mut(part) {
            Some(Neutral::Object(next)) => current = next,
            _ => return,
        }
    }
    current.insert(parts[parts.len() - 1].clone(), value);
}

fn object_map_from_ref(value: &Neutral) -> Result<&ObjectMap, ProjectionError> {
    value.as_object().ok_or_else(|| {
        ProjectionError::InvalidInput(
            "emit input must be an object keyed by attribute names".into(),
        )
    })
}

fn find_wire_attribute(graph: &PlanGraph, plan_id: &str, wire: &str) -> Option<String> {
    graph
        .plan(plan_id)?
        .kv_rows()?
        .iter()
        .find_map(|row| (row.wire() == Some(wire)).then(|| row.attribute().map(str::to_owned))?)
}

fn discriminator_value(
    graph: &PlanGraph,
    declared: &str,
    polymorphic: &PolymorphicMap,
    object: &ObjectMap,
) -> Option<Neutral> {
    if let Some(value) = object.get(&polymorphic.discriminator) {
        return Some(value.clone());
    }
    let attribute = find_wire_attribute(graph, declared, &polymorphic.discriminator)?;
    object.get(&attribute).cloned()
}

fn discriminator_key(value: &Neutral) -> Option<String> {
    match value {
        Neutral::String(text) => Some(text.clone()),
        Neutral::Number(number) => Some(number.clone()),
        Neutral::Bool(flag) => Some(flag.to_string()),
        _ => None,
    }
}

fn resolve_model_plan_for_input(
    graph: &PlanGraph,
    declared: &str,
    polymorphic: Option<&PolymorphicMap>,
    object: &ObjectMap,
) -> Result<String, ProjectionError> {
    let Some(polymorphic) = polymorphic else {
        return Ok(declared.to_owned());
    };
    if let Some(value) = discriminator_value(graph, declared, polymorphic, object) {
        if let Some(key) = discriminator_key(&value) {
            if let Some(case_plan) = polymorphic.cases.get(&key) {
                return Ok(case_plan.clone());
            }
        }
    }
    if let Some(fallthrough) = &polymorphic.fallthrough {
        return Ok(fallthrough.clone());
    }
    Err(ProjectionError::UnsupportedShape(format!(
        "polymorphic discriminator {:?} did not resolve to a plan",
        polymorphic.discriminator
    )))
}

fn resolve_child_map_plan(
    graph: &PlanGraph,
    attr_type: &str,
    row_plan: Option<&str>,
    owner: &str,
) -> Result<String, ProjectionError> {
    if let Some(plan_id) = row_plan {
        if graph.plan(plan_id).is_some() {
            return Ok(plan_id.to_owned());
        }
        return Err(ProjectionError::UnsupportedShape(format!(
            "child_map row in plan {owner:?} references unknown plan {plan_id:?}"
        )));
    }
    if !attr_type.is_empty() && graph.plan(attr_type).is_some() {
        return Ok(attr_type.to_owned());
    }
    Err(ProjectionError::UnsupportedShape(format!(
        "child_map row in plan {owner:?} carries no nested plan reference"
    )))
}

// ---- Hydration ---------------------------------------------------------------

enum RubyAction<'a> {
    Visit(&'a HydratedValue),
    BuildModel(usize),
    BuildArray(usize),
}

fn push_model_actions<'a>(
    document: &'a HydratedDocument,
    node: usize,
    actions: &mut Vec<RubyAction<'a>>,
) {
    actions.push(RubyAction::BuildModel(node));
    for (attribute, field) in document.node(node).fields.iter().rev() {
        if attribute == crate::stream_api::STREAM_UNMAPPED_TARGET {
            continue;
        }
        if let FieldValue::Value(value) = field {
            actions.push(RubyAction::Visit(value));
        }
    }
}

fn model_to_ruby(ruby: &Ruby, document: &HydratedDocument, node: usize) -> Result<Value, Error> {
    // Results live in a Ruby-owned stack so GC.stress / GC.compact keep every
    // intermediate Ruby object reachable and relocated safely.
    let results = ruby.ary_new();
    let mut actions: Vec<RubyAction<'_>> = Vec::new();
    push_model_actions(document, node, &mut actions);
    while let Some(action) = actions.pop() {
        match action {
            RubyAction::Visit(value) => match value {
                HydratedValue::Null => results.push(ruby.qnil().as_value())?,
                HydratedValue::Scalar(ScalarValue::Boolean(flag)) => {
                    results.push(if *flag {
                        ruby.qtrue().as_value()
                    } else {
                        ruby.qfalse().as_value()
                    })?;
                }
                HydratedValue::Scalar(ScalarValue::Text { builtin, value }) => {
                    let converted = crate::convert::scalar_text_to_ruby(ruby, builtin, value)?;
                    results.push(converted)?;
                }
                HydratedValue::Array(items) => {
                    actions.push(RubyAction::BuildArray(items.len()));
                    for item in items.iter().rev() {
                        actions.push(RubyAction::Visit(item));
                    }
                }
                HydratedValue::Raw(value) => {
                    let converted = neutral_to_ruby(ruby, value)?;
                    results.push(converted)?;
                }
                HydratedValue::Model(child) => {
                    push_model_actions(document, *child, &mut actions);
                }
            },
            RubyAction::BuildArray(len) => {
                let start = results.len() - len;
                let array = ruby.ary_new_capa(len);
                for index in start..results.len() {
                    let item: Value = results.entry(index as isize)?;
                    array.push(item)?;
                }
                results.resize(start)?;
                results.push(array.as_value())?;
            }
            RubyAction::BuildModel(node) => {
                let fields = &document.node(node).fields;
                let value_count = fields
                    .iter()
                    .filter(|(attribute, field)| {
                        attribute != crate::stream_api::STREAM_UNMAPPED_TARGET
                            && matches!(field, FieldValue::Value(_))
                    })
                    .count();
                let start = results.len() - value_count;
                let hash = ruby.hash_new();
                let mut cursor = start;
                for (attribute, field) in fields {
                    if attribute == crate::stream_api::STREAM_UNMAPPED_TARGET {
                        continue;
                    }
                    match field {
                        FieldValue::Absent => {}
                        FieldValue::Null => {
                            hash.aset(ruby.to_symbol(attribute), ruby.qnil().as_value())?;
                        }
                        FieldValue::Value(_) => {
                            let item: Value = results.entry(cursor as isize)?;
                            cursor += 1;
                            hash.aset(ruby.to_symbol(attribute), item)?;
                        }
                    }
                }
                results.resize(start)?;
                results.push(hash.as_value())?;
            }
        }
    }
    results.entry(0)
}

enum ModelValueAction<'a> {
    Visit(&'a HydratedValue),
    BuildArray(usize),
}

fn model_value_to_ruby(
    ruby: &Ruby,
    document: &Arc<HydratedDocument>,
    value: &HydratedValue,
) -> Result<Value, Error> {
    let results = ruby.ary_new();
    let mut actions: Vec<ModelValueAction<'_>> = vec![ModelValueAction::Visit(value)];
    while let Some(action) = actions.pop() {
        match action {
            ModelValueAction::Visit(value) => match value {
                HydratedValue::Null => results.push(ruby.qnil().as_value())?,
                HydratedValue::Scalar(ScalarValue::Boolean(flag)) => {
                    results.push(if *flag {
                        ruby.qtrue().as_value()
                    } else {
                        ruby.qfalse().as_value()
                    })?;
                }
                HydratedValue::Scalar(ScalarValue::Text { builtin, value }) => {
                    let converted = crate::convert::scalar_text_to_ruby(ruby, builtin, value)?;
                    results.push(converted)?;
                }
                HydratedValue::Array(items) => {
                    actions.push(ModelValueAction::BuildArray(items.len()));
                    for item in items.iter().rev() {
                        actions.push(ModelValueAction::Visit(item));
                    }
                }
                HydratedValue::Raw(value) => {
                    let converted = neutral_to_ruby(ruby, value)?;
                    results.push(converted)?;
                }
                HydratedValue::Model(child) => {
                    results.push(
                        ruby.obj_wrap(ModelValueHandle {
                            document: Arc::clone(document),
                            node: *child,
                        })
                        .as_value(),
                    )?;
                }
            },
            ModelValueAction::BuildArray(len) => {
                let start = results.len() - len;
                let array = ruby.ary_new_capa(len);
                for index in start..results.len() {
                    let item: Value = results.entry(index as isize)?;
                    array.push(item)?;
                }
                results.resize(start)?;
                results.push(array.as_value())?;
            }
        }
    }
    results.entry(0)
}

/// `Lutaml::Native::ModelValue` — a typed hydrated model produced by
/// `hydrate_kv` when no model class is given. Attribute values can be read
/// through methods (`value.name`), through `attribute`/`[]`, or converted
/// to the legacy attribute-keyed Hash with `#to_h`.
#[magnus::wrap(class = "Lutaml::Native::ModelValue", free_immediately)]
pub(crate) struct ModelValueHandle {
    document: Arc<HydratedDocument>,
    node: usize,
}

/// Wrap a hydrated document as a root `ModelValue` handle.
pub(crate) fn wrap_model_value(
    ruby: &Ruby,
    document: Arc<HydratedDocument>,
) -> Obj<ModelValueHandle> {
    let node = document.root;
    ruby.obj_wrap(ModelValueHandle { document, node })
}

/// The hydrated document and node behind a `ModelValue`, when the value is
/// one. Stream writers use this to re-emit records hydrated by a previous
/// `stream_read` without converting them to attribute hashes.
pub(crate) fn model_value_document(value: Value) -> Option<(Arc<HydratedDocument>, usize)> {
    let handle = Obj::<ModelValueHandle>::try_convert(value).ok()?;
    Some((Arc::clone(&handle.document), handle.node))
}

impl ModelValueHandle {
    fn field(&self, name: &str) -> Option<&FieldValue> {
        if name == crate::stream_api::STREAM_UNMAPPED_TARGET {
            return None;
        }
        self.document
            .node(self.node)
            .fields
            .iter()
            .find(|(attribute, _)| attribute == name)
            .map(|(_, field)| field)
    }

    fn field_value<'a>(&self, field: &'a FieldValue) -> Option<&'a HydratedValue> {
        match field {
            FieldValue::Absent | FieldValue::Null => None,
            FieldValue::Value(value) => Some(value),
        }
    }

    fn model(&self) -> &str {
        &self.document.node(self.node).model
    }

    fn attribute_names(ruby: &Ruby, this: &Self) -> Result<RArray, Error> {
        let fields = &this.document.node(this.node).fields;
        let array = ruby.ary_new_capa(fields.len());
        for (attribute, field) in fields {
            if attribute == crate::stream_api::STREAM_UNMAPPED_TARGET {
                continue;
            }
            if !field.is_absent() {
                array.push(ruby.to_symbol(attribute))?;
            }
        }
        Ok(array)
    }

    fn key_present(ruby: &Ruby, this: &Self, key: Value) -> Result<bool, Error> {
        let name = ruby_key_to_string(ruby, key)?;
        Ok(matches!(this.field(&name), Some(field) if !field.is_absent()))
    }

    fn get(ruby: &Ruby, this: &Self, key: Value) -> Result<Value, Error> {
        let name = ruby_key_to_string(ruby, key)?;
        let Some(field) = this.field(&name) else {
            return Ok(ruby.qnil().as_value());
        };
        let Some(value) = this.field_value(field) else {
            return Ok(ruby.qnil().as_value());
        };
        model_value_to_ruby(ruby, &this.document, value)
    }

    fn to_h(ruby: &Ruby, this: &Self) -> Result<Value, Error> {
        model_to_ruby(ruby, this.document.as_ref(), this.node)
    }

    fn eq(ruby: &Ruby, this: &Self, other: Value) -> Result<bool, Error> {
        let hash = Self::to_h(ruby, this)?;
        if let Ok(other) = Obj::<Self>::try_convert(other) {
            let other_hash = Self::to_h(ruby, &other)?;
            return hash.funcall("==", (other_hash,));
        }
        hash.funcall("==", (other,))
    }

    fn hash_value(ruby: &Ruby, this: &Self) -> Result<Integer, Error> {
        Self::to_h(ruby, this)?.funcall("hash", ())
    }

    fn inspect(ruby: &Ruby, this: &Self) -> Result<String, Error> {
        let hash = Self::to_h(ruby, this)?;
        let text: String = hash.funcall("inspect", ())?;
        Ok(format!(
            "#<Lutaml::Native::ModelValue model={:?} {text}>",
            this.model()
        ))
    }

    fn method_missing(ruby: &Ruby, this: &Self, args: &[Value]) -> Result<Value, Error> {
        let Some(name_value) = args.first().copied() else {
            return Err(argument(ruby, "method name is required"));
        };
        let name = ruby_key_to_string(ruby, name_value)?;
        match this.field(&name) {
            Some(field) => match this.field_value(field) {
                None => Ok(ruby.qnil().as_value()),
                Some(value) => model_value_to_ruby(ruby, &this.document, value),
            },
            None => Err(Error::new(
                ruby.exception_no_method_error(),
                format!(
                    "undefined method `{name}` for #<Lutaml::Native::ModelValue model={:?}>",
                    this.model()
                ),
            )),
        }
    }

    fn respond_to_missing(ruby: &Ruby, this: &Self, args: &[Value]) -> Result<bool, Error> {
        let Some(name_value) = args.first().copied() else {
            return Ok(false);
        };
        let name = ruby_key_to_string(ruby, name_value)?;
        Ok(this.field(&name).is_some())
    }
}

pub(crate) fn init(ruby: &Ruby, native: RModule) -> Result<(), Error> {
    let class = native.define_class("ModelValue", ruby.class_object())?;
    class.undef_default_alloc_func();
    class.define_method("model", method!(ModelValueHandle::model, 0))?;
    class.define_method(
        "attribute_names",
        method!(ModelValueHandle::attribute_names, 0),
    )?;
    class.define_method("keys", method!(ModelValueHandle::attribute_names, 0))?;
    class.define_method("key?", method!(ModelValueHandle::key_present, 1))?;
    class.define_method("include?", method!(ModelValueHandle::key_present, 1))?;
    class.define_method("[]", method!(ModelValueHandle::get, 1))?;
    class.define_method("attribute", method!(ModelValueHandle::get, 1))?;
    class.define_method("to_h", method!(ModelValueHandle::to_h, 0))?;
    class.define_method("to_hash", method!(ModelValueHandle::to_h, 0))?;
    class.define_method("==", method!(ModelValueHandle::eq, 1))?;
    class.define_method("eql?", method!(ModelValueHandle::eq, 1))?;
    class.define_method("hash", method!(ModelValueHandle::hash_value, 0))?;
    class.define_method("inspect", method!(ModelValueHandle::inspect, 0))?;
    class.define_method("to_s", method!(ModelValueHandle::inspect, 0))?;
    class.define_method(
        "method_missing",
        method!(ModelValueHandle::method_missing, -1),
    )?;
    class.define_method(
        "respond_to_missing?",
        method!(ModelValueHandle::respond_to_missing, -1),
    )?;
    Ok(())
}

fn hydrate_document(
    ruby: &Ruby,
    entry: &PlanEntry,
    input: Value,
) -> Result<(HydratedDocument, Option<Neutral>), Error> {
    let executor = Executor::new();
    if let Some(text) = magnus::RString::from_value(input) {
        let text = text
            .to_string()
            .map_err(|_| argument(ruby, "hydrate input JSON is not valid UTF-8"))?;
        crate::run_pure(
            || -> Result<(HydratedDocument, Option<Neutral>), ExecutionError> {
                let value =
                    Neutral::parse_json(&text).map_err(|error| ExecutionError::InvalidInput {
                        detail: error.to_string(),
                    })?;
                let document = executor.hydrate(&entry.graph, &entry.root_plan_id, &value)?;
                Ok((document, Some(value)))
            },
        )
        .map_err(|error| execution_error(ruby, &error))
    } else {
        let neutral = ruby_to_neutral(ruby, input)?;
        let document =
            crate::run_pure(|| executor.hydrate(&entry.graph, &entry.root_plan_id, &neutral))
                .map_err(|error| execution_error(ruby, &error))?;
        Ok((document, Some(neutral)))
    }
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

fn optional_register(ruby: &Ruby, value: Value) -> Result<Option<String>, Error> {
    if value.is_nil() {
        return Ok(None);
    }
    Ok(Some(ruby_string(ruby, value, "register")?))
}

fn model_class_and_register(
    ruby: &Ruby,
    args: &[Value],
) -> Result<(Option<Value>, Option<String>), Error> {
    let mut model_class = None;
    let mut register = None;
    let mut index = 2;
    if let Some(value) = args.get(index).copied() {
        if value.is_nil() {
            index += 1;
        } else if let Some(hash) = RHash::from_value(value) {
            let model_key = ruby.to_symbol("model");
            let model_class_key = ruby.to_symbol("model_class");
            let register_key = ruby.to_symbol("register");
            if hash.get(model_key).is_some()
                || hash.get(model_class_key).is_some()
                || hash.get(register_key).is_some()
            {
                model_class = hash
                    .get(model_key)
                    .or_else(|| hash.get(model_class_key))
                    .filter(|value| !value.is_nil());
                if let Some(value) = hash.get(register_key) {
                    register = optional_register(ruby, value)?;
                }
                index = args.len();
            } else {
                model_class = Some(value);
                index += 1;
            }
        } else {
            model_class = Some(value);
            index += 1;
        }
    }
    if let Some(value) = args.get(index).copied() {
        if let Some(hash) = RHash::from_value(value) {
            if let Some(register_value) = hash.get(ruby.to_symbol("register")) {
                register = optional_register(ruby, register_value)?;
            }
        } else {
            register = optional_register(ruby, value)?;
        }
    }
    Ok((model_class, register))
}

/// Hydrate a JSON string or Ruby Hash through a registered plan handle.
///
/// With no model class argument, returns a Ruby Hash keyed by attribute
/// Symbols: explicit `nil` values are present as `key => nil`, while absent
/// (`skip`) fields are omitted. Passing a model class (or `model:` option)
/// constructs real Ruby model instances through the construction seam.
pub(crate) fn hydrate_kv(ruby: &Ruby, args: &[Value]) -> Result<Value, Error> {
    check_arity(ruby, args, 2, 4, "hydrate_kv")?;
    let handle = Obj::<PlanHandle>::try_convert(args[0])?;
    let input = args[1];
    let (model_class, register) = model_class_and_register(ruby, args)?;
    let (hydrated, raw) = hydrate_document(ruby, &handle.entry, input)?;
    if let Some(model_class) = model_class {
        crate::host::hydrate_models(
            ruby,
            &handle.entry,
            &hydrated,
            model_class,
            register.as_deref(),
            raw.as_ref(),
        )
    } else {
        let document = Arc::new(hydrated);
        let root = document.root;
        Ok(ruby
            .obj_wrap(ModelValueHandle {
                document,
                node: root,
            })
            .as_value())
    }
}

/// Explicit alias for the host-object hydration entry.
pub(crate) fn hydrate_models(ruby: &Ruby, args: &[Value]) -> Result<Value, Error> {
    check_arity(ruby, args, 3, 4, "hydrate_models")?;
    hydrate_kv(ruby, args)
}

// ---- XML plan lane -----------------------------------------------------------

fn xml_plan_entry(ruby: &Ruby, handle: &PlanHandle, name: &str) -> Result<Arc<PlanEntry>, Error> {
    let is_xml = handle
        .entry
        .graph
        .plan(&handle.entry.root_plan_id)
        .is_some_and(|plan| plan.format == PlanFormat::Xml);
    if !is_xml {
        return Err(unsupported_plan_shape(
            ruby,
            format!("{name} requires an XML plan handle"),
        ));
    }
    Ok(handle.entry.clone())
}

fn xml_local_name(text: &str) -> &str {
    let text = match text.rsplit_once('}') {
        Some((_, local)) => local,
        None => text,
    };
    text.rsplit(':').next().unwrap_or(text)
}

fn neutral_root_local(neutral: &Neutral) -> Option<String> {
    let map = neutral.as_object()?;
    let root = match map.get("xml") {
        Some(value) if map.len() == 1 => value.as_object()?,
        _ => map,
    };
    let name = root.get("name")?.as_str()?;
    Some(xml_local_name(name).to_owned())
}

fn check_xml_root(ruby: &Ruby, entry: &PlanEntry, neutral: &Neutral) -> Result<(), Error> {
    let expected = entry
        .graph
        .plan(&entry.root_plan_id)
        .map(|plan| plan.root_element_name())
        .unwrap_or_else(|| entry.root_plan_id.clone());
    let expected_local = xml_local_name(&expected);
    match neutral_root_local(neutral) {
        Some(found) if found == expected_local => Ok(()),
        Some(found) => Err(argument(
            ruby,
            format!("expected root element <{expected_local}>, found <{found}>"),
        )),
        None => Err(argument(
            ruby,
            "hydrate_xml input carries no XML root element name",
        )),
    }
}

fn xml_input_neutral(ruby: &Ruby, input: Value) -> Result<Neutral, Error> {
    if let Some(text) = magnus::RString::from_value(input) {
        let text = text
            .to_string()
            .map_err(|_| argument(ruby, "hydrate_xml input is not valid UTF-8"))?;
        return crate::run_pure(|| crate::xml_codec::parse_xml_to_neutral(&text))
            .map_err(|error| execution_error(ruby, &error));
    }
    ruby_to_neutral(ruby, input)
}

/// Hydrate an XML string or neutral XML tree through a registered XML plan.
///
/// With no model class argument the result is the typed `ModelValue`
/// wrapper; passing a model class constructs real Ruby model instances
/// through the same construction seam the key-value lane uses.
pub(crate) fn hydrate_xml(ruby: &Ruby, args: &[Value]) -> Result<Value, Error> {
    check_arity(ruby, args, 2, 4, "hydrate_xml")?;
    let handle = Obj::<PlanHandle>::try_convert(args[0])?;
    let input = args[1];
    let (model_class, register) = model_class_and_register(ruby, args)?;
    let entry = xml_plan_entry(ruby, &handle, "hydrate_xml")?;
    let neutral = xml_input_neutral(ruby, input)?;
    check_xml_root(ruby, &entry, &neutral)?;
    let executor = Executor::new();
    let hydrated =
        crate::run_pure(|| executor.hydrate(&entry.graph, &entry.root_plan_id, &neutral))
            .map_err(|error| execution_error(ruby, &error))?;
    if let Some(model_class) = model_class {
        crate::host::hydrate_models(
            ruby,
            &entry,
            &hydrated,
            model_class,
            register.as_deref(),
            None,
        )
    } else {
        let document = Arc::new(hydrated);
        let root = document.root;
        Ok(ruby
            .obj_wrap(ModelValueHandle {
                document,
                node: root,
            })
            .as_value())
    }
}

/// Emit a real Ruby model instance through a registered XML plan and return
/// the rendered XML document text.
pub(crate) fn emit_xml(ruby: &Ruby, args: &[Value]) -> Result<String, Error> {
    check_arity(ruby, args, 2, 3, "emit_xml")?;
    let handle = Obj::<PlanHandle>::try_convert(args[0])?;
    let input = args[1];
    if let Some(value) = args.get(2).copied() {
        if !value.is_nil() {
            let format = parse_format(ruby, value)?;
            if format != PlanFormat::Xml {
                return Err(argument(ruby, "emit_xml requires the xml format"));
            }
        }
    }
    let entry = xml_plan_entry(ruby, &handle, "emit_xml")?;
    if !crate::host::is_model_instance(ruby, input) {
        return Err(argument(
            ruby,
            "emit_xml expects a Lutaml::Model::Serialize instance",
        ));
    }
    let document = crate::host::build_xml_model_document(ruby, &entry, input)?;
    crate::run_pure(|| {
        let executor = Executor::new();
        let emitted = executor.emit(&entry.graph, &entry.root_plan_id, &document)?;
        crate::xml_codec::neutral_xml_to_text(&emitted)
    })
    .map_err(|error| execution_error(ruby, &error))
}

// ---- Emission ----------------------------------------------------------------

fn emit_from_attributes(ruby: &Ruby, handle: &PlanHandle, input: Value) -> Result<Neutral, Error> {
    let neutral = ruby_to_neutral(ruby, input)?;
    let entry = handle.entry.clone();
    let wire =
        crate::run_pure(|| project_attributes_to_wire(&entry.graph, &entry.root_plan_id, &neutral))
            .map_err(|error| match error {
                ProjectionError::InvalidInput(message) => argument(ruby, message),
                ProjectionError::UnsupportedShape(message) => unsupported_plan_shape(ruby, message),
            })?;
    let executor = Executor::new();
    crate::run_pure(|| {
        let hydrated = executor.hydrate(&entry.graph, &entry.root_plan_id, &wire)?;
        executor.emit(&entry.graph, &entry.root_plan_id, &hydrated)
    })
    .map_err(|error| execution_error(ruby, &error))
}

fn emit_arguments(
    ruby: &Ruby,
    args: &[Value],
    name: &str,
) -> Result<(Obj<PlanHandle>, Value, Option<PlanFormat>), Error> {
    check_arity(ruby, args, 2, 3, name)?;
    let handle = Obj::<PlanHandle>::try_convert(args[0])?;
    let input = args[1];
    let mut format = None;
    if let Some(value) = args.get(2).copied() {
        if !value.is_nil() {
            if let Some(hash) = RHash::from_value(value) {
                if let Some(format_value) = hash.get(ruby.to_symbol("format")) {
                    if !format_value.is_nil() {
                        format = Some(parse_format(ruby, format_value)?);
                    }
                }
            } else {
                format = Some(parse_format(ruby, value)?);
            }
        }
    }
    Ok((handle, input, format))
}

fn emit_wire(
    ruby: &Ruby,
    handle: Obj<PlanHandle>,
    input: Value,
    format: Option<PlanFormat>,
    json_text: bool,
) -> Result<Neutral, Error> {
    if crate::host::is_model_instance(ruby, input) {
        let effective = format
            .or_else(|| {
                if json_text {
                    Some(PlanFormat::Json)
                } else {
                    handle
                        .entry
                        .graph
                        .plan(&handle.entry.root_plan_id)
                        .map(|plan| plan.format)
                }
            })
            .unwrap_or(handle.entry.key.format);
        crate::host::emit_model(ruby, &handle.entry, input, effective)
    } else {
        emit_from_attributes(ruby, &handle, input)
    }
}

/// Emit a Ruby Hash / `to_hash` object or a real Ruby model instance through
/// the plan, returning a Ruby Hash with String wire keys.
pub(crate) fn emit_kv(ruby: &Ruby, args: &[Value]) -> Result<Value, Error> {
    let (handle, input, format) = emit_arguments(ruby, args, "emit_kv")?;
    let emitted = emit_wire(ruby, handle, input, format, false)?;
    neutral_to_ruby(ruby, &emitted)
}

/// Emit a Ruby Hash / `to_hash` object or a real Ruby model instance through
/// the plan, returning the exact JSON text (number spellings preserved
/// verbatim).
pub(crate) fn emit_kv_json(ruby: &Ruby, args: &[Value]) -> Result<String, Error> {
    let (handle, input, format) = emit_arguments(ruby, args, "emit_kv_json")?;
    let emitted = emit_wire(ruby, handle, input, format, true)?;
    Ok(crate::run_pure(|| emitted.to_json_string()))
}

/// Explicit alias for the host-object emission entry.
pub(crate) fn emit_models(ruby: &Ruby, args: &[Value]) -> Result<Value, Error> {
    emit_kv(ruby, args)
}

type EmitModelArguments = (
    Obj<PlanHandle>,
    Value,
    PlanFormat,
    Vec<(String, Neutral)>,
    Option<RArray>,
    Option<RArray>,
);

fn model_emit_arguments(
    ruby: &Ruby,
    args: &[Value],
    name: &str,
) -> Result<EmitModelArguments, Error> {
    check_arity(ruby, args, 2, 6, name)?;
    let handle = Obj::<PlanHandle>::try_convert(args[0])?;
    let instance = args[1];
    let format = match args.get(2).copied() {
        Some(value) if !value.is_nil() => parse_format(ruby, value)?,
        _ => handle.entry.key.format,
    };
    let explicit = match args.get(3).copied() {
        Some(value) if !value.is_nil() => {
            let raw = match value.check_funcall::<_, _, Value>("unknown_fields", ()) {
                Some(result) => result?,
                None => value,
            };
            match ruby_to_neutral(ruby, raw)? {
                Neutral::Object(map) => map.into_entries(),
                _ => return Err(argument(ruby, "explicit complement fields must be a Hash")),
            }
        }
        _ => Vec::new(),
    };
    let wire_keys = args.get(4).copied().and_then(RArray::from_value);
    let scratch = args.get(5).copied().and_then(RArray::from_value);
    Ok((handle, instance, format, explicit, wire_keys, scratch))
}

/// Emit a real Ruby model instance through the plan and return the
/// Ruby-format wire Hash (typed integers/floats/booleans/symbols, nested
/// model pruning, and complement merge).
pub(crate) fn emit_model_wire(ruby: &Ruby, args: &[Value]) -> Result<Value, Error> {
    let (handle, instance, format, explicit, wire_keys, scratch) =
        model_emit_arguments(ruby, args, "emit_model_wire")?;
    if !crate::host::is_model_instance(ruby, instance) {
        return Err(argument(
            ruby,
            "emit_model_wire expects a Lutaml::Model::Serialize instance",
        ));
    }
    crate::host::emit_model_wire_ruby(
        ruby,
        &handle.entry,
        instance,
        format,
        &explicit,
        wire_keys,
        scratch,
    )
}

/// Emit a real Ruby model instance through the plan and return exact JSON
/// text with Ruby-compatible scalar typing (numbers unquoted, symbol
/// spelling, complement merge).
pub(crate) fn emit_model_json(ruby: &Ruby, args: &[Value]) -> Result<String, Error> {
    let (handle, instance, format, explicit, _wire_keys, _scratch) =
        model_emit_arguments(ruby, args, "emit_model_json")?;
    if !crate::host::is_model_instance(ruby, instance) {
        return Err(argument(
            ruby,
            "emit_model_json expects a Lutaml::Model::Serialize instance",
        ));
    }
    crate::host::emit_model_json_text(ruby, &handle.entry, instance, format, &explicit)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn node_graph() -> PlanGraph {
        let wire = r#"{
          "plan_version": 1,
          "plans": {
            "node@default": {
              "plan_version": 1,
              "format": "json",
              "model": "Node",
              "register": "default",
              "rows": [
                {"kind":"scalar","wire":"name","attribute":"name","type":"string","absent_action":"set"},
                {"kind":"model","wire":"child","attribute":"child","plan":"node@default","absent_action":"set"},
                {"kind":"model","wire":"children","attribute":"children","plan":"node@default","collection":true,"absent_action":"set","empty_collection_default":true}
              ],
              "unmapped": null
            }
          }
        }"#;
        PlanGraph::from_json(wire).unwrap()
    }

    fn key(model: &str, format: PlanFormat, register: Option<&str>) -> PlanKey {
        PlanKey {
            model_id: model.to_owned(),
            format,
            register: register.map(str::to_owned),
            context_generation: 1,
        }
    }

    #[test]
    fn root_plan_selection_matches_model_format_and_register() {
        let graph = node_graph();
        assert_eq!(
            select_root_plan(&graph, &key("Node", PlanFormat::Json, Some("default"))).unwrap(),
            "node@default"
        );
        assert!(select_root_plan(&graph, &key("Node", PlanFormat::Json, None)).is_err());
        assert!(select_root_plan(&graph, &key("Node", PlanFormat::Hash, Some("default"))).is_err());
        assert!(
            select_root_plan(&graph, &key("Other", PlanFormat::Json, Some("default"))).is_err()
        );
    }

    #[test]
    fn projection_maps_attributes_to_wire_names_and_nested_models() {
        let graph = node_graph();
        let input = Neutral::object([
            ("name", Neutral::string("root")),
            ("child", Neutral::object([("name", Neutral::string("c"))])),
            (
                "children",
                Neutral::array([Neutral::object([("name", Neutral::string("a"))])]),
            ),
        ]);
        let wire = project_attributes_to_wire(&graph, "node@default", &input).unwrap();
        assert_eq!(
            wire,
            Neutral::object([
                ("name", Neutral::string("root")),
                ("child", Neutral::object([("name", Neutral::string("c"))])),
                (
                    "children",
                    Neutral::array([Neutral::object([("name", Neutral::string("a"))])]),
                ),
            ])
        );
    }

    #[test]
    fn projection_handles_deep_model_chains_iteratively() {
        let graph = node_graph();
        let depth = 5_000;
        let mut input = Neutral::object([("name", Neutral::string("leaf"))]);
        for _ in 0..depth {
            input = Neutral::object([("name", Neutral::string("n")), ("child", input)]);
        }
        let wire = project_attributes_to_wire(&graph, "node@default", &input).unwrap();
        let mut current = &wire;
        let mut hops = 0;
        while let Some(child) = current.as_object().and_then(|map| map.get("child")) {
            hops += 1;
            current = child;
        }
        assert_eq!(hops, depth);
    }

    #[test]
    fn projection_uses_wire_aliases_and_unmapped_targets() {
        let wire = r#"{
          "plan_version": 1,
          "plans": {
            "alias": {
              "plan_version": 1, "format": "json", "model": "Alias", "register": null,
              "rows": [
                {"kind":"scalar","wire":"fullName","attribute":"full_name","type":"string","absent_action":"skip"},
                {"kind":"scalar","wire":"known","attribute":"known","type":"string","absent_action":"skip"}
              ],
              "unmapped": {"target":"extra","claimed":["fullName","known"]}
            }
          }
        }"#;
        let graph = PlanGraph::from_json(wire).unwrap();
        let input = Neutral::object([
            ("full_name", Neutral::string("A")),
            ("known", Neutral::string("k")),
            (
                "extra",
                Neutral::object([("other", Neutral::Number("1.50".into()))]),
            ),
        ]);
        let projected = project_attributes_to_wire(&graph, "alias", &input).unwrap();
        assert_eq!(
            projected,
            Neutral::object([
                ("fullName", Neutral::string("A")),
                ("known", Neutral::string("k")),
                ("other", Neutral::Number("1.50".into())),
            ])
        );
    }

    #[test]
    fn projection_inverts_child_map_attribute_rows() {
        let wire = r#"{
          "plan_version": 1,
          "plans": {
            "schema": {
              "plan_version": 1, "format": "json", "model": "Schema", "register": null,
              "rows": [
                {"kind":"scalar","wire":"id","attribute":"id","type":"string","absent_action":"set"},
                {"kind":"scalar","wire":"name","attribute":"name","type":"string","absent_action":"set"},
                {"kind":"scalar","wire":"path","attribute":"path","type":"string","absent_action":"set"}
              ],
              "unmapped": null
            },
            "schemas": {
              "plan_version": 1, "format": "json", "model": "Schemas", "register": null,
              "rows": [
                {
                  "kind": "child_map", "wire": "schemas", "attribute": "schemas",
                  "child_mappings": {"id":"key","name":["path","name"],"path":["path","link"]},
                  "wire_names": {"id":"id","name":"name","path":"path"},
                  "paths": {"id":"key","name":["path","name"],"path":["path","link"]},
                  "keys_only": false, "attr_type": "Schema", "plan": "schema",
                  "collection": true, "absent_action": "skip"
                }
              ],
              "unmapped": null
            }
          }
        }"#;
        let graph = PlanGraph::from_json(wire).unwrap();
        let input = Neutral::object([(
            "schemas",
            Neutral::array([Neutral::object([
                ("id", Neutral::string("sch1")),
                ("name", Neutral::string("one")),
                ("path", Neutral::string("https://one")),
            ])]),
        )]);
        let projected = project_attributes_to_wire(&graph, "schemas", &input).unwrap();
        assert_eq!(
            projected,
            Neutral::object([(
                "schemas",
                Neutral::object([(
                    "sch1",
                    Neutral::object([(
                        "path",
                        Neutral::object([
                            ("name", Neutral::string("one")),
                            ("link", Neutral::string("https://one")),
                        ])
                    )])
                )])
            )])
        );
    }

    #[test]
    fn projection_merges_a_root_child_map_into_the_document_root() {
        let wire = r#"{
          "plan_version": 1,
          "plans": {
            "schema": {
              "plan_version": 1, "format": "json", "model": "Schema", "register": null,
              "rows": [
                {"kind":"scalar","wire":"id","attribute":"id","type":"string","absent_action":"set"},
                {"kind":"scalar","wire":"name","attribute":"name","type":"string","absent_action":"set"}
              ],
              "unmapped": null
            },
            "root": {
              "plan_version": 1, "format": "json", "model": "Root", "register": null,
              "rows": [
                {
                  "kind": "child_map", "wire": "root_mapping", "attribute": "schemas",
                  "child_mappings": {"id":"key","name":["path","name"]},
                  "wire_names": {"id":"id","name":"name"},
                  "paths": {"id":"key","name":["path","name"]},
                  "keys_only": false, "attr_type": "Schema", "plan": "schema",
                  "collection": true, "absent_action": "set", "root": true
                }
              ],
              "unmapped": null
            }
          }
        }"#;
        let graph = PlanGraph::from_json(wire).unwrap();
        let input = Neutral::object([(
            "schemas",
            Neutral::array([Neutral::object([
                ("id", Neutral::string("sch1")),
                ("name", Neutral::string("one")),
            ])]),
        )]);
        let projected = project_attributes_to_wire(&graph, "root", &input).unwrap();
        assert_eq!(
            projected,
            Neutral::object([(
                "sch1",
                Neutral::object([("path", Neutral::object([("name", Neutral::string("one"))]))])
            )])
        );
    }
}
