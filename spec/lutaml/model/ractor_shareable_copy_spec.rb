# frozen_string_literal: true

require "spec_helper"

# shareable_copy builds global read-only content while model classes are
# defined. A class graph's autoload chain can already have filled most of
# the thread's stack when the copy runs — the sts model graph does on the
# 1 MB Windows thread stack — so the walk is
# iterative and keyed by identity instead of recursing through the data.
RSpec.describe "Lutaml::Context.shareable_copy" do
  before do
    skip "Ractor is required" unless Lutaml::Context.available?
  end

  def build_deep_hash(levels)
    root = {}
    cursor = root
    levels.times do
      node = {}
      cursor[:n] = node
      cursor = node
    end
    root
  end

  # How many nested hash levels the platform's thread stack holds for a
  # recursive copy shaped like the former implementation. The stack test
  # below scales its depth from this so it holds on every platform.
  def thread_copy_capacity
    deepest = 0
    probe = lambda do |node, level|
      deepest = level if level > deepest
      node.each_with_object({}) do |(key, item), copy|
        copy[key] = item.is_a?(Hash) ? probe.call(item, level + 1) : item
      end
    end
    thread = Thread.new do
      probe.call(build_deep_hash(100_000), 0)
    rescue SystemStackError
      nil
    end
    thread.join
    deepest
  end

  # Consume stack the way a class-definition autoload chain does: nested
  # Ruby frames around C-yield calls.
  def consume_stack(levels, &block)
    return yield if levels <= 0

    [nil].each_with_object({}) do |_, _|
      consume_stack(levels - 1, &block)
    end
  end

  it "copies containers, strings and times into a frozen shareable graph" do
    text = +"mutable"
    stamp = Time.now
    source = { "first" => [text, { nested: [1, :two] }], "second" => stamp }

    copied = Lutaml::Context.shareable_copy(source)

    expect(copied).not_to equal(source)
    expect(copied.keys).to eq(["first", "second"])
    expect(copied["first"][0]).to eq("mutable")
    expect(copied["first"][0]).not_to equal(text)
    expect(copied["first"][0]).to be_frozen
    expect(copied["second"]).not_to equal(stamp)
    expect(copied["second"]).to be_frozen
    expect(text).not_to be_frozen
    expect(stamp).not_to be_frozen
    expect(Ractor.shareable?(copied)).to be(true)
  end

  it "keeps shared references shared and preserves cycles" do
    inner = { label: +"shared" }
    shared = Lutaml::Context.shareable_copy({ a: inner, b: inner })
    expect(shared[:a]).to equal(shared[:b])
    expect(shared[:a]).to be_frozen

    cyclic = {}
    cyclic[:self] = cyclic
    cyclic_copy = Lutaml::Context.shareable_copy(cyclic)
    expect(cyclic_copy[:self]).to equal(cyclic_copy)
    expect(cyclic_copy).to be_frozen
    expect(Ractor.shareable?(cyclic_copy)).to be(true)

    array_a = []
    array_b = [array_a]
    array_a << array_b
    array_copy = Lutaml::Context.shareable_copy([array_a, array_b])
    expect(array_copy[0][0]).to equal(array_copy[1])
    expect(Ractor.shareable?(array_copy)).to be(true)
  end

  it "copies a deeply nested structure without recursing" do
    levels = 12_000
    copied = Lutaml::Context.shareable_copy(build_deep_hash(levels))

    depth = 0
    cursor = copied
    while cursor.key?(:n)
      depth += 1
      cursor = cursor[:n]
    end

    expect(depth).to eq(levels)
    expect(cursor).to be_frozen
    expect(Ractor.shareable?(copied)).to be(true)
  end

  it "publishes from a thread whose stack is nearly full" do
    capacity = thread_copy_capacity
    payload_depth = [(capacity * 0.6).to_i, 20].max
    descend = (capacity * 0.7).to_i

    source = build_deep_hash(payload_depth)
    outcome = nil
    thread = Thread.new do
      consume_stack(descend) { outcome = Lutaml::Context.publish(source) }
    rescue SystemStackError
      outcome = :stack_error
    end
    thread.join

    expect(outcome).not_to eq(:stack_error)
    expect(Ractor.shareable?(outcome)).to be(true)
  end
end
