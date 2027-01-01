# frozen_string_literal: true

# A/B benchmark for value-level polymorphic mappings on the native KV lane.
#
#   bundle exec ruby -Ilib bench/bench_native_kv_polymorphic.rb
#
# Uses a synthetic Ceradoc-CoreModel-shaped recursive document: every node
# carries its `type` discriminator as a child field, the `children`
# collection is declared `polymorphic_class: true` and dispatches through
# a rule-level `polymorphic: { attribute: "type", class_map: ... }` config.
# Compares the pure-Ruby lane against the strict native lane (no
# fallbacks) on from_json/to_json and from_hash/to_hash: CPU medians, GC
# allocations, and output digests. Exits non-zero on a parity or
# eligibility failure; prints SKIP (exit 0) when the native extension or
# its kv_fused capability is unavailable.
#
# Environment:
#   NODES  approximate tree size (default 300)
#   ITERS  iterations per lane pair (default 7)
#   PAIRS  repeated pairs per operation (default 3)

require "lutaml/model"
require "digest"
require "json"

module NativeKvPolymorphicBench
  module Ceradoc
    TYPE_TO_CLASS = {} # rubocop:disable Style/MutableConstant -- populated below, frozen after
    POLYMORPHIC = { attribute: "type", class_map: TYPE_TO_CLASS }.freeze

    class Base < Lutaml::Model::Serializable
      attribute :type, :string,
                default: -> { self.class.name.split("::").last }
      attribute :id, :string
      attribute :title, :string
      attribute :children, Base, collection: true, polymorphic_class: true
      attribute :caption, Base, polymorphic_class: true
    end

    class DocumentBlock < Base; end

    class SectionBlock < Base
      attribute :level, :integer
    end

    class ParagraphBlock < Base
      attribute :text, :string
    end

    [Base, DocumentBlock, SectionBlock, ParagraphBlock].each do |klass|
      TYPE_TO_CLASS[klass.name.split("::").last] = klass.name
    end
    TYPE_TO_CLASS.freeze

    def self.declare(klass)
      attrs = klass.attributes
      polymorphic = POLYMORPHIC
      klass.key_value do
        map "type", to: :type, render_default: true
        attrs.each do |name, attr|
          next if name == :type

          model_typed = attr.type.is_a?(Class) &&
            attr.type < Lutaml::Model::Serializable
          options = { render_empty: true }
          options[:render_default] = true unless
            model_typed && !attr.collection?
          options[:polymorphic] = polymorphic if attr.polymorphic?
          map name.to_s, to: name, **options
        end
      end
    end

    [Base, DocumentBlock, SectionBlock, ParagraphBlock].each do |klass|
      declare(klass)
    end
  end

  MODEL = Ceradoc::DocumentBlock
  NODES = (ENV["NODES"] || 300).to_i
  ITERATIONS = (ENV["ITERS"] || 7).to_i
  PAIRS = (ENV["PAIRS"] || 3).to_i

  module_function

  # Deterministic Ceradoc-style tree. Sections recurse into mixed
  # sections/paragraphs; paragraphs may carry inline children; a few
  # nodes carry a singular caption and empty children.
  def document_hash(target_nodes)
    rng = Random.new(20_270_101)
    count = 0
    build_section = nil

    build_paragraph = lambda do |id|
      count += 1
      node = { "type" => "ParagraphBlock", "id" => "p#{id}" }
      node["text"] = rng.rand(2).zero? ? "" : "paragraph #{id}"
      node["children"] = [] if rng.rand(5).zero?
      node
    end

    build_children = lambda do |parent_id, depth|
      children = []
      child_count = 1 + rng.rand(3)
      child_count.times do |index|
        break if count >= target_nodes

        child_id = "#{parent_id}.#{index}"
        children << if depth.positive? && rng.rand(3).positive?
                      build_section.call(child_id, depth - 1)
                    else
                      build_paragraph.call(child_id)
                    end
      end
      children
    end

    build_section = lambda do |id, depth|
      count += 1
      node = {
        "type" => "SectionBlock",
        "id" => "s#{id}",
        "title" => "Section #{id}",
        "level" => 1 + rng.rand(3),
      }
      if rng.rand(4).zero?
        node["caption"] = build_paragraph.call("#{id}:caption")
      end
      node["children"] = build_children.call(id, depth)
      node
    end

    children = []
    until count >= target_nodes || children.size >= 4
      children << build_section.call("root#{children.size}", 5)
    end
    count += 1
    { "type" => "DocumentBlock", "id" => "root", "children" => children }
  end

  def count_nodes(value)
    return 0 unless value.is_a?(Hash)

    1 + Array(value["children"]).sum { |child| count_nodes(child) } +
      (value["caption"] ? count_nodes(value["caption"]) : 0)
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

  def paired_samples(iterations, strict:, &block)
    lanes = %i[ruby native]
    lanes.each do |lane|
      Lutaml::Model::Config.native_kv_lane = lane
      Lutaml::Model::Config.native_strict = strict
      5.times(&block)
    end
    GC.start
    samples = lanes.to_h { |lane| [lane, { cpu: [], alloc: [], digests: [] }] }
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
        samples[lane][:digests] << digest(output)
      end
    end
    samples
  end

  def run_pair(label, iterations, failures, &block)
    samples = paired_samples(iterations * PAIRS, strict: true, &block)
    ruby_cpu = samples[:ruby][:cpu]
    native_cpu = samples[:native][:cpu]
    r_cpu = median(ruby_cpu)
    n_cpu = median(native_cpu)
    r_alloc = median(samples[:ruby][:alloc])
    n_alloc = median(samples[:native][:alloc])
    same = samples[:ruby][:digests].uniq.size == 1 &&
      samples[:ruby][:digests] == samples[:native][:digests]
    speedup = median(ruby_cpu.zip(native_cpu).map { |r, n| r / n })
    alloc_ratio = n_alloc.to_f / r_alloc
    printf(
      "%<label>-10s ruby %<ruby>7.2fms %<ruby_alloc>8d allocs | " \
      "native %<native>7.2fms %<native_alloc>8d allocs | " \
      "speedup %<speedup>5.2fx alloc %<alloc>5.2fx digest %<same>s\n",
      label: label, ruby: r_cpu * 1000, ruby_alloc: r_alloc,
      native: n_cpu * 1000, native_alloc: n_alloc,
      speedup: speedup, alloc: alloc_ratio, same: same
    )
    failures << "#{label}: digest mismatch" unless same
  end

  def main
    Lutaml::Native.extension_loaded?
    unless Lutaml::Native.capability?(:kv_fused)
      puts "SKIP: native extension or kv_fused capability unavailable"
      return 0
    end

    doc = document_hash(NODES)
    json = JSON.generate(doc)
    nodes = count_nodes(doc)

    # The native plan must be eligible and emit/read through case plans.
    plan = Lutaml::Native.plan_for(MODEL, :json, :default)
    unless plan.is_a?(Lutaml::Native::PlanEntry) && plan.emit_fusible
      puts "FAIL: native plan not eligible: " \
           "#{plan.is_a?(Lutaml::Native::PlanFailure) ? plan.reason : plan.class}"
      return 1
    end

    Lutaml::Model::Config.native_kv_lane = :ruby
    Lutaml::Model::Config.native_strict = false
    object = MODEL.from_json(json)
    unless object.children.any?(Ceradoc::SectionBlock)
      puts "FAIL: synthetic corpus did not dispatch concrete children"
      return 1
    end

    failures = []
    run_pair(:from_json, ITERATIONS, failures) { MODEL.from_json(json) }
    run_pair(:to_json, ITERATIONS, failures) { MODEL.to_json(object) }
    run_pair(:from_hash, ITERATIONS, failures) { MODEL.from_hash(doc) }
    run_pair(:to_hash, ITERATIONS, failures) { MODEL.to_hash(object) }

    puts "corpus: #{nodes} nodes, #{json.bytesize} bytes"
    if failures.empty?
      puts "PASS: value-level polymorphic native lane parity"
      0
    else
      puts "FAIL:"
      failures.each { |failure| puts "  #{failure}" }
      1
    end
  end
end

exit(NativeKvPolymorphicBench.main) if $PROGRAM_NAME == __FILE__
