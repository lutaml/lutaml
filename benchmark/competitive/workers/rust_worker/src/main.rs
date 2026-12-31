//! Rust worker for the competitive benchmark harness.
//!
//! Invocation: lutaml-bench-worker JOB_JSON
//! Runs LML model compilation, JSON/XML instance validation, and emission
//! through the lutaml-rs crate. Allocation counts come from a counting global
//! allocator; timings separate wall and process CPU time.

use std::alloc::{GlobalAlloc, Layout, System};
use std::collections::BTreeMap;
use std::fs;
use std::path::Path;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Instant;

use lutaml_rs::lml::LmlRuntime;
use serde_json::{json, Value};

struct CountingAlloc;

static ALLOC_COUNT: AtomicU64 = AtomicU64::new(0);
static ALLOC_BYTES: AtomicU64 = AtomicU64::new(0);
static DEALLOC_COUNT: AtomicU64 = AtomicU64::new(0);

unsafe impl GlobalAlloc for CountingAlloc {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        ALLOC_COUNT.fetch_add(1, Ordering::Relaxed);
        ALLOC_BYTES.fetch_add(layout.size() as u64, Ordering::Relaxed);
        System.alloc(layout)
    }

    unsafe fn dealloc(&self, ptr: *mut u8, layout: Layout) {
        DEALLOC_COUNT.fetch_add(1, Ordering::Relaxed);
        System.dealloc(ptr, layout)
    }

    unsafe fn realloc(&self, ptr: *mut u8, layout: Layout, new_size: usize) -> *mut u8 {
        ALLOC_COUNT.fetch_add(1, Ordering::Relaxed);
        ALLOC_BYTES.fetch_add(new_size as u64, Ordering::Relaxed);
        System.realloc(ptr, layout, new_size)
    }
}

#[global_allocator]
static GLOBAL: CountingAlloc = CountingAlloc;

fn cpu_time_ns() -> i64 {
    let mut ts = libc::timespec {
        tv_sec: 0,
        tv_nsec: 0,
    };
    unsafe {
        libc::clock_gettime(libc::CLOCK_PROCESS_CPUTIME_ID, &mut ts);
    }
    (ts.tv_sec as i64) * 1_000_000_000 + ts.tv_nsec as i64
}

fn peak_rss_kb() -> Option<u64> {
    let mut usage: libc::rusage = unsafe { std::mem::zeroed() };
    let rc = unsafe { libc::getrusage(libc::RUSAGE_SELF, &mut usage) };
    if rc != 0 {
        return None;
    }
    let raw = usage.ru_maxrss as u64;
    if cfg!(target_os = "macos") {
        Some(raw / 1024)
    } else {
        Some(raw)
    }
}

fn read_job(path: &str) -> Result<Value, String> {
    let text = fs::read_to_string(path).map_err(|e| format!("read job: {e}"))?;
    serde_json::from_str(&text).map_err(|e| format!("parse job: {e}"))
}

fn write_result(path: &str, value: &Value) -> Result<(), String> {
    if let Some(parent) = Path::new(path).parent() {
        fs::create_dir_all(parent).map_err(|e| format!("mkdir: {e}"))?;
    }
    let text = serde_json::to_string(value).map_err(|e| format!("serialize: {e}"))?;
    fs::write(path, format!("{text}\n")).map_err(|e| format!("write result: {e}"))
}

fn measure_sample<F, T>(f: F) -> (Value, T)
where
    F: FnOnce() -> T,
{
    let alloc0 = ALLOC_COUNT.load(Ordering::Relaxed);
    let bytes0 = ALLOC_BYTES.load(Ordering::Relaxed);
    let cpu0 = cpu_time_ns();
    let wall0 = Instant::now();
    let value = f();
    let wall_ms = wall0.elapsed().as_secs_f64() * 1000.0;
    let cpu_ms = (cpu_time_ns() - cpu0) as f64 / 1_000_000.0;
    let allocs = ALLOC_COUNT.load(Ordering::Relaxed) - alloc0;
    let bytes = ALLOC_BYTES.load(Ordering::Relaxed) - bytes0;
    (
        json!({
            "wall_ms": round3(wall_ms),
            "cpu_ms": round3(cpu_ms),
            "allocs": allocs,
            "alloc_bytes": bytes,
        }),
        value,
    )
}

