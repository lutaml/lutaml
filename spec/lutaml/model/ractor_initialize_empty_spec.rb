# frozen_string_literal: true

require "spec_helper"

module RactorInitializeEmptySpecProbe
  class Holder < Lutaml::Model::Serializable
    attribute :title, :string
    attribute :items, :string, collection: true, initialize_empty: true
  end

  # Declaring an attribute forks (deep-dups) the inherited attribute hash,
  # which must keep the implicit-collection-default marker on `items`.
  class SubHolder < Holder
    attribute :note, :string
  end

  def self.run
    direct = Holder.new(title: "h")
    sub = SubHolder.new(title: "s", note: "n")
    supplied = Holder.new(title: "h2", items: ["a"])
    [direct.items, sub.title, sub.note, supplied.items]
  end
end

RSpec.describe "Ractor-safe implicit collection defaults" do
  before do
    skip "Ractor is required" unless defined?(Ractor) && Ractor.respond_to?(:new)
  end

  it "keeps initialize_empty collections readable in a worker Ractor" do
    ractor = Ractor.new do
      RactorInitializeEmptySpecProbe.run
    end
    result = ractor.respond_to?(:value) ? ractor.value : ractor.take

    expect(result).to eq([[], "s", "n", ["a"]])
  end
end
