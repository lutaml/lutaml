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

    expect(card.n.first.family).to eq(["Public, Jr."])
    expect(card.n.first.additional).to eq(["Quinn;Q"])
    expect(card.adr.first.street).to eq(["123 Main Street, Apt 4"])
  end

  it "keeps TEL and EMAIL parameters, groups, and the TEL URI" do
    card = described_class.from_vobject(fixture("v4_grouped.vcf"))

    expect(card.email.first).to have_attributes(group: "item1", pref: 1)
    expect(card.tel.first).to have_attributes(
      group: "item2", value_type: "uri", type: %w[voice work],
      value: "tel:+1-555-0102"
    )
  end

  it "keeps alternate addresses and organizations linked by ALTID" do
    input = "BEGIN:VCARD\r\nVERSION:4.0\r\n" \
            "ADR;ALTID=1;LANGUAGE=en:;;1 Main;City;;;\r\n" \
            "ADR;ALTID=1;LANGUAGE=fr:;;1 rue Main;Ville;;;\r\n" \
            "ORG;ALTID=2;LANGUAGE=en:Example\r\n" \
            "ORG;ALTID=2;LANGUAGE=fr:Exemple\r\nEND:VCARD\r\n"

    card = described_class.from_vobject(input)
    expect(card.adr.map { |address| [address.altid, address.language] })
      .to eq([%w[1 en], %w[1 fr]])
    expect(card.org.map { |organization| [organization.altid, organization.language] })
      .to eq([%w[2 en], %w[2 fr]])
    expect(content_lines(card.to_vobject)).to eq(content_lines(input))
  end

  it "keeps address GEO and TZ and organization SORT-AS" do
    input = "BEGIN:VCARD\r\nVERSION:4.0\r\n" \
            "ORG;SORT-AS=\"X,Y\":A;B\r\n" \
            "ADR;GEO=\"geo:1,2\";TZ=-0500:;;s;c;;;\r\nEND:VCARD\r\n"

    expect(described_class.from_vobject(input).to_vobject).to eq(input)
  end

  it "keeps extension parameters on scalar, structured, and text properties" do
    input = "BEGIN:VCARD\r\nVERSION;X-V=4:4.0\r\n" \
            "N;X-N=a,b:Doe;Jane;;;\r\n" \
            "TEL;X-FOO=\"a,b\",c:+1\r\nEND:VCARD\r\n"

    card = described_class.from_vobject(input)
    card.tel.first.value = "+2"

    expect(card.to_vobject).to eq(input.sub("+1", "+2"))
  end

  it "reads quoted, unquoted, and repeated TYPE lists alike" do
    ['TYPE="voice,work"', "TYPE=voice,work", "TYPE=voice;TYPE=work"].each do |params|
      input = "BEGIN:VCARD\r\nVERSION:4.0\r\nTEL;#{params}:+1\r\nEND:VCARD\r\n"
      card = described_class.from_vobject(input)

      expect(card.tel.first.type).to eq(%w[voice work])

      card.tel.first.type = %w[voice home]
      expect(card.to_vobject).to include("TEL;TYPE=voice,home:+1\r\n")
    end
  end

  it "reads a file with two cards as an ordered list" do
    cards = described_class.from_vobject(fixture("v3_two_cards.vcf"))

    expect(cards.map { |card| card.fn.first.value })
      .to eq(["First Person", "Second Person"])
  end

  it "distinguishes an escaped organization name from an organization with a unit" do
    input = "BEGIN:VCARD\r\nVERSION:4.0\r\nFN:A\r\nORG:A;B\r\nEND:VCARD\r\n"
    literal = described_class.from_vobject(input.sub("A;B", 'A\;B'))
    structured = described_class.from_vobject(input)

    expect(literal.org.first.components).to eq(["A;B"])
    expect(structured.org.first.components).to eq(%w[A B])
    expect(literal).not_to eq(structured)
  end

  it "escapes a semicolon in a newly built organization name" do
    card = described_class.new(version: "4.0", org: [{ components: ["Example; Inc."] }])

    expect(card.to_vobject).to include("ORG:Example\\; Inc.\r\n")
  end

  it "keeps repeated formatted names and their parameters" do
    input = "BEGIN:VCARD\r\nVERSION:4.0\r\n" \
            "FN;LANGUAGE=en:A\r\nFN;LANGUAGE=fr:B\r\nEND:VCARD\r\n"

    expect(described_class.from_vobject(input).to_vobject).to eq(input)
  end

  it "preserves the encoding of inline vCard 3.0 photos and keys" do
    input = "BEGIN:VCARD\r\nVERSION:3.0\r\nFN:A\r\n" \
            "PHOTO;ENCODING=b;TYPE=JPEG:AAEC\r\n" \
            "KEY;ENCODING=b;TYPE=PGP:AwQF\r\nEND:VCARD\r\n"

    card = described_class.from_vobject(input)
    expect(card.photo.first.transfer_encoding).to eq("b")
    expect(card.key.first.transfer_encoding).to eq("b")
    expect(content_lines(card.to_vobject)).to eq(content_lines(input))
  end

  it "preserves media type, calendar scale, and sort order parameters" do
    input = "BEGIN:VCARD\r\nVERSION:4.0\r\nFN:A\r\n" \
            "KEY;MEDIATYPE=application/pgp-keys:https://example.com/k\r\n" \
            "BDAY;CALSCALE=gregorian:19900101\r\n" \
            "N;SORT-AS=\"Doe,John\":Doe;John;;;\r\nEND:VCARD\r\n"

    output = described_class.from_vobject(input).to_vobject
    expect(content_lines(output)).to eq(content_lines(input))
  end

  it "preserves alternate structured names and birthdays in order" do
    input = "BEGIN:VCARD\r\nVERSION:4.0\r\nFN:A\r\n" \
            "N;ALTID=1;LANGUAGE=en:Doe;John;;;\r\n" \
            "N;ALTID=1;LANGUAGE=fr:Doe;Jean;;;\r\n" \
            "BDAY;ALTID=2:19900101\r\n" \
            "BDAY;ALTID=2;VALUE=text:January 1\r\nEND:VCARD\r\n"

    output = described_class.from_vobject(input).to_vobject
    expect(content_lines(output)).to eq(content_lines(input))
  end

  it "preserves repeated anniversaries and their ALTID parameters in order" do
    input = "BEGIN:VCARD\r\nVERSION:4.0\r\n" \
            "ANNIVERSARY:2000\r\nANNIVERSARY;ALTID=1:2001\r\nEND:VCARD\r\n"

    card = described_class.from_vobject(input)

    aggregate_failures do
      expect(card.anniversary).to contain_exactly(
        have_attributes(value: "2000"),
        have_attributes(value: "2001", altid: "1"),
      )
      expect(card.to_vobject).to eq(input)
    end
  end

  it "reads and writes cards after the adapter resolver resets" do
    input = "BEGIN:VCARD\r\nVERSION:4.0\r\nFN:A\r\nEND:VCARD\r\n"

    Lutaml::Model::AdapterResolver.reset!

    expect(described_class.from_vobject(input).to_vobject).to eq(input)
  end
end
