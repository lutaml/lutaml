#!/usr/bin/env ruby
# frozen_string_literal: true

# Ruby worker for the competitive benchmark harness.
#
# Invocation: ruby workers/ruby_worker.rb JOB_JSON
# The job JSON selects mode "startup" or "run" and names the cases. The worker
# writes its result JSON to job["result_path"]; stdout stays empty.

require "digest"
require "fileutils"
require "json"
require "rbconfig"

REPO_ROOT = File.expand_path("../../..", __dir__)
LIB_DIR = File.join(REPO_ROOT, "lib")
WORKERS_DIR = __dir__
$LOAD_PATH.unshift(LIB_DIR) unless $LOAD_PATH.include?(LIB_DIR)

module CompetitiveBenchRubyWorker
  module_function

  def cpu_time
    Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID)
  end

  def wall_time
    Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end

  def peak_rss_kb
    out = IO.popen(["ps", "-o", "rss=", "-p", Process.pid.to_s], &:read)
    value = out.to_i
    value.positive? ? value : nil
  rescue StandardError
    nil
  end

  def decimal_string(value)
    return nil if value.nil?

    defined?(BigDecimal) && value.is_a?(BigDecimal) ? value.to_s("F") : value.to_s
  end

  def safe_id(spec)
    spec.fetch("id").to_s.gsub(/[^A-Za-z0-9_.-]+/, "_")
  end

  def run_samples(warmup:, samples:)
    warmup.times { yield }
    rows = []
    last = nil
    samples.times do
      GC.start
      GC.disable
      alloc_before = GC.stat(:total_allocated_objects)
      cpu0 = cpu_time
      wall0 = wall_time
      last = yield
      cpu1 = cpu_time
      wall1 = wall_time
      GC.enable
      alloc_after = GC.stat(:total_allocated_objects)
      rows << {
        "wall_ms" => ((wall1 - wall0) * 1000.0).round(3),
        "cpu_ms" => ((cpu1 - cpu0) * 1000.0).round(3),
        "allocs" => alloc_after - alloc_before,
      }
    end
    [rows, last]
  ensure
    GC.enable
  end

  def write_result(path, value)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, "#{JSON.generate(value)}\n")
  end

  def load_xml_models
    require_relative "../models/xml_models"
    CompetitiveBench::XmlModels
  end

  def configure_xml_adapter(adapter)
    return if adapter.nil? || adapter == "-"

    Lutaml::Model::Config.xml_adapter_type = adapter.to_sym
  end

  def configure_kv_lane(lane)
    return if lane.nil? || lane == "-"

    Lutaml::Model::Config.native_kv_lane = lane.to_sym
  end

  # ---------------------------------------------------------------- startup

  def startup_case(job)
    require_start = Time.now
    t0 = cpu_time
    require "lutaml/model"
    lml_loaded = false
    if job["require_lml"]
      require "lutaml/lml"
      lml_loaded = true
    end
    load_ms = (cpu_time - t0) * 1000.0
    load_xml_models if job["load_models"]
    result = {
      "worker" => "ruby",
      "mode" => "startup",
      "load_cpu_ms" => load_ms.round(3),
      "lml_loaded" => lml_loaded,
      "ruby_version" => RUBY_VERSION,
      "lutaml_version" => defined?(Lutaml::Model::VERSION) ? Lutaml::Model::VERSION : nil,
    }
    write_result(job.fetch("result_path"), result)
  end

  # -------------------------------------------------------------- XML cases

  def facts_for(model_key, object)
    case model_key
    when "features" then features_facts(object)
    when "niso_sts" then niso_facts(object)
    when "oscal_catalog" then oscal_facts(object)
    when "ubl_invoice" then ubl_facts(object)
    else {}
    end
  end

  def features_facts(object)
    paragraphs = object.body&.paragraphs || []
    first_p = paragraphs[0]
    first_ref = first_p&.ref&.first
    {
      "id" => object.id,
      "title_em" => Array(object.title&.em),
      "paragraph_count" => paragraphs.length,
      "p1_em" => Array(first_p&.em),
      "p2_em" => Array(paragraphs[1]&.em),
      "ref_href" => first_ref&.href,
      "ref_text" => first_ref&.text,
      "code_lang" => object.body&.code&.lang,
      "code_text" => object.body&.code&.content,
      "amount" => decimal_string(object.amount&.value),
      "amount_currency" => object.amount&.currency,
      "unit_price" => decimal_string(object.unit_price&.value),
    }
  end

  def niso_facts(object)
    meta = object.front&.article_meta
    sections = object.body&.sections || []
    {
      "article_id" => meta&.article_id,
      "article_title" => meta&.title_group&.article_title,
      "contributor_count" => meta&.contributors&.length.to_i,
      "abstract_paragraph_count" => meta&.abstract&.paragraphs&.length.to_i,
      "section_count" => sections.length,
      "paragraph_count" => sections.sum { |sec| (sec.paragraphs || []).length },
      "reference_count" => object.back&.ref_list&.refs&.length.to_i,
      "article_type" => object.article_type,
    }
  end

  def oscal_facts(object)
    groups = object.groups || []
    controls = groups.flat_map { |group| group.controls || [] }
    {
      "uuid" => object.uuid,
      "title" => object.metadata&.title,
      "last_modified" => object.metadata&.last_modified,
      "version" => object.metadata&.version,
      "oscal_version" => object.metadata&.oscal_version,
      "group_count" => groups.length,
      "control_count" => controls.length,
      "param_count" => controls.sum { |control| (control.params || []).length },
      "part_count" => controls.sum { |control| (control.parts || []).length },
    }
  end

  def ubl_facts(object)
    lines = object.lines || []
    first = lines.first
    {
      "invoice_id" => object.id,
      "issue_date" => object.issue_date,
      "currency_code" => object.currency_code,
      "line_count" => lines.length,
      "first_line_id" => first&.id,
      "first_line_quantity" => decimal_string(first&.quantity&.value),
      "first_line_amount" => decimal_string(first&.line_amount&.value),
      "first_price_amount" => decimal_string(first&.price&.price_amount&.value),
      "first_item_name" => first&.item&.name,
    }
  end

  def run_xml_case(spec, scratch_dir)
    models = load_xml_models
    configure_xml_adapter(spec.fetch("adapter"))
    model_class = models::MODELS.fetch(spec.fetch("model"))
    fixture_path = spec.fetch("fixture_path")
    input = File.read(fixture_path, encoding: "UTF-8")
    op = spec.fetch("operation")
    samples = Integer(spec.fetch("samples", 3))
    warmup = Integer(spec.fetch("warmup", 1))
    mutate_id = spec["mutate_id"]

    parsed_for_facts = nil
    last_output = nil
    output_path = nil

    block = case op
            when "parse"
              lambda do
                object = model_class.from_xml(input)
                parsed_for_facts = object
                object
              end
            when "serialize"
              object = model_class.from_xml(input)
              parsed_for_facts = object
              -> { object.to_xml }
            when "roundtrip"
              lambda do
                object = model_class.from_xml(input)
                parsed_for_facts = object
                object.to_xml
              end
            when "mutate"
              lambda do
                object = model_class.from_xml(input)
                object.id = mutate_id if mutate_id
                parsed_for_facts = object
                object.to_xml
              end
            else
              raise ArgumentError, "unknown XML operation #{op.inspect}"
            end

    rows, last = run_samples(warmup: warmup, samples: samples, &block)
    last_output = last if last.is_a?(String)
    if last_output
      output_path = File.join(scratch_dir, "#{safe_id(spec)}.out.xml")
      File.write(output_path, last_output)
    end

    facts = parsed_for_facts ? facts_for(spec.fetch("model"), parsed_for_facts) : {}
    metrics = {
      "samples" => rows,
      "peak_rss_kb" => peak_rss_kb,
      "input_bytes" => input.bytesize,
      "output_bytes" => last_output&.bytesize,
      "output_sha256" => last_output ? Digest::SHA256.hexdigest(last_output) : nil,
    }
    artifacts = {}
    artifacts["output_path"] = output_path if output_path
    {
      "id" => spec.fetch("id"),
      "status" => "ok",
      "metrics" => metrics,
      "facts" => facts,
      "artifacts" => artifacts,
      "gates" => [],
      "unsupported" => [],
    }
  rescue StandardError => e
    failed_case(spec, e)
  end

  def failed_case(spec, error)
    {
      "id" => spec["id"],
      "status" => "failed",
      "errors" => ["#{error.class}: #{error.message}"],
      "backtrace" => Array(error.backtrace).first(5),
      "metrics" => {},
      "facts" => {},
      "artifacts" => {},
      "gates" => [],
      "unsupported" => [],
    }
  end

  # ---------------------------------------------------------- multi-language

  def run_lml_case(spec, scratch_dir)
    require "lutaml/lml"
    require "lutaml/xml"
    require "lutaml/xml/schema"
    lml_path = spec.fetch("lml_path")
    lml_source = File.read(lml_path, encoding: "UTF-8")
    samples = Integer(spec.fetch("samples", 3))
    warmup = Integer(spec.fetch("warmup", 1))
    kind = spec["lml_kind"] || spec.fetch("kind")

    case kind
    when "compile"
      rows, last = run_samples(warmup: warmup, samples: samples) do
        classes = Lutaml::Lml.compile(lml_source, namespace: Module.new)
        classes
      end
      classes = last || {}
      gates = [
        gate("classes-present", %w[Publication Author Identifier].all? { |c| classes.key?(c) },
             %w[Publication Author Identifier], classes.keys.sort),
      ]
      {
        "id" => spec.fetch("id"),
        "status" => "ok",
        "metrics" => { "samples" => rows, "peak_rss_kb" => peak_rss_kb },
        "facts" => {},
        "artifacts" => {},
        "gates" => gates,
        "unsupported" => [],
      }
    when "generate_ruby"
      rows, last = run_samples(warmup: warmup, samples: samples) do
        Lutaml::Lml.generate_ruby(lml_source, namespace: "Bench::Generated")
      end
      files = last || {}
      content = files.values.join("\n")
      syntax_errors = files.filter_map do |name, source|
        begin
          RubyVM::InstructionSequence.compile(source)
          nil
        rescue SyntaxError => e
          "#{name}: #{e.message}"
        end
      end
      gates = [
        gate("generate-ruby-files", files.length >= 3, ">= 3 files", files.length),
        gate("generate-ruby-classes",
             %w[Publication Author Identifier].all? { |name| content.include?("class #{name}") },
             %w[Publication Author Identifier], files.keys),
        gate("generated-ruby-syntax-valid", syntax_errors.empty?, [], syntax_errors),
      ]
      {
        "id" => spec.fetch("id"),
        "status" => "ok",
        "metrics" => {
          "samples" => rows,
          "peak_rss_kb" => peak_rss_kb,
          "output_bytes" => content.bytesize,
          "files" => files.keys,
        },
        "facts" => {},
        "artifacts" => {},
        "gates" => gates,
        "unsupported" => [],
      }
    when "parse_validate"
      classes = Lutaml::Lml.compile(lml_source, namespace: Module.new)
      klass = classes.fetch("Publication")
      valid_path = spec.fetch("valid_path")
      invalid_paths = spec.fetch("invalid_paths", {})
      valid_json = File.read(valid_path, encoding: "UTF-8")
      parsed = nil
      rows, last = run_samples(warmup: warmup, samples: samples) do
        obj = klass.from_json(valid_json)
        errors = obj.validate
        [obj, errors]
      end
      parsed, errors = last
      facts = lml_facts(parsed)
      gates = [
        gate("valid-accepted", errors.empty?, [], errors.map(&:message)),
      ]
      outcome = {}
      unsupported = []
      invalid_paths.each do |name, path|
        json = File.read(path, encoding: "UTF-8")
        rejected, detail = rejection_outcome(klass, json)
        outcome[name] = { "rejected" => rejected, "detail" => detail }
        if rejected
          gates << gate("invalid-#{name}-rejected", true, true, detail)
        else
          unsupported << {
            "feature" => "LML Ruby compiled validation of #{name} constraint",
            "status" => "unsupported",
            "reason" => "LML-compiled Ruby classes use lenient scalar casts and do not " \
                        "attach declared pattern or cardinality-bound constraints; the " \
                        "input is accepted.",
            "evidence" => detail,
          }
        end
      end
      rows_out = nil
      out_json = nil
      if parsed
        rows_out, out_json = run_samples(warmup: warmup, samples: samples) { parsed.to_json }
        out_path = File.join(scratch_dir, "#{safe_id(spec)}.out.json")
        File.write(out_path, out_json)
        roundtrip = klass.from_json(out_json)
        gates << gate("json-roundtrip-stable", lml_facts(roundtrip) == facts,
                      facts, lml_facts(roundtrip))
      end
      {
        "id" => spec.fetch("id"),
        "status" => "ok",
        "metrics" => {
          "samples" => rows,
          "serialize_samples" => rows_out,
          "peak_rss_kb" => peak_rss_kb,
          "output_bytes" => out_json&.bytesize,
          "output_sha256" => out_json ? Digest::SHA256.hexdigest(out_json) : nil,
        },
        "facts" => facts,
        "artifacts" => out_json ? { "output_path" => File.join(scratch_dir, "#{safe_id(spec)}.out.json") } : {},
        "gates" => gates,
        "unsupported" => unsupported,
        "validation_outcomes" => outcome,
      }
    when "export_bundle"
      require "lutaml/model/lml"
      require_relative "../models/bundle_models"
      unsupported = []
      rows = nil
      bundle = nil
      begin
        classes = Lutaml::Lml.compile(lml_source, namespace: Module.new)
        roots = %w[Publication Author Identifier].map { |name| classes.fetch(name) }
        rows, bundle = run_samples(warmup: warmup, samples: samples) do
          Lutaml::Model::Lml.export_bundle(roots)
        end
      rescue Lutaml::Model::Lml::RejectedError => e
        reason = e.reason
        unsupported << {
          "feature" => "Lml.export_bundle over LML-compiled optional attributes",
          "status" => "unsupported",
          "reason" => "LML-compiled optional attributes carry an explicit nil default, " \
                      "which the portable exporter refuses; bundle export falls back to " \
                      "the equivalent Ruby-declared model.",
          "evidence" => "#{reason}: #{e.message.lines.first.to_s.strip}",
        }
        roots = [CompetitiveBench::BundleModels::Publication]
        rows, bundle = run_samples(warmup: warmup, samples: samples) do
          Lutaml::Model::Lml.export_bundle(roots)
        end
      end
      json = bundle.to_json
      bundle_path = File.join(scratch_dir, "#{safe_id(spec)}.bundle.json")
      File.write(bundle_path, json)
      parsed_json = JSON.parse(json)
      {
        "id" => spec.fetch("id"),
        "status" => "ok",
        "metrics" => {
          "samples" => rows,
          "peak_rss_kb" => peak_rss_kb,
          "output_bytes" => json.bytesize,
        },
        "facts" => {},
        "artifacts" => { "bundle_path" => bundle_path },
        "gates" => [
          gate("bundle-roots-present",
               Array(parsed_json["roots"]).any? { |root| root.to_s.include?("Publication") },
               "publication root", parsed_json["roots"]),
        ],
        "unsupported" => unsupported,
      }
    else
      raise ArgumentError, "unknown LML case kind #{kind.inspect}"
    end
  rescue StandardError => e
    failed_case(spec, e)
  end

  def rejection_outcome(klass, json)
    obj = klass.from_json(json)
    errors = obj.validate
    if errors.empty?
      [false, "accepted; facts=#{lml_facts(obj)}"]
    else
      [true, "rejected: #{errors.map(&:message).join('; ')}"]
    end
  rescue StandardError => e
    [true, "rejected: #{e.class}: #{e.message}"]
  end

  def lml_facts(object)
    return {} unless object

    authors = object.authors || []
    identifiers = object.identifiers || []
    {
      "id" => object.id,
      "title" => object.title,
      "status" => object.status.to_s,
      "issued" => object.issued.to_s,
      "price" => object.price.nil? ? nil : object.price.to_s,
      "peer_reviewed" => object.peer_reviewed,
      "author_count" => authors.length,
      "first_author_name" => authors[0]&.name,
      "first_author_orcid" => authors[0]&.orcid,
      "identifier_count" => identifiers.length,
      "first_identifier_scheme" => identifiers[0]&.scheme,
      "first_identifier_value" => identifiers[0]&.value,
    }
  end

  # ------------------------------------------------------------- standards

  def run_standards_case(spec, scratch_dir)
    require "lutaml/lml"
    require "lutaml/xml"
    require "lutaml/xml/schema"
    require "lutaml/model/schema"
    kind = spec["standards_kind"] || spec.fetch("kind")
    samples = Integer(spec.fetch("samples", 3))
    warmup = Integer(spec.fetch("warmup", 1))

    case kind
    when "xsd_import"
      xsd_path = spec.fetch("xsd_path")
      instance_path = spec["instance_path"]
      xsd = File.read(xsd_path, encoding: "UTF-8")
      lml = nil
      classes = nil
      klass = nil
      regenerated = nil
      parsed = nil
      serialized = nil

      phases = {}
      rows, = run_samples(warmup: warmup, samples: samples) do
        lml = Lutaml::Lml.from_xsd(xsd)
      end
      phases["import"] = summarize_phase(rows)

      rows, classes = run_samples(warmup: warmup, samples: samples) do
        Lutaml::Lml.compile(lml, namespace: Module.new)
      end
      phases["compile"] = summarize_phase(rows)
      classes = classes || {}
      root_name = spec["root_class"] || classes.keys.first
      klass = classes[root_name] || classes.values.first

      if klass
        rows, regenerated = run_samples(warmup: warmup, samples: samples) do
          Lutaml::Xml::Schema::XsdSchema.generate(klass)
        end
        phases["generate_xsd"] = summarize_phase(rows)
      end

      if instance_path && klass
        instance_xml = File.read(instance_path, encoding: "UTF-8")
        rows, parsed = run_samples(warmup: warmup, samples: samples) do
          klass.from_xml(instance_xml)
        end
        phases["parse_instance"] = summarize_phase(rows)
        rows, serialized = run_samples(warmup: warmup, samples: samples) do
          parsed.to_xml
        end
        phases["serialize_instance"] = summarize_phase(rows)
      end

      lml_path = File.join(scratch_dir, "#{safe_id(spec)}.lml")
      File.write(lml_path, lml.to_s)
      artifact_paths = { "lml_path" => lml_path }
      if regenerated
        xsd_out = File.join(scratch_dir, "#{safe_id(spec)}.xsd")
        File.write(xsd_out, regenerated)
        artifact_paths["regenerated_xsd_path"] = xsd_out
      end
      if serialized
        instance_out = File.join(scratch_dir, "#{safe_id(spec)}.instance.xml")
        File.write(instance_out, serialized)
        artifact_paths["instance_output_path"] = instance_out
      end
      facts = if spec["facts_kind"] == "roundtrip"
                roundtrip_facts(parsed)
              else
                publication_catalog_facts(parsed)
              end
      gates = [
        gate("lml-produced", !lml.to_s.strip.empty?, true, lml.to_s.bytesize),
        gate("root-class-found", !klass.nil?, spec["root_class"], classes.keys.sort),
      ]
      if parsed && spec["expected_instance_root"]
        gates << gate("instance-parsed", true, true, true)
      end
      {
        "id" => spec.fetch("id"),
        "status" => "ok",
        "metrics" => {
          "phases" => phases,
          "peak_rss_kb" => peak_rss_kb,
        },
        "facts" => facts,
        "artifacts" => artifact_paths,
        "gates" => gates,
        "unsupported" => [],
        "classes" => classes.keys.sort,
      }
    when "xsd_unsupported"
      xsd_path = spec.fetch("xsd_path")
      xsd = File.read(xsd_path, encoding: "UTF-8")
      lml = Lutaml::Lml.from_xsd(xsd)
      classes = Lutaml::Lml.compile(lml, namespace: Module.new)
      root_name = spec["root_class"] || classes.keys.first
      klass = classes[root_name] || classes.values.first
      regenerated = klass ? Lutaml::Xml::Schema::XsdSchema.generate(klass) : nil
      lml_path = File.join(scratch_dir, "#{safe_id(spec)}.lml")
      File.write(lml_path, lml)
      artifact_paths = { "lml_path" => lml_path }
      if regenerated
        out_path = File.join(scratch_dir, "#{safe_id(spec)}.xsd")
        File.write(out_path, regenerated)
        artifact_paths["regenerated_xsd_path"] = out_path
      end
      {
        "id" => spec.fetch("id"),
        "status" => "ok",
        "metrics" => { "peak_rss_kb" => peak_rss_kb },
        "facts" => {},
        "artifacts" => artifact_paths,
        "gates" => [
          gate("supported-root-retained", classes.key?(spec.fetch("root_class")),
               spec.fetch("root_class"), classes.keys.sort),
        ],
        "unsupported" => [],
        "classes" => classes.keys.sort,
      }
    when "xsd_decimal_limitation"
      xsd_path = spec.fetch("xsd_path")
      instance_path = spec.fetch("instance_path")
      xsd = File.read(xsd_path, encoding: "UTF-8")
      lml = Lutaml::Lml.from_xsd(xsd)
      classes = Lutaml::Lml.compile(lml, namespace: Module.new)
      root = classes[spec["root_class"]] || classes.values.first
      parsed = root.from_xml(File.read(instance_path, encoding: "UTF-8"))
      first_pub = Array(parsed.publication).first
      price = first_pub&.price
      actual = price.nil? ? nil : price.to_s
      {
        "id" => spec.fetch("id"),
        "status" => "unsupported",
        "skip_reason" => spec.fetch("reason"),
        "metrics" => { "peak_rss_kb" => peak_rss_kb },
        "facts" => { "first_price" => actual },
        "artifacts" => {},
        "gates" => [
          gate("xsd-decimal-exact", actual == spec.fetch("expected_exact"),
               spec.fetch("expected_exact"), actual),
        ],
        "unsupported" => [
          {
            "feature" => "xs:decimal exact value on XSD import",
            "status" => "unsupported",
            "reason" => spec.fetch("reason"),
            "evidence" => "xs:decimal imported as Float; parsed value #{actual.inspect} for #{spec.fetch('expected_exact')}",
          },
        ],
      }
    when "json_schema"
      schema_kind = spec.fetch("schema_kind", "json")
      source = spec["schema_source"] || "lml"
      schema_rows, schema_text = run_samples(warmup: warmup, samples: samples) do
        if source == "ruby_model"
          require_relative "../models/schema_models"
          klass = CompetitiveBench::SchemaModels::Publication
          if schema_kind == "json"
            Lutaml::Model::Schema.to_json(klass, pretty: true)
          else
            Lutaml::Model::Schema.to_yaml(klass, pretty: true)
          end
        else
          lml_source = File.read(spec.fetch("lml_path"), encoding: "UTF-8")
          model = Lutaml::Lml.load(lml_source)
          if schema_kind == "json"
            model.to_json_schema(pretty: true)
          else
            model.to_yaml_schema(pretty: true)
          end
        end
      end
      schema_path = File.join(scratch_dir, "#{safe_id(spec)}.#{schema_kind}schema.json")
      File.write(schema_path, schema_text.to_s)
      gates = [gate("schema-generated", !schema_text.to_s.strip.empty?, true, schema_text.to_s.bytesize)]
      unsupported = []
      valid_outcome = nil
      invalid_outcomes = {}
      if schema_kind == "json"
        require "json_schemer"
        schemer = JSONSchemer.schema(JSON.parse(schema_text))
        valid_json = JSON.parse(File.read(spec.fetch("valid_path"), encoding: "UTF-8"))
        valid_outcome = schemer.valid?(valid_json)
        gates << gate("jsonschema-valid-accepted", valid_outcome, true, valid_outcome)
        (spec["invalid_paths"] || {}).each do |name, path|
          data = JSON.parse(File.read(path, encoding: "UTF-8"))
          valid = schemer.valid?(data)
          invalid_outcomes[name] = valid
          if !valid
            gates << gate("jsonschema-invalid-#{name}-rejected", true, true, "rejected")
          elsif source == "lml"
            unsupported << {
              "feature" => "LML schema generation of #{name} constraint",
              "status" => "unsupported",
              "reason" => "CompiledModel#to_json_schema emits property types but does not " \
                          "emit LML pattern/cardinality constraints, so this invalid input " \
                          "satisfies the generated schema.",
              "evidence" => "invalid-#{name} accepted by generated schema",
            }
          else
            gates << gate("jsonschema-invalid-#{name}-rejected", false, true, "accepted")
          end
        end
      end
      {
        "id" => spec.fetch("id"),
        "status" => "ok",
        "metrics" => {
          "samples" => schema_rows || [],
          "peak_rss_kb" => peak_rss_kb,
          "output_bytes" => schema_text.to_s.bytesize,
        },
        "facts" => {},
        "artifacts" => { "schema_path" => schema_path },
        "gates" => gates,
        "unsupported" => unsupported,
        "validation_outcomes" => {
          "valid" => valid_outcome,
          "invalid" => invalid_outcomes,
        },
      }
    when "metaschema_datatypes"
      require "bigdecimal"
      asset_class = Class.new(Lutaml::Model::Serializable) do
        attribute :id, :uuid
        attribute :owner, :email_address
        attribute :host, :hostname
        attribute :address, :ip_v4_address
        attribute :renewal, :year_month_duration
        attribute :catalog_url, :uri_reference
        attribute :port, :positive_integer
      end
      Object.const_set(:CompetitiveBenchMetaAsset, asset_class)
      valid = {
        id: "9b2f2b0e-5d5c-4a3e-9a1c-1d1f0e7a3b2c",
        owner: "bench@example.org",
        host: "benchmark.example.org",
        address: "192.0.2.10",
        renewal: "P1Y6M",
        catalog_url: "https://example.org/catalog",
        port: 8080,
      }
      invalid = {
        "uuid" => { attrs: { id: "not-a-uuid" }, type: Lutaml::Model::Type::Uuid,
                    value: "not-a-uuid" },
        "email" => { attrs: { owner: "missing-at-sign" },
                     type: Lutaml::Model::Type::EmailAddress,
                     value: "missing-at-sign" },
        "ipv4" => { attrs: { address: "999.1.1.1" },
                    type: Lutaml::Model::Type::IpV4Address,
                    value: "999.1.1.1" },
        "positive-integer" => { attrs: { port: 0 },
                                type: Lutaml::Model::Type::PositiveInteger,
                                value: 0 },
        "year-month-duration" => { attrs: { renewal: "P1DT2H" },
                                   type: Lutaml::Model::Type::YearMonthDuration,
                                   value: "P1DT2H" },
      }
      rows, = run_samples(warmup: warmup, samples: samples) do
        asset = asset_class.new(**valid)
        errors = asset.validate
        errors
      end
      valid_errors = asset_class.new(**valid).validate
      gates = [
        gate("metaschema-valid-accepted", valid_errors.empty?, [], valid_errors.map(&:message)),
      ]
      unsupported = [
        {
          "feature" => "Metaschema definition/module import",
          "status" => "unsupported",
          "reason" => "LutaML models NIST Metaschema simple datatypes but has no Metaschema module/definition importer.",
          "evidence" => "Lutaml::Lml.respond_to?(:from_metaschema)=#{Lutaml::Lml.respond_to?(:from_metaschema)}",
        },
      ]
      invalid.each do |name, entry|
        obj = asset_class.new(**valid.merge(entry[:attrs]))
        errors = obj.validate
        direct_valid = entry[:type].valid?(entry[:value])
        gates << gate("metaschema-type-valid-#{name}", !direct_valid, false, direct_valid)
        if errors.any?
          gates << gate("metaschema-invalid-#{name}-rejected", true, true, errors.length)
        else
          unsupported << {
            "feature" => "Metaschema model.validate enforcement for #{entry[:type].name}",
            "status" => "unsupported",
            "reason" => "The type answers valid? false, but it does not attach its " \
                        "pattern/bound as a type facet, so Serializable#validate " \
                        "accepts the invalid value.",
            "evidence" => "Type.valid?(#{entry[:value].inspect})=#{direct_valid}, " \
                          "model.validate errors=#{errors.length}",
          }
        end
      end
      require "lutaml/model/schema"
      json_schema = JSON.parse(Lutaml::Model::Schema.to_json(asset_class))
      xsd = Lutaml::Model::Schema.to_xsd(asset_class)
      patterns = JSON.generate(json_schema)
      gates << gate("metaschema-jsonschema-facets",
                    patterns.include?("pattern") && patterns.include?("minimum"),
                    "pattern and minimum", patterns.include?("pattern") && patterns.include?("minimum"))
      gates << gate("metaschema-xsd-patterns", xsd.include?("xs:pattern"), true, xsd.include?("xs:pattern"))
      {
        "id" => spec.fetch("id"),
        "status" => "ok",
        "metrics" => {
          "samples" => rows,
          "peak_rss_kb" => peak_rss_kb,
          "output_bytes" => xsd.bytesize,
        },
        "facts" => {},
        "artifacts" => {},
        "gates" => gates,
        "unsupported" => unsupported,
      }
    when "json_schema_import_probe"
      probe = {
        "Lutaml::Lml.respond_to?(:from_json_schema)" =>
          Lutaml::Lml.respond_to?(:from_json_schema),
        "Lutaml::Lml.respond_to?(:from_relaxng)" =>
          Lutaml::Lml.respond_to?(:from_relaxng),
      }
      {
        "id" => spec.fetch("id"),
        "status" => "unsupported",
        "skip_reason" => "JSON Schema and RELAX NG to LML importers are not available; only XSD to LML is implemented.",
        "metrics" => {},
        "facts" => {},
        "artifacts" => {},
        "gates" => [],
        "unsupported" => [
          {
            "feature" => "JSON Schema to LML import",
            "status" => "unsupported",
            "reason" => "The LML importer surface covers XSD only; JSON Schema importer is not implemented.",
            "evidence" => probe.inspect,
          },
        ],
      }
    else
      raise ArgumentError, "unknown standards kind #{kind.inspect}"
    end
  rescue StandardError => e
    failed_case(spec, e)
  end

  def roundtrip_facts(parsed)
    return {} unless parsed

    author = parsed.author
    {
      "id" => parsed.id,
      "note" => parsed.note,
      "name" => parsed.name,
      "count" => parsed.count,
      "published" => parsed.published.to_s,
      "price" => parsed.price.to_s,
      "author_given_name" => author&.givenname,
      "author_orcid" => author&.orcid,
    }
  end

  def publication_catalog_facts(parsed)
    return {} unless parsed

    publications = Array(parsed.publication)
    first = publications.first
    authors = Array(first&.author)
    identifiers = Array(first&.identifier)
    {
      "catalog_version" => parsed.version,
      "publication_count" => publications.length,
      "first_id" => first&.id,
      "first_title" => first&.title,
      "first_status" => first&.status,
      "first_issued" => first&.issued&.to_s,
      "first_price" => first&.price&.to_s,
      "first_author_count" => authors.length,
      "first_author_name" => authors.first&.name,
      "first_identifier_count" => identifiers.length,
      "first_identifier_value" => identifiers.first&.value,
    }
  end

  def summarize_phase(rows)
    cpu = rows.map { |r| r["cpu_ms"] }
    wall = rows.map { |r| r["wall_ms"] }
    allocs = rows.map { |r| r["allocs"] }
    {
      "samples" => rows,
      "median_cpu_ms" => median(cpu),
      "min_cpu_ms" => cpu.min,
      "median_wall_ms" => median(wall),
      "median_allocs" => median(allocs),
    }
  end

  def median(values)
    clean = values.compact.sort
    return nil if clean.empty?

    mid = clean.length / 2
    clean.length.odd? ? clean[mid] : (clean[mid - 1] + clean[mid]) / 2.0
  end

  def gate(name, passed, expected, actual)
    { "name" => name, "passed" => passed, "expected" => expected, "actual" => actual }
  end

  # ------------------------------------------------------- raw baselines

  def load_format_support
    require_relative "../lib/format_fixtures"
    require_relative "../lib/baselines"
  end

  def repository_facts_from_object(object)
    hash = object.to_hash
    hash = JSON.parse(JSON.generate(hash))
    CompetitiveBench::FormatFixtures.repository_facts(
      CompetitiveBench::FormatFixtures.normalize_repository_data(hash),
    )
  rescue StandardError
    {}
  end

  def format_object_facts(format, object)
    if format == "turtle"
      CompetitiveBench::FormatFixtures.concept_facts(object)
    else
      repository_facts_from_object(object)
    end
  end

  def run_raw_xml_case(spec, scratch_dir)
    load_format_support
    baselines = CompetitiveBench::Baselines
    engine = spec.fetch("engine")
    path = spec.fetch("fixture_path")
    input = File.read(path, encoding: "UTF-8")
    op = spec.fetch("operation")
    samples = Integer(spec.fetch("samples", 3))
    warmup = Integer(spec.fetch("warmup", 1))
    doc = baselines.parse_xml_raw(engine, input)

    block = case op
            when "raw_parse" then -> { baselines.parse_xml_raw(engine, input) }
            when "raw_serialize" then -> { baselines.emit_xml_raw(engine, doc) }
            else raise ArgumentError, "unknown raw XML operation #{op.inspect}"
            end
    rows, last = run_samples(warmup: warmup, samples: samples, &block)
    output = op == "raw_serialize" ? last.to_s : nil
    output_path = nil
    if output
      output_path = File.join(scratch_dir, "#{safe_id(spec)}.out.xml")
      File.write(output_path, output)
    end
    facts = baselines.xml_raw_facts(engine, op == "raw_parse" ? last : doc)
    {
      "id" => spec.fetch("id"),
      "status" => "ok",
      "metrics" => {
        "samples" => rows,
        "peak_rss_kb" => peak_rss_kb,
        "input_bytes" => input.bytesize,
        "output_bytes" => output&.bytesize,
        "output_sha256" => output ? Digest::SHA256.hexdigest(output) : nil,
      },
      "facts" => facts,
      "artifacts" => output_path ? { "output_path" => output_path } : {},
      "gates" => [],
      "unsupported" => [],
    }
  rescue StandardError => e
    failed_case(spec, e)
  end

  def run_format_case(spec, scratch_dir)
    load_format_support
    baselines = CompetitiveBench::Baselines
    fixtures = CompetitiveBench::FormatFixtures
    fmt = spec.fetch("format")
    scale = spec.fetch("scale")
    lane_kind = spec.fetch("lane_kind")
    op = spec.fetch("operation")
    samples = Integer(spec.fetch("samples", 3))
    warmup = Integer(spec.fetch("warmup", 1))
    fixture_path = spec["fixture_path"]
    source_text = fixture_path ? File.read(fixture_path, encoding: "UTF-8") : nil

    if lane_kind == "lutaml"
      require_relative "../models/rdf_models" if fmt == "turtle"
      model = fmt == "turtle" ? CompetitiveBench::RdfModels::Concept :
        CompetitiveBench::KvModels::Repository
      if fmt == "xml"
        configure_xml_adapter(spec.fetch("adapter"))
        configure_kv_lane("auto")
      else
        configure_kv_lane(spec["native_lane"] == "ruby" ? "ruby" : "auto")
      end
      source = fmt == "hash" ? fixtures.repository_data(scale) : source_text
      object = model.public_send(:"from_#{fmt}", source)
      block = case op
              when "parse" then -> { model.public_send(:"from_#{fmt}", source) }
              when "serialize" then -> { model.public_send(:"to_#{fmt}", object) }
              when "roundtrip" then lambda {
                parsed = model.public_send(:"from_#{fmt}", source)
                model.public_send(:"to_#{fmt}", parsed)
              }
              else raise ArgumentError, "unknown format operation #{op.inspect}"
              end
      rows, last = run_samples(warmup: warmup, samples: samples, &block)
      parsed_object = case op
                      when "parse" then last
                      when "serialize" then object
                      when "roundtrip" then model.public_send(:"from_#{fmt}", source)
                      end
      facts = format_object_facts(fmt, parsed_object)
      output = %w[serialize roundtrip].include?(op) ? last : nil
    else
      engine = spec.fetch("engine")
      if fmt == "xml"
        doc = baselines.parse_xml_raw(engine, source_text)
        block = if op == "raw_parse"
                  -> { baselines.parse_xml_raw(engine, source_text) }
                else
                  -> { baselines.emit_xml_raw(engine, doc) }
                end
        rows, last = run_samples(warmup: warmup, samples: samples, &block)
        facts = baselines.xml_raw_facts(engine, op == "raw_parse" ? last : doc)
        output = op == "raw_parse" ? nil : last.to_s
      else
        parsed = baselines.parse_kv(engine, fmt, source_text)
        block = if op == "raw_parse"
                  -> { baselines.parse_kv(engine, fmt, source_text) }
                else
                  -> { baselines.dump_kv(engine, fmt, parsed) }
                end
        rows, last = run_samples(warmup: warmup, samples: samples, &block)
        facts = if fmt == "turtle"
                  baselines.turtle_graph_facts(op == "raw_parse" ? last : parsed)
                else
                  data = op == "raw_parse" ? last : parsed
                  fixtures.repository_facts(fixtures.normalize_repository_data(data))
                end
        output = op == "raw_parse" ? nil : last.to_s
      end
    end

    output_bytes = output.is_a?(String) ? output.bytesize : nil
    output_sha = output.is_a?(String) ? Digest::SHA256.hexdigest(output) : nil
    artifacts = {}
    if output.is_a?(String)
      ext = fixtures.extension(fmt) || "txt"
      output_path = File.join(scratch_dir, "#{safe_id(spec)}.out.#{ext}")
      File.write(output_path, output)
      artifacts["output_path"] = output_path
    end
    {
      "id" => spec.fetch("id"),
      "status" => "ok",
      "metrics" => {
        "samples" => rows,
        "peak_rss_kb" => peak_rss_kb,
        "input_bytes" => source_text ? source_text.bytesize : JSON.generate(fixtures.repository_data(scale)).bytesize,
        "output_bytes" => output_bytes,
        "output_sha256" => output_sha,
      },
      "facts" => facts,
      "artifacts" => artifacts,
      "gates" => [],
      "unsupported" => [],
    }
  rescue StandardError => e
    failed_case(spec, e)
  end

  # ------------------------------------------------------------------- main

  def run(job)
    require "lutaml/model"
    result = {
      "worker" => "ruby",
      "tool_version" => defined?(Lutaml::Model::VERSION) ? Lutaml::Model::VERSION : nil,
      "cases" => [],
    }
    scratch_dir = job.fetch("scratch_dir")
    job.fetch("cases").each do |spec|
      result["cases"] << dispatch(spec, scratch_dir)
    end
    write_result(job.fetch("result_path"), result)
  end

  def dispatch(spec, scratch_dir)
    case spec.fetch("kind")
    when "xml" then run_xml_case(spec, scratch_dir)
    when "raw_xml" then run_raw_xml_case(spec, scratch_dir)
    when "format" then run_format_case(spec, scratch_dir)
    when "lml" then run_lml_case(spec, scratch_dir)
    when "standards" then run_standards_case(spec, scratch_dir)
    else
      failed_case(spec, ArgumentError.new("unknown case kind #{spec['kind'].inspect}"))
    end
  end
end

if $PROGRAM_NAME == __FILE__
  job = JSON.parse(File.read(ARGV.fetch(0), encoding: "UTF-8"))
  if job["mode"] == "startup"
    CompetitiveBenchRubyWorker.startup_case(job)
  else
    CompetitiveBenchRubyWorker.run(job)
  end
end
