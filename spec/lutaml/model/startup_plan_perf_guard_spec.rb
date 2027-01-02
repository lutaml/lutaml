# frozen_string_literal: true

require "spec_helper"
require "open3"
require "rbconfig"

# Cold-start loading and plan-compilation regression guards.
#
# These examples assert load-shape and allocation facts, not wall-clock
# times: the eager require of the XML engine stack, format adapters,
# built-in types, attribute metadata, and concurrent-ruby were each
# several tens of milliseconds once, and a plan compile's allocation
# count is deterministic on a given source.
module StartupPlanGuardFixture
  LIB = File.expand_path("../../../lib", __dir__)

  class Leaf < Lutaml::Model::Serializable
    attribute :name, :string

    xml do
      element "leaf"
      map_attribute "name", to: :name
    end

    key_value { map "name", to: :name }
  end

  class Container < Lutaml::Model::Serializable
    attribute :name, :string
    attribute :leaves, Leaf, collection: true

    xml do
      element "container"
      map_attribute "name", to: :name
      map_element "leaf", to: :leaves
    end

    key_value do
      map "name", to: :name
      map "leaves", to: :leaves
    end
  end

  class Root < Lutaml::Model::Serializable
    attribute :name, :string
    attribute :containers, Container, collection: true

    xml do
      element "root"
      map_attribute "name", to: :name
      map_element "container", to: :containers
    end

    key_value do
      map "name", to: :name
      map "containers", to: :containers
    end
  end

  class ProbeNamespace < Lutaml::Xml::Namespace
    uri "urn:example:startup-guard"
    prefix_default "sg"
  end

  class NsLeaf < Lutaml::Model::Serializable
    attribute :id, :integer
    attribute :title, :string

    xml do
      element "leaf"
      namespace ProbeNamespace
      map_attribute "id", to: :id
      map_element "title", to: :title
    end
  end

  class NsRoot < Lutaml::Model::Serializable
    attribute :name, :string
    attribute :leaves, NsLeaf, collection: true

    xml do
      element "root"
      namespace ProbeNamespace
      map_attribute "name", to: :name
      map_element "leaf", to: :leaves
    end

    key_value do
      map "name", to: :name
      map "leaves", to: :leaves
    end
  end

  class PolyBase < Lutaml::Model::Serializable
    attribute :type, :string
    attribute :id, :string

    key_value do
      map "type", to: :type
      map "id", to: :id
    end
  end

  class PolyA < PolyBase
    attribute :text, :string

    key_value do
      map "type", to: :type
      map "id", to: :id
      map "text", to: :text
    end
  end

  class PolyB < PolyBase
    attribute :level, :integer

    key_value do
      map "type", to: :type
      map "id", to: :id
      map "level", to: :level
    end
  end

  POLYMORPHIC_MAP = {
    attribute: "type",
    class_map: { "a" => PolyA, "b" => PolyB },
  }.freeze

  class PolyHolder < Lutaml::Model::Serializable
    attribute :items, PolyBase, collection: true

    key_value do
      map "items", to: :items, polymorphic: POLYMORPHIC_MAP
    end
  end

  XSD_DOC = <<~XSD
    <xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
      <xs:element name="root" type="RootType"/>
      <xs:complexType name="RootType">
        <xs:sequence>
          <xs:element name="name" type="xs:string"/>
        </xs:sequence>
        <xs:attribute name="id" type="xs:ID"/>
      </xs:complexType>
    </xs:schema>
  XSD

  LML_SOURCE = <<~LML
    models StartupGuardModels {
      class Document {
        attribute id {
          type String
          cardinality 1
        }
        attribute title {
          type String
          cardinality 1
        }
        attribute body {
          type String
          cardinality 0..1
        }
      }
    }
  LML

  module_function

  def run_fresh(script)
    stdout, stderr, status = Open3.capture3(
      RbConfig.ruby, "-I", LIB, "-e", script
    )
    raise "subprocess failed:\n#{stdout}\n#{stderr}" unless status.success?

    stdout
  end

  def reset_plan_caches!
    Lutaml::Model::GlobalContext.clear_caches
    Lutaml::Model::TransformationRegistry.instance.clear
    Lutaml::KeyValue::Transform::KV_GROUP_PLANS.clear
    Lutaml::KeyValue::Transform::KV_WALK_PLANS.clear
    if defined?(Lutaml::Xml::Leptris::PlanCompiler)
      Lutaml::Xml::Leptris::PlanCompiler.invalidate_all!
    end
    Lutaml::Native.clear_cached_plans! if defined?(Lutaml::Native)
  end

  def warm_plan_paths!
    require "lutaml/lml"
    reset_plan_caches!
    Lutaml::KeyValue::Transform.kv_group_plan(Root, :json, nil)
    Lutaml::Native::PlanBuilder.build(Root, :json, nil)
    Lutaml::Xml::Leptris::PlanCompiler.compile(Root, nil)
    Root.from_hash(
      "name" => "r",
      "containers" => [{ "name" => "c", "leaves" => [{ "name" => "l" }] }],
    )
    Root.from_xml(
      '<root name="r"><container name="c"><leaf name="l"/></container></root>',
    )
    Root.new(
      name: "r",
      containers: [Container.new(name: "c",
                                 leaves: [Leaf.new(name: "l")])],
    ).to_xml
    schema = Lutaml::Xml::Schema::XsdSchema.generate(Root)
    Lutaml::Model::Schema::XmlCompiler.to_models(schema)
    Lutaml::Lml.compile(LML_SOURCE, namespace: "StartupPlanGuardWarm#{rand(1_000_000)}")
  end

  def allocations_of
    GC.start
    before = GC.stat(:total_allocated_objects)
    yield
    GC.stat(:total_allocated_objects) - before
  end