fn round3(value: f64) -> f64 {
    (value * 1000.0).round() / 1000.0
}

fn run_samples<F, T>(warmup: usize, samples: usize, mut f: F) -> (Vec<Value>, T)
where
    F: FnMut() -> T,
{
    for _ in 0..warmup {
        let _ = f();
    }
    let mut rows = Vec::with_capacity(samples);
    let mut last: Option<T> = None;
    for _ in 0..samples {
        let (row, value) = measure_sample(&mut f);
        rows.push(row);
        last = Some(value);
    }
    (rows, last.expect("at least one sample"))
}

fn norm_str(value: Option<&Value>) -> Value {
    match value {
        Some(Value::String(s)) => json!(s),
        Some(Value::Bool(b)) => json!(b),
        Some(Value::Number(n)) => json!(n.to_string()),
        Some(Value::Null) | None => Value::Null,
        Some(other) => json!(other.to_string()),
    }
}

fn facts_from_json(text: &str) -> Value {
    let parsed: Value = match serde_json::from_str(text) {
        Ok(value) => value,
        Err(_) => return json!({}),
    };
    let authors = parsed
        .get("authors")
        .and_then(|v| v.as_array())
        .cloned()
        .unwrap_or_default();
    let identifiers = parsed
        .get("identifiers")
        .and_then(|v| v.as_array())
        .cloned()
        .unwrap_or_default();
    let first_author = authors.first().cloned().unwrap_or(Value::Null);
    let first_identifier = identifiers.first().cloned().unwrap_or(Value::Null);
    json!({
        "id": norm_str(parsed.get("id")),
        "title": norm_str(parsed.get("title")),
        "status": norm_str(parsed.get("status")),
        "issued": norm_str(parsed.get("issued")),
        "price": norm_str(parsed.get("price")),
        "peer_reviewed": parsed.get("peer_reviewed").and_then(|v| v.as_bool()).unwrap_or(false),
        "author_count": authors.len(),
        "first_author_name": norm_str(first_author.get("name")),
        "first_author_orcid": norm_str(first_author.get("orcid")),
        "identifier_count": identifiers.len(),
        "first_identifier_scheme": norm_str(first_identifier.get("scheme")),
        "first_identifier_value": norm_str(first_identifier.get("value")),
    })
}

fn gate(name: &str, passed: bool, expected: Value, actual: Value) -> Value {
    json!({
        "name": name,
        "passed": passed,
        "expected": expected,
        "actual": actual,
    })
}

fn failed_case(spec: &Value, message: &str) -> Value {
    json!({
        "id": spec.get("id").cloned().unwrap_or(Value::Null),
        "status": "failed",
        "errors": [message],
        "metrics": {},
        "facts": {},
        "artifacts": {},
        "gates": [],
        "unsupported": [],
    })
}

fn rejection_outcome(codec: &lutaml_rs::lml::ModelCodec, json_text: &str) -> (bool, String) {
    match codec.from_json(json_text) {
        Err(error) => (true, format!("rejected on parse: {error}")),
        Ok(instance) => match codec.validate(&instance) {
            Ok(()) => (false, "accepted".to_string()),
            Err(error) => (true, format!("rejected on validate: {error}")),
        },
    }
}

