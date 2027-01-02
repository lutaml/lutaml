//! Ruby bindings for the bounded-memory streaming lanes (`lutaml_rs::stream`).
//!
//! The streaming lanes take records one at a time from a `BufRead` (JSONL),
//! a YAMLS byte slice, or a Ruby IO source, hydrate them through the plan
//! executor, and push them to a sink. This binding exposes:
//!
//! - capability probes (`stream_capabilities`, `stream_refusal_clauses`),
//! - a cooperative `CancelToken`,
//! - `stream_read` (pull records into a Ruby block),
//! - `stream_write` (emit an enumerable of records into a Ruby sink),
//! - `stream_roundtrip` (pipe source to sink without materializing records).
//!
//! Pure-Rust parse/hydrate/emit work runs with the GVL released. Ruby IO is
//! reached through `rb_thread_call_with_gvl` inside the released region: the
//! IO object is pinned with `rb_gc_register_address` for the duration of the
//! call, so GC compaction cannot move it while the GVL is held by another
//! thread. Ruby exceptions raised by IO calls are captured in a pinned slot
//! and re-raised unchanged after the GVL returns.

use std::cell::{Cell, RefCell};
use std::ffi::c_void;
use std::io::{self, BufRead, Read, Write};
use std::rc::Rc;
use std::sync::Arc;
use std::time::Duration;

use lutaml_rs::executor::{Executor, HydratedDocument};
use lutaml_rs::plan::PlanFormat;
use lutaml_rs::stream::jsonl::{jsonl_reader_with_warnings, jsonl_writer};
use lutaml_rs::stream::xml::{
    visit_xml_events as visit_xml_events_lane, xml_event_reader, xml_record_reader,
    xml_record_writer, XmlEmitFraming, XmlEvent, XmlEventReader, XmlEventStats, XmlStreamMetrics,
    XmlStreamSpec, XmlWriteMetrics,
};
use lutaml_rs::stream::yamls::{yamls_reader_with_warnings, yamls_writer};
use lutaml_rs::stream::{self, CancelToken, Flow, RecordStream, StreamError, StreamOptions, StreamStats};
use magnus::error::ErrorType;
use magnus::rb_sys::{AsRawValue, FromRawValue};
use magnus::{
    function, method, prelude::*, r_hash::ForEach, typed_data::Obj, Error, Exception,
    ExceptionClass, Integer, Module, RArray, RClass, RHash, RModule, RString, Ruby, Symbol, Value,
};
use rb_sys::VALUE;

use crate::convert::{ruby_key_to_string, ruby_string, ruby_to_neutral};
use crate::errors::{argument, unsupported_plan_shape};
use crate::plan_api::{execution_error, project_attributes_to_wire, PlanHandle};

/// Default chunk size for incremental Ruby IO reads.
const IO_CHUNK_BYTES: usize = 64 * 1024;

/// Output is flushed to the Ruby sink in chunks of this size (or at the end
/// of the stream) so a long stream does not allocate one Ruby String per
/// record while retained memory stays bounded by one chunk plus one record.
const FLUSH_CHUNK_BYTES: usize = 64 * 1024;

/// Synthetic plan row target that captures record keys outside the mapping
/// for streaming plans built from Ruby models. The extension hands these
/// keys to `Lutaml::Model::Complementable` on hydration and merges them back
/// on emission. Keep in sync with `PlanBuilder::STREAM_UNMAPPED_TARGET` in
/// lib/lutaml/native/plan_builder.rb.
pub(crate) const STREAM_UNMAPPED_TARGET: &str = "__lutaml_native_stream_complement__";

/// Detail reported by the engine when the Ruby IO bridge fails inside the
/// released-GVL region. The original Ruby exception is rooted separately and
/// re-raised by the bridge error path once the GVL returns.
const BRIDGE_MARKER: &str = "lutaml native stream bridge failure";

// ---- Cooperative cancellation ----------------------------------------------

#[magnus::wrap(class = "Lutaml::Native::CancelToken", free_immediately)]
pub(crate) struct CancelTokenHandle {
    token: CancelToken,
}

impl CancelTokenHandle {
    fn is_cancelled(&self) -> bool {
        self.token.is_cancelled()
    }

    fn cancel(ruby: &Ruby, this: &Self) -> Value {
        this.token.cancel();
        ruby.qtrue().as_value()
    }

    fn inspect(&self) -> String {
        format!(
            "#<Lutaml::Native::CancelToken cancelled={}>",
            self.token.is_cancelled()
        )
    }
}

fn cancel_token_new(ruby: &Ruby) -> Obj<CancelTokenHandle> {
    ruby.obj_wrap(CancelTokenHandle {
        token: CancelToken::new(),
    })
}

// ---- GC-pinned Ruby object slots -------------------------------------------

/// A registered `VALUE` slot: GC marks the object and never moves it, so the
/// raw handle stays valid while the GVL is released.
struct PinnedSlot {
    slot: Box<Cell<VALUE>>,
}

impl PinnedSlot {
    fn new() -> Self {
        let slot = Box::new(Cell::new(rb_sys::Qnil as VALUE));
        let this = Self { slot };
        // SAFETY: the Box allocation is stable for the lifetime of `this`;
        // the slot holds Qnil (an immediate, non-GC value) at registration.
        unsafe {
            rb_sys::rb_gc_register_address(this.slot.as_ptr());
        }
        this
    }

    fn set(&self, value: Value) {
        self.slot.set(value.as_raw());
    }

    fn value(&self) -> Value {
        // SAFETY: only values set through `set` (or Qnil) are stored here.
        unsafe { Value::from_raw(self.slot.get()) }
    }

    fn clear(&self) {
        self.slot.set(rb_sys::Qnil as VALUE);
    }
}

impl Drop for PinnedSlot {
    fn drop(&mut self) {
        // SAFETY: the address was registered in `new` and is still unique.
        unsafe {
            rb_sys::rb_gc_unregister_address(self.slot.as_ptr());
        }
    }
}

// ---- GVL helpers ------------------------------------------------------------

/// Run pure-Rust work that does not touch any Ruby `VALUE`.
fn run_without_gvl<F, T>(work: F) -> T
where
    F: FnOnce() -> T,
{
    crate::run_pure(work)
}

/// One-shot Ruby call from inside a released-GVL region. The closure must
/// not return a Ruby object or let a Ruby exception escape: callers root
/// errors in a pinned slot and return pure-Rust values.
fn call_with_gvl<F, T>(work: F) -> T
where
    F: FnOnce() -> T,
{
    struct Holder<F, T> {
        work: Option<F>,
        result: Option<std::thread::Result<T>>,
    }

    unsafe extern "C" fn trampoline<F, T>(data: *mut c_void) -> *mut c_void
    where
        F: FnOnce() -> T,
    {
        let holder = &mut *(data as *mut Holder<F, T>);
        if let Some(work) = holder.work.take() {
            holder.result = Some(std::panic::catch_unwind(std::panic::AssertUnwindSafe(work)));
        }
        std::ptr::null_mut()
    }

    let mut holder = Holder {
        work: Some(work),
        result: None,
    };
    // SAFETY: this runs inside `rb_thread_call_without_gvl`'s callback (from
    // `run_without_gvl`); the trampoline only touches `holder`, which lives
    // for the whole call, and the closure returns no Ruby object.
    unsafe {
        rb_sys::rb_thread_call_with_gvl(
            Some(trampoline::<F, T>),
            (&mut holder as *mut Holder<F, T>).cast(),
        );
    }
    match holder.result {
        Some(Ok(value)) => value,
        Some(Err(payload)) => std::panic::resume_unwind(payload),
        None => panic!("rb_thread_call_with_gvl did not run the pure-Rust work"),
    }
}

type WarningBuffer = Rc<RefCell<Vec<String>>>;
type WarningCallback = Box<dyn FnMut(&str)>;

/// Ruby IO bridge state shared between the enclosing Ruby call and the Rust
/// `BufRead` running inside the released-GVL streaming loop.
struct BridgeState {
    io: PinnedSlot,
    exception: PinnedSlot,
    read_buffer: PinnedSlot,
    read_buffer_ok: Cell<bool>,
    failure: RefCell<Option<String>>,
    gvl_released: Cell<bool>,
}

impl BridgeState {
    fn new(ruby: &Ruby, io: Value) -> Self {
        let state = Self {
            io: PinnedSlot::new(),
            exception: PinnedSlot::new(),
            read_buffer: PinnedSlot::new(),
            read_buffer_ok: Cell::new(true),
            failure: RefCell::new(None),
            gvl_released: Cell::new(false),
        };
        state.io.set(io);
        let buffer = ruby.str_from_slice(&[]);
        let _ = buffer.modify_expand(IO_CHUNK_BYTES);
        state.read_buffer.set(buffer.as_value());
        state
    }

    fn set_failure(&self, message: impl Into<String>) {
        let mut slot = self.failure.borrow_mut();
        if slot.is_none() {
            *slot = Some(message.into());
        }
    }

    /// Root a Ruby error raised by a bridge call while the GVL is held.
    fn root_error(&self, ruby: &Ruby, error: Error) {
        match error.error_type() {
            ErrorType::Exception(exception) => self.exception.set(exception.as_value()),
            ErrorType::Error(class, message) => {
                match class.new_instance((ruby.str_new(message.as_ref()),)) {
                    Ok(exception) => {
                        let exception: Exception = exception;
                        self.exception.set(exception.as_value());
                    }
                    Err(_) => self.set_failure(message.to_string()),
                }
            }
            ErrorType::Jump(_) => {
                self.set_failure("Ruby control flow escaped the stream bridge".to_owned())
            }
        }
    }

