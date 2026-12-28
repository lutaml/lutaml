# frozen_string_literal: true

require "spec_helper"

RSpec.describe "Prefixed element name serialization" do
  # lutaml#1980: an element rule name that spells a prefix ("m:properties")
  # is serialized under that spelling, so the namespace has to be declared
  # under the prefix; the default xmlns declaration left it unbound.

  around do |example|
    fast_path = Lutaml::Model::Config.instance.xml_plan_fast_path
    begin
      example.run
    ensure
      Lutaml::Model::Config.instance.xml_plan_fast_path = fast_path
    end
  end

  let(:properties_ns) do
    Class.new(Lutaml::Xml::Namespace) do
      uri "http://schemas.microsoft.com/office/2006/metadata/properties"
      prefix_default "m"
    end
  end

  let(:prefixed_root) do
    ns = properties_ns
    Class.new(Lutaml::Model::Serializable) do
      xml do
        element "m:properties"
        namespace ns
      end
    end
  end

  let(:plain_root) do
    ns = properties_ns
    Class.new(Lutaml::Model::Serializable) do
      xml do
        element "properties"
        namespace ns
      end
    end
  end

  let(:entry_model) do
    ns = properties_ns
    Class.new(Lutaml::Model::Serializable) do
      attribute :value, :string

      xml do
        element "entry"
        namespace ns
        map_element "value", to: :value
      end
    end
  end

  let(:holder_model) do
    ns = properties_ns
    entry = entry_model
    Class.new(Lutaml::Model::Serializable) do
      attribute :entry, entry

      xml do
        element "holder"
        namespace ns
        map_element "m:entry", to: :entry
      end
    end
  end

  # The leptris plan fast path spells names from its own plan; without the
  # engine in the bundle every call already takes the interpretive writer,
  # and both lanes must agree.
  [true, false].each do |fast_path|
    context "with the XML plan fast path #{fast_path ? 'on' : 'off'}" do
      before { Lutaml::Model::Config.instance.xml_plan_fast_path = fast_path }

      it "declares the namespace under the prefix the root name spells" do
        expect(prefixed_root.new.to_xml).to eq(
          '<m:properties xmlns:m="http://schemas.microsoft.com/office/2006/metadata/properties"/>',
        )
      end

      it "keeps the default-namespace form for an unprefixed root name" do
        expect(plain_root.new.to_xml).to eq(
          '<properties xmlns="http://schemas.microsoft.com/office/2006/metadata/properties"/>',
        )
      end

      it "declares the namespace under the prefix a child rule name spells" do
        xml = holder_model.new(entry: entry_model.new(value: "v")).to_xml

        expect(xml).to include(
          'xmlns:m="http://schemas.microsoft.com/office/2006/metadata/properties"',
        )
        expect(xml).to include("<m:entry")
        expect(xml).not_to include("<m:m:")
        expect(xml).to include("<value")
      end

      it "keeps a prefixed row name on the plan lane (#1994)" do
        plan = Lutaml::Xml::Leptris::PlanCompiler.compile(
          holder_model, Lutaml::Model::Config.default_register
        )

        expect(plan).not_to be_nil
        expect(Lutaml::Xml::Leptris::PlanSerializer.serializable?(plan))
          .to be(true)
      end

      it "spells a prefixed row name as the interpretive writer does (#1994)" do
        instance = holder_model.new(entry: entry_model.new(value: "v"))
        xml = instance.to_xml
        fast = Lutaml::Model::Config.instance.xml_plan_fast_path
        begin
          Lutaml::Model::Config.instance.xml_plan_fast_path = !fast
          expect(xml).to eq(instance.to_xml)
        ensure
          Lutaml::Model::Config.instance.xml_plan_fast_path = fast
        end
      end

      it "round-trips a prefixed root" do
        source = '<m:properties xmlns:m="http://schemas.microsoft.com/office/2006/metadata/properties"/>'

        expect(prefixed_root.from_xml(source).to_xml).to eq(source)
      end
    end
  end
end
