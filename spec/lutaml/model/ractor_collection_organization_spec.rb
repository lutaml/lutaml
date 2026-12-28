# frozen_string_literal: true

require "spec_helper"

module RactorCollectionOrganizationSpecProbe
  class OrganizationGroup
    include Lutaml::Model::Serialize

    attribute :name, :string
  end

  class OrganizationCollection < Lutaml::Model::Collection
    instances :entries, OrganizationGroup
    organizes :entries, OrganizationGroup
  end
end

RSpec.describe "Collection organization in a non-main Ractor" do
  def ractor_value(ractor)
    ractor.respond_to?(:value) ? ractor.value : ractor.take
  end

  it "publishes the organization declaration for workers" do
    skip_without_ractor_workers

    organization =
      RactorCollectionOrganizationSpecProbe::OrganizationCollection.organization
    expect(organization.name).to eq(:entries)
    expect(organization.group_class)
      .to eq(RactorCollectionOrganizationSpecProbe::OrganizationGroup)

    outcome = ractor_value(Ractor.new do
      org = RactorCollectionOrganizationSpecProbe::OrganizationCollection
        .organization
      [org.name,
       org.group_class == RactorCollectionOrganizationSpecProbe::OrganizationGroup]
    end)
    expect(outcome).to eq([:entries, true])
  end
end
