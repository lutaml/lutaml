# frozen_string_literal: true

require "spec_helper"

RSpec.describe Lutaml::Model::RegistrationEpoch do
  let(:name) { :"epoch_spec_#{object_id}" }

  it "starts at zero for an unregistered name" do
    expect(described_class.current(name)).to eq(0)
  end

  it "increments only the named epoch" do
    other = :"epoch_spec_other_#{object_id}"
    described_class.bump!(name)

    expect(described_class.current(name)).to eq(1)
    expect(described_class.current(other)).to eq(0)
  end
end
