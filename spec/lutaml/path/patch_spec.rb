# frozen_string_literal: true

require "spec_helper"
require "lutaml/path"
require "date"
require "json"

begin
  require "lutaml/model"
  LUTAML_MODEL_FOR_PATCH_SPEC = true
rescue LoadError, StandardError
  LUTAML_MODEL_FOR_PATCH_SPEC = false
end

RSpec.describe "Lutaml::Path patches" do
  before do
    skip "lutaml-model is not loadable in this bundle" unless LUTAML_MODEL_FOR_PATCH_SPEC
  end

  let(:item_class) do
    klass = Class.new(Lutaml::Model::Serializable) do
      attribute :name, :string
      attribute :qty, :integer
      attribute :when, :date

      json do
        map "name", to: :name
        map "qty", to: :qty
        map "when", to: :when
      end
      xml do
        root "item"
        map_element "name", to: :name
        map_element "qty", to: :qty
      end
    end
    stub_const("LpPatchSpec::Item", klass)
    klass
  end

  let(:document_class) do
    item = item_class
    klass = Class.new(Lutaml::Model::Serializable) do
      attribute :title, :string
      attribute :meta, :hash
      attribute :tags, :string, collection: true
      attribute :primary, item
      attribute :items, item, collection: true

      json do
        map "title", to: :title
        map "meta", to: :meta
        map "tags", to: :tags
        map "primary", to: :primary
        map "items", to: :items
      end
      xml do
        root "doc"
        map_attribute "title", to: :title
        map_element "primary", to: :primary
        map_element "item", to: :items
      end
    end
    stub_const("LpPatchSpec::Document", klass)
    klass
  end

  let(:left_data) do
    {
      title: "Standard X",
      meta: { "a" => 1, "keep" => true },
      tags: %w[a b c],
      primary: { name: "p1", qty: 1 },
      items: [
        { name: "one", qty: 1 },
        { name: "two", qty: 2 },
        { name: "three", qty: 3 },
      ],
    }
  end

  let(:right_data) do
    {
      title: "Standard Y",
      meta: { "a" => 2, "added" => "yes" },
      tags: %w[a],
      primary: { name: "p2", qty: 9 },
      items: [
        { name: "one", qty: 10 },
        { name: "new", qty: 4, when: "2024-05-06" },
        { name: "three", qty: 33 },
        { name: "four", qty: 44, when: "2024-07-08" },
      ],
    }
  end

  def build(document_class, data)
    document_class.from_json(JSON.generate(data))
  end

  def left_document
    build(document_class, left_data)
  end

  def right_document
    build(document_class, right_data)
  end

  describe "model patches" do
    it "produces an empty patch for equal models" do
      doc = left_document
      patch = Lutaml::Path.patch(doc, left_document)
      expect(patch).to be_empty
      expect(patch.to_h).to eq("version" => 1, "operations" => [])
      expect(patch.apply(doc)).to equal(doc)
    end

    it "produces a patch that turns the left model into the right model" do
      left = left_document
      right = right_document
      patch = Lutaml::Path.patch(left, right)

      expect(patch.operations.map(&:action).uniq).to contain_exactly(:put, :delete)
      expect(patch.operations).to all(satisfy { |op| op.lens.is_a?(Lutaml::Path::Lens) })

      result = patch.apply(left)
      expect(result).to equal(left)
      expect(result.same_as?(right)).to be true
      expect(result.diff(right)).to eq([])
      expect(result.to_json).to eq(right.to_json)
    end

    it "includes put and delete paths for add, replace, and delete" do
      patch = Lutaml::Path.patch(left_document, right_document)
      entries = patch.to_h["operations"]
      expect(entries).to include(
        hash_including("op" => "put", "path" => "title", "value" => "Standard Y"),
        hash_including("op" => "delete", "path" => "tags.1"),
      )
      expect(entries.map { |op| op["path"] }).to include("items.0.qty", "items.1.name", "items.3")
    end

    it "deletes a nested model attribute that becomes nil" do
      left = left_document
      right = build(document_class, left_data.merge(primary: nil, items: []))
      patch = Lutaml::Path.patch(left, right)
      patch.apply(left)
      expect(left.primary).to be_nil
      expect(left.items).to eq([])
      expect(left.same_as?(right)).to be true
    end

    it "preserves model classes and dates through JSON round-trips" do
      left = left_document
      right = right_document
      patch = Lutaml::Path.patch(left, right)
      json = patch.to_json
      rebuilt = Lutaml::Path::Patch.from_json(json)
      expect(rebuilt.to_h).to eq(patch.to_h)

      result = left_document
      rebuilt.apply(result)
      expect(result.same_as?(right)).to be true
      expect(result.items.last).to be_a(item_class)
      expect(result.items.last.when).to eq(Date.new(2024, 7, 8))
      expect(result.to_json).to eq(right.to_json)
    end

    it "patches XML-mapped models and preserves XML output" do
      left_xml = <<~XML
        <doc title="Old"><item><name>a</name><qty>1</qty></item></doc>
      XML
      right_xml = <<~XML
        <doc title="New"><item><name>a</name><qty>2</qty></item>
        <item><name>b</name><qty>3</qty></item></doc>
      XML
      left = document_class.from_xml(left_xml)
      right = document_class.from_xml(right_xml)
      patch = Lutaml::Path.patch(left, right)
      result = document_class.from_xml(left_xml)
      patch.apply(result)
      expect(result.to_xml).to eq(right.to_xml)
      expect(result.same_as?(right)).to be true
    end

    it "compiles StructuralDiff entries and entry hashes directly" do
      left = left_document
      right = right_document
      entries = left.diff(right)

      from_entries = Lutaml::Path::Patch.from_entries(entries)
      from_hashes = Lutaml::Path::Patch.from_entries(
        entries.map { |entry| { path: entry.path, left: entry.left, right: entry.right } },
      )
      expect(from_entries.to_h).to eq(from_hashes.to_h)

      result = left_document
      from_entries.apply(result)
      expect(result.same_as?(right)).to be true
    end

    it "applies view edits through patch generation and application" do
      edited = left_document
      edited.at("title").set("Edited")
      edited.at("items.0.name").set("renamed")
      edited.at("items").append(name: "appended", qty: 5)
      edited.at("tags.1").delete

      patch = Lutaml::Path.patch(left_document, edited)
      result = left_document
      patch.apply(result)
      expect(result.to_json).to eq(edited.to_json)
    end

    it "raises PatchError when roots cannot be patched in place" do
      expect { Lutaml::Path.patch({}, []) }
        .to raise_error(Lutaml::Path::PatchError, /cannot patch a root value/)
      expect { Lutaml::Path.patch("a", "b") }
        .to raise_error(Lutaml::Path::PatchError, /cannot patch a root value/)
    end
  end

  describe "plain data patches" do
    it "handles nested hash and array add, replace, and delete" do
      left = { "a" => 1, "b" => %w[x y z], "c" => { "d" => 1 }, "gone" => true }
      right = { "a" => 2, "b" => ["x"], "c" => { "d" => 1, "e" => 2 }, "new" => [1, 2] }
      patch = Lutaml::Path.patch(left, right)
      result = Marshal.load(Marshal.dump(left))
      expect(patch.apply(result)).to equal(result)
      expect(result).to eq(right)

      paths = patch.to_h["operations"].map { |op| [op["op"], op["path"]] }
      expect(paths).to include(%w[put a], ["delete", "b.2"], ["delete", "b.1"],
                               ["put", "c.e"], %w[delete gone], %w[put new])
    end

    it "patches root arrays in place" do
      left = ["a", { "x" => 1 }, "b", "c"]
      right = ["a", { "x" => 2 }, "d"]
      patch = Lutaml::Path.patch(left, right)
      result = Marshal.load(Marshal.dump(left))
      patch.apply(result)
      expect(result).to eq(right)
    end

    it "round-trips symbol keys and symbol values through JSON" do
      left = { "s" => :foo, "h" => { a: 1 } }
      right = { "s" => :bar, "h" => { a: 2, b: 3 } }
      patch = Lutaml::Path.patch(left, right)
      rebuilt = Lutaml::Path::Patch.from_json(patch.to_json)
      expect(rebuilt.to_h).to eq(patch.to_h)
      result = Marshal.load(Marshal.dump(left))
      rebuilt.apply(result)
      expect(result).to eq(right)
      expect(result["h"]).to eq(a: 2, b: 3)
    end

    it "escapes dots in hash key paths" do
      left = { "a.b" => { "x" => 1 } }
      right = { "a.b" => { "x" => 2 } }
      patch = Lutaml::Path.patch(left, right)
      expect(patch.to_h["operations"].first["path"]).to eq("a\\.b.x")
      result = Marshal.load(Marshal.dump(left))
      Lutaml::Path::Patch.from_json(patch.to_json).apply(result)
      expect(result).to eq(right)
    end
  end

  describe "serialization" do
    it "exposes a stable Hash and JSON representation" do
      patch = Lutaml::Path.patch(left_document, right_document)
      hash = patch.to_h
      expect(hash).to include("version" => 1)
      expect(hash["operations"]).to be_an(Array)
      expect(hash["operations"]).to all(include("op", "path"))
      expect(Lutaml::Path::Patch.from_h(hash).to_h).to eq(hash)
      expect(Lutaml::Path::Patch.from_json(patch.to_json).to_h).to eq(hash)
      expect(Lutaml::Path::Patch.from_json(patch.to_json)).to eq(patch)
      expect(hash["operations"].map(&:keys).flatten.uniq).to all(be_a(String))
    end

    it "parses symbol-keyed patch hashes" do
      patch = Lutaml::Path::Patch.from_h(
        version: 1,
        operations: [{ op: "put", path: "title", value: "Symbolized" }],
      )
      expect(patch.to_h).to eq(
        "version" => 1,
        "operations" => [{ "op" => "put", "path" => "title", "value" => "Symbolized" }],
      )
      doc = left_document
      patch.apply(doc)
      expect(doc.title).to eq("Symbolized")
    end

    it "encodes and rebuilds model values in patch data" do
      left = left_document
      right = right_document
      patch = Lutaml::Path.patch(left, right)
      encoded = patch.to_h["operations"].find { |op| op["path"] == "items.3" }
      expect(encoded["value"]).to include(
        "__lutaml_path_type__" => "model",
        "class" => "LpPatchSpec::Item",
      )
      decoded = Lutaml::Path::Patch.from_json(patch.to_json)
      item = decoded.apply(left_document).items.last
      expect(item).to be_a(item_class)
      expect(item.when).to eq(Date.new(2024, 7, 8))
    end

    it "round-trips temporal and tagged hash values" do
      left = { "t" => Time.utc(2024, 1, 2, 3, 4, 5), "d" => Date.new(2024, 2, 3) }
      right = { "t" => Time.utc(2024, 6, 7, 8, 9, 10), "d" => Date.new(2024, 8, 9) }
      patch = Lutaml::Path.patch(left, right)
      rebuilt = Lutaml::Path::Patch.from_json(patch.to_json)
      result = Marshal.load(Marshal.dump(left))
      rebuilt.apply(result)
      expect(result).to eq(right)
    end

    it "rejects malformed patch data" do
      expect { Lutaml::Path::Patch.from_h([]) }
        .to raise_error(Lutaml::Path::PatchError, /must be a Hash/)
      expect { Lutaml::Path::Patch.from_h({}) }
        .to raise_error(Lutaml::Path::PatchError, /unsupported patch version/)
      expect { Lutaml::Path::Patch.from_h("version" => 2, "operations" => []) }
        .to raise_error(Lutaml::Path::PatchError, /unsupported patch version/)
      expect { Lutaml::Path::Patch.from_h("version" => 1, "operations" => {}) }
        .to raise_error(Lutaml::Path::PatchError, /operations must be an Array/)
      expect { Lutaml::Path::Patch.from_h("version" => 1, "operations" => ["x"]) }
        .to raise_error(Lutaml::Path::PatchError, /operation must be a Hash/)
      expect do
        Lutaml::Path::Patch.from_h(
          "version" => 1,
          "operations" => [{ "op" => "noop", "path" => "title" }],
        )
      end.to raise_error(Lutaml::Path::PatchError, /unknown patch operation/)
      expect do
        Lutaml::Path::Patch.from_h(
          "version" => 1,
          "operations" => [{ "op" => "put", "path" => "a" }],
        )
      end.to raise_error(Lutaml::Path::PatchError, /missing its value/)
      expect do
        Lutaml::Path::Patch.from_h(
          "version" => 1,
          "operations" => [{ "op" => "put", "path" => "", "value" => 1 }],
        )
      end.to raise_error(Lutaml::Path::PatchError, /path must be a String/)
      expect { Lutaml::Path::Patch.from_json("not json") }
        .to raise_error(Lutaml::Path::PatchError, /invalid patch JSON/)
      expect { Lutaml::Path::Patch.from_json("[]") }
        .to raise_error(Lutaml::Path::PatchError, /must be a Hash/)
    end

    it "rejects unsupported encoded values and unknown model classes" do
      patch = Lutaml::Path::Patch.new(
        [Lutaml::Path::PatchOperation.new(:put, "title", Object.new)],
      )
      expect { patch.to_h }
        .to raise_error(Lutaml::Path::PatchError, /cannot serialize patch value/)

      unknown_model = {
        "version" => 1,
        "operations" => [
          {
            "op" => "put",
            "path" => "title",
            "value" => {
              "__lutaml_path_type__" => "model",
              "class" => "LpPatchSpec::NoSuchModel",
              "value" => {},
            },
          },
        ],
      }
      expect { Lutaml::Path::Patch.from_h(unknown_model) }
        .to raise_error(Lutaml::Path::PatchError, /unknown model class/)
    end
  end

  describe "composition and application" do
    it "composes patches in order" do
      middle_data = {
        title: "Middle",
        meta: { "a" => 1 },
        tags: %w[a],
        items: [{ name: "one", qty: 1 }],
      }
      right = build(document_class, middle_data.merge(title: "Final"))
      left = left_document
      middle = build(document_class, middle_data)
      first = Lutaml::Path.patch(left, middle)
      second = Lutaml::Path.patch(middle, right)
      composed = first.compose(second)
      expect(composed.size).to eq(first.size + second.size)
      expect(first + second).to eq(composed)

      result = left_document
      composed.apply(result)
      expect(result.same_as?(right)).to be true
      expect(result.to_json).to eq(right.to_json)
    end

    it "round-trips a composed patch through JSON" do
      first = Lutaml::Path.patch(left_document, right_document)
      second_patch = Lutaml::Path::Patch.from_h(
        "version" => 1,
        "operations" => [{ "op" => "put", "path" => "title", "value" => "Composed" }],
      )
      composed = Lutaml::Path::Patch.from_json(first.compose(second_patch).to_json)
      result = left_document
      composed.apply(result)
      expect(result.title).to eq("Composed")
      expected = right_document
      expected.title = "Composed"
      expect(result.same_as?(expected)).to be true
    end

    it "rejects composing with a non-Patch" do
      patch = Lutaml::Path.patch(left_document, right_document)
      expect { patch.compose({}) }.to raise_error(ArgumentError, /another Patch/)
    end

    it "supports Lutaml::Path.apply with a patch or patch hash" do
      right = right_document
      patch = Lutaml::Path.patch(left_document, right)

      from_patch = left_document
      expect(Lutaml::Path.apply(from_patch, patch)).to equal(from_patch)
      expect(from_patch.same_as?(right)).to be true

      from_hash = left_document
      expect(Lutaml::Path.apply(from_hash, patch.to_h)).to equal(from_hash)
      expect(from_hash.same_as?(right)).to be true
    end

    it "exposes operations as an Enumerable" do
      patch = Lutaml::Path.patch(left_document, right_document)
      expect(patch.length).to eq(patch.size)
      expect(patch.map(&:action)).to eq(patch.operations.map(&:action))
      expect(patch.each.to_a).to eq(patch.operations)
    end
  end
end
