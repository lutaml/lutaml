# frozen_string_literal: true

# A/B benchmark and gate for the fused native key-value lane.
#
#   ruby -Ilib bench/bench_native_kv.rb
#
# Compares the pure-Ruby lane against the native lane (strict, no fallbacks)
# on the expressir-shaped fixture: CPU medians, GC allocations, and output
# digests. Also checks the tiny-document size gate and the one-schema case.
# Exits non-zero when a gate fails; prints SKIP (exit 0) when the optional
# native extension (or its kv_fused capability) is unavailable.

require "lutaml/model"
require "digest"
require "json"
require "yaml"

module NativeKvBench
  module Models
    class WhereRule < Lutaml::Model::Serializable
      attribute :label, :string
      key_value { map "label", to: :label }
    end

    class Attribute < Lutaml::Model::Serializable
      attribute :name, :string
      key_value { map "name", to: :name }
    end

    class Entity < Lutaml::Model::Serializable
      attribute :name, :string
      attribute :attributes, Attribute, collection: true
      attribute :where_rules, WhereRule, collection: true
      key_value do
        map "name", to: :name
        map "attributes", to: :attributes
        map "whereRules", to: :where_rules
      end
    end

    class TypeDecl < Lutaml::Model::Serializable
      attribute :name, :string
      attribute :where_rules, WhereRule, collection: true
      key_value do
        map "name", to: :name
        map "whereRules", to: :where_rules
      end
    end

    class FunctionDecl < Lutaml::Model::Serializable
      attribute :name, :string
      attribute :parameters, :string, collection: true
      key_value do
        map "name", to: :name
        map "parameters", to: :parameters
      end
    end

    class ProcedureDecl < Lutaml::Model::Serializable
      attribute :name, :string
      attribute :parameters, :string, collection: true
      key_value do
        map "name", to: :name
        map "parameters", to: :parameters
      end
    end

    class RuleDecl < Lutaml::Model::Serializable
      attribute :name, :string
      attribute :where_rules, WhereRule, collection: true
      key_value do
        map "name", to: :name
        map "whereRules", to: :where_rules
      end
    end

    class SubtypeConstraintDecl < Lutaml::Model::Serializable
      attribute :name, :string
      key_value { map "name", to: :name }
    end

    class ConstantDecl < Lutaml::Model::Serializable
      attribute :name, :string
      key_value { map "name", to: :name }
    end

    class Schema < Lutaml::Model::Serializable
      attribute :name, :string
      attribute :version, :string
      attribute :entities, Entity, collection: true
      attribute :types, TypeDecl, collection: true
      attribute :functions, FunctionDecl, collection: true
      attribute :procedures, ProcedureDecl, collection: true
      attribute :rules, RuleDecl, collection: true
      attribute :subtype_constraints, SubtypeConstraintDecl, collection: true
      attribute :constants, ConstantDecl, collection: true
      key_value do
        map "name", to: :name
        map "version", to: :version
        map "entities", to: :entities
        map "types", to: :types
        map "functions", to: :functions
        map "procedures", to: :procedures
        map "rules", to: :rules
        map "subtypeConstraints", to: :subtype_constraints
        map "constants", to: :constants
      end
    end

    class Repository < Lutaml::Model::Serializable
      attribute :schemas, Schema, collection: true
      key_value { map "schemas", to: :schemas }
    end
  end

  MODEL = Models::Repository
  FIXTURE_ENV = "EXPRESSIR_KV_FIXTURE"
  ITERATIONS = (ENV["ITERS"] || 7).to_i
  PAIRS = (ENV["PAIRS"] || 3).to_i

  module_function

  def fixture_json
    candidates = [
      ENV.fetch(FIXTURE_ENV, nil),
      File.expand_path("../lutaml-rs/bench/fixtures/expressir_kv.json", __dir__),
    ].compact
    path = candidates.find { |candidate| File.file?(candidate) }
    return File.read(path) if path

    generated_fixture
  end

  def generated_fixture
    schemas = Array.new(16) do |schema_index|
      entities = Array.new(24) do |entity_index|
        attributes = Array.new(8) { |attr_index| { "name" => "attr_#{schema_index}_#{entity_index}_#{attr_index}" } }
        entity = {
          "name" => "Entity_#{schema_index}_#{entity_index}",
          "attributes" => attributes,
        }
        entity["whereRules"] = [{ "label" => "wr_#{entity_index}" }] if entity_index.even?
        entity
      end
      schema = {
        "name" => "Schema_#{format('%02d', schema_index)}",
        "entities" => entities,
      }
      schema["version"] = "1.0.#{schema_index}" if schema_index.even?
      schema
    end
    JSON.generate("schemas" => schemas)
  end

  def cpu_time
    Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID)
  end

  def digest(value)
    text = value.is_a?(String) ? value : value.inspect
    Digest::SHA256.hexdigest(text)
  end

  def median(values)
    sorted = values.sort
    mid = sorted.size / 2
    sorted.size.odd? ? sorted[mid] : (sorted[mid - 1] + sorted[mid]) / 2.0
  end

  # Measure lanes one adjacent call at a time, alternating which lane goes
  # first, so frequency/load drift affects both lanes within the same pair.
  # Returns lane => { cpu: [...], alloc: [...], digests: [...] }.
  def paired_samples(lanes, iterations, strict: true, digest_output: false, &block)
    lanes.each do |lane|
      Lutaml::Model::Config.native_kv_lane = lane
      Lutaml::Model::Config.native_strict = strict
      5.times(&block)
    end
    GC.start
    samples = lanes.to_h do |lane|
      [lane, { cpu: [], alloc: [], digests: [] }]
    end
    iterations.times do |index|
      order = index.even? ? lanes : lanes.reverse
      order.each do |lane|
        Lutaml::Model::Config.native_kv_lane = lane
        Lutaml::Model::Config.native_strict = strict
        GC.start
        before = GC.stat(:total_allocated_objects)
        started = cpu_time
        output = yield
        elapsed = cpu_time - started
        allocated = GC.stat(:total_allocated_objects) - before
        samples[lane][:cpu] << elapsed
        samples[lane][:alloc] << allocated
        samples[lane][:digests] << digest(output) if digest_output
      end
    end
    samples
  end

  def paired_ratio(samples, numerator, denominator)
    numerator_times = samples[numerator][:cpu]
    denominator_times = samples[denominator][:cpu]
    median(numerator_times.zip(denominator_times).map { |n, d| n / d })
  end

  def run_pair(label, iterations, gates, &block)
    iterations *= PAIRS
    samples = paired_samples(%i[ruby native], iterations, digest_output: true, &block)
    ruby_cpu = samples[:ruby][:cpu]
    native_cpu = samples[:native][:cpu]
    r_cpu = median(ruby_cpu)
    n_cpu = median(native_cpu)
    r_alloc = median(samples[:ruby][:alloc])
    n_alloc = median(samples[:native][:alloc])
    ruby_digests = samples[:ruby][:digests]
    same = ruby_digests.uniq.size == 1 && ruby_digests == samples[:native][:digests]
    speedup = median(ruby_cpu.zip(native_cpu).map { |r, n| r / n })
    alloc_ratio = n_alloc.to_f / r_alloc
    printf(
      "%<label>-10s ruby %<ruby>7.2fms %<ruby_alloc>7d allocs | " \
      "native %<native>7.2fms %<native_alloc>7d allocs | " \
      "speedup %<speedup>5.2fx alloc %<alloc>5.2fx digest %<same>s\n",
      label: label, ruby: r_cpu * 1000, ruby_alloc: r_alloc,
      native: n_cpu * 1000, native_alloc: n_alloc,
      speedup: speedup, alloc: alloc_ratio, same: same
    )
    failures = []
    failures << "#{label}: digest mismatch" unless same
    failures << "#{label}: speedup #{speedup.round(2)}x < #{gates[:speedup]}x" if gates[:speedup] && speedup < gates[:speedup]
    failures << "#{label}: alloc ratio #{alloc_ratio.round(2)} > 1.0" if gates[:alloc] && alloc_ratio > 1.0
    failures
  end

  def main
    Lutaml::Native.extension_loaded?
    unless Lutaml::Native.capability?(:kv_fused)
      puts "SKIP: native extension or kv_fused capability unavailable"
      return 0
    end

    json = fixture_json
    data = JSON.parse(json)
    yaml_text = YAML.dump(data)
    one_schema = JSON.generate("schemas" => [data["schemas"].first])
    tiny = '{"schemas":[{"name":"S","version":"1","entities":[{"name":"E","attributes":[{"name":"a"},{"name":"b"}]}]}]}'

    failures = []
    %i[from_json to_json to_hash from_yaml to_yaml from_hash].each do |op|
      gates = case op
              when :from_json then { speedup: 1.6, alloc: true }
              when :to_json then { speedup: 2.0, alloc: true }
              when :to_hash then { alloc: true }
              when :to_yaml then { alloc: true }
              else { alloc: true }
              end
      failure =
        case op
        when :from_json
          run_pair(op, ITERATIONS, gates) { MODEL.from_json(json) }
        when :from_hash
          run_pair(op, ITERATIONS, gates) { MODEL.from_hash(data) }
        when :from_yaml
          run_pair(op, ITERATIONS, gates) { MODEL.from_yaml(yaml_text) }
        else
          object = MODEL.from_json(json)
          run_pair(op, ITERATIONS, gates) do
            case op
            when :to_json then MODEL.to_json(object)
            when :to_hash then MODEL.to_hash(object)
            else MODEL.to_yaml(object)
            end
          end
        end
      failures.concat(Array(failure))
    end

    # Tiny document gate: auto mode must not be slower than the Ruby lane.
    # The call takes ~0.4 ms against a 5% margin, so the lanes are
    # measured in adjacent alternating pairs.
    tiny_object = MODEL.from_json(tiny)
    Lutaml::Model::Config.native_kv_min_nodes = 16
    Lutaml::Model::Config.native_kv_min_bytes = 512
    tiny_samples = paired_samples(%i[ruby auto], 500, strict: false) do
      MODEL.to_json(tiny_object)
    end
    tiny_ruby = median(tiny_samples[:ruby][:cpu])
    tiny_auto = median(tiny_samples[:auto][:cpu])
    ratio = paired_ratio(tiny_samples, :auto, :ruby)
    printf(
      "%<label>-10s ruby %<ruby>7.3fms | auto %<auto>7.3fms | ratio %<ratio>5.2fx\n",
      label: "tiny-json", ruby: tiny_ruby * 1000,
      auto: tiny_auto * 1000, ratio: ratio
    )
    failures << "tiny-json: auto #{ratio.round(2)}x slower than ruby" if ratio > 1.05

    # One-schema case: from_json must not fall below parity.
    one_samples = paired_samples(%i[ruby auto], 50) { MODEL.from_json(one_schema) }
    one_ruby = median(one_samples[:ruby][:cpu])
    one_cpu = median(one_samples[:auto][:cpu])
    ratio = paired_ratio(one_samples, :auto, :ruby)
    printf(
      "%<label>-10s ruby %<ruby>7.3fms | auto %<auto>7.3fms | ratio %<ratio>5.2fx\n",
      label: "one-schema", ruby: one_ruby * 1000,
      auto: one_cpu * 1000, ratio: ratio
    )
    failures << "one-schema: auto #{ratio.round(2)}x slower than ruby" if ratio > 1.05

    if failures.empty?
      puts "PASS: native KV lane gates satisfied"
      0
    else
      puts "FAIL:"
      failures.each { |failure| puts "  #{failure}" }
      1
    end
  end
end

exit(NativeKvBench.main) if $PROGRAM_NAME == __FILE__
