# frozen_string_literal: true

require "spec_helper"
require "lutaml/path"
require "json"
require "open3"
require "rbconfig"

begin
  require "lutaml/model"
  LUTAML_MODEL_FOR_VIEW_SPEC = true
rescue LoadError, StandardError
  LUTAML_MODEL_FOR_VIEW_SPEC = false
end

RSpec.describe "Lutaml::Path views and path-addressed updates" do
  before do
    skip "lutaml-model is not loadable in this bundle" unless LUTAML_MODEL_FOR_VIEW_SPEC
  end

  let(:item_class) do
    klass = Class.new(Lutaml::Model::Serializable) do
      attribute :name, :string
      attribute :qty, :integer

      json do
        map "name", to: :name
        map "qty", to: :qty
      end
    end
    stub_const("LpViewSpec::Item", klass)
    klass
  end

  let(:document_class) do
    item = item_class
    klass = Class.new(Lutaml::Model::Serializable) do
      attribute :title, :string
      attribute :meta, :hash
      attribute :tags, :string, collection: true
      attribute :items, item, collection: true

      json do
        map "title", to: :title
        map "meta", to: :meta
        map "tags", to: :tags
        map "items", to: :items
      end
    end
    stub_const("LpViewSpec::Document", klass)
    klass
  end

  let(:document_json) do
    {
      title: "Standard X",
      meta: { "owner" => "ISO" },
      tags: %w[first second],
      items: [
        { name: "one", qty: 1 },
        { name: "two", qty: 2 },
      ],
    }
  end

  def build_document(document_class, overrides = {})
    document_class.from_json(JSON.generate(document_json.merge(overrides)))
  end

  def fresh_document
    build_document(document_class)
  end

  describe "model.at and Lutaml::Path.view" do
    it "binds a view to the source model and reads its address" do
      doc = fresh_document
      view = doc.at("title")
      expect(view).to be_a(Lutaml::Path::View)
      expect(view.root).to equal(doc)
      expect(view.path).to eq("title")
      expect(view.value).to eq("Standard X")
      expect(Lutaml::Path.view(doc, "title").value).to eq("Standard X")
    end

    it "reads nested attributes, collection indices, and hash keys" do
      doc = fresh_document
      expect(doc.at("items.1.name").value).to eq("two")
      expect(doc.at("items.0.qty").value).to eq(1)
      expect(doc.at("tags.1").value).to eq("second")
      expect(doc.at("meta.owner").value).to eq("ISO")
      expect(doc.at("meta.missing").value).to be_nil
    end

    it "supports model.at through a compiled lens" do
      doc = fresh_document
      lens = Lutaml::Path.compile("items.0.name")
      expect(Lutaml::Path.view(doc, lens).value).to eq("one")
    end

    it "installs model.at when lutaml/model loads after lutaml/path" do
      program = <<~RUBY
        require "lutaml/path"
        require "lutaml/model"
        class LpLateModel < Lutaml::Model::Serializable
          attribute :title, :string
          json { map "title", to: :title }
        end
        doc = LpLateModel.from_json('{"title":"Late"}')
        print doc.at("title").value
      RUBY
      library = File.expand_path("../../lib", __dir__)
      output, error, status = Open3.capture3(
        RbConfig.ruby, "-I", library, "-e", program
      )
      expect(status.success?).to be(true), error
      expect(output).to eq("Late")
    end
  end

  describe "mutating views" do
    it "applies attribute edits like the equivalent direct edit" do
      viewed = fresh_document
      viewed.at("title").value = "Changed"
      viewed.at("items.1.name").set("updated")
      viewed.at("items.0.qty").value = 11
      viewed.at("meta.owner").set("IEC")
      viewed.at("tags.0").value = "only"

      direct = fresh_document
      direct.title = "Changed"
      direct.items[1].name = "updated"
      direct.items[0].qty = 11
      direct.meta["owner"] = "IEC"
      direct.tags[0] = "only"

      expect(viewed.to_json).to eq(direct.to_json)
    end

    it "projects subviews bound to the same root" do
      doc = fresh_document
      subview = doc.at("items.0").at("name")
      expect(subview.value).to eq("one")
      subview.value = "projected"
      expect(doc.items[0].name).to eq("projected")
    end

    it "creates a missing final hash key and preserves key style" do
      data = { items: [{ name: "a" }] }
      view = Lutaml::Path.view(data, "items.0.qty")
      expect(view.value).to be_nil
      view.set(3)
      expect(data).to eq(items: [{ name: "a", qty: 3 }])
      expect(data[:items][0].keys).to eq(%i[name qty])
    end

    it "creates missing hash keys on string-keyed hashes" do
      data = { "meta" => { "owner" => "ISO" } }
      Lutaml::Path.view(data, "meta.region").set("CH")
      expect(data).to eq("meta" => { "owner" => "ISO", "region" => "CH" })
    end

    it "deletes model attributes, hash keys, and array elements" do
      doc = fresh_document
      expect(doc.at("title").delete).to eq("Standard X")
      expect(doc.title).to be_nil
      expect(doc.at("meta.owner").delete).to eq("ISO")
      expect(doc.meta).to eq({})
      removed = doc.at("items.0").delete
      expect(removed.name).to eq("one")
      expect(doc.items.map(&:name)).to eq(["two"])

      direct = document_class.from_json(JSON.generate(document_json))
      direct.title = nil
      direct.meta.delete("owner")
      direct.items.delete_at(0)
      expect(doc.to_json).to eq(direct.to_json)
    end

    it "does not delete missing hash keys silently" do
      expect { Lutaml::Path.view({}, "missing").delete }
        .to raise_error(Lutaml::Path::MissingPathError, /missing/)
    end

    it "appends and inserts into a model collection like direct edits" do
      viewed = fresh_document
      extra = item_class.from_hash("name" => "three", "qty" => 3)
      viewed.at("items").append(extra)
      inserted = item_class.from_hash("name" => "zero", "qty" => 0)
      viewed.at("items").insert(inserted, at: 0)
      another = item_class.from_hash("name" => "mid", "qty" => 9)
      viewed.at("items").insert_at(1, another)

      direct = fresh_document
      direct.items << item_class.from_hash("name" => "three", "qty" => 3)
      direct.items.insert(0, item_class.from_hash("name" => "zero", "qty" => 0))
      direct.items.insert(1, item_class.from_hash("name" => "mid", "qty" => 9))

      expect(viewed.to_json).to eq(direct.to_json)
    end

    it "casts hash values appended to a model collection" do
      doc = fresh_document
      doc.at("items").append("name" => "cast", "qty" => 4)
      expect(doc.items.last).to be_a(item_class)
      expect(doc.items.last.name).to eq("cast")
    end

    it "deletes an indexed collection element through the collection view" do
      doc = fresh_document
      removed = doc.at("items").delete_at(1)
      expect(removed.name).to eq("two")
      expect(doc.items.map(&:name)).to eq(["one"])
    end

    it "accepts positional collection insert, push, and delete forms" do
      data = { "items" => [1, 2] }
      view = Lutaml::Path.view(data, "items")
      view.insert(0, 9)
      view.insert(1, 8)
      view.push(3)
      expect(data["items"]).to eq([9, 8, 1, 2, 3])
      expect(view.delete(1)).to eq(8)
      expect(data["items"]).to eq([9, 1, 2, 3])
    end

    it "supports the same operations on plain hash and array structures" do
      data = { "items" => [{ "name" => "a" }, { "name" => "b" }] }
      Lutaml::Path.view(data, "items.0.name").value = "z"
      expect(data["items"][0]["name"]).to eq("z")
      Lutaml::Path.view(data, "items").append("name" => "c")
      expect(data["items"].last).to eq("name" => "c")
      removed = Lutaml::Path.view(data, "items.1").delete
      expect(removed).to eq("name" => "b")
      expect(data["items"]).to eq([{ "name" => "z" }, { "name" => "c" }])

      array = [{ "name" => "a" }, { "name" => "b" }]
      Lutaml::Path.view(array, "1").value = { "name" => "changed" }
      expect(array[1]).to eq("name" => "changed")
      Lutaml::Path.view(array, "1").merge("qty" => 2)
      expect(array[1]).to eq("name" => "changed", "qty" => 2)
    end

    it "escapes literal dots in hash keys" do
      data = { "a.b" => { "c:d" => 1 } }
      view = Lutaml::Path.view(data, "a\\.b.c:d")
      expect(view.value).to eq(1)
      view.set(2)
      expect(data).to eq("a.b" => { "c:d" => 2 })
    end

    it "merges hashes and model attributes shallowly" do
      data = { "meta" => { "a" => 1 } }
      view = Lutaml::Path.view(data, "meta").merge("b" => 2, "a" => 9)
      expect(view).to be_a(Lutaml::Path::View)
      expect(data["meta"]).to eq("a" => 9, "b" => 2)

      doc = fresh_document
      doc.at("items.0").merge("name" => "merged", "qty" => 7)
      expect(doc.items[0].name).to eq("merged")
      expect(doc.items[0].qty).to eq(7)
      doc.at("items.0").merge(item_class.from_hash("name" => "model", "qty" => 8))
      expect(doc.items[0].name).to eq("model")
      expect(doc.items[0].qty).to eq(8)
    end

    it "deletes a collection attribute by setting it to nil" do
      doc = fresh_document
      expect(doc.at("items").delete.length).to eq(2)
      expect(doc.items).to be_nil
      direct = fresh_document
      direct.items = nil
      expect(doc.to_json).to eq(direct.to_json)
    end
  end

  describe "ambiguous and missing addresses" do
    let(:role_class) do
      klass = Class.new(Lutaml::Model::Serializable) do
        attribute :type, :string
        json { map "type", to: :type }
      end
      stub_const("LpViewSpec::Role", klass)
      klass
    end

    let(:organization_class) do
      klass = Class.new(Lutaml::Model::Serializable) do
        attribute :name, :string
        json { map "name", to: :name }
      end
      stub_const("LpViewSpec::Organization", klass)
      klass
    end

    let(:contributor_class) do
      role = role_class
      organization = organization_class
      klass = Class.new(Lutaml::Model::Serializable) do
        attribute :role, role
        attribute :organization, organization
        json do
          map "role", to: :role
          map "organization", to: :organization
        end
      end
      stub_const("LpViewSpec::Contributor", klass)
      klass
    end

    let(:contributors_class) do
      contributor = contributor_class
      klass = Class.new(Lutaml::Model::Serializable) do
        attribute :contributor, contributor, collection: true
        json { map "contributor", to: :contributor }
      end
      stub_const("LpViewSpec::Contributors", klass)
      klass
    end

    let(:contributors) do
      contributors_class.from_json(<<~JSON)
        {"contributor":[
          {"role":{"type":"publisher"},"organization":{"name":"ISO"}},
          {"role":{"type":"author"},"organization":{"name":"ACME"}},
          {"role":{"type":"author"},"organization":{"name":"IEC"}}
        ]}
      JSON
    end

    it "resolves a uniquely matching filtered path for reads and writes" do
      view = contributors.at("contributor[role.type='publisher'].organization.name")
      expect(view.value).to eq("ISO")
      view.set("IEC")
      expect(contributors.contributor[0].organization.name).to eq("IEC")
    end

    it "resolves a uniquely matching deep wildcard path" do
      view = contributors.at("contributor.**[name='ACME']")
      expect(view.value.name).to eq("ACME")
    end

    it "rejects ambiguous filtered and wildcard writes" do
      expect { contributors.at("contributor[role.type='author'].organization.name").value }
        .to raise_error(Lutaml::Path::AmbiguousPathError, /matches 2 nodes/)
      expect { contributors.at("contributor[exists].organization.name").value }
        .to raise_error(Lutaml::Path::AmbiguousPathError, /matches 3 nodes/)
      expect { contributors.at("contributor.*.name").value }
        .to raise_error(Lutaml::Path::AmbiguousPathError, /matches 3 nodes/)
      expect { contributors.at("contributor[role.type='author']").set("x") }
        .to raise_error(Lutaml::Path::AmbiguousPathError, /matches 2 nodes/)
    end

    it "rejects ambiguous concrete paths that traverse a collection" do
      expect { contributors.at("contributor.organization.name").value }
        .to raise_error(Lutaml::Path::AmbiguousPathError, /matches 3 nodes/)
    end

    it "rejects missing intermediate and unknown attribute writes" do
      doc = fresh_document
      expect { doc.at("ghost.name").set("x") }
        .to raise_error(Lutaml::Path::MissingPathError, /ghost\.name/)
      expect { doc.at("unknown").set("x") }
        .to raise_error(Lutaml::Path::MissingPathError, /unknown/)
      expect { doc.at("items.9.name").set("x") }
        .to raise_error(Lutaml::Path::MissingPathError, /items\.9\.name/)
      expect { doc.at("items.2.name").set("x") }
        .to raise_error(Lutaml::Path::MissingPathError, /items\.2\.name/)
    end

    it "rejects collection operations on non-collections and out-of-range inserts" do
      doc = fresh_document
      expect { doc.at("title").append("x") }
        .to raise_error(Lutaml::Path::WriteError, /does not address a collection/)
      expect { doc.at("items").insert(item_class.new, at: 9) }
        .to raise_error(Lutaml::Path::WriteError, /out of bounds/)
      expect { doc.at("items").insert(item_class.new, at: -1) }
        .to raise_error(Lutaml::Path::WriteError, /out of bounds/)
    end
  end

  describe "compiled lenses" do
    it "compiles once and is reusable against multiple roots" do
      lens = Lutaml::Path.compile("items.0.name")
      first = fresh_document
      second = fresh_document

      expect(lens).to be_frozen
      expect(lens.to_s).to eq("items.0.name")
      expect(lens.get(first)).to eq("one")
      lens.put(first, "first")
      lens.put(second, "second")
      expect(first.items[0].name).to eq("first")
      expect(second.items[0].name).to eq("second")
    end

    it "compiles parsed paths and compares by structure" do
      parsed = Lutaml::Path.parse_instance("items.0.name")
      lens = Lutaml::Path.compile(parsed)
      expect(lens).to eq(Lutaml::Path.compile("items.0.name"))
      expect(lens).to eql(Lutaml::Path.compile("items.0.name"))
      expect(lens.hash).to eq(Lutaml::Path.compile("items.0.name").hash)
    end

    it "rejects unsupported path objects" do
      expect { Lutaml::Path.compile(42) }
        .to raise_error(ArgumentError, /path must be a String or parsed path/)
    end

    it "reads missing paths as nil and writes append at the end of an array" do
      data = { "items" => [{ "name" => "a" }] }
      lens = Lutaml::Path.compile("items.1")
      expect(lens.get(data)).to be_nil
      lens.put(data, { "name" => "b" })
      expect(data["items"]).to eq([{ "name" => "a" }, { "name" => "b" }])
    end

    it "raises on ambiguous lens reads and writes" do
      lens = Lutaml::Path.compile("items.name")
      doc = fresh_document
      expect { lens.get(doc) }
        .to raise_error(Lutaml::Path::AmbiguousPathError)
      expect { lens.put(doc, "x") }
        .to raise_error(Lutaml::Path::AmbiguousPathError)
    end
  end
end