    /// Take the rooted Ruby exception, if any, once the GVL is held again.
    fn take_exception(&self, ruby: &Ruby) -> Option<Error> {
        let value = self.exception.value();
        if value.is_nil() {
            return None;
        }
        self.exception.clear();
        match Exception::from_value(value) {
            Some(exception) => Some(Error::from(exception)),
            None => Some(argument(
                ruby,
                "the stream bridge captured a non-exception Ruby error",
            )),
        }
    }

    fn take_failure(&self) -> Option<String> {
        self.failure.borrow_mut().take()
    }

    fn run_with_gvl<T>(&self, work: impl FnOnce() -> T) -> T {
        if self.gvl_released.get() {
            call_with_gvl(work)
        } else {
            work()
        }
    }

    fn read_chunk(&self, chunk_size: usize) -> io::Result<Option<Vec<u8>>> {
        let outcome = self.run_with_gvl(|| {
            // SAFETY: `run_with_gvl` only runs this closure from inside the
            // `rb_thread_call_with_gvl` callback (or while the GVL is held).
            let ruby = unsafe { Ruby::get_unchecked() };
            match read_from_io_reusing(
                &ruby,
                self.io.value(),
                chunk_size,
                self.read_buffer.value(),
                &self.read_buffer_ok,
            ) {
                Ok(chunk) => Ok(chunk),
                Err(error) => {
                    self.root_error(&ruby, error);
                    Err(())
                }
            }
        });
        match outcome {
            Ok(chunk) => Ok(chunk),
            Err(()) => Err(io::Error::other(BRIDGE_MARKER)),
        }
    }
}

// ---- Ruby IO read/write primitives -----------------------------------------

fn string_bytes(ruby: &Ruby, value: Value, label: &str) -> Result<Vec<u8>, Error> {
    let Some(text) = RString::from_value(value) else {
        return Err(argument(
            ruby,
            format!("stream source {label} must return a String"),
        ));
    };
    // SAFETY: the slice is copied into owned Rust bytes while the GVL is held.
    Ok(unsafe { text.as_slice().to_vec() })
}

/// Read up to `chunk_size` bytes from a Ruby IO-like object. `readpartial` is
/// preferred (it returns as soon as data is available); `read` is the
/// fallback for objects that only implement it.
fn read_from_io_reusing(
    ruby: &Ruby,
    io: Value,
    chunk_size: usize,
    buffer: Value,
    reusable: &Cell<bool>,
) -> Result<Option<Vec<u8>>, Error> {
    read_from_io_with(ruby, io, chunk_size, Some(buffer), Some(reusable))
}

fn read_from_io_with(
    ruby: &Ruby,
    io: Value,
    chunk_size: usize,
    outbuf: Option<Value>,
    reusable: Option<&Cell<bool>>,
) -> Result<Option<Vec<u8>>, Error> {
    let chunk_size = chunk_size.max(1);
    let request = ruby.integer_from_u64(chunk_size as u64);
    let outbuf = outbuf.filter(|_| reusable.is_none_or(|flag| flag.get()));
    let readpartial = if let Some(buffer) = outbuf {
        match io.check_funcall::<_, _, Value>("readpartial", (request, buffer)) {
            Some(Err(error)) if error.is_kind_of(ruby.exception_arg_error()) => {
                if let Some(flag) = reusable {
                    flag.set(false);
                }
                io.check_funcall::<_, _, Value>("readpartial", (request,))
            }
            other => other,
        }
    } else {
        io.check_funcall::<_, _, Value>("readpartial", (request,))
    };
    if let Some(result) = readpartial {
        match result {
            Ok(value) => return string_bytes(ruby, value, "readpartial").map(Some),
            Err(error) if error.is_kind_of(ruby.exception_eof_error()) => return Ok(None),
            Err(error) => return Err(error),
        }
    }
    if let Some(result) = io.check_funcall::<_, _, Value>("read", (request,)) {
        return match result? {
            value if value.is_nil() => Ok(None),
            value => string_bytes(ruby, value, "read").map(Some),
        };
    }
    Err(argument(
        ruby,
        "stream source must respond to readpartial or read",
    ))
}

/// A writable Ruby sink with a reusable binary String buffer, so flushing
/// many chunks does not leave one garbage Ruby String per chunk.
struct RubySink {
    io: PinnedSlot,
    buffer: PinnedSlot,
}

impl RubySink {
    fn new(ruby: &Ruby, io: Value) -> Self {
        let io_slot = PinnedSlot::new();
        io_slot.set(io);
        let buffer_slot = PinnedSlot::new();
        let text = ruby.str_from_slice(&[]);
        let _ = text.modify_expand(FLUSH_CHUNK_BYTES);
        buffer_slot.set(text.as_value());
        Self {
            io: io_slot,
            buffer: buffer_slot,
        }
    }

    fn write_all(&self, ruby: &Ruby, bytes: &[u8]) -> Result<(), Error> {
        write_to_sink(ruby, self.io.value(), self.buffer.value(), bytes)
    }
}

fn write_to_sink(ruby: &Ruby, sink: Value, buffer: Value, bytes: &[u8]) -> Result<(), Error> {
    let Some(text) = RString::from_value(buffer) else {
        return Err(argument(ruby, "stream sink buffer must be a String"));
    };
    let mut offset = 0usize;
    while offset < bytes.len() {
        let current = text.len();
        if current > 0 {
            text.drop_bytes(current)?;
        }
        text.cat(&bytes[offset..]);
        let written: Value = sink.funcall("write", (text,))?;
        let Some(integer) = Integer::from_value(written) else {
            return Err(argument(
                ruby,
                "stream sink write must return an Integer byte count",
            ));
        };
        let count = integer
            .to_i64()
            .map_err(|_| argument(ruby, "stream sink write returned an out-of-range count"))?;
        if count <= 0 {
            return Err(argument(ruby, "stream sink write wrote no bytes"));
        }
        offset += count as usize;
    }
    Ok(())
}

/// Read a complete stream source into owned bytes. Ruby Strings are copied;
/// Ruby IO objects are read in chunks. When `max_total_bytes` is set the read
/// stops at `limit + 1` bytes so the engine reports the byte bound without
/// materializing the whole stream.
fn read_source_bytes(
    ruby: &Ruby,
    source: Value,
    max_total_bytes: Option<usize>,
) -> Result<Vec<u8>, Error> {
    if let Some(text) = RString::from_value(source) {
        // SAFETY: the slice is copied into owned Rust bytes while GVL is held.
        return Ok(unsafe { text.as_slice().to_vec() });
    }
    let mut bytes = Vec::new();
    let outbuf = ruby.str_from_slice(&[]);
    let _ = outbuf.modify_expand(IO_CHUNK_BYTES);
    let reusable = Cell::new(true);
    loop {
        if let Some(limit) = max_total_bytes {
            if bytes.len() > limit {
                break;
            }
        }
        let chunk =
            match read_from_io_reusing(ruby, source, IO_CHUNK_BYTES, outbuf.as_value(), &reusable)?
            {
                Some(chunk) => chunk,
                None => break,
            };
        if chunk.is_empty() {
            break;
        }
        bytes.extend_from_slice(&chunk);
        if let Some(limit) = max_total_bytes {
            if bytes.len() > limit {
                bytes.truncate(limit.saturating_add(1));
                break;
            }
        }
    }
    Ok(bytes)
}

// ---- Ruby IO backed BufRead -------------------------------------------------

/// A `BufRead` over a Ruby IO object. Its `fill_buf` reaches Ruby through the
/// bridge's one-shot GVL reacquisition, so engine `next_record` runs with the
/// GVL released.
struct RubyIoBufRead {
    bridge: Rc<BridgeState>,
    buffer: Vec<u8>,
    position: usize,
    eof: bool,
}

impl RubyIoBufRead {
    fn new(bridge: Rc<BridgeState>) -> Self {
        Self {
            bridge,
            buffer: Vec::new(),
            position: 0,
            eof: false,
        }
    }

    fn ensure_buffer(&mut self) -> io::Result<()> {
        if self.position < self.buffer.len() || self.eof {
            return Ok(());
        }
        self.buffer.clear();
        self.position = 0;
        match self.bridge.read_chunk(IO_CHUNK_BYTES)? {
            Some(chunk) if !chunk.is_empty() => {
                self.buffer = chunk;
                Ok(())
            }
            Some(_) | None => {
                self.eof = true;
                Ok(())
            }
        }
    }
}

impl Read for RubyIoBufRead {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        if buf.is_empty() {
            return Ok(0);
        }
        self.ensure_buffer()?;
        let available = &self.buffer[self.position..];
        let count = available.len().min(buf.len());
        buf[..count].copy_from_slice(&available[..count]);
        self.position += count;
        Ok(count)
    }
}

impl BufRead for RubyIoBufRead {
    fn fill_buf(&mut self) -> io::Result<&[u8]> {
        self.ensure_buffer()?;
        Ok(&self.buffer[self.position..])
    }

    fn consume(&mut self, amount: usize) {
        self.position = (self.position + amount).min(self.buffer.len());
    }
}

// ---- Writer sink buffer -----------------------------------------------------

/// In-memory write sink drained to the Ruby sink after each record. The
/// engine writer therefore performs only pure-Rust work while the GVL is
/// released.
#[derive(Clone)]
struct SharedBuffer {
    bytes: Rc<RefCell<Vec<u8>>>,
}

impl SharedBuffer {
    fn new() -> Self {
        Self {
            bytes: Rc::new(RefCell::new(Vec::new())),
        }
    }

