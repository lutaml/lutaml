# frozen_string_literal: true

# Incremental projection (delta put) benchmark.
#
# Compares a leaf edit projected through delta put against a full
# `to_hash` emission of the same document, on a seeded synthetic
# key-value corpus (deterministic; no external fixtures).
#
# Usage: bundle exec ruby bench/bench_delta_put.rb [ENTRIES] [ITERATIONS]

require "bundler/setup"
$LOAD_PATH.unshift(File.expand_path("../lib", __dir__))
require "lutaml/model"

module DeltaPutBench
  class Entry < Lutaml::Model::Serializable
    attribute :name, :string
    attribute :value, :integer
    attribute :active, :boolean
    attribute :tags, :string, collection: true

    key_value do
      map "name", to: :name
      map "value", to: :value
      map "active", to: :active
      map "tags", to: :tags
    end
  end

  class Meta < Lutaml::Model::Serializable
    attribute :language, :string
    attribute :source, :string
    attribute :revision, :integer

    key_value do
      map "language", to: :language
      map "source", to: :source
      map "revision", to: :revision
    end
  end

  class Doc < Lutaml::Model::Serializable
    attribute :id, :string
    attribute :status, :string, values: %w[draft published withdrawn]
    attribute :score, :float
    attribute :meta, Meta
    attribute :entries, Entry, collection: true

    key_value do
      map "id", to: :id
      map "status", to: :status
      map "score", to: :score
      map "meta", to: :meta
      map "entries", to: :entries
    end
  end

  module_function

  def corpus(entries, seed: 42)
    rng = Random.new(seed)
    Doc.new(
      id: "doc-0",
      status: "published",
      score: 12.5,
      meta: Meta.new(language: "en", source: "bench", revision: 1),
      entries: Array.new(entries) do |index|
        Entry.new(
          name: "entry-#{index}",
          value: rng.rand(10_000),
          active: rng.rand(2).zero?,
          tags: Array.new(1 + rng.rand(3)) do |tag|
            "tag-#{rng.rand(30)}-#{tag}"
          end,
        )
      end,
    )
  end

  def measure(times = 5)
    samples_t = []
    samples_a = []
    times.times do
      GC.start
      a0 = GC.stat[:total_allocated_objects]
      t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      yield
      t1 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      a1 = GC.stat[:total_allocated_objects]
      samples_t << (t1 - t0)
      samples_a << (a1 - a0)
    end
    [samples_t.min, samples_a.min]
  end
end

if $PROGRAM_NAME == __FILE__
  entries = (ARGV[0] || 5_000).to_i
  iterations = (ARGV[1] || 5).to_i
  doc = DeltaPutBench.corpus(entries)

  puts "delta put bench: #{entries} entries, #{iterations} iters"
  previous = doc.to_hash

  # Warm the transformation/delta caches.
  doc.entries[entries / 2].value = -1
  DeltaPutBench::Doc.delta_put(previous, doc)
  doc.to_hash
  previous = doc.to_hash

  delta_t, delta_a = DeltaPutBench.measure(iterations) do
    doc.entries[entries / 2].value = rand(10_000)
    result = DeltaPutBench::Doc.delta_put(previous, doc)
    previous = result
  end

  doc.entries[entries / 2].value = 0
  full_t, full_a = DeltaPutBench.measure(iterations) do
    doc.to_hash
  end

  puts format(
    "full put:   %<time>8.3f ms  %<alloc>10d allocs",
    time: full_t * 1000, alloc: full_a,
  )
  puts format(
    "delta put:  %<time>8.3f ms  %<alloc>10d allocs",
    time: delta_t * 1000, alloc: delta_a,
  )
  puts format(
    "ratio:      time %<time>6.2f%%  allocs %<alloc>6.2f%%",
    time: delta_t / full_t * 100,
    alloc: delta_a.to_f / full_a * 100,
  )
end