fn run_lml_case(spec: &Value, scratch_dir: &str) -> Result<Value, String> {
    let lml_path = spec
        .get("lml_path")
        .and_then(|v| v.as_str())
        .ok_or("lml_path required")?;
    let lml_source = fs::read_to_string(lml_path).map_err(|e| format!("read lml: {e}"))?;
    let valid_path = spec
        .get("valid_path")
        .and_then(|v| v.as_str())
        .ok_or("valid_path required")?;
    let valid_text = fs::read_to_string(valid_path).map_err(|e| format!("read valid json: {e}"))?;
    let samples = spec.get("samples").and_then(|v| v.as_u64()).unwrap_or(3) as usize;
    let warmup = spec.get("warmup").and_then(|v| v.as_u64()).unwrap_or(1) as usize;
    let kind = spec.get("kind").and_then(|v| v.as_str()).unwrap_or("lml");

    if kind == "compile" {
        let (rows, runtime) = run_samples(warmup, samples, || LmlRuntime::from_lml(&lml_source));
        let runtime = runtime.map_err(|e| format!("lml compile: {e}"))?;
        let classes: Vec<String> = runtime.model().classes.keys().cloned().collect();
        let gates = vec![gate(
            "classes-present",
            ["Publication", "Author", "Identifier"]
                .iter()
                .all(|name| runtime.model().classes.contains_key(*name)),
            json!(["Publication", "Author", "Identifier"]),
            json!(classes),
        )];
        return Ok(json!({
            "id": spec.get("id").cloned().unwrap_or(Value::Null),
            "status": "ok",
            "metrics": {"samples": rows, "peak_rss_kb": peak_rss_kb()},
            "facts": {},
            "artifacts": {},
            "gates": gates,
            "unsupported": [],
        }));
    }

    let runtime = LmlRuntime::from_lml(&lml_source).map_err(|e| format!("lml compile: {e}"))?;
    let codecs = runtime.codecs().map_err(|e| format!("lml codecs: {e}"))?;
    let codec = codecs
        .get("Publication")
        .ok_or("Publication codec missing")?;
    let id = spec.get("id").cloned().unwrap_or(Value::Null);

    if kind == "json_parse_validate" {
        let (rows, last) = run_samples(warmup, samples, || {
            codec
                .from_json(&valid_text)
                .and_then(|instance| codec.validate(&instance).map(|_| instance))
        });
        let instance = last.map_err(|e| format!("valid json rejected: {e}"))?;
        let output = codec
            .to_json(&instance)
            .map_err(|e| format!("emit facts: {e}"))?;
        let facts = facts_from_json(&output);
        let mut gates = vec![gate("valid-accepted", true, json!(true), json!(true))];
        let mut outcomes = serde_json::Map::new();
        if let Some(invalid) = spec.get("invalid_paths").and_then(|v| v.as_object()) {
            for (name, path) in invalid {
                let path = path.as_str().unwrap_or_default();
                let text = fs::read_to_string(path).map_err(|e| format!("read {path}: {e}"))?;
                let (rejected, detail) = rejection_outcome(codec, &text);
                outcomes.insert(name.clone(), json!({"rejected": rejected, "detail": detail}));
                gates.push(gate(
                    &format!("invalid-{name}-rejected"),
                    rejected,
                    json!(true),
                    json!(detail),
                ));
            }
        }
        return Ok(json!({
            "id": id,
            "status": "ok",
            "metrics": {"samples": rows, "peak_rss_kb": peak_rss_kb()},
            "facts": facts,
            "artifacts": {},
            "gates": gates,
            "unsupported": [],
            "validation_outcomes": outcomes,
        }));
    }

    if kind == "json_roundtrip" {
        let instance = codec
            .from_json(&valid_text)
            .map_err(|e| format!("valid json rejected: {e}"))?;
        let (rows, output) = run_samples(warmup, samples, || codec.to_json(&instance));
        let output = output.map_err(|e| format!("emit json: {e}"))?;
        let out_path = Path::new(scratch_dir).join(format!("{}.out.json", spec_id(spec)));
        fs::write(&out_path, &output).map_err(|e| format!("write output: {e}"))?;
        let facts = facts_from_json(&output);
        let reparsed = codec
            .from_json(&output)
            .map_err(|e| format!("reparse: {e}"))?;
        let reoutput = codec.to_json(&reparsed).map_err(|e| format!("re-emit: {e}"))?;
        let refacts = facts_from_json(&reoutput);
        let gates = vec![gate(
            "json-roundtrip-stable",
            facts == refacts,
            facts.clone(),
            refacts,
        )];
        return Ok(json!({
            "id": id,
            "status": "ok",
            "metrics": {
                "samples": rows,
                "peak_rss_kb": peak_rss_kb(),
                "output_bytes": output.len(),
            },
            "facts": facts,
            "artifacts": {"output_path": out_path.to_string_lossy()},
            "gates": gates,
            "unsupported": [],
        }));
    }

    if kind == "xml_roundtrip" {
        let xml_path = spec
            .get("xml_path")
            .and_then(|v| v.as_str())
            .ok_or("xml_path required")?;
        let xml_text = fs::read_to_string(xml_path).map_err(|e| format!("read xml: {e}"))?;
        let (rows, output) = run_samples(warmup, samples, || {
            codec.from_xml(&xml_text).and_then(|inst| {
                codec.validate(&inst)?;
                codec.to_xml(&inst)
            })
        });
        let output = output.map_err(|e| format!("xml roundtrip: {e}"))?;
        let out_path = Path::new(scratch_dir).join(format!("{}.out.xml", spec_id(spec)));
        fs::write(&out_path, &output).map_err(|e| format!("write output: {e}"))?;
        let instance = codec
            .from_xml(&output)
            .map_err(|e| format!("reparse xml: {e}"))?;
        let facts_json = codec.to_json(&instance).map_err(|e| format!("facts: {e}"))?;
        return Ok(json!({
            "id": id,
            "status": "ok",
            "metrics": {
                "samples": rows,
                "peak_rss_kb": peak_rss_kb(),
                "output_bytes": output.len(),
            },
            "facts": facts_from_json(&facts_json),
            "artifacts": {"output_path": out_path.to_string_lossy()},
            "gates": [gate("xml-output-produced", !output.is_empty(), json!(true), json!(output.len()))],
            "unsupported": [],
        }));
    }

    Err(format!("unknown rust case kind {kind}"))
}

