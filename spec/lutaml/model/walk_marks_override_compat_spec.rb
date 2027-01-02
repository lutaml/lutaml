# frozen_string_literal: true

require_relative "../../spec_helper"

module WalkMarksOverrideCompatSpec
  # Mirrors Expressir::Model::ModelElement's using-default state: a
  # compressed Integer bitmask or a Hash mutated directly, without the
  # base writers' copy-on-write guard for a frozen shared table.
  class Record < Lutaml::Model::Serializable
    attribute :name, :string
    attribute :count, :integer, default: 5
    attribute :tags, :string, collection: true

    json do
      map "name", to: :name
      map "count", to: :count
      map "tags", to: :tags
    end

    def using_default_for(attribute_name)
      mask = @using_default
      if mask.is_a?(Integer)
        @using_default = mask & ~1
        true
      elsif mask
        mask[attribute_name] = true
      end
    end

    def value_set_for(attribute_name)
      mask = @using_default
      if mask.is_a?(Integer)
        @using_default = mask | 1
      elsif mask
        mask[attribute_name] = false
      end
    end

    def values_set_for(attribute_names)
      attribute_names.each { |name| value_set_for(name) }
    end
  end
end

RSpec.describe "Walk marks compatibility for overriding subclasses" do
  it "seeds a mutable mark table when a subclass overrides the writers" do
    instance = WalkMarksOverrideCompatSpec::Record.allocate_for_walk(:default)

    expect(instance.using_default?(:count)).to be(true)
    expect(instance.using_default?(:name)).to be(false)

    expect { instance.value_set_for(:name) }.not_to raise_error
    expect { instance.values_set_for(%i[name count]) }.not_to raise_error
    expect { WalkMarksOverrideCompatSpec::Record.from_json('{"name":"x"}') }
      .not_to raise_error
  end
end
