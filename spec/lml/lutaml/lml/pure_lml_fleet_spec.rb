# frozen_string_literal: true

require "spec_helper"
require_relative "../../lml_spec_setup"
require "tempfile"

# The pure-LML declarative fleet (lutaml/lutaml#1616): the exact model
# shapes of lutaml/ali and metanorma/revix, declared in LML and compiled
# through Lutaml::Lml.load with a namespace, must produce the same XML
# and key-value behavior as the gems' hand-written Ruby classes. The gems'
# own specs are the acceptance corpus; this spec pins the compiler
# surface they depend on.
RSpec.describe "pure-LML fleet compilation" do
  def compile_lml(source, namespace: nil)
    file = Tempfile.new(%w[fleet .lml])
    file.write(source)
    file.rewind
    Lutaml::Lml.load(file.path, namespace: namespace)
  ensure
    file.close!
  end

  describe "ali (NISO ALI)" do
    let(:lml) do
      <<~LML
        namespace Namespace {
          uri "http://www.niso.org/schemas/ali/1.0/"
          prefix "ali"
        }

        class FreeToRead {
          attribute start_date, Date
          attribute end_date, Date
        }

        class LicenseRef {
          attribute start_date, Date
          attribute applies_to, String
          attribute uri, String
        }

        class Container {
          attribute free_to_read, FreeToRead { cardinality 0..n }
          attribute license_ref, LicenseRef { cardinality 0..n }
        }

        mapping xml FreeToRead {
          element "free_to_read"
          namespace Namespace
          map_attribute "start_date" start_date
          map_attribute "end_date" end_date
        }

        mapping xml LicenseRef {
          element "license_ref"
          namespace Namespace
          map_attribute "start_date" start_date
          map_attribute "applies_to" applies_to
          map_content uri
        }

        mapping xml Container {
          element "ali-container"
          namespace Namespace
          map_element "free_to_read" free_to_read
          map_element "license_ref" license_ref
        }

        mapping key_value FreeToRead {
          map "start_date" start_date
          map "end_date" end_date
        }

        mapping key_value LicenseRef {
          map "start_date" start_date
          map "applies_to" applies_to
          map "uri" uri
        }

        mapping key_value Container {
          map "free_to_read" free_to_read
          map "license_ref" license_ref
        }
      LML
    end

    let(:namespace) { Module.new }

    before { compile_lml(lml, namespace: namespace) }

    it "exports the declared namespace class as a constant" do
      expect(namespace::Namespace.uri).to eq("http://www.niso.org/schemas/ali/1.0/")
      expect(namespace::Namespace.prefix_default).to eq("ali")
    end

    it "round-trips the FreeToRead XML shape" do
      content = '<free_to_read xmlns="http://www.niso.org/schemas/ali/1.0/" ' \
                'start_date="2014-01-01" end_date="2014-12-31"/>'
      parsed = namespace::FreeToRead.from_xml(content)

      expect(parsed.to_xml).to be_xml_equivalent_to(content)
      expect(parsed.start_date).to eq(Date.new(2014, 1, 1))
    end

    it "round-trips the LicenseRef content shape" do
      content = "<license_ref xmlns=\"http://www.niso.org/schemas/ali/1.0/\" " \
                'start_date="2015-02-03">http://example.org/license</license_ref>'
      parsed = namespace::LicenseRef.from_xml(content)

      expect(parsed.uri).to eq("http://example.org/license")
      expect(parsed.start_date).to eq(Date.new(2015, 2, 3))
      expect(parsed.to_xml).to be_xml_equivalent_to(content)
    end

    it "keeps the key_value mapping on the family (json, yaml, and hash)" do
      json = namespace::LicenseRef.from_json(
        '{"start_date": "2014-04-04", "uri": "http://example.org/l"}',
      )

      expect(json.to_hash).to eq("start_date" => Date.new(2014, 4, 4),
                                 "uri" => "http://example.org/l")
      expect(json.to_yaml).to include("uri")
      expect(namespace::LicenseRef.from_hash(json.to_hash).uri)
        .to eq("http://example.org/l")
    end
  end

  describe "revix (NISO STS revision history)" do
    let(:lml) do
      <<~LML
        class Name {
          attribute abbreviation, String
          attribute completename, String
        }

        class Person {
          attribute name, Name
        }

        class Organization {
          attribute name, String
          attribute subdivision, String
          attribute abbreviation, String
        }

        class Contributor {
          attribute person, Person
          attribute organization, Organization
        }

        class DateInfo {
          attribute type, String
          attribute value, String
        }

        class Classification {
          attribute tag, String
          attribute value, String
        }

        class Location {
          attribute value, String { render_nil true }
          attribute type, String
        }

        class Amendment {
          attribute description, String
          attribute location, Location { cardinality 0..n }
          attribute classification, Classification { cardinality 0..n }
          attribute change, String { default: "modify" }
        }

        class Revision {
          attribute date, DateInfo { cardinality 0..n }
          attribute edition, String
          attribute contributor, Contributor { cardinality 0..n }
          attribute amend, Amendment { cardinality 0..n }
          attribute relation_type, Amendment { cardinality 0..n }
        }

        class RevisionHistory {
          attribute revisions, Revision { cardinality 0..n }
        }

        mapping xml Location {
          element "location"
          map_content value
          map_attribute "type" type
        }

        mapping xml Amendment {
          element "amend"
          map_element "description" description
          map_element "location" location
          map_element "classification" classification
          map_element "change" change
        }

        mapping xml Revision {
          element "revision"
          map_element "date" date
          map_element "edition" edition
          map_element "contributor" contributor
          map_element "amend" amend
          map_element "relation" relation_type
        }

        mapping xml RevisionHistory {
          element "revision-history"
          map_element "revision" revisions
        }

        mapping key_value Revision {
          map "date" date
          map "edition" edition
          map "contributor" contributor
          map "amend" amend
          map "relation" relation_type
        }
      LML
    end

    let(:namespace) { Module.new }

    before { compile_lml(lml, namespace: namespace) }

    it "registers every class on the namespace" do
      %w[Name Person Organization Contributor DateInfo Classification
         Location Amendment Revision RevisionHistory].each do |name|
        expect(namespace.const_defined?(name)).to be(true), name
      end
    end

    it "renders nil Location content as an empty element (render_nil)" do
      location = namespace::Location.new(type: "whole")

      expect(location.to_xml).to eq('<location type="whole"/>')
    end

    it "keeps set Location content" do
      location = namespace::Location.new(type: "clause", value: "4.0")

      expect(location.to_xml).to eq('<location type="clause">4.0</location>')
      expect(namespace::Location.from_xml(location.to_xml).to_xml).to eq(location.to_xml)
    end

    it "defaults Amendment#change to modify" do
      amendment = namespace::Amendment.new(description: "Approved edition")

      expect(amendment.change).to eq("modify")
    end

    it "renders an explicitly set change value" do
      amendment = namespace::Amendment.new(description: "Approved edition",
                                           change: "modify")

      expect(amendment.to_xml).to include("<change>modify</change>")
    end

    it "round-trips a Revision with the relation wire rename" do
      revision = namespace::Revision.new(
        date: [namespace::DateInfo.new(type: "published", value: "2012-04")],
        edition: "1.0.0",
        amend: [namespace::Amendment.new(description: "Approved")],
        relation_type: [namespace::Amendment.new(description: "Related")],
      )
      xml = revision.to_xml

      expect(xml).to include("<relation>")
      expect(xml).not_to include("<relation_type>")
      reloaded = namespace::Revision.from_xml(xml)
      expect(reloaded.relation_type.first.description).to eq("Related")
      expect(reloaded.to_xml).to eq(xml)
    end

    it "keeps the relation wire on the key_value family, including hash" do
      revision = namespace::Revision.new(
        relation_type: [namespace::Amendment.new(description: "Related",
                                                 change: "modify")],
      )

      expect(revision.to_hash)
        .to include("relation" => [{ "change" => "modify", "description" => "Related" }])
      expect(revision.to_yaml).to include("relation")
      reloaded = namespace::Revision.from_hash(revision.to_hash)

      expect(reloaded.relation_type.first.description).to eq("Related")
    end

    it "round-trips a RevisionHistory through XML and YAML" do
      history = namespace::RevisionHistory.new(
        revisions: [
          namespace::Revision.new(edition: "1.0.0"),
          namespace::Revision.new(edition: "2.0.0"),
        ],
      )
      xml = history.to_xml

      expect(xml).to include("<revision-history>")
      expect(namespace::RevisionHistory.from_xml(xml).revisions.size).to eq(2)
      reloaded_yaml = namespace::RevisionHistory.from_yaml(history.to_yaml)
      expect(reloaded_yaml.revisions.map(&:edition)).to eq(%w[1.0.0 2.0.0])
    end
  end
end