end

RSpec.describe "cold-start loading and plan compile guards" do
  describe "require load shape" do
    it "does not load the XML engine stack, adapters or builtin types" do
      output = StartupPlanGuardFixture.run_fresh(<<~'RUBY')
        require "lutaml/model"
        loaded = $LOADED_FEATURES
        forbidden = {
          "leptris gem" => %r{/leptris/},
          "ffi" => %r{/ffi/},
          "precono" => %r{/precono/},
          "moxml adapter" => %r{moxml/adapter/},
          "moxml config" => %r{moxml/config\.rb\z},
          "stdlib json" => %r{/ruby/[^/]+/json\.rb\z},
          "stdlib yaml" => %r{/ruby/[^/]+/yaml\.rb\z},
          "psych" => %r{/psych/},
          "concurrent-ruby" => %r{/concurrent-ruby/},
          "attribute metadata" => %r{/lutaml/model/attribute\.rb\z},
          "format implementation" =>
            %r{/lutaml/(json|yaml|xml)/(adapter|mapping|model_transform)/},
        }
        # moxml 0.6.98 preloads its own global content on Ruby < 3.4
        # (Config, Diagnostics/Precono, and Moxml::Entity's digest);
        # those belong to moxml's load, not Lutaml's, so assert them
        # absent only where moxml stays lazy.
        major, minor = RUBY_VERSION.split(".").map(&:to_i)
        moxml_lazy = major > 3 || (major == 3 && minor >= 4)
        unless moxml_lazy
          forbidden.delete("precono")
          forbidden.delete("moxml config")
        end
        bad = forbidden.select do |_, pattern|
          loaded.any? { |feature| feature.match?(pattern) }
        end
        abort("eagerly loaded: #{bad.keys.join(", ")}") unless bad.empty?
        abort("Uri type resolved eagerly") if Lutaml::Model::Type.autoload?(:Uri).nil?
        abort("json format not registered") unless
          Lutaml::Model::FormatRegistry.registered?(:json)
        abort("xml format not registered") unless
          Lutaml::Model::FormatRegistry.registered?(:xml)
        abort("digest loaded eagerly") if moxml_lazy && defined?(::Digest)
        puts "OK"
      RUBY

      expect(output).to include("OK")
    end

    it "loads engines and applies lenient XML config on first use" do
      output = StartupPlanGuardFixture.run_fresh(<<~'RUBY')
        require "lutaml/model"
        major, minor = RUBY_VERSION.split(".").map(&:to_i)
        if major > 3 || (major == 3 && minor >= 4)
          abort("moxml config loaded before XML use") if
            $LOADED_FEATURES.any? { |f| f.include?("moxml/config.rb") }
        end
        class StartupGuardProbe < Lutaml::Model::Serializable
          attribute :name, :string
          json { map "name", to: :name }
          xml { element "probe"; map_element "name", to: :name }
        end
        parsed = StartupGuardProbe.from_json('{"name":"n"}')
        abort("json parse failed") unless parsed.name == "n"
        abort("concurrent loaded by json") if defined?(Concurrent)
        abort("xml engine loaded by json") if
          $LOADED_FEATURES.any? { |f| f.include?("moxml/adapter/leptris") }
        xml = StartupGuardProbe.new(name: "n").to_xml
        abort("xml serialization failed") unless xml.include?("<name>n</name>")
        mode = Moxml::Config.default.namespace_validation_mode
        abort("lenient validation not applied: #{mode}") unless mode == :lenient
        abort("concurrent loaded by xml") if defined?(Concurrent)
        puts "OK"
      RUBY

      expect(output).to include("OK")
    end

    it "enters the XML plan lane on the first parse with lazy engine loading" do
      output = StartupPlanGuardFixture.run_fresh(<<~RUBY)
        require "lutaml/model"
        class FirstParsePlanProbe < Lutaml::Model::Serializable
          attribute :name, :string
          xml do
            element "probe"
            map_element "name", to: :name
          end
        end
        parsed = FirstParsePlanProbe.from_xml("<probe><name>n</name></probe>")
        abort("parse failed") unless parsed.name == "n"
        abort("plan lane skipped on first parse") unless
          defined?(Lutaml::Xml::Leptris::PlanHydrator)
        xml = parsed.to_xml
        abort("serialization failed") unless xml.include?("<name>n</name>")
        abort("plan serializer skipped on first serialization") unless
          defined?(Lutaml::Xml::Leptris::PlanSerializer)
        puts "OK"
      RUBY

      expect(output).to include("OK")
    end
  end

  describe "plan compilation allocation guards" do
    before do
      StartupPlanGuardFixture.warm_plan_paths!
      StartupPlanGuardFixture.reset_plan_caches!
    end

    it "compiles the KV group plan with a bounded allocation count" do
      plan = nil
      allocs = StartupPlanGuardFixture.allocations_of do
        plan = Lutaml::KeyValue::Transform.kv_group_plan(
          StartupPlanGuardFixture::Root, :json, nil
        )
      end

      expect(plan).to be_truthy
      expect(allocs).to be < 1000
    end

    it "shares one KV group plan across concurrent first builds" do
      verdicts = Array.new(8) do
        Thread.new do
          Lutaml::KeyValue::Transform.kv_group_plan(
            StartupPlanGuardFixture::Root, :json, nil
          )
        end
      end.map(&:value)

      expect(verdicts).to all(be_truthy)
      expect(verdicts.map(&:object_id).uniq.length).to eq(1)
    end

    it "hits the KV group plan cache without recompiling" do
      plan = Lutaml::KeyValue::Transform.kv_group_plan(
        StartupPlanGuardFixture::Root, :json, nil
      )
      cached = nil
      allocs = StartupPlanGuardFixture.allocations_of do
        cached = Lutaml::KeyValue::Transform.kv_group_plan(
          StartupPlanGuardFixture::Root, :json, nil
        )
      end

      expect(cached).to equal(plan)
      expect(allocs).to be < 100
    end

    it "builds the native KV plan within an allocation budget" do
      result = nil
      allocs = StartupPlanGuardFixture.allocations_of do
        result = Lutaml::Native::PlanBuilder.build(
          StartupPlanGuardFixture::Root, :json, nil
        )
      end

      expect(result).to be_a(Lutaml::Native::PlanBuilder::Result)
      expect(allocs).to be < 2000
    end

    it "builds the polymorphic KV plan within an allocation budget" do
      result = nil
      allocs = StartupPlanGuardFixture.allocations_of do
        result = Lutaml::Native::PlanBuilder.build(
          StartupPlanGuardFixture::PolyHolder, :json, nil
        )
      end

      expect(result).to be_a(Lutaml::Native::PlanBuilder::Result)
      expect(allocs).to be < 2000
    end

    it "compiles nested and namespaced XML plans within budgets" do
      skip "leptris plan lane unavailable" unless
        Lutaml::Xml::Leptris.plan_path_compatible?

      plan = nil
      allocs = StartupPlanGuardFixture.allocations_of do
        plan = Lutaml::Xml::Leptris::PlanCompiler.compile(
          StartupPlanGuardFixture::Root, nil
        )
      end
      expect(plan).not_to be_nil
      expect(allocs).to be < 4000

      StartupPlanGuardFixture.reset_plan_caches!
      nplan = nil
      nallocs = StartupPlanGuardFixture.allocations_of do
        nplan = Lutaml::Xml::Leptris::PlanCompiler.compile(
          StartupPlanGuardFixture::NsRoot, nil
        )
      end
      expect(nplan).not_to be_nil
      expect(nallocs).to be < 4000
    end

    it "answers a cached XML plan without recompiling" do
      skip "leptris plan lane unavailable" unless
        Lutaml::Xml::Leptris.plan_path_compatible?

      plan = Lutaml::Xml::Leptris::PlanCompiler.compile(
        StartupPlanGuardFixture::Root, nil
      )
      skip "model not plan-eligible" if plan.nil?

      cached = nil
      allocs = StartupPlanGuardFixture.allocations_of do
        cached = Lutaml::Xml::Leptris::PlanCompiler.compile(
          StartupPlanGuardFixture::Root, nil
        )
      end

      expect(cached).to equal(plan)
      expect(allocs).to be < 100
    end

    it "builds the native XML plan within an allocation budget" do
      result = nil
      allocs = StartupPlanGuardFixture.allocations_of do
        result = Lutaml::Native::XmlPlanBuilder.build(
          StartupPlanGuardFixture::Root, :xml, nil
        )
      end
      if result.is_a?(Lutaml::Native::XmlPlanBuilder::BuildFailure)
        skip "native XML plan unavailable: #{result.reason}"
      end

      expect(allocs).to be < 3000
    end

    it "compiles LML models within an allocation budget" do
      require "lutaml/lml"
      namespace = "StartupPlanGuardRun#{rand(1_000_000)}"
      compiled = nil
      allocs = StartupPlanGuardFixture.allocations_of do
        compiled = Lutaml::Lml.compile(
          StartupPlanGuardFixture::LML_SOURCE, namespace: namespace
        )
      end

      expect(compiled).not_to be_empty
      expect(allocs).to be < 30_000
    end

    it "parses and transforms LML with one walk and memoized lines" do
      require "lutaml/lml"
      source = "models Guard {\n  class Document {\n    attribute id {\n      " \
               "type String\n      cardinality 1\n    }\n  }\n}\n"
      wrapped = Lutaml::Lml::Source.wrap(source)
      data = Lutaml::Lml::Preprocessor.call(wrapped)
      tree = Lutaml::Lml::Parser.parse(data)
      transform = Lutaml::Lml::Transform.new
      processed = nil
      allocs = StartupPlanGuardFixture.allocations_of do
        processed = transform.apply(tree)
      end

      expect(processed).to be_a(Hash)
      expect(allocs).to be < 5000

      multiline = "models Guard {\n  // Café\n}\n"
      start = multiline.b.index("Café".b)
      [0, start, start + "Café".bytesize,
       multiline.b.index("\n".b)].each do |offset|
        slice = Parsanol::Slice.new(
          offset, multiline.byteslice(offset, 1), multiline
        )
        expect(transform.line_and_column(slice, offset))
          .to eq(slice.line_and_column)
      end
    end

    it "compiles an XSD schema within an allocation budget" do
      sources = nil
      allocs = StartupPlanGuardFixture.allocations_of do
        sources = Lutaml::Model::Schema::XmlCompiler.to_models(
          StartupPlanGuardFixture::XSD_DOC,
        )
      end

      expect(sources).not_to be_empty
      expect(allocs).to be < 15_000
    end
  end
end