fn spec_id(spec: &Value) -> String {
    spec.get("id")
        .and_then(|v| v.as_str())
        .unwrap_or("case")
        .chars()
        .map(|ch| {
            if ch.is_ascii_alphanumeric() || matches!(ch, '_' | '-' | '.') {
                ch
            } else {
                '_'
            }
        })
        .collect()
}

fn run(job: &Value) -> Result<Value, String> {
    let result_path = job
        .get("result_path")
        .and_then(|v| v.as_str())
        .ok_or("result_path required")?;
    let scratch_dir = job
        .get("scratch_dir")
        .and_then(|v| v.as_str())
        .unwrap_or("/tmp");
    let mut cases = Vec::new();
    if let Some(list) = job.get("cases").and_then(|v| v.as_array()) {
        for spec in list {
            let kind = spec.get("kind").and_then(|v| v.as_str()).unwrap_or("");
            let outcome = match kind {
                "lml" | "compile" | "json_parse_validate" | "json_roundtrip"
                | "xml_roundtrip" => run_lml_case(spec, scratch_dir),
                "capability_probe" => Ok(json!({
                    "id": spec.get("id").cloned().unwrap_or(Value::Null),
                    "status": "unsupported",
                    "skip_reason": "lutaml-rs exposes the LML/portable runtime and codecs; it has no XSD schema importer or generator.",
                    "metrics": {},
                    "facts": {},
                    "artifacts": {},
                    "gates": [],
                    "unsupported": [{
                        "feature": "XSD schema import/generation in LutaML Rust",
                        "status": "unsupported",
                        "reason": "lutaml-rs 0.1.8 has no XSD schema compiler; schema import/generation is Ruby-only.",
                        "evidence": "lutaml_rs::lml modules cover documents, parsing, runtime, codecs, transfer; no XSD module",
                    }],
                })),
                other => Err(format!("unknown rust case kind {other}")),
            };
            cases.push(match outcome {
                Ok(value) => value,
                Err(message) => failed_case(spec, &message),
            });
        }
    }
    let result = json!({
        "worker": "rust_lutaml",
        "tool_version": env!("CARGO_PKG_VERSION"),
        "cases": cases,
    });
    write_result(result_path, &result)?;
    Ok(result)
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let Some(job_path) = args.get(1) else {
        eprintln!("usage: lutaml-bench-worker JOB_JSON");
        std::process::exit(2);
    };
    let job = match read_job(job_path) {
        Ok(job) => job,
        Err(error) => {
            eprintln!("{error}");
            std::process::exit(1);
        }
    };
    if job.get("mode").and_then(|v| v.as_str()) == Some("startup") {
        if let Some(path) = job.get("result_path").and_then(|v| v.as_str()) {
            let value = json!({
                "worker": "rust_lutaml",
                "mode": "startup",
                "load_cpu_ms": 0.0,
                "note": "statically linked binary; startup is process wall time",
            });
            if let Err(error) = write_result(path, &value) {
                eprintln!("{error}");
                std::process::exit(1);
            }
        }
        return;
    }
    if let Err(error) = run(&job) {
        eprintln!("{error}");
        std::process::exit(1);
    }
}

#[allow(dead_code)]
fn _keep_btree_map_import(_: BTreeMap<String, String>) {}
