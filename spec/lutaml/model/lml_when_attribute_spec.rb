# frozen_string_literal: true

require "spec_helper"

# lutaml#88: the portable LML v2 spelling of `when_attribute` conditional
# mapping rules. The exporter carries the expanded per-rule form
# (`when_attribute: { wire name => expected value }` plus `unmatched: raise`
# when the policy departs from the default `:drop`); the validator accepts
# that form on XML element and key-value rules and refuses non-portable
# placements by name; the importer rebuilds the same rules and behavior.
module LmlWhenAttributeFixtures
  class Component < Lutaml::Model::Serializable
    attribute :text, :string

    xml do
      element "component"
      map_element "text", to: :text
    end

    json do
      map "text", to: :text
    end

    yaml do
      map "text", to: :text
    end

    toml do
      map "text", to: :text
    end
  end

  class Requirement < Lutaml::Model::Serializable
    attribute :guidance, Component, collection: true
    attribute :purpose, Component, collection: true

    xml do
      element "requirement"
      map_element "component", to: :guidance,
                               when_attribute: { "type" => "guidance" }
      map_element "component", to: :purpose,
                               when_attribute: { "type" => "purpose" },
                               unmatched: :raise
    end

    json do
      map "component", to: :guidance, when_attribute: { "type" => "guidance" }
      map "component", to: :purpose,
                       when_attribute: { "type" => "purpose" },
                       unmatched: :raise
    end

    yaml do
      map "component", to: :guidance, when_attribute: { "type" => "guidance" }
      map "component", to: :purpose,
                       when_attribute: { "type" => "purpose" },
                       unmatched: :raise
    end
  end

  class Grouped < Lutaml::Model::Serializable
    attribute :guidance, Component, collection: true
    attribute :purpose, Component, collection: true

    xml do
      element "requirement"
      map_element "component", when_attribute: "type",
                               to: { "guidance" => :guidance,
                                     "purpose" => :purpose },
                               unmatched: :raise
    end

    json do
      map "component", when_attribute: "type",
                       to: { "guidance" => :guidance,
                             "purpose" => :purpose },
                       unmatched: :raise
    end
  end

  class Complement < Lutaml::Model::Serializable
    attribute :special, Component, collection: true
    attribute :plain, Component, collection: true

    xml do
      element "holder"
      map_element "item", to: :special, when_attribute: { "kind" => "special" }
      map_element "item", to: :plain
    end

    json do
      map "item", to: :special, when_attribute: { "kind" => "special" }
      map "item", to: :plain
    end
  end

  class Entry < Lutaml::Model::Serializable
    attribute :id, :string
    attribute :text, :string

    json do
      map "id", to: :id
      map "text", to: :text
    end

    hsh do
      map "id", to: :id
      map "text", to: :text
    end
  end

  class KeyedChild < Lutaml::Model::Serializable
    attribute :guidance, Entry, collection: true
    attribute :purpose, Entry, collection: true

    json do
      map "component", to: :guidance, when_attribute: { "type" => "guidance" },
                       child_mappings: { id: :key, text: :text }
      map "component", to: :purpose, when_attribute: { "type" => "purpose" },
                       child_mappings: { id: :key, text: :text }
    end

    hsh do
      map "component", to: :guidance, when_attribute: { "type" => "guidance" },
                       child_mappings: { id: :key, text: :text }
      map "component", to: :purpose, when_attribute: { "type" => "purpose" },
                       child_mappings: { id: :key, text: :text }
    end
  end

  class KeyedRoot < Lutaml::Model::Serializable
    attribute :entries, Entry, collection: true

    key_value do
      map to: :entries, root_mappings: { id: :key, text: :text },
          when_attribute: { "type" => "guidance" }
    end
  end
end

