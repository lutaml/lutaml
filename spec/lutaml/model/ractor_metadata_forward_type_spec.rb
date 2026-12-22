# frozen_string_literal: true

require "spec_helper"

# Publishing the Ractor attribute snapshot at attribute-definition time must
# not resolve through the cached resolver: Attribute#type caches a failed
# resolution for a type name whose class is defined later (forward
# reference), and the cached failure keeps raising after the class exists.
RSpec.describe "Ractor metadata publication and forward-referenced types" do
  it "resolves a type defined after the attribute declaration" do
    mod_name = "RactorMetadataForwardTypeDyn#{object_id}"
    stub_const(mod_name, Module.new)
    mod = Object.const_get(mod_name)
    mod.module_eval(<<~RUBY, __FILE__, __LINE__ + 1) # rubocop:disable Style/DocumentDynamicEvalDefinition
      class Holder < Lutaml::Model::Serializable
        attribute :item, "#{mod_name}::Later"
      end

      class Later < Lutaml::Model::Serializable
        attribute :name, :string
      end
    RUBY

    expect(mod::Holder.attributes[:item].type(nil)).to eq(mod::Later)
  end
end
