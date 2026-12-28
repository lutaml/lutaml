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
  MICRO_ROUNDS = (ENV["MICRO_ROUNDS"] || 10).to_i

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

  def run_pair(label, iterations, gates, &block)
    ruby_cpu = []
    native_cpu = []
    ruby_alloc = []
    native_alloc = []
    digests = []
    PAIRS.times do
      r_cpu, r_alloc, r_out = measure_with_output(:ruby, iterations, &block)
      n_cpu, n_alloc, n_out = measure_with_output(:native, iterations, &block)
      ruby_cpu << r_cpu
      native_cpu << n_cpu
      ruby_alloc << r_alloc
      native_alloc << n_alloc
      digests << [digest(r_out), digest(n_out)]
    end
    r_cpu = ruby_cpu.sort[PAIRS / 2]
    n_cpu = native_cpu.sort[PAIRS / 2]
    r_alloc = ruby_alloc.sort[PAIRS / 2]
    n_alloc = native_alloc.sort[PAIRS / 2]
    same = digests.all? { |a, b| a == b }
    speedup = r_cpu / n_cpu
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

  def measure_with_output(lane, iterations, strict: true, &block)
    Lutaml::Model::Config.native_kv_lane = lane
    Lutaml::Model::Config.native_strict = strict
    5.times(&block)
    GC.start
    cpu = []
    allocs = []
    output = nil
    iterations.times do
      GC.start
      before = GC.stat(:total_allocated_objects)
      start = cpu_time
      output = yield
      cpu << (cpu_time - start)
      allocs << (GC.stat(:total_allocated_objects) - before)
    end
    [cpu.sort[iterations / 2], allocs.sort[iterations / 2], output]
  end

  # The Ruby and auto lanes' median CPU times for one call, measured in
  # interleaved rounds. The micro gates time a sub-millisecond call
  # against a 5% margin: a lane measured after the other inherits a
  # different CPU state on a shared runner (single pairs read 1.00x to
  # 1.11x for the same code), so the lanes alternate every
  # MICRO_ROUNDS-th of the iterations and each median is taken over that
  # lane's own iterations.
  #
  # Returns [ruby_median, auto_median].
  def interleaved_medians(iterations, strict: true, &block)
    lanes = %i[ruby auto]
    per_round = [(iterations.to_f / MICRO_ROUNDS).ceil, 1].max
    times = lanes.to_h { |lane| [lane, []] }
    lanes.each do |lane|
      Lutaml::Model::Config.native_kv_lane = lane
      Lutaml::Model::Config.native_strict = strict
      5.times(&block)
    end
    GC.start
    MICRO_ROUNDS.times do
      lanes.each do |lane|
        Lutaml::Model::Config.native_kv_lane = lane
        Lutaml::Model::Config.native_strict = strict
        per_round.times do
          GC.start
          start = cpu_time
          yield
          times[lane] << (cpu_time - start)
        end
      end
    end
    lanes.map { |lane| times[lane].sort[times[lane].size / 2] }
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
    # measured interleaved (interleaved_medians).
    tiny_object = MODEL.from_json(tiny)
    Lutaml::Model::Config.native_kv_min_nodes = 16
    Lutaml::Model::Config.native_kv_min_bytes = 512
    tiny_ruby, tiny_auto = interleaved_medians(500, strict: false) do
      MODEL.to_json(tiny_object)
    end
    ratio = tiny_auto / tiny_ruby
    printf(
      "%<label>-10s ruby %<ruby>7.3fms | auto %<auto>7.3fms | ratio %<ratio>5.2fx\n",
      label: "tiny-json", ruby: tiny_ruby * 1000,
      auto: tiny_auto * 1000, ratio: ratio
    )
    failures << "tiny-json: auto #{ratio.round(2)}x slower than ruby" if ratio > 1.05

    # One-schema case: from_json must not fall below parity.
    one_ruby, one_cpu = interleaved_medians(50) { MODEL.from_json(one_schema) }
    ratio = one_cpu / one_ruby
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
