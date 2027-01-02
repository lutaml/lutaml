# frozen_string_literal: true

require_relative "../../spec_helper"

module WalkConstructionMemoSpec
  class Standard < Lutaml::Model::Serializable
    attribute :name, :string
  end
end

RSpec.describe "Walk construction introspection memoization" do
  def reflection_calls(&block)
    calls = []
    trace = TracePoint.new(:c_call) do |tp|
      next unless %i[instance_method method].include?(tp.method_id)

      calls << tp.method_id
    end
    trace.enable(&block)
    calls
  end

  it "memoizes false results for a standard Serializable model" do
    klass = Class.new(Lutaml::Model::Serializable) do
      attribute :name, :string
    end

    expect(klass.constructs_through_initialize?).to be(false)
    expect(klass.constructs_through_custom_new?).to be(false)

    results = []
    calls = reflection_calls do
      25.times do
        results << klass.constructs_through_initialize?
        results << klass.constructs_through_custom_new?
      end
    end

    expect(results.uniq).to eq([false])
    expect(calls).to be_empty
  end

  it "memoizes true custom-initialize results and false custom-new results" do
    klass = Class.new(Lutaml::Model::Serializable) do
      attribute :name, :string

      def initialize(*args, **kwargs)
        super
      end
    end

    expect(klass.constructs_through_initialize?).to be(true)
    expect(klass.constructs_through_custom_new?).to be(false)

    results = []
    calls = reflection_calls do
      25.times do
        results << klass.constructs_through_initialize?
        results << klass.constructs_through_custom_new?
      end
    end

    expect(results.uniq).to eq([true, false])
    expect(calls).to be_empty
  end

  it "memoizes a custom self.new result" do
    klass = Class.new(Lutaml::Model::Serializable) do
      attribute :name, :string

      def self.new(*args, **kwargs)
        super
      end
    end

    expect(klass.constructs_through_initialize?).to be(false)
    expect(klass.constructs_through_custom_new?).to be(true)

    calls = reflection_calls do
      25.times do
        klass.constructs_through_initialize?
        klass.constructs_through_custom_new?
      end
    end

    expect(calls).to be_empty
  end

  it "recomputes per class across subclasses and included initialize modules" do
    standard = Class.new(Lutaml::Model::Serializable) do
      attribute :name, :string
    end
    custom_init = Class.new(Lutaml::Model::Serializable) do
      attribute :name, :string

      def initialize(*args, **kwargs)
        super
      end
    end
    custom_new = Class.new(Lutaml::Model::Serializable) do
      attribute :name, :string

      def self.new(*args, **kwargs)
        super
      end
    end
    module_init = Module.new do
      def initialize(*args, **kwargs)
        super
      end
    end
    subclass_standard = Class.new(standard)
    subclass_custom_init = Class.new(custom_init) do
      attribute :other, :string
    end
    subclass_custom_new = Class.new(custom_new)
    module_class = Class.new(Lutaml::Model::Serializable) do
      attribute :name, :string
      include module_init
    end

    expect(standard.constructs_through_initialize?).to be(false)
    expect(subclass_standard.constructs_through_initialize?).to be(false)
    expect(custom_init.constructs_through_initialize?).to be(true)
    expect(subclass_custom_init.constructs_through_initialize?).to be(true)
    expect(custom_new.constructs_through_initialize?).to be(false)
    expect(custom_new.constructs_through_custom_new?).to be(true)
    expect(subclass_custom_new.constructs_through_custom_new?).to be(true)
    expect(module_class.constructs_through_initialize?).to be(true)

    # Each class's memo is its own, not inherited from an ancestor.
    expect(subclass_standard.constructs_through_initialize?).to be(false)
    expect(custom_init.constructs_through_initialize?).to be(true)
    expect(subclass_custom_init.constructs_through_initialize?).to be(true)
  end

  it "memoizes false results in a worker Ractor" do
    skip_without_ractor_workers
    skip "Ractor::Port is required" unless defined?(Ractor::Port)

    ractor = Ractor.new(WalkConstructionMemoSpec::Standard) do |model|
      first = model.constructs_through_initialize?
      second = model.constructs_through_custom_new?
      calls = []
      trace = TracePoint.new(:c_call) do |tp|
        next unless %i[instance_method method].include?(tp.method_id)

        calls << tp.method_id
      end
      results = []
      trace.enable do
        10.times do
          results << model.constructs_through_initialize?
          results << model.constructs_through_custom_new?
        end
      end
      [first, second, results.uniq, calls]
    end
    result = ractor.respond_to?(:value) ? ractor.value : ractor.take

    expect(result).to eq([false, false, [false], []])
  end
end
