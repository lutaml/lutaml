# frozen_string_literal: true

require "spec_helper"

# The Ractor mapping snapshot is a Marshal blob per mapping format. It is
# republished on every attribute declaration and mapping DSL call; only a
# mapping mutation needs a new dump. An idempotent publish, an attribute
# addition, or a subclass inheriting the parent's mappings reuses the
# previous snapshot object.
module RactorMappingSnapshotCacheSpec
  class SnapshotModel < Lutaml::Model::Serializable
    attribute :name, :string

    xml do
      element "snapshot-probe"
      map_element "name", to: :name
    end
  end

  class InheritedModel < SnapshotModel
  end

  class AttributeModel < SnapshotModel
    attribute :extra, :string
  end

  class MutableModel < SnapshotModel
    attribute :extra, :string
  end
end

RSpec.describe "Ractor mapping snapshot caching" do
  let(:model) { RactorMappingSnapshotCacheSpec::SnapshotModel }

  def snapshot_of(klass)
    klass.instance_variable_get(:@__lutaml_ractor_mappings__)
  end

  it "keeps the snapshot object on an idempotent republish" do
    before = snapshot_of(model)
    expect(before).not_to be_empty

    allow(Marshal).to receive(:dump).and_call_original
    model.publish_ractor_mappings!

    expect(Marshal).not_to have_received(:dump)
    expect(snapshot_of(model)).to equal(before)
  end

  it "does not republish mappings when an attribute is declared" do
    klass = RactorMappingSnapshotCacheSpec::AttributeModel
    before = klass.instance_variable_get(:@__lutaml_ractor_mappings__)
    klass.attribute :another, :string

    expect(snapshot_of(klass)).to equal(before)
  end

  it "republishes when the mapping DSL mutates" do
    klass = RactorMappingSnapshotCacheSpec::MutableModel
    before = snapshot_of(klass)
    expect(before).not_to be_empty

    klass.xml do
      map_element "extra", to: :extra
    end

    after = snapshot_of(klass)
    expect(after).not_to equal(before)
    expect(after[:xml]).not_to eq(before[:xml])
  end

  it "shares the parent snapshot with a subclass that inherits mappings" do
    parent = snapshot_of(RactorMappingSnapshotCacheSpec::SnapshotModel)
    child = snapshot_of(RactorMappingSnapshotCacheSpec::InheritedModel)

    expect(child).to equal(parent)
  end
end