RSpec.describe "LML v2 when_attribute declarations" do
  let(:requirement_document) do
    Lutaml::Model::Lml::Exporter.project(LmlWhenAttributeFixtures::Requirement)
  end

  let(:requirement_bundle) do
    Lutaml::Model::Lml.export_bundle(LmlWhenAttributeFixtures::Requirement)
  end

  def xml_rule(document, to)
    document["mappings"]["xml"]["rules"].find { |rule| rule["to"] == to }
  end

  def json_rule(document, to)
    document["mappings"]["json"]["rules"].find { |rule| rule["to"] == to }
  end

  describe "export" do
    it "projects the expanded discriminator pairs and the raise policy" do
      expect(xml_rule(requirement_document, "guidance")).to include(
        "kind" => "element",
        "name" => ["component"],
        "when_attribute" => { "type" => "guidance" },
      )
      expect(xml_rule(requirement_document, "guidance")).not_to have_key("unmatched")
      expect(xml_rule(requirement_document, "purpose")).to include(
        "when_attribute" => { "type" => "purpose" },
        "unmatched" => "raise",
      )
      expect(json_rule(requirement_document, "guidance")).to include(
        "key" => ["component"],
        "when_attribute" => { "type" => "guidance" },
      )
      expect(json_rule(requirement_document, "purpose")).to include(
        "when_attribute" => { "type" => "purpose" },
        "unmatched" => "raise",
      )
    end

    it "expands the grouped DSL form into one rule per value" do
      document = Lutaml::Model::Lml::Exporter.project(LmlWhenAttributeFixtures::Grouped)
      rules = document["mappings"]["xml"]["rules"].select { |rule| rule["name"] == ["component"] }
      expect(rules.map { |rule| rule["when_attribute"] }).to eq(
        [{ "type" => "guidance" }, { "type" => "purpose" }],
      )
      expect(rules.map { |rule| rule["to"] }).to eq(%w[guidance purpose])
      expect(rules.map { |rule| rule["unmatched"] }).to eq(%w[raise raise])
      expect(document["mappings"]["json"]["rules"].map { |rule| rule["when_attribute"] }).to eq(
        [{ "type" => "guidance" }, { "type" => "purpose" }],
      )
    end

    it "validates an exported bundle and round-trips its declaration" do
      validated = Lutaml::Model::Lml::DocumentValidator.validate!(requirement_bundle.to_h, kind: :bundle)
      expect(validated["models"]["LmlWhenAttributeFixtures::Requirement@default"]
        .dig("mappings", "xml", "rules").map { |rule| rule["when_attribute"] })
        .to eq([{ "type" => "guidance" }, { "type" => "purpose" }])
      reexported = Lutaml::Model::Lml.verify_materialization(requirement_bundle)
      expect(reexported.checksum).to eq(requirement_bundle.checksum)
    end
  end

  describe "keyed when_attribute rules" do
    let(:child_bundle) do
      Lutaml::Model::Lml.export_bundle(LmlWhenAttributeFixtures::KeyedChild)
    end

    it "projects and validates child_mappings with when_attribute" do
      document = Lutaml::Model::Lml::Exporter.project(LmlWhenAttributeFixtures::KeyedChild)
      rule = document["mappings"]["json"]["rules"].find { |r| r["to"] == "guidance" }
      expect(rule).to include(
        "when_attribute" => { "type" => "guidance" },
        "child_mappings" => { "id" => "key", "text" => "text" },
      )
      validated = Lutaml::Model::Lml::DocumentValidator.validate!(child_bundle.to_h, kind: :bundle)
      expect(validated["models"]["LmlWhenAttributeFixtures::KeyedChild@default"]
        .dig("mappings", "json", "rules").map { |r| r["child_mappings"] })
        .to eq([{ "id" => "key", "text" => "text" }, { "id" => "key", "text" => "text" }])
      reexported = Lutaml::Model::Lml.verify_materialization(child_bundle)
      expect(reexported.checksum).to eq(child_bundle.checksum)
    end

    it "imports and executes child_mappings partitions" do
      imported = Lutaml::Model::Lml.import_bundle(
        child_bundle, namespace: stub_const("LmlKeyedWhenImported", Module.new)
      )["LmlWhenAttributeFixtures::KeyedChild@default"]
      input = {
        "component" => {
          "g1" => { "type" => "guidance", "text" => "G1" },
          "p1" => { "type" => "purpose", "text" => "P1" },
        },
      }.to_json
      record = imported.from_json(input)
      expect(record.guidance.map(&:text)).to eq(["G1"])
      expect(record.purpose.map(&:text)).to eq(["P1"])
      expect(JSON.parse(record.to_json)["component"]).to eq(
        "g1" => { "text" => "G1", "type" => "guidance" },
        "p1" => { "text" => "P1", "type" => "purpose" },
      )
    end

    it "projects, validates and imports root_mappings with when_attribute" do
      bundle = Lutaml::Model::Lml.export_bundle(LmlWhenAttributeFixtures::KeyedRoot)
      document = Lutaml::Model::Lml::Exporter.project(LmlWhenAttributeFixtures::KeyedRoot)
      rule = document["mappings"]["json"]["rules"].first
      expect(rule).to include(
        "when_attribute" => { "type" => "guidance" },
        "root_mappings" => { "id" => "key", "text" => "text" },
      )
      Lutaml::Model::Lml::DocumentValidator.validate!(bundle.to_h, kind: :bundle)
      reexported = Lutaml::Model::Lml.verify_materialization(bundle)
      expect(reexported.checksum).to eq(bundle.checksum)
      imported = Lutaml::Model::Lml.import_bundle(
        bundle, namespace: stub_const("LmlKeyedWhenRootImported", Module.new)
      )["LmlWhenAttributeFixtures::KeyedRoot@default"]
      record = imported.from_json('{"g1":{"type":"guidance","text":"G1"}}')
      expect(record.entries.map(&:text)).to eq(["G1"])
      expect(JSON.parse(record.to_json)).to eq(
        "g1" => { "text" => "G1", "type" => "guidance" },
      )
    end
  end

  describe "import behavior" do
    let(:imported) do
      Lutaml::Model::Lml.import_bundle(requirement_bundle)["LmlWhenAttributeFixtures::Requirement@default"]
    end

    let(:requirement_xml) do
      <<~XML
        <requirement>
          <component type="guidance"><text>g1</text></component>
          <component type="purpose"><text>p1</text></component>
          <component type="guidance"><text>g2</text></component>
        </requirement>
      XML
    end

    it "hydrates the XML partitions and re-emits the discriminators" do
      record = imported.from_xml(requirement_xml)
      expect(record.guidance.map(&:text)).to eq(%w[g1 g2])
      expect(record.purpose.map(&:text)).to eq(["p1"])
      expect(record.to_xml).to include('type="guidance"')
      expect(record.to_xml).to include('type="purpose"')
    end

    it "hydrates the key-value partitions and merges them under one key" do
      record = imported.from_json({
        "component" => [
          { "type" => "guidance", "text" => "g1" },
          { "type" => "purpose", "text" => "p1" },
          { "type" => "guidance", "text" => "g2" },
        ],
      }.to_json)
      expect(record.guidance.map(&:text)).to eq(%w[g1 g2])
      expect(record.purpose.map(&:text)).to eq(["p1"])
      items = Yeptris::JSON.load(record.to_json)["component"]
      expect(items).to eq([
                            { "text" => "g1", "type" => "guidance" },
                            { "text" => "g2", "type" => "guidance" },
                            { "text" => "p1", "type" => "purpose" },
                          ])
    end

    it "raises UnknownDiscriminatorError on an unclaimed XML occurrence" do
      expect do
        imported.from_xml(
          '<requirement><component type="nope"><text>x</text></component></requirement>',
        )
      end.to raise_error(Lutaml::Model::UnknownDiscriminatorError, /type="nope"/)
    end

    it "raises UnknownDiscriminatorError on an unclaimed key-value item" do
      expect do
        imported.from_json('{"component":[{"type":"nope","text":"x"}]}')
      end.to raise_error(Lutaml::Model::UnknownDiscriminatorError, /type="nope"/)
    end

    it "rebuilds the grouped declaration with identical behavior" do
      bundle = Lutaml::Model::Lml.export_bundle(LmlWhenAttributeFixtures::Grouped)
      grouped = Lutaml::Model::Lml.import_bundle(bundle)["LmlWhenAttributeFixtures::Grouped@default"]
      record = grouped.from_xml(requirement_xml)
      expect(record.guidance.map(&:text)).to eq(%w[g1 g2])
      expect(record.purpose.map(&:text)).to eq(["p1"])
      expect(record.to_xml).to include('type="guidance"')
    end

    it "keeps the plain sibling as the complement of the partitions" do
      bundle = Lutaml::Model::Lml.export_bundle(LmlWhenAttributeFixtures::Complement)
      holder = Lutaml::Model::Lml.import_bundle(bundle)["LmlWhenAttributeFixtures::Complement@default"]
      record = holder.from_json({
        "item" => [
          { "kind" => "special", "text" => "b" },
          { "text" => "a" },
          { "kind" => "other", "text" => "x" },
        ],
      }.to_json)
      expect(record.special.map(&:text)).to eq(["b"])
      expect(record.plain.map(&:text)).to eq(%w[a x])
    end
  end

  describe "validation refusals" do
    let(:rule_path) { "/mappings/json/rules/0" }

    def document_with(rule)
      {
        "lml" => 2,
        "model" => "Example::Item",
        "register" => "default",
        "attributes" => [
          { "name" => "value", "type" => { "kind" => "builtin", "name" => "string" } },
          { "name" => "other", "type" => { "kind" => "builtin", "name" => "string" } },
        ],
        "mappings" => {
          "json" => {
            "rules" => [
              { "key" => ["x"], "to" => "value" }.merge(rule),
            ],
          },
        },
      }
    end

    def refusal(document)
      Lutaml::Model::Lml::DocumentValidator.validate!(document, kind: :document)
      nil
    rescue Lutaml::Model::Lml::RejectedError => e
      e
    end

    it "refuses an empty when_attribute object" do
      error = refusal(document_with("when_attribute" => {}))
      expect(error.reason).to eq(:unsupported_mapping)
      expect(error.location).to eq("#{rule_path}/when_attribute")
    end

    it "refuses a non-string expected value" do
      error = refusal(document_with("when_attribute" => { "type" => 42 }))
      expect(error.reason).to eq(:invalid_document)
      expect(error.location).to eq("#{rule_path}/when_attribute/type")
    end

    it "refuses an empty discriminator name" do
      error = refusal(document_with("when_attribute" => { "" => "x" }))
      expect(error.reason).to eq(:invalid_document)
    end

    it "refuses an unknown unmatched policy" do
      error = refusal(document_with("when_attribute" => { "type" => "a" }, "unmatched" => "explode"))
      expect(error.reason).to eq(:unsupported_mapping)
      expect(error.location).to eq("#{rule_path}/unmatched")
    end

    it "refuses unmatched raise without when_attribute" do
      error = refusal(document_with("unmatched" => "raise"))
      expect(error.reason).to eq(:unsupported_mapping)
      expect(error.location).to eq("#{rule_path}/unmatched")
    end

    it "refuses when_attribute combined with custom hooks" do
      error = refusal(document_with("when_attribute" => { "type" => "a" },
                                    "custom" => { "to" => "write_value" }))
      expect(error.reason).to eq(:unsupported_mapping)
    end

    it "refuses when_attribute mixing keyed and item rules on one wire key" do
      document = {
        "lml" => 2,
        "model" => "Example::Item",
        "register" => "default",
        "attributes" => [
          { "name" => "a", "type" => { "kind" => "builtin", "name" => "string" },
            "collection" => { "min" => 0, "max" => nil },
            "default" => { "present" => false }, "initialize_empty" => false },
          { "name" => "b", "type" => { "kind" => "builtin", "name" => "string" },
            "collection" => { "min" => 0, "max" => nil },
            "default" => { "present" => false }, "initialize_empty" => false },
        ],
        "mappings" => {
          "json" => {
            "rules" => [
              { "key" => ["item"], "to" => "a",
                "when_attribute" => { "type" => "a" },
                "child_mappings" => { "value" => "key" } },
              { "key" => ["item"], "to" => "b",
                "when_attribute" => { "type" => "b" } },
            ],
          },
        },
      }
      error = refusal(document)
      expect(error.reason).to eq(:unsupported_mapping)
      expect(error.detail).to include("cannot mix keyed/child-mapping")
    end

    it "refuses when_attribute on an XML attribute rule" do
      document = {
        "lml" => 2,
        "model" => "Example::Item",
        "register" => "default",
        "attributes" => [
          { "name" => "value", "type" => { "kind" => "builtin", "name" => "string" } },
        ],
        "mappings" => {
          "xml" => {
            "rules" => [
              { "kind" => "attribute", "name" => ["x"], "to" => "value",
                "when_attribute" => { "type" => "a" } },
            ],
          },
        },
      }
      error = refusal(document)
      expect(error.reason).to eq(:unsupported_mapping)
      expect(error.location).to eq("/mappings/xml/rules/0/when_attribute")
    end

    it "refuses when_attribute on an XML content rule" do
      document = {
        "lml" => 2,
        "model" => "Example::Item",
        "register" => "default",
        "attributes" => [
          { "name" => "value", "type" => { "kind" => "builtin", "name" => "string" } },
        ],
        "mappings" => {
          "xml" => {
            "rules" => [
              { "kind" => "content", "to" => "value", "when_attribute" => { "type" => "a" } },
            ],
          },
        },
      }
      error = refusal(document)
      expect(error.reason).to eq(:unsupported_mapping)
    end
  end
end
