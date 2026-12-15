# frozen_string_literal: true

require "spec_helper"

# lutaml/lutaml#1620: four XSD 1.1 constructs the model layer dropped at
# parse — the schema-level default attribute group declaration, the
# targetNamespace of a local attribute declaration, the xs:group member
# of xs:all (XSD 1.1 §3.9.6), and the explicitTimezone facet. The
# defaultOpenContent schema declaration, delivered with the same gap
# family, is pinned alongside.
RSpec.describe "XSD 1.1 model gaps" do
  let(:source) do
    <<~XML
      <xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"
                 xmlns:tns="http://t/"
                 targetNamespace="http://t/"
                 defaultAttributes="tns:g">
        <xs:defaultOpenContent mode="interleave" appliesToEmpty="true">
          <xs:any namespace="##other" processContents="lax"/>
        </xs:defaultOpenContent>
        <xs:attributeGroup name="g">
          <xs:attribute name="a" type="xs:boolean"/>
        </xs:attributeGroup>
        <xs:complexType name="c">
          <xs:all>
            <xs:element name="x"/>
            <xs:group ref="tns:ga"/>
          </xs:all>
        </xs:complexType>
        <xs:group name="ga">
          <xs:all><xs:element name="y"/></xs:all>
        </xs:group>
        <xs:simpleType name="tz">
          <xs:restriction base="xs:dateTime">
            <xs:explicitTimezone value="required" fixed="true"/>
          </xs:restriction>
        </xs:simpleType>
        <xs:complexType name="local">
          <xs:sequence>
            <xs:element name="y" type="xs:string"/>
          </xs:sequence>
          <xs:attribute name="a" type="xs:string" targetNamespace="http://t/"/>
        </xs:complexType>
      </xs:schema>
    XML
  end

  let(:root) { Lutaml::Xml::Schema::Xsd.parse(source, register: :xsd) }

  it "parses the schema-level default attribute group" do
    expect(root.default_attributes).to eq("tns:g")
  end

  it "parses the schema-level default open content and its wildcard" do
    open_content = root.default_open_content

    expect(open_content.mode).to eq("interleave")
    expect(open_content.applies_to_empty).to be(true)
    expect(open_content.any.namespace).to eq("##other")
  end

  it "parses an xs:group member inside xs:all" do
    all_node = root.complex_type.first.all

    expect(all_node.element.first.name).to eq("x")
    expect(all_node.group.first.ref).to eq("tns:ga")
    expect(Lutaml::Xml::Schema::Xsd::All.attributes.keys).to include(:group)
  end

  it "parses the explicitTimezone facet" do
    restriction = root.simple_type.first.restriction

    expect(restriction.explicit_timezone.first.value).to eq("required")
    expect(restriction.explicit_timezone.first.fixed).to eq("true")
    expect(Lutaml::Xml::Schema::Xsd::RestrictionSimpleType.attributes.keys)
      .to include(:explicit_timezone)
  end

  it "parses the targetNamespace of a local attribute declaration" do
    local_attribute = root.complex_type.last.attribute.first

    expect(local_attribute.name).to eq("a")
    expect(local_attribute.target_namespace).to eq("http://t/")
    expect(Lutaml::Xml::Schema::Xsd::Attribute.attributes.keys)
      .to include(:target_namespace)
  end
end