    fn take(&self) -> Vec<u8> {
        std::mem::take(&mut *self.bytes.borrow_mut())
    }

    fn is_empty(&self) -> bool {
        self.bytes.borrow().is_empty()
    }

    fn len(&self) -> usize {
        self.bytes.borrow().len()
    }
}

impl Write for SharedBuffer {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        self.bytes.borrow_mut().extend_from_slice(buf);
        Ok(buf.len())
    }

    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

fn flush_buffer(ruby: &Ruby, sink: &RubySink, out: &SharedBuffer) -> Result<(), Error> {
    flush_buffer_maybe(ruby, sink, out, true)
}

fn flush_buffer_maybe(
    ruby: &Ruby,
    sink: &RubySink,
    out: &SharedBuffer,
    force: bool,
) -> Result<(), Error> {
    if out.is_empty() {
        return Ok(());
    }
    if !force && out.len() < FLUSH_CHUNK_BYTES {
        return Ok(());
    }
    let bytes = out.take();
    sink.write_all(ruby, &bytes)
}

// ---- Options parsing --------------------------------------------------------

struct StreamArgs {
    options: StreamOptions,
    model_class: Option<Value>,
    register: Option<String>,
    on_warning: Option<Value>,
}

fn non_negative_usize(ruby: &Ruby, value: Value, name: &str) -> Result<usize, Error> {
    let Some(integer) = Integer::from_value(value) else {
        return Err(argument(
            ruby,
            format!("{name} must be a non-negative Integer"),
        ));
    };
    let number = integer
        .to_i64()
        .map_err(|_| argument(ruby, format!("{name} is out of range")))?;
    if number < 0 {
        return Err(argument(
            ruby,
            format!("{name} must be a non-negative Integer"),
        ));
    }
    usize::try_from(number).map_err(|_| argument(ruby, format!("{name} is out of range")))
}

fn non_negative_u64(ruby: &Ruby, value: Value, name: &str) -> Result<u64, Error> {
    let Some(integer) = Integer::from_value(value) else {
        return Err(argument(
            ruby,
            format!("{name} must be a non-negative Integer"),
        ));
    };
    let number = integer
        .to_i64()
        .map_err(|_| argument(ruby, format!("{name} is out of range")))?;
    if number < 0 {
        return Err(argument(
            ruby,
            format!("{name} must be a non-negative Integer"),
        ));
    }
    Ok(number as u64)
}

