# frozen_string_literal: true

require "spec_helper"
require_relative "../../../lib/lutaml/model"

module HydrateOnlyMapping
  class Message < Lutaml::Model::Serializable
    attribute :body, :string
    attribute :source_offset, :integer

    key_value do
      map "body", to: :body
      map "source_offset", to: :source_offset, serialize: false
    end
  end

  class Row < Lutaml::Model::Serializable
    attribute :label, :string
    attribute :source_offset, :integer

    key_value do
      map "label", to: :label
      map "source_offset", to: :source_offset, serialize: false
    end
  end

  class Sheet < Lutaml::Model::Serializable
    attribute :body, :string
    attribute :source_offset, :integer
    attribute :rows, Row, collection: true

    key_value do
      map "body", to: :body
      map "source_offset", to: :source_offset, serialize: false
      map "rows", to: :rows
    end
  end

  class HiddenRow < Lutaml::Model::Serializable
    attribute :label, :string
    attribute :source_offset, :integer

    key_value do
      map "label", to: :label
      map "source_offset", to: :source_offset, serialize: false
    end

    def source_offset
      raise "hydrate-only getter must not be read during emission"
    end
  end

  class HiddenSheet < Lutaml::Model::Serializable
    attribute :body, :string
    attribute :source_offset, :integer
    attribute :rows, HiddenRow, collection: true

    key_value do
      map "body", to: :body
      map "source_offset", to: :source_offset, serialize: false
      map "rows", to: :rows
    end

    def source_offset
      raise "hydrate-only getter must not be read during emission"
    end
  end
end

RSpec.describe "hydrate-only mappings (serialize: false)" do
  let(:input) { { "body" => "hello", "source_offset" => 42 } }

  it "hydrates the attribute from input" do
    message = HydrateOnlyMapping::Message.from_hash(input)

    expect(message.body).to eq("hello")
    expect(message.source_offset).to eq(42)
  end

  it "omits the attribute from serialized output" do
    message = HydrateOnlyMapping::Message.from_hash(input)

    expect(message.to_hash).to eq("body" => "hello")
  end

  it "round-trips through JSON without the hidden key" do
    message = HydrateOnlyMapping::Message.from_json(input.to_json)

    expect(Yeptris::JSON.load(message.to_json)).to eq("body" => "hello")
  end

  it "omits hydrate-only attributes from large native-emitted models" do
    input = {
      "body" => "hello",
      "source_offset" => 42,
      "rows" => (1..10).map do |i|
        { "label" => "row-#{i}", "source_offset" => i }
      end,
    }
    sheet = HydrateOnlyMapping::Sheet.from_hash(input)

    expect(sheet.rows.length).to eq(10)
    hash = sheet.to_hash
    expect(hash).not_to have_key("source_offset")
    expect(hash["rows"]).to all(satisfy { |row| !row.key?("source_offset") })
    json = Yeptris::JSON.load(sheet.to_json)
    expect(json).not_to have_key("source_offset")
    expect(json["rows"]).to all(satisfy { |row| !row.key?("source_offset") })
  end

  it "does not read hydrate-only getters during large native emission" do
    input = {
      "body" => "hello",
      "source_offset" => 42,
      "rows" => (1..10).map do |i|
        { "label" => "row-#{i}", "source_offset" => i }
      end,
    }
    sheet = HydrateOnlyMapping::HiddenSheet.from_hash(input)

    expect(sheet.to_hash).to eq(
      "body" => "hello",
      "rows" => (1..10).map { |i| { "label" => "row-#{i}" } },
    )
  end

  it "keeps the mapping through deep-copied mappings" do
    mapping = HydrateOnlyMapping::Message.mappings_for(:hash)
    rule = mapping.mappings.find { |r| r.to == :source_offset }

    expect(mapping.deep_dup.mappings.find { |r| r.to == :source_offset }
      .serialize?).to eq(rule.serialize?)
  end
end
