# frozen_string_literal: true

require "spec_helper"

# Every attribute declaration republishes the class metadata. The
# descriptor of an attribute whose options did not change is built and
# made shareable once; a changed options hash (a choice stamp, a
# restatement) rebuilds it.
RSpec.describe "Ractor attribute descriptor caching" do
  let(:model) do
    Class.new(Lutaml::Model::Serializable) do
      attribute :name, :string
    end
  end

  it "publishes a shareable descriptor and reuses it while the options are unchanged" do
    attr = model.attributes[:name]
    first = model.ractor_attribute_descriptor(attr)
    second = model.ractor_attribute_descriptor(attr)

    expect(Ractor.shareable?(first)).to be(true)
    expect(first).to eq(type: :string, options: {}, choice: nil)
    expect(second).to equal(first)
  end

  it "rebuilds the descriptor when the attribute's options change" do
    attr = model.attributes[:name]
    first = model.ractor_attribute_descriptor(attr)
    attr.options[:custom] = true
    second = model.ractor_attribute_descriptor(attr)

    expect(second).not_to equal(first)
    expect(second[:options]).to eq(custom: true)
  end
end
