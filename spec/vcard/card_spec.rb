# frozen_string_literal: true

require "spec_helper"
require "lutaml/vcard"

RSpec.describe Lutaml::Vcard::Card do
  def fixture(name)
    File.read(File.expand_path("../fixtures/vcard/#{name}", __dir__))
  end

  def content_lines(input)
    Lutaml::Vobject::Parser.parse(input).map do |component|
      component.fetch(:entries).group_by { |entry| entry.fetch(:name) }
        .transform_values do |entries|
          entries.map do |entry|
            next entry unless entry[:name] == "NOTE"

            # The model writer escapes commas in text, even when the input did not.
            entry.merge(value: Lutaml::Vobject::TextValue.unescape(entry[:value]))
          end
        end
    end
  end

  it "round-trips the properties in each golden fixture through the model" do
    Dir.glob(File.expand_path("../fixtures/vcard/*.vcf", __dir__)).each do |path|
      aggregate_failures(File.basename(path)) do
        input = File.read(path)
        cards = described_class.from_vobject(input)
        output = if cards.is_a?(Array)
                   described_class.to_vobject(cards)
                 else
                   cards.to_vobject
                 end

        expect(content_lines(output)).to eq(content_lines(input))
        expect(described_class.from_vobject(output)).to eq(cards)
      end
    end
  end

  it "decodes escaped delimiters within structured fields" do
    card = described_class.from_vobject(fixture("v3_folded_escaped.vcf"))

    expect(card.n.family).to eq(["Public, Jr."])
    expect(card.n.additional).to eq(["Quinn;Q"])
    expect(card.adr.first.street).to eq(["123 Main Street, Apt 4"])
  end

  it "keeps TEL and EMAIL parameters, groups, and the TEL URI" do
    card = described_class.from_vobject(fixture("v4_grouped.vcf"))

    expect(card.email.first).to have_attributes(group: "item1", pref: 1)
    expect(card.tel.first).to have_attributes(
      group: "item2", value_type: "uri", type: ["voice,work"],
      value: "tel:+1-555-0102"
    )
  end

  it "reads a file with two cards as an ordered list" do
    cards = described_class.from_vobject(fixture("v3_two_cards.vcf"))

    expect(cards.map(&:fn)).to eq(["First Person", "Second Person"])
  end
end
