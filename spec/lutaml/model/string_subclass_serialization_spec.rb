# frozen_string_literal: true

require "spec_helper"

# A :string attribute holding a String subclass (e.g. an AsciiDoc
# parser's PositionedString) serializes as its plain String content:
# - the JSON lane emitted a numeric-looking subclass as a JSON number
#   ("1" -> 1, lutaml-model#1646): the JSON-text resolution read the
#   raw string as JSON text;
# - the standard YAML adapter tagged the subclass
#   (!ruby/string:<Class>, lutaml-model#1647), so its own loader
#   rejected the output.
module StringSubclassSerializationSpec
  class PositionedString < String; end

  class TextModel < Lutaml::Model::Serializable
    attribute :text, :string

    key_value do
      map "text", to: :text
    end
  end

  class TextsModel < Lutaml::Model::Serializable
    attribute :texts, :string, collection: true

    key_value do
      map "texts", to: :texts
    end
  end
end

RSpec.describe "String subclass values on a :string attribute serialize as plain strings" do
  let(:ps) { StringSubclassSerializationSpec::PositionedString }

  it "serializes a numeric String subclass as a JSON string (#1646)" do
    m = StringSubclassSerializationSpec::TextModel.new(text: ps.new("1"))
    expect(m.to_json).to eq('{"text":"1"}')
  end

  it "keeps a comma-decimal String subclass a JSON string" do
    m = StringSubclassSerializationSpec::TextModel.new(text: ps.new("81,2"))
    expect(m.to_json).to eq('{"text":"81,2"}')
  end

  it "serializes a String subclass as a plain scalar on the standard YAML adapter (#1647)" do
    m = StringSubclassSerializationSpec::TextModel.new(text: ps.new("hello"))
    y = Lutaml::Model::Config.with_adapter(yaml: :standard) { m.to_yaml }
    expect(y).to eq("---\ntext: hello\n")
    expect(y).not_to include("!ruby/string")
    round = Lutaml::Model::Config.with_adapter(yaml: :standard) do
      StringSubclassSerializationSpec::TextModel.from_yaml(y)
    end
    expect(round.text).to eq("hello")
  end

  it "serializes String subclass collection items as plain strings on both lanes" do
    m = StringSubclassSerializationSpec::TextsModel.new(
      texts: [ps.new("1"), ps.new("hello")],
    )
    expect(m.to_json).to eq('{"texts":["1","hello"]}')
    y = Lutaml::Model::Config.with_adapter(yaml: :standard) { m.to_yaml }
    expect(y).not_to include("!ruby/string")
    expect(y).to include("- '1'")
  end

  it "leaves the stored subclass untouched in the model" do
    v = ps.new("1")
    m = StringSubclassSerializationSpec::TextModel.new(text: v)
    m.to_json
    expect(m.text).to be_a(ps)
  end
end
