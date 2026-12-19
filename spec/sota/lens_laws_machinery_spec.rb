# frozen_string_literal: true

require "spec_helper"
require_relative "support/lens_laws_shapes"

RSpec.describe "SOTA lens laws machinery" do
  include SotaLensLaws

  def available_xml_engine
    SotaLensLaws.available_xml_engines.first
  end

  def comment_document
    SotaLensLaws::XmlBuild.build do
      element("record", { "id" => "id-1" }) do
        comment("sota-comment")
        element("title") { text("Title") }
        element("note") { text("Note") }
      end
    end.to_xml
  end

  def reordered_document
    SotaLensLaws::XmlBuild.build do
      element("record", { "id" => "id-1" }) do
        element("note") { text("Note") }
        element("title") { text("Title") }
      end
    end.to_xml
  end

  def ordered_comment_document
    SotaLensLaws::XmlBuild.build do
      element("container") do
        comment("sota-comment")
        element("alpha") { text("A") }
        element("beta") { text("B") }
      end
    end.to_xml
  end

  def custom_shape(name, model_class, xml, features, edit:, **options)
    token = features.include?(:comment_inside) ? "<!--sota-comment-->" : nil
    document = SotaLensLaws::GeneratedDoc.new(
      xml: xml,
      features: features,
      residue_tokens: [token].compact,
      metadata: { edit_value: "edited-value" },
    )
    SotaLensLaws::Shape.new(
      name: name,
      kind: :xml,
      model_class: model_class,
      seed: 7,
      documents: ->(_gen) { [document] },
      model_builder: ->(_gen) { model_class.new },
      edit: edit,
      xml_options: { indent: 0 },
      **options,
    )
  end

  describe SotaLensLaws::Registry do
    it "records a validated opt-out and counts lookup hits" do
      registry = described_class.new
      entry = registry.opt_out!(
        shape: :plain, law: :get_put, feature: :comment_inside,
        clause: :comment_dropped, rationale: "comments are not modeled"
      )

      expect(registry.declarations).to eq(entry.key => entry)
      expect(registry.lookup(engine: :leptris, shape: :plain,
                             law: :get_put, features: [:comment_inside]))
        .to equal(entry)
      expect(registry.hits.fetch(entry.key)).to eq(1)
      expect(registry.exercised_clauses).to eq([:comment_dropped])
      expect(registry.lookup(engine: :leptris, shape: :plain,
                             law: :put_get, features: [:comment_inside]))
        .to be_nil
    end

    it "prefers an engine-specific clause over the any-engine clause" do
      registry = described_class.new
      general = registry.opt_out!(
        shape: :plain, law: :get_put, feature: :comment_inside,
        clause: :comment_dropped, rationale: "general"
      )
      specific = registry.opt_out!(
        shape: :plain, law: :get_put, feature: :comment_inside,
        clause: :mixed_text_dropped, rationale: "specific", engine: :leptris
      )

      expect(registry.lookup(engine: :leptris, shape: :plain,
                             law: :get_put, features: [:comment_inside]))
        .to equal(specific)
      expect(registry.lookup(engine: :nokogiri, shape: :plain,
                             law: :get_put, features: [:comment_inside]))
        .to equal(general)
    end

    it "rejects unknown clauses, blank rationales, and duplicates" do
      registry = described_class.new

      expect do
        registry.opt_out!(
          shape: :plain, law: :get_put, feature: :comment_inside,
          clause: :not_a_clause, rationale: "nope"
        )
      end.to raise_error(ArgumentError, /unknown opt-out clause/)

      expect do
        registry.opt_out!(
          shape: :plain, law: :get_put, feature: :comment_inside,
          clause: :comment_dropped, rationale: "  "
        )
      end.to raise_error(ArgumentError, /rationale/)

      registry.opt_out!(
        shape: :plain, law: :get_put, feature: :comment_inside,
        clause: :comment_dropped, rationale: "first"
      )
      expect do
        registry.opt_out!(
          shape: :plain, law: :get_put, feature: :comment_inside,
          clause: :comment_dropped, rationale: "second"
        )
      end.to raise_error(ArgumentError, /duplicate opt-out/)
    end
  end

  describe SotaLensLaws::Fallbacks do
    it "implements a fallback assertion for every registered clause" do
      expect(described_class.implemented_clauses)
        .to match_array(SotaLensLaws::CLAUSES.keys)
    end
  end

  describe SotaLensLaws::Seeded do
    def draw(seed)
      described_class.with_rantly(seed) do |gen|
        Array.new(5) do
          [described_class.token(gen), described_class.text(gen),
           gen.range(0, 100)]
        end
      end
    end

    it "draws the same sequence for the same pinned seed" do
      expected = draw(1234)

      expect(draw(1234)).to eq(expected)
      expect(expected).not_to eq(draw(4321))
    end
  end

  describe SotaLensLaws::XmlOracle do
    subject(:oracle) { described_class.new }

    it "ignores formatting whitespace but sees element order" do
      expect(oracle.equivalent?("<r><a>1</a></r>",
                                "<r>\n  <a>1</a>\n</r>")).to be(true)
      expect(oracle.equivalent?("<r><a>1</a><b>2</b></r>",
                                "<r><b>2</b><a>1</a></r>")).to be(false)
    end

    it "sees namespace URIs but not declaration placement" do
      expect(oracle.equivalent?(
               '<r xmlns="urn:a"><a>1</a></r>',
               '<r xmlns="urn:b"><a>1</a></r>',
             )).to be(false)

      hoisted = '<xmi:XMI xmlns:xmi="http://www.omg.org/spec/XMI/20131001" ' \
                'xmlns:uml="http://www.omg.org/spec/UML/20131001">' \
                "<xmi:Documentation/><uml:Model/></xmi:XMI>"
      nested = '<xmi:XMI xmlns:xmi="http://www.omg.org/spec/XMI/20131001">' \
               "<xmi:Documentation/>" \
               '<uml:Model xmlns:uml="http://www.omg.org/spec/UML/20131001"/>' \
               "</xmi:XMI>"
      expect(oracle.equivalent?(hoisted, nested)).to be(true)
    end

    it "treats comments as residue and CDATA as its decoded text" do
      expect(oracle.equivalent?("<r><!--c--><a>1</a></r>",
                                "<r><a>1</a></r>")).to be(false)
      expect(oracle.equivalent?("<r><a><![CDATA[a<b]]></a></r>",
                                "<r><a>a&lt;b</a></r>")).to be(true)
      expect(oracle.equivalent?("<r><a><![CDATA[a<b]]></a></r>",
                                "<r><a>a&lt;c</a></r>")).to be(false)
    end
  end

  describe SotaLensLaws::KvOracle do
    it "compares JSON and YAML structures semantically" do
      expect(described_class.equivalent?(
               :json, '{"a":1,"b":[2,3]}', '{"b":[2,3],"a":1}'
             )).to be(true)
      expect(described_class.equivalent?(
               :json, '{"a":[1,2]}', '{"a":[2,1]}'
             )).to be(false)
      expect(described_class.equivalent?(
               :yaml, "a: 1\nb: 2\n", "b: 2\na: 1\n"
             )).to be(true)
    end
  end

  describe SotaLensLaws::Shape do
    it "uses StructuralDiff and same_as? on real KV model instances" do
      shape = SotaLensLaws::Shapes.find(:kv_full)
      oracle = SotaLensLaws::XmlOracle.new
      base = SotaLensLaws::KvFullDoc.new(
        name: "N", age: 1, tags: %w[a b],
        child: SotaLensLaws::KvFullChild.new(label: "L", count: 2),
        note: "x"
      )
      reversed = SotaLensLaws::KvFullDoc.new(
        name: "N", age: 1, tags: %w[b a],
        child: SotaLensLaws::KvFullChild.new(label: "L", count: 2),
        note: "x"
      )

      expect(base.same_as?(reversed)).to be(true)
      expect(base.diff(reversed)).not_to be_empty
      expect(shape.model_equivalent?(base, reversed, oracle: oracle))
        .to be(false)

      Lutaml::Model::Config.with_adapter(json: :standard) do
        reparsed = SotaLensLaws::KvFullDoc.from_json(base.to_json)
        expect(reparsed.same_as?(base)).to be(true)
        expect(reparsed.diff(base)).to be_empty
        expect(shape.model_equivalent?(base, reparsed, oracle: oracle))
          .to be(true)
      end
    end

    it "canonicalizes raw XML fragment attributes through the oracle" do
      shape = SotaLensLaws::Shapes.find(:raw_element)
      oracle = SotaLensLaws::XmlOracle.new
      compact = SotaLensLaws::RawDoc.new(
        name: "N",
        foreign: "<foreign-residue><inner>x</inner></foreign-residue>",
      )
      spaced = SotaLensLaws::RawDoc.new(
        name: "N",
        foreign: "<foreign-residue>\n  <inner>x</inner>\n</foreign-residue>",
      )
      changed = SotaLensLaws::RawDoc.new(
        name: "N",
        foreign: "<foreign-residue><inner>y</inner></foreign-residue>",
      )

      expect(shape.model_equivalent?(compact, spaced, oracle: oracle))
        .to be(true)
      expect(shape.model_equivalent?(compact, changed, oracle: oracle))
        .to be(false)
    end

    it "compares absent-value marks only in strict state mode" do
      shape = SotaLensLaws::Shapes.find(:empty_states)
      oracle = SotaLensLaws::XmlOracle.new
      engine = available_xml_engine
      skip "no XML engine available" unless engine
      Lutaml::Model::Config.with_adapter(xml: engine) do
        omitted = SotaLensLaws::StatesDoc.from_xml("<states><blank/></states>")
        present = SotaLensLaws::StatesDoc.from_xml(
          '<states xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">' \
          '<blank/><nilled xsi:nil="true"/></states>',
        )
        expect(omitted.nilled).to be_nil
        expect(present.nilled).to be_nil
        expect(shape.model_equivalent?(omitted, present, oracle: oracle,
                                                         strict_state: true))
          .to be(false)
        expect(shape.model_equivalent?(omitted, present, oracle: oracle,
                                                         strict_state: false))
          .to be(true)
      end
    end
  end

  describe SotaLensLaws::Laws do
    let(:registry) { SotaLensLaws::Registry.new }
    let(:runner) do
      described_class.new(registry: registry, sample_count: 1)
    end

    it "fails the law without an opt-out and runs the fallback with one" do
      engine = available_xml_engine
      skip "no XML engine available" unless engine
      # Complement preserves comments, so a comment document no longer
      # violates get_put; output in mapping order rather than the document
      # order still does.
      shape = custom_shape(
        :machinery_plain, SotaLensLaws::PlainDoc, reordered_document,
        [:element_order], edit: SotaLensLaws::ShapeEdits.method(:plain)
      )

      violated = runner.run_xml(engine, [shape], laws: [:get_put])
      expect(violated.failure_count).to be_positive

      entry = registry.opt_out!(
        shape: :machinery_plain, law: :get_put, feature: :element_order,
        clause: :element_order_normalized,
        rationale: "mapping order, not document order"
      )
      opted = runner.run_xml(engine, [shape], laws: [:get_put])
      expect(opted.failures).to be_empty
      expect(opted.opted_out).to eq(1)
      expect(opted.asserted).to eq(0)
      expect(registry.hits.fetch(entry.key)).to eq(1)
      expect(registry.exercised_clauses).to include(:element_order_normalized)
    end

    it "fails when the documented fallback assertion does not hold" do
      engine = available_xml_engine
      skip "no XML engine available" unless engine
      shape = custom_shape(
        :machinery_ordered, SotaLensLaws::OrderedDoc,
        ordered_comment_document, [:comment_inside],
        edit: SotaLensLaws::ShapeEdits.method(:ordered)
      )
      registry.opt_out!(
        shape: :machinery_ordered, law: :get_put, feature: :comment_inside,
        clause: :comment_dropped, rationale: "false claim"
      )

      result = runner.run_xml(engine, [shape], laws: [:get_put])
      expect(result.failure_count).to be_positive
      expect(result.failures.join("\n")).to include("opt_out(comment_dropped)")
      expect(result.failures.join("\n"))
        .to include("fallback assertion failed")
    end
  end

  describe "availability probes" do
    it "probes XML engines without failing on missing optional engines" do
      engines = SotaLensLaws.available_xml_engines
      skip "no XML engine available" if engines.empty?

      expect(engines & %i[leptris nokogiri]).not_to be_empty

      engines.each do |engine|
        adapter = Lutaml::Model::Config.with_adapter(xml: engine) do
          Lutaml::Model::Config.xml_adapter
        end
        expect(adapter).not_to be_nil
      end
    end

    it "probes key-value adapters and always includes the standard lane" do
      expect(SotaLensLaws.available_kv_adapters(:json)).to include(:standard)
      expect(SotaLensLaws.available_kv_adapters(:yaml)).to include(:standard)
    end
  end
end
