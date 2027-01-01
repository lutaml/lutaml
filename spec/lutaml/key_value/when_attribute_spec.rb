# frozen_string_literal: true

require "spec_helper"

# lutaml#88: `when_attribute` partitioning for key-value formats.
# The discriminator is an object key: items of the array at a shared wire
# key are claimed by the rule whose pairs their key values satisfy.
# Serialization merges every rule's items back under the one key, each
# item stamped with its rule's discriminator pairs.
class KvWhenComponent < Lutaml::Model::Serializable
  attribute :text, :string

  json do
    map "text", to: :text
  end

  yaml do
    map "text", to: :text
  end

  toml do
    map "text", to: :text
  end

  hsh do
    map "text", to: :text
  end
end

class KvWhenRequirement < Lutaml::Model::Serializable
  attribute :guidance, KvWhenComponent, collection: true
  attribute :purpose, KvWhenComponent, collection: true

  json do
    map "component", to: :guidance,
                     when_attribute: { "type" => "guidance" }
    map "component", to: :purpose,
                     when_attribute: { "type" => "purpose" }
  end

  yaml do
    map "component", to: :guidance,
                     when_attribute: { "type" => "guidance" }
    map "component", to: :purpose,
                     when_attribute: { "type" => "purpose" }
  end

  hsh do
    map "component", to: :guidance,
                     when_attribute: { "type" => "guidance" }
    map "component", to: :purpose,
                     when_attribute: { "type" => "purpose" }
  end
end

# lutaml#88: `when_attribute` on keyed/child mappings (`child_mappings:` /
# `root_mappings:`). Each entry of the keyed map is one occurrence: the
# discriminator pairs match keys inside the entry value; a plain keyed rule
# claims the remaining entries; emission merges one keyed object per key in
# declaration order, stamping each entry value with its rule's pairs.
module KvKeyedWhen
  class Entry < Lutaml::Model::Serializable
    attribute :id, :string
    attribute :text, :string

    key_value do
      map "id", to: :id
      map "text", to: :text
    end
  end

  class ChildHolder < Lutaml::Model::Serializable
    attribute :guidance, Entry, collection: true
    attribute :purpose, Entry, collection: true

    key_value do
      map "component", to: :guidance, when_attribute: { "type" => "guidance" },
                       child_mappings: { id: :key, text: :text }
      map "component", to: :purpose, when_attribute: { "type" => "purpose" },
                       child_mappings: { id: :key, text: :text }
    end
  end

  class ChildComplement < Lutaml::Model::Serializable
    attribute :special, Entry, collection: true
    attribute :plain, Entry, collection: true

    key_value do
      map "component", to: :special, when_attribute: { "type" => "special" },
                       child_mappings: { id: :key, text: :text }
      map "component", to: :plain,
                       child_mappings: { id: :key, text: :text }
    end
  end

  class ChildStrict < Lutaml::Model::Serializable
    attribute :guidance, Entry, collection: true

    key_value do
      map "component", to: :guidance, when_attribute: { "type" => "guidance" },
                       unmatched: :raise,
                       child_mappings: { id: :key, text: :text }
    end
  end

  class RootHolder < Lutaml::Model::Serializable
    attribute :entries, Entry, collection: true

    key_value do
      map to: :entries, root_mappings: { id: :key, text: :text },
          when_attribute: { "type" => "guidance" }
    end
  end

  class RootStrict < Lutaml::Model::Serializable
    attribute :entries, Entry, collection: true

    key_value do
      map to: :entries, root_mappings: { id: :key, text: :text },
          when_attribute: { "type" => "guidance" },
          unmatched: :raise
    end
  end
end

