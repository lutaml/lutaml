# frozen_string_literal: true

# A/B benchmark and gate for root-mapping key-value documents on the fused
# native lane.
#
#   ruby -Ilib bench/bench_native_kv_root_map.rb
#
# Compares the pure-Ruby lane against the native lane (strict, no fallbacks)
# on two root_mappings shapes: key-only and key/path/model. Prints CPU medians,
# GC allocations, and output digests, and exits non-zero when a gate fails.
# Prints SKIP (exit 0) when the optional native extension or its kv_fused
# capability is unavailable.

require "lutaml/model"
require "digest"
require "json"
require "yaml"

module NativeKvRootMapBench
  module Models
    class Detail < Lutaml::Model::Serializable
      attribute :label, :string
      attribute :note, :string

      key_value do
        map "label", to: :label
        map "note", to: :note
      end
    end

    class KeyEntry < Lutaml::Model::Serializable
      attribute :name, :string
      attribute :count, :integer

      key_value do
        map "name", to: :name
        map "count", to: :count
      end
    end

    class KeyOnly < Lutaml::Model::Serializable
      attribute :entries, KeyEntry, collection: true

      key_value do
        map to: :entries, root_mappings: { name: :key }
      end
    end

    class PathEntry < Lutaml::Model::Serializable
      attribute :id, :string
      attribute :count, :integer
      attribute :detail, Detail

      key_value do
        map "id", to: :id
        map "count", to: :count
        map "detail", to: :detail
      end
    end

    class PathModel < Lutaml::Model::Serializable
      attribute :entries, PathEntry, collection: true

      key_value do
        map to: :entries, root_mappings: {
          id: :key,
          count: ["meta", "count"],
          detail: "details",
        }
      end
    end
  end

  ENTRIES = Integer(ENV.fetch("ENTRIES", "512"))
  ITERATIONS = Integer(ENV.fetch("ITERS", "7"))
  PAIRS = Integer(ENV.fetch("PAIRS", "3"))

  GATES = {
    key_only: {
      # Key-only emission is allocation-bound (0.20x allocations); keep a
      # non-regression timing bound rather than a speedup floor.
      to_json: { speedup: 0.85, alloc: true },
      to_hash: { alloc: true },
      to_yaml: { alloc: true },
      from_json: { speedup: 1.2, alloc: true },
      from_hash: { speedup: 1.1, alloc: true },
      from_yaml: { alloc: true },
    },
    path_model: {
      to_json: { speedup: 1.15, alloc: true },
      to_hash: { speedup: 1.1, alloc: true },
      to_yaml: { speedup: 1.05, alloc: true },
      from_json: { speedup: 1.5, alloc: true },
      from_hash: { speedup: 1.5, alloc: true },
      from_yaml: { speedup: 1.3, alloc: true },
    },
  }.freeze

  module_function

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

  def configure_lane(lane)
    Lutaml::Model::Config.native_kv_lane = lane
    Lutaml::Model::Config.native_strict = true
    Lutaml::Model::Config.native_kv_min_nodes = 0
    Lutaml::Model::Config.native_kv_min_bytes = 0
  end

  def fixtures
    {
      key_only: [
        Models::KeyOnly,
        Models::KeyOnly.new(
          entries: Array.new(ENTRIES) do |index|
            Models::KeyEntry.new(name: "key_#{index}", count: index)
          end,
        ),
      ],
      path_model: [
        Models::PathModel,
        Models::PathModel.new(
          entries: Array.new(ENTRIES) do |index|
            Models::PathEntry.new(
              id: "path_#{index}",
              count: index,
              detail: Models::Detail.new(
                label: "L#{index}",
                note: "N#{index}",
              ),
            )
          end,
        ),
      ],
    }
  end

  def operations(model, object, json_text, data, yaml_text)
    {
      to_json: -> { model.to_json(object) },
      to_hash: -> { model.to_hash(object) },
      to_yaml: -> { model.to_yaml(object) },
      from_json: -> { model.from_json(json_text) },
      from_hash: -> { model.from_hash(data) },
      from_yaml: -> { model.from_yaml(yaml_text) },
    }
  end

  def paired_samples(iterations, callable)
    lanes = %i[ruby native]
    lanes.each do |lane|
      configure_lane(lane)
      5.times { callable.call }
    end
    GC.start
    samples = lanes.to_h { |lane| [lane, { cpu: [], alloc: [], digests: [] }] }
    iterations.times do |index|
      order = index.even? ? lanes : lanes.reverse
      order.each do |lane|
        configure_lane(lane)
        GC.start
        before = GC.stat(:total_allocated_objects)
        started = cpu_time
        output = callable.call
        elapsed = cpu_time - started
        allocated = GC.stat(:total_allocated_objects) - before
        samples[lane][:cpu] << elapsed
        samples[lane][:alloc] << allocated
        samples[lane][:digests] << digest(output)
      end
    end
    samples
  end

  def check_operation(shape, operation, iterations, gate, callable)
    samples = paired_samples(iterations, callable)
    ruby_cpu = samples[:ruby][:cpu]
    native_cpu = samples[:native][:cpu]
    r_cpu = median(ruby_cpu)
    n_cpu = median(native_cpu)
    r_alloc = median(samples[:ruby][:alloc])
    n_alloc = median(samples[:native][:alloc])
    ruby_digests = samples[:ruby][:digests]
    same = ruby_digests.uniq.size == 1 &&
      ruby_digests == samples[:native][:digests]
    speedup = median(ruby_cpu.zip(native_cpu).map { |r, n| r / n })
    alloc_ratio = n_alloc.to_f / r_alloc
    printf(
      "%<shape>-10s %<label>-10s ruby %<ruby>7.2fms %<ruby_alloc>6d allocs | " \
      "native %<native>7.2fms %<native_alloc>6d allocs | " \
      "speedup %<speedup>5.2fx alloc %<alloc>5.2fx digest %<same>s\n",
      shape: shape, label: operation, ruby: r_cpu * 1000, ruby_alloc: r_alloc,
      native: n_cpu * 1000, native_alloc: n_alloc,
      speedup: speedup, alloc: alloc_ratio, same: same
    )
    failures = []
    failures << "#{shape}/#{operation}: digest mismatch" unless same
    if gate[:speedup] && speedup < gate[:speedup]
      failures << "#{shape}/#{operation}: speedup #{speedup.round(2)}x < " \
                  "#{gate[:speedup]}x"
    end
    if gate[:alloc] && alloc_ratio > 1.0
      failures << "#{shape}/#{operation}: alloc ratio " \
                  "#{alloc_ratio.round(2)} > 1.0"
    end
    failures
  end

  def main
    Lutaml::Native.extension_loaded?
    unless Lutaml::Native.capability?(:kv_fused)
      puts "SKIP: native extension or kv_fused capability unavailable"
      return 0
    end

    failures = []
    fixtures.each do |shape, (model, object)|
      configure_lane(:ruby)
      json_text = model.to_json(object)
      data = JSON.parse(json_text)
      yaml_text = YAML.dump(data)
      operations(model, object, json_text, data, yaml_text).each do |op, fn|
        gate = GATES.fetch(shape).fetch(op)
        failures.concat(
          check_operation(shape, op, ITERATIONS * PAIRS, gate, fn),
        )
      end
    end

    if failures.empty?
      puts "PASS: root-mapping native KV lane gates satisfied"
      0
    else
      puts "FAIL:"
      failures.each { |failure| puts "  #{failure}" }
      1
    end
  end
end

exit(NativeKvRootMapBench.main) if $PROGRAM_NAME == __FILE__
