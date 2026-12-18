# frozen_string_literal: true

require "spec_helper"

# A content mapping reads the element's XML text content: a CDATA
# section is text (XML 1.0 §2.7), so it binds like any text node.
module CdataContentSpec
  class TexMath < Lutaml::Model::Serializable
    attribute :content, :string, collection: true

    xml do
      element "tex-math"
      mixed_content
      map_content to: :content
    end
  end

  class DisplayFormula < Lutaml::Model::Serializable
    attribute :tex_math, TexMath

    xml do
      element "disp-formula"
      map_element "tex-math", to: :tex_math
    end
  end
end

RSpec.describe "CDATA sections in content mappings" do
  def parse_on(lane, klass, xml)
    Lutaml::Model::Config.with_adapter(xml: lane) { klass.from_xml(xml) }
  end

  %i[leptris nokogiri].each do |lane|
    context "on the #{lane} lane" do
      it "binds a CDATA-only payload to the content attribute" do
        parsed = parse_on(lane, CdataContentSpec::TexMath,
                          '<tex-math><![CDATA[\alpha + \beta]]></tex-math>')

        expect(parsed.content).to eq(['\alpha + \beta'])
      end

      it "binds a nested CDATA payload through the parent model" do
        xml = '<disp-formula><tex-math><![CDATA[\alpha + \beta]]></tex-math></disp-formula>'
        parsed = parse_on(lane, CdataContentSpec::DisplayFormula, xml)

        expect(parsed.tex_math.content).to eq(['\alpha + \beta'])
      end

      it "keeps plain text content binding" do
        parsed = parse_on(lane, CdataContentSpec::TexMath,
                          "<tex-math>\\alpha + \\beta</tex-math>")

        expect(parsed.content).to eq(['\alpha + \beta'])
      end

      it "combines text and CDATA payloads in document order" do
        parsed = parse_on(lane, CdataContentSpec::TexMath,
                          "<tex-math>a<![CDATA[b]]>c</tex-math>")

        expect(parsed.content.join).to eq("abc")
      end
    end
  end
end