RSpec.describe "when_attribute for key-value formats" do
  before do
    stub_const("KvWhen::Component", KvWhenComponent)
    stub_const("KvWhen::Requirement", KvWhenRequirement)
  end

  let(:payload) do
    {
      "component" => [
        { "type" => "guidance", "text" => "g1" },
        { "type" => "purpose", "text" => "p1" },
        { "type" => "guidance", "text" => "g2" },
      ],
    }
  end

  it "partitions json by the discriminator key" do
    req = KvWhenRequirement.from_json(payload.to_json)

    expect(req.guidance.map(&:text)).to eq(%w[g1 g2])
    expect(req.purpose.map(&:text)).to eq(["p1"])
  end

  it "partitions yaml arrays of mappings" do
    req = KvWhenRequirement.from_yaml(payload.to_yaml)

    expect(req.guidance.map(&:text)).to eq(%w[g1 g2])
    expect(req.purpose.map(&:text)).to eq(["p1"])
  end

  it "partitions hashes passed directly with symbol keys" do
    req = KvWhenRequirement.from_hash(
      component: [
        { type: "guidance", text: "g1" },
        { type: "purpose", text: "p1" },
      ],
    )

    expect(req.guidance.map(&:text)).to eq(["g1"])
    expect(req.purpose.map(&:text)).to eq(["p1"])
  end

  it "keeps a single object occurrence as one item" do
    req = KvWhenRequirement.from_hash(
      "component" => { "type" => "purpose", "text" => "p1" },
    )

    expect(req.purpose.map(&:text)).to eq(["p1"])
    expect(req.guidance).to be_empty
  end

  it "serializes one merged array with the discriminators stamped" do
    req = KvWhenRequirement.from_json(payload.to_json)
    out = req.to_json

    items = Yeptris::JSON.load(out)["component"]
    expect(items).to eq([
                          { "type" => "guidance", "text" => "g1" },
                          { "type" => "guidance", "text" => "g2" },
                          { "type" => "purpose", "text" => "p1" },
                        ])
  end

  it "round-trips through yaml" do
    req = KvWhenRequirement.from_yaml(payload.to_yaml)
    again = KvWhenRequirement.from_yaml(req.to_yaml)

    expect(again.guidance.map(&:text)).to eq(%w[g1 g2])
    expect(again.purpose.map(&:text)).to eq(["p1"])
  end

  it "does not stamp over a key the item's own mapping writes" do
    holder = Class.new(Lutaml::Model::Serializable) do
      attribute :items, KvWhenComponent, collection: true

      json do
        map "component", to: :items,
                         when_attribute: { "type" => "guidance" }
      end

      hsh do
        map "component", to: :items,
                         when_attribute: { "type" => "guidance" }
      end
    end
    stub_const("KvWhen::Holder", holder)

    out = holder.from_hash(
      "component" => [{ "type" => "guidance", "text" => "g" }],
    ).to_json
    expect(Yeptris::JSON.load(out)["component"]).to eq(
      [{ "type" => "guidance", "text" => "g" }],
    )
  end

  describe "plain rule complement" do
    let(:holder) do
      Class.new(Lutaml::Model::Serializable) do
        attribute :special, KvWhenComponent, collection: true
        attribute :plain, KvWhenComponent, collection: true

        json do
          map "item", to: :special, when_attribute: { "kind" => "special" }
          map "item", to: :plain
        end

        hsh do
          map "item", to: :special, when_attribute: { "kind" => "special" }
          map "item", to: :plain
        end
      end
    end

    it "captures occurrences no discriminator claimed exactly once" do
      stub_const("KvWhen::Both", holder)
      doc = holder.from_hash(
        "item" => [
          { "kind" => "special", "text" => "b" },
          { "text" => "a" },
          { "kind" => "other", "text" => "x" },
        ],
      )

      expect(doc.special.map(&:text)).to eq(["b"])
      expect(doc.plain.map(&:text)).to eq(%w[a x])
    end

    it "merges plain and stamped items into the one key" do
      stub_const("KvWhen::Both", holder)
      doc = holder.from_hash(
        "item" => [
          { "kind" => "special", "text" => "b" },
          { "text" => "a" },
        ],
      )
      items = Yeptris::JSON.load(doc.to_json)["item"]

      expect(items).to eq([
                            { "kind" => "special", "text" => "b" },
                            { "text" => "a" },
                          ])
    end
  end

  describe "unmatched policy" do
    let(:strict) do
      Class.new(Lutaml::Model::Serializable) do
        attribute :guidance, KvWhenComponent, collection: true

        json do
          map "component", to: :guidance,
                           when_attribute: { "type" => "guidance" },
                           unmatched: :raise
        end
      end
    end

    it "raises on an unclaimed discriminator value" do
      stub_const("KvWhen::Strict", strict)

      expect do
        strict.from_json({ "component" => [
          { "type" => "guidance", "text" => "g" },
          { "type" => "nope", "text" => "x" },
        ] }.to_json)
      end.to raise_error(Lutaml::Model::UnknownDiscriminatorError, /type="nope"/)
    end

    it "raises on an item without the discriminator key" do
      stub_const("KvWhen::Strict", strict)

      expect do
        strict.from_json({ "component" => [{ "text" => "x" }] }.to_json)
      end.to raise_error(Lutaml::Model::UnknownDiscriminatorError, /<component>/)
    end

    it "drops unclaimed occurrences by default" do
      lenient = Class.new(Lutaml::Model::Serializable) do
        attribute :guidance, KvWhenComponent, collection: true

        json do
          map "component", to: :guidance,
                           when_attribute: { "type" => "guidance" }
        end
      end
      stub_const("KvWhen::Lenient", lenient)

      doc = lenient.from_json({ "component" => [
        { "type" => "guidance", "text" => "g" },
        { "type" => "other", "text" => "x" },
      ] }.to_json)
      expect(doc.guidance.map(&:text)).to eq(["g"])
    end
  end

  describe "toml arrays of tables" do
    let(:toml_holder) do
      Class.new(Lutaml::Model::Serializable) do
        attribute :guidance, KvWhenComponent, collection: true
        attribute :purpose, KvWhenComponent, collection: true

        toml do
          map "component", to: :guidance,
                           when_attribute: { "type" => "guidance" }
          map "component", to: :purpose,
                           when_attribute: { "type" => "purpose" }
        end
      end
    end

    it "partitions and round-trips" do
      stub_const("KvWhen::TomlHolder", toml_holder)
      src = <<~TOML
        [[component]]
        type = "guidance"
        text = "g1"

        [[component]]
        type = "purpose"
        text = "p1"
      TOML

      doc = toml_holder.from_toml(src)
      expect(doc.guidance.map(&:text)).to eq(["g1"])
      expect(doc.purpose.map(&:text)).to eq(["p1"])

      again = toml_holder.from_toml(doc.to_toml)
      expect(again.guidance.map(&:text)).to eq(["g1"])
      expect(again.purpose.map(&:text)).to eq(["p1"])
    end
  end

  describe "grouped form" do
    let(:grouped) do
      Class.new(Lutaml::Model::Serializable) do
        attribute :guidance, KvWhenComponent, collection: true
        attribute :purpose, KvWhenComponent, collection: true

        json do
          map "component", when_attribute: "type",
                           to: { guidance: :guidance, purpose: :purpose },
                           unmatched: :raise
        end

        hsh do
          map "component", when_attribute: "type",
                           to: { guidance: :guidance, purpose: :purpose }
        end
      end
    end

    it "expands to one rule per value with identical behavior" do
      stub_const("KvWhen::Grouped", grouped)
      req = grouped.from_json(payload.to_json)

      expect(req.guidance.map(&:text)).to eq(%w[g1 g2])
      expect(req.purpose.map(&:text)).to eq(["p1"])
      expect(Yeptris::JSON.load(req.to_json)["component"]).to eq([
                                                                   { "type" => "guidance", "text" => "g1" },
                                                                   { "type" => "guidance", "text" => "g2" },
                                                                   { "type" => "purpose", "text" => "p1" },
                                                                 ])

      rules = grouped.mappings_for(:json).mappings.select { |r| r.name == "component" }
      expect(rules.map(&:when_attribute)).to eq(
        [{ "type" => "guidance" }, { "type" => "purpose" }],
      )
    end

    it "works through the hash format" do
      stub_const("KvWhen::Grouped", grouped)
      req = grouped.from_hash(
        "component" => [{ type: "purpose", text: "p1" }],
      )

      expect(req.purpose.map(&:text)).to eq(["p1"])
      expect(req.guidance).to be_empty
    end

    it "forwards the unmatched policy to every rule" do
      stub_const("KvWhen::Grouped", grouped)

      expect do
        grouped.from_json({ "component" => [{ "type" => "nope" }] }.to_json)
      end.to raise_error(Lutaml::Model::UnknownDiscriminatorError, /type="nope"/)
    end

    it "rejects the grouped form without a to: map" do
      expect do
        Class.new(Lutaml::Model::Serializable) do
          attribute :x, :string

          json do
            map "x", to: :x, when_attribute: "type"
          end
        end
      end.to raise_error(Lutaml::Model::IncorrectMappingArgumentsError, /to:/)
    end

    it "rejects a Hash to: with the per-rule form" do
      expect do
        Class.new(Lutaml::Model::Serializable) do
          attribute :x, :string

          json do
            map "x", when_attribute: { "type" => "a" }, to: { "a" => :x }
          end
        end
      end.to raise_error(Lutaml::Model::IncorrectMappingArgumentsError, /single attribute/)
    end
  end

  describe "DSL validation" do
    it "rejects non-string/symbol pairs" do
      expect do
        Class.new(Lutaml::Model::Serializable) do
          attribute :x, :string

          json do
            map "x", to: :x, when_attribute: { "type" => 42 }
          end
        end
      end.to raise_error(Lutaml::Model::IncorrectMappingArgumentsError, /when_attribute/)
    end

    it "rejects unmatched without when_attribute" do
      expect do
        Class.new(Lutaml::Model::Serializable) do
          attribute :x, :string

          json do
            map "x", to: :x, unmatched: :raise
          end
        end
      end.to raise_error(Lutaml::Model::IncorrectMappingArgumentsError, /when_attribute/)
    end

    it "rejects unknown policy values" do
      expect do
        Class.new(Lutaml::Model::Serializable) do
          attribute :x, :string

          json do
            map "x", to: :x, when_attribute: { "type" => "a" },
                     unmatched: :explode
          end
        end
      end.to raise_error(Lutaml::Model::IncorrectMappingArgumentsError, /unmatched/)
    end

    it "rejects when_attribute combined with custom methods" do
      expect do
        Class.new(Lutaml::Model::Serializable) do
          attribute :x, :string

          json do
            map "x", to: :x, when_attribute: { "type" => "a" },
                     with: { to: :x_to, from: :x_from }
          end
        end
      end.to raise_error(Lutaml::Model::IncorrectMappingArgumentsError, /when_attribute/)
    end

    it "survives deep_dup of mappings" do
      rule = KvWhenRequirement.mappings_for(:json).mappings.find do |r|
        r.to == :guidance
      end

      expect(rule.when_attribute).to eq("type" => "guidance")
      expect(rule.deep_dup.when_attribute).to eq("type" => "guidance")
    end
  end

  describe "when_attribute on keyed mappings" do
    let(:child_input) do
      {
        "component" => {
          "g1" => { "type" => "guidance", "text" => "G1" },
          "p1" => { "type" => "purpose", "text" => "P1" },
          "u1" => { "type" => "other", "text" => "U1" },
        },
      }
    end

    it "partitions child_mappings entries by the discriminator inside each value" do
      doc = KvKeyedWhen::ChildHolder.from_json(child_input.to_json)

      expect(doc.guidance.map { |entry| [entry.id, entry.text] }).to eq([["g1", "G1"]])
      expect(doc.purpose.map { |entry| [entry.id, entry.text] }).to eq([["p1", "P1"]])
    end

    it "merges child_mappings partitions and stamps each entry value" do
      doc = KvKeyedWhen::ChildHolder.from_json(child_input.to_json)

      expect(JSON.parse(doc.to_json)["component"]).to eq(
        "g1" => { "text" => "G1", "type" => "guidance" },
        "p1" => { "text" => "P1", "type" => "purpose" },
      )
      again = KvKeyedWhen::ChildHolder.from_json(doc.to_json)
      expect(again.guidance.map(&:text)).to eq(["G1"])
      expect(again.purpose.map(&:text)).to eq(["P1"])
    end

    it "gives a plain keyed rule the unclaimed entries" do
      doc = KvKeyedWhen::ChildComplement.from_json(child_input.to_json)

      expect(doc.special).to be_empty
      expect(doc.plain.map { |entry| [entry.id, entry.text] }).to eq(
        [["g1", "G1"], ["p1", "P1"], ["u1", "U1"]],
      )
      expect(JSON.parse(doc.to_json)["component"].keys).to eq(%w[g1 p1 u1])
    end

    it "raises on an unclaimed keyed entry under unmatched: raise" do
      expect do
        KvKeyedWhen::ChildStrict.from_json(child_input.to_json)
      end.to raise_error(
        Lutaml::Model::UnknownDiscriminatorError,
        /Item at <component> \(type="purpose"\)/,
      )
    end

    it "partitions root_mappings entries and stamps the output entries" do
      doc = KvKeyedWhen::RootHolder.from_json(
        '{"g1":{"type":"guidance","text":"G1"}}',
      )

      expect(doc.entries.map { |entry| [entry.id, entry.text] }).to eq([["g1", "G1"]])
      expect(JSON.parse(doc.to_json)).to eq(
        "g1" => { "text" => "G1", "type" => "guidance" },
      )
    end

    it "raises on an unclaimed root_mappings entry under unmatched: raise" do
      expect do
        KvKeyedWhen::RootStrict.from_json(
          '{"g1":{"type":"guidance","text":"G1"},"p1":{"type":"purpose","text":"P1"}}',
        )
      end.to raise_error(
        Lutaml::Model::UnknownDiscriminatorError,
        /Item at <root_mapping> \(type="purpose"\)/,
      )
    end
  end
end
