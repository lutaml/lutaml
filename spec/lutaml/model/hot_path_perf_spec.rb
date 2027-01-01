# frozen_string_literal: true

require_relative "../../spec_helper"

module HotPathPerfSpec
  class PlainRecord < Lutaml::Model::Serializable
    # The allocation assertion isolates the walk mark table: reference
    # registration is a separate, model-independent cost that turns on
    # process-wide once any model uses a Reference attribute.
    skip_reference_registration

    attribute :name, :string
    attribute :tags, :string, collection: true

    json do
      map "name", to: :name
      map "tags", to: :tags
    end
  end

  class Record < Lutaml::Model::Serializable
    attribute :name, :string
    attribute :count, :integer, default: 5
    attribute :tags, :string, collection: true

    json do
      map "name", to: :name
      map "count", to: :count
      map "tags", to: :tags
    end
  end
end

RSpec.describe "Walk hydration hot-path caching" do
  def main_question_calls(&block)
    calls = 0
    trace = TracePoint.new(:call) do |tp|
      next unless tp.method_id == :main?
      next unless tp.defined_class == Lutaml::Context.singleton_class

      calls += 1
    end
    trace.enable(&block)
    calls
  end

  it "shares the frozen walk mark table without a per-instance Hash" do
    klass = HotPathPerfSpec::PlainRecord
    2.times { klass.allocate_for_walk(:default) }
    GC.start
    before = GC.stat(:total_allocated_objects)
    50.times { klass.allocate_for_walk(:default) }
    allocated = GC.stat(:total_allocated_objects) - before

    # One object per instance; a per-instance mark Hash would add 50 more.
    expect(allocated).to be <= 60
  end

  it "copies the shared mark table on the first differing mark" do
    first = HotPathPerfSpec::Record.allocate_for_walk(:default)
    second = HotPathPerfSpec::Record.allocate_for_walk(:default)

    expect(first.using_default?(:name)).to be(false)
    expect(first.using_default?(:count)).to be(true)
    expect(first.using_default?(:tags)).to be(false)

    first.using_default_for(:name)
    first.value_set_for(:count)

    expect(first.using_default?(:name)).to be(true)
    expect(first.using_default?(:count)).to be(false)
    expect(second.using_default?(:name)).to be(false)
    expect(second.using_default?(:count)).to be(true)
  end

  it "keeps each class's walk mark table distinct" do
    base = Class.new(Lutaml::Model::Serializable) do
      attribute :a, :string
    end
    sub = Class.new(base) do
      attribute :b, :string
    end

    base_walk = base.allocate_for_walk(:default)
    sub_walk = sub.allocate_for_walk(:default)

    expect(base_walk.using_default?(:a)).to be(false)
    expect(base_walk.using_default?(:b)).to be_nil
    expect(sub_walk.using_default?(:a)).to be(false)
    expect(sub_walk.using_default?(:b)).to be(false)
  end

  it "answers repeated default-register type and fast-scalar lookups without a main-Ractor check" do
    attr = HotPathPerfSpec::Record.attributes[:name]
    attr.type(:default)
    attr.fast_scalar_type(:default)

    calls = main_question_calls do
      100.times do
        attr.type(:default)
        attr.fast_scalar_type(:default)
      end
    end

    expect(calls).to eq(0)
  end
end
