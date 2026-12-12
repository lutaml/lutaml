# frozen_string_literal: true

require "spec_helper"

# An absent alias wire name must not clobber the value its sibling row
# hydrated: two `map` rules may target one attribute (a spelling
# alias), and `kv_apply_absent`'s `:set` action used to overwrite the
# sibling's parse with the default (ammitto's 148 alias rules; the
# value was lost on every alias-carried document since the walk lanes
# landed). The alias parse is the real data; the default applies only
# when the attribute is still at its seeded state.
RSpec.describe "an absent alias row does not clobber its sibling's parse" do
  let(:name_class) do
    Class.new(Lutaml::Model::Serializable) do
      attribute :full_name, :string

      json do
        map "full_name", to: :full_name
        map "fullName", to: :full_name
      end
    end
  end

  let(:entity_class) do
    name = name_class
    Class.new(Lutaml::Model::Serializable) do
      attribute :names, name, collection: true

      json do
        map "names", to: :names
      end
    end
  end

  it "parses the value carried under the alias spelling" do
    parsed = entity_class.from_json('{"names":[{"fullName":"A"}]}')

    expect(parsed.names.first.full_name).to eq("A")
  end

  it "parses the value carried under the canonical spelling" do
    parsed = entity_class.from_json('{"names":[{"full_name":"A"}]}')

    expect(parsed.names.first.full_name).to eq("A")
  end

  it "keeps the alias value through a round trip" do
    parsed = entity_class.from_json('{"names":[{"fullName":"A"}]}')
    first = parsed.to_json

    expect(JSON.parse(first)["names"].first).to include("full_name" => "A")
    expect(entity_class.from_json(first).names.first.full_name).to eq("A")
  end

  it "still defaults when neither spelling is present" do
    blank = name_class.allocate_for_walk
    model = name_class.from_json({}.to_json)

    expect(model.full_name).to be_nil
    # The parse lane materializes its absent scalars (#1402): the mark
    # is cleared exactly as for any other from_*-built model.
    expect(model.using_default?(:full_name)).to be(false)
    expect(blank).to be_a(Lutaml::Model::Serializable)
  end
end