fn parse_options(ruby: &Ruby, value: Value, allow_model: bool) -> Result<StreamArgs, Error> {
    let mut parsed = StreamArgs {
        options: StreamOptions::default(),
        model_class: None,
        register: None,
        on_warning: None,
    };
    if value.is_nil() {
        return Ok(parsed);
    }
    let Some(hash) = RHash::from_value(value) else {
        return Err(argument(ruby, "stream options must be a Hash or nil"));
    };
    let mut max_duration_ms: Option<u64> = None;
    hash.foreach(|key: Value, item: Value| -> Result<ForEach, Error> {
        let name = ruby_key_to_string(ruby, key)?;
        match name.as_str() {
            "max_record_bytes" => {
                parsed.options.max_record_bytes =
                    Some(non_negative_usize(ruby, item, "max_record_bytes")?);
            }
            "max_records" => {
                parsed.options.max_records = Some(non_negative_usize(ruby, item, "max_records")?);
            }
            "max_total_bytes" => {
                parsed.options.max_total_bytes =
                    Some(non_negative_usize(ruby, item, "max_total_bytes")?);
            }
            "max_duration_ms" => {
                max_duration_ms = Some(non_negative_u64(ruby, item, "max_duration_ms")?);
            }
            "cancel" => {
                if !item.is_nil() {
                    let token = Obj::<CancelTokenHandle>::try_convert(item)?;
                    parsed.options.cancel = Some(token.token.clone());
                }
            }
            "model" | "model_class" => {
                if !allow_model {
                    return Err(argument(ruby, format!("unknown stream option {name:?}")));
                }
                if item.is_nil() {
                    parsed.model_class = None;
                } else {
                    if RClass::try_convert(item).is_err() {
                        return Err(argument(ruby, "model must be a Class"));
                    }
                    parsed.model_class = Some(item);
                }
            }
            "register" => {
                if !allow_model {
                    return Err(argument(ruby, format!("unknown stream option {name:?}")));
                }
                parsed.register = if item.is_nil() {
                    None
                } else {
                    Some(ruby_string(ruby, item, "register")?)
                };
            }
            "on_warning" => {
                if item.is_nil() {
                    parsed.on_warning = None;
                } else if item.respond_to("call", false)? {
                    parsed.on_warning = Some(item);
                } else {
                    return Err(argument(ruby, "on_warning must respond to call"));
                }
            }
            other => {
                return Err(argument(ruby, format!("unknown stream option {other:?}")));
            }
        }
        Ok(ForEach::Continue)
    })?;
    if let Some(value) = max_duration_ms {
        parsed.options.max_duration = Some(Duration::from_millis(value));
    }
    Ok(parsed)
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

// ---- Capability probes ------------------------------------------------------

fn format_symbol(ruby: &Ruby, format: PlanFormat) -> Symbol {
    ruby.to_symbol(format.as_str())
}

pub(crate) fn stream_capabilities(ruby: &Ruby) -> Result<RArray, Error> {
    let capabilities = stream::capabilities();
    let array = ruby.ary_new_capa(capabilities.len());
    for capability in capabilities {
        let hash = ruby.hash_new();
        hash.aset(
            ruby.to_symbol("format"),
            format_symbol(ruby, capability.format),
        )?;
        match capability.lane {
            Some(lane) => hash.aset(ruby.to_symbol("lane"), ruby.to_symbol(lane))?,
            None => hash.aset(ruby.to_symbol("lane"), ruby.qnil())?,
        }
        hash.aset(ruby.to_symbol("available"), capability.available)?;
        hash.aset(ruby.to_symbol("shape"), ruby.str_new(capability.shape))?;
        match capability.refused_clause {
            Some(clause) => hash.aset(ruby.to_symbol("refused_clause"), ruby.str_new(clause))?,
            None => hash.aset(ruby.to_symbol("refused_clause"), ruby.qnil())?,
        }
        array.push(hash)?;
    }
    Ok(array)
}

pub(crate) fn stream_refusal_clauses(ruby: &Ruby) -> Result<RArray, Error> {
    let clauses = stream::refusal_clauses();
    let array = ruby.ary_new_capa(clauses.len());
    for clause in clauses {
        let hash = ruby.hash_new();
        hash.aset(ruby.to_symbol("id"), ruby.str_new(clause.id))?;
        hash.aset(ruby.to_symbol("message"), ruby.str_new(clause.message))?;
        array.push(hash)?;
    }
    Ok(array)
}

// ---- Error mapping ----------------------------------------------------------

fn exception_class(ruby: &Ruby, name: &str) -> Option<ExceptionClass> {
    crate::errors::native_module(ruby)
        .ok()?
        .const_get::<_, ExceptionClass>(name)
        .ok()
}

fn stream_exception_error(
    ruby: &Ruby,
    class_name: &str,
    message: &str,
    key: &str,
    value: &str,
) -> Error {
    let Some(class) = exception_class(ruby, class_name) else {
        return Error::new(ruby.exception_runtime_error(), message.to_owned());
    };
    let exception: Exception = match class.new_instance((ruby.str_new(message),)) {
        Ok(exception) => exception,
        Err(other) => return other,
    };
    if !key.is_empty() {
        let object = exception.as_value();
        let _: Result<Value, Error> = object.funcall(
            "instance_variable_set",
            (
                ruby.to_symbol(format!("@{key}")),
                ruby.str_new(value).as_value(),
            ),
        );
    }
    Error::from(exception)
}

fn stream_error_to_ruby(ruby: &Ruby, error: StreamError) -> Error {
    let refusal = error.refusal_clause_id().map(str::to_owned);
    let contract = error.to_contract_error();
    let rule = contract.rule.clone();
    let detail = contract.detail.clone();
    let display = error.to_string();
    match error {
        StreamError::Execution(inner) => execution_error(ruby, &inner),
        StreamError::Refused { .. } | StreamError::LaneUnavailable { .. } => {
            let message = detail.unwrap_or(display);
            let clause = refusal
                .or(rule)
                .unwrap_or_else(|| "stream.full-tree-required".to_owned());
            stream_exception_error(ruby, "StreamRefusalError", &message, "clause", &clause)
        }
        StreamError::Cancelled => stream_exception_error(
            ruby,
            "StreamCancelledError",
            &display,
            "rule",
            rule.as_deref().unwrap_or("stream.cancelled"),
        ),
        StreamError::RecordTooLarge { .. }
        | StreamError::RecordLimit { .. }
        | StreamError::ByteLimit { .. }
        | StreamError::TimeLimit { .. } => stream_exception_error(
            ruby,
            "StreamBoundsError",
            &display,
            "rule",
            rule.as_deref().unwrap_or(""),
        ),
        other => stream_exception_error(
            ruby,
            "StreamInputError",
            &other.to_string(),
            "rule",
            rule.as_deref().unwrap_or(""),
        ),
    }
}

fn stream_error_ivar(ruby: &Ruby, this: Value, name: &str) -> Result<Value, Error> {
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

fn stream_error_clause(ruby: &Ruby, this: Value) -> Result<Value, Error> {
    stream_error_ivar(ruby, this, "clause")
}

fn stream_error_rule(ruby: &Ruby, this: Value) -> Result<Value, Error> {
    stream_error_ivar(ruby, this, "rule")
}

/// Validate that a plan format has a streaming shape compiled into this
/// binding and return the engine's refusal (with its named clause) otherwise.
fn ensure_stream_format(ruby: &Ruby, format: PlanFormat) -> Result<(), Error> {
    match stream::require_stream_format(format) {
        Ok(
            stream::StreamFormat::Jsonl
            | stream::StreamFormat::Yamls
            | stream::StreamFormat::Xml,
        ) => Ok(()),
        Err(error) => Err(stream_error_to_ruby(ruby, error)),
    }
}

/// Derive the XML record shape from the registered XML plan: the plan's root
/// element (the repeated record element inside the wrapper document) and its
/// declared root namespace.
fn xml_stream_spec(ruby: &Ruby, entry: &crate::plan_api::PlanEntry) -> Result<XmlStreamSpec, Error> {
    XmlStreamSpec::from_plan(&entry.graph, &entry.root_plan_id)
        .map_err(|error| stream_error_to_ruby(ruby, error))
}

fn error_from_bridge(ruby: &Ruby, bridge: Option<&BridgeState>) -> Option<Error> {
    let bridge = bridge?;
    if let Some(error) = bridge.take_exception(ruby) {
        return Some(error);
    }
    bridge.take_failure().map(|message| {
        stream_exception_error(
            ruby,
            "StreamInputError",
            &format!("stream bridge failure: {message}"),
            "rule",
            "",
        )
    })
}

// ---- Stats and record conversion -------------------------------------------

fn stats_to_ruby(ruby: &Ruby, stats: &StreamStats, stopped: bool) -> Result<RHash, Error> {
    let hash = ruby.hash_new();
    hash.aset(
        ruby.to_symbol("records"),
        ruby.integer_from_u64(stats.records as u64),
    )?;
    hash.aset(
        ruby.to_symbol("skipped"),
        ruby.integer_from_u64(stats.skipped as u64),
    )?;
    hash.aset(
        ruby.to_symbol("input_bytes"),
        ruby.integer_from_u64(stats.input_bytes as u64),
    )?;
    hash.aset(
        ruby.to_symbol("output_bytes"),
        ruby.integer_from_u64(stats.output_bytes as u64),
    )?;
    hash.aset(
        ruby.to_symbol("peak_record_bytes"),
        ruby.integer_from_u64(stats.peak_record_bytes as u64),
    )?;
    hash.aset(
        ruby.to_symbol("elapsed_ms"),
        ruby.integer_from_u64(stats.elapsed_ms),
    )?;
    hash.aset(
        ruby.to_symbol("stopped"),
        if stopped || stats.stopped {
            ruby.qtrue().as_value()
        } else {
            ruby.qfalse().as_value()
        },
    )?;
    Ok(hash)
}

fn xml_stream_metrics_to_ruby(ruby: &Ruby, metrics: &XmlStreamMetrics) -> Result<RHash, Error> {
    let hash = ruby.hash_new();
    for (name, value) in [
        ("events", metrics.events),
        ("elements", metrics.elements),
        ("records_hydrated", metrics.records_hydrated),
        ("records_delivered", metrics.records_delivered),
        ("input_bytes", metrics.input_bytes),
        ("peak_record_bytes", metrics.peak_record_bytes),
    ] {
        hash.aset(
            ruby.to_symbol(name),
            ruby.integer_from_u64(value as u64),
        )?;
    }
    hash.aset(
        ruby.to_symbol("hydrate_nanos"),
        ruby.integer_from_u64(metrics.hydrate_nanos),
    )?;
    hash.aset(
        ruby.to_symbol("elapsed_nanos"),
        ruby.integer_from_u64(metrics.elapsed_nanos),
    )?;
    Ok(hash)
}

fn xml_write_metrics_to_ruby(ruby: &Ruby, metrics: &XmlWriteMetrics) -> Result<RHash, Error> {
    let hash = ruby.hash_new();
    hash.aset(
        ruby.to_symbol("records"),
        ruby.integer_from_u64(metrics.records as u64),
    )?;
    hash.aset(
        ruby.to_symbol("output_bytes"),
        ruby.integer_from_u64(metrics.output_bytes as u64),
    )?;
    hash.aset(
        ruby.to_symbol("emit_nanos"),
        ruby.integer_from_u64(metrics.emit_nanos),
    )?;
    hash.aset(
        ruby.to_symbol("serialize_nanos"),
        ruby.integer_from_u64(metrics.serialize_nanos),
    )?;
    hash.aset(
        ruby.to_symbol("elapsed_nanos"),
        ruby.integer_from_u64(metrics.elapsed_nanos),
    )?;
    Ok(hash)
}

fn attach_metrics(ruby: &Ruby, stats: RHash, metrics: RHash) -> Result<RHash, Error> {
    stats.aset(ruby.to_symbol("metrics"), metrics)?;
    Ok(stats)
}

fn event_to_ruby(ruby: &Ruby, event: XmlEvent) -> Result<Value, Error> {
    let hash = ruby.hash_new();
    match event {
        XmlEvent::StartDocument => {
            hash.aset(
                ruby.to_symbol("type"),
                ruby.to_symbol("start_document"),
            )?;
        }
        XmlEvent::EndDocument => {
            hash.aset(ruby.to_symbol("type"), ruby.to_symbol("end_document"))?;
        }
        XmlEvent::StartElement {
            name,
            attributes,
            namespaces,
        } => {
            hash.aset(ruby.to_symbol("type"), ruby.to_symbol("start_element"))?;
            hash.aset(ruby.to_symbol("name"), ruby.str_new(&name))?;
            let attrs = ruby.hash_new();
            for (attr_name, value) in attributes {
                attrs.aset(ruby.str_new(&attr_name), ruby.str_new(&value))?;
            }
            hash.aset(ruby.to_symbol("attributes"), attrs)?;
            let declared = ruby.ary_new_capa(namespaces.len());
            for declaration in namespaces {
                let entry = ruby.hash_new();
                match declaration.prefix {
                    Some(prefix) => entry.aset(ruby.to_symbol("prefix"), ruby.str_new(&prefix))?,
                    None => entry.aset(ruby.to_symbol("prefix"), ruby.qnil())?,
                }
                entry.aset(ruby.to_symbol("uri"), ruby.str_new(&declaration.uri))?;
                declared.push(entry)?;
            }
            hash.aset(ruby.to_symbol("namespaces"), declared)?;
        }
        XmlEvent::EndElement { name } => {
            hash.aset(ruby.to_symbol("type"), ruby.to_symbol("end_element"))?;
            hash.aset(ruby.to_symbol("name"), ruby.str_new(&name))?;
        }
        XmlEvent::Text(text) => {
            hash.aset(ruby.to_symbol("type"), ruby.to_symbol("text"))?;
            hash.aset(ruby.to_symbol("text"), ruby.str_new(&text))?;
        }
        XmlEvent::CData(text) => {
            hash.aset(ruby.to_symbol("type"), ruby.to_symbol("cdata"))?;
            hash.aset(ruby.to_symbol("text"), ruby.str_new(&text))?;
        }
        XmlEvent::Comment(text) => {
            hash.aset(ruby.to_symbol("type"), ruby.to_symbol("comment"))?;
            hash.aset(ruby.to_symbol("text"), ruby.str_new(&text))?;
        }
        XmlEvent::ProcessingInstruction { target, data } => {
            hash.aset(
                ruby.to_symbol("type"),
                ruby.to_symbol("processing_instruction"),
            )?;
            hash.aset(ruby.to_symbol("target"), ruby.str_new(&target))?;
            hash.aset(ruby.to_symbol("data"), ruby.str_new(&data))?;
        }
    }
    Ok(hash.as_value())
}

fn event_stats_to_ruby(
    ruby: &Ruby,
    stats: &XmlEventStats,
    stopped: bool,
) -> Result<RHash, Error> {
    let hash = ruby.hash_new();
    for (name, value) in [
        ("events", stats.events),
        ("start_elements", stats.start_elements),
        ("end_elements", stats.end_elements),
        ("text_events", stats.text_events),
        ("cdata_events", stats.cdata_events),
        ("comment_events", stats.comment_events),
        (
            "processing_instruction_events",
            stats.processing_instruction_events,
        ),
        ("input_bytes", stats.input_bytes),
        ("chunks", stats.chunks),
        ("max_depth", stats.max_depth),
        ("peak_event_bytes", stats.peak_event_bytes),
    ] {
        hash.aset(
            ruby.to_symbol(name),
            ruby.integer_from_u64(value as u64),
        )?;
    }
    hash.aset(
        ruby.to_symbol("elapsed_ms"),
        ruby.integer_from_u64(stats.elapsed_ms),
    )?;
    hash.aset(
        ruby.to_symbol("stopped"),
        if stopped || stats.stopped {
            ruby.qtrue().as_value()
        } else {
            ruby.qfalse().as_value()
        },
    )?;
    Ok(hash)
}

struct DriveConfig {
    model_class: Option<Value>,
    register: Option<String>,
}

fn drain_warnings(
    ruby: &Ruby,
    warnings: &WarningBuffer,
    slot: Option<&PinnedSlot>,
) -> Result<(), Error> {
    let messages: Vec<String> = std::mem::take(&mut *warnings.borrow_mut());
    if let Some(slot) = slot {
        let callback = slot.value();
        for message in messages {
            let _: Value = callback.funcall("call", (ruby.str_new(&message),))?;
        }
    }
    Ok(())
}

fn read_next<S: RecordStream>(
    stream: &mut S,
    bridge: Option<&BridgeState>,
) -> Option<Result<HydratedDocument, StreamError>> {
    match bridge {
        Some(bridge) => {
            bridge.gvl_released.set(true);
            let result = run_without_gvl(|| stream.next_record());
            bridge.gvl_released.set(false);
            result
        }
        None => run_without_gvl(|| stream.next_record()),
    }
}

fn drive_record_stream<S: RecordStream>(
    ruby: &Ruby,
    entry: &crate::plan_api::PlanEntry,
    config: &DriveConfig,
    warnings: &WarningBuffer,
    warning_slot: Option<&PinnedSlot>,
    bridge: Option<&BridgeState>,
    stream: &mut S,
) -> Result<RHash, Error> {
    let mut stopped = false;
    loop {
        let next = read_next(stream, bridge);
        if let Some(error) = error_from_bridge(ruby, bridge) {
            drain_warnings(ruby, warnings, warning_slot)?;
            return Err(error);
        }
        match next {
            None => break,
            Some(Err(error)) => {
                drain_warnings(ruby, warnings, warning_slot)?;
                return Err(stream_error_to_ruby(ruby, error));
            }
            Some(Ok(document)) => {
                drain_warnings(ruby, warnings, warning_slot)?;
                let record = convert_record(ruby, entry, document, config)?;
                let feedback: Value = ruby.yield_value(record)?;
                if feedback.equal(ruby.to_symbol("stop"))? {
                    stopped = true;
                    break;
                }
            }
        }
    }
    drain_warnings(ruby, warnings, warning_slot)?;
    let mut stats = stream.stats();
    if stopped {
        stats.stopped = true;
    }
    stats_to_ruby(ruby, &stats, stats.stopped)
}

fn convert_record(
    ruby: &Ruby,
    entry: &crate::plan_api::PlanEntry,
    document: HydratedDocument,
    config: &DriveConfig,
) -> Result<Value, Error> {
    if let Some(model_class) = config.model_class {
        crate::host::hydrate_models(
            ruby,
            entry,
            &document,
            model_class,
            config.register.as_deref(),
            None,
        )
    } else {
        Ok(crate::plan_api::wrap_model_value(ruby, Arc::new(document)).as_value())
    }
}

// ---- Reading -----------------------------------------------------------------

fn make_warnings() -> (WarningBuffer, WarningCallback) {
    let warnings = Rc::new(RefCell::new(Vec::new()));
    let sink = Rc::clone(&warnings);
    let warn: Box<dyn FnMut(&str)> = Box::new(move |message: &str| {
        sink.borrow_mut().push(message.to_owned());
    });
    (warnings, warn)
}

fn pinned_warning_slot(parsed: &StreamArgs) -> Option<PinnedSlot> {
    parsed.on_warning.map(|callback| {
        let slot = PinnedSlot::new();
        slot.set(callback);
        slot
    })
}

pub(crate) fn stream_read(ruby: &Ruby, args: &[Value]) -> Result<RHash, Error> {
    check_arity(ruby, args, 2, 3, "stream_read")?;
    if !ruby.block_given() {
        return Err(argument(ruby, "stream_read requires a block"));
    }
    let handle = Obj::<PlanHandle>::try_convert(args[0])?;
    let source = args[1];
    let options_value = args
        .get(2)
        .copied()
        .unwrap_or_else(|| ruby.qnil().as_value());
    let parsed = parse_options(ruby, options_value, true)?;
    let format = handle.entry.key.format;
    ensure_stream_format(ruby, format)?;
    let warning_slot = pinned_warning_slot(&parsed);
    let entry = Arc::clone(&handle.entry);
    let executor = Executor::new();
    let config = DriveConfig {
        model_class: parsed.model_class,
        register: parsed.register.clone(),
    };
    match format {
        PlanFormat::Jsonl => {
            if let Some(text) = RString::from_value(source) {
                // SAFETY: the slice is copied while the GVL is held.
                let bytes = unsafe { text.as_slice().to_vec() };
                let (warnings, mut warn) = make_warnings();
                let mut reader = jsonl_reader_with_warnings(
                    &executor,
                    &entry.graph,
                    &entry.root_plan_id,
                    io::Cursor::new(bytes),
                    parsed.options.clone(),
                    warn.as_mut(),
                )
                .map_err(|error| stream_error_to_ruby(ruby, error))?;
                drive_record_stream(
                    ruby,
                    &entry,
                    &config,
                    &warnings,
                    warning_slot.as_ref(),
                    None,
                    &mut reader,
                )
            } else {
                let bridge = Rc::new(BridgeState::new(ruby, source));
                let (warnings, mut warn) = make_warnings();
                let source_reader = RubyIoBufRead::new(Rc::clone(&bridge));
                let mut reader = jsonl_reader_with_warnings(
                    &executor,
                    &entry.graph,
                    &entry.root_plan_id,
                    source_reader,
                    parsed.options.clone(),
                    warn.as_mut(),
                )
                .map_err(|error| stream_error_to_ruby(ruby, error))?;
                drive_record_stream(
                    ruby,
                    &entry,
                    &config,
                    &warnings,
                    warning_slot.as_ref(),
                    Some(bridge.as_ref()),
                    &mut reader,
                )
            }
        }
        PlanFormat::Yamls => {
            let input = read_source_bytes(ruby, source, parsed.options.max_total_bytes)?;
            let (warnings, mut warn) = make_warnings();
            let mut reader = yamls_reader_with_warnings(
                &executor,
                &entry.graph,
                &entry.root_plan_id,
                &input,
                parsed.options.clone(),
                warn.as_mut(),
            )
            .map_err(|error| stream_error_to_ruby(ruby, error))?;
            drive_record_stream(
                ruby,
                &entry,
                &config,
                &warnings,
                warning_slot.as_ref(),
                None,
                &mut reader,
            )
        }
        PlanFormat::Xml => {
            let spec = xml_stream_spec(ruby, &entry)?;
            if let Some(text) = RString::from_value(source) {
                // SAFETY: the slice is copied while the GVL is held.
                let bytes = unsafe { text.as_slice().to_vec() };
                let (warnings, _warn) = make_warnings();
                let mut reader = xml_record_reader(
                    &executor,
                    &entry.graph,
                    &spec,
                    io::Cursor::new(bytes),
                    parsed.options.clone(),
                )
                .map_err(|error| stream_error_to_ruby(ruby, error))?;
                let stats = drive_record_stream(
                    ruby,
                    &entry,
                    &config,
                    &warnings,
                    warning_slot.as_ref(),
                    None,
                    &mut reader,
                )?;
                let metrics = xml_stream_metrics_to_ruby(ruby, &reader.metrics())?;
                drop(reader);
                attach_metrics(ruby, stats, metrics)
            } else {
                let bridge = Rc::new(BridgeState::new(ruby, source));
                let (warnings, _warn) = make_warnings();
                let source_reader = RubyIoBufRead::new(Rc::clone(&bridge));
                let mut reader = xml_record_reader(
                    &executor,
                    &entry.graph,
                    &spec,
                    source_reader,
                    parsed.options.clone(),
                )
                .map_err(|error| stream_error_to_ruby(ruby, error))?;
                let stats = drive_record_stream(
                    ruby,
                    &entry,
                    &config,
                    &warnings,
                    warning_slot.as_ref(),
                    Some(bridge.as_ref()),
                    &mut reader,
                )?;
                let metrics = xml_stream_metrics_to_ruby(ruby, &reader.metrics())?;
                drop(reader);
                attach_metrics(ruby, stats, metrics)
            }
        }
        _ => Err(unsupported_plan_shape(
            ruby,
            "streaming is supported for jsonl, yamls and xml plans",
        )),
    }
}

// ---- Writing -----------------------------------------------------------------

enum RecordSource {
    Array { array: RArray, index: usize },
    Enumerator { iterator: Value },
}

impl RecordSource {
    fn new(ruby: &Ruby, records: Value) -> Result<Self, Error> {
        if let Some(array) = RArray::from_value(records) {
            return Ok(Self::Array { array, index: 0 });
        }
        let Some(result) = records.check_funcall::<_, _, Value>("to_enum", ()) else {
            return Err(argument(
                ruby,
                "stream records must be an Array or Enumerable",
            ));
        };
        Ok(Self::Enumerator { iterator: result? })
    }

    fn next(&mut self, ruby: &Ruby) -> Result<Option<Value>, Error> {
        match self {
            Self::Array { array, index } => {
                if *index >= array.len() {
                    return Ok(None);
                }
                let value: Value = array.entry(*index as isize)?;
                *index += 1;
                Ok(Some(value))
            }
            Self::Enumerator { iterator } => match iterator.funcall::<_, _, Value>("next", ()) {
                Ok(value) => Ok(Some(value)),
                Err(error) if error.is_kind_of(ruby.exception_stop_iteration()) => Ok(None),
                Err(error) => Err(error),
            },
        }
    }
}

enum WriteFailure {
    Stream(StreamError),
    Ruby(Error),
}

fn model_wire_format(format: PlanFormat) -> PlanFormat {
    match format {
        PlanFormat::Jsonl => PlanFormat::Json,
        PlanFormat::Yamls => PlanFormat::Yaml,
        other => other,
    }
}

fn build_record_document(
    ruby: &Ruby,
    entry: &crate::plan_api::PlanEntry,
    format: PlanFormat,
    executor: &Executor,
    record: Value,
) -> Result<HydratedDocument, Error> {
    if format == PlanFormat::Xml {
        if crate::host::is_model_instance(ruby, record) {
            return crate::host::build_xml_model_document(ruby, entry, record);
        }
        if let Some((document, node)) = crate::plan_api::model_value_document(record) {
            if node != document.root {
                return Err(argument(
                    ruby,
                    "xml stream emission expects a root ModelValue record",
                ));
            }
            let root_plan = document.node(document.root).plan_id.clone();
            if root_plan != entry.root_plan_id {
                return Err(argument(
                    ruby,
                    format!(
                        "xml stream record plan {root_plan:?} does not match the registered plan {:?}",
                        entry.root_plan_id
                    ),
                ));
            }
            return Ok((*document).clone());
        }
        return Err(argument(
            ruby,
            "xml stream emission expects Lutaml::Model::Serialize instances or Lutaml::Native::ModelValue records",
        ));
    }
    if crate::host::is_model_instance(ruby, record) {
        crate::host::stream_model_document(ruby, entry, record, model_wire_format(format))
    } else {
        let neutral = ruby_to_neutral(ruby, record)?;
        let wire = run_without_gvl(|| {
            project_attributes_to_wire(&entry.graph, &entry.root_plan_id, &neutral)
        })
        .map_err(|error| match error {
            crate::plan_api::ProjectionError::InvalidInput(message) => argument(ruby, message),
            crate::plan_api::ProjectionError::UnsupportedShape(message) => {
                unsupported_plan_shape(ruby, message)
            }
        })?;
        run_without_gvl(|| executor.hydrate(&entry.graph, &entry.root_plan_id, &wire))
            .map_err(|error| execution_error(ruby, &error))
    }
}

#[allow(clippy::too_many_arguments)]
fn write_records<F>(
    ruby: &Ruby,
    entry: &crate::plan_api::PlanEntry,
    format: PlanFormat,
    executor: &Executor,
    sink: &RubySink,
    out: &SharedBuffer,
    records: Value,
    mut write_document: F,
) -> Result<usize, WriteFailure>
where
    F: FnMut(&HydratedDocument) -> Result<(), WriteFailure>,
{
    let mut source = RecordSource::new(ruby, records).map_err(WriteFailure::Ruby)?;
    let mut written = 0usize;
    while let Some(record) = source.next(ruby).map_err(WriteFailure::Ruby)? {
        let document = build_record_document(ruby, entry, format, executor, record)
            .map_err(WriteFailure::Ruby)?;
        write_document(&document)?;
        flush_buffer_maybe(ruby, sink, out, false).map_err(WriteFailure::Ruby)?;
        written += 1;
    }
    Ok(written)
}

fn map_write_failure(ruby: &Ruby, failure: WriteFailure) -> Error {
    match failure {
        WriteFailure::Ruby(error) => error,
        WriteFailure::Stream(error) => stream_error_to_ruby(ruby, error),
    }
}

pub(crate) fn stream_write(ruby: &Ruby, args: &[Value]) -> Result<RHash, Error> {
    check_arity(ruby, args, 3, 4, "stream_write")?;
    let handle = Obj::<PlanHandle>::try_convert(args[0])?;
    let records = args[1];
    let sink = args[2];
    let options_value = args
        .get(3)
        .copied()
        .unwrap_or_else(|| ruby.qnil().as_value());
    let parsed = parse_options(ruby, options_value, false)?;
    let format = handle.entry.key.format;
    ensure_stream_format(ruby, format)?;
    let entry = Arc::clone(&handle.entry);
    let executor = Executor::new();
    let sink_bridge = RubySink::new(ruby, sink);
    let out = SharedBuffer::new();
    match format {
        PlanFormat::Jsonl => {
            let mut writer = jsonl_writer(
                &executor,
                &entry.graph,
                &entry.root_plan_id,
                out.clone(),
                parsed.options.clone(),
            )
            .map_err(|error| stream_error_to_ruby(ruby, error))?;
            write_records(
                ruby,
                &entry,
                PlanFormat::Jsonl,
                &executor,
                &sink_bridge,
                &out,
                records,
                |document| match run_without_gvl(|| writer.write_record(document)) {
                    Ok(()) => Ok(()),
                    Err(error) => Err(WriteFailure::Stream(error)),
                },
            )
            .map_err(|failure| {
                let flush = flush_buffer(ruby, &sink_bridge, &out);
                match flush {
                    Ok(()) => map_write_failure(ruby, failure),
                    Err(error) => error,
                }
            })?;
            flush_buffer(ruby, &sink_bridge, &out)?;
            let stats = run_without_gvl(|| writer.finish())
                .map_err(|error| stream_error_to_ruby(ruby, error))?;
            flush_buffer(ruby, &sink_bridge, &out)?;
            stats_to_ruby(ruby, &stats, stats.stopped)
        }
        PlanFormat::Yamls => {
            let mut writer = yamls_writer(
                &executor,
                &entry.graph,
                &entry.root_plan_id,
                out.clone(),
                parsed.options.clone(),
            )
            .map_err(|error| stream_error_to_ruby(ruby, error))?;
            write_records(
                ruby,
                &entry,
                PlanFormat::Yamls,
                &executor,
                &sink_bridge,
                &out,
                records,
                |document| match run_without_gvl(|| writer.write_record(document)) {
                    Ok(()) => Ok(()),
                    Err(error) => Err(WriteFailure::Stream(error)),
                },
            )
            .map_err(|failure| {
                let flush = flush_buffer(ruby, &sink_bridge, &out);
                match flush {
                    Ok(()) => map_write_failure(ruby, failure),
                    Err(error) => error,
                }
            })?;
            flush_buffer(ruby, &sink_bridge, &out)?;
            let stats = run_without_gvl(|| writer.finish())
                .map_err(|error| stream_error_to_ruby(ruby, error))?;
            flush_buffer(ruby, &sink_bridge, &out)?;
            stats_to_ruby(ruby, &stats, stats.stopped)
        }
        PlanFormat::Xml => {
            let spec = xml_stream_spec(ruby, &entry)?;
            let mut writer = xml_record_writer(
                &executor,
                &entry.graph,
                &spec,
                XmlEmitFraming::Records,
                out.clone(),
                parsed.options.clone(),
            )
            .map_err(|error| stream_error_to_ruby(ruby, error))?;
            write_records(
                ruby,
                &entry,
                PlanFormat::Xml,
                &executor,
                &sink_bridge,
                &out,
                records,
                |document| match run_without_gvl(|| writer.write_record(document)) {
                    Ok(()) => Ok(()),
                    Err(error) => Err(WriteFailure::Stream(error)),
                },
            )
            .map_err(|failure| {
                let flush = flush_buffer(ruby, &sink_bridge, &out);
                match flush {
                    Ok(()) => map_write_failure(ruby, failure),
                    Err(error) => error,
                }
            })?;
            flush_buffer(ruby, &sink_bridge, &out)?;
            let metrics = xml_write_metrics_to_ruby(ruby, &writer.metrics())?;
            let stats = run_without_gvl(|| writer.finish())
                .map_err(|error| stream_error_to_ruby(ruby, error))?;
            flush_buffer(ruby, &sink_bridge, &out)?;
            let hash = stats_to_ruby(ruby, &stats, stats.stopped)?;
            attach_metrics(ruby, hash, metrics)
        }
        _ => Err(unsupported_plan_shape(
            ruby,
            "streaming is supported for jsonl, yamls and xml plans",
        )),
    }
}

// ---- Round trip --------------------------------------------------------------

fn merge_roundtrip_stats(reader: &StreamStats, mut writer: StreamStats) -> StreamStats {
    writer.records = reader.records.max(writer.records);
    writer.skipped = reader.skipped;
    writer.input_bytes = reader.input_bytes;
    writer.peak_record_bytes = reader.peak_record_bytes.max(writer.peak_record_bytes);
    writer.elapsed_ms = reader.elapsed_ms.max(writer.elapsed_ms);
    writer.stopped = reader.stopped || writer.stopped;
    writer
}

#[allow(clippy::too_many_arguments)]
fn pump_records<S, F>(
    ruby: &Ruby,
    warnings: &WarningBuffer,
    warning_slot: Option<&PinnedSlot>,
    bridge: Option<&BridgeState>,
    sink: &RubySink,
    out: &SharedBuffer,
    stream: &mut S,
    mut write_document: F,
) -> Result<StreamStats, Error>
where
    S: RecordStream,
    F: FnMut(&HydratedDocument) -> Result<(), StreamError>,
{
    loop {
        let next = read_next(stream, bridge);
        if let Some(error) = error_from_bridge(ruby, bridge) {
            drain_warnings(ruby, warnings, warning_slot)?;
            flush_buffer(ruby, sink, out)?;
            return Err(error);
        }
        match next {
            None => break,
            Some(Err(error)) => {
                drain_warnings(ruby, warnings, warning_slot)?;
                flush_buffer(ruby, sink, out)?;
                return Err(stream_error_to_ruby(ruby, error));
            }
            Some(Ok(document)) => {
                drain_warnings(ruby, warnings, warning_slot)?;
                if let Err(error) = write_document(&document) {
                    flush_buffer(ruby, sink, out)?;
                    return Err(stream_error_to_ruby(ruby, error));
                }
                flush_buffer_maybe(ruby, sink, out, false)?;
            }
        }
    }
    drain_warnings(ruby, warnings, warning_slot)?;
    flush_buffer(ruby, sink, out)?;
    Ok(stream.stats())
}

#[allow(clippy::too_many_arguments)]
fn pump_xml_roundtrip<R: Read>(
    ruby: &Ruby,
    entry: &crate::plan_api::PlanEntry,
    executor: &Executor,
    warnings: &WarningBuffer,
    warning_slot: Option<&PinnedSlot>,
    bridge: Option<&BridgeState>,
    sink_bridge: &RubySink,
    out: &SharedBuffer,
    source_reader: R,
    options: StreamOptions,
) -> Result<RHash, Error> {
    let spec = xml_stream_spec(ruby, entry)?;
    let mut reader =
        xml_record_reader(executor, &entry.graph, &spec, source_reader, options.clone())
            .map_err(|error| stream_error_to_ruby(ruby, error))?;
    let mut writer = xml_record_writer(
        executor,
        &entry.graph,
        &spec,
        XmlEmitFraming::Records,
        out.clone(),
        options,
    )
    .map_err(|error| stream_error_to_ruby(ruby, error))?;
    let reader_stats = pump_records(
        ruby,
        warnings,
        warning_slot,
        bridge,
        sink_bridge,
        out,
        &mut reader,
        |document| run_without_gvl(|| writer.write_record(document)),
    )?;
    let reader_metrics = xml_stream_metrics_to_ruby(ruby, &reader.metrics())?;
    drop(reader);
    flush_buffer(ruby, sink_bridge, out)?;
    let writer_metrics = xml_write_metrics_to_ruby(ruby, &writer.metrics())?;
    let writer_stats = run_without_gvl(|| writer.finish())
        .map_err(|error| stream_error_to_ruby(ruby, error))?;
    flush_buffer(ruby, sink_bridge, out)?;
    let stats = merge_roundtrip_stats(&reader_stats, writer_stats);
    let hash = stats_to_ruby(ruby, &stats, stats.stopped)?;
    let metrics = ruby.hash_new();
    metrics.aset(ruby.to_symbol("reader"), reader_metrics)?;
    metrics.aset(ruby.to_symbol("writer"), writer_metrics)?;
    attach_metrics(ruby, hash, metrics)
}

pub(crate) fn stream_roundtrip(ruby: &Ruby, args: &[Value]) -> Result<RHash, Error> {
    check_arity(ruby, args, 3, 4, "stream_roundtrip")?;
    let handle = Obj::<PlanHandle>::try_convert(args[0])?;
    let source = args[1];
    let sink_value = args[2];
    let options_value = args
        .get(3)
        .copied()
        .unwrap_or_else(|| ruby.qnil().as_value());
    let parsed = parse_options(ruby, options_value, false)?;
    let format = handle.entry.key.format;
    ensure_stream_format(ruby, format)?;
    let warning_slot = pinned_warning_slot(&parsed);
    let entry = Arc::clone(&handle.entry);
    let executor = Executor::new();
    let sink_bridge = RubySink::new(ruby, sink_value);
    let out = SharedBuffer::new();
    match format {
        PlanFormat::Jsonl => {
            if let Some(text) = RString::from_value(source) {
                // SAFETY: the slice is copied while the GVL is held.
                let bytes = unsafe { text.as_slice().to_vec() };
                let (warnings, mut warn) = make_warnings();
                let mut reader = jsonl_reader_with_warnings(
                    &executor,
                    &entry.graph,
                    &entry.root_plan_id,
                    io::Cursor::new(bytes),
                    parsed.options.clone(),
                    warn.as_mut(),
                )
                .map_err(|error| stream_error_to_ruby(ruby, error))?;
                let mut writer = jsonl_writer(
                    &executor,
                    &entry.graph,
                    &entry.root_plan_id,
                    out.clone(),
                    parsed.options.clone(),
                )
                .map_err(|error| stream_error_to_ruby(ruby, error))?;
                let reader_stats = pump_records(
                    ruby,
                    &warnings,
                    warning_slot.as_ref(),
                    None,
                    &sink_bridge,
                    &out,
                    &mut reader,
                    |document| run_without_gvl(|| writer.write_record(document)),
                )?;
                drop(reader);
                drop(warn);
                flush_buffer(ruby, &sink_bridge, &out)?;
                let writer_stats = run_without_gvl(|| writer.finish())
                    .map_err(|error| stream_error_to_ruby(ruby, error))?;
                flush_buffer(ruby, &sink_bridge, &out)?;
                let stats = merge_roundtrip_stats(&reader_stats, writer_stats);
                stats_to_ruby(ruby, &stats, stats.stopped)
            } else {
                let bridge = Rc::new(BridgeState::new(ruby, source));
                let (warnings, mut warn) = make_warnings();
                let source_reader = RubyIoBufRead::new(Rc::clone(&bridge));
                let mut reader = jsonl_reader_with_warnings(
                    &executor,
                    &entry.graph,
                    &entry.root_plan_id,
                    source_reader,
                    parsed.options.clone(),
                    warn.as_mut(),
                )
                .map_err(|error| stream_error_to_ruby(ruby, error))?;
                let mut writer = jsonl_writer(
                    &executor,
                    &entry.graph,
                    &entry.root_plan_id,
                    out.clone(),
                    parsed.options.clone(),
                )
                .map_err(|error| stream_error_to_ruby(ruby, error))?;
                let reader_stats = pump_records(
                    ruby,
                    &warnings,
                    warning_slot.as_ref(),
                    Some(bridge.as_ref()),
                    &sink_bridge,
                    &out,
                    &mut reader,
                    |document| run_without_gvl(|| writer.write_record(document)),
                )?;
                drop(reader);
                drop(warn);
                flush_buffer(ruby, &sink_bridge, &out)?;
                let writer_stats = run_without_gvl(|| writer.finish())
                    .map_err(|error| stream_error_to_ruby(ruby, error))?;
                flush_buffer(ruby, &sink_bridge, &out)?;
                let stats = merge_roundtrip_stats(&reader_stats, writer_stats);
                stats_to_ruby(ruby, &stats, stats.stopped)
            }
        }
        PlanFormat::Yamls => {
            let input = read_source_bytes(ruby, source, parsed.options.max_total_bytes)?;
            let (warnings, mut warn) = make_warnings();
            let mut reader = yamls_reader_with_warnings(
                &executor,
                &entry.graph,
                &entry.root_plan_id,
                &input,
                parsed.options.clone(),
                warn.as_mut(),
            )
            .map_err(|error| stream_error_to_ruby(ruby, error))?;
            let mut writer = yamls_writer(
                &executor,
                &entry.graph,
                &entry.root_plan_id,
                out.clone(),
                parsed.options.clone(),
            )
            .map_err(|error| stream_error_to_ruby(ruby, error))?;
            let reader_stats = pump_records(
                ruby,
                &warnings,
                warning_slot.as_ref(),
                None,
                &sink_bridge,
                &out,
                &mut reader,
                |document| run_without_gvl(|| writer.write_record(document)),
            )?;
            drop(reader);
            drop(warn);
            flush_buffer(ruby, &sink_bridge, &out)?;
            let writer_stats = run_without_gvl(|| writer.finish())
                .map_err(|error| stream_error_to_ruby(ruby, error))?;
            flush_buffer(ruby, &sink_bridge, &out)?;
            let stats = merge_roundtrip_stats(&reader_stats, writer_stats);
            stats_to_ruby(ruby, &stats, stats.stopped)
        }
        PlanFormat::Xml => {
            if let Some(text) = RString::from_value(source) {
                // SAFETY: the slice is copied while the GVL is held.
                let bytes = unsafe { text.as_slice().to_vec() };
                let (warnings, _warn) = make_warnings();
                pump_xml_roundtrip(
                    ruby,
                    &entry,
                    &executor,
                    &warnings,
                    warning_slot.as_ref(),
                    None,
                    &sink_bridge,
                    &out,
                    io::Cursor::new(bytes),
                    parsed.options.clone(),
                )
            } else {
                let bridge = Rc::new(BridgeState::new(ruby, source));
                let (warnings, _warn) = make_warnings();
                let source_reader = RubyIoBufRead::new(Rc::clone(&bridge));
                pump_xml_roundtrip(
                    ruby,
                    &entry,
                    &executor,
                    &warnings,
                    warning_slot.as_ref(),
                    Some(bridge.as_ref()),
                    &sink_bridge,
                    &out,
                    source_reader,
                    parsed.options.clone(),
                )
            }
        }
        _ => Err(unsupported_plan_shape(
            ruby,
            "streaming is supported for jsonl, yamls and xml plans",
        )),
    }
}

// ---- XML event stream --------------------------------------------------------

fn read_next_event<R: Read>(
    reader: &mut XmlEventReader<R>,
    bridge: Option<&BridgeState>,
) -> Option<Result<XmlEvent, StreamError>> {
    match bridge {
        Some(bridge) => {
            bridge.gvl_released.set(true);
            let result = run_without_gvl(|| reader.next_event());
            bridge.gvl_released.set(false);
            result
        }
        None => run_without_gvl(|| reader.next_event()),
    }
}

fn drive_event_stream<R: Read>(
    ruby: &Ruby,
    mut reader: XmlEventReader<R>,
    bridge: Option<&BridgeState>,
) -> Result<RHash, Error> {
    let mut stopped = false;
    loop {
        let next = read_next_event(&mut reader, bridge);
        if let Some(error) = error_from_bridge(ruby, bridge) {
            return Err(error);
        }
        match next {
            None => break,
            Some(Err(error)) => return Err(stream_error_to_ruby(ruby, error)),
            Some(Ok(event)) => {
                let value = event_to_ruby(ruby, event)?;
                let feedback: Value = ruby.yield_value(value)?;
                if feedback.equal(ruby.to_symbol("stop"))? {
                    stopped = true;
                    break;
                }
            }
        }
    }
    let stats = reader.stats();
    event_stats_to_ruby(ruby, &stats, stopped)
}

/// Visit a plan-free XML document as a stream of SAX events through the
/// engine's incremental event reader. The block receives one Hash per event
/// and may return `:stop` for backpressure; `StreamOptions` bounds,
/// cancellation and `XmlEventStats` counters apply.
pub(crate) fn stream_events(ruby: &Ruby, args: &[Value]) -> Result<RHash, Error> {
    check_arity(ruby, args, 1, 2, "stream_events")?;
    if !ruby.block_given() {
        return Err(argument(ruby, "stream_events requires a block"));
    }
    let source = args[0];
    let options_value = args
        .get(1)
        .copied()
        .unwrap_or_else(|| ruby.qnil().as_value());
    let parsed = parse_options(ruby, options_value, false)?;
    ensure_stream_format(ruby, PlanFormat::Xml)?;
    if let Some(text) = RString::from_value(source) {
        // SAFETY: the slice is copied while the GVL is held.
        let bytes = unsafe { text.as_slice().to_vec() };
        let reader = xml_event_reader(io::Cursor::new(bytes), parsed.options)
            .map_err(|error| stream_error_to_ruby(ruby, error))?;
        drive_event_stream(ruby, reader, None)
    } else {
        let bridge = Rc::new(BridgeState::new(ruby, source));
        let source_reader = RubyIoBufRead::new(Rc::clone(&bridge));
        let reader = xml_event_reader(source_reader, parsed.options)
            .map_err(|error| stream_error_to_ruby(ruby, error))?;
        drive_event_stream(ruby, reader, Some(bridge.as_ref()))
    }
}

/// Push-sink counterpart of [`stream_events`], bound to the engine's
/// `visit_xml_events`: the whole parse runs with the GVL released and the
/// Ruby block is invoked through a one-shot GVL reacquisition per event.
fn visit_events_source<R: Read>(
    ruby: &Ruby,
    reader: R,
    options: StreamOptions,
    block: Value,
    io_bridge: Option<Rc<BridgeState>>,
) -> Result<RHash, Error> {
    let callback = Rc::new(BridgeState::new(ruby, block));
    let sink = Rc::clone(&callback);
    if let Some(bridge) = &io_bridge {
        bridge.gvl_released.set(true);
    }
    callback.gvl_released.set(true);
    let result = run_without_gvl(move || {
        visit_xml_events_lane(reader, options, move |event| {
            let outcome: Result<bool, ()> = sink.run_with_gvl(|| {
                // SAFETY: `run_with_gvl` only runs this closure from inside
                // the `rb_thread_call_with_gvl` callback.
                let ruby = unsafe { Ruby::get_unchecked() };
                let value = match event_to_ruby(&ruby, event) {
                    Ok(value) => value,
                    Err(error) => {
                        sink.root_error(&ruby, error);
                        return Err(());
                    }
                };
                let block = sink.io.value();
                match block.funcall::<_, _, Value>("call", (value,)) {
                    Ok(feedback) => Ok(feedback.equal(ruby.to_symbol("stop")).unwrap_or(false)),
                    Err(error) => {
                        sink.root_error(&ruby, error);
                        Err(())
                    }
                }
            });
            match outcome {
                Ok(true) => Ok(Flow::Stop),
                Ok(false) => Ok(Flow::Continue),
                Err(()) => Err(StreamError::Io {
                    detail: BRIDGE_MARKER.to_owned(),
                }),
            }
        })
    });
    if let Some(bridge) = &io_bridge {
        bridge.gvl_released.set(false);
    }
    callback.gvl_released.set(false);
    let stats = match result {
        Ok(stats) => stats,
        Err(error) => {
            if let Some(error) = error_from_bridge(ruby, io_bridge.as_deref()) {
                return Err(error);
            }
            if let Some(error) = error_from_bridge(ruby, Some(callback.as_ref())) {
                return Err(error);
            }
            return Err(stream_error_to_ruby(ruby, error));
        }
    };
    if let Some(error) = error_from_bridge(ruby, io_bridge.as_deref()) {
        return Err(error);
    }
    if let Some(error) = error_from_bridge(ruby, Some(callback.as_ref())) {
        return Err(error);
    }
    event_stats_to_ruby(ruby, &stats, stats.stopped)
}

/// Visit a plan-free XML document as a stream of SAX events through the
/// engine's push visitor; the block receives one Hash per event and may return
/// `:stop` to stop feeding the parser between chunks/events.
pub(crate) fn visit_xml_events(ruby: &Ruby, args: &[Value]) -> Result<RHash, Error> {
    check_arity(ruby, args, 1, 2, "visit_xml_events")?;
    if !ruby.block_given() {
        return Err(argument(ruby, "visit_xml_events requires a block"));
    }
    let source = args[0];
    let options_value = args
        .get(1)
        .copied()
        .unwrap_or_else(|| ruby.qnil().as_value());
    let parsed = parse_options(ruby, options_value, false)?;
    ensure_stream_format(ruby, PlanFormat::Xml)?;
    let block: Value = ruby.block_proc()?.as_value();
    if let Some(text) = RString::from_value(source) {
        // SAFETY: the slice is copied while the GVL is held.
        let bytes = unsafe { text.as_slice().to_vec() };
        visit_events_source(ruby, io::Cursor::new(bytes), parsed.options, block, None)
    } else {
        let io_bridge = Rc::new(BridgeState::new(ruby, source));
        let source_reader = RubyIoBufRead::new(Rc::clone(&io_bridge));
        visit_events_source(ruby, source_reader, parsed.options, block, Some(io_bridge))
    }
}

// ---- Process RSS probe ------------------------------------------------------

#[cfg(unix)]
mod rusage {
    use std::os::raw::{c_int, c_long};

    #[cfg(target_os = "macos")]
    #[repr(C)]
    struct Timeval {
        tv_sec: c_long,
        tv_usec: i32,
        _pad: i32,
    }

    #[cfg(not(target_os = "macos"))]
    #[repr(C)]
    struct Timeval {
        tv_sec: c_long,
        tv_usec: c_long,
    }

    #[repr(C)]
    struct Rusage {
        ru_utime: Timeval,
        ru_stime: Timeval,
        ru_maxrss: c_long,
        _rest: [c_long; 13],
    }

    extern "C" {
        fn getrusage(who: c_int, usage: *mut Rusage) -> c_int;
    }

    pub(super) fn peak_rss_bytes() -> Option<u64> {
        // SAFETY: `Rusage` mirrors the platform `struct rusage` layout; zero
        // is a valid initialization and the call fills the struct.
        let mut usage: Rusage = unsafe { std::mem::zeroed() };
        let status = unsafe { getrusage(0, &mut usage) };
        if status != 0 || usage.ru_maxrss <= 0 {
            return None;
        }
        let value = usage.ru_maxrss as u64;
        #[cfg(target_os = "macos")]
        {
            Some(value)
        }
        #[cfg(not(target_os = "macos"))]
        {
            Some(value.saturating_mul(1024))
        }
    }
}

/// Process peak resident set size in bytes, or nil when the platform does not
/// expose `getrusage`. Used by the Ruby streaming memory report.
pub(crate) fn process_peak_rss_bytes(ruby: &Ruby) -> Value {
    #[cfg(unix)]
    {
        if let Some(bytes) = rusage::peak_rss_bytes() {
            return ruby.integer_from_u64(bytes).as_value();
        }
    }
    ruby.qnil().as_value()
}

// ---- Wiring ------------------------------------------------------------------

pub(crate) fn init(ruby: &Ruby, native: RModule) -> Result<(), Error> {
    let token = native.define_class("CancelToken", ruby.class_object())?;
    token.undef_default_alloc_func();
    token.define_singleton_method("new", function!(cancel_token_new, 0))?;
    token.define_method("cancel", method!(CancelTokenHandle::cancel, 0))?;
    token.define_method("cancelled?", method!(CancelTokenHandle::is_cancelled, 0))?;
    token.define_method("to_s", method!(CancelTokenHandle::inspect, 0))?;
    token.define_method("inspect", method!(CancelTokenHandle::inspect, 0))?;

    native.define_singleton_method("stream_capabilities", function!(stream_capabilities, 0))?;
    native.define_singleton_method(
        "stream_refusal_clauses",
        function!(stream_refusal_clauses, 0),
    )?;
    native.define_singleton_method("stream_read", function!(stream_read, -1))?;
    native.define_singleton_method("stream_write", function!(stream_write, -1))?;
    native.define_singleton_method("stream_roundtrip", function!(stream_roundtrip, -1))?;
    native.define_singleton_method("stream_events", function!(stream_events, -1))?;
    native.define_singleton_method("visit_xml_events", function!(visit_xml_events, -1))?;
    native.define_singleton_method(
        "process_peak_rss_bytes",
        function!(process_peak_rss_bytes, 0),
    )?;

    let refusal: ExceptionClass = native.const_get("StreamRefusalError")?;
    refusal
        .as_r_class()
        .define_method("clause", method!(stream_error_clause, 0))?;
    let bounds: ExceptionClass = native.const_get("StreamBoundsError")?;
    bounds
        .as_r_class()
        .define_method("rule", method!(stream_error_rule, 0))?;
    let cancelled: ExceptionClass = native.const_get("StreamCancelledError")?;
    cancelled
        .as_r_class()
        .define_method("rule", method!(stream_error_rule, 0))?;
    let input: ExceptionClass = native.const_get("StreamInputError")?;
    input
        .as_r_class()
        .define_method("rule", method!(stream_error_rule, 0))?;
    Ok(())
}
